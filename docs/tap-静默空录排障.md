# Process Tap 静默空录排障记录

分支：`fix/bedrock-timeout-retry`
涉及文件：`src/meetap` 的 `start_recording()`、`_tap_audio_flowing()`；`src/audio-tap.swift`
状态：已修复并验证（commit `5709f85`）

这条支线专治「短会议偶发录出 0 字节音频、开完会才发现整段丢失」的问题。本文记录根因、诊断信号和修复，供日后回溯。

---

## 背景

`meetap` 在 macOS 14.4+ 默认走 **Process Tap** 采集音频：`audio-tap`（Swift）在进程内用 `AudioHardwareCreateProcessTap` + aggregate device 采系统音、同进程混入麦克风，输出 Float32 LE mono PCM 到 stdout，经 FIFO 喂给 ffmpeg 编码成 m4a。

- 采集链路：`audio-tap`（tap 回调 + mic 回调混音）→ FIFO → ffmpeg → `.m4a`
- 电平/波形链路：`audio-tap` 的 **mic 回调独立**写 `mic-level` 文件，终端点阵波形读它

---

## 现象

短会议（约 1 分钟）测试**偶发**失败：

- 录出的 `.m4a` 是 **0 字节**
- 上传后 Transcribe 报 `An error occurred (BadRequestException) ... The input file that you provided is empty.`
- 整段会议丢失，且开完会转录时才暴露

长会议基本不复现；单独跑 `audio-tap`、完整复刻 FIFO+ffmpeg 管道也都正常——典型的间歇性失败。

---

## 诊断（systematic-debugging）

**关键证据链：**

1. **0 字节 = ffmpeg 一个 PCM 字节都没读到。** 复刻正常流程发现：录制中 m4a 会稳定停在 **32 字节**（ffmpeg 已读到数据、写了 mp4 的 ftyp 头，靠 `empty_moov` 到 stop 才 flush 完整音频。2.0 起改成每 10 秒切一片、写完就落盘，录制中文件会一直长，见 `src/meetap` 的 `FFMPEG_MUX_ARGS`）。失败那次是 **0 字节**——连 32 字节的头都没有。

2. **失败 session 的 `ffmpeg.log` 停在 `Press [q] to stop`，没有任何 `time=` 行**；成功那次 `time=` 一路推进。说明失败时 ffmpeg 建好流后阻塞在读 FIFO，从未收到数据。

3. **失败 session 的 `tap.log` 正常输出** `MIC=on / SAMPLE_RATE=48000 / FORMAT=f32le`，无任何报错——tap 进程起来了、`AudioDeviceStart` 也返回成功，但 tap 的 IO 回调静默不触发。

4. **波形会骗人。** 终端点阵波形读的是 `mic-level`，由 `audio-tap` 里**独立的 mic 回调**写。失败时 mic 回调照常跑（波形跳动、mic-level 变化），但喂 ffmpeg 的 PCM 由 **tap 回调**负责——它没跑。**波形动 ≠ 音频在落盘。**

**根因：** macOS Process Tap 的 IO 回调偶发不启动——`AudioDeviceStart(aggregateID, procID)` 返回 `noErr`、进程存活、无报错，但回调静默不喂数据（输出设备切换、USB 设备时钟源等场景偶发的系统级行为）。此时 ffmpeg 阻塞在读 FIFO、输出恒 0 字节。

**为什么短测试高发、长会议不明显：** 长会议里对方声音持续驱动 tap 时钟，即使偶发也易恢复；短测试常是纯对麦克风讲、无系统音，一旦 tap 回调初始没起来，整段全空。

**放大器：** 原健康检查只验 `kill -0 $FFMPEG_PID`（进程是否存活）。0 字节场景下 ffmpeg 正阻塞等数据、进程好好活着 → 检查通过 → **静默空录**，直到 1 分钟后转录才报 empty。

---

## 修复（`5709f85`）

核心：把「仅验进程存活」升级为「验 PCM 是否真在流动」，不流动就自愈重启，仍失败明确报错。

| 改动 | 作用 |
|---|---|
| 新增 `_tap_audio_flowing()` 探针 | 读 `ffmpeg.log` 的 `time=` 是否越过 0，作为「PCM 真在流动」的确定性信号。**不能用波形/tap-level**（mic 回调独立，静默空录时照样动） |
| tap+ffmpeg 启动包进重试循环（最多 3 次） | 启动后探测最多 ~3s；`time=` 不推进则杀掉 tap+ffmpeg、清理孤儿、重启 |
| 全部失败 → 明确报错退出（exit 1） | 报 `ERR_TAP_STALL` 引导重跑 `setup` 查授权 / 重新 start，并清理空 session 目录与状态文件，**不再留下静默空录** |
| 新增 i18n：`MSG_TAP_STALL_RETRY` / `MSG_ERR_TAP_STALL`（zh/en） | 重试与失败的用户提示 |

**探针逻辑：**

```bash
_tap_audio_flowing() {
    local logf="$1" t
    t=$(grep -oE 'time=[0-9:.]+' "$logf" 2>/dev/null | tail -1 | cut -d= -f2)
    [[ -z "$t" ]] && return 1
    local digits="${t//[:.]/}"
    [[ "$digits" =~ ^0*$ ]] && return 1   # 00:00:00.00 → 还没数据
    return 0
}
```

---

## 验证

- **探针单测：** 失败样本（无 `time=`）→ 未流动 ✓；边界（`time=00:00:00.00`）→ 未流动 ✓；成功（`time=` 推进）→ 流动 ✓
- **正常路径 ×2：** 0 误重试、正常起录、音频完整落盘（262KB/15.9s、115KB/7s）、转录启动 ✓
- **故障路径（假 tap 模拟静默）：** 检测到 stall → 重试 2 次 → 报错退出（exit 1），耗时约 6.9s；无残留 session 目录 / 状态文件 / 孤儿进程 ✓

---

## 经验教训

- **`AudioDeviceStart` 返回 `noErr` 不保证 IO 回调被调用。** Process Tap + aggregate device 存在「启动成功但回调静默」的偶发系统行为，应用层需用数据流信号兜底。
- **进程存活 ≠ 在工作。** 健康检查要验业务信号（有没有真数据），而非仅验进程 PID。
- **波形/电平有独立数据源，可能误导排障。** mic 电平和喂编码器的 PCM 是两条路径，一条正常不代表另一条正常。
- **`ffmpeg.log` 的 `time=` 是「解码器真收到数据」的可靠信号**，比输出文件字节数可靠（1.x 的 `empty_moov` 下录制中文件恒为 32 字节；2.0 起每 10 秒长一次，开录头 10 秒内仍可能只有几百字节）。

---

# 续：tap 中途僵死——回调照常、数据全零（2026-11-28）

分支：`fix/tap-stale-swap`
涉及文件：`src/audio-tap.swift`（`StaleProbe`、`TapCapture` 的试录模式、麦克风断流重开、`captureEvidence`、看门狗）；`src/meetap`（`--evidence-dir`）

## 现象

飞书会议开录 9 分钟后，用户收到「录音可能漏了：Feishu（com.electron.lark.iron）在放声音，录到的却是静音」的通知。耳机里明明听得到别人说话。

## 证据链（精确到秒）

| 时刻 | 来源 | 内容 |
|---|---|---|
| 17:14:19.5 | 系统日志 | audio-tap 启动、开麦；此时没有任何进程在放音（WorkSpaces 没开），tap 等 writer（`cb=no`） |
| 17:14:24.38 | 飞书音频进程 Lark Helper (Iron) 73391 | 在耳机（设备 103）上建输出单元 0xa、开始放入会提示音；coreaudiod `Starting tap after waiting for writers`，tap 正常出数据 |
| 17:14:41.56 | 同上 | 销毁输出单元 0xa；耳机上已没有别的客户端，耳机 IO 上下文 5978 整个停掉（`IOWorkLoopDeinit`），伴随 `HALS_OverloadMessage` |
| 17:14:41.77 / 42.24 | 同上 | `Setting Process Input Mute To: off`；麦克风（设备 110）的 mute 控件写 0 |
| 17:14:42.10–42.42 | 同上 | 开麦：输入单元建了拆、拆了建 |
| 17:14:42.16–42.23 | 同上 | 在耳机上新建输出单元 0xc、开始放会议声音；同一个上下文 5978 重新 `IOWorkLoopInit`，又一次过载 |
| 17:14:42 起 | tap.log | `TAP_ZERO_START ... cb=yes`；到 stop 为止 `dur=639s playing=639s cb=639s`——每秒都有回调、每秒都有飞书在放、数据全零，不自己恢复 |
| 同期 | coreaudiod | `HALS_MultiTap` 没有任何注销、重启记录；我们进程里也没有 PauseIO/ResumeIO |
| 17:24:33 | 手动 | 另起一个新 tap：立刻录到飞书（峰值 0.47）；多建 tap 不让耳机 IO 停启 |

## 根因：没能确定（触发时刻确定，内部机制在 coreaudiod 里）

逐个复现了上面每一个动作，tap 都没坏：

| 实验 | 模拟的条件 | 旧 tap |
|---|---|---|
| 抢麦（vpio-client） | 回声消除配置让耳机 IO 停启 4 次、48 次 | 没事 |
| E1 | 设备 IO 拆掉，再由另一个进程新建 | 没事 |
| E2 | 同一进程拆掉输出单元再新建，复用同一个 IO 上下文 | 没事 |
| E3 | 全系统 writer 归零后再出现（排除 WorkSpaces） | 没事 |
| E4 | tap 进程开着麦，照飞书的顺序开麦 | 没事 |
| E5 | 停启前后都制造 IO 过载 | 没事 |
| E6 | 照飞书的时间点设 Process Input Mute（off）、麦克风 mute | 没事 |
| E7 | 新进程把 Process Input Mute 设成 on | 没事 |
| 真飞书 ×3（11-29） | 先开录、后入会，入会—离会—重进 | 没事 |

同一场 3 小时 48 分的会里，飞书的输出上下文 5978 还停启过 2 次（19:30:49、19:30:53）、出过 4 回过载，tap 都没坏。所以单个诱因都不充分，像是几个条件凑在一起的竞态，或者飞书做了日志里没记的事。频率大约 40 多场一次。

两条防线为什么没接住：看门狗只管「完全没回调」，这次回调一直在；静音报警只弹通知，不动 tap。

## 同类问题：飞书会议进程一起来，麦克风断流（2026-11-29 复现）

| 时刻 | 内容 |
|---|---|
| 16:23:27 | 用户开录（正式版），麦克风正常 |
| 16:23:46.164 | 飞书新起的会议进程 Lark Helper (Iron) 15174 `Setting Process Input Mute To: on` |
| 16:23:46.687 | 本进程 `HALC_IOContext_PauseIO(9920)`（麦克风）、`ending the transport, stopping the io thread`；随后 Pause/Resume 交替几轮，tap 的上下文 9919 也被暂停、恢复 |
| 16:23:48 起 | `MIC_STALLED`：麦克风传输线程没再跑起来 |
| 16:31:01 | 用户入会，飞书又一次触发 Pause/Resume，麦克风才恢复（`MIC_RESUMED`）——断了 7 分 15 秒 |

41 场历史录音里这是第一次。E7 同样没能合成复现。tap 在那一轮里恢复了，但它和 11-28 的僵死很像：都是会议 App 起停时系统动了本进程的 IO，有一路没能恢复。

## 为什么不一见全零就重建

- 会议 App 不说话时放的本来就是纯零。历史上飞书的会，每场都有几十段 3–18 秒「飞书在放、tap 全零」的零段，全是正常的说话间隙。
- 默认输出切换后，重建的 tap 录不到固定往原设备放音的 App（见 `runTapStart` 里「tap 不跟随默认输出重建」的注释）。盲目重建可能把好的换成坏的。

## 修复：不依赖根因的兜底 + 出事自动留证

### tap：常驻试录，听到就换新（`StaleProbe`）

1. 零段里「有回调、有名单外的 App 在放」累计 8 秒，另起一个**试录 tap**（`TapCapture(standby: true)`）：只量峰值，不写 ring、不碰电平表和零段计数。
2. 试录**一直挂着**。每秒比一次：同一秒里**试录听到了、旧 tap 还是零** → 旧 tap 僵死。先拆旧 tap、再让试录转正（`goLive()`），录音不断。日志 `TAP_STALE_SWAP`。
3. 试录听满 3 秒还是零：多半是冷场，只告诉静音报警推迟（`TAP_STALE_PROBE_SILENT`），试录不拆。
4. 每 30 秒把试录换一个新的，防试录自己也碰上同样的事；连续 10 秒没有名单外的 App 在放，拆掉试录（`TAP_STALE_PROBE_IDLE`）。
5. 旧 tap 自己出了数据 → 拆掉试录（`TAP_STALE_PROBE_CANCEL`），从头算；看门狗另外重建 tap 时，试录一并拆掉。
6. 静音报警：还没试录、试录建不起来，照旧零段第 20 秒弹；试录也静音，推迟到零段第 180 秒（报警行带 `probe=silent`）。依据是 11-28 下午那场 3 小时 48 分的飞书会：按 20 秒报了 19 次，19 段全都自己恢复，全是冷场误报（≥ 20 秒 19 段、≥ 60 秒 2 段、最长 117 秒）。所有 tap 一起坏（如授权失效）仍在 3 分钟内报。
7. 退出时记 `TAP_STALE_SUMMARY probes=N refreshes=R swaps=M`。

为什么常驻：第一版「零 8 秒起试录、听 3 秒就拆、之后隔 15/30 秒再试」在一直有人说话时没问题，但真实会议是轮流发言、中间有冷场。真机场景测试（8 秒发言和 3–130 秒冷场交替）里，第一版在「发言中途僵死」丢了 42.9 秒发言、「冷场开头僵死」到结束都没换回来——试录总落在冷场里。常驻后按同样的序列推演，分别只丢 5 秒、1 秒。

### 麦克风：断流超过 2 秒就重开

`MIC_STALLED` 之后立刻在进程内重开麦克风（`MIC_RESTART`），没恢复就隔 3、6、12 秒……最长 30 秒再试，恢复记 `MIC_RESUMED`。

### 出事自动留证（`--evidence-dir`，meetap 传会话的 `.meetap/`）

tap 僵死换新、麦克风断流、静音报警、tap 重建时，写一份 `.meetap/evidence-<时刻>-<事件>.log`：当时所有带音频 IO 的进程（pid、输入/输出、bundle ID），加上前 3 分钟 coreaudiod、本进程和这些进程的系统日志。每 60 秒最多一份、每场最多 6 份，`log show` 在后台跑。下次再出现，靠这份现场定根因。想看 tap 内部细节，可以事先打开 CoreAudio 调试日志：`sudo log config --subsystem com.apple.coreaudio --mode "level:debug,persist:debug"`（日志量会变大）。

### 故障注入

- `MEETAP_TAP_FAULT_ZERO_AFTER=N`：只作用于开录时建的第一个 tap，模拟「旧的坏、新的好」；`MEETAP_TAP_FAULT_ZERO_ALL=1` 让试录、重建的 tap 也交零，模拟「换了也没用」。
- `MEETAP_MIC_FAULT_STALL_AFTER=N`：开录第 N 秒起第一个麦克风实例不再交数据，模拟传输停了。

## 验证

- `test/zero-guard-selftest.sh`：不碰设备，合成序列验 `StaleProbe`、ZeroGuard 的各条判断，连同 ZeroGuard 重演 11-28 和「8 秒发言与冷场交替」的会议。
- `test/tap-stale-test.sh [--vpio]`：真机，放轻音，main 上的旧二进制和新二进制在同样的故障注入下对比；用例 M 验麦克风断流重开；`--vpio` 在录音途中抢麦。
- `test/tap-real-scenarios.sh`：真机端到端（meetap → audio-tap → ffmpeg → m4a），放「会议」音频，按 100ms 一格和原片比对丢了几秒。

11-29 真机结果（MacBook，外接耳机口，测试版 `fix/tap-stale-swap`）：

`test/tap-stale-test.sh`：9 过 / 0 不过

| 用例 | 判定 | 数字 |
|---|---|---|
| 1 旧版 + 第 15 秒起交零 | 过（坏版本上会响） | 全零 43 秒（第 16–58 秒），第 35 秒报警 |
| 2 新版 + 同样注入 + 留证 | 过 | 第 24 秒换新，全零 8 秒，不报警；`evidence-*-tap-stale.log` 里 coreaudiod 日志 244 行、清单里有 afplay |
| 3 新版 + 所有 tap 都交零，210 秒 | 过 | 试录 1 次、常驻换新 6 次、0 次换 tap；第 195 秒（零段第 180 秒）报警，带 `probe=silent`；输出设备停启 0 次 |
| 4 新版、正常放音 | 过 | 试录 0、换新 0、全零 0 秒 |
| M 新版 + 第 10 秒起麦克风断流 | 过 | 断流 1 次 → 重开 1 次 → 第 13.2 秒恢复；留下 `evidence-*-mic-stall.log` |

`test/tap-real-scenarios.sh`（完整 meetap 管线，放「8 秒发言 + 3–130 秒冷场」的会议，100ms 一格和原片比对）：R1 旧版 4 次误报（≥ 20 秒的冷场各一次）；R2–R5 加旧版对照 R5o：11 过 / 0 不过

| 场景 | 第一版（试录听 3 秒就拆） | 常驻试录 |
|---|---|---|
| R2 冷场、无故障 | 0 报警、0 换新 | 0 报警、0 换新、连续丢 0 秒、试录 5 次、内存 +4 MB |
| R3 发言中途僵死 | 丢 42.9 秒，到最后一段才换回来，中途报警一次 | 只丢僵死那段剩下的 6.3 秒，下一段开口 0.4 秒换回，不报警，留下证据 |
| R4 冷场开头僵死 | 丢后面两段，到结束没换回来，报警一次 | 冷场后一开口 0.4 秒换回，不报警 |
| R5 录音中切默认输出（耳机 → 扬声器 → 耳机） | — | 不报警、不误换；丢 1.8 秒，旧版同样切换丢 1.6 秒（切换那一下 afplay 自己丢的，tap `pad=0 drop=0`） |

测试脚本自身踩过的坑：比对阈值要扣掉 afplay `-v 0.3` 的 -10dB（否则原片的轻声在录音里落到阈值以下，算成零碎丢失）；放音要比录音早起约 2 秒，片头留 3 秒静音；`say` 的部分中文语音没下载时只出空文件（Flo），要用 Tingting 并检查电平；虚拟设备（ZoomAudioDevice、Microsoft Teams Audio）系统不让设成默认输出。

还没验到的：真正的僵死（飞书那一刻）和 11-29 的麦克风断流都没能按需复现，换新、重开这两条路是靠故障注入在真机上验的。装上这个版本以后，如果再出现，`.meetap/` 里会有 `evidence-*.log`，`audio-tap.log` 里会有 `TAP_STALE_SWAP` 或 `MIC_RESTART`。

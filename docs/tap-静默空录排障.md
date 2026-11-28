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
涉及文件：`src/audio-tap.swift`（`StaleProbe`、`TapCapture` 的试录模式、看门狗）

## 现象

飞书会议开录 9 分钟后，用户收到「录音可能漏了：Feishu（com.electron.lark.iron）在放声音，录到的却是静音」的通知。耳机里明明听得到别人说话。

## 证据链

| 时刻 | 来源 | 内容 |
|---|---|---|
| 17:14:17 | tap.log | 开录；`TAP_FIRST_DATA after 4915 ms`（开头 5 秒没东西在放） |
| 17:14:24–42 | tap.log | tap 正常出数据（录到了飞书的入会提示音） |
| 17:14:41.58 | coreaudiod | `BuiltInHeadphoneOutputDevice PerformStopIO`、`HALS_OverloadMessage`，紧接着飞书音频进程（Lark Helper，pid 73391）`Setting Process Input Mute To: off`、起 `BuiltInHeadphoneInputDevice`，17:14:42.23 耳机输出 IO 重新 `StartIO` |
| 17:14:42 起 | tap.log | `TAP_ZERO_START ... cb=yes`，20 秒后 `TAP_ZERO_ALERT`；一直到 stop：`dur=639s playing=639s cb=639s`——639 秒每秒都有回调、每秒都有飞书在放、数据全零 |
| 17:24:33 | 手动 | 同时另起一个 `audio-tap tap-start --duration 6`：立刻出数据，峰值 0.47，录得到飞书。这一刻 coreaudiod 没有任何耳机 IO 停启——多建一个 tap 不打扰正在放的声音 |
| 17:25 | 用户重开录 | 新的一场 151 ms 出数据，正常 |

**根因：** 系统把输出设备的 IO 停掉又重启了一次（这次是飞书开麦触发的），已经建好的 tap 从此失效：aggregate 的回调照常跑、交出的全是零，且不会自己恢复；同一时刻新建的 tap 是好的。

**为什么两道防线都没接住：**
- 看门狗（上一节的修复）只管「完全没回调」，这次回调一直在；
- 静音报警（ZeroGuard）只弹通知，不动 tap。

## 为什么不一见全零就重建

- 会议 App 不说话时放的本来就是纯零。历史上飞书的会，每场都有几十段 3–18 秒「飞书在放、tap 全零」的零段，全是正常的说话间隙。
- 默认输出切换后，重建的 tap 录不到固定往原设备放音的 App（见 `runTapStart` 里「tap 不跟随默认输出重建」的注释）。盲目重建可能把好的换成坏的。

## 修复：先试录验证，再换新

`StaleProbe`（只做判断、可单测）+ 看门狗里的设备操作：

1. 零段里「有回调、有名单外的 App 在放」累计 8 秒，另起一个**试录 tap**（`TapCapture(standby: true)`）：只量峰值，不写 ring、不碰电平表和零段计数。
2. 每秒比一次：同一秒里**试录听到了、旧 tap 还是零** → 旧 tap 僵死。先拆旧 tap、再让试录转正（`goLive()`，挂上 resampler 开始写 ring），录音不断。日志 `TAP_STALE_SWAP`。
3. 试录听 3 秒也是零 → 真没声音，拆掉（`TAP_STALE_PROBE_SILENT`）。同一零段里下次隔 15 秒、再往后每 30 秒。
4. 试录期间旧 tap 自己出了数据 → 拆掉试录、不换（`TAP_STALE_PROBE_CANCEL`）。
5. 一出现非零样本，节奏从头算；看门狗另外重建 tap 时，试录一并拆掉。
6. 静音报警：试录建不起来、还没试录，照旧零段第 20 秒弹；试录也静音，推迟到零段第 180 秒（报警行带 `probe=silent`）。依据是 11-28 下午那场 3 小时 48 分的飞书会：按 20 秒报了 19 次，19 段全都自己恢复、没有一次重建，全是冷场误报；冷场 ≥ 20 秒 19 段、≥ 60 秒 2 段、最长 117 秒。所有 tap 一起坏（如授权失效）仍在 3 分钟内报。
7. 退出时记 `TAP_STALE_SUMMARY probes=N swaps=M`，方便统计正常会议里试录了几次、有没有误换。

结果：同样的事再发生，最多丢约 10 秒（第 8 秒起试录，下一秒换新）。最坏情况是僵死碰上长时间静音，丢不到 40 秒。

故障注入随之调整：`MEETAP_TAP_FAULT_ZERO_AFTER` 只作用于开录时建的第一个 tap，模拟「旧的坏、新的好」；`MEETAP_TAP_FAULT_ZERO_ALL=1` 让试录、重建的 tap 也交零，模拟「换了也没用」。

## 验证

- `test/zero-guard-selftest.sh`：不碰设备，合成序列验 `StaleProbe` 的各条判断，连同 ZeroGuard 重演 11-28。
- `test/tap-stale-test.sh [--vpio]`：真机，放轻音，main 上的旧二进制和新二进制在同样的故障注入下对比；`--vpio` 用 `test/vpio-client.swift` 在录音途中抢麦，复现真实触发。

11-28 真机结果（MacBook，外接耳机口）：

| 用例 | 判定 | 数字 |
|---|---|---|
| 1 旧版 + 第 15 秒起交零 | 过（坏版本上会响） | 全零 43 秒（第 16–58 秒），第 35 秒报警 |
| 2 新版 + 同样注入 | 过 | 第 23 秒试录、第 24 秒换新（试录峰值 0.015），全零 8 秒，不报警 |
| 3 新版 + 所有 tap 都交零，210 秒 | 过 | 试录 7 次、0 次换新；第 195 秒（零段第 180 秒）报警，带 `probe=silent`；试录期间输出设备停启 0 次 |
| 4 新版、正常放音 | 过 | 试录 0、换新 0、全零 0 秒 |
| 5/6 抢麦（不注入） | 6 过；没复现僵死 | 抢麦让耳机输出停启 4 次、48 次，旧版都没僵死；新版全零 0 秒、不误换。回声消除在这台机器上起不来（-10875），配置过程照样触发了 IO 停启 |

结论：换新、推迟报警、坏版本必响都在真机上验过；真实触发（IO 停启）能造出来，但僵死是偶发的，没能按需复现。下一场飞书会装上这个版本后，看 `.meetap/audio-tap.log` 的 `TAP_STALE_SUMMARY`：试录次数应与「≥ 8 秒的零段」数相当，换新次数正常为 0；如果再遇到僵死，应出现一行 `TAP_STALE_SWAP`。

#!/bin/bash
# 贴近真实会议的端到端测试：走完整 meetap 管线（start → audio-tap → FIFO → ffmpeg → m4a → stop），
# 用 afplay 放一段「会议」：8 秒中文讲话和纯零冷场（3/6/10/25/45/70/130 秒）交替——飞书没人说话时就是
# 这样：输出流一直开着、送的是纯零。不录麦克风（-m），录到的只有系统声音，按 100ms 一格和原片比对。
# 不碰 AWS：stop 用 --sleep（只停录、不起转录），PATH 里另放假 aws 兜底。不碰 ~/Record、正式版的状态目录。
# 注意：静音报警的系统通知是真弹的（audio-tap 直接调 /usr/bin/osascript），R1 会弹 4 次。
#
#   R1 旧版（main）· 冷场：≥ 20 秒的冷场各误报一次 → 4 次；讲话一秒不丢
#   R2 新版 · 冷场：不报警、不换新、讲话一秒不丢；记试录次数和 audio-tap 内存
#   R3 新版 · 讲话中途僵死（第 29 秒起开录时建的 tap 交零，第 3 段讲话说到一半）：留下 tap-stale 证据；
#      之后的讲话恢复 10 秒内录回来（判据：丢的讲话 ≤ 6 秒、换新 1 次）、不报警
#   R4 新版 · 冷场开头僵死（第 140 秒，70 秒冷场刚开始）：冷场后第一段讲话就录回来（丢的讲话 ≤ 2 秒）、不报警
#   R5 新版 · 录音中切默认输出（连续讲话 64 秒，第 18 秒切到 R5_DEVICE、第 38 秒切回）：不报警、不误换；
#      切换那一下 afplay 自己会丢约 1 秒，所以拿旧版做同样的切换对照（R5o），新版丢的不比旧版多。
#      R5_DEVICE 不给就跳过：虚拟设备（ZoomAudioDevice、Microsoft Teams Audio）系统不让设成默认输出，
#      能切的真设备（如 MacBook Pro Speakers）会外放，要人点头
#
# 用法: [R5_DEVICE="MacBook Pro Speakers"] test/tap-real-scenarios.sh [R1 R2 R3 R4 R5]
#       不给场景就全跑（R1–R4 约 25 分钟），全程从默认输出放轻声讲话
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CASES=("$@"); (( ${#CASES[@]} == 0 )) && CASES=(R1 R2 R3 R4 R5)

REAL_PID_FILE=/tmp/meeting-record/ffmpeg.pid
if [[ -f "${REAL_PID_FILE}" ]] && kill -0 "$(cat "${REAL_PID_FILE}")" 2>/dev/null; then
    echo "真实录音正在进行（ffmpeg pid $(cat "${REAL_PID_FILE}")），不测：start 里的 pkill 作用到整台机器。" >&2
    exit 2
fi
command -v SwitchAudioSource >/dev/null || { echo "缺 SwitchAudioSource（R5 要用）" >&2; exit 2; }

TMP="$(mktemp -d)"
AFPLAY_PID=""
ORIG_OUT="$(SwitchAudioSource -c -t output)"
cleanup() {
    local rc=$?
    [[ -n "${AFPLAY_PID}" ]] && kill "${AFPLAY_PID}" 2>/dev/null
    pkill -f "${TMP}/" 2>/dev/null
    # 默认输出一定切回原来的
    [[ "$(SwitchAudioSource -c -t output)" != "${ORIG_OUT}" ]] && SwitchAudioSource -t output -s "${ORIG_OUT}" >/dev/null
    rm -rf "${TMP}"
    exit $rc
}
trap cleanup EXIT INT TERM

echo "== 组装旧版（main）和新版（工作区）两套临时安装 =="
assemble() {  # assemble <源码目录> <安装目录>
    local src="$1" p="$2"
    make -s -C "${src}" BUILD="${src}/build" all > "${TMP}/make.log" 2>&1 || { cat "${TMP}/make.log"; exit 1; }
    mkdir -p "${p}/i18n" "${p}/lib"
    cp "${src}/src/meetap" "${p}/"; cp "${src}/src/i18n/"*.sh "${p}/i18n/"; cp "${src}/src/lib/ui.sh" "${p}/lib/"
    cp "${src}/build/audio-tap" "${src}/build/audio-multi-output" "${p}/"
    codesign --force --sign - "${p}/audio-tap" 2>/dev/null
    codesign --force --sign - "${p}/audio-multi-output" 2>/dev/null
}
mkdir -p "${TMP}/old-src"
git -C "${REPO_ROOT}" archive main | tar -x -C "${TMP}/old-src"
assemble "${TMP}/old-src" "${TMP}/old"
assemble "${REPO_ROOT}" "${TMP}/new"

export MEETAP_STATE_DIR="${TMP}/state" XDG_CONFIG_HOME="${TMP}/xdg"
mkdir -p "${MEETAP_STATE_DIR}" "${XDG_CONFIG_HOME}/meetap" "${TMP}/rec" "${TMP}/fakebin"
printf 'recording_dir = %s\nlanguage = zh-CN\naudio_capture = tap\n' "${TMP}/rec" > "${XDG_CONFIG_HOME}/meetap/config"
printf '#!/bin/bash\nexit 0\n' > "${TMP}/fakebin/aws"; chmod +x "${TMP}/fakebin/aws"
export PATH="${TMP}/fakebin:${PATH}"

echo "== 生成「会议」音频 =="
say -v Tingting -o "${TMP}/speech.aiff" "大家好，我们开始今天的周会。先看一下上周的进度，然后讨论下个季度的计划和人员安排。"
ffmpeg -loglevel error -y -i "${TMP}/speech.aiff" -ac 1 -ar 48000 -c:a pcm_s16le "${TMP}/speech.wav"
python3 -I - "${TMP}" <<'PY'
import array, random, sys, wave
d = sys.argv[1]; rate = 48000
w = wave.open(f"{d}/speech.wav"); sp = array.array("h"); sp.frombytes(w.readframes(w.getnframes()))
# 语音包没下载时 say 只给一个空文件：讲话片段必须真有声音
if len(sp) < rate or max(map(abs, sp)) < 3000:
    sys.exit(f"say 生成的讲话不对（{len(sp) / rate:.2f} 秒，峰值 {max(map(abs, sp)) if sp else 0}），中止")
# 一段讲话恰好 8 秒：原句循环铺满，再叠 -80dBFS 的底噪，保证讲话段里没有纯零
seg = array.array("h", (sp[i % len(sp)] for i in range(8 * rate)))
rnd = random.Random(1)
for i in range(len(seg)):
    seg[i] = max(-32768, min(32767, seg[i] + rnd.choice((-3, 3))))
def write(name, parts):
    with wave.open(f"{d}/{name}.wav", "wb") as o:
        o.setnchannels(1); o.setsampwidth(2); o.setframerate(rate)
        for p in parts:
            o.writeframes(seg.tobytes() if p == "S" else bytes(2 * rate * p))
gaps = [3, 6, 10, 25, 45, 70, 130]
parts = [3, "S"]   # 片头 3 秒静音：放音比录音早起约 2 秒，免得开头的讲话算成「丢了」
for g in gaps: parts += [g, "S"]
write("meeting", parts)
write("continuous", [3] + ["S"] * 8)
print("meeting.wav", 3 + 8 * 8 + sum(gaps), "s; continuous.wav 67 s")
PY

# 录音和原片比对：100ms 一格。原片峰值 > -40dBFS 算「有声」，录音峰值 > -60dBFS 算「录到了」——中间留 20dB，
# 盖住 afplay -v 0.3 的 -10dB 和 AAC 的起伏；原片 < -80dBFS（冷场的纯零）而录音 > -60dBFS 算「多出来」。
# 先在 ±3 秒里找对齐，再数缺失；只报连续 ≥ 0.3 秒的缺失段。第 3 个参数给了就另算「原片这一秒之后」丢了多少
cat > "${TMP}/compare.py" <<'PY'
import array, json, subprocess, sys, wave
rec_path, src_path = sys.argv[1], sys.argv[2]
after = float(sys.argv[3]) if len(sys.argv) > 3 else None
raw = subprocess.run(["ffmpeg", "-loglevel", "error", "-i", rec_path, "-f", "f32le", "-ac", "1", "-ar", "48000", "-"],
                     capture_output=True, check=True).stdout
rec = array.array("f"); rec.frombytes(raw)
w = wave.open(src_path); src = array.array("h"); src.frombytes(w.readframes(w.getnframes()))
W = 4800
def peaks(a, scale): return [max(map(abs, a[i * W:(i + 1) * W])) / scale for i in range(len(a) // W)]
ps, pr = peaks(src, 32768.0), peaks(rec, 1.0)
loud = [p > 1e-2 for p in ps]; quiet = [p < 1e-4 for p in ps]; got = [p > 1e-3 for p in pr]
def agree(d): return sum(1 for i in range(len(ps)) if 0 <= i + d < len(pr) and (loud[i] and got[i + d] or quiet[i] and not got[i + d]))
off = max(range(-30, 31), key=agree)
miss = [i for i in range(len(ps)) if loud[i] and not (0 <= i + off < len(pr) and got[i + off])]
extra = [i for i in range(len(ps)) if quiet[i] and 0 <= i + off < len(pr) and got[i + off]]
spans, cur = [], None
for i in miss:
    if cur and i == cur[1] + 1: cur[1] = i
    else:
        if cur: spans.append(cur)
        cur = [i, i]
if cur: spans.append(cur)
big = [s for s in spans if s[1] - s[0] + 1 >= 3]
out = {"offset_s": off / 10, "src_speech_s": sum(loud) / 10, "missing_s": sum(b - a + 1 for a, b in big) / 10,
       "missing_frag_s": len(miss) / 10, "extra_s": len(extra) / 10,
       "missing_spans": [f"{a / 10:.1f}-{(b + 1) / 10:.1f}s" for a, b in big], "rec_len_s": len(rec) / 48000}
if after is not None:
    out["missing_after_s"] = sum(b - max(a, int(after * 10)) + 1 for a, b in big if b >= after * 10) / 10
print(json.dumps(out, ensure_ascii=False))
PY

PASS=0; FAIL=0
verdict() { if [[ "$1" == "1" ]]; then PASS=$((PASS + 1)); echo "  过   $2"; else FAIL=$((FAIL + 1)); echo "  不过 $2"; fi; }
jget() { python3 -I -c 'import json,sys; v=json.loads(sys.argv[1])[sys.argv[2]]; print(v if not isinstance(v,list) else " ".join(v) or "无")' "$1" "$2"; }

# scenario <名字> <安装目录> <音频> <放多少秒> [环境变量...]；R5 的切输出由 SWITCH_AT 控制
scenario() {
    local name="$1" p="$2" wav="$3" secs="$4"; shift 4
    echo "== ${name} =="
    rm -rf "${TMP}/rec/"* "${MEETAP_STATE_DIR}/"*
    afplay -v 0.3 "${TMP}/${wav}.wav" & AFPLAY_PID=$!
    env "$@" "${p}/meetap" start -m "${name}" < /dev/null > "${TMP}/${name}.start.txt" 2>&1
    local t0=$SECONDS rss_min=999999 rss_max=0 r switched=false
    while (( SECONDS - t0 < secs )); do
        sleep 5
        r=$(ps -o rss= -p "$(cat "${MEETAP_STATE_DIR}/tap.pid" 2>/dev/null)" 2>/dev/null | tr -d ' ')
        [[ -n "${r}" ]] && { (( r < rss_min )) && rss_min=$r; (( r > rss_max )) && rss_max=$r; }
        if [[ -n "${SWITCH_AT:-}" ]]; then
            if ! ${switched} && (( SECONDS - t0 >= SWITCH_AT )); then
                SwitchAudioSource -t output -s "${R5_DEVICE}" >/dev/null; switched=true
                echo "  第 $((SECONDS - t0)) 秒默认输出切到 ${R5_DEVICE}，读回：$(SwitchAudioSource -c -t output)"
            elif ${switched} && (( SECONDS - t0 >= SWITCH_BACK )) && [[ "$(SwitchAudioSource -c -t output)" != "${ORIG_OUT}" ]]; then
                SwitchAudioSource -t output -s "${ORIG_OUT}" >/dev/null; echo "  第 $((SECONDS - t0)) 秒切回 ${ORIG_OUT}"
            fi
        fi
    done
    "${p}/meetap" stop --sleep < /dev/null > "${TMP}/${name}.stop.txt" 2>&1
    kill "${AFPLAY_PID}" 2>/dev/null; wait "${AFPLAY_PID}" 2>/dev/null; AFPLAY_PID=""
    pkill -f "${p}/" 2>/dev/null
    local m4a log
    m4a=$(ls "${TMP}/rec/"*/meeting_*.m4a 2>/dev/null | head -1)
    log=$(ls "${TMP}/rec/"*/.meetap/audio-tap.log 2>/dev/null | head -1)
    if [[ -z "${m4a}" || -z "${log}" ]]; then
        echo "  没找到录音或日志：$(cat "${TMP}/${name}.start.txt" "${TMP}/${name}.stop.txt" | tail -5)"
        CMP='{"missing_s":999,"missing_frag_s":999,"extra_s":999,"missing_after_s":999,"missing_spans":[],"offset_s":0,"src_speech_s":0,"rec_len_s":0}'
        PROBES=0; SWAPS=0; ALERTS=0; RSS_GROW=0; EVIDENCE=0; return
    fi
    cp "${log}" "/tmp/tap-real-${name}.log"
    sleep 6   # 证据由 log show 在后台写
    EVIDENCE=$(ls "$(dirname "${log}")"/evidence-*-tap-stale.log 2>/dev/null | wc -l | tr -d ' ')
    cp "${m4a}" "/tmp/tap-real-${name}.m4a"
    CMP=$(python3 -I "${TMP}/compare.py" "${m4a}" "${TMP}/${wav}.wav" ${AFTER:-})
    PROBES=$(grep -c '^TAP_STALE_PROBE at' "${log}"); SWAPS=$(grep -c '^TAP_STALE_SWAP' "${log}")
    ALERTS=$(grep -c '^TAP_ZERO_ALERT' "${log}")
    RSS_GROW=$(( rss_max > rss_min ? (rss_max - rss_min) / 1024 : 0 ))
    echo "  录音 $(jget "${CMP}" rec_len_s) 秒；原片讲话 $(jget "${CMP}" src_speech_s) 秒，连续丢 $(jget "${CMP}" missing_s) 秒（$(jget "${CMP}" missing_spans)），零碎 $(jget "${CMP}" missing_frag_s) 秒，多出 $(jget "${CMP}" extra_s) 秒"
    echo "  试录 ${PROBES}  换新 ${SWAPS}  报警 ${ALERTS}  audio-tap 内存 $((rss_min / 1024))–$((rss_max / 1024)) MB"
    { grep -E '^(FAULT_INJECT|TAP_ZERO_ALERT|TAP_STALE_SWAP|TAP_REBUILD|SYNC_SUMMARY tap)' "${log}" || true; } | sed 's/^/    | /'
}
lt() { python3 -I -c 'import sys; print(1 if float(sys.argv[1]) <= float(sys.argv[2]) else 0)' "$1" "$2"; }

for c in "${CASES[@]}"; do
    case "$c" in
    R1) scenario R1-old-silence "${TMP}/old" meeting 359
        verdict "$(( ALERTS == 4 ))" "R1 旧版冷场：≥ 20 秒的冷场各误报一次（${ALERTS} 次，应为 4）"
        verdict "$(lt "$(jget "${CMP}" missing_s)" 0.3)" "R1 旧版讲话不丢（连续丢 $(jget "${CMP}" missing_s) 秒）" ;;
    R2) scenario R2-new-silence "${TMP}/new" meeting 359
        verdict "$(( ALERTS == 0 && SWAPS == 0 ))" "R2 新版冷场：不报警（${ALERTS}）、不换新（${SWAPS}），试录 ${PROBES} 次"
        verdict "$(lt "$(jget "${CMP}" missing_s)" 0.3)" "R2 新版讲话不丢（连续丢 $(jget "${CMP}" missing_s) 秒、多出 $(jget "${CMP}" extra_s) 秒）"
        verdict "$(( RSS_GROW < 5 ))" "R2 试录 ${PROBES} 次后 audio-tap 内存增长 ${RSS_GROW} MB（< 5）" ;;
    R3) AFTER=37 scenario R3-new-stale-mid-speech "${TMP}/new" meeting 359 MEETAP_TAP_FAULT_ZERO_AFTER=29
        verdict "$(( SWAPS == 1 && ALERTS == 0 ))" "R3 讲话中途僵死：换新 1 次（${SWAPS}）、不报警（${ALERTS}）"
        verdict "$(( EVIDENCE >= 1 ))" "R3 会话 .meetap/ 里留下 tap-stale 证据（${EVIDENCE} 份）"
        verdict "$(lt "$(jget "${CMP}" missing_s)" 9)" "R3 只丢僵死那段发言剩下的部分（连续丢 $(jget "${CMP}" missing_s) 秒 ≤ 一段 8 秒 + 1：$(jget "${CMP}" missing_spans)）"
        verdict "$(lt "$(jget "${CMP}" missing_after_s)" 1)" "R3 之后的发言下一段一开口就录回来（第 37 秒之后丢 $(jget "${CMP}" missing_after_s) 秒 ≤ 1）" ;;
    R4) scenario R4-new-stale-in-gap "${TMP}/new" meeting 359 MEETAP_TAP_FAULT_ZERO_AFTER=140
        verdict "$(( SWAPS == 1 && ALERTS == 0 ))" "R4 冷场开头僵死：换新 1 次（${SWAPS}）、不报警（${ALERTS}）"
        verdict "$(lt "$(jget "${CMP}" missing_s)" 1)" "R4 冷场后的讲话一开口就录回来（连续丢 $(jget "${CMP}" missing_s) 秒 ≤ 1：$(jget "${CMP}" missing_spans)）" ;;
    R5) if [[ -z "${R5_DEVICE:-}" ]]; then echo "== R5 跳过：没给 R5_DEVICE =="; continue; fi
        SWITCH_AT=18 SWITCH_BACK=38 scenario R5-new-switch-output "${TMP}/new" continuous 69
        verdict "$(( ALERTS == 0 ))" "R5 切默认输出：不报警（${ALERTS}），试录 ${PROBES}、换新 ${SWAPS}"
        R5_NEW_MISS=$(jget "${CMP}" missing_s)
        SWITCH_AT=18 SWITCH_BACK=38 scenario R5o-old-switch-output "${TMP}/old" continuous 69
        R5_OLD_MISS=$(jget "${CMP}" missing_s)
        verdict "$(lt "${R5_NEW_MISS}" "$(python3 -I -c "print(${R5_OLD_MISS} + 0.3)")")" "R5 切设备时新版丢的不比旧版多（新 ${R5_NEW_MISS} 秒、旧 ${R5_OLD_MISS} 秒）" ;;
    *) echo "未知场景 $c" ;;
    esac
done
echo "== ${PASS} 过 / ${FAIL} 不过（各场景 audio-tap 日志在 /tmp/tap-real-*.log）=="
(( FAIL == 0 ))

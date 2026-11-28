#!/bin/bash
# 僵死 tap 试录换新的真机测试。要音频设备：会从默认输出放一段很轻的 440Hz 正弦音
# （用例 1–4 共约 6.5 分钟；--vpio 再加 3 分钟）。
# 只跑 audio-tap（不走 meetap、不碰 ~/Record），输出 PCM 落到临时目录逐秒统计全零秒。
#
#   用例 1  main 上的旧二进制 + 故障注入（第 15 秒起开录时建的 tap 交零）：应一直零到结束、记 TAP_ZERO_ALERT
#           —— 证明这个测试在坏版本上抓得住
#   用例 2  新二进制 + 同样的故障注入：应 TAP_STALE_SWAP、全零秒 ≤ 12、不报警
#   用例 3  新二进制 + MEETAP_TAP_FAULT_ZERO_ALL=1（换了也没用），跑 210 秒：应有试录、不换新；试录静音后报警
#           推迟到零段第 180 秒（带 probe=silent）；整段里输出设备没有被停启过（试录不打扰正在放的声音）
#   用例 4  新二进制、不注入故障、一直有声：应 0 试录、0 换新、全零秒 0
#   --vpio  再加用例 5/6：不注入故障，录 90 秒，第 15、35、55 秒各起一次开了回声消除的程序抢麦 10 秒
#           （复现 11-28 飞书开麦：系统会把输出设备的 IO 停启几次），旧、新二进制各跑一遍。
#           实测 IO 停启不一定让 tap 僵死：旧版僵死了，验新版换得回来；旧版没僵死，只验新版不出错
#           （11-28 实测旧版两轮分别停启 4 次、48 次，都没僵死；抢麦程序在这台机器上回声消除起不来，见 vpio-client.swift）
#   --vpio-only  只跑用例 5/6
#
# 用法: test/tap-stale-test.sh [--vpio | --vpio-only]
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WITH_VPIO=false; BASIC=true
case "${1:-}" in
    "") ;;
    --vpio) WITH_VPIO=true ;;
    --vpio-only) WITH_VPIO=true; BASIC=false ;;
    *) echo "用法: $0 [--vpio | --vpio-only]" >&2; exit 2 ;;
esac

# 真实录音在跑就不测：故障注入、放音都会搅进去
REAL_PID_FILE=/tmp/meeting-record/ffmpeg.pid
if [[ -f "${REAL_PID_FILE}" ]] && kill -0 "$(cat "${REAL_PID_FILE}")" 2>/dev/null; then
    echo "真实录音正在进行（ffmpeg pid $(cat "${REAL_PID_FILE}")），不测。录完再跑。" >&2
    exit 2
fi

TMP="$(mktemp -d)"
AFPLAY_PID=""
cleanup() { local rc=$?; [[ -n "${AFPLAY_PID}" ]] && kill "${AFPLAY_PID}" 2>/dev/null; rm -rf "${TMP}"; exit $rc; }
trap cleanup EXIT

build() {  # build <源文件> <输出>
    swiftc -O -framework CoreAudio -framework AudioToolbox \
        -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist \
        -Xlinker "${REPO_ROOT}/src/audio-tap-Info.plist" "$1" -o "$2" 2>"${TMP}/build.log" \
        || { cat "${TMP}/build.log"; exit 1; }
    codesign --force --sign - "$2" 2>/dev/null
}

echo "== 编译新旧两版 audio-tap =="
git -C "${REPO_ROOT}" show main:src/audio-tap.swift > "${TMP}/old.swift"
build "${TMP}/old.swift" "${TMP}/audio-tap-old"
build "${REPO_ROOT}/src/audio-tap.swift" "${TMP}/audio-tap-new"
if ${WITH_VPIO}; then
    swiftc -O "${REPO_ROOT}/test/vpio-client.swift" -o "${TMP}/vpio-client" 2>"${TMP}/build.log" \
        || { cat "${TMP}/build.log"; exit 1; }
fi

# 225 秒 440Hz 正弦音（-26 dBFS），afplay 再压低音量
python3 -I - "${TMP}/tone.wav" <<'PY'
import math, struct, sys, wave
rate, secs = 48000, 225
with wave.open(sys.argv[1], "wb") as w:
    w.setnchannels(1); w.setsampwidth(2); w.setframerate(rate)
    w.writeframes(b"".join(struct.pack("<h", int(1600 * math.sin(2 * math.pi * 440 * i / rate)))
                           for i in range(rate * secs)))
PY

# 逐秒统计输出 PCM：返回「第 2 秒到倒数第 2 秒之间全零的秒数」
cat > "${TMP}/zero_secs.py" <<'PY'
import array, sys
a = array.array("f"); a.frombytes(open(sys.argv[1], "rb").read())
rate = 48000; n = len(a) // rate
zero = [s for s in range(2, n - 1) if not any(a[s * rate:(s + 1) * rate])]
print(len(zero), " ".join(map(str, zero)))
PY

# 一段时间里 coreaudiod 停掉物理输出设备 IO 的次数（掐头去尾各 10 秒，避开 afplay 起停）
mid_stops() {  # mid_stops <起> <止>
    /usr/bin/log show --style compact --start "$1" --end "$2" \
        --predicate 'process == "coreaudiod" AND eventMessage CONTAINS "PerformStopIO"' 2>/dev/null \
        | python3 -I -c '
import sys, datetime
f = "%Y-%m-%d %H:%M:%S"
t0 = datetime.datetime.strptime(sys.argv[1], f) + datetime.timedelta(seconds=10)
t1 = datetime.datetime.strptime(sys.argv[2], f) - datetime.timedelta(seconds=10)
n = 0
for line in sys.stdin:
    try: t = datetime.datetime.strptime(line[:19], f)
    except ValueError: continue
    if t0 <= t <= t1: n += 1
print(n)' "$1" "$2"
}

PASS=0; FAIL=0
verdict() {  # verdict <通过?> <说明>
    if [[ "$1" == "1" ]]; then PASS=$((PASS + 1)); echo "  过   $2"; else FAIL=$((FAIL + 1)); echo "  不过 $2"; fi
}

# run_case <名字> <二进制> <时长秒> <每次抢麦秒数，0=不抢> [环境变量...]
run_case() {
    local name="$1" bin="$2" dur="$3" vpio="$4"; shift 4
    echo "== ${name} =="
    CASE_T0=$(date '+%Y-%m-%d %H:%M:%S')
    afplay -v 0.3 "${TMP}/tone.wav" & AFPLAY_PID=$!
    env "$@" "${bin}" tap-start --output-rate 48000 --duration "${dur}" \
        > "${TMP}/${name}.f32" 2> "${TMP}/${name}.log" &
    local tap=$!
    if (( vpio > 0 )); then
        # 第 15、35、55 秒各抢一次
        ( for gap in 15 10 10; do
              sleep "${gap}"; "${TMP}/vpio-client" "${vpio}" 2>>"${TMP}/${name}.vpio.log" || true
          done ) &
    fi
    wait "${tap}" || true
    CASE_T1=$(date '+%Y-%m-%d %H:%M:%S')
    kill "${AFPLAY_PID}" 2>/dev/null; wait "${AFPLAY_PID}" 2>/dev/null || true; AFPLAY_PID=""
    cp "${TMP}/${name}.log" "/tmp/tap-stale-test-${name}.log"
    read -r ZERO_N ZERO_LIST < <(python3 -I "${TMP}/zero_secs.py" "${TMP}/${name}.f32")
    PROBES=$(grep -c '^TAP_STALE_PROBE at' "${TMP}/${name}.log" || true)
    SWAPS=$(grep -c '^TAP_STALE_SWAP' "${TMP}/${name}.log" || true)
    ALERTS=$(grep -c '^TAP_ZERO_ALERT' "${TMP}/${name}.log" || true)
    echo "  全零秒 ${ZERO_N}（${ZERO_LIST:-无}）  试录 ${PROBES}  换新 ${SWAPS}  报警 ${ALERTS}"
    { grep -E '^(FAULT_INJECT|TAP_ZERO_|TAP_STALE|TAP_REBUILD)' "${TMP}/${name}.log" || true; } | sed 's/^/    | /'
    if [[ -f "${TMP}/${name}.vpio.log" ]]; then
        sed 's/^/    vpio| /' "${TMP}/${name}.vpio.log"
        cp "${TMP}/${name}.vpio.log" "/tmp/tap-stale-test-${name}.vpio.log"
    fi
}

if ${BASIC}; then
    run_case case1-old "${TMP}/audio-tap-old" 60 0 MEETAP_TAP_FAULT_ZERO_AFTER=15
    verdict "$(( ZERO_N >= 40 && ALERTS == 1 ))" "用例 1 旧版：第 15 秒起一直零（${ZERO_N} 秒 ≥ 40）且报警（${ALERTS}）"

    run_case case2-new "${TMP}/audio-tap-new" 60 0 MEETAP_TAP_FAULT_ZERO_AFTER=15
    verdict "$(( SWAPS == 1 && ZERO_N <= 12 && ALERTS == 0 ))" "用例 2 新版：换新 1 次（${SWAPS}）、全零 ≤ 12 秒（${ZERO_N}）、不报警（${ALERTS}）"

    run_case case3-new-all "${TMP}/audio-tap-new" 210 0 MEETAP_TAP_FAULT_ZERO_AFTER=15 MEETAP_TAP_FAULT_ZERO_ALL=1
    ALERT_REL=$(sed -nE 's/^TAP_ZERO_ALERT .*\(\+([0-9]+)s\).*probe=silent.*/\1/p' "${TMP}/case3-new-all.log" | head -1)
    verdict "$(( PROBES >= 5 && SWAPS == 0 && ALERTS == 1 ))" "用例 3 换了也没用：试录 ≥ 5（${PROBES}）、不换（${SWAPS}）、报警 1 次（${ALERTS}）"
    verdict "$(( ${ALERT_REL:-0} >= 193 && ${ALERT_REL:-0} <= 197 ))" "用例 3 报警推迟：开录第 ${ALERT_REL:-无} 秒报（零段第 180 秒 ≈ 第 195 秒），带 probe=silent"
    MID_STOPS=$(mid_stops "${CASE_T0}" "${CASE_T1}")
    verdict "$(( MID_STOPS == 0 ))" "用例 3 试录 ${PROBES} 次期间，输出设备被停启 ${MID_STOPS} 次（应为 0）"

    run_case case4-new-clean "${TMP}/audio-tap-new" 60 0 MEETAP_NOOP=1
    verdict "$(( PROBES == 0 && SWAPS == 0 && ZERO_N == 0 ))" "用例 4 正常：不试录（${PROBES}）、不换（${SWAPS}）、无全零秒（${ZERO_N}）"
fi

if ${WITH_VPIO}; then
    run_case case5-old-vpio "${TMP}/audio-tap-old" 90 10 MEETAP_NOOP=1
    OLD_VPIO_ZERO=${ZERO_N}
    STOPS=$(mid_stops "${CASE_T0}" "${CASE_T1}")
    echo "  旧版：抢麦 3 回期间输出设备被停启 ${STOPS} 次，全零 ${OLD_VPIO_ZERO} 秒（≥ 20 说明复现了僵死）"
    run_case case6-new-vpio "${TMP}/audio-tap-new" 90 10 MEETAP_NOOP=1
    STOPS=$(mid_stops "${CASE_T0}" "${CASE_T1}")
    echo "  新版：抢麦 3 回期间输出设备被停启 ${STOPS} 次"
    if (( OLD_VPIO_ZERO >= 20 )); then
        verdict "$(( SWAPS >= 1 && ZERO_N <= 12 ))" "用例 6 抢麦复现了僵死：新版换新（${SWAPS}）、全零 ≤ 12 秒（${ZERO_N}）"
    else
        verdict "$(( ZERO_N <= 12 && ALERTS == 0 ))" "用例 6 抢麦期间新版不出错：全零 ≤ 12 秒（${ZERO_N}）、不报警（${ALERTS}）、换新 ${SWAPS} 次"
    fi
fi

echo "== ${PASS} 过 / ${FAIL} 不过 （各用例日志留在 /tmp/tap-stale-test-*.log）=="
(( FAIL == 0 ))

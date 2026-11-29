import AudioToolbox
import CoreAudio
import Foundation

// meetap audio-tap — 基于 macOS 14.4+ Core Audio Process Tap 的系统音频旁路捕获
// 不切换系统输出设备，用户照常听到原声。
//
// 子命令:
//   tap-supported             检测系统是否支持 Process Tap（≥14.4 输出 "yes" exit 0）
//   tap-rate                  打印默认输出设备标称采样率（整数 Hz，仅参考）
//   tap-format                打印 Process Tap 实际采样率（整数 Hz，采集/编码以此为准）
//   tap-start [--output-rate HZ] [--duration N] [--with-mic] [--level-file PATH] [--mic-level-file PATH]
//                             捕获系统音频（--with-mic 混入麦克风），Float32 LE mono PCM 写 stdout
//                             输出恒为 --output-rate（默认 48000）：tap、麦克风各自重采样到该率再混音，
//                             与设备实际采样率无关（蓝牙耳机通话模式麦克风只有 16k/24k）。
//                             ffmpeg 读法: ffmpeg -f f32le -ar <同一个 output-rate> -ac 1 -i pipe:0 ...
//   selftest-resample         重采样自检（合成信号，不碰音频设备）
//
// tap-start 启动后 stderr 输出 "SAMPLE_RATE=<rate>" 等元信息（数据只走 stdout）。
// SIGINT/SIGTERM 时显式销毁 aggregate device 与 tap（防止残留设备出现在音频 MIDI 设置）。
//
// 权限说明: 首次创建 tap 时 macOS 自动弹 TCC 系统音频录制授权框（以终端 App 名义）。
// 用户拒绝时 tap 不报错而是输出静音（全 0）——这是 macOS 的行为，无可靠 API 预检。

// MARK: - CoreAudio 基础工具

func defaultOutputDevice() -> AudioDeviceID? {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var id: AudioDeviceID = 0
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr,
        id != kAudioObjectUnknown else { return nil }
    return id
}

func deviceUID(_ id: AudioDeviceID) -> String? {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceUID,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var val: CFString? = nil
    var size = UInt32(MemoryLayout<CFString?>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &val) == noErr,
          let v = val else { return nil }
    return v as String
}

func nominalSampleRate(_ id: AudioDeviceID) -> Float64? {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyNominalSampleRate,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var rate: Float64 = 0
    var size = UInt32(MemoryLayout<Float64>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &rate) == noErr else { return nil }
    return rate
}

// MARK: - stdout 写入（IO 回调线程内直接 write；管道 64KB 缓冲足够容纳数秒音频）

// 写失败（如 ffmpeg 退出导致 EPIPE）时置位，由主线程负责清理退出
let writeFailedFlag = UnsafeMutablePointer<Bool>.allocate(capacity: 1)

// 电平表（--level-file / --mic-level-file）：IO 回调累计峰值+平方和，
// 主队列定时器每 0.4s 写 "峰值dBFS RMSdBFS" 两列到文件。
// 峰值供静音检测（阈值标定基于峰值）；RMS 供波形显示——峰值在连续
// 讲话时恒定顶格（每窗都摸到最大音节），RMS 跟随音节/停顿自然起伏。
let meterLock = NSLock()
var meterPeak: Float = 0        // 系统音峰值
var meterSumSq: Double = 0      // 系统音平方和（算 RMS）
var meterCount: Int = 0
var micMeterPeak: Float = 0     // 麦克风峰值
var micMeterSumSq: Double = 0
var micMeterCount: Int = 0
var meterTimer: DispatchSourceTimer? = nil
// tap 回调最近一次触发的时刻（uptime ns，meterLock 保护），供 tap 卡死看门狗用
var tapLastNs: UInt64 = 0
// 各源首次送达数据的时刻（uptime ns，meterLock 保护），主队列据此写诊断日志。
// 蓝牙耳机开麦后切通话模式要时间，偶发数秒不出数据，日志里要看得见。
var tapFirstNs: UInt64 = 0
var micFirstNs: UInt64 = 0
var micLastNs: UInt64 = 0
// 零段记账用的逐秒统计（meterLock 保护，看门狗每秒取走并清零）：
// 电平表的 meterPeak 每 0.4s 被清零，不能拿来按秒判断
var zgPeak: Float = 0
var zgCallbacks: Int = 0
// 故障注入（环境变量 MEETAP_TAP_FAULT_ZERO_AFTER=N[ MEETAP_TAP_FAULT_ZERO_FOR=M]）：
// 从开录第 N 秒起（持续 M 秒，不给就一直）把 tap 回调交来的数据清零、回调照常，
// 模拟「回调照常、数据全零」的漏录，用来验证零段日志、静音报警和僵死 tap 换新。0 = 关。
// 默认只作用于开录时建的第一个 tap（模拟 11-28 那种「旧 tap 僵死、新建的正常」）；
// MEETAP_TAP_FAULT_ZERO_ALL=1 让之后新建的 tap（试录、重建）也一律交零，验「换了也没用」时报警照响。
var faultZeroFromNs: UInt64 = 0
var faultZeroUntilNs: UInt64 = .max
var faultZeroAllTaps = false
var tapInstanceCount = 0   // tap-start 里建过几个 TapCapture（只在主队列改）
// 麦克风断流注入（MEETAP_MIC_FAULT_STALL_AFTER=N）：开录第 N 秒起，第一个麦克风实例的回调直接返回、
// 不交数据（等同 11-29 那种传输停了），用来验证断流后重开麦克风。0 = 关。
var faultMicStallFromNs: UInt64 = 0
var micInstanceCount = 0

// MARK: - 麦克风采集与混音（--with-mic，借鉴 meetily ring-buffer 混音架构）
// meetily 经验（core_audio.rs / pipeline.rs, MIT）：绝不让外部进程（ffmpeg
// avfoundation）碰音频设备——tap 采系统音、进程内采麦克风、ring buffer 混音、
// 单路 PCM 输出。彻底消灭设备抢占/枚举竞态一类问题。

// 通用音频环形缓冲：IO 回调写入，输出写线程按需读出。系统音、麦克风各一个。
// 满了覆盖最旧样本，覆盖量计入该路的丢弃统计。
final class AudioRing {
    private var buf: [Float]
    private var readIdx = 0, writeIdx = 0, count = 0
    private var overflowCount = 0
    private let lock = NSLock()
    init(capacity: Int) { buf = [Float](repeating: 0, count: capacity) }
    var available: Int { lock.lock(); defer { lock.unlock() }; return count }
    func write(_ data: UnsafePointer<Float>, _ n: Int, stride: Int) {
        lock.lock(); defer { lock.unlock() }
        var i = 0
        while i < n {
            buf[writeIdx] = data[i]
            writeIdx = (writeIdx + 1) % buf.count
            if count < buf.count { count += 1 } else { readIdx = (readIdx + 1) % buf.count; overflowCount += 1 }
            i += stride
        }
    }
    // 读入调用方预分配的裸指针缓冲（不接收 inout [Float]：实时 tap 回调里
    // 用 Swift 数组会因 COW 检查/潜在分配而破坏实时安全，改用预分配 scratch）。
    func read(into out: UnsafeMutablePointer<Float>, _ n: Int) -> Int {
        lock.lock(); defer { lock.unlock() }
        let take = min(n, count)
        for i in 0..<take {
            out[i] = buf[readIdx]
            readIdx = (readIdx + 1) % buf.count
        }
        count -= take
        return take
    }
    // 丢弃最旧的 n 个样本，返回实际丢弃数
    func discard(_ n: Int) -> Int {
        lock.lock(); defer { lock.unlock() }
        let d = min(n, count)
        readIdx = (readIdx + d) % buf.count
        count -= d
        return d
    }
    // 取出并清零自上次以来的溢出（被覆盖）样本数
    func takeOverflow() -> Int {
        lock.lock(); defer { lock.unlock() }
        let o = overflowCount; overflowCount = 0
        return o
    }
}

// MARK: - 采样率转换
// 每个源在进 ring 之前都转到统一的输出采样率，ring 里永远是同一个采样率的样本，
// 才能按样本 1:1 混音。蓝牙耳机一开麦就切到通话模式（HFP），麦克风只有 16k/24k，
// 而 tap 由系统重采样、恒为 48k；不转换的话，24k 麦克风会让整段录音 2 倍速 + 升调
// （AirPods Pro 实录事故）。
// 用线性插值而不是 AudioConverter：墙钟同步要逐拍连续微调比例（adjust），
// AudioConverter 改比例要重设且自带内部延迟；线性插值零分配、可在 IO 回调里跑、
// 行为确定可单测。HFP 带宽本就 ≤12kHz，线性插值的高频衰减落在带外；tap 48k 在
// 水位死区内走直通，系统音不经插值。
final class LinearResampler {
    let outRate: Double
    private let lock = NSLock()
    private var inRateValue: Double
    private var adjustValue = 1.0
    // 到达统计（测实际输入速率用）：累计输入帧数、最近一次回调时刻、回调最大间隔
    private var rawFrames = 0
    private var lastCbNs: UInt64 = 0
    private var maxGapNs: UInt64 = 0
    // 插值状态（只在所属 IO 回调里访问）：上一批最后一个输入样本 prev 记作位置 0，
    // 本批第 i 个输入样本记作位置 i+1；pos 是下一个输出点的位置（单位：输入样本间隔）。
    private var prev: Float = 0
    private var pos: Double = 1
    private let scratchCap = 4096
    private let scratch: UnsafeMutablePointer<Float>

    init(inRate: Double, outRate: Double) {
        inRateValue = inRate
        self.outRate = outRate
        scratch = .allocate(capacity: scratchCap)
    }
    deinit { scratch.deallocate() }

    // 输入采样率（声明值）：设备自报，设备改采样率时由属性监听更新，实测偏差大时由测速改写
    var inRate: Double {
        get { lock.lock(); defer { lock.unlock() }; return inRateValue }
        set { lock.lock(); inRateValue = newValue; lock.unlock() }
    }
    // 水位控制的微调系数（1 = 不调），实际比例 = inRate × adjust / outRate
    var adjust: Double {
        get { lock.lock(); defer { lock.unlock() }; return adjustValue }
        set { lock.lock(); adjustValue = newValue; lock.unlock() }
    }

    var lastCallbackNs: UInt64 { lock.lock(); defer { lock.unlock() }; return lastCbNs }

    struct Arrival { let frames: Int; let lastNs: UInt64; let maxGapNs: UInt64 }
    // 读出到达统计，并清零回调最大间隔（下一个测速窗口重新计）
    func takeArrival() -> Arrival {
        lock.lock(); defer { lock.unlock() }
        let a = Arrival(frames: rawFrames, lastNs: lastCbNs, maxGapNs: maxGapNs)
        maxGapNs = 0
        return a
    }

    // 转换一批输入（交错多声道按 stride 取首声道），结果写进 ring。nowNs = 回调时刻
    func process(_ data: UnsafePointer<Float>, frames m: Int, stride: Int, into ring: AudioRing,
                 nowNs: UInt64) {
        guard m > 0 else { return }
        lock.lock()
        let rIn = inRateValue * adjustValue
        rawFrames += m
        if lastCbNs > 0 && nowNs > lastCbNs { maxGapNs = max(maxGapNs, nowNs - lastCbNs) }
        lastCbNs = nowNs
        lock.unlock()

        let last = data[(m - 1) * stride]
        if rIn <= 0 || rIn == outRate {
            ring.write(data, m * stride, stride: stride)
            prev = last; pos = 1
            return
        }
        let step = rIn / outRate
        let end = Double(m)
        var p = pos
        var k = 0
        while p <= end {
            let i = Int(p)
            let t = Float(p - Double(i))
            let a = i == 0 ? prev : data[(i - 1) * stride]
            // t > 0 时 p <= end 保证 i < m，右邻点 data[i] 一定在本批内
            scratch[k] = t == 0 ? a : a + (data[i * stride] - a) * t
            k += 1
            if k == scratchCap { ring.write(scratch, k, stride: 1); k = 0 }
            p += step
        }
        if k > 0 { ring.write(scratch, k, stride: 1) }
        prev = last
        pos = p - end
    }
}

let nominalRateAddress = AudioObjectPropertyAddress(
    mSelector: kAudioDevicePropertyNominalSampleRate,
    mScope: kAudioObjectPropertyScopeGlobal,
    mElement: kAudioObjectPropertyElementMain)

// 监听设备采样率变化，变了就更新 resampler（录音途中蓝牙耳机切换音频模式等）。
// 返回监听 block，清理时传给 removeRateListener。
func addRateListener(_ dev: AudioObjectID, _ rs: LinearResampler, tag: String,
                     queue: DispatchQueue) -> AudioObjectPropertyListenerBlock? {
    let block: AudioObjectPropertyListenerBlock = { _, _ in
        guard let r = nominalSampleRate(dev), r > 0 else { return }
        let old = rs.inRate
        guard r != old else { return }
        rs.inRate = r
        fputs("\(tag)_RATE_CHANGED \(Int(old)) -> \(Int(r)) (resample to \(Int(rs.outRate)))\n", stderr)
    }
    var addr = nominalRateAddress
    return AudioObjectAddPropertyListenerBlock(dev, &addr, queue, block) == noErr ? block : nil
}

func removeRateListener(_ dev: AudioObjectID, _ block: AudioObjectPropertyListenerBlock?,
                        queue: DispatchQueue) {
    guard let b = block else { return }
    var addr = nominalRateAddress
    AudioObjectRemovePropertyListenerBlock(dev, &addr, queue, b)
}

// MARK: - 墙钟同步
// 输出以墙钟为准：OutputWriter 每拍按「墙钟应写帧数 − 已写帧数」写出，录音时长恒等于
// 真实时长。每一路源（tap / 麦克风）各自对齐到墙钟：
//   - 就绪：ring 攒够目标水位（120ms，吸收回调抖动）才开始取数，之前这一路出零（idle）
//   - 欠载：取数不够（切设备、回调卡顿）就先出零、攒回目标水位再继续（缺的记 pad）。
//     不靠微调比例慢慢补水位——那要一分多钟、期间这一路音高一直偏
//   - 断流：欠载后回调停了超过 250ms 视为这一路停了（系统没放声 / 麦克风断流 / 拔设备），
//     这段改记 idle
//   - 水位控制：平滑水位偏离目标超过 20ms 时按偏差微调重采样比例（最多 ±0.5%），只用来
//     吸收设备时钟与墙钟之间 ppm 级的漂移；水位超过 400ms 直接丢到目标水位（drop）
//   - 测速（CLOCK_DRIFT 保险丝）：每 2s 用 IO 回调时间戳实测输入速率，与声明采样率偏差
//     >2% 且连续两次一致 → 告警并改用实测速率。正常设备不该响；响了说明设备自报错了
// 设备报错、切换没被监听到、时钟漂移，都只表现为本路的补零 / 丢弃 / 告警，不改变时长。
final class Source {
    static let targetSec = 0.12, deadbandSec = 0.02, maxSec = 0.4
    static let gain = 0.05, maxAdjust = 0.005
    static let starveNs: UInt64 = 250_000_000
    static let maxCbGapNs: UInt64 = 100_000_000
    static let minWindowSec = 1.5
    static let driftThreshold = 0.02, driftAgree = 0.01
    static let standardRates: [Double] = [8000, 11025, 16000, 22050, 24000, 32000, 44100, 48000, 88200, 96000]

    let name: String
    let ring: AudioRing
    let outRate: Double
    var log: (String) -> Void = { fputs($0 + "\n", stderr) }
    var originNs: UInt64 = 0      // 录音时间轴零点（OutputWriter 设置），日志里的时刻相对它
    private let target: Int
    private let lock = NSLock()   // 保护 rs 引用与统计量（写线程写、主线程读摘要）
    private var rs: LinearResampler?
    private var generation = 0
    // 以下只在写线程访问
    private var seenGeneration = -1
    private enum State { case idle, refilling, running }
    private var state = State.idle
    private var pendingGap = 0     // refilling 期间出的零：恢复了记 pad，断流了记 idle
    private var level = 0.0
    private var prevArrival: LinearResampler.Arrival?
    private var pendingDeviation: Double?
    private var measuredGeneration = -1
    private var reportedPad = 0, reportedDrop = 0
    // 统计（lock 保护）
    private var idleFrames = 0, padFrames = 0, dropFrames = 0, trimFrames = 0, driftFixes = 0
    private var curAdjust = 1.0

    init(name: String, ring: AudioRing, outRate: Double) {
        self.name = name; self.ring = ring; self.outRate = outRate
        target = Int(Self.targetSec * outRate)
    }

    // 采集端（含设备切换、tap 重建）挂上新的 resampler，测速从头开始
    func attach(_ r: LinearResampler) {
        lock.lock(); rs = r; generation += 1; lock.unlock()
    }

    // 写线程：取 n 帧到 out，不足补零
    func pull(_ n: Int, into out: UnsafeMutablePointer<Float>, now: UInt64) {
        lock.lock(); let r = rs, gen = generation; lock.unlock()
        if gen != seenGeneration { seenGeneration = gen; prevArrival = nil; pendingDeviation = nil }
        var idle = 0, pad = 0, drop = ring.takeOverflow(), trim = 0
        defer {
            lock.lock()
            idleFrames += idle; padFrames += pad; dropFrames += drop; trimFrames += trim
            curAdjust = r?.adjust ?? 1
            lock.unlock()
        }
        let avail = ring.available
        switch state {
        case .idle, .refilling:
            guard avail >= target else {
                out.update(repeating: 0, count: n)
                r?.adjust = 1
                if state == .idle { idle = n; return }
                pendingGap += n
                // 欠载后回调停了超过 250ms：这一路停了，不是短暂欠载
                let last = r?.lastCallbackNs ?? 0
                if last == 0 || (now > last && now - last > Self.starveNs) {
                    idle = pendingGap; pendingGap = 0; state = .idle
                }
                return
            }
            if state == .idle {
                // 首次/断流后就绪：积压（设备先于写线程启动、首包带缓存）裁到目标水位，延迟不累积
                if avail > target { trim = ring.discard(avail - target) }
            } else {
                pad = pendingGap
            }
            pendingGap = 0
            state = .running
            level = Double(ring.available)
        case .running:
            if avail > Int(Self.maxSec * outRate) {
                drop += ring.discard(avail - target)
                level = Double(target)
            }
        }
        let got = ring.read(into: out, n)
        if got < n {
            (out + got).update(repeating: 0, count: n - got)
            pad += n - got
            state = .refilling
            r?.adjust = 1
            return
        }
        // 水位控制：平滑水位（约 200ms 时间常数）偏离目标超出死区时微调比例。
        // 水位偏高 = 源比墙钟快 → 调大有效输入率 → 每个输入样本产出更少输出
        level += 0.05 * (Double(ring.available) - level)
        let err = (level - Double(target)) / outRate
        var adj = 1.0
        if abs(err) > Self.deadbandSec {
            let e = err > 0 ? err - Self.deadbandSec : err + Self.deadbandSec
            adj = 1 + max(-Self.maxAdjust, min(Self.maxAdjust, Self.gain * e))
        }
        r?.adjust = adj
    }

    // 写线程，每 2s：实测输入速率，与声明采样率比对
    func measure(now: UInt64) {
        lock.lock(); let r = rs, gen = generation; lock.unlock()
        guard let r else { return }
        if gen != measuredGeneration { measuredGeneration = gen; prevArrival = nil; pendingDeviation = nil }
        let a = r.takeArrival()
        defer { prevArrival = a }
        // 窗口有效：上个快照时已在出数据、整段连续交付（回调间隔都 <100ms）、此刻仍在交付
        guard let p = prevArrival, p.lastNs > 0, a.lastNs > p.lastNs, a.frames > p.frames,
              a.maxGapNs < Self.maxCbGapNs,
              a.lastNs >= now || now - a.lastNs < Self.maxCbGapNs else { pendingDeviation = nil; return }
        let dt = Double(a.lastNs - p.lastNs) / 1e9
        guard dt >= Self.minWindowSec else { pendingDeviation = nil; return }
        let measured = Double(a.frames - p.frames) / dt
        let declared = r.inRate
        let dev = measured / declared - 1
        guard abs(dev) > Self.driftThreshold else { pendingDeviation = nil; return }
        // 单个窗口可能碰上切换瞬间的突发，连续两个窗口一致才认定
        guard let pd = pendingDeviation, abs(pd - dev) < Self.driftAgree else { pendingDeviation = dev; return }
        pendingDeviation = nil
        let fixed = Self.standardRates.first { abs($0 / measured - 1) < 0.005 } ?? measured
        r.inRate = fixed
        lock.lock(); driftFixes += 1; lock.unlock()
        log(String(format: "WARNING: CLOCK_DRIFT %@ declared %.0f Hz but measured %.0f Hz (x%.3f), resampling from %.0f Hz (at %.1fs)",
                   name, declared, measured, measured / declared, fixed, Double(now - originNs) / 1e9))
    }

    struct Stats { let idle: Int, pad: Int, drop: Int, trim: Int, driftFixes: Int, adjust: Double, inRate: Double }
    func stats() -> Stats {
        lock.lock(); defer { lock.unlock() }
        return Stats(idle: idleFrames, pad: padFrames, drop: dropFrames, trim: trimFrames, driftFixes: driftFixes,
                     adjust: curAdjust, inRate: rs?.inRate ?? 0)
    }

    private func ms(_ frames: Int) -> Int { Int(Double(frames) * 1000 / outRate) }

    // 写线程，每 10s：补零/丢弃有新增才记一行
    func reportIfChanged() {
        let s = stats()
        guard s.pad != reportedPad || s.drop != reportedDrop else { return }
        log(String(format: "SYNC %@ pad=+%dms drop=+%dms level=%dms adj=%+.2f%% rate=%.0f",
                   name, ms(s.pad - reportedPad), ms(s.drop - reportedDrop),
                   ms(Int(level)), (s.adjust - 1) * 100, s.inRate))
        reportedPad = s.pad; reportedDrop = s.drop
    }

    func summaryLine() -> String {
        let s = stats()
        return String(format: "SYNC_SUMMARY %@ idle=%.1fs pad=%dms drop=%dms trim=%dms drift_fixes=%d rate=%.0f adj=%+.2f%%",
                      name, Double(s.idle) / outRate, ms(s.pad), ms(s.drop), ms(s.trim), s.driftFixes, s.inRate,
                      (s.adjust - 1) * 100)
    }
}

func defaultInputDevice() -> AudioDeviceID? {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var id: AudioDeviceID = 0
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr,
        id != kAudioObjectUnknown else { return nil }
    return id
}

func deviceName(_ id: AudioDeviceID) -> String {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioObjectPropertyName,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var val: Unmanaged<CFString>? = nil
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &val) == noErr, let v = val else { return "?" }
    return v.takeRetainedValue() as String
}

// 麦克风采集：默认输入设备上挂 IO proc，取首声道、重采样到输出采样率后写进
// 麦克风那一路的 ring。本回调不碰 stdout。默认输入设备变了由 runTapStart 换一个新实例。
final class MicCapture {
    private(set) var deviceID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var running = false
    private let ioQueue = DispatchQueue(label: "meetap.audio-tap.mic")
    private let source: Source
    private var rateListener: AudioObjectPropertyListenerBlock?
    private(set) var sampleRate: Float64 = 0

    // 故障注入只作用于第一个麦克风实例
    private let faulty: Bool

    init(source: Source) {
        self.source = source
        faulty = micInstanceCount == 0
        micInstanceCount += 1
    }

    func start() throws {
        guard let dev = defaultInputDevice() else {
            throw TapError("cannot get default input device")
        }
        deviceID = dev

        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        _ = AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &asbd)
        // IO proc 按设备标称采样率交付；读不到再看流格式。都读不到宁可不开麦。
        // （自报值不准也不怕：Source 测速会纠正）
        sampleRate = nominalSampleRate(dev) ?? 0
        if sampleRate <= 0 { sampleRate = asbd.mSampleRate }
        guard sampleRate > 0 else { throw TapError("cannot read mic sample rate") }
        // 交错多声道时按 stride 取首声道；CoreAudio 输入默认 Float32
        let channels = max(1, Int(asbd.mChannelsPerFrame))
        // 闭包外捕获为局部量：避免回调隐式捕获 self，保证实时线程零分配
        let ring = source.ring
        let rs = LinearResampler(inRate: sampleRate, outRate: source.outRate)
        let stallFrom = faulty ? faultMicStallFromNs : 0

        var pid: AudioDeviceIOProcID?
        let st = AudioDeviceCreateIOProcIDWithBlock(&pid, dev, ioQueue) {
            _, inInputData, _, _, _ in
            if writeFailedFlag.pointee { return }
            if stallFrom != 0 && DispatchTime.now().uptimeNanoseconds >= stallFrom { return }   // 故障注入：断流
            let abl = UnsafeMutableAudioBufferListPointer(
                UnsafeMutablePointer(mutating: inInputData))
            guard abl.count > 0 else { return }
            let buf = abl[0]
            guard let data = buf.mData, buf.mDataByteSize > 0 else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            let total = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
            let fp = data.assumingMemoryBound(to: Float.self)
            let stride = max(1, Int(buf.mNumberChannels > 0 ? buf.mNumberChannels : UInt32(channels)))

            var peak: Float = 0
            var sumsq: Double = 0
            var cnt = 0
            var i = 0
            while i < total {
                let v = fp[i]; let a = abs(v)
                if a > peak { peak = a }
                sumsq += Double(v) * Double(v); cnt += 1
                i += stride
            }
            meterLock.lock()
            if peak > micMeterPeak { micMeterPeak = peak }
            micMeterSumSq += sumsq; micMeterCount += cnt
            micLastNs = now
            if micFirstNs == 0 { micFirstNs = now }
            meterLock.unlock()
            rs.process(fp, frames: total / stride, stride: stride, into: ring, nowNs: now)
        }
        guard st == noErr, let createdPid = pid else {
            throw TapError("mic AudioDeviceCreateIOProcIDWithBlock failed (status \(st))")
        }
        procID = createdPid
        source.attach(rs)
        rateListener = addRateListener(dev, rs, tag: "MIC", queue: ioQueue)
        let st2 = AudioDeviceStart(dev, createdPid)
        guard st2 == noErr else {
            cleanup()
            throw TapError("mic AudioDeviceStart failed (status \(st2))")
        }
        running = true
    }

    func cleanup() {
        if running, let p = procID { AudioDeviceStop(deviceID, p); running = false }
        removeRateListener(deviceID, rateListener, queue: ioQueue); rateListener = nil
        if let p = procID { AudioDeviceDestroyIOProcID(deviceID, p); procID = nil }
    }
}

func writeAll(fd: Int32, data: UnsafeRawPointer, count: Int) -> Bool {
    var offset = 0
    while offset < count {
        let n = write(fd, data.advanced(by: offset), count - offset)
        if n < 0 {
            if errno == EINTR { continue }
            return false  // EPIPE 等：下游已关闭
        }
        offset += n
    }
    return true
}

// MARK: - 输出写线程（墙钟节拍）
// stdout 的唯一写出口。每 10ms 按墙钟算出「从启动到现在应写的帧数」，补写差额：
// 每一路各取这么多帧（Source 负责不足补零 / 多余丢弃 / 微调比例）混音写出。
// 节拍只跟墙钟走，不跟任何设备的硬件时钟：哪一路速率和声明不符，都不会让录音变速。
// （老架构按「活跃源里可用量最少的那个」取数，24k 麦克风把整段录音拖成 2 倍速。）
final class OutputWriter {
    private let rate: Double
    private let sources: [Source]
    private let originNs: UInt64
    private let queue = DispatchQueue(label: "meetap.audio-tap.writer", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private let cap: Int
    private let out, tmp: UnsafeMutablePointer<Float>
    private(set) var written = 0
    private var nextMeasureNs: UInt64
    private var nextReportNs: UInt64
    static let measureNs: UInt64 = 2_000_000_000
    static let reportNs: UInt64 = 10_000_000_000

    // originNs：录音时间轴零点（audio-tap 启动时刻），之后每一纳秒墙钟都对应输出帧
    init(rate: Double, sources: [Source], originNs: UInt64) {
        self.rate = rate
        self.sources = sources
        self.originNs = originNs
        for s in sources { s.originNs = originNs }
        cap = max(4800, Int(rate / 10))  // 单次渲染上限 100ms，追帧时分块
        out = .allocate(capacity: cap)
        tmp = .allocate(capacity: cap)
        nextMeasureNs = originNs + Self.measureNs
        nextReportNs = originNs + Self.reportNs
    }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(2))
        t.setEventHandler { [unowned self] in self.tick() }
        t.resume()
        timer = t
    }

    private func tick() {
        if writeFailedFlag.pointee { return }
        let ok = pump(now: DispatchTime.now().uptimeNanoseconds) { p, n in
            writeAll(fd: 1, data: p, count: n * MemoryLayout<Float>.size)
        }
        if !ok {
            // 下游（ffmpeg）已退出：置位并交给主线程清理
            writeFailedFlag.pointee = true
            DispatchQueue.main.async { cleanupAndExit(0) }
        }
    }

    // 写到墙钟 now 应有的帧数；sink 返回 false 表示下游已关闭。selftest 用合成时间驱动它。
    func pump(now: UInt64, sink: (UnsafePointer<Float>, Int) -> Bool) -> Bool {
        let due = Int(Double(now - originNs) * rate / 1e9)
        while written < due {
            let n = min(cap, due - written)
            out.update(repeating: 0, count: n)
            for s in sources {
                s.pull(n, into: tmp, now: now)
                for i in 0..<n { out[i] += tmp[i] }
            }
            for i in 0..<n { out[i] = max(-1.0, min(1.0, out[i])) }
            if !sink(out, n) { return false }
            written += n
        }
        if now >= nextMeasureNs {
            nextMeasureNs = now + Self.measureNs
            for s in sources { s.measure(now: now) }
        }
        if now >= nextReportNs {
            nextReportNs = now + Self.reportNs
            for s in sources { s.reportIfChanged() }
        }
        return true
    }

    func logSummary() {
        for s in sources { s.log(s.summaryLine()) }
    }
}

// 一个正在放声音的进程。
// id：App 用 bundle ID，命令行进程没有 bundle ID 就用可执行文件名（再没有才记 pid:N），
//     zero_alert_ignore 名单按它匹配；
// name：所属主 App 的显示名（Chrome 的 helper 子进程取「Google Chrome」），取不到为 nil。
struct PlayingApp: Equatable {
    let id: String
    let name: String?
    // 给人看的写法：「显示名 (id)」；没有显示名、或显示名就是 id 时只写 id
    func display(_ format: String = "{name} ({id})") -> String {
        guard let n = name, !n.isEmpty, n != id else { return id }
        return format.replacingOccurrences(of: "{name}", with: n).replacingOccurrences(of: "{id}", with: id)
    }
    static func == (a: PlayingApp, b: PlayingApp) -> Bool { a.id == b.id }
}

// 除本进程外，正在往外放声音的进程。静音报警和零段日志用它说明「是谁在放」。
@available(macOS 14.4, *)
func playingProcesses() -> [PlayingApp] {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyProcessObjectList,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    let sysObj = AudioObjectID(kAudioObjectSystemObject)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(sysObj, &addr, 0, nil, &size) == noErr else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(sysObj, &addr, 0, nil, &size, &ids) == noErr else { return [] }
    let me = getpid()
    var out: [PlayingApp] = []
    for id in ids {
        var pid: pid_t = 0
        var running: UInt32 = 0
        var sz = UInt32(MemoryLayout<pid_t>.size)
        addr.mSelector = kAudioProcessPropertyPID
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, &pid) == noErr, pid != me else { continue }
        sz = UInt32(MemoryLayout<UInt32>.size)
        addr.mSelector = kAudioProcessPropertyIsRunningOutput
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, &running) == noErr, running != 0 else { continue }
        addr.mSelector = kAudioProcessPropertyBundleID
        var bid: CFString? = nil
        sz = UInt32(MemoryLayout<CFString?>.size)
        let st = withUnsafeMutablePointer(to: &bid) {
            AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, $0)
        }
        let path = executablePath(pid)
        let exe = path.map { ($0 as NSString).lastPathComponent }.flatMap { $0.isEmpty ? nil : $0 }
        let appID = (st == noErr ? bid as String? : nil).flatMap { $0.isEmpty ? nil : $0 } ?? exe ?? "pid:\(pid)"
        let app = PlayingApp(id: appID, name: path.flatMap(appDisplayName(forExecutable:)))
        if !out.contains(app) { out.append(app) }
    }
    return out
}

func executablePath(_ pid: pid_t) -> String? {
    var buf = [CChar](repeating: 0, count: 4096)
    guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
    let path = String(cString: buf)
    return path.isEmpty ? nil : path
}

// 可执行文件所属主 App 的显示名：取路径里最外层的 .app（helper 子进程装在主 App 的
// Contents/Frameworks/… 里面），读它的 CFBundleDisplayName / CFBundleName，读不到就用
// 文件夹名；不在任何 .app 里（命令行程序）返回 nil。按路径缓存（只在主队列调用）。
var appNameCache: [String: String?] = [:]
func appDisplayName(forExecutable path: String) -> String? {
    if let hit = appNameCache[path] { return hit }
    let comps = (path as NSString).pathComponents
    var name: String? = nil
    if let i = comps.firstIndex(where: { $0.hasSuffix(".app") }) {
        if let b = Bundle(path: NSString.path(withComponents: Array(comps[0...i]))) {
            for key in ["CFBundleDisplayName", "CFBundleName"] {
                if let v = (b.localizedInfoDictionary?[key] ?? b.infoDictionary?[key]) as? String, !v.isEmpty {
                    name = v
                    break
                }
            }
        }
        if name == nil {
            let base = (comps[i] as NSString).deletingPathExtension
            name = base.isEmpty ? nil : base
        }
    }
    appNameCache[path] = name
    return name
}

// 报警通知文案：meetap 传进来的模板里 {apps} 换成在放声音的 App。每个 App 的写法和
// 分隔符也由 meetap 按当前语言传入（中文「Google Chrome（com.google.Chrome.helper）、afplay」）
func zeroAlertMessage(_ template: String, _ apps: [PlayingApp],
                      format: String = "{name} ({id})", sep: String = ", ") -> String {
    template.replacingOccurrences(of: "{apps}", with: apps.map { $0.display(format) }.joined(separator: sep))
}

// MARK: - tap 一路的零段记账与静音报警
// 每秒喂一个观察：这一秒 tap 有没有回调（cb）、有没有交出非零样本、有没有别的进程在放声音。
// - 记账：连续零秒达到 spanMinSec 记一个零段开始（时刻取第一个零秒），出现非零样本记结束；
//   不管有没有声音在放都记，playing= / cb= 写明这段里各有几秒，以后统计得出故障有多常见。
// - 报警：同一零段里累计 alertPlayingSec 秒「有声音在放」就报一次（开会前提前开录、
//   什么都没在放时不报）。12:01 那场是「回调照常、数据全零」，录到第 19 分钟才坏。
// - 忽略名单（zero_alert_ignore）：有的 App 一直开着输出流、放的却是静音（实测 Amazon
//   WorkSpaces），不排除就会每次提前开录都误报。名单里的进程不算「有声音在放」，日志照记。
// - 试录也静音（StaleProbe 另起的新 tap 同样听不到）时推迟到 alertAfterSilentProbeSec 秒：
//   多半是冷场。飞书不说话时放的就是纯零，11-28 一场 3 小时 48 分的会按 20 秒报了 19 次、
//   全是误报（最长冷场 117 秒）；所有 tap 一起坏（如授权失效）仍会在 3 分钟内报。
// 不碰音频设备，test/zero-guard-selftest.sh 用合成的逐秒序列验它。
final class ZeroGuard {
    static let spanMinSec = 3
    static let alertPlayingSec = 20
    static let alertAfterSilentProbeSec = 180

    struct Tick {
        let cb: Bool          // 这一秒 tap 有没有回调
        let nonzero: Bool     // 这一秒 tap 有没有交出非零样本
        let playing: [PlayingApp]     // 这一秒在放声音的进程（只在零秒时才查；不含忽略名单里的）
        var ignored: [PlayingApp] = []  // 这一秒在放声音、但在忽略名单里的进程
        let wall: Date        // 这一秒窗口结束的墙钟时刻
        let rel: Double       // 相对开录的秒数（窗口结束）
    }

    private let log: (String) -> Void
    private let alert: ([PlayingApp]) -> Void
    private var zeroRun = 0, playingSec = 0, cbSec = 0
    private var startWall = Date(), startRel = 0.0
    private var inSpan = false, alerted = false
    private var silentProbe = false   // 本零段里试录过、新 tap 也没听到
    private var apps: [PlayingApp] = [], ignoredApps: [PlayingApp] = []
    private let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    init(log: @escaping (String) -> Void, alert: @escaping ([PlayingApp]) -> Void) {
        self.log = log; self.alert = alert
    }

    private func at(_ wall: Date, _ rel: Double) -> String {
        String(format: "at %@ (+%.0fs)", fmt.string(from: wall), rel)
    }

    func feed(_ t: Tick) {
        guard !t.nonzero else {
            if inSpan { end(wall: t.wall.addingTimeInterval(-1), rel: t.rel - 1, note: "") }
            zeroRun = 0; inSpan = false; alerted = false; silentProbe = false
            return
        }
        if zeroRun == 0 {
            startWall = t.wall.addingTimeInterval(-1); startRel = t.rel - 1
            playingSec = 0; cbSec = 0; apps = []; ignoredApps = []; silentProbe = false
        }
        zeroRun += 1
        if t.cb { cbSec += 1 }
        if !t.playing.isEmpty {
            playingSec += 1
            for a in t.playing where !apps.contains(a) { apps.append(a) }
        }
        for a in t.ignored where !ignoredApps.contains(a) { ignoredApps.append(a) }
        if !inSpan && zeroRun >= Self.spanMinSec {
            inSpan = true
            log("TAP_ZERO_START \(at(startWall, startRel)) cb=\(cbSec > 0 ? "yes" : "no")")
        }
        let need = silentProbe ? Self.alertAfterSilentProbeSec : Self.alertPlayingSec
        if inSpan && !alerted && playingSec >= need {
            alerted = true
            log("TAP_ZERO_ALERT \(at(t.wall, t.rel)) playing=\(playingSec)s apps=\(Self.list(apps))\(ignoredPart)"
                + (silentProbe ? " probe=silent" : ""))
            alert(apps)
        }
    }

    // 本零段里试录的新 tap 也没听到：报警推迟到 alertAfterSilentProbeSec
    func probeHeardNothing() { if zeroRun > 0 { silentProbe = true } }

    // 进程退出时补记还没结束的零段
    func finish(wall: Date, rel: Double) {
        if inSpan { end(wall: wall, rel: rel, note: " (still zero at exit)") }
        inSpan = false
    }

    private func end(wall: Date, rel: Double, note: String) {
        let dur = max(0, rel - startRel)
        let appsPart = apps.isEmpty ? "" : " apps=\(Self.list(apps))"
        log(String(format: "TAP_ZERO_END %@ dur=%.0fs playing=%ds cb=%ds%@%@%@",
                   at(wall, rel), dur, playingSec, cbSec, appsPart, ignoredPart, note))
    }

    private var ignoredPart: String {
        ignoredApps.isEmpty ? "" : " ignored=\(Self.list(ignoredApps))"
    }

    // 日志里的 App 列表：「Google Chrome (com.google.Chrome.helper), afplay」
    static func list(_ apps: [PlayingApp]) -> String { apps.map { $0.display() }.joined(separator: ", ") }
}

// MARK: - 僵死 tap：常驻试录，听到就换新
// 11-28 实录：飞书开麦让系统重启了耳机输出的 IO，之后旧 tap 回调照常、数据全零整整 639 秒，
// 同一时刻新建的 tap 却录得到。不能一见全零就重建——会议 App 不说话时放的本来就是纯零，
// 而默认输出切换后重建的 tap 反而录不到固定往原设备放音的 App。所以另起一个试录 tap
// （只量电平、不进录音）挂着：同一秒里试录听到了、旧 tap 还是零，才证明旧 tap 僵死，试录转正。
// 试录常驻、不是听几秒就拆：会议里一段发言常常不到 8 秒，「隔一阵试一次」会一次次落在冷场里，
// 11-28 夜里的真机场景测试（8 秒发言和冷场交替）按那种做法丢了 43 秒发言。
// - 零段里「有回调、有名单外的 App 在放」累计 firstSec 秒，起试录
// - 试录听满 listenSec 秒还没声：告诉静音报警推迟（多半是冷场），试录接着听
// - 每 refreshSec 秒把试录换一个新的：防试录自己也碰上同样的事
// - 连续 idleSec 秒没有名单外的 App 在放：拆掉试录（没东西可听），之后重新累计
// - 旧 tap 出现非零样本：拆掉试录，从头算
// 只做判断、不碰设备，test/zero-guard-selftest.sh 用合成的逐秒序列验它。
final class StaleProbe {
    static let firstSec = 8
    static let listenSec = 3
    static let refreshSec = 30
    static let idleSec = 10
    static let retrySec = 15      // 试录建不起来：再累计这么多秒重试

    enum Action: Equatable {
        case none
        case start          // 起一个试录 tap
        case swap           // 试录听到了、旧 tap 还是零：试录转正
        case silent         // 试录听满 listenSec 秒还没声：报警推迟（试录不拆）
        case refresh        // 换一个新的试录 tap
        case idle           // 没有 App 在放了：拆掉试录
        case mainResumed    // 试录期间旧 tap 自己出了数据：拆掉试录
    }

    private var evidence = 0          // 本零段里、试录之外「有回调、有声音在放」的秒数
    private var nextAt = StaleProbe.firstSec
    private(set) var probing = false
    private var listened = 0, notPlaying = 0, silentSent = false

    // 每秒一次。mainNonzero：旧 tap 这一秒交出了非零样本；probeHeard：试录 tap 这一秒听到了
    func tick(cb: Bool, mainNonzero: Bool, playing: Bool, probeHeard: Bool) -> Action {
        if mainNonzero {
            let was = probing
            reset()
            return was ? .mainResumed : .none
        }
        if probing {
            if probeHeard { reset(); return .swap }
            listened += 1
            notPlaying = playing ? 0 : notPlaying + 1
            if notPlaying >= Self.idleSec { reset(); return .idle }
            if !silentSent && listened >= Self.listenSec { silentSent = true; return .silent }
            if listened % Self.refreshSec == 0 { return .refresh }
            return .none
        }
        if cb && playing { evidence += 1 }
        guard evidence >= nextAt else { return .none }
        probing = true; listened = 0; notPlaying = 0; silentSent = false
        return .start
    }

    // 试录 tap 没建起来：再累计 retrySec 秒重试
    func probeFailed() { probing = false; nextAt = evidence + Self.retrySec }

    // 非零样本出现、换新、或 tap 另外被重建：从头算
    func reset() {
        evidence = 0; nextAt = Self.firstSec
        probing = false; listened = 0; notPlaying = 0; silentSent = false
    }
}

// 除本进程外，是否有进程正在往外放声音。用来区分「系统本来就没声音」
// 和「有声音但 tap 回调没触发（卡死）」。设备级的 IsRunningSomewhere 不行：
// 输入输出同一设备的 USB 耳机，本进程开麦克风就会让它显示 running。
@available(macOS 14.4, *)
func otherProcessPlaying() -> Bool {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyProcessObjectList,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    let sysObj = AudioObjectID(kAudioObjectSystemObject)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(sysObj, &addr, 0, nil, &size) == noErr else { return false }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(sysObj, &addr, 0, nil, &size, &ids) == noErr else { return false }
    let me = getpid()
    for id in ids {
        var pid: pid_t = 0
        var running: UInt32 = 0
        var sz = UInt32(MemoryLayout<pid_t>.size)
        addr.mSelector = kAudioProcessPropertyPID
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, &pid) == noErr, pid != me else { continue }
        sz = UInt32(MemoryLayout<UInt32>.size)
        addr.mSelector = kAudioProcessPropertyIsRunningOutput
        if AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, &running) == noErr, running != 0 {
            return true
        }
    }
    return false
}

// MARK: - Process Tap 捕获（macOS 14.4+）

struct TapError: Error { let message: String; init(_ m: String) { message = m } }

// 试录 tap 的开关和电平（IO 回调与主队列共用）。live=false 时回调只量峰值、不写 ring、
// 不碰全局电平表和看门狗计数；转正（live=true）后才跟正常 tap 一样往录音里写。
final class TapGate {
    var live: Bool
    private let lock = NSLock()
    private var peak: Float = 0
    init(live: Bool) { self.live = live }
    func note(_ p: Float) { lock.lock(); if p > peak { peak = p }; lock.unlock() }
    // 取出并清零自上次以来的峰值
    func takePeak() -> Float { lock.lock(); defer { lock.unlock() }; let p = peak; peak = 0; return p }
}

@available(macOS 14.4, *)
final class TapCapture {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var running = false
    private let ioQueue = DispatchQueue(label: "meetap.audio-tap.io")
    // 系统音那一路：本回调写入其 ring，OutputWriter 读出。重建 tap 时沿用同一路。
    private let source: Source
    private var rateListener: AudioObjectPropertyListenerBlock?
    private var resampler: LinearResampler?
    // standby = 试录 tap：建好就跑，但只量电平，等 goLive() 转正才写进录音
    let gate: TapGate
    // 故障注入只作用于开录时建的第一个 tap（或 MEETAP_TAP_FAULT_ZERO_ALL=1 时全部）
    private let faulty: Bool

    init(source: Source, standby: Bool = false) {
        self.source = source
        gate = TapGate(live: !standby)
        faulty = tapInstanceCount == 0 || faultZeroAllTaps
        tapInstanceCount += 1
    }

    // 试录 tap 转正：挂上这一路的 resampler，之后回调写进录音。调用方先拆掉旧 tap，
    // 免得两个 tap 同时往一个 ring 里写。
    func goLive() {
        guard !gate.live, let rs = resampler else { return }
        source.attach(rs)
        gate.live = true
    }

    // IO 回调实际交付的采样率（aggregate device 的标称率），重采样以此为准
    private(set) var sampleRate: Float64 = 0
    private(set) var channels: UInt32 = 1

    // 读取 tap 的实际流格式（采样率跟随被 tap 的设备，不能写死 48000）
    private func readTapFormat() -> AudioStreamBasicDescription? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &asbd) == noErr else { return nil }
        return asbd
    }

    func start() throws {
        // 1. 默认输出设备（tap 监听目标）
        guard let outDev = defaultOutputDevice(), let outUID = deviceUID(outDev) else {
            throw TapError("cannot get default output device")
        }

        // 2. 创建 mono global tap（排除进程列表为空 = 捕获全部系统音）
        //    mono 全局 tap 对系统音捕获更可靠（meetily 验证）
        let desc = CATapDescription(monoGlobalTapButExcludeProcesses: [])
        desc.name = "meetap-tap"
        desc.isPrivate = true
        var tid = AudioObjectID(kAudioObjectUnknown)
        var st = AudioHardwareCreateProcessTap(desc, &tid)
        guard st == noErr, tid != kAudioObjectUnknown else {
            throw TapError("AudioHardwareCreateProcessTap failed (status \(st))")
        }
        tapID = tid

        if let asbd = readTapFormat() {
            sampleRate = asbd.mSampleRate
            channels = asbd.mChannelsPerFrame
        } else {
            // 兜底：跟随默认输出设备
            sampleRate = nominalSampleRate(outDev) ?? 48000
            channels = 1
        }

        // 3. 创建 aggregate device —— 关键防回声结构（meetily 血泪教训）：
        //    只放 tap_list，绝不放 sub_device_list（同时放会把系统音捕获两次 → 回声）。
        //    main_sub_device 仍需设为输出设备 UID（告诉系统 tap 跟随哪个设备）。
        let aggUID = UUID().uuidString
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "meetap-audio-tap",
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceMainSubDeviceKey: outUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            // 注意：这里刻意没有 kAudioAggregateDeviceSubDeviceListKey
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: desc.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true,
                ]
            ],
        ]
        var aggID = AudioObjectID(kAudioObjectUnknown)
        st = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggID)
        guard st == noErr, aggID != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
            throw TapError("AudioHardwareCreateAggregateDevice failed (status \(st))")
        }
        aggregateID = aggID

        // IO proc 挂在 aggregate 上，按 aggregate 的标称率交付（tap 经漂移补偿重采样进来）。
        // 实测 AirPods 通话模式下输出设备降到 24k，tap 与 aggregate 仍是 48k。
        if let aggRate = nominalSampleRate(aggID), aggRate > 0 {
            if aggRate != sampleRate {
                fputs("NOTE: tap format \(Int(sampleRate)) != aggregate \(Int(aggRate)), using aggregate\n", stderr)
            }
            sampleRate = aggRate
        }

        // 闭包外捕获为局部量，避免回调隐式捕获 self、也保证实时线程零分配。
        let ring = source.ring
        let rs = LinearResampler(inRate: sampleRate, outRate: source.outRate)
        resampler = rs
        let gate = self.gate, faulty = self.faulty

        // 4. IO proc：系统音重采样到输出采样率后写进 ring，不碰 stdout（由 OutputWriter 写出）。
        //    mono tap → 单 buffer Float32。
        var pid: AudioDeviceIOProcID?
        st = AudioDeviceCreateIOProcIDWithBlock(&pid, aggregateID, ioQueue) {
            _, inInputData, _, _, _ in
            if writeFailedFlag.pointee { return }
            let abl = UnsafeMutableAudioBufferListPointer(
                UnsafeMutablePointer(mutating: inInputData))
            guard abl.count > 0 else { return }
            let buf = abl[0]
            guard let data = buf.mData, buf.mDataByteSize > 0 else { return }
            let n = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
            let fp = data.assumingMemoryBound(to: Float.self)
            let stride = max(1, Int(buf.mNumberChannels))
            let now = DispatchTime.now().uptimeNanoseconds
            if faulty && faultZeroFromNs != 0 && now >= faultZeroFromNs && now < faultZeroUntilNs {
                fp.update(repeating: 0, count: n)   // 故障注入：数据清零、回调照常
            }
            // 电平表：记录本窗口系统音峰值 + 平方和（RMS 用）
            var peak: Float = 0
            var sumsq: Double = 0
            for i in 0..<n {
                let v = fp[i]; let a = abs(v)
                if a > peak { peak = a }
                sumsq += Double(v) * Double(v)
            }
            // 试录 tap：只报峰值给看门狗，不进录音、不动电平表和零段计数
            guard gate.live else { gate.note(peak); return }
            meterLock.lock()
            if peak > meterPeak { meterPeak = peak }
            meterSumSq += sumsq; meterCount += n
            if peak > zgPeak { zgPeak = peak }
            zgCallbacks += 1
            tapLastNs = now
            if tapFirstNs == 0 { tapFirstNs = now }
            meterLock.unlock()
            // ring 满时自动丢最旧样本（写线程被阻塞的极端情况），不阻塞回调
            rs.process(fp, frames: n / stride, stride: stride, into: ring, nowNs: now)
        }
        guard st == noErr, let createdPid = pid else {
            cleanup()
            throw TapError("AudioDeviceCreateIOProcIDWithBlock failed (status \(st))")
        }
        procID = createdPid
        if gate.live { source.attach(rs) }
        rateListener = addRateListener(aggregateID, rs, tag: "TAP", queue: ioQueue)

        // 5. 启动采集
        st = AudioDeviceStart(aggregateID, procID)
        guard st == noErr else {
            cleanup()
            throw TapError("AudioDeviceStart failed (status \(st))")
        }
        running = true
    }

    // 显式销毁所有 CoreAudio 对象（防残留；进程被 kill -9 时系统也会兜底回收）
    func cleanup() {
        if running, let p = procID {
            AudioDeviceStop(aggregateID, p)
            running = false
        }
        removeRateListener(aggregateID, rateListener, queue: ioQueue); rateListener = nil
        if let p = procID {
            AudioDeviceDestroyIOProcID(aggregateID, p)
            procID = nil
        }
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }
}

// 全局 capture 引用，供信号处理/异常路径统一清理
var activeCapture: AnyObject? = nil
// 正在试录的 tap（僵死检测用，平时为 nil）和整场的试录 / 换新次数（退出时记一行）
var activeProbe: AnyObject? = nil
var staleProbeCount = 0, staleRefreshCount = 0, staleSwapCount = 0

func cleanupAndExit(_ code: Int32) -> Never {
    if #available(macOS 14.4, *) {
        (activeCapture as? TapCapture)?.cleanup()
        (activeProbe as? TapCapture)?.cleanup()
    }
    activeMic?.cleanup()
    activeWriter?.logSummary()
    fputs("TAP_STALE_SUMMARY probes=\(staleProbeCount) refreshes=\(staleRefreshCount) swaps=\(staleSwapCount)\n", stderr)
    let rel = Double(DispatchTime.now().uptimeNanoseconds &- recLaunchNs) / 1e9
    activeZeroGuard?.finish(wall: Date(), rel: rel)
    exit(code)
}

// MARK: - 子命令实现

func runTapSupported() -> Never {
    let v = ProcessInfo.processInfo.operatingSystemVersion
    let versionOK = v.majorVersion > 14 || (v.majorVersion == 14 && v.minorVersion >= 4)
    guard versionOK else {
        print("unsupported: macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion) < 14.4")
        exit(1)
    }
    if #available(macOS 14.4, *) {
        // API 可用性探测：确认能拿到默认输出设备（tap 创建留到 tap-start，避免提前弹权限框）
        guard defaultOutputDevice() != nil else {
            print("unsupported: no default output device")
            exit(1)
        }
        print("yes")
        exit(0)
    } else {
        print("unsupported: binary built without macOS 14.4 Process Tap API")
        exit(1)
    }
}

func runTapRate() -> Never {
    guard let dev = defaultOutputDevice(), let rate = nominalSampleRate(dev) else {
        fputs("Error: cannot get default output device sample rate\n", stderr)
        exit(1)
    }
    print(Int(rate))
    exit(0)
}

// tap-format：打印 Process Tap 的【实际】采样率（Hz），仅供诊断。
// tap-rate 读默认输出设备的“标称采样率”，tap-format 读 tap 自身的流格式
// (kAudioTapPropertyFormat)，两者在蓝牙通话模式下不相等（输出设备 24k、tap 48k）。
// tap-start 的输出采样率由 --output-rate 决定、内部重采样，不依赖这两个值。
func runTapFormat() -> Never {
    guard #available(macOS 14.4, *) else {
        fputs("Error: Process Tap requires macOS 14.4+\n", stderr)
        exit(1)
    }
    guard defaultOutputDevice() != nil else {
        fputs("Error: cannot get default output device\n", stderr)
        exit(1)
    }
    let desc = CATapDescription(monoGlobalTapButExcludeProcesses: [])
    desc.name = "meetap-tap-probe"
    desc.isPrivate = true
    var tid = AudioObjectID(kAudioObjectUnknown)
    let st = AudioHardwareCreateProcessTap(desc, &tid)
    guard st == noErr, tid != kAudioObjectUnknown else {
        fputs("Error: AudioHardwareCreateProcessTap failed (status \(st))\n", stderr)
        exit(1)
    }
    defer { AudioHardwareDestroyProcessTap(tid) }

    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioTapPropertyFormat,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var asbd = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    guard AudioObjectGetPropertyData(tid, &addr, 0, nil, &size, &asbd) == noErr,
          asbd.mSampleRate > 0 else {
        fputs("Error: cannot read tap format\n", stderr)
        exit(1)
    }
    print(Int(asbd.mSampleRate))
    exit(0)
}

var activeMic: MicCapture? = nil
var activeWriter: OutputWriter? = nil
var tapWatchdog: DispatchSourceTimer? = nil
var activeZeroGuard: ZeroGuard? = nil
var recLaunchNs: UInt64 = 0

// 静音报警：弹系统通知（文案由 meetap 按当前语言传进来）。osascript 的输入输出全部丢弃，
// 不等它结束——通知弹不出来也不能卡住录音。
func notifyZero(_ text: String) {
    let esc = text.replacingOccurrences(of: "\\", with: "\\\\")
                  .replacingOccurrences(of: "\"", with: "\\\"")
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", "display notification \"\(esc)\" with title \"MeeTap\""]
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try? p.run()
}

// MARK: - 出事自动留证（--evidence-dir）
// tap 僵死换新、麦克风断流、静音报警、tap 重建时，把当时所有带音频 IO 的进程和前 3 分钟的系统日志
// （coreaudiod、本进程、那些进程）写进会话的 .meetap/evidence-<时刻>-<事件>.log。
// 根因在 coreaudiod 里、按需复现不出来（11-28 七个合成实验都没复现），只能靠下一次现场。
// 每 60 秒最多一份、每场最多 6 份；log show 在后台跑，不等它、不拖录音。
var evidenceDir: String? = nil
var evidenceCount = 0
var evidenceLastNs: UInt64 = 0

struct AudioProcInfo { let pid: pid_t; let id: String; let input: Bool; let output: Bool }

// 所有进程对象的音频 IO 状态（含本进程）
@available(macOS 14.4, *)
func audioProcessSnapshot() -> [AudioProcInfo] {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyProcessObjectList,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    let sysObj = AudioObjectID(kAudioObjectSystemObject)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(sysObj, &addr, 0, nil, &size) == noErr else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(sysObj, &addr, 0, nil, &size, &ids) == noErr else { return [] }
    func u32(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> UInt32 {
        var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                                           mElement: kAudioObjectPropertyElementMain)
        var v: UInt32 = 0; var sz = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &sz, &v) == noErr ? v : 0
    }
    return ids.compactMap { id in
        var a = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID, mScope: kAudioObjectPropertyScopeGlobal,
                                           mElement: kAudioObjectPropertyElementMain)
        var pid: pid_t = 0; var sz = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &sz, &pid) == noErr else { return nil }
        a.mSelector = kAudioProcessPropertyBundleID
        var bid: CFString? = nil; sz = UInt32(MemoryLayout<CFString?>.size)
        let st = withUnsafeMutablePointer(to: &bid) { AudioObjectGetPropertyData(id, &a, 0, nil, &sz, $0) }
        let name = (st == noErr ? bid as String? : nil).flatMap { $0.isEmpty ? nil : $0 }
            ?? executablePath(pid).map { ($0 as NSString).lastPathComponent } ?? "pid:\(pid)"
        return AudioProcInfo(pid: pid, id: name, input: u32(id, kAudioProcessPropertyIsRunningInput) != 0,
                             output: u32(id, kAudioProcessPropertyIsRunningOutput) != 0)
    }
}

@available(macOS 14.4, *)
func captureEvidence(_ event: String, _ note: String) {
    guard let dir = evidenceDir, evidenceCount < 6 else { return }
    let now = DispatchTime.now().uptimeNanoseconds
    guard evidenceLastNs == 0 || now - evidenceLastNs > 60_000_000_000 else { return }
    evidenceLastNs = now
    evidenceCount += 1
    let f = DateFormatter(); f.dateFormat = "HHmmss"
    let path = "\(dir)/evidence-\(f.string(from: Date()))-\(event).log"
    let procs = audioProcessSnapshot()
    var head = "event=\(event) at \(Date()) (+\(String(format: "%.0f", Double(now &- recLaunchNs) / 1e9))s): \(note)\n"
    head += "# audio processes: pid in out id（本进程 pid \(getpid())）\n"
    for p in procs where p.input || p.output || p.pid == getpid() {
        head += "\(p.pid) \(p.input ? "in" : "-") \(p.output ? "out" : "-") \(p.id)\n"
    }
    head += "# log show --last 3m（coreaudiod、本进程、上面这些进程）\n"
    guard FileManager.default.createFile(atPath: path, contents: head.data(using: .utf8)),
          let fh = FileHandle(forWritingAtPath: path) else { return }
    fh.seekToEndOfFile()
    let pids = Set([getpid()] + procs.filter { $0.input || $0.output }.map(\.pid))
    let pred = "(process == \"coreaudiod\" AND NOT eventMessage CONTAINS \"ExclaveRecordingStateHandler\") OR "
        + pids.sorted().map { "processID == \($0)" }.joined(separator: " OR ")
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/log")
    proc.arguments = ["show", "--style", "compact", "--last", "3m", "--predicate", pred]
    proc.standardInput = FileHandle.nullDevice
    proc.standardOutput = fh
    proc.standardError = fh
    proc.qualityOfService = .background
    do { try proc.run(); fputs("EVIDENCE \(event) -> \(path)\n", stderr) } catch {
        fputs("EVIDENCE \(event) failed (\(error))\n", stderr)
    }
}

func runTapStart(duration: Double?, levelFile: String?, micLevelFile: String?, withMic: Bool,
                 outputRate: Double, zeroAlertText: String?, zeroAlertIgnore: Set<String>,
                 zeroAlertAppFormat: String, zeroAlertAppSep: String) -> Never {
    guard #available(macOS 14.4, *) else {
        fputs("Error: Process Tap requires macOS 14.4+\n", stderr)
        exit(1)
    }

    writeFailedFlag.pointee = false
    signal(SIGPIPE, SIG_IGN)  // 管道断开由 write 返回 EPIPE 处理，不让信号杀进程
    // 录音时间轴零点：输出从这一刻起按墙钟出帧（设备初始化期间的空档也算在录音时长里）
    let launchNs = DispatchTime.now().uptimeNanoseconds
    recLaunchNs = launchNs

    // 故障注入开关（只用于验证零段日志和静音报警，见 faultZeroFromNs）
    let env = ProcessInfo.processInfo.environment
    if let a = env["MEETAP_TAP_FAULT_ZERO_AFTER"].flatMap(Double.init), a >= 0 {
        faultZeroFromNs = launchNs + UInt64(a * 1e9) + 1
        var forPart = ""
        if let f = env["MEETAP_TAP_FAULT_ZERO_FOR"].flatMap(Double.init), f > 0 {
            faultZeroUntilNs = faultZeroFromNs + UInt64(f * 1e9)
            forPart = String(format: " for %.0fs", f)
        }
        faultZeroAllTaps = env["MEETAP_TAP_FAULT_ZERO_ALL"] == "1"
        fputs(String(format: "FAULT_INJECT tap data zeroed from +%.0fs%@ (%@)\n", a, forPart,
                     faultZeroAllTaps ? "all taps" : "first tap only"), stderr)
    }

    if let m = env["MEETAP_MIC_FAULT_STALL_AFTER"].flatMap(Double.init), m > 0 {
        faultMicStallFromNs = launchNs + UInt64(m * 1e9)
        fputs(String(format: "FAULT_INJECT mic stalls from +%.0fs (first mic only)\n", m), stderr)
    }

    // 装配：tap、麦克风各一路（Source），各自重采样到 outputRate 写进自己的 ring；
    // OutputWriter 按墙钟取数混音写 stdout。写线程等 tap 起来才启动：tap 起不来就
    // 不出一个字节直接退出，让 meetap 的健康探测照常判失败、重试。启动后先补齐
    // 从 launchNs 到此刻的空档（设备初始化期间），时长仍从启动时刻算。
    let ringCap = Int(outputRate) * 2  // 2s
    let sysSource = Source(name: "tap", ring: AudioRing(capacity: ringCap), outRate: outputRate)
    let micSource = withMic ? Source(name: "mic", ring: AudioRing(capacity: ringCap), outRate: outputRate) : nil
    let writer = OutputWriter(rate: outputRate, sources: [sysSource] + (micSource.map { [$0] } ?? []),
                              originNs: launchNs)
    activeWriter = writer

    // 麦克风失败不致命：降级为纯系统音，会议不能不录
    func startMic(_ ms: Source) {
        let mic = MicCapture(source: ms)
        do {
            try mic.start()
            activeMic = mic
            fputs("MIC=on rate=\(Int(mic.sampleRate)) device=\(deviceName(mic.deviceID))\n", stderr)
            if mic.sampleRate != outputRate {
                fputs("RESAMPLE mic \(Int(mic.sampleRate)) -> \(Int(outputRate))\n", stderr)
            }
        } catch {
            mic.cleanup()
            activeMic = nil
            fputs("MIC=off (\(error))\n", stderr)
        }
    }
    if let ms = micSource { startMic(ms) }

    let capture = TapCapture(source: sysSource)
    activeCapture = capture
    do {
        try capture.start()
    } catch let err as TapError {
        fputs("Error: \(err.message)\n", stderr)
        cleanupAndExit(1)
    } catch {
        fputs("Error: \(error)\n", stderr)
        cleanupAndExit(1)
    }
    if capture.sampleRate != outputRate {
        fputs("RESAMPLE tap \(Int(capture.sampleRate)) -> \(Int(outputRate))\n", stderr)
    }
    writer.start()

    // 元信息走 stderr（stdout 只有 PCM 数据）。SAMPLE_RATE 即 --output-rate，
    // 调用方给 ffmpeg -ar 用的必须是同一个值。
    fputs("SAMPLE_RATE=\(Int(outputRate))\n", stderr)
    fputs("CHANNELS=1\n", stderr)
    fputs("FORMAT=f32le\n", stderr)

    // 僵死检测的试录 tap（见 StaleProbe）
    let staleProbe = StaleProbe()
    let staleFmt = DateFormatter()
    staleFmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
    func dropProbe() {
        (activeProbe as? TapCapture)?.cleanup()
        activeProbe = nil
    }

    // 重建 tap（看门狗用），沿用同一路 sysSource
    var tapStartNs = DispatchTime.now().uptimeNanoseconds
    func rebuildTap(_ why: String) {
        fputs("TAP_REBUILD (\(why))\n", stderr)
        captureEvidence("tap-rebuild", why)
        dropProbe(); staleProbe.reset()
        (activeCapture as? TapCapture)?.cleanup()
        let c = TapCapture(source: sysSource)
        activeCapture = c
        do {
            try c.start()
            if c.sampleRate != outputRate {
                fputs("RESAMPLE tap \(Int(c.sampleRate)) -> \(Int(outputRate))\n", stderr)
            }
        } catch {
            fputs("Error: tap rebuild failed (\(error))\n", stderr)
        }
        tapStartNs = DispatchTime.now().uptimeNanoseconds
    }

    // 录音途中切输入设备（断开/连上蓝牙耳机、手动改输入）：麦克风跟随默认输入设备。
    // tap 不跟随默认输出重建：实测原 tap 在默认输出改变后照样录到所有进程的声音，
    // 而重建出的新 tap 录不到仍在往原设备放音的进程（如固定输出到耳机的会议 App）。
    // 录音时长不受任何切换影响（墙钟节拍）。
    let sysObj = AudioObjectID(kAudioObjectSystemObject)
    var inAddr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    if let ms = micSource {
        AudioObjectAddPropertyListenerBlock(sysObj, &inAddr, .main) { _, _ in
            guard let dev = defaultInputDevice(), dev != activeMic?.deviceID else { return }
            fputs("MIC_DEVICE_CHANGED -> \(deviceName(dev))\n", stderr)
            activeMic?.cleanup()
            activeMic = nil
            startMic(ms)
        }
    }

    // tap 卡死看门狗：Process Tap 的 IO 回调偶发不启动（AudioDeviceStart 成功却不
    // 喂数据）。有别的进程在放声音、tap 却迟迟没回调，就在进程内重建 tap，录音不断。
    // 重建间隔 3s 起步、每次翻倍、上限 60s，tap 一出数据就恢复 3s。
    var backoffNs: UInt64 = 3_000_000_000
    var restarts = 0
    var tapFirstLogged = false, micFirstLogged = false, micNoDataWarned = false, micStalled = false
    var micRestartAtNs: UInt64 = 0, micBackoffNs: UInt64 = 3_000_000_000, micRestarts = 0
    let zeroGuard = ZeroGuard(log: { fputs($0 + "\n", stderr) },
                              alert: { apps in
                                  if let t = zeroAlertText, !t.isEmpty {
                                      notifyZero(zeroAlertMessage(t, apps, format: zeroAlertAppFormat, sep: zeroAlertAppSep))
                                  }
                                  captureEvidence("tap-zero-alert", "apps=\(ZeroGuard.list(apps))")
                              })
    activeZeroGuard = zeroGuard
    let wd = DispatchSource.makeTimerSource(queue: .main)
    wd.schedule(deadline: .now() + 1, repeating: 1)
    wd.setEventHandler {
        let now = DispatchTime.now().uptimeNanoseconds
        meterLock.lock()
        let last = tapLastNs, tapFirst = tapFirstNs, micFirst = micFirstNs, micLast = micLastNs
        meterLock.unlock()
        // 首次出数据诊断（相对 audio-tap 启动）
        if !tapFirstLogged && tapFirst > 0 {
            tapFirstLogged = true
            fputs("TAP_FIRST_DATA after \((tapFirst - launchNs) / 1_000_000) ms\n", stderr)
        }
        if activeMic != nil && !micFirstLogged && micFirst > 0 {
            micFirstLogged = true
            fputs("MIC_FIRST_DATA after \((micFirst - launchNs) / 1_000_000) ms\n", stderr)
        }
        if activeMic != nil && micFirst == 0 && !micNoDataWarned && now - launchNs > 5_000_000_000 {
            micNoDataWarned = true
            fputs("WARNING: MIC_NO_DATA mic opened but delivered nothing for 5s\n", stderr)
        }
        // 麦克风出过数据后断流：断流/恢复各记一行，断流期间在进程内重开麦克风。
        // 实测蓝牙耳机通话模式下偶发；11-29 飞书会议进程一起来，系统暂停又恢复了本进程的麦克风 IO，
        // 传输线程却没再跑起来，麦克风断了 7 分 15 秒（会议 App 下一次动它才恢复）。
        if let ms = micSource, micFirst > 0 {
            let gapMs = (now - micLast) / 1_000_000
            if !micStalled && gapMs > 2000 {
                micStalled = true
                micRestartAtNs = now
                micBackoffNs = 3_000_000_000
                fputs("WARNING: MIC_STALLED no mic data for \(gapMs) ms (at \((now - launchNs) / 1_000_000) ms)\n", stderr)
                captureEvidence("mic-stall", "no mic data for \(gapMs) ms")
            } else if micStalled && gapMs < 1000 {
                micStalled = false
                fputs("MIC_RESUMED at \((now - launchNs) / 1_000_000) ms\n", stderr)
            }
            if micStalled && now >= micRestartAtNs {
                micRestarts += 1
                fputs("MIC_RESTART \(micRestarts) (stalled \(gapMs) ms)\n", stderr)
                activeMic?.cleanup()
                activeMic = nil
                startMic(ms)
                micRestartAtNs = now + micBackoffNs
                micBackoffNs = min(micBackoffNs * 2, 30_000_000_000)
            }
        }
        // 零段记账 / 静音报警：整场每秒都查（不能照抄下面「出过数据就不管」的条件）
        meterLock.lock()
        let secPeak = zgPeak, secCallbacks = zgCallbacks
        zgPeak = 0; zgCallbacks = 0
        meterLock.unlock()
        let nonzero = secPeak > 0
        let procs = nonzero ? [] : playingProcesses()
        let playing = procs.filter { !zeroAlertIgnore.contains($0.id) }
        let rel = Double(now - launchNs) / 1e9
        zeroGuard.feed(ZeroGuard.Tick(cb: secCallbacks > 0, nonzero: nonzero,
                                      playing: playing,
                                      ignored: procs.filter { zeroAlertIgnore.contains($0.id) },
                                      wall: Date(), rel: rel))

        // 僵死 tap：回调照常、数据全零、有 App 在放 → 试录验证，听到了就换新（见 StaleProbe）
        let probe = activeProbe as? TapCapture
        let probePeak = probe?.gate.takePeak() ?? 0
        let at = String(format: "at %@ (+%.0fs)", staleFmt.string(from: Date()), rel)
        let action = staleProbe.tick(cb: secCallbacks > 0, mainNonzero: nonzero,
                                     playing: !playing.isEmpty, probeHeard: probePeak > 0)
        switch action {
        case .none:
            break
        case .start, .refresh:
            let refresh = action == .refresh
            dropProbe()
            let p = TapCapture(source: sysSource, standby: true)
            do {
                try p.start()
                activeProbe = p
                if refresh {
                    staleRefreshCount += 1
                } else {
                    staleProbeCount += 1
                    fputs("TAP_STALE_PROBE \(at) apps=\(ZeroGuard.list(playing))\n", stderr)
                }
            } catch {
                p.cleanup()
                staleProbe.probeFailed()
                fputs("TAP_STALE_PROBE \(at) failed (\(error))\n", stderr)
            }
        case .swap:
            guard let p = probe else { staleProbe.reset(); break }
            // 先拆旧的再转正，不让两个 tap 同时写一个 ring
            (activeCapture as? TapCapture)?.cleanup()
            p.goLive()
            activeCapture = p
            activeProbe = nil
            staleSwapCount += 1
            tapStartNs = now
            backoffNs = 3_000_000_000
            fputs(String(format: "TAP_STALE_SWAP %@ probe heard peak=%.3f while tap was zero, switched to the new tap\n",
                         at, probePeak), stderr)
            if p.sampleRate != outputRate {
                fputs("RESAMPLE tap \(Int(p.sampleRate)) -> \(Int(outputRate))\n", stderr)
            }
            captureEvidence("tap-stale", "probe heard peak=\(probePeak) while the old tap was zero")
        case .silent:
            // 试录不拆，接着听；只告诉静音报警推迟
            zeroGuard.probeHeardNothing()
            fputs("TAP_STALE_PROBE_SILENT \(at) probe heard nothing either (keeps listening)\n", stderr)
        case .idle:
            dropProbe()
            fputs("TAP_STALE_PROBE_IDLE \(at) nothing playing, probe dropped\n", stderr)
        case .mainResumed:
            dropProbe()
            fputs("TAP_STALE_PROBE_CANCEL \(at) tap resumed on its own\n", stderr)
        }

        if last > tapStartNs { backoffNs = 3_000_000_000; return }
        guard now - tapStartNs > backoffNs, otherProcessPlaying() else { return }
        restarts += 1
        rebuildTap("restart \(restarts): audio playing but tap delivered nothing")
        backoffNs = min(backoffNs * 2, 60_000_000_000)
    }
    wd.resume()
    tapWatchdog = wd

    // SIGINT/SIGTERM → 显式清理后退出（用 DispatchSource，避免在信号处理器里做非安全调用）
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let sigintSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    sigintSrc.setEventHandler { cleanupAndExit(0) }
    sigintSrc.resume()
    let sigtermSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    sigtermSrc.setEventHandler { cleanupAndExit(0) }
    sigtermSrc.resume()

    if let d = duration {
        DispatchQueue.main.asyncAfter(deadline: .now() + d) { cleanupAndExit(0) }
    }

    // 电平表：每 0.4s 写 "峰值dBFS RMSdBFS" 到文件（原子替换，读方不会读到半行）
    if levelFile != nil || micLevelFile != nil {
        func writeLevel(_ path: String, _ peak: Float, _ sumsq: Double, _ count: Int) {
            let peakDb = peak > 0 ? max(-91.0, 20.0 * log10(Double(peak))) : -91.0
            let rms = count > 0 ? (sumsq / Double(count)).squareRoot() : 0
            let rmsDb = rms > 0 ? max(-91.0, 20.0 * log10(rms)) : -91.0
            let line = String(format: "%.1f %.1f\n", peakDb, rmsDb)
            let tmp = path + ".tmp"
            try? line.write(toFile: tmp, atomically: false, encoding: .utf8)
            _ = try? FileManager.default.replaceItemAt(URL(fileURLWithPath: path),
                withItemAt: URL(fileURLWithPath: tmp))
        }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.4, repeating: 0.4)
        timer.setEventHandler {
            meterLock.lock()
            let sysPeak = meterPeak; meterPeak = 0
            let sysSumSq = meterSumSq; meterSumSq = 0
            let sysCount = meterCount; meterCount = 0
            let micPeak = micMeterPeak; micMeterPeak = 0
            let micSumSq = micMeterSumSq; micMeterSumSq = 0
            let micCount = micMeterCount; micMeterCount = 0
            meterLock.unlock()
            if let lf = levelFile { writeLevel(lf, sysPeak, sysSumSq, sysCount) }
            if let mlf = micLevelFile { writeLevel(mlf, micPeak, micSumSq, micCount) }
        }
        timer.resume()
        meterTimer = timer
    }

    dispatchMain()
}

// MARK: - 自检（test/resample-selftest.sh 调用，不碰音频设备）

func runSelftestResample() -> Never {
    let out = 48000.0
    let freq = 440.0, secs = 2.0
    var failures = 0
    func check(_ ok: Bool, _ msg: String) {
        print((ok ? "PASS " : "FAIL ") + msg)
        if !ok { failures += 1 }
    }
    func sine(_ rate: Double, _ n: Int, from start: Int = 0) -> [Float] {
        (0..<n).map { Float(sin(2 * .pi * freq * Double(start + $0) / rate)) }
    }
    // 按不规则批大小（1~1013 帧）喂入，模拟 IO 回调 buffer 大小变化，检验跨批连续
    func feed(_ rs: LinearResampler, _ input: [Float], stride: Int, _ ring: AudioRing) {
        let frames = input.count / stride
        var off = 0, chunk = 37
        input.withUnsafeBufferPointer { p in
            while off < frames {
                let m = min(chunk, frames - off)
                rs.process(p.baseAddress! + off * stride, frames: m, stride: stride, into: ring,
                           nowNs: UInt64(off + 1))
                off += m
                chunk = chunk * 7 % 1013 + 1
            }
        }
    }
    func drain(_ ring: AudioRing) -> [Float] {
        var buf = [Float](repeating: 0, count: ring.available)
        let n = buf.count
        _ = buf.withUnsafeMutableBufferPointer { ring.read(into: $0.baseAddress!, n) }
        return buf
    }
    func maxErr(_ got: [Float]) -> Float {
        let ideal = sine(out, got.count)
        return zip(got, ideal).map { abs($0 - $1) }.max() ?? 0
    }
    let expect = Int(out * secs)

    print("== 重采样 ==")
    // 1) 蓝牙 HFP（8k/16k/24k）、常见 USB/内建（44.1k/48k/96k）等 → 48k：
    //    样本数 = 时长 × 48000（不变速），波形贴合理想 48k 正弦（不变调）
    for inRate in [8000.0, 16000, 22050, 24000, 32000, 44100, 48000, 96000] {
        let ring = AudioRing(capacity: expect + 1024)
        feed(LinearResampler(inRate: inRate, outRate: out), sine(inRate, Int(inRate * secs)), stride: 1, ring)
        let got = drain(ring)
        let err = maxErr(got)
        check(abs(got.count - expect) <= 8 && err < 0.02,
              "\(Int(inRate)) -> 48000: \(got.count) samples (expect \(expect)), max err \(err)")
    }

    // 2) 交错双声道（stride 2）只取首声道
    do {
        let n = Int(24000 * secs)
        let mono = sine(24000, n)
        var stereo = [Float](repeating: 0.9, count: n * 2)
        for i in 0..<n { stereo[i * 2] = mono[i] }
        let ring = AudioRing(capacity: expect + 1024)
        feed(LinearResampler(inRate: 24000, outRate: out), stereo, stride: 2, ring)
        let got = drain(ring)
        let err = maxErr(got)
        check(abs(got.count - expect) <= 8 && err < 0.02,
              "stereo 24000 -> 48000 (first channel): \(got.count) samples, max err \(err)")
    }

    // 3) 录音途中输入采样率改变（24k 一秒 → 16k 一秒）：总时长仍是 2 秒
    do {
        let ring = AudioRing(capacity: expect + 1024)
        let rs = LinearResampler(inRate: 24000, outRate: out)
        feed(rs, sine(24000, 24000), stride: 1, ring)
        rs.inRate = 16000
        feed(rs, sine(16000, 16000, from: 16000), stride: 1, ring)
        let got = drain(ring)
        let peak = got.map { abs($0) }.max() ?? 0
        check(abs(got.count - expect) <= 8 && peak <= 1.0001,
              "rate change 24000 -> 16000 mid-stream: \(got.count) samples (expect \(expect)), peak \(peak)")
    }

    // 4) 墙钟同步仿真：合成时间驱动 OutputWriter.pump，模拟设备按「真实速率」出数据、
    //    按「自报速率」声明，检验输出时长 = 墙钟、音高不变、CLOCK_DRIFT 该响才响
    print("== 墙钟同步仿真（60s）==")
    struct Dev {
        let name: String
        let trueRate: Double          // 设备实际每秒出多少帧
        let declared: Double          // 设备自报（resampler 初始 inRate）
        var startAt = 0.8             // 首次出数据（蓝牙切通话模式要时间）
        var stall: ClosedRange<Double>? = nil
        var burstSec = 0.0            // 首个回调一次性带来的积压（秒）
        var period = 0.02             // 回调周期
    }
    struct SimResult { let out: [Float]; let drift: [(Double, String)]; let stats: [Source.Stats] }
    func simulate(_ devs: [Dev], seconds: Double = 60) -> SimResult {
        let origin: UInt64 = 1_000_000_000
        var simT = 0.0
        var drift: [(Double, String)] = []
        let sources = devs.map { Source(name: $0.name, ring: AudioRing(capacity: Int(out) * 2), outRate: out) }
        let rss = zip(devs, sources).map { d, s -> LinearResampler in
            let r = LinearResampler(inRate: d.declared, outRate: out)
            s.attach(r)
            s.log = { msg in if msg.contains("CLOCK_DRIFT") { drift.append((simT, msg)) } }
            return r
        }
        let writer = OutputWriter(rate: out, sources: sources, originNs: origin)
        var result = [Float](); result.reserveCapacity(Int(out * seconds) + 1)
        var k = [Int](repeating: 0, count: devs.count)       // 下一个回调序号
        var seed: UInt64 = 12345
        func jitter() -> Double {                            // 0~4ms 投递延迟（确定性伪随机）
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 33) / Double(1 << 31) * 0.004
        }
        var buf = [Float](repeating: 0, count: Int(out))
        var tick = 0
        let steps = Int(seconds * 1000)
        for ms in 0...steps {
            simT = Double(ms) / 1000
            for (j, d) in devs.enumerated() {
                while true {
                    let end = d.startAt + Double(k[j] + 1) * d.period   // 本回调覆盖到的真实时刻
                    let deliver = end + jitter()
                    guard deliver <= simT else { break }
                    k[j] += 1
                    if let st = d.stall, st.contains(end) { continue }
                    let from = k[j] == 1 ? end - d.period - d.burstSec : end - d.period
                    let i0 = Int(((from - d.startAt) * d.trueRate).rounded())
                    let i1 = Int(((end - d.startAt) * d.trueRate).rounded())
                    let n = i1 - i0
                    if n <= 0 { continue }
                    for i in 0..<n { buf[i] = Float(sin(2 * .pi * freq * Double(i0 + i) / d.trueRate)) }
                    buf.withUnsafeBufferPointer {
                        rss[j].process($0.baseAddress!, frames: n, stride: 1, into: sources[j].ring,
                                       nowNs: origin + UInt64(deliver * 1e9))
                    }
                }
            }
            if ms % 10 == 0 {
                tick += 1
                _ = writer.pump(now: origin + UInt64(simT * 1e9)) { p, n in
                    result.append(contentsOf: UnsafeBufferPointer(start: p, count: n)); return true
                }
            }
        }
        return SimResult(out: result, drift: drift, stats: sources.map { $0.stats() })
    }
    // 上升过零次数 / 时长 = 频率（补零段最多多数一个过零，误差可忽略）
    func pitch(_ x: [Float], _ a: Double, _ b: Double) -> Double {
        let i0 = Int(a * out), i1 = min(x.count, Int(b * out))
        var c = 0
        for i in (i0 + 1)..<i1 where x[i - 1] < 0 && x[i] >= 0 { c += 1 }
        return Double(c) / (b - a)
    }
    func ms(_ f: Int) -> Int { Int(Double(f) * 1000 / out) }
    let full = Int(out * 60)
    func report(_ label: String, _ r: SimResult, expectDrift: Bool, maxDriftAt: Double = 20,
                pitchFrom: Double = 40, maxPadMs: Int = 30, maxDropMs: Int = 0) {
        let p = pitch(r.out, pitchFrom, 60)
        let pad = r.stats.map { ms($0.pad) }.max() ?? 0
        let drop = r.stats.map { ms($0.drop) }.max() ?? 0
        let driftAt = r.drift.first?.0
        var ok = r.out.count == full && abs(p / freq - 1) < 0.005 && pad <= maxPadMs && drop <= maxDropMs
        ok = ok && (expectDrift ? (driftAt.map { $0 <= maxDriftAt } ?? false) : r.drift.isEmpty)
        let driftDesc = driftAt.map { String(format: "CLOCK_DRIFT@%.0fs", $0) } ?? "无 CLOCK_DRIFT"
        check(ok, String(format: "%@: %d 帧(应 %d) 音高 %.1fHz pad=%dms drop=%dms %@",
                         label, r.out.count, full, p, pad, drop, driftDesc))
    }

    report("AirPods 麦 24k 如实上报", simulate([Dev(name: "mic", trueRate: 24000, declared: 24000)]),
           expectDrift: false)
    report("坏版本：麦 24k 却按 48k 处理（关掉重采样）",
           simulate([Dev(name: "mic", trueRate: 24000, declared: 48000)]),
           expectDrift: true, maxPadMs: 20000)
    report("设备时钟快 0.3%（24072 报 24000）", simulate([Dev(name: "mic", trueRate: 24072, declared: 24000)]),
           expectDrift: false)
    report("设备时钟慢 0.3%（23928 报 24000）", simulate([Dev(name: "mic", trueRate: 23928, declared: 24000)]),
           expectDrift: false)
    report("自报偏差 3%（23280 报 24000）", simulate([Dev(name: "mic", trueRate: 23280, declared: 24000)]),
           expectDrift: true, maxPadMs: 2000, maxDropMs: 2000)
    report("麦克风 20~25s 断流", simulate([Dev(name: "mic", trueRate: 24000, declared: 24000, stall: 20...25)]),
           expectDrift: false)
    do {
        // 录音途中切麦克风设备：0.2s 空档后新设备接上。恢复后应立刻攒回水位、比例回到 1，
        // 不能靠长时间微调比例慢慢补（那会让这一路音高偏一分多钟）
        let r = simulate([Dev(name: "mic", trueRate: 24000, declared: 24000, stall: 45...45.2)])
        report("麦克风 45s 切设备空档 0.2s（短于断流阈值）", r, expectDrift: false, pitchFrom: 47, maxPadMs: 600)
        check(abs(r.stats[0].adjust - 1) < 0.0005, "切设备后比例回到 1（adj=\(r.stats[0].adjust)）")
    }
    report("tap 48k + 麦 16k 同时", simulate([Dev(name: "tap", trueRate: 48000, declared: 48000, period: 512 / 48000),
                                            Dev(name: "mic", trueRate: 16000, declared: 16000)]),
           expectDrift: false)
    report("开麦 3s 后才出数据且首包积压 0.5s",
           simulate([Dev(name: "mic", trueRate: 24000, declared: 24000, startAt: 3, burstSec: 0.5)]),
           expectDrift: false, maxDropMs: 1000)
    do {
        let r = simulate([Dev(name: "tap", trueRate: 48000, declared: 48000, period: 512 / 48000)])
        let adj = r.stats[0].adjust
        check(adj == 1 && r.stats[0].pad == 0 && r.stats[0].drop == 0,
              "tap 48k 稳态走直通（adj=\(adj)，不插值）")
    }

    print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
    exit(failures == 0 ? 0 : 1)
}

// 零段记账 / 静音报警判断逻辑自检（test/zero-guard-selftest.sh 调用，不碰音频设备）。
// 用合成的逐秒序列驱动 ZeroGuard，核对日志行和报警次数。
func runSelftestZeroGuard() -> Never {
    var failures = 0
    func check(_ ok: Bool, _ msg: String) {
        print((ok ? "PASS " : "FAIL ") + msg)
        if !ok { failures += 1 }
    }
    let base = DateFormatter()
    base.dateFormat = "yyyy-MM-dd HH:mm:ss"
    let t0 = base.date(from: "2026-11-18 12:01:07")!
    let teams = PlayingApp(id: "com.microsoft.teams2", name: "Microsoft Teams")
    let workspaces = PlayingApp(id: "com.amazon.workspaces", name: "Amazon WorkSpaces")
    let afplay = PlayingApp(id: "afplay", name: nil)
    // seq: 每个元素是一秒，(cb, nonzero, playing)
    func run(_ seq: [(Bool, Bool, Bool)], finishAt: Int? = nil) -> (lines: [String], alerts: [Int]) {
        var lines: [String] = [], alerts: [Int] = []
        var sec = 0
        let g = ZeroGuard(log: { lines.append($0) }, alert: { _ in alerts.append(sec) })
        for (i, s) in seq.enumerated() {
            sec = i + 1
            g.feed(ZeroGuard.Tick(cb: s.0, nonzero: s.1, playing: s.2 ? [teams] : [],
                                  wall: t0.addingTimeInterval(Double(sec)), rel: Double(sec)))
        }
        if let f = finishAt { g.finish(wall: t0.addingTimeInterval(Double(f)), rel: Double(f)) }
        return (lines, alerts)
    }
    let sound = (true, true, true)        // 有声音、tap 正常
    let idle = (false, false, false)      // 没声音在放、tap 也没回调（开会前提前开录）
    let broken = (true, false, true)      // 有声音在放、回调照常、数据全零（12:01 那种）
    let silentCb = (true, false, false)   // 回调照常、数据全零、但没有进程在放

    do {  // 开会前提前开录：30 秒什么都没放，然后有声音 → 记一段，不报警
        let r = run(Array(repeating: idle, count: 30) + [sound])
        check(r.alerts.isEmpty, "没有声音在放的零段不报警")
        check(r.lines.count == 2 && r.lines[0].hasPrefix("TAP_ZERO_START at 2026-11-18 12:01:07 (+0s) cb=no")
              && r.lines[1].hasPrefix("TAP_ZERO_END at 2026-11-18 12:01:37 (+30s) dur=30s playing=0s cb=0s"),
              "没有声音在放的零段照样记账，起止时间、playing=0s、cb=0s 都对：\(r.lines)")
    }
    do {  // 正常录到第 10 秒，之后有声音在放却全是零 → 第 30 秒报警、只报一次
        let r = run(Array(repeating: sound, count: 10) + Array(repeating: broken, count: 40) + [sound])
        check(r.alerts == [30], "有声音在放、tap 全零：零段开始后第 20 秒报警，只报一次（实际 \(r.alerts)）")
        check(r.lines.count == 3 && r.lines[0].hasPrefix("TAP_ZERO_START at 2026-11-18 12:01:17 (+10s) cb=yes")
              && r.lines[1].hasPrefix("TAP_ZERO_ALERT at 2026-11-18 12:01:37 (+30s) playing=20s apps=Microsoft Teams (com.microsoft.teams2)")
              && r.lines[2].hasPrefix("TAP_ZERO_END at 2026-11-18 12:01:57 (+50s) dur=40s playing=40s cb=40s"),
              "开始、报警、恢复三行的墙钟时间和计数都对：\(r.lines)")
    }
    do {  // 回调照常、数据全零，但没有进程在放 → 只记账
        let r = run(Array(repeating: silentCb, count: 60) + [sound])
        check(r.alerts.isEmpty && r.lines.count == 2 && r.lines[0].hasSuffix("cb=yes"),
              "回调照常但没人在放：只记账（cb=yes）不报警")
    }
    do {  // 短于 3 秒的零不算零段
        let r = run([sound, broken, broken, sound, broken, sound])
        check(r.lines.isEmpty && r.alerts.isEmpty, "短于 3 秒的零不记账、不报警")
    }
    do {  // 「有声音在放」时有时无：按零段内累计秒数算
        var seq: [(Bool, Bool, Bool)] = [sound]
        for _ in 0..<30 { seq.append(broken); seq.append((true, false, false)) }
        let r = run(seq + [sound])
        check(r.alerts == [40], "在放 / 没在放交替时，零段里累计 20 秒在放才报警（实际 \(r.alerts)）")
    }
    do {  // 恢复后再坏一次 → 再报一次
        let r = run(Array(repeating: broken, count: 25) + [sound] + Array(repeating: broken, count: 25) + [sound])
        check(r.alerts == [20, 46], "恢复以后再坏，再报一次（实际 \(r.alerts)）")
    }
    do {  // 忽略名单：只有名单里的 App 开着输出流（WorkSpaces 放静音）→ 不报警，日志里记 ignored=
        var lines: [String] = [], alerts = 0
        let g = ZeroGuard(log: { lines.append($0) }, alert: { _ in alerts += 1 })
        for sec in 1...40 {
            g.feed(ZeroGuard.Tick(cb: true, nonzero: false, playing: [], ignored: [workspaces],
                                  wall: t0.addingTimeInterval(Double(sec)), rel: Double(sec)))
        }
        g.finish(wall: t0.addingTimeInterval(41), rel: 41)
        check(alerts == 0, "只有忽略名单里的 App 在放：不报警")
        check(lines.last?.contains("playing=0s") == true
              && lines.last?.contains("ignored=Amazon WorkSpaces (com.amazon.workspaces)") == true,
              "忽略名单里的 App 照样记进日志（ignored=）：\(lines.last ?? "")")
    }
    do {  // 名单里的和名单外的同时在放 → 照常报警，apps= 只写名单外的，通知文案带上 App 名
        var lines: [String] = [], alerted: [[PlayingApp]] = []
        let g = ZeroGuard(log: { lines.append($0) }, alert: { alerted.append($0) })
        for sec in 1...25 {
            g.feed(ZeroGuard.Tick(cb: true, nonzero: false, playing: [teams, afplay],
                                  ignored: [workspaces],
                                  wall: t0.addingTimeInterval(Double(sec)), rel: Double(sec)))
        }
        let alertLine = lines.first { $0.hasPrefix("TAP_ZERO_ALERT") } ?? ""
        check(alerted.map { $0.map(\.id) } == [["com.microsoft.teams2", "afplay"]]
              && alertLine.contains("apps=Microsoft Teams (com.microsoft.teams2), afplay ignored=Amazon WorkSpaces (com.amazon.workspaces)"),
              "名单外的 App 在放照常报警，日志里分开写 apps= 和 ignored=：\(alertLine)")
        let msg = zeroAlertMessage("录音可能漏了：{apps} 在放声音", alerted.first ?? [], format: "{name}（{id}）", sep: "、")
        check(msg == "录音可能漏了：Microsoft Teams（com.microsoft.teams2）、afplay 在放声音",
              "通知里写成「显示名（bundle ID）」，没有显示名的只写程序名：\(msg)")
        let en = zeroAlertMessage("{apps} is playing", alerted.first ?? [])
        check(en == "Microsoft Teams (com.microsoft.teams2), afplay is playing", "英文通知用半角括号和逗号：\(en)")
    }
    do {  // 显示名：helper 子进程取所属主 App 的名字；取不到不报错（用临时造的 .app 验，不依赖本机装了什么）
        let fm = FileManager.default
        let root = NSTemporaryDirectory() + "zero-guard-selftest-\(getpid())"
        defer { try? fm.removeItem(atPath: root) }
        func mkApp(_ path: String, _ info: [String: String]?) {
            try? fm.createDirectory(atPath: path + "/Contents/MacOS", withIntermediateDirectories: true)
            if let info = info { _ = (info as NSDictionary).write(toFile: path + "/Contents/Info.plist", atomically: true) }
        }
        let main = root + "/Fake Chrome.app"
        mkApp(main, ["CFBundleDisplayName": "Fake Chrome", "CFBundleName": "FakeChromeInternal",
                     "CFBundleIdentifier": "com.example.fakechrome"])
        let helper = main + "/Contents/Frameworks/Fake Framework.framework/Versions/1/Helpers/Fake Chrome Helper.app"
        mkApp(helper, ["CFBundleName": "Fake Chrome Helper", "CFBundleIdentifier": "com.example.fakechrome.helper"])
        let got = appDisplayName(forExecutable: helper + "/Contents/MacOS/Fake Chrome Helper")
        check(got == "Fake Chrome", "helper 子进程取到所属主 App 的显示名，优先 CFBundleDisplayName（\(got ?? "nil")）")
        let noPlist = root + "/NoPlist Tool.app"
        mkApp(noPlist, nil)
        check(appDisplayName(forExecutable: noPlist + "/Contents/MacOS/tool") == "NoPlist Tool",
              "读不到 Info.plist 时用 .app 文件夹名")
        check(appDisplayName(forExecutable: "/usr/bin/afplay") == nil, "命令行程序不在任何 .app 里：返回 nil，不报错")
        check(appDisplayName(forExecutable: root + "/Gone.app/Contents/MacOS/gone") == "Gone",
              ".app 已经不存在（路径里还有）：用文件夹名，不报错")
        check(PlayingApp(id: "com.example.fakechrome.helper", name: got).display()
              == "Fake Chrome (com.example.fakechrome.helper)", "日志里写成「显示名 (bundle ID)」")
        check(PlayingApp(id: "afplay", name: nil).display() == "afplay"
              && PlayingApp(id: "x", name: "x").display() == "x", "没有显示名、或显示名和 id 一样时只写 id")
    }
    do {  // 试录也静音（冷场）→ 报警推迟到零段第 180 秒，报警行带 probe=silent
        var lines: [String] = [], alerts: [Int] = []
        var sec = 0
        let g = ZeroGuard(log: { lines.append($0) }, alert: { _ in alerts.append(sec) })
        for s in 1...200 {
            sec = s
            g.feed(ZeroGuard.Tick(cb: true, nonzero: false, playing: [teams],
                                  wall: t0.addingTimeInterval(Double(s)), rel: Double(s)))
            if s == 11 { g.probeHeardNothing() }
        }
        check(alerts == [180] && lines.contains { $0.hasPrefix("TAP_ZERO_ALERT") && $0.hasSuffix("probe=silent") },
              "试录也静音：第 20 秒不报、推迟到第 180 秒报，报警行带 probe=silent（实际 \(alerts)）")
    }
    do {  // 推迟只管当前这一段：恢复后的下一段没试录过，照常第 20 秒报
        var alerts: [Int] = []
        var sec = 0
        let g = ZeroGuard(log: { _ in }, alert: { _ in alerts.append(sec) })
        for s in 1...60 {
            sec = s
            g.feed(ZeroGuard.Tick(cb: true, nonzero: s == 30, playing: s == 30 ? [] : [teams],
                                  wall: t0.addingTimeInterval(Double(s)), rel: Double(s)))
            if s == 11 { g.probeHeardNothing() }
        }
        check(alerts == [50], "试录静音的推迟不带到下一段：下一段第 20 秒照常报（实际 \(alerts)）")
    }
    do {  // 到停止录音时还在交零 → 退出时补记结束行
        let r = run(Array(repeating: broken, count: 25), finishAt: 26)
        check(r.lines.last?.hasPrefix("TAP_ZERO_END at 2026-11-18 12:01:33 (+26s) dur=26s") == true
              && r.lines.last?.hasSuffix("(still zero at exit)") == true,
              "停止时还没恢复：退出时补记结束行：\(r.lines.last ?? "")")
    }
    print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
    exit(failures == 0 ? 0 : 1)
}

// 僵死 tap 试录判断自检（test/zero-guard-selftest.sh 调用，不碰音频设备）。
// 用合成的逐秒序列驱动 StaleProbe（必要时连同 ZeroGuard），核对什么时候试录、换新、拆掉。
func runSelftestStaleProbe() -> Never {
    var failures = 0
    func check(_ ok: Bool, _ msg: String) {
        print((ok ? "PASS " : "FAIL ") + msg)
        if !ok { failures += 1 }
    }
    // seq：每秒 (cb, mainNonzero, playing, probeHeard)；返回每种动作发生在第几秒
    func run(_ seq: [(Bool, Bool, Bool, Bool)], failStart: Bool = false) -> [StaleProbe.Action: [Int]] {
        let p = StaleProbe()
        var out: [StaleProbe.Action: [Int]] = [:]
        for (i, s) in seq.enumerated() {
            let a = p.tick(cb: s.0, mainNonzero: s.1, playing: s.2, probeHeard: s.3)
            if a == .start && failStart { p.probeFailed() }
            if a != .none { out[a, default: []].append(i + 1) }
        }
        return out
    }
    let sound = (true, true, true, false)        // tap 正常
    let stale = (true, false, true, true)        // 旧 tap 回调照常、数据全零；试录听得到
    let silence = (true, false, true, false)     // 有 App 开着输出流但真没出声：两边都是零
    let notPlaying = (true, false, false, false) // 没有名单外的 App 在放
    let noCb = (false, false, true, true)        // 回调都没了（归看门狗重建管）

    do {  // 11-28：正常 10 秒后旧 tap 僵死、一直有人说话 → 零 8 秒起试录、下一秒换新
        let r = run(Array(repeating: sound, count: 10) + Array(repeating: stale, count: 9)
                    + Array(repeating: sound, count: 10))   // 换新后新 tap 有声
        check(r[.start] == [18] && r[.swap] == [19] && r[.silent] == nil,
              "旧 tap 僵死：零 8 秒起试录、试录一听到就换新（实际 \(r)）")
    }
    do {  // 真没人说话：试录挂着不拆，3 秒没声告诉报警推迟，每 30 秒换一个新的试录
        let r = run(Array(repeating: silence, count: 100))
        check(r[.start] == [8] && r[.silent] == [11] && r[.refresh] == [38, 68, 98] && r[.swap] == nil,
              "真静音不换 tap：试录常驻，第 3 秒报静音、每 30 秒换新试录（实际 \(r)）")
    }
    do {  // 冷场里僵死、冷场后才有人说话：试录一直挂着，一出声就换新（旧做法会一次次错过）
        let r = run(Array(repeating: silence, count: 30) + Array(repeating: stale, count: 5))
        check(r[.start] == [8] && r[.swap] == [31], "冷场后第一秒有声就换新（实际 \(r)）")
    }
    do {  // 中间出现非零样本 → 拆掉试录、从头按 8 秒算
        let r = run(Array(repeating: silence, count: 30) + [sound] + Array(repeating: silence, count: 10))
        check(r[.start] == [8, 39] && r[.mainResumed] == [31], "旧 tap 自己出声：拆掉试录，再零 8 秒才重新试录（实际 \(r)）")
    }
    do {  // 短零段（会议里说话间隙）不试录
        var seq: [(Bool, Bool, Bool, Bool)] = []
        for _ in 0..<10 { seq += Array(repeating: silence, count: 7) + [sound] }
        let r = run(seq)
        check(r.isEmpty, "每段零不足 8 秒：一次都不试录（实际 \(r)）")
    }
    do {  // 没有名单外的 App 在放（开会前提前开录、只有 WorkSpaces 开着）→ 不试录
        let r = run(Array(repeating: notPlaying, count: 120))
        check(r.isEmpty, "没有名单外的 App 在放：不试录（实际 \(r)）")
    }
    do {  // 连回调都没有：那是看门狗重建的事，这里不试录
        let r = run(Array(repeating: noCb, count: 60))
        check(r.isEmpty, "tap 没回调：不试录，交给看门狗重建（实际 \(r)）")
    }
    do {  // 试录期间旧 tap 自己出了数据 → 拆掉试录，不换
        let r = run(Array(repeating: silence, count: 8) + [sound, sound])
        check(r[.start] == [8] && r[.mainResumed] == [9] && r[.swap] == nil,
              "试录期间旧 tap 恢复：拆掉试录、不换（实际 \(r)）")
    }
    do {  // 同一秒里旧 tap 和试录都有声 → 旧 tap 没坏，不换
        let r = run(Array(repeating: silence, count: 8) + [(true, true, true, true)])
        check(r[.mainResumed] == [9] && r[.swap] == nil, "两边同一秒都有声：不换（实际 \(r)）")
    }
    do {  // 试录 tap 建不起来 → 再累计 15 秒重试
        let r = run(Array(repeating: stale, count: 60), failStart: true)
        check(r[.start] == [8, 23, 38, 53], "试录建不起来：每 15 秒重试（实际 \(r[.start] ?? [])）")
    }
    do {  // 试录期间 App 都不放了（会开完了）→ 连续 10 秒拆掉试录
        let r = run(Array(repeating: silence, count: 8) + Array(repeating: notPlaying, count: 12))
        check(r[.start] == [8] && r[.idle] == [18], "试录期间连续 10 秒没 App 在放：拆掉试录（实际 \(r)）")
    }
    do {  // 换新后新 tap 也是零（刚好没人说话了）→ 再零 8 秒起新的试录
        let r = run(Array(repeating: stale, count: 9) + Array(repeating: silence, count: 20))
        check(r[.swap] == [9] && r[.start] == [8, 17] && r[.silent] == [20], "换新后仍是零：再零 8 秒起新试录（实际 \(r)）")
    }

    // 连同 ZeroGuard 整段推演。voice(t)：这一秒有没有人说话；旧 tap 从 dieAt 秒起僵死；
    // newWorks：新建的 tap 好不好（false =「换了也没用」，MEETAP_TAP_FAULT_ZERO_ALL）。
    // 返回换新时刻、报警时刻、丢掉的有声秒数
    func world(newWorks: Bool, seconds: Int, dieAt: Int, voice: (Int) -> Bool) -> (swaps: [Int], alerts: [Int], lost: Int) {
        let p = StaleProbe()
        var alerts: [Int] = [], swaps: [Int] = []
        var sec = 0
        let g = ZeroGuard(log: { _ in }, alert: { _ in alerts.append(sec) })
        let feishu = PlayingApp(id: "com.electron.lark.iron", name: "Feishu")
        var tapWorks = true, lost = 0
        for s in 1...seconds {
            sec = s
            if s == dieAt { tapWorks = false }
            let v = voice(s)
            let main = tapWorks && v
            if v && !main { lost += 1 }
            g.feed(ZeroGuard.Tick(cb: true, nonzero: main, playing: main ? [] : [feishu],
                                  wall: Date(timeIntervalSince1970: Double(s)), rel: Double(s)))
            switch p.tick(cb: true, mainNonzero: main, playing: true, probeHeard: newWorks && v) {
            case .swap: swaps.append(s); tapWorks = true
            case .silent: g.probeHeardNothing()
            default: break
            }
        }
        return (swaps, alerts, lost)
    }
    do {
        let r = world(newWorks: true, seconds: 600, dieAt: 23, voice: { _ in true })
        check(r.swaps == [31] && r.alerts.isEmpty && r.lost == 9,
              "11-28 重演（一直有人说话）：第 31 秒换新，只丢 9 秒、不弹报警（实际 swaps=\(r.swaps) alerts=\(r.alerts) lost=\(r.lost)s）")
        let b = world(newWorks: false, seconds: 600, dieAt: 23, voice: { _ in true })
        check(b.swaps.isEmpty && b.alerts == [202],
              "换了也没用（新 tap 也交零）：不换，试录静音后推迟到零段第 180 秒报警（实际 swaps=\(b.swaps) alerts=\(b.alerts)）")
    }
    do {  // 真机场景测试那段「会议」：8 秒发言和冷场（3/6/10/25/45/70/130 秒）交替
        var segs: [(Int, Int)] = [], t = 0
        for g in [3, 6, 10, 25, 45, 70, 130] { segs.append((t, t + 8)); t += 8 + g }
        segs.append((t, t + 8))
        let voice: (Int) -> Bool = { s in segs.contains { s > $0.0 && s <= $0.1 } }
        let mid = world(newWorks: true, seconds: 360, dieAt: 30, voice: voice)   // 第 3 段发言说到一半僵死
        check(mid.swaps == [44] && mid.lost == 5 && mid.alerts.isEmpty,
              "发言中途僵死：下一段一开口就换新，只丢 5 秒（实际 swaps=\(mid.swaps) lost=\(mid.lost)s alerts=\(mid.alerts)）")
        let gap = world(newWorks: true, seconds: 360, dieAt: 139, voice: voice)  // 70 秒冷场刚开始时僵死
        check(gap.swaps == [208] && gap.lost == 1 && gap.alerts.isEmpty,
              "冷场开头僵死：冷场后第一秒就换新，只丢 1 秒（实际 swaps=\(gap.swaps) lost=\(gap.lost)s alerts=\(gap.alerts)）")
    }
    print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
    exit(failures == 0 ? 0 : 1)
}

// MARK: - Main

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else {
    fputs("""
    audio-tap - macOS 14.4+ Process Tap 系统音频捕获工具

    Commands:
      tap-supported             检测 Process Tap 是否可用（yes / 原因）
      tap-rate                  打印默认输出设备标称采样率（Hz）
      tap-format                打印 Process Tap 实际采样率（Hz，采集/编码应以此为准）
      tap-start [--output-rate HZ] [--duration N] [--with-mic] [--level-file PATH] [--mic-level-file PATH]
                                捕获系统音频，Float32 LE mono PCM 写 stdout
                                --output-rate: 输出采样率（默认 48000），各源重采样到此率
                                --with-mic: 混入默认输入设备（麦克风）
                                --level-file: 每 0.4s 写当前电平(dBFS)到文件，
                                供波形显示读取（SIGINT/SIGTERM 停止并清理）
                                --zero-alert-text: 有声音在放、tap 却全是零时弹的通知文案，
                                {apps} 换成在放声音的 App（不给就只记日志、不弹通知）
                                --zero-alert-ignore: 不算「有声音在放」的进程（逗号分隔的
                                bundle ID 或可执行文件名），日志里照样记成 ignored=
                                --zero-alert-app-format / --zero-alert-app-sep: 通知里每个 App
                                的写法（{name} 显示名、{id} bundle ID 或程序名）和分隔符
                                --evidence-dir: 出事（tap 僵死换新、麦克风断流、静音报警、tap 重建）时
                                把音频进程和前 3 分钟系统日志存进这个目录
      selftest-resample         重采样自检
      selftest-zero-guard       零段记账 / 静音报警判断逻辑自检
      selftest-stale-probe      僵死 tap 试录换新判断逻辑自检

    环境变量（只用于验证）：
      MEETAP_TAP_FAULT_ZERO_AFTER=N  从开录第 N 秒起把开录时建的第一个 tap 交来的数据清零（回调照常）
      MEETAP_TAP_FAULT_ZERO_FOR=M    配合上一条：只清零 M 秒
      MEETAP_TAP_FAULT_ZERO_ALL=1    配合上一条：之后新建的 tap（试录、重建）也一律清零
      MEETAP_MIC_FAULT_STALL_AFTER=N 从开录第 N 秒起第一个麦克风实例不再交数据（断流）

    """, stderr)
    exit(1)
}

switch cmd {
case "tap-supported":
    runTapSupported()
case "tap-rate":
    runTapRate()
case "tap-format":
    runTapFormat()
case "tap-start":
    var duration: Double? = nil
    var levelFile: String? = nil
    var micLevelFile: String? = nil
    var withMic = false
    var outputRate = 48000.0
    var zeroAlertText: String? = nil
    var zeroAlertIgnore = Set<String>()
    var zeroAlertAppFormat = "{name} ({id})", zeroAlertAppSep = ", "
    var i = 1
    while i < args.count {
        if args[i] == "--output-rate", i + 1 < args.count, let r = Int(args[i + 1]), r > 0 {
            outputRate = Double(r)
            i += 2
        } else if args[i] == "--duration", i + 1 < args.count, let d = Double(args[i + 1]), d > 0 {
            duration = d
            i += 2
        } else if args[i] == "--level-file", i + 1 < args.count {
            levelFile = args[i + 1]
            i += 2
        } else if args[i] == "--mic-level-file", i + 1 < args.count {
            micLevelFile = args[i + 1]
            i += 2
        } else if args[i] == "--with-mic" {
            withMic = true
            i += 1
        } else if args[i] == "--zero-alert-text", i + 1 < args.count {
            zeroAlertText = args[i + 1]
            i += 2
        } else if args[i] == "--zero-alert-ignore", i + 1 < args.count {
            // 逗号或空白分隔的 bundle ID / 可执行文件名
            zeroAlertIgnore = Set(args[i + 1].split(whereSeparator: { $0 == "," || $0.isWhitespace })
                                    .map(String.init))
            i += 2
        } else if args[i] == "--zero-alert-app-format", i + 1 < args.count {
            zeroAlertAppFormat = args[i + 1]
            i += 2
        } else if args[i] == "--zero-alert-app-sep", i + 1 < args.count {
            zeroAlertAppSep = args[i + 1]
            i += 2
        } else if args[i] == "--evidence-dir", i + 1 < args.count {
            evidenceDir = args[i + 1]
            i += 2
        } else {
            fputs("Usage: tap-start [--output-rate HZ] [--duration N] [--with-mic] [--level-file PATH] [--mic-level-file PATH] [--zero-alert-text TEXT] [--zero-alert-ignore LIST] [--zero-alert-app-format F] [--zero-alert-app-sep S] [--evidence-dir DIR]\n", stderr)
            exit(1)
        }
    }
    runTapStart(duration: duration, levelFile: levelFile, micLevelFile: micLevelFile, withMic: withMic,
                outputRate: outputRate, zeroAlertText: zeroAlertText, zeroAlertIgnore: zeroAlertIgnore,
                zeroAlertAppFormat: zeroAlertAppFormat, zeroAlertAppSep: zeroAlertAppSep)
case "selftest-resample":
    runSelftestResample()
case "selftest-zero-guard":
    runSelftestZeroGuard()
case "selftest-stale-probe":
    runSelftestStaleProbe()
default:
    fputs("Unknown command: \(cmd)\n", stderr)
    exit(1)
}

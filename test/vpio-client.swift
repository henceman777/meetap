// 测试用：模拟会议 App 开麦——起一个开了回声消除（Voice Processing IO）的音频引擎，跑 N 秒退出。
// 11-28 那次是飞书开麦让系统停掉、重启了耳机输出的 IO，旧 tap 从此一直交零；
// test/tap-stale-test.sh --vpio 用它在录音途中复现同一个时刻。
// 实测（11-28，MacBook 外接耳机口：External Microphone + External Headphones）：engine.start 报 -10875
// （回声消除输出端初始化失败），但配置过程照样让耳机输出的 IO 停启几十次——这正是 11-28 的触发特征；
// 旧版两轮里耳机输出分别停启 4 次、48 次，旧 tap 一次也没僵死，说明 IO 停启只是诱因、僵死是偶发的。
// 用法: vpio-client <秒数>
import AVFoundation

let secs = Double(CommandLine.arguments.dropFirst().first ?? "10") ?? 10
let engine = AVAudioEngine()
let input = engine.inputNode
do {
    try input.setVoiceProcessingEnabled(true)
} catch {
    fputs("vpio-client: setVoiceProcessingEnabled failed: \(error)\n", stderr)
    exit(1)
}
// 输入只收不放（不接到混音器，免得啸叫）；访问 mainMixerNode 让输出端也走 VPIO
input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { _, _ in }
_ = engine.mainMixerNode
do {
    try engine.start()
} catch {
    fputs("vpio-client: engine start failed: \(error)\n", stderr)
    exit(1)
}
fputs("vpio-client: running \(secs)s\n", stderr)
DispatchQueue.main.asyncAfter(deadline: .now() + secs) {
    engine.stop()
    exit(0)
}
dispatchMain()

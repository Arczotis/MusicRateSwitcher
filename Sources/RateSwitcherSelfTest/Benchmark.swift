import CoreAudio
import Foundation
import RateSwitcherCore

/// `--bench-switch [UID]`: times real sample-rate switches end to end (request → completion on the
/// main thread) and the device query that surrounds them. Refuses to touch a device that is playing,
/// and always restores the original rate and bit depth.
func runSwitchBenchmark(deviceUID: String?) throws {
    let audio = CoreAudioController()
    guard let device = audio.selectedDevice(uid: deviceUID) else { throw SelfTestError.failed("找不到输出设备") }
    guard !isDeviceRunning(device.id) else { throw SelfTestError.failed("设备 \(device.name) 正在输出音频，跳过切换基准") }
    let rates = [44_100.0, 48_000.0, 96_000.0].filter(device.supportedRates.contains)
    guard rates.count >= 2 else { throw SelfTestError.failed("设备 \(device.name) 可用采样率不足") }
    defer {
        _ = performFormatSwitch(audio, sourceRate: device.sampleRate, targetBitDepth: device.bitDepth, deviceUID: device.uid)
    }

    func milliseconds(_ body: () throws -> Void) rethrows -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        try body()
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }
    func summary(_ values: [Double]) -> String {
        let sorted = values.sorted()
        return String(format: "median %.1f ms, min %.1f, max %.1f (n=%d)", sorted[sorted.count / 2], sorted[0], sorted[sorted.count - 1], sorted.count)
    }

    print("BENCH_DEVICE: \(device.name)")
    print("BENCH_QUERY: " + summary((0..<20).map { _ in milliseconds { _ = audio.outputDevices() } }))

    var changed: [Double] = []
    var unchanged: [Double] = []
    var current = device.sampleRate
    for step in 0..<12 {
        let candidates = rates.filter { abs($0 - current) >= 0.5 }
        let next = candidates[step % candidates.count]
        changed.append(try milliseconds { try timedSwitch(audio, rate: next, device: device) })
        unchanged.append(try milliseconds { try timedSwitch(audio, rate: next, device: device) })
        current = next
    }
    print("BENCH_SWITCH: " + summary(changed))
    print("BENCH_NOOP: " + summary(unchanged))
}

/// Unlike `performFormatSwitch`, wakes the instant the completion lands instead of on a 50 ms tick.
private func timedSwitch(_ audio: CoreAudioController, rate: Double, device: AudioOutputDevice) throws {
    var result: OutputFormatSwitchResult?
    audio.switchFormat(sourceRate: rate, targetBitDepth: device.bitDepth, deviceUID: device.uid) {
        result = $0
        CFRunLoopStop(CFRunLoopGetMain())
    }
    let deadline = Date().addingTimeInterval(4)
    while result == nil, Date() < deadline { CFRunLoopRunInMode(.defaultMode, 1, true) }
    switch result {
    case .changed(_, let applied, _), .unchanged(_, let applied, _):
        try check(abs(applied - rate) < 0.5, "基准切换未到达 \(rate)")
    default:
        throw SelfTestError.failed("基准切换失败：\(String(describing: result))")
    }
}

import Darwin
import Foundation
import RateSwitcherCore

private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("mrs-selftest-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func runDetectionTests() throws {
    // Choosing the audible file.
    func file(_ path: String, _ offset: Int64, writeOnly: Bool = false) -> OpenAudioFile {
        OpenAudioFile(path: path, offset: offset, isWriteOnly: writeOnly)
    }
    var selector = ActiveFileSelector()
    try check(selector.select(from: [], at: 0) == nil, "没有打开文件时不应选出曲目")
    try check(selector.select(from: [file("a", 100)], at: 0.2) == "a", "唯一文件应立即选中")
    try check(selector.select(from: [file("a", 200), file("b", 10)], at: 0.4) == "a", "预载文件刚打开时不应抢走当前曲目")
    try check(
        selector.select(from: [file("a", 200), file("b", 900)], at: 0.6) == "a",
        "两次快速轮询之间只有预载文件在动时，不应提前切歌"
    )
    try check(
        selector.select(from: [file("a", 5_000), file("b", 900)], at: 1.3) == "a",
        "窗口足够长后，应按读取增量保持当前曲目"
    )
    try check(selector.select(from: [file("b", 950)], at: 1.5) == "b", "当前文件关闭后应立即切到下一首")
    selector.reset()
    _ = selector.select(from: [file("a", 5_000), file("b", 100)], at: 10)
    try check(selector.select(from: [file("a", 5_000), file("b", 9_000)], at: 11) == "b", "只有新文件持续被读取时应切换过去")
    selector.reset()
    try check(selector.select(from: [file("a", 1), file("a", 7), file("w", 99, writeOnly: true)], at: 20) == "a", "重复描述符与只写下载文件处理错误")

    // Header reads stop as soon as the header is complete, and grow when it is not.
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let flac = makeFLAC(sampleRate: 96_000, bitDepth: 24, channels: 2, totalSamples: 9_600_000)
    let cache = directory.appendingPathComponent("online_play_cache", isDirectory: true)
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    let encrypted = cache.appendingPathComponent("1-_-_3999-_-_x.uc!")
    try NeteaseCacheDecoder.decodeHeader(flac + Data(count: 300_000)).write(to: encrypted)
    try check(
        try AudioHeaderReader.readFormat(at: encrypted, xorKey: NeteaseCacheDecoder.xorKey).sampleRate == 96_000,
        "渐进读取网易云缓存头失败"
    )

    let artwork = 200_000
    var tagged = Data("ID3".utf8) + Data([3, 0, 0]) + Data([21, 14, 7, 0].map { UInt8((artwork >> $0) & 0x7f) })
    tagged += Data(count: artwork) + Data([0xff, 0xfb, 0x90, 0x00]) + Data(count: 2_000)
    let mp3 = directory.appendingPathComponent("artwork.mp3")
    try tagged.write(to: mp3)
    try check(try AudioHeaderReader.readFormat(at: mp3).codec == "MP3", "大封面 MP3 需要扩大读取范围")

    let partial = directory.appendingPathComponent("partial.flac")
    try flac.prefix(10).write(to: partial)
    var partialError: AudioFormatParseError?
    do { _ = try AudioHeaderReader.readFormat(at: partial) } catch { partialError = error as? AudioFormatParseError }
    try check(partialError == .insufficientData, "未写完的文件头应报告数据不足")

    // Open files are read straight from the kernel; probe this very process.
    let handle = try FileHandle(forReadingFrom: encrypted)
    defer { try? handle.close() }
    _ = try handle.read(upToCount: 4_096)
    let scanner = OpenAudioFileScanner()
    let found = scanner.scan(pid: getpid(), extensions: ["uc!", "flac"])
    try check(found.count == 1 && found[0].path.hasSuffix("/online_play_cache/1-_-_3999-_-_x.uc!"), "打开文件枚举失败：\(found)")
    try check(found.first?.offset == 4_096 && found.first?.isWriteOnly == false, "打开文件的读取偏移错误")
    let start = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<100 { _ = scanner.scan(pid: getpid(), extensions: ["uc!"]) }
    print(String(format: "SCAN_COST: %.3f ms", Double(DispatchTime.now().uptimeNanoseconds - start) / 1e8))
}

/// Plays a silent clip and checks that starting and stopping is reported by notification.
func runProcessOutputTest() throws {
    guard ProcessOutputMonitor.isSupported else { return print("PROCESS_OUTPUT_SKIPPED: 需要 macOS 14.2") }
    guard let device = CoreAudioController().selectedDevice(uid: nil), !isDeviceRunning(device.id) else {
        return print("PROCESS_OUTPUT_SKIPPED: 没有空闲的默认输出设备")
    }
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let clip = directory.appendingPathComponent("silence.wav")
    let rate = UInt32(device.sampleRate), frames = rate
    var wave = Data("RIFF".utf8) + Data(le32(36 + frames * 4)) + Data("WAVEfmt ".utf8) + Data(le32(16))
    wave += Data(le16(1) + le16(2) + le32(rate) + le32(rate * 4) + le16(4) + le16(16))
    wave += Data("data".utf8) + Data(le32(frames * 4)) + Data(count: Int(frames) * 4)
    try wave.write(to: clip)

    let monitor = ProcessOutputMonitor()
    var events: [(audible: Bool, time: Date)] = []
    monitor.onChange = { events.append((!$0.isEmpty, Date())) }
    // Watching this process proves that audio from a child process is attributed to its parent.
    monitor.watch([getpid()])
    let player = Process()
    player.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
    player.arguments = ["-v", "0", clip.path]
    let started = Date()
    try player.run()
    let deadline = Date().addingTimeInterval(6)
    while events.count < 2, Date() < deadline { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
    if player.isRunning { player.terminate() }
    try check(events.count == 2 && events[0].audible && !events[1].audible, "播放器输出状态通知缺失：\(events)")
    print(String(format: "PROCESS_OUTPUT_OK: 开始 +%.0f ms，结束 +%.0f ms", events[0].time.timeIntervalSince(started) * 1_000, events[1].time.timeIntervalSince(started) * 1_000))
}

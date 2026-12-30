import CoreAudio
import Foundation
import RateSwitcherCore

enum SelfTestError: Error, CustomStringConvertible {
    case failed(String)
    var description: String {
        if case .failed(let message) = self { return message }
        return "未知错误"
    }
}

var checks = 0

func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    checks += 1
    if try !condition() { throw SelfTestError.failed(message) }
}

func makeFLAC(sampleRate: UInt64, bitDepth: UInt64, channels: UInt64, totalSamples: UInt64) -> Data {
    var bytes = Array("fLaC".utf8)
    bytes += [0x80, 0x00, 0x00, 0x22]
    bytes += [0x10, 0x00, 0x10, 0x00]
    bytes += [0, 0, 0, 0, 0, 0]
    let packed = (sampleRate << 44)
        | ((channels - 1) << 41)
        | ((bitDepth - 1) << 36)
        | (totalSamples & 0x0000_000f_ffff_ffff)
    bytes += (0..<8).reversed().map { UInt8((packed >> UInt64($0 * 8)) & 0xff) }
    bytes += [UInt8](repeating: 0, count: 16)
    return Data(bytes)
}

func le16(_ value: UInt16) -> [UInt8] {
    [UInt8(value & 0xff), UInt8(value >> 8)]
}

func le32(_ value: UInt32) -> [UInt8] {
    [UInt8(value & 0xff), UInt8((value >> 8) & 0xff), UInt8((value >> 16) & 0xff), UInt8(value >> 24)]
}

func be16(_ value: UInt16) -> [UInt8] {
    [UInt8(value >> 8), UInt8(value & 0xff)]
}

func be32(_ value: UInt32) -> [UInt8] {
    [UInt8(value >> 24), UInt8((value >> 16) & 0xff), UInt8((value >> 8) & 0xff), UInt8(value & 0xff)]
}

func pcmOption(rate: Double, bit: Int, channels: Int = 2, flags: UInt32 = 0x0c) -> PhysicalFormatOption {
    PhysicalFormatOption(
        minimumSampleRate: rate,
        maximumSampleRate: rate,
        bitDepth: bit,
        channels: channels,
        formatID: 0x6c70_636d, // 'lpcm'
        formatFlags: flags
    )
}

func isDeviceRunning(_ id: AudioObjectID) -> Bool {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceIsRunning,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var running: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &running) == noErr else { return true }
    return running != 0
}

func performFormatSwitch(
    _ audio: CoreAudioController,
    sourceRate: Double,
    targetBitDepth: Int?,
    deviceUID: String
) -> OutputFormatSwitchResult? {
    var result: OutputFormatSwitchResult?
    audio.switchFormat(sourceRate: sourceRate, targetBitDepth: targetBitDepth, deviceUID: deviceUID) {
        result = $0
    }
    let deadline = Date().addingTimeInterval(6)
    while result == nil, Date() < deadline {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
    return result
}

do {
    if let option = CommandLine.arguments.firstIndex(of: "--parse-file"), option + 1 < CommandLine.arguments.count {
        let url = URL(fileURLWithPath: CommandLine.arguments[option + 1])
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: 4 * 1024 * 1024) ?? Data()
        let format = try EncodedAudioParser.parse(data)
        print("PARSED_FORMAT: \(format)")
        exit(0)
    }

    if let option = CommandLine.arguments.firstIndex(of: "--probe-player"), option + 1 < CommandLine.arguments.count {
        let name = CommandLine.arguments[option + 1]
        let source: SampleRateSource
        switch name {
        case "qq": source = QQMusicPlaybackMonitor()
        case "soda": source = SodaPlaybackMonitor()
        default: throw SelfTestError.failed("--probe-player 仅支持 qq 或 soda")
        }
        var detected: DetectedSourceFormat?
        source.onStateChanged = { print("SOURCE_STATE: \($0)") }
        source.onFormatChanged = {
            detected = $0
            print("SOURCE_FORMAT: \($0.format.description) [\($0.identifier ?? "-")]")
        }
        source.start()
        let deadline = Date().addingTimeInterval(7)
        while detected == nil, Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        print("ACTIVITY_PIDS: \(source.activityProcessIDs.map(String.init).joined(separator: ","))")
        source.stop()
        guard detected != nil else { throw SelfTestError.failed("\(name) 未检测到当前音频格式") }
        exit(0)
    }

    if let option = CommandLine.arguments.firstIndex(of: "--bench-switch") {
        let next = option + 1 < CommandLine.arguments.count ? CommandLine.arguments[option + 1] : nil
        try runSwitchBenchmark(deviceUID: next)
        exit(0)
    }

    if let option = CommandLine.arguments.firstIndex(of: "--set-rate"), option + 1 < CommandLine.arguments.count,
       let requestedRate = Double(CommandLine.arguments[option + 1]) {
        let audio = CoreAudioController()
        var finished = false
        var succeeded = false
        audio.switchSampleRate(sourceRate: requestedRate, deviceUID: nil) { result in
            print("SWITCH_RESULT: \(result)")
            if case .failed = result { succeeded = false } else { succeeded = true }
            finished = true
        }
        let deadline = Date().addingTimeInterval(4)
        while !finished, Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        try check(finished && succeeded, "Core Audio 采样率切换失败或超时")
    }

    if CommandLine.arguments.contains("--devices") {
        let audio = CoreAudioController()
        for device in audio.outputDevices() {
            let marker = device.isDefault ? "*" : " "
            let rates = device.supportedRates.map(SourceAudioFormat.formatRate).joined(separator: ", ")
            let bits = device.supportedBitDepths.map { "\($0)-bit" }.joined(separator: ", ")
            print("\(marker) \(device.name) [\(device.uid)] current=\(SourceAudioFormat.formatRate(device.sampleRate)) bit=\(device.bitDepth.map { "\($0)-bit" } ?? "?") supported=\(rates) supportedBits=\(bits)")
        }
    }

    if CommandLine.arguments.contains("--test-bit-depth") {
        let optionIndex = CommandLine.arguments.firstIndex(of: "--test-bit-depth")!
        let hasUID = optionIndex + 1 < CommandLine.arguments.count
            && !CommandLine.arguments[optionIndex + 1].hasPrefix("--")
        let requestedUID = hasUID ? CommandLine.arguments[optionIndex + 1] : nil
        let audio = CoreAudioController()
        guard let device = audio.selectedDevice(uid: requestedUID) else {
            throw SelfTestError.failed("找不到测试用输出设备")
        }
        let originalRate = device.sampleRate
        let originalBit = device.bitDepth
        print("BIT_TEST_DEVICE: \(device.name) [\(device.uid)] rate=\(originalRate) bit=\(originalBit ?? -1) supportedBits=\(device.supportedBitDepths)")

        // Unsupported bit depths must fail preflight without touching the stream's format.
        if !device.supportedBitDepths.isEmpty,
           let unsupported = [24, 16, 32].first(where: { !device.supportedBitDepths.contains($0) }) {
            let result = performFormatSwitch(audio, sourceRate: originalRate, targetBitDepth: unsupported, deviceUID: device.uid)
            guard case .bitDepthFailed(let after, let rate, let requested, let message) = result else {
                throw SelfTestError.failed("不支持的 \(unsupported)-bit 未返回 bitDepthFailed：\(String(describing: result))")
            }
            try check(requested == unsupported, "位深未生效结果应带回请求的位深")
            try check(after.bitDepth == originalBit, "位深失败后设备物理位深被改变")
            try check(abs(rate - originalRate) < 0.5 && abs(after.sampleRate - originalRate) < 0.5, "位深失败影响了原采样率")
            print("BIT_TEST_UNSUPPORTED_OK: \(message)")
        }

        // Toggle to another supported bit depth, check idempotence, then restore the original.
        if !isDeviceRunning(device.id), let originalBit,
           let alternate = [24, 16, 32].first(where: { $0 != originalBit && device.supportedBitDepths.contains($0) }) {
            defer { _ = performFormatSwitch(audio, sourceRate: originalRate, targetBitDepth: originalBit, deviceUID: device.uid) }
            let switched = performFormatSwitch(audio, sourceRate: originalRate, targetBitDepth: alternate, deviceUID: device.uid)
            switch switched {
            case .changed(_, let rate, let bit), .unchanged(_, let rate, let bit):
                try check(bit == alternate, "切换后位深不是请求的 \(alternate)-bit")
                try check(abs(rate - originalRate) < 0.5, "位深切换改变了采样率")
            default:
                throw SelfTestError.failed("切换到 \(alternate)-bit 失败：\(String(describing: switched))")
            }
            let refreshed = audio.outputDevices().first(where: { $0.uid == device.uid })
            try check(refreshed?.bitDepth == alternate, "Core Audio 重新读取后位深未保持为 \(alternate)-bit")

            let repeated = performFormatSwitch(audio, sourceRate: originalRate, targetBitDepth: alternate, deviceUID: device.uid)
            guard case .unchanged = repeated else {
                throw SelfTestError.failed("相同固定位深重复应用不应重写物理格式")
            }

            // Simulate track changes that alter sample rate while keeping bit depth pinned.
            let pinnedRates = [48_000.0, 96_000.0].filter {
                abs($0 - originalRate) >= 0.5 && device.supportedRates.contains($0)
            }
            for nextRate in pinnedRates {
                let result = performFormatSwitch(audio, sourceRate: nextRate, targetBitDepth: alternate, deviceUID: device.uid)
                switch result {
                case .changed(_, let rate, let bit), .unchanged(_, let rate, let bit):
                    try check(abs(rate - nextRate) < 0.5, "跨采样率固定位深测试采样率未到达目标")
                    try check(bit == alternate, "跨采样率切换后固定位深丢失")
                default:
                    throw SelfTestError.failed("跨采样率固定位深切换失败：\(String(describing: result))")
                }
            }
            if !pinnedRates.isEmpty { print("BIT_TEST_PINNED_ACROSS_RATES_OK: \(alternate)-bit @ \(pinnedRates.map(Int.init))") }

            _ = performFormatSwitch(audio, sourceRate: originalRate, targetBitDepth: originalBit, deviceUID: device.uid)
            let restored = audio.outputDevices().first(where: { $0.uid == device.uid })
            try check(restored?.bitDepth == originalBit, "恢复原始位深失败")
            try check(abs((restored?.sampleRate ?? 0) - originalRate) < 0.5, "恢复后采样率不一致")
            print("BIT_TEST_TOGGLE_AND_RESTORE_OK: \(originalBit)-bit → \(alternate)-bit → \(originalBit)-bit")
        } else {
            print("BIT_TEST_TOGGLE_SKIPPED: 设备正在输出音频或无可切换的备选位深")
        }
    }

    if let option = CommandLine.arguments.firstIndex(of: "--activity"), option + 1 < CommandLine.arguments.count,
       let pid = pid_t(CommandLine.arguments[option + 1]) {
        var active = false
        let monitor = ProcessOutputMonitor()
        monitor.onChange = { active = !$0.isEmpty }
        monitor.watch([pid])
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        print("AUDIO_OUTPUT_ACTIVE: \(active)")
    }

    let flac = makeFLAC(sampleRate: 96_000, bitDepth: 24, channels: 2, totalSamples: 9_600_000)
    let flacFormat = try EncodedAudioParser.parse(flac)
    try check(flacFormat.sampleRate == 96_000, "FLAC 采样率解析失败")
    try check(flacFormat.bitDepth == 24, "FLAC 位深解析失败")
    try check(flacFormat.channels == 2, "FLAC 声道解析失败")
    try check(abs((flacFormat.duration ?? 0) - 100) < 0.001, "FLAC 时长解析失败")

    let encrypted = Data(flac.map { $0 ^ NeteaseCacheDecoder.xorKey })
    try check(NeteaseCacheDecoder.decodeHeader(encrypted) == flac, "网易云 XOR 解码失败")

    var mp3 = Array("ID3".utf8) + [4, 0, 0, 0, 0, 0, 4] + [0, 0, 0, 0]
    mp3 += [0xff, 0xfb, 0xb0, 0x00, 0, 0, 0, 0]
    let mp3Format = try EncodedAudioParser.parse(Data(mp3))
    try check(mp3Format.sampleRate == 44_100, "MP3 采样率解析失败")
    try check(mp3Format.codec == "MP3", "MP3 编码识别失败")

    let adtsFormat = try EncodedAudioParser.parse(Data([0xff, 0xf1, 0x4c, 0x80, 0, 0, 0]))
    try check(adtsFormat.sampleRate == 48_000, "AAC 采样率解析失败")
    try check(adtsFormat.channels == 2, "AAC 声道解析失败")

    var encryptedMP4 = be32(16) + Array("ftyp".utf8) + Array("M4A ".utf8) + [0xff, 0xfb, 0, 0]
    encryptedMP4 += be32(36) + Array("enca".utf8) + [UInt8](repeating: 0, count: 16)
    encryptedMP4 += be16(2) + be16(16) + [0, 0, 0, 0] + be32(48_000 << 16)
    let encryptedMP4Format = try EncodedAudioParser.parse(Data(encryptedMP4))
    try check(encryptedMP4Format.sampleRate == 48_000, "汽水 CENC MP4 采样率解析失败")
    try check(encryptedMP4Format.codec == "AAC (CENC)", "汽水 CENC MP4 编码识别失败")

    let qqMetadataJSON = Data(#"{"data":[{"title":"测试曲目","file":{"hires_sample":96000,"hires_bitdepth":"24"}}]}"#.utf8)
    let qqMetadata = QQMusicSongMetadataParser.parse(qqMetadataJSON)
    try check(qqMetadata?.sampleRate == 96_000, "QQ 音乐 Hi-Res 采样率解析失败")
    try check(qqMetadata?.bitDepth == 24, "QQ 音乐 Hi-Res 位深解析失败")
    try check(
        QQMusicPlaybackMonitor.songID(from: URL(fileURLWithPath: "/tmp/102366219-13.mgg")) == "102366219",
        "QQ 音乐缓存歌曲 ID 解析失败"
    )

    try check(QQMusicPlaybackMonitor.isAudioPath("/tmp/AIM0003riNFb3oHgZC.mflac"), "QQ 音乐加密曲目扩展名识别失败")
    try check(QQMusicPlaybackMonitor.isAudioPath("/tmp/accompRadio/BBUNAFIAEB/6bc4a9dd.mmp4"), "QQ 音乐 mmp4 扩展名识别失败")
    try check(!QQMusicPlaybackMonitor.isAudioPath("/tmp/cover.jpg"), "非音频文件不应被识别为音频")

    let duty = "/tmp/duty/"
    try check(
        QQMusicPlaybackMonitor.dutyFormatPrefix(for: URL(fileURLWithPath: duty + "AIM0003riNFb3oHgZC.mflac")) == "AIM0",
        "臻品母带档位前缀解析失败"
    )
    try check(
        QQMusicPlaybackMonitor.dutyFormatPrefix(for: URL(fileURLWithPath: duty + "Q0M1000jxh2s2ePmg3.mflac")) == "Q0M1",
        "无损档位前缀解析失败"
    )
    try check(
        QQMusicPlaybackMonitor.dutyFormatPrefix(for: URL(fileURLWithPath: duty + "M500000jxh2s2ePmg3.mp3")) == "M500",
        "MP3 档位前缀解析失败"
    )
    try check(
        QQMusicPlaybackMonitor.dutyFormatPrefix(for: URL(fileURLWithPath: duty + "5664c64e1f0a2b3c4d5e6f708192a3b.mp4")) == nil,
        "md5 命名的伴奏缓存不应被当作曲目档位"
    )
    try check(
        QQMusicPlaybackMonitor.dutyFormatPrefix(for: URL(fileURLWithPath: "/tmp/102366219-13.mgg")) == nil,
        "iMusic 缓存文件名不应被当作 duty 档位"
    )

    let masterFormat = QQMusicPlaybackMonitor.encryptedFormat(
        at: URL(fileURLWithPath: duty + "AIM0003riNFb3oHgZC.mflac"),
        extension: "mflac"
    )
    try check(masterFormat.sampleRate == 192_000, "臻品母带应报告 192 kHz")
    try check(masterFormat.bitDepth == 24, "臻品母带应报告 24-bit")

    let losslessFormat = QQMusicPlaybackMonitor.encryptedFormat(
        at: URL(fileURLWithPath: duty + "Q0M1000jxh2s2ePmg3.mflac"),
        extension: "mflac"
    )
    try check(losslessFormat.sampleRate == 44_100, "无档位信息的加密曲目应回退到 44.1 kHz")
    try check(losslessFormat.codec == "FLAC (QQ)", "无损曲目编码识别失败")

    var wave = Array("RIFF".utf8) + le32(36) + Array("WAVEfmt ".utf8) + le32(16)
    wave += le16(1) + le16(2) + le32(88_200) + le32(0) + le16(0) + le16(24)
    let waveFormat = try EncodedAudioParser.parse(Data(wave))
    try check(waveFormat.sampleRate == 88_200, "WAVE 采样率解析失败")
    try check(waveFormat.bitDepth == 24, "WAVE 位深解析失败")

    try check(
        SampleRateMatcher.bestRate(for: 176_400, supported: [44_100, 48_000, 88_200, 96_000]) == 88_200,
        "44.1 kHz 家族回退失败"
    )
    try check(
        SampleRateMatcher.bestRate(for: 192_000, supported: [44_100, 48_000, 88_200, 96_000]) == 96_000,
        "48 kHz 家族回退失败"
    )

    // MARK: Bit depth mode & physical format matching

    try check(BitDepthMode.follow.storageValue == "follow", "跟随位深持久化字符串错误")
    try check(BitDepthMode.fixed(24).storageValue == "24", "固定位深持久化字符串错误")
    for mode in [BitDepthMode.follow, .fixed(16), .fixed(20), .fixed(24), .fixed(32)] {
        try check(BitDepthMode(storageValue: mode.storageValue) == mode, "位深模式持久化往返失败：\(mode)")
    }
    for invalid in ["", "abc", "0", "7", "65", "-24"] {
        try check(BitDepthMode(storageValue: invalid) == nil, "非法固定位深不应被接受：\(invalid)")
    }
    try check(BitDepthMode.follow.targetBitDepth(sourceBitDepth: 24) == 24, "跟随模式应采用源位深")
    try check(BitDepthMode.follow.targetBitDepth(sourceBitDepth: nil) == nil, "源位深未知时跟随模式不应改位深")
    try check(BitDepthMode.follow.targetBitDepth(sourceBitDepth: 0) == nil, "无效源位深不应写入设备")
    try check(BitDepthMode.fixed(24).targetBitDepth(sourceBitDepth: 16) == 24, "固定 24-bit 不应受源 16-bit 影响")
    try check(BitDepthMode.fixed(32).targetBitDepth(sourceBitDepth: nil) == 32, "固定 32-bit 在源位深未知时仍应生效")

    var dacOptions: [PhysicalFormatOption] = []
    for rate in [44_100.0, 48_000.0, 88_200.0, 96_000.0, 176_400.0] {
        for bit in [16, 24, 32] {
            dacOptions.append(pcmOption(rate: rate, bit: bit, flags: 0x0c)) // mixable signed packed integer
            dacOptions.append(pcmOption(rate: rate, bit: bit, flags: 0x4c)) // non-mixable integer
        }
        dacOptions.append(pcmOption(rate: rate, bit: 32, flags: 0x09)) // float32 packed
    }
    try check(PhysicalFormatMatcher.supportedBitDepths(in: dacOptions) == [16, 24, 32], "可用位深列表去重排序失败")

    let current32 = pcmOption(rate: 44_100, bit: 32, flags: 0x0c)
    let fixed24Index = PhysicalFormatMatcher.bestIndex(
        in: dacOptions, sampleRate: 48_000, bitDepth: 24, current: current32
    )
    try check(fixed24Index != nil, "应找到 48 kHz / 24-bit 物理格式")
    if let fixed24Index {
        let chosen = dacOptions[fixed24Index]
        try check(chosen.bitDepth == 24 && chosen.supports(sampleRate: 48_000), "固定 24-bit 匹配结果错误")
        try check(chosen.formatFlags == 0x0c, "切位深应优先保持 mixable 格式，而不是跳 non-mixable 或 float")
    }

    let currentNonMixable = pcmOption(rate: 48_000, bit: 32, flags: 0x4c)
    if let index = PhysicalFormatMatcher.bestIndex(
        in: dacOptions, sampleRate: 48_000, bitDepth: 16, current: currentNonMixable
    ) {
        try check(dacOptions[index].formatFlags == 0x4c, "当前为 non-mixable 时应优先保持 non-mixable")
    } else {
        throw SelfTestError.failed("non-mixable 位深匹配失败")
    }

    try check(
        PhysicalFormatMatcher.bestIndex(in: dacOptions, sampleRate: 48_000, bitDepth: 20, current: current32) == nil,
        "不支持的 20-bit 不应被强行匹配"
    )

    let speakerOptions = [44_100.0, 48_000.0, 96_000.0].map { pcmOption(rate: $0, bit: 32, flags: 0x09) }
    try check(
        PhysicalFormatMatcher.bestIndex(in: speakerOptions, sampleRate: 44_100, bitDepth: 24, current: nil) == nil,
        "仅支持 32-bit 的设备不应匹配出 24-bit"
    )

    let channelOptions = [
        pcmOption(rate: 48_000, bit: 24, channels: 8, flags: 0x0c),
        pcmOption(rate: 48_000, bit: 24, channels: 2, flags: 0x0c)
    ]
    if let index = PhysicalFormatMatcher.bestIndex(
        in: channelOptions, sampleRate: 48_000, bitDepth: 24, current: current32
    ) {
        try check(channelOptions[index].channels == 2, "切位深不应改变音频流声道数")
    } else {
        throw SelfTestError.failed("声道数匹配失败")
    }

    let rangedOption = PhysicalFormatOption(
        minimumSampleRate: 44_100, maximumSampleRate: 192_000,
        bitDepth: 24, channels: 2, formatID: 0x6c70_636d, formatFlags: 0x0c
    )
    try check(rangedOption.supports(sampleRate: 88_200) && !rangedOption.supports(sampleRate: 384_000), "连续采样率范围判断失败")

    let applePlaybackLog = "play> cm>> mediaFormatinfo = '<private>', sdFormatID = alac, sdBitDepth = 24 bit, asbdSampleRate = 192 kHz"
    let applePlayback = AppleMusicLogParser.parse(message: applePlaybackLog)
    try check(applePlayback?.format.sampleRate == 192_000, "Apple Music 播放日志采样率解析失败")
    try check(applePlayback?.format.bitDepth == 24, "Apple Music 播放日志位深解析失败")
    try check(applePlayback?.confidence == .activePlayback, "Apple Music 播放日志置信度错误")

    let appleDecoderLog = "ACAppleLosslessDecoder.cpp: Input format: 2 ch, 88200 Hz, from 24-bit source"
    let appleDecoder = AppleMusicLogParser.parse(message: appleDecoderLog)
    try check(appleDecoder?.format.sampleRate == 88_200, "Apple Music 解码日志采样率解析失败")
    try check(appleDecoder?.format.channels == 2, "Apple Music 解码日志声道解析失败")
    try check(appleDecoder?.confidence == .decoderFallback, "Apple Music 解码日志置信度错误")

    let lossyLog = "play> cm>> sdFormatID = aac, sdBitDepth = 16 bit, asbdSampleRate = 48 kHz"
    try check(AppleMusicLogParser.parse(message: lossyLog) == nil, "Apple Music 有损占位日志不应触发切换")

    let earlier = Date(timeIntervalSince1970: 100)
    let later = Date(timeIntervalSince1970: 200)
    let appleDetection = DetectedSourceFormat(
        player: .appleMusic,
        format: SourceAudioFormat(sampleRate: 88_200, bitDepth: 24, channels: 2, codec: "ALAC"),
        detectedAt: earlier
    )
    let neteaseDetection = DetectedSourceFormat(
        player: .neteaseMusic,
        format: SourceAudioFormat(sampleRate: 96_000, bitDepth: 24, channels: 2, codec: "FLAC"),
        detectedAt: later
    )
    let bothPlayers = Set(MusicPlayerID.allCases)
    try check(
        PlaybackArbitrator.preferredDetection(
            from: [appleDetection, neteaseDetection],
            enabledPlayers: bothPlayers,
            outputActivity: [.appleMusic: true, .neteaseMusic: false],
            activitySupported: true
        )?.player == .appleMusic,
        "暂停播放器不应抢占正在输出的播放器"
    )
    try check(
        PlaybackArbitrator.preferredDetection(
            from: [appleDetection, neteaseDetection],
            enabledPlayers: bothPlayers,
            outputActivity: [.appleMusic: true, .neteaseMusic: true],
            activitySupported: true
        )?.player == .neteaseMusic,
        "多个播放器输出时应采用最近数据"
    )
    try check(
        PlaybackArbitrator.preferredDetection(
            from: [appleDetection, neteaseDetection],
            enabledPlayers: bothPlayers,
            outputActivity: [.appleMusic: false, .neteaseMusic: false],
            activitySupported: true
        ) == nil,
        "没有播放器输出时不应驱动采样率"
    )
    try check(
        PlaybackArbitrator.preferredDetection(
            from: [appleDetection, neteaseDetection],
            enabledPlayers: bothPlayers,
            outputActivity: [:],
            activitySupported: false
        )?.player == .neteaseMusic,
        "旧系统应回退到最近数据源"
    )

    try check(
        FileAccess.isPermissionDenied(CocoaError(.fileWriteNoPermission)),
        "沙盒拒绝读取（Cocoa 513）应识别为权限问题"
    )
    try check(
        FileAccess.isPermissionDenied(NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
        ])),
        "EPERM 应识别为权限问题"
    )
    try check(
        !FileAccess.isPermissionDenied(CocoaError(.fileReadNoSuchFile)),
        "文件不存在不应识别为权限问题"
    )

    let suiteName = "io.github.music-rate-switcher.selftest"
    guard let testDefaults = UserDefaults(suiteName: suiteName) else {
        throw SelfTestError.failed("无法创建测试用 UserDefaults")
    }
    testDefaults.removePersistentDomain(forName: suiteName)
    let cacheAccess = NeteaseCacheAccess(defaults: testDefaults)
    try check(!cacheAccess.isGranted, "未授权时不应报告已授权")

    let cacheDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("mrs-selftest-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: cacheDir) }

    _ = cacheAccess.grant(cacheDir)
    try check(cacheAccess.isGranted, "授权后应处于已授权状态")
    try check(cacheAccess.covers(cacheDir), "授权目录应覆盖自身")
    try check(cacheAccess.covers(cacheDir.appendingPathComponent("123-_-_999.uc!")), "授权目录应覆盖其中的缓存文件")
    try check(!cacheAccess.covers(cacheDir.deletingLastPathComponent()), "不应覆盖授权目录的上级目录")
    try check(NeteaseCacheAccess(defaults: testDefaults).isGranted, "授权状态应可跨实例恢复")
    try check(
        NeteaseCacheAccess.defaultPickerDirectory(hint: cacheDir).path == cacheDir.path,
        "文件选择器应默认打开被拒绝的目录"
    )
    cacheAccess.revoke()
    try check(!NeteaseCacheAccess(defaults: testDefaults).isGranted, "撤销后不应再报告已授权")
    testDefaults.removePersistentDomain(forName: suiteName)

    try runDetectionTests()
    try runProcessOutputTest()

    print("PASS: \(checks) checks")
} catch {
    fputs("FAIL: \(error)\n", stderr)
    exit(1)
}

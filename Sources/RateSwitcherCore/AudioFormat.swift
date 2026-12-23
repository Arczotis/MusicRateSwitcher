import CoreAudio
import Foundation

public struct SourceAudioFormat: Equatable, Sendable, CustomStringConvertible {
    public let sampleRate: Double
    public let bitDepth: Int?
    public let channels: Int?
    public let codec: String
    public let duration: Double?

    public init(
        sampleRate: Double,
        bitDepth: Int? = nil,
        channels: Int? = nil,
        codec: String,
        duration: Double? = nil
    ) {
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.channels = channels
        self.codec = codec
        self.duration = duration
    }

    public var description: String {
        var parts = [Self.formatRate(sampleRate)]
        if let bitDepth { parts.append("\(bitDepth)-bit") }
        if let channels { parts.append("\(channels) ch") }
        parts.append(codec)
        return parts.joined(separator: " / ")
    }

    public static func formatRate(_ rate: Double) -> String {
        let kHz = rate / 1_000
        if abs(kHz.rounded() - kHz) < 0.001 {
            return String(format: "%.0f kHz", kHz)
        }
        return String(format: "%.1f kHz", kHz)
    }
}

public enum AudioFormatParseError: LocalizedError, Equatable {
    case insufficientData
    case unsupportedFormat
    case malformed(String)

    public var errorDescription: String? {
        switch self {
        case .insufficientData:
            return "音频头数据不足"
        case .unsupportedFormat:
            return "暂不支持这种音频格式"
        case .malformed(let reason):
            return "音频头格式异常：\(reason)"
        }
    }
}

/// How the output stream's physical bit depth is chosen.
public enum BitDepthMode: Equatable, Hashable, Sendable, CustomStringConvertible {
    case follow
    case fixed(Int)

    public static let fixedDepthRange: ClosedRange<Int> = 8...64

    public init?(storageValue: String) {
        if storageValue == "follow" {
            self = .follow
            return
        }
        guard let depth = Int(storageValue), Self.fixedDepthRange.contains(depth) else { return nil }
        self = .fixed(depth)
    }

    public var storageValue: String {
        switch self {
        case .follow: return "follow"
        case .fixed(let depth): return String(depth)
        }
    }

    public var fixedBitDepth: Int? {
        if case .fixed(let depth) = self { return depth }
        return nil
    }

    /// Returns the bit depth to write to the output stream, or `nil` to leave it untouched
    /// (follow mode when the source format does not report a bit depth).
    public func targetBitDepth(sourceBitDepth: Int?) -> Int? {
        switch self {
        case .follow: return sourceBitDepth.flatMap { $0 > 0 ? $0 : nil }
        case .fixed(let depth): return depth
        }
    }

    public var description: String {
        switch self {
        case .follow: return "跟随音乐"
        case .fixed(let depth): return "固定 \(depth)-bit"
        }
    }
}

/// Lightweight description of an `AudioStreamRangedDescription` so format selection stays testable.
public struct PhysicalFormatOption: Equatable, Sendable {
    public let minimumSampleRate: Double
    public let maximumSampleRate: Double
    public let bitDepth: Int
    public let channels: Int
    public let formatID: UInt32
    public let formatFlags: UInt32

    public init(
        minimumSampleRate: Double,
        maximumSampleRate: Double,
        bitDepth: Int,
        channels: Int,
        formatID: UInt32,
        formatFlags: UInt32
    ) {
        self.minimumSampleRate = minimumSampleRate
        self.maximumSampleRate = maximumSampleRate
        self.bitDepth = bitDepth
        self.channels = channels
        self.formatID = formatID
        self.formatFlags = formatFlags
    }

    public func supports(sampleRate: Double) -> Bool {
        sampleRate >= minimumSampleRate - 0.5 && sampleRate <= maximumSampleRate + 0.5
    }
}

public enum PhysicalFormatMatcher {
    // CoreAudioBaseTypes.h: kAudioFormatFlagIsPacked = 1 << 3, kAudioFormatFlagIsNonMixable = 1 << 6.
    private static let packedFlag: UInt32 = 1 << 3
    private static let nonMixableFlag: UInt32 = 1 << 6

    public static func supportedBitDepths(in options: [PhysicalFormatOption]) -> [Int] {
        Array(Set(options.map(\.bitDepth).filter { $0 > 0 })).sorted()
    }

    /// Picks a physical format for `sampleRate` + `bitDepth`, keeping the current stream's
    /// format family, mixable/non-mixable mode, channel count, and exact flags where possible.
    public static func bestIndex(
        in options: [PhysicalFormatOption],
        sampleRate: Double,
        bitDepth: Int,
        current: PhysicalFormatOption?
    ) -> Int? {
        var best: (index: Int, score: (Int, Int, Int, Int))?
        for (index, option) in options.enumerated() where option.bitDepth == bitDepth && option.supports(sampleRate: sampleRate) {
            let candidate = score(option, current: current)
            if let existing = best {
                if candidate < existing.score {
                    best = (index, candidate)
                }
            } else {
                best = (index, candidate)
            }
        }
        return best?.index
    }

    private static func score(
        _ option: PhysicalFormatOption,
        current: PhysicalFormatOption?
    ) -> (Int, Int, Int, Int) {
        guard let current else {
            let nonMixable = option.formatFlags & nonMixableFlag != 0 ? 1 : 0
            let notPacked = option.formatFlags & packedFlag != 0 ? 0 : 1
            return (0, nonMixable, 0, notPacked)
        }
        let formatFamilyDiff = option.formatID == current.formatID ? 0 : 1
        let mixabilityDiff = (option.formatFlags ^ current.formatFlags) & nonMixableFlag == 0 ? 0 : 1
        let channelDiff = option.channels == current.channels ? 0 : 1
        let flagsDiff = option.formatFlags == current.formatFlags ? 0 : 1
        return (formatFamilyDiff, mixabilityDiff, channelDiff, flagsDiff)
    }
}

import Darwin
import Foundation

public struct OpenAudioFile: Equatable, Sendable {
    public let path: String
    public let offset: Int64
    public let isWriteOnly: Bool

    public init(path: String, offset: Int64, isWriteOnly: Bool = false) {
        self.path = path
        self.offset = offset
        self.isWriteOnly = isWriteOnly
    }
}

/// Lists the audio files a process currently has open. The kernel supplies the paths, so this needs
/// no file access permission.
public final class OpenAudioFileScanner {
    // The kernel reports its own FREAD / FWRITE bits here, not the O_RDONLY / O_WRONLY values passed
    // to open(2): a read-only descriptor is 1, which would read as O_WRONLY.
    private static let readFlag: UInt32 = 0x1
    private static let writeFlag: UInt32 = 0x2

    private var descriptors: [proc_fdinfo] = []
    private var info = vnode_fdinfowithpath()

    public init() {}

    /// Returns the open files whose lowercased extension is in `extensions`. A full path `String` is
    /// only built for matches, because a player typically holds hundreds of unrelated files.
    public func scan(pid: pid_t, extensions: Set<String>) -> [OpenAudioFile] {
        let itemSize = MemoryLayout<proc_fdinfo>.stride
        let estimatedBytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard estimatedBytes > 0 else { return [] }
        let capacity = Int(estimatedBytes) / itemSize + 32
        if descriptors.count < capacity {
            descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
        }
        let actualBytes = descriptors.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard actualBytes > 0 else { return [] }

        let infoSize = Int32(MemoryLayout<vnode_fdinfowithpath>.stride)
        var results: [OpenAudioFile] = []
        for index in 0..<(Int(actualBytes) / itemSize) where descriptors[index].proc_fdtype == PROX_FDTYPE_VNODE {
            guard proc_pidfdinfo(pid, descriptors[index].proc_fd, PROC_PIDFDVNODEPATHINFO, &info, infoSize) == infoSize else { continue }
            let path: String? = withUnsafeBytes(of: &info.pvip.vip_path) { raw in
                let length = strnlen(raw.baseAddress!.assumingMemoryBound(to: CChar.self), raw.count)
                let bytes = raw[0..<length]
                guard let dot = bytes.suffix(9).lastIndex(of: 0x2e) else { return nil }
                let fileExtension = String(decoding: bytes[(dot + 1)...], as: UTF8.self).lowercased()
                return extensions.contains(fileExtension) ? String(decoding: bytes, as: UTF8.self) : nil
            }
            guard let path else { continue }
            results.append(OpenAudioFile(
                path: path,
                offset: info.pfi.fi_offset,
                isWriteOnly: info.pfi.fi_openflags & (Self.readFlag | Self.writeFlag) == Self.writeFlag
            ))
        }
        return results
    }
}

/// Decides which of a player's open files is the one being heard.
///
/// Players keep the next track open while preloading it. Read-offset growth tells the two apart, but
/// only over a long enough window: a decoder reads in bursts, so between two quick polls a preload
/// may be the only file that moved. Growth is therefore always judged against a sample at least
/// `window` old, however often `select` runs. The unambiguous cases — a single file, or the active
/// file having been closed — are answered immediately.
public struct ActiveFileSelector {
    public static let window: TimeInterval = 0.8

    private var samples: [(time: TimeInterval, offsets: [String: Int64])] = []
    private var activePath: String?

    public init() {}

    public mutating func reset() {
        samples.removeAll()
        activePath = nil
    }

    public mutating func select(from files: [OpenAudioFile], at now: TimeInterval) -> String? {
        let readable = files.filter { !$0.isWriteOnly }
        var offsets: [String: Int64] = [:]
        for file in readable.isEmpty ? files : readable {
            offsets[file.path] = max(offsets[file.path] ?? .min, file.offset)
        }
        defer {
            samples.append((now, offsets))
            // Keep exactly one sample older than the window to compare against.
            while samples.count > 1, now - samples[1].time >= Self.window { samples.removeFirst() }
        }
        activePath = pick(offsets, at: now)
        return activePath
    }

    private func pick(_ offsets: [String: Int64], at now: TimeInterval) -> String? {
        if offsets.count <= 1 { return offsets.keys.first }

        let activeIsOpen = activePath.map { offsets[$0] != nil } ?? false
        if let baseline = samples.last(where: { now - $0.time >= Self.window }) ?? (activeIsOpen ? nil : samples.first) {
            let moved = offsets.compactMap { path, offset in baseline.offsets[path].map { (path: path, delta: offset - $0) } }
                .filter { $0.delta > 0 }
            if let fastest = moved.max(by: { $0.delta < $1.delta }) { return fastest.path }
        }
        if activeIsOpen { return activePath }
        return offsets.max { $0.value == $1.value ? $0.key < $1.key : $0.value < $1.value }?.key
    }
}

import Darwin
import Foundation

public final class SodaPlaybackMonitor: SampleRateSource {
    public static let bundleIdentifier = MusicPlayerID.sodaMusic.bundleIdentifier
    public let player = MusicPlayerID.sodaMusic

    public var onStateChanged: ((SampleRateSourceState) -> Void)?
    public var onFormatChanged: ((DetectedSourceFormat) -> Void)?

    public var activityProcessIDs: [pid_t] {
        guard let root = RunningPlayers.shared.processIDs(for: player).first else { return [] }
        var result = [root]
        var pending = [root]
        var seen: Set<pid_t> = [root]
        while let parent = pending.popLast() {
            for child in Self.directChildren(of: parent) where seen.insert(child).inserted {
                result.append(child)
                pending.append(child)
            }
        }
        return result
    }

    private struct CacheFile {
        let url: URL
        let modifiedAt: Date
        let size: Int
    }

    private let queue = DispatchQueue(label: "io.github.music-rate-switcher.soda-music", qos: .userInitiated)
    private let cacheDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Containers/com.soda.music/Data/Library/Application Support/SodaMusic/LunaCacheV2", isDirectory: true)
    private var poller: PlayerPoller!
    private var pid: pid_t?
    private var activeURL: URL?
    private var lastFormat: SourceAudioFormat?
    private var lastState: SampleRateSourceState?
    private var failures = 0
    private var directoryStamp = timespec()
    private var lastScan = DispatchTime(uptimeNanoseconds: 0)

    /// Files already in the cache keep growing without touching the directory's own timestamp, so the
    /// folder is still re-listed at this interval even when nothing was added to it.
    private static let rescanInterval: TimeInterval = 0.8
    private static let quickRetries = 12

    public init() {
        poller = PlayerPoller(player: player, queue: queue) { [weak self] in self?.poll(force: $0) }
    }

    deinit { stop() }

    public func start() {
        queue.async {
            guard !self.poller.isStarted else { return }
            self.poller.start()
            Diagnostics.shared.info("汽水音乐播放监视器已启动")
        }
    }

    public func stop() {
        queue.sync {
            poller.stop()
            reset()
        }
    }

    public func refreshNow() { queue.async { self.poller.fire(force: true) } }

    public func setAudible(_ audible: Bool) { queue.async { self.poller.setAudible(audible) } }

    private func poll(force: Bool = false) {
        guard let runningPID = RunningPlayers.shared.processIDs(for: player).first else {
            if pid != nil { Diagnostics.shared.info("汽水音乐已退出") }
            reset()
            emit(.appNotRunning)
            return
        }
        if runningPID != pid {
            reset()
            pid = runningPID
            Diagnostics.shared.info("检测到汽水音乐进程 PID=\(runningPID)")
        }

        guard force || (lastFormat == nil && failures <= Self.quickRetries) || cacheMayHaveChanged() else { return }
        guard let selected = selectCurrentCacheFile() else {
            emit(.waitingForPlayback)
            return
        }
        let changedFile = selected.url != activeURL
        if changedFile {
            activeURL = selected.url
            lastFormat = nil
            failures = 0
            emit(.detecting(selected.url.lastPathComponent))
            Diagnostics.shared.info("汽水音乐当前缓存：\(selected.url.lastPathComponent)")
        }
        guard changedFile || force || lastFormat == nil else { return }

        do {
            let format = try AudioHeaderReader.readFormat(at: selected.url)
            failures = 0
            let detection = DetectedSourceFormat(player: player, format: format, identifier: selected.url.path)
            emit(.playing(detection))
            if format != lastFormat || changedFile {
                lastFormat = format
                Diagnostics.shared.info("汽水音乐源格式：\(format.description)")
                DispatchQueue.main.async { self.onFormatChanged?(detection) }
            }
        } catch {
            failures += 1
            if failures <= Self.quickRetries {
                queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    guard let self, self.activeURL == selected.url, self.lastFormat == nil else { return }
                    self.poller.fire(force: false)
                }
            }
            if failures == 1 {
                Diagnostics.shared.info("等待汽水音乐缓存头写入完整：\(error.localizedDescription)")
            } else if failures == Self.quickRetries * 2 {
                Diagnostics.shared.warning("暂时无法解析汽水音乐缓存：\(error.localizedDescription)")
            }
        }
    }

    private func cacheMayHaveChanged() -> Bool {
        var info = stat()
        guard stat(cacheDirectory.path, &info) == 0 else { return true }
        let stamp = info.st_mtimespec
        let added = stamp.tv_sec != directoryStamp.tv_sec || stamp.tv_nsec != directoryStamp.tv_nsec
        guard added || DispatchTime.now() >= lastScan + Self.rescanInterval else { return false }
        directoryStamp = stamp
        lastScan = .now()
        return true
    }

    private func selectCurrentCacheFile() -> CacheFile? {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return nil }

        let files = urls.compactMap { url -> CacheFile? in
            guard url.pathExtension.lowercased() == "bin",
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true,
                  let modifiedAt = values.contentModificationDate,
                  let size = values.fileSize,
                  size > 0
            else { return nil }
            return CacheFile(url: url, modifiedAt: modifiedAt, size: size)
        }
        guard let newestDate = files.map(\.modifiedAt).max() else { return nil }

        // 汽水会先创建当前曲目，再在数秒内预载后续曲目。取最新批次中最早创建/写完的文件。
        let newestBatch = files.filter { newestDate.timeIntervalSince($0.modifiedAt) <= 15 }
        return newestBatch.min {
            if $0.modifiedAt == $1.modifiedAt { return $0.size > $1.size }
            return $0.modifiedAt < $1.modifiedAt
        }
    }

    private static func directChildren(of parent: pid_t) -> [pid_t] {
        let capacity = proc_listchildpids(parent, nil, 0)
        guard capacity > 0 else { return [] }
        var children = [pid_t](repeating: 0, count: Int(capacity))
        let count = children.withUnsafeMutableBytes { buffer in
            proc_listchildpids(parent, buffer.baseAddress, Int32(buffer.count))
        }
        guard count > 0 else { return [] }
        return Array(children.prefix(Int(count))).filter { $0 > 0 }
    }

    private func reset() {
        pid = nil
        activeURL = nil
        lastFormat = nil
        failures = 0
        directoryStamp = timespec()
    }

    private func emit(_ state: SampleRateSourceState) {
        guard state != lastState else { return }
        lastState = state
        DispatchQueue.main.async { self.onStateChanged?(state) }
    }
}

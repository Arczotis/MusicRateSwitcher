import Darwin
import Foundation

public final class NeteasePlaybackMonitor: SampleRateSource {
    public static let bundleIdentifier = MusicPlayerID.neteaseMusic.bundleIdentifier
    public let player = MusicPlayerID.neteaseMusic

    public var onStateChanged: ((SampleRateSourceState) -> Void)?
    public var onFormatChanged: ((DetectedSourceFormat) -> Void)?

    private static let extensions: Set<String> = ["uc!", "flac", "mp3", "m4a", "mp4", "aac", "wav", "aif", "aiff"]
    /// A new cache file appears a moment before its header is written, so the first retries are quick.
    private static let retryDelays: [TimeInterval] = [0.03, 0.04, 0.05, 0.08, 0.1]
    private static let retryLimit: TimeInterval = 4
    private static let settledRetryInterval: TimeInterval = 1.5

    private let queue = DispatchQueue(label: "io.github.music-rate-switcher.netease-monitor", qos: .userInitiated)
    private var poller: PlayerPoller!
    private let scanner = OpenAudioFileScanner()
    private var selector = ActiveFileSelector()
    private var pid: pid_t?
    private var activeURL: URL?
    private var lastFormat: SourceAudioFormat?
    private var lastState: SampleRateSourceState?
    private var failures = 0
    private var failingSince: DispatchTime?
    private var nextAttempt = DispatchTime(uptimeNanoseconds: 0)
    private let cacheAccess: NeteaseCacheAccess

    public init(cacheAccess: NeteaseCacheAccess = .shared) {
        self.cacheAccess = cacheAccess
        poller = PlayerPoller(player: player, queue: queue) { [weak self] in self?.poll(force: $0) }
    }

    deinit { stop() }

    public func start() {
        queue.async {
            guard !self.poller.isStarted else { return }
            self.cacheAccess.startAccess()
            self.poller.start()
            Diagnostics.shared.info("网易云播放监视器已启动")
        }
    }

    public func stop() {
        queue.sync {
            poller.stop()
            reset()
        }
    }

    public func refreshNow() {
        queue.async {
            self.cacheAccess.startAccess()
            self.poller.fire(force: true)
        }
    }

    public func setAudible(_ audible: Bool) { queue.async { self.poller.setAudible(audible) } }

    private func poll(force: Bool = false) {
        guard let runningPID = activityProcessIDs.first else {
            if pid != nil { Diagnostics.shared.info("网易云音乐已退出") }
            reset()
            emit(.appNotRunning)
            return
        }
        if runningPID != pid {
            reset()
            pid = runningPID
            Diagnostics.shared.info("检测到网易云音乐进程 PID=\(runningPID)")
        }

        let files = scanner.scan(pid: runningPID, extensions: Self.extensions).filter {
            !$0.path.lowercased().hasSuffix(".uc!") || $0.path.contains("/\(NeteaseCacheAccess.cacheFolderName)/")
        }
        guard let path = selector.select(from: files, at: ProcessInfo.processInfo.systemUptime) else {
            activeURL = nil
            lastFormat = nil
            emit(.waitingForPlayback)
            return
        }
        let changedFile = path != activeURL?.path
        let url = changedFile ? URL(fileURLWithPath: path) : activeURL!
        if changedFile {
            activeURL = url
            lastFormat = nil
            clearFailures()
            emit(.detecting(url.lastPathComponent))
            Diagnostics.shared.info("检测当前播放文件：\(url.lastPathComponent)")
        }

        guard changedFile || force || (lastFormat == nil && DispatchTime.now() >= nextAttempt) else { return }
        do {
            let format = try AudioHeaderReader.readFormat(
                at: url,
                xorKey: url.pathExtension.lowercased() == "uc!" ? NeteaseCacheDecoder.xorKey : nil
            )
            clearFailures()
            let detection = DetectedSourceFormat(player: player, format: format, identifier: url.path)
            emit(.playing(detection))
            if format != lastFormat || changedFile {
                lastFormat = format
                Diagnostics.shared.info("源格式：\(format.description)")
                DispatchQueue.main.async { self.onFormatChanged?(detection) }
            }
        } catch where FileAccess.isPermissionDenied(error) {
            clearFailures()
            nextAttempt = .now() + Self.settledRetryInterval
            let directory = url.deletingLastPathComponent()
            if lastState != .permissionRequired(directory.path) {
                Diagnostics.shared.warning(permissionMessage(for: directory, error: error))
            }
            emit(.permissionRequired(directory.path))
        } catch {
            let message = error as? AudioFormatParseError == .insufficientData ? "缓存头尚未写入完整" : error.localizedDescription
            handleFailure(url: url, message: message)
        }
    }

    private func permissionMessage(for directory: URL, error: Error) -> String {
        let granted = cacheAccess.covers(directory.appendingPathComponent(NeteaseCacheAccess.cacheFolderName))
        let advice = granted
            ? "已选择缓存目录，但 macOS 仍然拒绝读取（\(directory.path)）。请在“系统设置 → 隐私与安全性 → 完全磁盘访问权限”中勾选 MusicRateSwitcher，然后重新打开 App"
            : "macOS 拒绝读取网易云音乐的缓存（\(directory.path)）。其他 App 的容器由系统保护，弹窗授权只在本次运行内有效；请在面板中点“选择目录”授权一次，或把 MusicRateSwitcher 加入“系统设置 → 隐私与安全性 → 完全磁盘访问权限”"
        return "\(advice)：\(error.localizedDescription)"
    }

    private func handleFailure(url: URL, message: String) {
        let now = DispatchTime.now()
        let since = failingSince ?? now
        failingSince = since
        failures += 1
        if failures == 1 { Diagnostics.shared.info("等待解析 \(url.lastPathComponent)：\(message)") }

        if now < since + Self.retryLimit {
            let delay = Self.retryDelays[min(failures, Self.retryDelays.count) - 1]
            nextAttempt = now + delay
            queue.asyncAfter(deadline: nextAttempt) { [weak self] in
                guard let self, self.activeURL == url, self.lastFormat == nil else { return }
                self.poller.fire(force: false)
            }
        } else {
            nextAttempt = now + Self.settledRetryInterval
            let text = "无法解析当前音频：\(message)"
            if lastState != .error(text) { Diagnostics.shared.warning(text) }
            emit(.error(text))
        }
    }

    private func clearFailures() {
        failures = 0
        failingSince = nil
        nextAttempt = DispatchTime(uptimeNanoseconds: 0)
    }

    private func reset() {
        pid = nil
        activeURL = nil
        lastFormat = nil
        selector.reset()
        clearFailures()
    }

    private func emit(_ state: SampleRateSourceState) {
        guard state != lastState else { return }
        lastState = state
        DispatchQueue.main.async { self.onStateChanged?(state) }
    }
}

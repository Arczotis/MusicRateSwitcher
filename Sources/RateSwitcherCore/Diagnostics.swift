import Foundation
import os

public final class Diagnostics {
    public static let shared = Diagnostics()

    private let logger = Logger(subsystem: "io.github.music-rate-switcher", category: "app")
    private let queue = DispatchQueue(label: "io.github.music-rate-switcher.diagnostics")
    private var recentLines: [String] = []
    private let formatter: ISO8601DateFormatter
    private var handle: FileHandle?
    private var loggedBytes = 0
    private static let maximumBytes = 2 * 1_024 * 1_024
    public let logURL: URL

    private init() {
        formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/MusicRateSwitcher", isDirectory: true)
        logURL = base.appendingPathComponent("MusicRateSwitcher.log")
    }

    public func info(_ message: String) { write("INFO", message) }
    public func warning(_ message: String) { write("WARN", message) }
    public func error(_ message: String) { write("ERROR", message) }

    public func recentText() -> String {
        queue.sync { recentLines.joined(separator: "\n") }
    }

    private func write(_ level: String, _ message: String) {
        logger.log("[\(level, privacy: .public)] \(message, privacy: .public)")
        let date = Date()
        queue.async {
            let line = "\(self.formatter.string(from: date)) [\(level)] \(message)"
            self.recentLines.append(line)
            if self.recentLines.count > 300 { self.recentLines.removeFirst(self.recentLines.count - 300) }
            let data = Data((line + "\n").utf8)
            // Unified logging remains available even if the file cannot be written.
            guard let handle = self.openHandle(), (try? handle.write(contentsOf: data)) != nil else {
                self.handle = nil
                return
            }
            self.loggedBytes += data.count
            self.rotateIfNeeded()
        }
    }

    /// Waits for everything logged so far to reach the file.
    public func flush() { queue.sync {} }

    /// The log stays open between lines; it is reopened if the file was deleted or replaced meanwhile.
    private func openHandle() -> FileHandle? {
        if let handle {
            var info = stat()
            if fstat(handle.fileDescriptor, &info) == 0, info.st_nlink > 0 { return handle }
            self.handle = nil
        }
        try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let descriptor = open(logURL.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { return nil }
        let opened = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        loggedBytes = Int((try? opened.seekToEnd()) ?? 0)
        handle = opened
        return opened
    }

    private func rotateIfNeeded() {
        guard loggedBytes > Self.maximumBytes else { return }
        handle = nil
        let oldURL = logURL.deletingLastPathComponent().appendingPathComponent("MusicRateSwitcher.old.log")
        try? FileManager.default.removeItem(at: oldURL)
        try? FileManager.default.moveItem(at: logURL, to: oldURL)
    }
}

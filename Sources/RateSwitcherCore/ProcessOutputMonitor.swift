import CoreAudio
import Darwin
import Foundation

/// Reports which of a set of processes (or their descendants) are sending audio to an output device.
///
/// Uses the Core Audio process objects available from macOS 14.2, and listens for their changes
/// rather than polling. "Started" is reported at once; "stopped" only after a short grace period,
/// because players tear their output down and rebuild it between tracks.
public final class ProcessOutputMonitor {
    public static var isSupported: Bool {
        if #available(macOS 14.2, *) { return true }
        return false
    }

    /// Called on the main queue with the watched process IDs that are currently audible.
    public var onChange: ((Set<pid_t>) -> Void)?

    static let silenceGrace: TimeInterval = 0.5
    /// Safety net for a missed notification; only runs while something is being watched.
    private static let recheckInterval: TimeInterval = 3

    private let queue = DispatchQueue(label: "io.github.music-rate-switcher.process-output", qos: .userInitiated)
    private let systemObject = AudioObjectID(kAudioObjectSystemObject)
    private var roots: Set<pid_t> = []
    private var tracked: [AudioObjectID: pid_t] = [:]
    private var ignored: Set<AudioObjectID> = []
    private var reported: Set<pid_t> = []
    private var silentSince: [pid_t: DispatchTime] = [:]
    private var listsProcesses = false
    private var timer: DispatchSourceTimer?
    private lazy var listListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.rescan() }
    private lazy var outputListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.evaluate() }

    public init() {}

    deinit {
        timer?.cancel()
        guard #available(macOS 14.2, *) else { return }
        for object in tracked.keys { setOutputListener(on: object, installed: false) }
        if listsProcesses { setListListener(installed: false) }
    }

    /// Replaces the set of processes to watch.
    public func watch(_ pids: Set<pid_t>) {
        guard #available(macOS 14.2, *) else { return }
        queue.async {
            guard pids != self.roots else { return }
            self.roots = pids
            self.ignored.removeAll()
            self.updateObservation()
            self.rescan()
        }
    }

    private func updateObservation() {
        guard #available(macOS 14.2, *) else { return }
        let wanted = !roots.isEmpty
        guard wanted != listsProcesses else { return }
        listsProcesses = wanted
        setListListener(installed: wanted)
        timer?.cancel()
        timer = nil
        guard wanted else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.recheckInterval, repeating: Self.recheckInterval, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.rescan() }
        self.timer = timer
        timer.resume()
    }

    /// Matches Core Audio's process objects against the watched processes.
    private func rescan() {
        guard #available(macOS 14.2, *) else { return }
        let objects = roots.isEmpty ? [] : processObjects()
        for (object, owner) in tracked where !objects.contains(object) || !roots.contains(owner) {
            setOutputListener(on: object, installed: false)
            tracked[object] = nil
        }
        ignored.formIntersection(objects)
        for object in objects where tracked[object] == nil && !ignored.contains(object) {
            if let pid: pid_t = property(object, kAudioProcessPropertyPID), let root = Self.ancestor(of: pid, in: roots) {
                tracked[object] = root
                setOutputListener(on: object, installed: true)
            } else {
                ignored.insert(object)
            }
        }
        evaluate()
    }

    private func evaluate() {
        guard #available(macOS 14.2, *) else { return }
        var running: Set<pid_t> = []
        for (object, root) in tracked where !running.contains(root) {
            if let value: UInt32 = property(object, kAudioProcessPropertyIsRunningOutput), value != 0 { running.insert(root) }
        }

        let now = DispatchTime.now()
        var audible = running
        silentSince = silentSince.filter { roots.contains($0.key) && !running.contains($0.key) }
        for pid in reported where roots.contains(pid) && !running.contains(pid) {
            if let since = silentSince[pid] {
                if now < since + Self.silenceGrace { audible.insert(pid) }
            } else {
                silentSince[pid] = now
                audible.insert(pid)
                queue.asyncAfter(deadline: now + Self.silenceGrace) { [weak self] in self?.evaluate() }
            }
        }

        guard audible != reported else { return }
        reported = audible
        DispatchQueue.main.async { self.onChange?(audible) }
    }

    /// Walks up the process tree: Electron-based players play audio from a helper process.
    static func ancestor(of pid: pid_t, in roots: Set<pid_t>) -> pid_t? {
        var current = pid
        for _ in 0..<8 {
            if roots.contains(current) { return current }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
            guard proc_pidinfo(current, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_ppid > 1 else { return nil }
            current = pid_t(info.pbi_ppid)
        }
        return nil
    }

    // MARK: - Core Audio plumbing

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    @available(macOS 14.2, *)
    private func setListListener(installed: Bool) {
        var address = Self.address(kAudioHardwarePropertyProcessObjectList)
        if installed { AudioObjectAddPropertyListenerBlock(systemObject, &address, queue, listListener) }
        else { AudioObjectRemovePropertyListenerBlock(systemObject, &address, queue, listListener) }
    }

    @available(macOS 14.2, *)
    private func setOutputListener(on object: AudioObjectID, installed: Bool) {
        // Core Audio accepts a listener for IsRunningOutput but only ever announces IsRunning, so the
        // latter is what actually wakes us; the former is kept in case a later release delivers it.
        for selector in [kAudioProcessPropertyIsRunning, kAudioProcessPropertyIsRunningOutput] {
            var address = Self.address(selector)
            if installed { AudioObjectAddPropertyListenerBlock(object, &address, queue, outputListener) }
            else { AudioObjectRemovePropertyListenerBlock(object, &address, queue, outputListener) }
        }
    }

    @available(macOS 14.2, *)
    private func processObjects() -> Set<AudioObjectID> {
        var address = Self.address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(systemObject, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard ids.withUnsafeMutableBytes({
            AudioObjectGetPropertyData(systemObject, &address, 0, nil, &size, $0.baseAddress!)
        }) == noErr else { return [] }
        return Set(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    private func property<T: FixedWidthInteger>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> T? {
        var address = Self.address(selector)
        var value = T.zero
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }
}

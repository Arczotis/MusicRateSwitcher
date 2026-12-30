import AppKit

/// Tracks which players are running from NSWorkspace launch/quit notifications, so nothing has to
/// ask LaunchServices on a timer and players that are not running cost nothing at all.
public final class RunningPlayers {
    public static let shared = RunningPlayers()

    private let lock = NSLock()
    private var pids: [MusicPlayerID: [pid_t]] = [:]
    private var observers: [UUID: (MusicPlayerID) -> Void] = [:]
    private var tokens: [NSObjectProtocol] = []

    private init() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            tokens.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      let player = MusicPlayerID.allCases.first(where: { $0.bundleIdentifier == app.bundleIdentifier })
                else { return }
                self?.update(player, excluding: name == NSWorkspace.didTerminateApplicationNotification ? app.processIdentifier : nil)
            })
        }
        for player in MusicPlayerID.allCases { pids[player] = Self.lookUp(player) }
    }

    public func processIDs(for player: MusicPlayerID) -> [pid_t] {
        lock.lock()
        defer { lock.unlock() }
        return pids[player] ?? []
    }

    /// Asks LaunchServices again, in case a notification was missed.
    public func rescan() {
        for player in MusicPlayerID.allCases { update(player, excluding: nil) }
    }

    /// Calls `handler`, on an arbitrary thread, whenever a player starts or quits.
    @discardableResult
    public func observe(_ handler: @escaping (MusicPlayerID) -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        observers[id] = handler
        lock.unlock()
        return id
    }

    func removeObserver(_ id: UUID) {
        lock.lock()
        observers[id] = nil
        lock.unlock()
    }

    private func update(_ player: MusicPlayerID, excluding quitting: pid_t?) {
        let current = Self.lookUp(player).filter { $0 != quitting }
        lock.lock()
        let changed = pids[player] != current
        pids[player] = current
        let handlers = changed ? Array(observers.values) : []
        lock.unlock()
        handlers.forEach { $0(player) }
    }

    private static func lookUp(_ player: MusicPlayerID) -> [pid_t] {
        NSRunningApplication.runningApplications(withBundleIdentifier: player.bundleIdentifier)
            .filter { !$0.isTerminated }
            .map(\.processIdentifier)
    }
}

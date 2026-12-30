import Foundation

/// Drives a monitor's `poll` only as often as the situation deserves:
/// not at all while the player is closed, lazily while it is open but silent, and quickly while it
/// is audible (and for a while afterwards, so the gap between two tracks stays responsive).
final class PlayerPoller {
    static let hotInterval: TimeInterval = 0.2
    static let idleInterval: TimeInterval = 1.5
    static let hotLinger: TimeInterval = 20

    private enum Cadence { case stopped, idle, hot }

    private let player: MusicPlayerID
    private let queue: DispatchQueue
    private let poll: (_ force: Bool) -> Void
    private var timer: DispatchSourceTimer?
    private var cadence = Cadence.stopped
    private var observer: UUID?
    private var audible = false
    private var hotUntil = DispatchTime(uptimeNanoseconds: 0)

    var isStarted: Bool { observer != nil }

    /// `poll` always runs on `queue`. All methods must be called on `queue`.
    init(player: MusicPlayerID, queue: DispatchQueue, poll: @escaping (_ force: Bool) -> Void) {
        self.player = player
        self.queue = queue
        self.poll = poll
    }

    deinit {
        timer?.cancel()
        if let observer { RunningPlayers.shared.removeObserver(observer) }
    }

    func start() {
        guard observer == nil else { return }
        observer = RunningPlayers.shared.observe { [weak self, player, queue] changed in
            guard changed == player else { return }
            queue.async { self?.fire(force: true) }
        }
        fire(force: true)
    }

    func stop() {
        if let observer { RunningPlayers.shared.removeObserver(observer) }
        observer = nil
        audible = false
        setCadence(.stopped)
    }

    func setAudible(_ value: Bool) {
        guard isStarted, value != audible else { return }
        audible = value
        if value { fire(force: false) } else { hotUntil = .now() + Self.hotLinger }
    }

    func fire(force: Bool) {
        guard isStarted else { return }
        poll(force)
        updateCadence()
    }

    private func updateCadence() {
        if RunningPlayers.shared.processIDs(for: player).isEmpty { setCadence(.stopped) }
        else if audible || DispatchTime.now() < hotUntil { setCadence(.hot) }
        else { setCadence(.idle) }
    }

    private func setCadence(_ next: Cadence) {
        guard next != cadence else { return }
        cadence = next
        timer?.cancel()
        timer = nil
        guard next != .stopped else { return }
        let interval = next == .hot ? Self.hotInterval : Self.idleInterval
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + interval,
            repeating: interval,
            leeway: next == .hot ? .milliseconds(20) : .milliseconds(500)
        )
        timer.setEventHandler { [weak self] in self?.fire(force: false) }
        self.timer = timer
        timer.resume()
    }
}

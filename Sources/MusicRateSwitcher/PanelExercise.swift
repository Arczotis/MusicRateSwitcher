#if DEBUG
import AppKit
import RateSwitcherCore

/// Debug-only: `MusicRateSwitcher --exercise <dir>` opens the real panel window with demo data, clicks
/// its controls with synthetic events, and reports what happened. Commands go to a recorder instead
/// of the app, so neither settings nor audio devices are touched.
final class PanelExercise: PanelActions {
    private var calls: [String] = []
    private var failures = 0

    static func run(outputDirectory: URL) -> Bool {
        let exercise = PanelExercise()
        exercise.perform(outputDirectory)
        return exercise.failures == 0
    }

    private func perform(_ directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let item = NSStatusBar.system.statusItem(withLength: 40)
        defer { NSStatusBar.system.removeStatusItem(item) }
        item.button?.title = "MRS"
        spin(0.4)
        guard let button = item.button else { return fail("没有菜单栏按钮") }

        let model = SnapshotRenderer.demoModel(playing: true)
        model.actions = self
        let panel = PanelController(model: model)
        for round in ["首次", "再次"] {
            let start = DispatchTime.now().uptimeNanoseconds
            panel.show(below: button)
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            print(String(format: "\(round)打开面板：%.1f ms", elapsed))
            spin(0.6)
            expect(panel.isVisible, "\(round)打开后面板应可见")
            if let window = NSApp.windows.first(where: { $0 is PanelWindow && $0.isVisible }), let screen = window.screen {
                expect(window.frame.maxY <= screen.visibleFrame.maxY, "\(round)打开后面板不应盖住菜单栏：\(window.frame)")
            }
            if round == "首次" {
                panel.close()
                spin(0.5)
                expect(!panel.isVisible, "关闭后面板应隐藏")
            }
        }
        guard let window = NSApp.windows.first(where: { $0 is PanelWindow && $0.isVisible }) else { return fail("找不到面板窗口") }
        SnapshotRenderer.write(window: window, to: directory.appendingPathComponent("window.png"))
        print("窗口 \(window.frame)，屏幕 \(window.screen?.visibleFrame ?? .zero)，key=\(window.isKeyWindow)")

        click(window, 323, 25, "automatic false")
        click(window, 139, 304, "open neteaseMusic")
        click(window, 139, 370, "player neteaseMusic false")
        click(window, 303, 370, "player sodaMusic true")
        click(window, 283, 472, "depth 24")
        click(window, 247, 472, "depth 16")
        click(window, 315, 522, "style detailed")
        click(window, 320, 563, "login false")
        click(window, 28, 607, "refresh")
        click(window, 62, 607, "midi")
        click(window, 130, 607, "about")
        click(window, 332, 607, "quit")
        openMenu(window, 180, 427, panel: panel, name: "设备菜单", expected: 4)
        openMenu(window, 96, 607, panel: panel, name: "诊断菜单", expected: 7)

        // A track change, caught mid-transition and after it.
        let format = SourceAudioFormat(sampleRate: 192_000, bitDepth: 24, channels: 2, codec: "ALAC")
        model.activeDetection = DetectedSourceFormat(player: .appleMusic, format: format)
        model.sync = .switching(192_000)
        spin(0.12)
        SnapshotRenderer.write(window: window, to: directory.appendingPathComponent("transition.png"))
        spin(1)
        SnapshotRenderer.write(window: window, to: directory.appendingPathComponent("after.png"))

        // Content that appears grows the window downwards; the top edge stays put.
        let before = window.frame
        model.players = model.players.map { row in
            var row = row
            if row.player == .neteaseMusic { row.phase = .permissionRequired }
            return row
        }
        spin(0.6)
        expect(window.frame.maxY == before.maxY && window.frame.height > before.height + 40, "出现授权提示时窗口应向下展开：\(before) → \(window.frame)")
        SnapshotRenderer.write(window: window, to: directory.appendingPathComponent("permission.png"))

        window.cancelOperation(nil)
        spin(0.4)
        expect(!panel.isVisible && !window.isVisible, "Esc 应关闭面板")
        print(failures == 0 ? "EXERCISE_OK" : "EXERCISE_FAILED: \(failures)")
    }

    /// `x`, `y` are measured from the panel's top-left corner.
    private func click(_ window: NSWindow, _ x: CGFloat, _ y: CGFloat, _ expected: String) {
        calls.removeAll()
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(mouse(type, window, x, y))
            spin(0.04)
        }
        spin(0.1)
        expect(calls == [expected], "点击 (\(x), \(y)) 应触发 \(expected)，实际 \(calls)")
    }

    private func openMenu(_ window: NSWindow, _ x: CGFloat, _ y: CGFloat, panel: PanelController, name: String, expected: Int) {
        var itemCount = 0
        var stayedOpen = false
        let token = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            guard let menu = note.object as? NSMenu else { return }
            itemCount = menu.items.count
            let timer = Timer(timeInterval: 0.3, repeats: false) { _ in
                stayedOpen = panel.isVisible
                menu.cancelTracking()
            }
            RunLoop.current.add(timer, forMode: .common)
        }
        window.sendEvent(mouse(.leftMouseDown, window, x, y))
        spin(0.2)
        NotificationCenter.default.removeObserver(token)
        expect(itemCount == expected, "\(name)应有 \(expected) 项，实际 \(itemCount)")
        expect(stayedOpen && panel.isVisible, "打开\(name)时面板不应消失")
    }

    private func mouse(_ type: NSEvent.EventType, _ window: NSWindow, _ x: CGFloat, _ y: CGFloat) -> NSEvent {
        NSEvent.mouseEvent(
            with: type, location: NSPoint(x: x, y: window.frame.height - y), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
        )!
    }

    private func spin(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if let event = NSApp.nextEvent(matching: .any, until: end, inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
        }
    }

    private func expect(_ condition: Bool, _ message: String) { if !condition { fail(message) } }

    private func fail(_ message: String) {
        failures += 1
        print("✗ \(message)")
    }

    func setAutomatic(_ enabled: Bool) { calls.append("automatic \(enabled)") }
    func setPlayer(_ player: MusicPlayerID, enabled: Bool) { calls.append("player \(player.rawValue) \(enabled)") }
    func openPlayer(_ player: MusicPlayerID) { calls.append("open \(player.rawValue)") }
    func selectDevice(uid: String?) { calls.append("device \(uid ?? "default")") }
    func setBitDepthMode(_ mode: BitDepthMode) { calls.append("depth \(mode.storageValue)") }
    func setMenuBarStyle(_ style: MenuBarStyle) { calls.append("style \(style.rawValue)") }
    func setLaunchAtLogin(_ enabled: Bool) { calls.append("login \(enabled)") }
    func refreshNow() { calls.append("refresh") }
    func openNeteaseCachePicker() { calls.append("picker") }
    func openFullDiskAccessSettings() { calls.append("disk access") }
    func copyNeteaseCachePath() { calls.append("copy path") }
    func openAudioMIDISetup() { calls.append("midi") }
    func showDiagnostics() { calls.append("diagnostics") }
    func openLog() { calls.append("log") }
    func copyDiagnostics() { calls.append("copy log") }
    func showAbout() { calls.append("about") }
    func quit() { calls.append("quit") }
}
#endif

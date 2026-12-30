import AppKit
import Darwin
import RateSwitcherCore
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, PanelActions {
    private let settings = AppSettings.shared
    private let audio = CoreAudioController()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let model = PanelModel()
    private lazy var panel = PanelController(model: model)
    private let windows = AuxiliaryWindows()
    private let outputMonitor = ProcessOutputMonitor()
    private lazy var sources: [MusicPlayerID: SampleRateSource] = [
        .appleMusic: AppleMusicPlaybackMonitor(),
        .neteaseMusic: NeteasePlaybackMonitor(),
        .qqMusic: QQMusicPlaybackMonitor(),
        .sodaMusic: SodaPlaybackMonitor()
    ]

    private var sourceStates: [MusicPlayerID: SampleRateSourceState] = [:]
    private var detections: [MusicPlayerID: DetectedSourceFormat] = [:]
    private var activeDetection: DetectedSourceFormat?
    private var devices: [AudioOutputDevice] = []
    private var switching = false
    private var pendingApply = false
    private var sync = SyncState.idle
    private var watchedPlayers: [pid_t: MusicPlayerID] = [:]
    private var outputActivity: [MusicPlayerID: Bool] = [:]
    private var playbackActivity: NSObjectProtocol?
    private var statusImageKey: StatusItemRenderer.Key?
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        if NSApp.activationPolicy() != .accessory { NSApp.setActivationPolicy(.accessory) }
        model.actions = self
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.imagePosition = .imageOnly
        }
        updateStatusItem()
        installTerminationHandlers()

        // Everything below talks to other processes (LaunchServices, coreaudiod, the bookmark agent)
        // and runs on background queues; results arrive on the main queue once the icon is visible.
        configureSources()
        audio.onDevicesChanged = { [weak self] in self?.handleDevices($0) }
        audio.refresh()
        outputMonitor.onChange = { [weak self] in self?.handleOutput(of: $0) }
        for (player, source) in sources where settings.isSourceEnabled(player) { source.start() }
        DispatchQueue.global(qos: .userInitiated).async {
            RunningPlayers.shared.observe { [weak self] _ in DispatchQueue.main.async { self?.updateWatchedPlayers() } }
            DispatchQueue.main.async { [weak self] in self?.updateWatchedPlayers() }
        }
        Diagnostics.shared.info("MusicRateSwitcher 已启动，自动切换=\(settings.autoSwitch)，位深模式=\(settings.bitDepthMode.description)")

        #if DEBUG
        if ProcessInfo.processInfo.environment["MRS_OPEN_PANEL"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.showPanel() }
        }
        #endif

        if !settings.hasShownWelcome {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self else { return }
                self.windows.showAbout(firstLaunch: true)
                self.settings.hasShownWelcome = true
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        sources.values.forEach { $0.stop() }
        NeteaseCacheAccess.shared.stopAccess()
        Diagnostics.shared.info("MusicRateSwitcher 已退出")
        Diagnostics.shared.flush()
    }

    private func configureSources() {
        for (player, source) in sources {
            sourceStates[player] = .appNotRunning
            source.onStateChanged = { [weak self] state in
                self?.handleState(state, from: player)
            }
            source.onFormatChanged = { [weak self] detection in
                self?.handleDetection(detection)
            }
            // Without per-process output information every running player has to be treated as audible.
            if !audio.supportsProcessOutputActivity { source.setAudible(true) }
        }
    }

    private func handleState(_ state: SampleRateSourceState, from player: MusicPlayerID) {
        sourceStates[player] = state
        if player == .neteaseMusic, case .permissionRequired(let directory) = state {
            if model.neteaseCacheHint != directory { model.neteaseCacheHint = directory }
        }
        switch state {
        case .appNotRunning, .waitingForPlayback, .permissionRequired, .error:
            detections[player] = nil
            if activeDetection?.player == player { choosePreferredDetection() }
        case .playing(let detection):
            detections[player] = detection
        case .detecting:
            break
        }
        refreshUI()
    }

    private func handleDetection(_ detection: DetectedSourceFormat) {
        guard settings.isSourceEnabled(detection.player) else { return }
        detections[detection.player] = detection
        arbitrate(reason: "\(detection.player.displayName) 检测到新曲目", forceApply: true)
    }

    private func handleDevices(_ updated: [AudioOutputDevice]) {
        let isFirstReport = devices.isEmpty
        let previousDefault = devices.first(where: \.isDefault)?.uid
        devices = updated
        refreshUI()
        if isFirstReport {
            if settings.bitDepthMode.fixedBitDepth != nil { applyCurrentFormat(reason: "启动时应用固定位深") }
        } else if previousDefault != updated.first(where: \.isDefault)?.uid {
            applyCurrentFormat(reason: "默认输出设备已变化")
        }
    }

    private func choosePreferredDetection() {
        activeDetection = PlaybackArbitrator.preferredDetection(
            from: Array(detections.values),
            enabledPlayers: Set(MusicPlayerID.allCases.filter(settings.isSourceEnabled)),
            outputActivity: outputActivity,
            activitySupported: audio.supportsProcessOutputActivity
        )
    }

    /// Points the output monitor at the enabled players that are running right now.
    private func updateWatchedPlayers() {
        watchedPlayers.removeAll()
        for player in MusicPlayerID.allCases where settings.isSourceEnabled(player) {
            for pid in RunningPlayers.shared.processIDs(for: player) { watchedPlayers[pid] = player }
        }
        outputMonitor.watch(Set(watchedPlayers.keys))
    }

    private func handleOutput(of pids: Set<pid_t>) {
        let audible = Set(pids.compactMap { watchedPlayers[$0] })
        for player in MusicPlayerID.allCases {
            let isAudible = audible.contains(player)
            guard (outputActivity[player] ?? false) != isAudible else { continue }
            outputActivity[player] = isAudible
            sources[player]?.setAudible(isAudible)
        }
        updatePlaybackActivity(isPlaying: !audible.isEmpty)

        let names = audible.map(\.displayName).sorted().joined(separator: "、")
        Diagnostics.shared.info("当前实际输出播放器：\(names.isEmpty ? "无" : names)")
        if audible.count > 1 { Diagnostics.shared.warning("多个播放器同时输出，采用最近更新的采样率数据") }
        arbitrate(reason: "播放器输出状态变化")
    }

    /// App Nap would stretch the detection timers to several seconds, so opt out — but only while
    /// something is playing. The Mac itself may still sleep.
    private func updatePlaybackActivity(isPlaying: Bool) {
        if isPlaying, playbackActivity == nil {
            playbackActivity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep,
                reason: "跟随正在播放的曲目切换采样率"
            )
        } else if !isPlaying, let activity = playbackActivity {
            ProcessInfo.processInfo.endActivity(activity)
            playbackActivity = nil
        }
    }

    private func arbitrate(reason: String, forceApply: Bool = false) {
        let previousPlayer = activeDetection?.player
        choosePreferredDetection()
        guard forceApply || previousPlayer != activeDetection?.player else { return }
        // The switch goes out first; redrawing can wait.
        if activeDetection != nil { applyCurrentFormat(reason: reason) }
        refreshUI()
    }

    private func installTerminationHandlers() {
        for signalNumber in [SIGTERM, SIGINT] {
            Darwin.signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signalSources.append(source)
        }
    }

    private func refreshUI() {
        if activeDetection == nil, !switching, settings.bitDepthMode.fixedBitDepth == nil { sync = .idle }
        updateStatusItem()
        if panel.isVisible { updateModel() }
    }

    /// Fills in everything the panel shows. Skipped while the panel is closed.
    private func updateModel() {
        func set<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<PanelModel, Value>, _ value: Value) {
            if model[keyPath: keyPath] != value { model[keyPath: keyPath] = value }
        }
        set(\.players, MusicPlayerID.allCases.map { player in
            PlayerRowState(
                player: player,
                phase: phase(for: player),
                isEnabled: settings.isSourceEnabled(player),
                isInstalled: player.isInstalled,
                isActive: activeDetection?.player == player
            )
        })
        set(\.activeDetection, activeDetection)
        set(\.devices, devices)
        set(\.selectedDevice, selectedDevice)
        set(\.followsSystemDefault, settings.selectedDeviceUID == nil)
        set(\.autoSwitch, settings.autoSwitch)
        set(\.bitDepthMode, settings.bitDepthMode)
        set(\.menuBarStyle, settings.menuBarStyle)
        set(\.sync, sync)
    }

    /// Facts only other processes can answer; read when the panel opens and after they are changed.
    private func updateSystemState() {
        MusicPlayerID.refreshInstallations()
        model.launchAtLogin = launchAtLoginEnabled
        model.launchAtLoginAvailable = Bundle.main.bundleURL.pathExtension.lowercased() == "app"
        model.neteaseGrantedPath = NeteaseCacheAccess.shared.grantedPath
    }

    private var selectedDevice: AudioOutputDevice? {
        if let uid = settings.selectedDeviceUID, let device = devices.first(where: { $0.uid == uid }) { return device }
        return devices.first(where: \.isDefault)
    }

    private func phase(for player: MusicPlayerID) -> PlayerPhase {
        guard settings.isSourceEnabled(player) else { return .disabled }
        switch sourceStates[player] ?? .appNotRunning {
        case .appNotRunning: return .notRunning
        case .waitingForPlayback: return .waiting
        case .detecting: return .detecting
        case .playing(let detection): return .playing(detection.format)
        case .permissionRequired: return .permissionRequired
        case .error(let message): return .error(message)
        }
    }

    private func sourceTitle(for player: MusicPlayerID) -> String {
        guard settings.isSourceEnabled(player) else { return "\(player.displayName)：已禁用" }
        switch sourceStates[player] ?? .appNotRunning {
        case .appNotRunning: return "\(player.displayName)：未运行"
        case .waitingForPlayback: return "\(player.displayName)：等待播放"
        case .detecting: return "\(player.displayName)：正在识别音频格式…"
        case .playing(let detection):
            let marker = activeDetection?.player == player ? " ●" : ""
            return "\(player.displayName)：\(detection.format.description)\(marker)"
        case .permissionRequired: return "\(player.displayName)：需要授权读取播放器数据"
        case .error(let message): return "\(player.displayName)：\(message)"
        }
    }

    private var outputTitle: String {
        guard let device = selectedDevice else { return "输出：不可用" }
        var parts = ["输出：\(device.name)", SourceAudioFormat.formatRate(device.sampleRate)]
        if let bitDepth = device.bitDepth { parts.append("\(bitDepth)-bit") }
        return parts.joined(separator: " · ")
    }

    private func updateStatusItem() {
        guard let button = statusItem.button else { return }
        let phase: StatusItemRenderer.Phase
        if activeDetection == nil { phase = .idle }
        else if switching { phase = .switching }
        else { phase = .playing }
        let key = StatusItemRenderer.Key(style: settings.menuBarStyle, phase: phase, format: activeDetection?.format)
        if key != statusImageKey {
            statusImageKey = key
            button.image = StatusItemRenderer.image(for: key)
            let rate = activeDetection.map { SourceAudioFormat.formatRate($0.format.sampleRate) } ?? "等待播放"
            button.setAccessibilityLabel("MusicRateSwitcher，\(rate)")
        }
        let sourceSummary = MusicPlayerID.allCases.map(sourceTitle).joined(separator: "\n")
        let toolTip = "\(sourceSummary)\n\(outputTitle)"
        if button.toolTip != toolTip { button.toolTip = toolTip }
    }

    // MARK: - Panel

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            panel.close()
            statusItem.menu = contextMenu()
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
            return
        }
        if panel.isVisible { panel.close() } else { showPanel() }
    }

    private func showPanel() {
        guard let button = statusItem.button else { return }
        updateSystemState()
        updateModel()
        panel.show(below: button)
        // Pick up changes made elsewhere, such as in Audio MIDI Setup, without holding up the panel.
        audio.refresh()
        DispatchQueue.global(qos: .utility).async { RunningPlayers.shared.rescan() }
    }

    private func contextMenu() -> NSMenu {
        let menu = NSMenu()
        let automatic = NSMenuItem(title: "自动匹配采样率与位深", action: #selector(toggleAutomaticFromMenu(_:)), keyEquivalent: "")
        automatic.state = settings.autoSwitch ? .on : .off
        menu.addItem(automatic)
        menu.addItem(NSMenuItem(title: "立即重新检测", action: #selector(refreshFromMenu(_:)), keyEquivalent: "r"))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "关于 MusicRateSwitcher", action: #selector(aboutFromMenu(_:)), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "退出 MusicRateSwitcher", action: #selector(quitFromMenu(_:)), keyEquivalent: "q"))
        menu.items.forEach { $0.target = self }
        return menu
    }

    @objc private func toggleAutomaticFromMenu(_ sender: Any?) { setAutomatic(!settings.autoSwitch) }
    @objc private func refreshFromMenu(_ sender: Any?) { refreshNow() }
    @objc private func aboutFromMenu(_ sender: Any?) { showAbout() }
    @objc private func quitFromMenu(_ sender: Any?) { quit() }

    private func applyCurrentFormat(reason: String) {
        guard settings.autoSwitch else { return }
        let mode = settings.bitDepthMode
        let sourceRate: Double
        let targetBitDepth: Int?
        if let detection = activeDetection {
            sourceRate = detection.format.sampleRate
            targetBitDepth = mode.targetBitDepth(sourceBitDepth: detection.format.bitDepth)
        } else if let fixedBitDepth = mode.fixedBitDepth {
            // Fixed bit depth applies immediately even while no player is producing a format.
            // Read the live rate so a rate changed in Audio MIDI Setup isn't overwritten from a stale cache.
            guard let device = audio.selectedDevice(uid: settings.selectedDeviceUID) ?? selectedDevice else { return }
            sourceRate = device.sampleRate
            targetBitDepth = fixedBitDepth
        } else {
            return
        }

        if switching {
            pendingApply = true
            return
        }
        switching = true
        pendingApply = false
        sync = .switching(sourceRate)
        audio.switchFormat(
            sourceRate: sourceRate,
            targetBitDepth: targetBitDepth,
            deviceUID: settings.selectedDeviceUID
        ) { [weak self] result in
            self?.finishSwitch(result, sourceRate: sourceRate, reason: reason)
        }
        refreshUI()
    }

    private func finishSwitch(_ result: OutputFormatSwitchResult, sourceRate: Double, reason: String) {
        switching = false
        switch result {
        case .unchanged(let device, let rate, _), .changed(let device, let rate, _):
            replace(device)
            sync = abs(sourceRate - rate) < 0.5 ? .matched(rate) : .fallback(requested: sourceRate, applied: rate)
        case .bitDepthFailed(let device, let rate, _, let message):
            replace(device)
            let fallbackNote = abs(rate - sourceRate) < 0.5
                ? ""
                : "采样率已回退到 \(SourceAudioFormat.formatRate(rate))；"
            sync = .bitDepthMismatch(rate: rate, message: fallbackNote + message)
            Diagnostics.shared.warning("\(reason)：\(message)")
        case .failed(let message):
            sync = .failed(message)
            Diagnostics.shared.error("\(reason)：\(message)")
            audio.refresh()
        }
        if pendingApply {
            applyCurrentFormat(reason: "处理切换期间收到的新状态")
        } else {
            refreshUI()
        }
    }

    /// The switch already reports the device's new state, so there is no need to query every device.
    private func replace(_ device: AudioOutputDevice) {
        if let index = devices.firstIndex(where: { $0.id == device.id }) { devices[index] = device }
    }

    // MARK: - PanelActions

    func setAutomatic(_ enabled: Bool) {
        settings.autoSwitch = enabled
        Diagnostics.shared.info("自动切换=\(settings.autoSwitch)")
        refreshUI()
        if settings.autoSwitch { applyCurrentFormat(reason: "用户开启自动切换") }
    }

    func setPlayer(_ player: MusicPlayerID, enabled: Bool) {
        guard let source = sources[player], settings.isSourceEnabled(player) != enabled else { return }
        settings.setSourceEnabled(enabled, player: player)
        if enabled {
            source.start()
            if !audio.supportsProcessOutputActivity { source.setAudible(true) }
        } else {
            source.stop()
            sourceStates[player] = .appNotRunning
            detections[player] = nil
            outputActivity[player] = nil
            if activeDetection?.player == player { choosePreferredDetection() }
        }
        updateWatchedPlayers()
        Diagnostics.shared.info("\(player.displayName) 数据源=\(enabled)")
        refreshUI()
        if enabled { source.refreshNow() }
    }

    func setBitDepthMode(_ mode: BitDepthMode) {
        guard settings.bitDepthMode != mode else { return }
        settings.bitDepthMode = mode
        Diagnostics.shared.info("位深模式=\(mode.description)")
        refreshUI()
        applyCurrentFormat(reason: "用户更改位深模式")
    }

    func setMenuBarStyle(_ style: MenuBarStyle) {
        settings.menuBarStyle = style
        refreshUI()
    }

    func selectDevice(uid: String?) {
        settings.selectedDeviceUID = uid
        Diagnostics.shared.info("目标设备=\(settings.selectedDeviceUID ?? "系统默认")")
        refreshUI()
        applyCurrentFormat(reason: "用户更改目标设备")
    }

    func refreshNow() {
        audio.refresh()
        for (player, source) in sources where settings.isSourceEnabled(player) { source.refreshNow() }
        applyCurrentFormat(reason: "用户手动刷新")
    }

    func openPlayer(_ player: MusicPlayerID) {
        guard let url = player.applicationURL else { return }
        panel.close()
        NSWorkspace.shared.openApplication(at: url, configuration: .init())
    }

    /// NetEase keeps its playback cache inside its own sandbox container, which
    /// macOS protects as "other app data": the consent dialog only lasts for
    /// one run and the Files & Folders switch does not persist, so the file
    /// picker grant is what we store (as a security-scoped bookmark).
    func openNeteaseCachePicker() {
        panel.close()
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = "授权"
        panel.message = "选中网易云音乐的 \(NeteaseCacheAccess.cacheFolderName) 缓存目录。MusicRateSwitcher 只读取其中的缓存文件头部，用来识别当前曲目的采样率。"
        panel.directoryURL = NeteaseCacheAccess.defaultPickerDirectory(
            hint: model.neteaseCacheHint.map { URL(fileURLWithPath: $0, isDirectory: true) }
        )
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let stored = NeteaseCacheAccess.shared.grant(url)
        Diagnostics.shared.info("已授权网易云缓存目录：\(url.path)（bookmark=\(stored ? "已保存" : "未保存")）")
        model.neteaseGrantedPath = NeteaseCacheAccess.shared.grantedPath
        sources[.neteaseMusic]?.refreshNow()
        verifyNeteaseAccess(at: url, stored: stored)
    }

    /// The picker grant applies right away. If macOS still refuses the read the
    /// user has to fall back to Full Disk Access — say so instead of leaving a
    /// silent "需要授权" row behind.
    private func verifyNeteaseAccess(at url: URL, stored: Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self else { return }
            let readable = (try? FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )) != nil
            guard readable else {
                Diagnostics.shared.warning("已选择 \(url.path)，但 macOS 仍然拒绝读取，需要完全磁盘访问权限")
                self.showAlert(
                    title: "系统仍然拒绝读取",
                    message: "目录已记录，但 macOS 依然不允许访问。请在面板中点“完全磁盘访问”，把 MusicRateSwitcher 加入列表，然后退出并重新打开它。"
                )
                return
            }
            Diagnostics.shared.info("网易云缓存目录授权校验通过")
            if !stored {
                Diagnostics.shared.warning("该目录的授权记录未能保存，重启 App 后可能需要重新授权")
            }
            self.sources[.neteaseMusic]?.refreshNow()
        }
    }

    func openFullDiskAccessSettings() {
        panel.close()
        NSWorkspace.shared.open(Self.fullDiskAccessSettingsURL)
    }

    func copyNeteaseCachePath() {
        guard let path = model.neteaseCacheHint ?? model.neteaseGrantedPath else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
        Diagnostics.shared.info("已复制网易云缓存路径：\(path)")
    }

    static let fullDiskAccessSettingsURL =
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!

    func openAudioMIDISetup() {
        panel.close()
        let url = URL(fileURLWithPath: "/System/Applications/Utilities/Audio MIDI Setup.app")
        NSWorkspace.shared.openApplication(at: url, configuration: .init())
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        guard #available(macOS 13.0, *), enabled != launchAtLoginEnabled else { return }
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            Diagnostics.shared.error("登录启动设置失败：\(error.localizedDescription)")
            showAlert(title: "无法更改登录启动", message: error.localizedDescription)
        }
        model.launchAtLogin = launchAtLoginEnabled
    }

    private var launchAtLoginEnabled: Bool {
        guard #available(macOS 13.0, *) else { return false }
        return SMAppService.mainApp.status == .enabled
    }

    func showDiagnostics() {
        panel.close()
        let sourceText = MusicPlayerID.allCases.map { sourceTitle(for: $0) }.joined(separator: "\n")
        let deviceText = devices.map { device -> String in
            var format = SourceAudioFormat.formatRate(device.sampleRate)
            if let bitDepth = device.bitDepth { format += " · \(bitDepth)-bit" }
            let supportedBits = device.supportedBitDepths.isEmpty
                ? ""
                : "（可用 \(device.supportedBitDepths.map(String.init).joined(separator: "/"))-bit）"
            return "• \(device.name) [\(device.uid)]：\(format)\(supportedBits)\(device.isDefault ? "（默认）" : "")"
        }.joined(separator: "\n")
        let text = """
        应用版本：\(model.version)
        系统：macOS \(ProcessInfo.processInfo.operatingSystemVersionString)
        网易云缓存授权：\(NeteaseCacheAccess.shared.grantedPath ?? "未授权")
        \(sourceText)
        \(outputTitle)
        自动切换：\(settings.autoSwitch ? "开启" : "关闭")
        位深模式：\(settings.bitDepthMode.description)
        当前播放器：\(activeDetection?.player.displayName ?? "无")
        目标设备：\(settings.selectedDeviceUID ?? "跟随系统默认")
        当前来源：\(activeDetection?.identifier ?? "无")

        音频设备：
        \(deviceText.isEmpty ? "• 无" : deviceText)
        """
        windows.showDiagnostics(text: text)
    }

    func openLog() {
        panel.close()
        NSWorkspace.shared.open(Diagnostics.shared.logURL)
    }

    func copyDiagnostics() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Diagnostics.shared.recentText(), forType: .string)
    }

    func showAbout() {
        panel.close()
        windows.showAbout(firstLaunch: false)
    }

    private func showAlert(title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .informational
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    func quit() { NSApp.terminate(nil) }
}

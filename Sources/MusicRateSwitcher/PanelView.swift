import AppKit
import RateSwitcherCore
import SwiftUI

/// Boolean view state. Plain `@State` is a macro in recent SDKs and the
/// Command Line Tools ship without the SwiftUI macro plugin, so view-local
/// flags live in a tiny observable object instead.
final class Flag: ObservableObject {
    @Published var value = false
}

// MARK: - Root

struct PanelView: View {
    @ObservedObject var model: PanelModel
    var onHeightChange: (CGFloat) -> Void = { _ in }
    static let width: CGFloat = 360

    /// Follows the source while something plays and rests on neutral otherwise.
    private var hue: Spectrum { .rate(model.activeDetection?.format.sampleRate) }

    var body: some View {
        VStack(spacing: 0) {
            Stage(model: model, hue: hue)
            VStack(spacing: 10) {
                PlayersCard(model: model, hue: hue)
                OutputCard(model: model, hue: hue)
                PreferencesCard(model: model, hue: hue)
                FooterView(model: model)
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 8)
            .background(alignment: .top) { Spill(hue: hue, lit: model.activeDetection != nil) }
        }
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .background(GeometryReader { proxy in
            Color.clear.preference(key: HeightKey.self, value: proxy.size.height)
        })
        .onPreferenceChange(HeightKey.self, perform: onHeightChange)
        .frame(maxHeight: .infinity, alignment: .top)
        .animation(.retune, value: hue)
    }

    private struct HeightKey: PreferenceKey {
        static let defaultValue: CGFloat = 0
        static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
    }
}

/// Light from the stage falling onto the controls below, so the two halves read as one object.
private struct Spill: View {
    let hue: Spectrum
    let lit: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack(alignment: .top) {
            if colorScheme == .dark { Palette.stage.opacity(0.55) }
            RadialGradient(
                colors: [hue.color.opacity(lit ? (colorScheme == .dark ? 0.26 : 0.3) : 0), .clear],
                center: .top,
                startRadius: 0,
                endRadius: 260
            )
            .frame(height: 260)
        }
    }
}

// MARK: - Stage

/// The instrument display: source rate, waveform, what the output is doing, and the rate scale.
private struct Stage: View {
    @ObservedObject var model: PanelModel
    let hue: Spectrum

    private var format: SourceAudioFormat? { model.activeDetection?.format }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Readout(format: format, outputRate: model.selectedDevice?.sampleRate, hue: hue)
                .padding(.top, 74)
            OutputStatus(model: model)
                .padding(.top, 6)
            if let device = model.selectedDevice, !device.supportedRates.isEmpty {
                RateScale(
                    rates: device.supportedRates,
                    current: device.sampleRate,
                    source: format?.sampleRate
                )
                .padding(.top, 16)
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 13)
        .background(alignment: .top) {
            SampleField(rate: format?.sampleRate, hue: hue)
                .frame(height: 104)
                .padding(.top, 42)
        }
        .background(StageBackground(hue: hue, lit: format != nil))
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    private var header: some View {
        HStack(spacing: 8) {
            if let player = model.activeDetection?.player {
                PlayerIcon(player: player, size: 22)
                Text(player.displayName).font(.system(size: 13, weight: .semibold))
                LiveBars(hue: hue).frame(width: 13, height: 11)
            } else {
                Text("等待播放")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(height: 22)
            }
            Spacer(minLength: 8)
            Text(model.autoSwitch ? "自动匹配" : "已暂停")
                .font(.system(size: 11.5))
                .foregroundStyle(.white.opacity(0.6))
            Toggle("自动匹配采样率与位深", isOn: Binding(
                get: { model.autoSwitch },
                set: { model.actions?.setAutomatic($0) }
            ))
            .toggleStyle(HueSwitchStyle(hue: hue))
            .help("自动匹配采样率与位深")
        }
    }
}

private struct Readout: View {
    let format: SourceAudioFormat?
    let outputRate: Double?
    let hue: Spectrum

    private var rate: Double? { format?.sampleRate ?? outputRate }

    var body: some View {
        HStack(alignment: .lastTextBaseline, spacing: 6) {
            RollingNumber(value: rate)
                .foregroundStyle(format == nil ? AnyShapeStyle(.white.opacity(0.5)) : AnyShapeStyle(
                    LinearGradient(colors: [.white, hue.color], startPoint: .init(x: 0.5, y: 0.35), endPoint: .bottom)
                ))
                .shadow(color: hue.color.opacity(format == nil ? 0 : 0.55), radius: 18)
            Text("kHz")
                .font(.system(size: 19, weight: .light))
                .foregroundStyle(.white.opacity(0.65))
            Spacer(minLength: 10)
            VStack(alignment: .trailing, spacing: 2) {
                if let format {
                    Text(format.qualityLabel)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(hue.color)
                    Text(specification(of: format))
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.75))
                } else {
                    Text("当前输出")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
            .lineLimit(1)
        }
        .frame(height: 76, alignment: .bottom)
        .accessibilityElement(children: .combine)
    }

    private func specification(of format: SourceAudioFormat) -> String {
        [format.bitDepth.map { "\($0)-bit" }, format.codec, format.channels == 2 ? nil : format.channelDescription]
            .compactMap { $0 }
            .joined(separator: "  ")
    }
}

/// Digits roll to their new value where the system supports it.
private struct RollingNumber: View {
    let value: Double?

    var body: some View {
        let text = Text(value.map(SourceAudioFormat.rateNumber) ?? "—")
            .font(.system(size: 84, weight: .light).width(.condensed))
            .monospacedDigit()
            .lineLimit(1)
        if #available(macOS 14.0, *) {
            text.contentTransition(.numericText(value: value ?? 0)).animation(.retune, value: value)
        } else {
            text
        }
    }
}

/// One sentence saying what the output device is doing about the source.
private struct OutputStatus: View {
    @ObservedObject var model: PanelModel

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(tint)
                .frame(width: 13)
            Text(sentence)
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, minHeight: 16, alignment: .leading)
    }

    private var hasTarget: Bool { model.activeDetection != nil || model.bitDepthMode.fixedBitDepth != nil }

    private var output: String {
        guard let device = model.selectedDevice else { return "没有输出设备" }
        let rate = SourceAudioFormat.formatRate(device.sampleRate)
        return device.bitDepth.map { "\(rate) / \($0)-bit" } ?? rate
    }

    private var sentence: String {
        guard model.selectedDevice != nil else { return "没有可用的输出设备" }
        guard model.autoSwitch else { return "输出保持在 \(output)" }
        guard hasTarget else { return "开始播放后自动匹配" }
        switch model.sync {
        case .idle: return "输出保持在 \(output)"
        case .switching(let rate): return "正在切换到 \(SourceAudioFormat.formatRate(rate))"
        case .matched:
            return model.activeDetection == nil ? "位深已固定，输出 \(output)" : "输出已匹配 \(output)"
        case .fallback(let requested, _):
            return "设备不支持 \(SourceAudioFormat.formatRate(requested))，输出 \(output)"
        case .bitDepthMismatch(_, let message), .failed(let message): return message
        }
    }

    private var symbol: String {
        guard model.selectedDevice != nil else { return "exclamationmark.triangle.fill" }
        guard model.autoSwitch else { return "pause.fill" }
        guard hasTarget else { return "music.note" }
        switch model.sync {
        case .idle: return "music.note"
        case .switching: return "arrow.triangle.2.circlepath"
        case .matched: return "checkmark"
        case .fallback: return "arrow.down.right"
        case .bitDepthMismatch, .failed: return "exclamationmark.triangle.fill"
        }
    }

    private var tint: Color {
        guard model.selectedDevice != nil else { return Palette.danger }
        guard model.autoSwitch, hasTarget else { return .white.opacity(0.6) }
        switch model.sync {
        case .fallback, .bitDepthMismatch: return Palette.warning
        case .failed: return Palette.danger
        default: return .white.opacity(0.85)
        }
    }
}

/// Every rate the device supports, laid out like a tuner dial in the rates' own colours, with a lit
/// needle on the one in use.
private struct RateScale: View {
    let rates: [Double]
    let current: Double
    let source: Double?

    private static let maximumCount = 9

    var body: some View {
        let shown = shownRates
        let index = shown.firstIndex { abs($0 - current) < 0.5 }
        GeometryReader { proxy in
            let column = proxy.size.width / CGFloat(max(shown.count, 1))
            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    ForEach(shown, id: \.self) { rate in
                        mark(rate, isCurrent: abs(rate - current) < 0.5).frame(width: column)
                    }
                }
                if let index {
                    Capsule()
                        .fill(Spectrum.rate(current).color)
                        .frame(width: max(18, column - 12), height: 3)
                        .shadow(color: Spectrum.rate(current).color, radius: 6)
                        .offset(x: CGFloat(index) * column + (column - max(18, column - 12)) / 2)
                }
            }
            .animation(.retune, value: current)
        }
        .frame(height: 22)
    }

    private func mark(_ rate: Double, isCurrent: Bool) -> some View {
        let isWanted = !isCurrent && source.map { abs($0 - rate) < 0.5 } ?? false
        return VStack(spacing: 5) {
            Capsule()
                .fill(Spectrum.rate(rate).color.opacity(0.38))
                .frame(height: 3)
                .padding(.horizontal, 6)
            Text(SourceAudioFormat.rateNumber(rate))
                .font(.system(size: 10.5, weight: isCurrent ? .semibold : .regular).width(.condensed))
                .monospacedDigit()
                .underline(isWanted)
                .foregroundStyle(.white.opacity(isCurrent ? 1 : isWanted ? 0.85 : 0.5))
                .lineLimit(1)
                .fixedSize()
        }
        .help(isCurrent ? "输出设备当前采样率" : isWanted ? "源采样率（设备当前未使用）" : "设备支持 \(SourceAudioFormat.formatRate(rate))")
    }

    /// Virtual devices can report a dozen rates; keep the music ones, and always the current one.
    private var shownRates: [Double] {
        let all = Array(Set(rates)).sorted()
        guard all.count > Self.maximumCount else { return all }
        let isCurrent = { (rate: Double) in abs(rate - current) < 0.5 }
        var result = Array(all.filter { $0 >= 44_000 || isCurrent($0) }.prefix(Self.maximumCount))
        if !result.contains(where: isCurrent), let missing = all.first(where: isCurrent) { result[result.count - 1] = missing }
        return result
    }
}

// MARK: - Players

private struct PlayersCard: View {
    @ObservedObject var model: PanelModel
    let hue: Spectrum

    var body: some View {
        VStack(spacing: 8) {
            HStack(alignment: .top, spacing: 4) {
                ForEach(model.players) { row in
                    PlayerTile(row: row, hue: hue, actions: model.actions)
                }
            }
            ForEach(model.players) { row in
                switch row.phase {
                case .permissionRequired: PermissionNotice(actions: model.actions)
                case .error(let message): Notice(text: "\(row.player.displayName)：\(message)")
                default: EmptyView()
                }
            }
        }
        .padding(6)
        .cardBackground()
    }
}

private struct PlayerTile: View {
    let row: PlayerRowState
    let hue: Spectrum
    weak var actions: PanelActions?
    @StateObject private var hovering = Flag()

    var body: some View {
        VStack(spacing: 7) {
            Button { actions?.openPlayer(row.player) } label: {
                VStack(spacing: 5) {
                    PlayerIcon(player: row.player, size: 36)
                        .saturation(row.isEnabled ? 1 : 0)
                        .opacity(row.isEnabled && row.isInstalled ? 1 : 0.45)
                        .shadow(color: row.isActive ? hue.color.opacity(0.7) : .clear, radius: 9)
                        .scaleEffect(hovering.value && row.isInstalled ? 1.06 : 1)
                        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: hovering.value)
                    VStack(spacing: 1) {
                        Text(row.player.displayName)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(row.isEnabled ? .primary : .secondary)
                        Text(status)
                            .font(.system(size: 10.5))
                            .monospacedDigit()
                            .foregroundStyle(needsAttention ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!row.isInstalled)
            .onHover { hovering.value = $0 }
            .help(tip)

            Toggle("\(row.player.displayName) 数据源", isOn: Binding(
                get: { row.isEnabled },
                set: { actions?.setPlayer(row.player, enabled: $0) }
            ))
            .toggleStyle(HueSwitchStyle(hue: hue, compact: true))
            .help(row.isEnabled ? "停用 \(row.player.displayName)" : "启用 \(row.player.displayName)")
        }
        .padding(.top, 9)
        .padding(.bottom, 9)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(row.isActive ? AnyShapeStyle(hue.color.opacity(0.17)) : AnyShapeStyle(Color.primary.opacity(hovering.value ? 0.05 : 0)))
        )
    }

    private var needsAttention: Bool {
        switch row.phase {
        case .permissionRequired, .error: return true
        default: return false
        }
    }

    private var status: String {
        switch row.phase {
        case .disabled: return "已停用"
        case .notRunning: return row.isInstalled ? "未运行" : "未安装"
        case .waiting: return "等待播放"
        case .detecting: return "正在识别"
        case .playing(let format): return SourceAudioFormat.formatRate(format.sampleRate)
        case .permissionRequired: return "需要授权"
        case .error: return "无法识别"
        }
    }

    private var tip: String {
        guard row.isInstalled else { return "未安装 \(row.player.displayName)" }
        if case .playing(let format) = row.phase { return "\(format.description)\n点按打开 \(row.player.displayName)" }
        return "打开 \(row.player.displayName)"
    }
}

private struct PermissionNotice: View {
    weak var actions: PanelActions?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("网易云音乐的缓存受系统保护。选中 \(NeteaseCacheAccess.cacheFolderName) 目录授权一次，之后无需再管。")
                .font(.system(size: 11.5))
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                PillButton(title: "选择目录", prominent: true) { actions?.openNeteaseCachePicker() }
                PillButton(title: "完全磁盘访问", prominent: false) { actions?.openFullDiskAccessSettings() }
                    .help("选择目录后仍被拒绝时，在系统设置里把 MusicRateSwitcher 加入列表，再重新打开 App")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.orange.opacity(0.13)))
    }
}

private struct Notice: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11.5))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.orange.opacity(0.13)))
    }
}

struct PillButton: View {
    let title: String
    let prominent: Bool
    let action: () -> Void
    @StateObject private var hovering = Flag()

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(prominent ? Color(nsColor: .windowBackgroundColor) : Color.primary)
                .padding(.horizontal, 11)
                .frame(height: 24)
                .background(Capsule().fill(Color.primary.opacity(prominent ? (hovering.value ? 0.75 : 0.88) : (hovering.value ? 0.16 : 0.1))))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering.value = $0 }
    }
}

struct PlayerIcon: View {
    let player: MusicPlayerID
    let size: CGFloat

    var body: some View {
        if let icon = player.applicationIcon {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
        } else {
            Image(systemName: player.fallbackSymbol)
                .font(.system(size: size * 0.46, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: size * 0.84, height: size * 0.84)
                .background(
                    RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                        .fill(Color(nsColor: player.tint).gradient)
                )
                .frame(width: size, height: size)
        }
    }
}

// MARK: - Output

private struct OutputCard: View {
    @ObservedObject var model: PanelModel
    let hue: Spectrum

    var body: some View {
        VStack(spacing: 0) {
            DeviceMenu(model: model)
            Divider().padding(.horizontal, 12)
            SettingRow(title: "输出位深") {
                SlidingChoice(options: depthOptions, selection: model.bitDepthMode, minimumWidth: 36) { option in
                    model.actions?.setBitDepthMode(option)
                } label: { option in
                    Text(option.fixedBitDepth.map(String.init) ?? "跟随").opacity(isSupported(option) ? 1 : 0.4)
                }
                .help(depthHelp)
            }
        }
        .cardBackground()
    }

    private var depthOptions: [BitDepthMode] {
        var depths = Set([16, 24, 32])
        depths.formUnion((model.selectedDevice?.supportedBitDepths ?? []).filter(BitDepthMode.fixedDepthRange.contains))
        if let fixed = model.bitDepthMode.fixedBitDepth { depths.insert(fixed) }
        return [.follow] + depths.sorted().map { .fixed($0) }
    }

    private func isSupported(_ mode: BitDepthMode) -> Bool {
        guard let depth = mode.fixedBitDepth, let supported = model.selectedDevice?.supportedBitDepths, !supported.isEmpty else { return true }
        return supported.contains(depth)
    }

    private var depthHelp: String {
        var text = "跟随：按源位深设置输出，源位深未知时保持不变。\n固定：换歌只改采样率，不改位深。"
        if let supported = model.selectedDevice?.supportedBitDepths, !supported.isEmpty {
            text += "\n当前设备支持 \(supported.map(String.init).joined(separator: " / "))-bit"
        }
        return text
    }
}

/// The whole row opens the device list.
private struct DeviceMenu: View {
    @ObservedObject var model: PanelModel
    @StateObject private var hovering = Flag()

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: deviceSymbol(model.selectedDevice?.name ?? ""))
                .font(.system(size: 16))
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(model.selectedDevice?.name ?? "没有可用的输出设备")
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(model.followsSystemDefault ? "跟随系统默认输出" : "固定使用此设备")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .frame(height: 48)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(hovering.value ? 0.05 : 0))
                .padding(3)
        )
        .contentShape(Rectangle())
        .overlay(
            NativeMenuButton(label: "更换输出设备", items: menuItems)
        )
        .onHover { hovering.value = $0 }
    }

    private func menuItems() -> [NativeMenuButton.Item] {
        let actions = model.actions
        return [
            .init(title: "跟随系统默认", isOn: model.followsSystemDefault) { actions?.selectDevice(uid: nil) },
            .separator
        ] + model.devices.map { device in
            .init(
                title: device.isDefault ? "\(device.name)（系统默认）" : device.name,
                isOn: !model.followsSystemDefault && model.selectedDevice?.uid == device.uid
            ) { actions?.selectDevice(uid: device.uid) }
        }
    }
}

/// An invisible control that opens a real `NSMenu`, so any artwork can act as a pop-up button.
struct NativeMenuButton: NSViewRepresentable {
    struct Item {
        var title = ""
        var isOn = false
        var isSeparator = false
        var action: () -> Void = {}

        static let separator = Item(isSeparator: true)
    }

    let label: String
    let items: () -> [Item]

    func makeNSView(context: Context) -> MenuView { MenuView() }

    func updateNSView(_ view: MenuView, context: Context) {
        view.items = items
        view.setAccessibilityLabel(label)
    }

    final class MenuView: NSView {
        var items: () -> [Item] = { [] }

        override init(frame: NSRect) {
            super.init(frame: frame)
            setAccessibilityElement(true)
            setAccessibilityRole(.popUpButton)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) { open() }

        override func accessibilityPerformPress() -> Bool {
            open()
            return true
        }

        private func open() {
            let menu = NSMenu()
            menu.autoenablesItems = false
            for item in items() {
                if item.isSeparator {
                    menu.addItem(.separator())
                    continue
                }
                let entry = ActionItem(title: item.title, handler: item.action)
                entry.state = item.isOn ? .on : .off
                menu.addItem(entry)
            }
            menu.minimumWidth = min(bounds.width, 220)
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: self)
        }
    }

    private final class ActionItem: NSMenuItem {
        private let handler: () -> Void

        init(title: String, handler: @escaping () -> Void) {
            self.handler = handler
            super.init(title: title, action: #selector(run), keyEquivalent: "")
            target = self
        }

        @available(*, unavailable)
        required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

        @objc private func run() { handler() }
    }
}

// MARK: - Preferences

private struct PreferencesCard: View {
    @ObservedObject var model: PanelModel
    let hue: Spectrum

    var body: some View {
        VStack(spacing: 0) {
            SettingRow(title: "菜单栏样式") {
                SlidingChoice(options: MenuBarStyle.allCases, selection: model.menuBarStyle, minimumWidth: 44) { style in
                    model.actions?.setMenuBarStyle(style)
                } label: { Text($0.title) }
            }
            Divider().padding(.horizontal, 12)
            SettingRow(title: "登录时启动") {
                Toggle("登录时启动", isOn: Binding(
                    get: { model.launchAtLogin },
                    set: { model.actions?.setLaunchAtLogin($0) }
                ))
                .toggleStyle(HueSwitchStyle(hue: hue))
                .disabled(!model.launchAtLoginAvailable)
            }
        }
        .cardBackground()
    }
}

private struct SettingRow<Accessory: View>: View {
    let title: String
    @ViewBuilder let accessory: Accessory

    var body: some View {
        HStack(spacing: 10) {
            Text(title).font(.system(size: 13))
            Spacer(minLength: 8)
            accessory
        }
        .padding(.leading, 12)
        .padding(.trailing, 9)
        .frame(height: 40)
    }
}

// MARK: - Footer

private struct FooterView: View {
    @ObservedObject var model: PanelModel

    var body: some View {
        HStack(spacing: 2) {
            FooterButton(symbol: "arrow.clockwise", help: "立即重新检测 (⌘R)") { model.actions?.refreshNow() }
                .keyboardShortcut("r", modifiers: .command)
            FooterButton(symbol: "slider.horizontal.3", help: "打开“音频 MIDI 设置”") { model.actions?.openAudioMIDISetup() }
            FooterButton(symbol: "stethoscope", help: "诊断") {}
                .overlay(NativeMenuButton(label: "诊断", items: diagnosticsItems))
            FooterButton(symbol: "info.circle", help: "关于 MusicRateSwitcher") { model.actions?.showAbout() }
            Spacer()
            Text(model.version)
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
                .padding(.trailing, 4)
            FooterButton(symbol: "power", help: "退出 MusicRateSwitcher (⌘Q)") { model.actions?.quit() }
                .keyboardShortcut("q", modifiers: .command)
        }
    }

    private func diagnosticsItems() -> [NativeMenuButton.Item] {
        let actions = model.actions
        return [
            .init(title: "显示诊断摘要") { actions?.showDiagnostics() },
            .init(title: "打开日志文件") { actions?.openLog() },
            .init(title: "复制最近日志") { actions?.copyDiagnostics() },
            .separator,
            .init(title: "选择网易云缓存目录") { actions?.openNeteaseCachePicker() },
            .init(title: "复制网易云缓存路径") { actions?.copyNeteaseCachePath() },
            .init(title: "完全磁盘访问权限") { actions?.openFullDiskAccessSettings() }
        ]
    }
}

private struct FooterButton: View {
    let symbol: String
    let help: String
    let action: () -> Void
    @StateObject private var hovering = Flag()

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13))
                .foregroundStyle(hovering.value ? .primary : .secondary)
                .frame(width: 32, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(hovering.value ? 0.08 : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering.value = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

// MARK: - Shared controls

/// Switch in the current rate's hue. Drawn rather than native because the system switch greys out in
/// a panel that belongs to an inactive app.
struct HueSwitchStyle: ToggleStyle {
    let hue: Spectrum
    var compact = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let height: CGFloat = compact ? 16 : 20
        return Button {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) { configuration.isOn.toggle() }
        } label: {
            Capsule()
                .fill(configuration.isOn ? AnyShapeStyle(hue.color) : AnyShapeStyle(Color.primary.opacity(0.18)))
                .overlay(Capsule().fill(Color.black.opacity(configuration.isOn ? 0.12 : 0)))
                .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                    Capsule()
                        .fill(.white)
                        .shadow(color: .black.opacity(0.25), radius: 1.5, y: 0.5)
                        .frame(width: height * 1.1)
                        .padding(2)
                }
                .frame(width: height * 1.9, height: height)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.45)
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}

/// Segmented control whose selection slides between equally wide options.
struct SlidingChoice<Option: Hashable, Label: View>: View {
    let options: [Option]
    let selection: Option
    let minimumWidth: CGFloat
    let onSelect: (Option) -> Void
    @ViewBuilder let label: (Option) -> Label

    var body: some View {
        let index = CGFloat(options.firstIndex(of: selection) ?? 0)
        HStack(spacing: 0) {
            ForEach(options, id: \.self) { option in
                let isSelected = option == selection
                Button { onSelect(option) } label: {
                    label(option)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? .primary : .secondary)
                        .frame(width: minimumWidth, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .background(alignment: .leading) {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color(nsColor: .thumb))
                .shadow(color: .black.opacity(0.16), radius: 2, y: 0.5)
                .frame(width: minimumWidth)
                .offset(x: index * minimumWidth)
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.07)))
        .animation(.spring(response: 0.3, dampingFraction: 0.82), value: selection)
    }
}

private extension NSColor {
    static let thumb = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.2) : .white
    }
}

private extension View {
    func cardBackground() -> some View {
        background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.05)))
    }
}

func deviceSymbol(_ deviceName: String) -> String {
    let name = deviceName.lowercased()
    if name.contains("airpods") { return "airpodspro" }
    if name.contains("耳机") || name.contains("headphone") || name.contains("headset") { return "headphones" }
    if name.contains("hdmi") || name.contains("display") || name.contains("显示器") { return "tv" }
    if name.contains("macbook") { return "laptopcomputer" }
    if name.contains("dac") || name.contains("usb") || name.contains("interface") { return "hifispeaker.fill" }
    return "hifispeaker"
}

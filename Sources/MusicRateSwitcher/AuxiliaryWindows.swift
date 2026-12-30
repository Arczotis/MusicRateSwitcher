import AppKit
import RateSwitcherCore
import SwiftUI

/// Hosts the About/Welcome and Diagnostics windows. Each is created lazily and
/// reused so repeated clicks just bring the existing window forward.
final class AuxiliaryWindows {
    static let repositoryURL = URL(string: "https://github.com/Arczotis/MusicRateSwitcher")!
    static let releasesURL = URL(string: "https://github.com/Arczotis/MusicRateSwitcher/releases")!
    static let email = "841530503@qq.com"

    private var aboutWindow: NSWindow?
    private var diagnosticsWindow: NSWindow?

    func showAbout(firstLaunch: Bool) {
        let view = AboutView(firstLaunch: firstLaunch) { [weak self] in self?.aboutWindow?.close() }
        aboutWindow = present(aboutWindow, title: firstLaunch ? "欢迎使用" : "关于 MusicRateSwitcher", view: view)
    }

    func showDiagnostics(text: String) {
        let view = DiagnosticsView(text: text)
        diagnosticsWindow = present(diagnosticsWindow, title: "诊断摘要", view: view, resizable: true)
    }

    private func present<Content: View>(_ existing: NSWindow?, title: String, view: Content, resizable: Bool = false) -> NSWindow {
        let window = existing ?? makeWindow(resizable: resizable)
        window.title = title
        let host = NSHostingController(rootView: view)
        window.contentViewController = host
        window.setContentSize(host.view.fittingSize)
        if existing == nil { window.center() }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        return window
    }

    private func makeWindow(resizable: Bool) -> NSWindow {
        var style: NSWindow.StyleMask = [.titled, .closable, .fullSizeContentView]
        if resizable { style.insert(.resizable) }
        let window = NSWindow(contentRect: .zero, styleMask: style, backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.level = .floating
        return window
    }
}

// MARK: - About

struct AboutView: View {
    let firstLaunch: Bool
    let dismiss: () -> Void

    private static let hue = Spectrum.rate(192_000)

    private var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 88, height: 88)
                    .shadow(color: Self.hue.color.opacity(0.7), radius: 22)
                Text(firstLaunch ? "欢迎使用 MusicRateSwitcher" : "MusicRateSwitcher")
                    .font(.system(size: 21, weight: .semibold))
                    .padding(.top, 10)
                Text("版本 \(version)")
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.6))
                    .padding(.top, 3)
                SpectrumLegend()
                    .padding(.top, 24)
            }
            .padding(.top, 36)
            .padding(.bottom, 18)
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity)
            .foregroundStyle(.white)
            .background(alignment: .top) {
                SampleField(rate: 192_000, hue: Self.hue)
                    .frame(height: 110)
                    .padding(.top, 24)
                    .opacity(0.55)
            }
            .background(StageBackground(hue: Self.hue))

            VStack(spacing: 18) {
                Text("识别正在播放的曲目，把输出设备切换到同样的采样率。面板和刻度的颜色就是采样率：从 44.1 kHz 的珊瑚红，到 384 kHz 的紫。")
                    .font(.system(size: 13))
                    .lineSpacing(3)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if firstLaunch {
                    VStack(alignment: .leading, spacing: 10) {
                        Tip(symbol: "menubar.arrow.up.rectangle", text: "点按菜单栏里的波形图标，打开控制面板")
                        Tip(symbol: "play.circle", text: "在 Apple Music、网易云、QQ 音乐或汽水音乐中开始播放，即自动匹配")
                        Tip(symbol: "lock.shield", text: "网易云首次使用时，在面板里点“选择目录”授权一次")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                HStack(spacing: 8) {
                    Button {
                        NSWorkspace.shared.open(AuxiliaryWindows.repositoryURL)
                    } label: {
                        Label("GitHub 点 Star", systemImage: "star")
                    }
                    .buttonStyle(PanelButtonStyle(prominent: false))

                    Button(firstLaunch ? "开始使用" : "关闭", action: dismiss)
                        .buttonStyle(PanelButtonStyle(prominent: true))
                        .keyboardShortcut(.defaultAction)
                }

                HStack(spacing: 14) {
                    Text("Arczotis")
                    Link(AuxiliaryWindows.email, destination: URL(string: "mailto:\(AuxiliaryWindows.email)")!)
                    Text("MIT License")
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
            .padding(24)
        }
        .frame(width: 400)
        .ignoresSafeArea()
    }

    private struct Tip: View {
        let symbol: String
        let text: String

        var body: some View {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
                Text(text)
                    .font(.system(size: 12.5))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Explains the colours: each rate in its own hue.
private struct SpectrumLegend: View {
    var body: some View {
        HStack(spacing: 6) {
            ForEach(Spectrum.legend, id: \.self) { rate in
                VStack(spacing: 5) {
                    Capsule()
                        .fill(Spectrum.rate(rate).color)
                        .frame(height: 3)
                        .shadow(color: Spectrum.rate(rate).color.opacity(0.8), radius: 5)
                    Text(SourceAudioFormat.rateNumber(rate))
                        .font(.system(size: 11).width(.condensed))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.8))
                }
            }
        }
    }
}

// MARK: - Diagnostics

private struct DiagnosticsView: View {
    let text: String
    @StateObject private var copied = Flag()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("诊断摘要").font(.system(size: 17, weight: .semibold))
                Text("反馈问题时附上这段信息会很有帮助").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            ScrollView {
                Text(text)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .frame(minHeight: 240)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.05)))
            HStack {
                Button("打开日志文件") { NSWorkspace.shared.open(Diagnostics.shared.logURL) }
                    .buttonStyle(PanelButtonStyle(prominent: false, fullWidth: false))
                Spacer()
                Button(copied.value ? "已复制" : "复制摘要") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    copied.value = true
                }
                .buttonStyle(PanelButtonStyle(prominent: true, fullWidth: false))
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 34)
        .padding(.bottom, 18)
        .frame(minWidth: 460, idealWidth: 480, minHeight: 380)
    }
}

struct PanelButtonStyle: ButtonStyle {
    var prominent: Bool
    var fullWidth = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .lineLimit(1)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .padding(.horizontal, 16)
            .frame(height: 34)
            .foregroundStyle(prominent ? Color(nsColor: .windowBackgroundColor) : Color.primary)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(prominent ? 0.9 : 0.08))
            )
            .opacity(configuration.isPressed ? 0.75 : 1)
            .contentShape(Rectangle())
    }
}

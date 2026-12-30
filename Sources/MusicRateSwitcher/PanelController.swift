import AppKit
import SwiftUI

/// Shows the control panel under the menu bar icon.
///
/// The SwiftUI content is built when first opened and let go a while after closing, so an app that
/// sits in the menu bar all day does not carry its interface along.
final class PanelController: NSObject, NSWindowDelegate {
    static let cornerRadius: CGFloat = 22
    private static let releaseDelay: TimeInterval = 20

    private let model: PanelModel
    private var window: PanelWindow?
    private var clickMonitor: Any?
    private var releaseWork: DispatchWorkItem?
    private var lastClosed = Date.distantPast
    private var anchor = NSPoint.zero
    private weak var button: NSStatusBarButton?

    private(set) var isVisible = false

    init(model: PanelModel) {
        self.model = model
    }

    func show(below button: NSStatusBarButton) {
        // The click that should close the panel first takes its key status away; do not reopen it.
        guard !isVisible, Date().timeIntervalSince(lastClosed) > 0.2, let buttonWindow = button.window else { return }
        releaseWork?.cancel()
        releaseWork = nil
        isVisible = true
        self.button = button

        let window = self.window ?? makeWindow()
        self.window = window
        let icon = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let area = (buttonWindow.screen ?? NSScreen.main)?.visibleFrame ?? icon
        let x = min(max(icon.midX - PanelView.width / 2, area.minX + 8), area.maxX - PanelView.width - 8)
        anchor = NSPoint(x: x, y: min(icon.minY, area.maxY) - 6)
        window.contentView?.layoutSubtreeIfNeeded()
        resize(toHeight: window.host.fittingSize.height)

        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let frame = window.frame
        window.alphaValue = 0
        if !still { window.setFrameOrigin(NSPoint(x: frame.minX, y: frame.minY + 8)) }
        window.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = still ? 0.1 : 0.2
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
            window.animator().alphaValue = 1
            if !still { window.animator().setFrame(frame, display: true) }
        }
        button.highlight(true)
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.close()
        }
    }

    func close() {
        guard isVisible, let window else { return }
        isVisible = false
        lastClosed = Date()
        button?.highlight(false)
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            window.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            guard let self, !self.isVisible else { return }
            window.orderOut(nil)
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isVisible else { return }
            self.window?.delegate = nil
            self.window?.contentView = nil
            self.window = nil
            malloc_zone_pressure_relief(nil, 0)
        }
        releaseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.releaseDelay, execute: work)
    }

    func windowDidResignKey(_ notification: Notification) { close() }

    /// The top edge stays under the menu bar; content that appears or disappears moves the bottom.
    private func resize(toHeight height: CGFloat) {
        guard let window, height > 0 else { return }
        let frame = NSRect(x: anchor.x, y: anchor.y - height, width: PanelView.width, height: height)
        if window.frame != frame { window.setFrame(frame, display: true) }
    }

    private func makeWindow() -> PanelWindow {
        let host = NSHostingView(rootView: PanelView(model: model) { [weak self] height in
            DispatchQueue.main.async {
                guard let self, self.isVisible else { return }
                self.resize(toHeight: height)
            }
        })
        let window = PanelWindow(host: host)
        window.delegate = self
        window.onCancel = { [weak self] in self?.close() }
        return window
    }
}

final class PanelWindow: NSPanel {
    let host: NSView
    var onCancel: (() -> Void)?

    init(host: NSView) {
        self.host = host
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: PanelView.width, height: 600),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .statusBar
        isReleasedWhenClosed = false
        isMovable = false
        animationBehavior = .none
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
        contentView = Self.backdrop(around: host)
    }

    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) { onCancel?() }

    private static func backdrop(around host: NSView) -> NSView {
        let radius = PanelController.cornerRadius
        let backdrop = NSVisualEffectView()
        backdrop.material = .popover
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        backdrop.maskImage = mask(radius: radius)
        host.wantsLayer = true
        host.layer?.cornerRadius = radius
        host.layer?.cornerCurve = .continuous
        host.layer?.masksToBounds = true
        host.autoresizingMask = [.width, .height]
        host.frame = backdrop.bounds
        backdrop.addSubview(host)
        return backdrop
    }

    private static func mask(radius: CGFloat) -> NSImage {
        let side = radius * 2 + 1
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }
}

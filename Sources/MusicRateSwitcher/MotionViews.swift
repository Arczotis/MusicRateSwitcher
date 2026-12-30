import AppKit
import SwiftUI

/// Motion here runs entirely in Core Animation: the window server moves finished layers, and this
/// process does no work per frame.

/// A drifting waveform with its samples marked. The dots and stems stand as close together as the
/// sample rate is high, so 192 kHz visibly traces the curve more finely than 44.1 kHz.
struct SampleField: NSViewRepresentable {
    let rate: Double?
    let hue: Spectrum

    func makeNSView(context: Context) -> SampleFieldView { SampleFieldView() }

    func updateNSView(_ view: SampleFieldView, context: Context) { view.show(rate: rate, hue: hue) }
}

final class SampleFieldView: NSView {
    private let strip = CALayer()
    private let tiles = [CALayer(), CALayer()]
    /// The same drawing mirrored, dimmed and drifting the other way, for depth.
    private let echo = CALayer()
    private let echoTiles = [CALayer(), CALayer()]
    private let fade = CAGradientLayer()
    private var rate: Double?
    private var hue = Spectrum.neutral
    private var drawnSize = CGSize.zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        fade.colors = [0, 1, 1, 0].map { CGColor(gray: 0, alpha: $0) }
        fade.locations = [0, 0.22, 0.78, 1]
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        layer?.mask = fade
        tiles.forEach(strip.addSublayer)
        echoTiles.forEach(echo.addSublayer)
        echo.opacity = 0.2
        layer?.addSublayer(echo)
        layer?.addSublayer(strip)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(rate: Double?, hue: Spectrum) {
        guard rate != self.rate || hue != self.hue else { return }
        self.rate = rate
        self.hue = hue
        redraw(animated: drawnSize != .zero)
    }

    override func layout() {
        super.layout()
        guard bounds.size != drawnSize, bounds.width > 0 else { return }
        drawnSize = bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = bounds
        for layer in [strip, echo] {
            layer.bounds = bounds
            layer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        }
        for (index, tile) in Array(tiles.enumerated()) + Array(echoTiles.enumerated()) {
            tile.frame = CGRect(x: CGFloat(index) * bounds.width, y: 0, width: bounds.width, height: bounds.height)
        }
        CATransaction.commit()
        redraw(animated: false)
        drift()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, drawnSize != .zero {
            redraw(animated: false)
            drift()
        }
    }

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private func drift() {
        for (layer, from, to, duration) in [(strip, 0, -bounds.width, 16.0), (echo, -bounds.width, 0, 27.0)] {
            layer.removeAnimation(forKey: "drift")
            guard !reduceMotion else { continue }
            let animation = CABasicAnimation(keyPath: "sublayerTransform.translation.x")
            animation.fromValue = from
            animation.toValue = to
            animation.duration = duration
            animation.repeatCount = .infinity
            animation.isRemovedOnCompletion = false
            layer.add(animation, forKey: "drift")
        }
    }

    private func redraw(animated: Bool) {
        guard drawnSize != .zero, let image = drawPeriod(scale: window?.backingScaleFactor ?? 2) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for tile in tiles + echoTiles {
            if animated {
                let transition = CATransition()
                transition.type = .fade
                transition.duration = 0.5
                tile.add(transition, forKey: "contents")
                if !reduceMotion {
                    let spring = CASpringAnimation(keyPath: "transform.scale.y")
                    spring.fromValue = 0.15
                    spring.toValue = echoTiles.contains(tile) ? -0.7 : 1
                    spring.damping = 11
                    spring.stiffness = 130
                    spring.duration = spring.settlingDuration
                    tile.add(spring, forKey: "swell")
                }
            }
            tile.contents = image
        }
        for tile in echoTiles {
            tile.transform = CATransform3DMakeScale(1, -0.7, 1)
        }
        CATransaction.commit()
    }

    /// Draws one seamless period; two copies side by side make an endless strip.
    private func drawPeriod(scale: CGFloat) -> CGImage? {
        let width = drawnSize.width, height = drawnSize.height
        guard let context = CGContext(
            data: nil, width: Int(width * scale), height: Int(height * scale), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.scaleBy(x: scale, y: scale)

        let middle = height / 2
        let amplitude = (height / 2 - 10) * (rate == nil ? 0.1 : 1)
        func level(_ x: CGFloat) -> CGFloat {
            let turn = x / width * 2 * .pi
            return middle + amplitude * (0.56 * sin(2 * turn) + 0.3 * sin(3 * turn + 0.9) + 0.14 * sin(5 * turn + 2.1))
        }

        let curve = CGMutablePath()
        for x in stride(from: CGFloat(-12), through: width + 12, by: 1) {
            let point = CGPoint(x: x, y: level(x))
            if x == -12 { curve.move(to: point) } else { curve.addLine(to: point) }
        }
        let count = Self.sampleCount(for: rate)
        let spacing = width / CGFloat(count)
        let radius = min(2.1, max(1.05, spacing * 0.2))
        let positions = (-2...(count + 2)).map { CGFloat($0) * spacing }

        // Stems, from the zero line to the curve.
        context.setStrokeColor(hue.cgColor.copy(alpha: 0.26)!)
        context.setLineWidth(min(1, spacing * 0.28))
        for x in positions {
            context.move(to: CGPoint(x: x, y: middle))
            context.addLine(to: CGPoint(x: x, y: level(x)))
        }
        context.strokePath()

        // The continuous signal underneath, then the samples taken from it.
        context.setStrokeColor(hue.cgColor.copy(alpha: 0.5)!)
        context.setLineWidth(1.2)
        context.addPath(curve)
        context.strokePath()

        context.setShadow(offset: .zero, blur: 7 * scale, color: hue.cgColor)
        context.setFillColor(CGColor(srgbRed: 0.4 + hue.red * 0.6, green: 0.4 + hue.green * 0.6, blue: 0.4 + hue.blue * 0.6, alpha: rate == nil ? 0.45 : 1))
        for x in positions {
            context.addEllipse(in: CGRect(x: x - radius, y: level(x) - radius, width: radius * 2, height: radius * 2))
        }
        context.fillPath()
        return context.makeImage()
    }

    /// Dots across the panel. Compressed, because a literal 8× between 44.1 and 352.8 would not fit.
    static func sampleCount(for rate: Double?) -> Int {
        guard let rate else { return 30 }
        return Int((30 * pow(max(rate, 22_050) / 44_100, 0.72)).rounded())
    }
}

/// Equaliser bars marking the player that is being heard.
struct LiveBars: NSViewRepresentable {
    let hue: Spectrum

    func makeNSView(context: Context) -> LiveBarsView { LiveBarsView() }

    func updateNSView(_ view: LiveBarsView, context: Context) { view.color = hue.cgColor }
}

final class LiveBarsView: NSView {
    private let bars = [CALayer(), CALayer(), CALayer()]

    var color: CGColor? {
        didSet { bars.forEach { $0.backgroundColor = color } }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for bar in bars {
            bar.anchorPoint = CGPoint(x: 0.5, y: 0)
            layer?.addSublayer(bar)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        let width = bounds.width / 4
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, bar) in bars.enumerated() {
            bar.bounds = CGRect(x: 0, y: 0, width: width, height: bounds.height)
            bar.position = CGPoint(x: width / 2 + CGFloat(index) * width * 1.5, y: 0)
            bar.cornerRadius = width / 2
        }
        CATransaction.commit()
        animate()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { animate() }
    }

    private func animate() {
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for (bar, timing) in zip(bars, [(0.46, 0.35), (0.34, 0.2), (0.58, 0.45)]) {
            bar.removeAnimation(forKey: "level")
            bar.transform = CATransform3DMakeScale(1, still ? 0.7 : 1, 1)
            guard !still else { continue }
            let level = CABasicAnimation(keyPath: "transform.scale.y")
            level.fromValue = timing.1
            level.toValue = 1
            level.duration = timing.0
            level.autoreverses = true
            level.repeatCount = .infinity
            level.isRemovedOnCompletion = false
            level.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            bar.add(level, forKey: "level")
        }
    }
}

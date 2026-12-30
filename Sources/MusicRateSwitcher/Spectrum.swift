import AppKit
import SwiftUI

/// The app's colour language: every sample rate has its own hue, the way high-end DACs show the rate
/// with a coloured light. Rates climb the visible spectrum, so the colour alone says how high it is.
struct Spectrum: Equatable {
    let red: Double
    let green: Double
    let blue: Double

    private init(_ red: Double, _ green: Double, _ blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    var color: Color { Color(.sRGB, red: red, green: green, blue: blue) }
    var cgColor: CGColor { CGColor(srgbRed: red, green: green, blue: blue, alpha: 1) }

    static let neutral = Spectrum(0.62, 0.66, 0.74)

    static func rate(_ rate: Double?) -> Spectrum {
        guard let rate, rate > 0 else { return neutral }
        switch rate {
        case ..<46_000: return Spectrum(1.00, 0.42, 0.40)   // 44.1 and below: coral
        case ..<66_000: return Spectrum(1.00, 0.61, 0.27)   // 48: orange
        case ..<92_000: return Spectrum(0.98, 0.80, 0.29)   // 88.2: gold
        case ..<130_000: return Spectrum(0.33, 0.87, 0.55)  // 96: green
        case ..<184_000: return Spectrum(0.22, 0.85, 0.86)  // 176.4: cyan
        case ..<270_000: return Spectrum(0.32, 0.64, 1.00)  // 192: blue
        case ..<368_000: return Spectrum(0.52, 0.51, 1.00)  // 352.8: indigo
        case ..<540_000: return Spectrum(0.77, 0.47, 1.00)  // 384: violet
        default: return Spectrum(1.00, 0.62, 0.90)          // 705.6 and up: rose
        }
    }

    static let legend: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
}

enum Palette {
    /// Near-black glass the instrument display sits on.
    static let stage = Color(.sRGB, red: 0.035, green: 0.04, blue: 0.055)
    static let warning = Color(.sRGB, red: 1.0, green: 0.72, blue: 0.3)
    static let danger = Color(.sRGB, red: 1.0, green: 0.45, blue: 0.42)
}

extension Animation {
    /// Shared by everything that changes with the rate, so hue, needle and digits move as one.
    static let retune = Animation.spring(response: 0.55, dampingFraction: 0.82)
}

/// The dark, hue-lit backdrop used by the panel and the About window.
struct StageBackground: View {
    let hue: Spectrum
    var lit = true

    var body: some View {
        ZStack {
            Palette.stage
            RadialGradient(
                colors: [hue.color.opacity(lit ? 0.42 : 0.12), hue.color.opacity(lit ? 0.1 : 0.03), .clear],
                center: .init(x: 0.5, y: 0.42),
                startRadius: 0,
                endRadius: 250
            )
            LinearGradient(colors: [.black.opacity(0.35), .clear, .black.opacity(0.45)], startPoint: .top, endPoint: .bottom)
        }
    }
}

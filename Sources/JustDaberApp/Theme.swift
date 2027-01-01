import SwiftUI
import JustDaberCore

/// The one place for colours, sizes, corners and motion.
enum Theme {
    enum Ink {
        static let primary = Color.white
        static let secondary = Color.white.opacity(0.72)
        static let label = Color.white.opacity(0.78)
        static let warning = Color(hex: 0xFF9F0A)
        /// For text in the windows, where the plain orange is too dark on a card.
        static let caution = Color(hex: 0xFFB340)
        static let success = Color(hex: 0x4CD38A)
        static let accent = Color(hex: 0xFFAF86)
    }

    /// Switches, check marks and the ring around the field in use.
    static let accent = Color(hex: 0xE8692B)

    /// The base of the windows, from top to bottom.
    enum Graphite { static let top: UInt32 = 0x26282D, bottom: UInt32 = 0x17181B }

    enum Font {
        static let title = SwiftUI.Font.system(size: 18, weight: .semibold)
        static let group = SwiftUI.Font.system(size: 13, weight: .semibold)
        static let body = SwiftUI.Font.system(size: 13)
        static let detail = SwiftUI.Font.system(size: 12)
        static let reading = SwiftUI.Font.system(size: 14)
    }

    enum Fill {
        static let prominent = 0.14
        static let card = 0.09
        static let group = 0.07
        static let main = 0.20
        static let mainHover = 0.28
        static let off = 0.18
        static let hover = 0.20
        static let hairline = Color.white.opacity(0.08)
    }

    enum Corner {
        static let surface: CGFloat = 24
        static let notice: CGFloat = 20
        static let card: CGFloat = 12
        static let small: CGFloat = 10
        static let icon: CGFloat = 9
        static let check: CGFloat = 4
    }

    enum Space {
        static let tight: CGFloat = 8
        static let row: CGFloat = 10
        static let edge: CGFloat = 12
        static let group: CGFloat = 16
    }

    /// How strong the light is where it says something.
    enum Strength { static let card = 0.8, success = 0.35, warning = 0.6 }

    /// Smooth, without a bounce. SwiftUI springs can be turned round halfway.
    static func motion(reduced: Bool) -> Animation? { reduced ? nil : .spring(response: 0.22, dampingFraction: 1) }

    static func rounded(_ radius: CGFloat) -> RoundedRectangle { RoundedRectangle(cornerRadius: radius, style: .continuous) }

    /// The two lights under a surface. The first two pairs come from the logo.
    struct Glow: Equatable {
        let left: UInt32, right: UInt32
        static let dictation = Glow(left: 0xFF4F5E, right: 0xFFB03C)
        static let mix = Glow(left: 0xFF4F5E, right: 0x8F7BFF)
        static let quiet = Glow(left: 0xFF9F0A, right: 0xFF9F0A)
        static let success = Glow(left: 0x4CD38A, right: 0x4CD38A)
        static func language(mixed: Bool) -> Glow { mixed ? .mix : .dictation }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

/// Black, with a soft light rising from both bottom corners and a hairline edge. Nothing is drawn outside the shape.
struct GlowSurface<S: InsettableShape>: View {
    let shape: S
    let glow: Theme.Glow
    var strength = 1.0
    /// How much black covers the light at the bottom edge.
    var shade = 0.55

    var body: some View {
        ZStack {
            Color.black
            GlowLight(glow: glow).equatable().opacity(strength)
            LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.12),
                                   .init(color: .black.opacity(shade), location: 1)], startPoint: .top, endPoint: .bottom)
        }
        .overlay(shape.strokeBorder(Theme.Fill.hairline, lineWidth: 1))
        .clipShape(shape)
    }
}

private struct GlowLight: View, Equatable {
    let glow: Theme.Glow

    var body: some View {
        Canvas { context, size in
            for (x, hex) in [(0.08, glow.left), (0.92, glow.right)] {
                let color = Color(hex: hex)
                var light = context
                light.translateBy(x: size.width * x, y: size.height * 1.08)
                light.scaleBy(x: size.width * 0.95, y: size.height * 0.90)
                light.fill(Path(ellipseIn: CGRect(x: -1, y: -1, width: 2, height: 2)),
                           with: .radialGradient(Gradient(colors: [color, color.opacity(0)]), center: .zero, startRadius: 0, endRadius: 0.72))
            }
        }
    }
}

/// Thin bars, newest on the right. Levels run from `HUDWaveformNormalizer.rest` to 1.
struct WaveBars: Shape {
    static let bar: CGFloat = 2, gap: CGFloat = 1, lowest: CGFloat = 2, highest: CGFloat = 20
    let levels: [Double]

    static func width(_ count: Int) -> CGFloat { CGFloat(count) * (bar + gap) - gap }

    static func height(_ level: Double) -> CGFloat {
        let rest = HUDWaveformNormalizer.rest
        return lowest + (highest - lowest) * CGFloat(min(1, max(0, (level - rest) / (1 - rest))))
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let left = rect.midX - Self.width(levels.count) / 2
        for (i, level) in levels.enumerated() {
            let height = Self.height(level)
            path.addRoundedRect(in: CGRect(x: left + CGFloat(i) * (Self.bar + Self.gap), y: rect.midY - height / 2, width: Self.bar, height: height),
                                cornerSize: CGSize(width: 1, height: 1))
        }
        return path
    }
}

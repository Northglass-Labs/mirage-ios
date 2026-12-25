import SwiftUI

/// One color in each appearance. Someone who asks iOS for more contrast gets the strong one.
struct Tone: Sendable {
    let dark: UInt32
    let light: UInt32
    var strongDark: UInt32?
    var strongLight: UInt32?

    func value(dark isDark: Bool, strong: Bool) -> UInt32 {
        isDark ? (strong ? strongDark : nil) ?? dark : (strong ? strongLight : nil) ?? light
    }

    var color: UIColor {
        UIColor { traits in
            let value = value(dark: traits.userInterfaceStyle == .dark, strong: traits.accessibilityContrast == .high)
            func part(_ shift: UInt32) -> CGFloat { CGFloat(value >> shift & 0xFF) / 255 }
            return UIColor(red: part(16), green: part(8), blue: part(0), alpha: 1)
        }
    }

    /// Behind chats.
    static let ink = Tone(dark: 0x100C1B, light: 0xFFFFFF)
    /// Behind lists with rows of their own.
    static let paper = Tone(dark: 0x100C1B, light: 0xF2F2F7)
    /// Mirage's own color, for what can be tapped and for your own messages.
    static let glow = Tone(dark: 0xD5B4FF, light: 0x6330CC, strongDark: 0xE9D7FF, strongLight: 0x4A1FA3)
    /// Text and symbols on it.
    static let onGlow = Tone(dark: 0x100C1B, light: 0xFFFFFF)
    static let lagoon = Tone(dark: 0x362257, light: 0xE9DFFB)
    /// What others write.
    static let bubble = Tone(dark: 0x282432, light: 0xEDEAF2)
    static let muted = Tone(dark: 0xBFB4CF, light: 0x584F69, strongDark: 0xDDD5E8, strongLight: 0x3D3549)
    static let caution = Tone(dark: 0xFF9F0A, light: 0xA14600, strongDark: 0xFFB340, strongLight: 0x7A3000)
    static let danger = Tone(dark: 0xFF807A, light: 0xC4001A)
    static let photo = Tone(dark: 0xFF6B96, light: 0xC71F58)
    static let message = Tone(dark: 0x54B3FF, light: 0x0A63C7)
}

extension Color {
    static let ink = Color(uiColor: Tone.ink.color)
    static let paper = Color(uiColor: Tone.paper.color)
    static let glow = Color(uiColor: Tone.glow.color)
    static let onGlow = Color(uiColor: Tone.onGlow.color)
    static let lagoon = Color(uiColor: Tone.lagoon.color)
    static let bubble = Color(uiColor: Tone.bubble.color)
    static let muted = Color(uiColor: Tone.muted.color)
    static let caution = Color(uiColor: Tone.caution.color)
    static let danger = Color(uiColor: Tone.danger.color)
    static let photo = Color(uiColor: Tone.photo.color)
    static let message = Color(uiColor: Tone.message.color)
    // The same in both, for pictures and what is drawn on them.
    static let violet = Color(red: 0.56, green: 0.32, blue: 1)
    static let dusk = Color(red: 0.212, green: 0.133, blue: 0.341)
    static let blush = Color(red: 1, green: 0.88, blue: 0.976)
    /// White text is legible on it. The paste button needs that, or iOS asks for permission after all.
    static let iris = Color(red: 0.388, green: 0.188, blue: 0.8)
}

extension View {
    /// Goes right after an alert or question, so that its buttons keep the system's color. Everything
    /// before that keeps Mirage's.
    func systemButtons() -> some View { tint(.blue) }

    /// For a list or form.
    func listPage() -> some View {
        scrollContentBackground(.hidden).background(Color.paper.ignoresSafeArea())
            // At half height, iOS 26 makes a sheet of glass and tints the rows with what is behind them.
            // Pulled up, they would turn gray.
            .presentationBackground(Color.paper)
    }
}

/// The one main action of a page: the system's prominent button, as wide as the page.
struct PrimaryAction: PrimitiveButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        Button(role: configuration.role, action: configuration.trigger) {
            configuration.label
                .font(.headline).frame(maxWidth: .infinity)
                // The system would pick white, also on the light violet of the dark appearance.
                .foregroundStyle(enabled ? AnyShapeStyle(Color.onGlow) : AnyShapeStyle(.secondary))
        }
        .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large)
        .tint(.glow)
    }
}

/// A round button over a picture.
struct CircleControl: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.title3.weight(.medium))
            .foregroundStyle(.white).frame(width: 52, height: 52)
            .pictureGlass(in: Circle())
            .opacity(configuration.isPressed ? 0.65 : 1)
    }
}

extension View {
    /// Dark enough for white symbols on any picture.
    @ViewBuilder func pictureGlass(in shape: some Shape) -> some View {
        if #available(iOS 26, *) {
            contentShape(shape).glassEffect(.regular.tint(.black.opacity(0.35)).interactive(), in: shape)
        } else {
            background(.black.opacity(0.64), in: shape).overlay(shape.stroke(.white.opacity(0.22)))
        }
    }
}

struct Wordmark: View {
    var body: some View {
        HStack(spacing: 10) {
            VStack(spacing: 3) {
                Circle().trim(from: 0.5, to: 1).frame(width: 25, height: 25)
                    .frame(height: 13, alignment: .top)
                Capsule().frame(width: 37, height: 3)
                Capsule().frame(width: 23, height: 3)
                Capsule().frame(width: 10, height: 2)
            }
            .foregroundStyle(Color.glow)
            Text("Mirage").font(.system(size: 31, weight: .semibold, design: .rounded)).tracking(-1)
        }
        .foregroundStyle(.white)
        .alwaysDark()
    }
}

/// The same by day and by night.
struct Horizon: View {
    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            let horizon = h * 0.64
            let sun = CGPoint(x: w * 0.5, y: horizon - w * 0.087)
            let bounds = Path(CGRect(origin: .zero, size: size))
            context.fill(bounds, with: .radialGradient(
                Gradient(colors: [Color(red: 0.73, green: 0.47, blue: 1), .lagoon, .ink]),
                center: sun, startRadius: 0, endRadius: w * 0.83))
            func noise(_ i: Int) -> CGFloat {
                let v = sin(CGFloat(i) * 37.13) * 4761.57
                return v - floor(v)
            }
            for i in 1...75 {
                let r = 0.4 + noise(i) * 1.8
                let rect = CGRect(x: noise(i+91) * w, y: noise(i+23) * horizon, width: r, height: r)
                context.fill(Path(ellipseIn: rect), with: .color(.white.opacity(0.5)))
            }
            let radius = w * 0.137
            for i in 1...3 {
                let r = radius * (1 + CGFloat(i*i) * 0.13)
                let ring = CGRect(x: sun.x-r, y: sun.y-r, width: 2*r, height: 2*r)
                context.stroke(Path(ellipseIn: ring), with: .color(.glow.opacity(0.24)), lineWidth: 0.6)
            }
            let disc = CGRect(x: sun.x-radius, y: sun.y-radius, width: radius*2, height: radius*2)
            context.fill(Path(ellipseIn: disc), with: .linearGradient(
                Gradient(colors: [.blush, .glow]), startPoint: CGPoint(x: sun.x, y: disc.minY), endPoint: sun))

            for layer in 0...3 {
                var ridge = Path()
                ridge.move(to: CGPoint(x: 0, y: horizon))
                for i in 0...400 {
                    let x = CGFloat(i) / 400, t = x*12 + CGFloat(layer)*7.6
                    let slope = pow(abs(x-0.5)*2, 1.25)
                    let broad: CGFloat = 0.22 + 0.055*sin(t) + 0.028*sin(3*t)
                    let peaks: CGFloat = broad + 0.009*cos(11*t) + 0.005*noise(i)
                    let y = (slope*peaks + 0.054 - 0.048*CGFloat(layer))*w
                    ridge.addLine(to: CGPoint(x: x*w, y: horizon - max(0,y)))
                }
                ridge.addLine(to: CGPoint(x: w, y: horizon))
                let colors: [Color] = [Color(red: 0.41, green: 0.26, blue: 0.65), .lagoon,
                                       Color(red: 0.118, green: 0.082, blue: 0.208), .ink]
                context.fill(ridge, with: .color(colors[layer]))
            }

            let water = CGRect(x: 0, y: horizon, width: w, height: h-horizon)
            context.fill(Path(water), with: .linearGradient(Gradient(colors: [.lagoon, .ink, .ink]),
                startPoint: CGPoint(x: 0, y: horizon), endPoint: CGPoint(x: 0, y: h*1.13)))
            for i in 1...370 {
                let y = pow(noise(i), 1.8)
                let x = i % 2 == 0 ? noise(i+80) : 0.5 + (noise(i+12)-0.5)*(0.25-0.21*y)
                let length = (0.01 + noise(i+3)*0.09)*w
                let line = CGRect(x: x*w-length/2, y: horizon + y*water.height,
                                  width: length, height: noise(i+6)*2.2 + 0.3)
                let intensity: CGFloat = abs(x-0.5) < 0.11 ? 0.68 : 0.12
                context.fill(Path(roundedRect: line, cornerRadius: 1.5),
                             with: .color(.glow.opacity(intensity * pow(1-y, 2))))
            }
        }
        .accessibilityHidden(true)
        .alwaysDark()
    }
}

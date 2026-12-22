import SwiftUI

extension Color {
    static let ink = Color(red: 0.063, green: 0.047, blue: 0.106)
    static let glow = Color(red: 0.835, green: 0.706, blue: 1)
    static let lagoon = Color(red: 0.212, green: 0.133, blue: 0.341)
    static let muted = Color(red: 0.749, green: 0.706, blue: 0.812)
    static let violet = Color(red: 0.56, green: 0.32, blue: 1)
    static let blush = Color(red: 1, green: 0.88, blue: 0.976)
}

struct PrimaryAction: ButtonStyle {
    @Environment(\.isEnabled) var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .padding(.horizontal).frame(maxWidth: .infinity, minHeight: 56)
            .foregroundStyle(Color.ink)
            .background(Color.glow, in: .capsule)
            .opacity(configuration.isPressed ? 0.65 : enabled ? 1 : 0.64)
    }
}

struct CircleControl: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.title3.weight(.medium))
            .foregroundStyle(.white).frame(width: 52, height: 52)
            .background(.black.opacity(0.64), in: Circle())
            .overlay(Circle().stroke(.white.opacity(0.22)))
            .opacity(configuration.isPressed ? 0.65 : 1)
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
    }
}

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
    }
}

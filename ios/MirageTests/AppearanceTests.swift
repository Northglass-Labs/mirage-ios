import SwiftUI
import XCTest
@testable import Mirage

@MainActor
final class AppearanceTests: XCTestCase {
    /// Rows of the system's lists.
    private let row = Tone(dark: 0x1C1C1E, light: 0xFFFFFF)
    private let text = Tone(dark: 0xFFFFFF, light: 0x000000)

    private func traits(dark: Bool, strong: Bool = false) -> UITraitCollection {
        UITraitCollection {
            $0.userInterfaceStyle = dark ? .dark : .light
            $0.accessibilityContrast = strong ? .high : .normal
        }
    }

    private func parts(_ color: UIColor) -> [Double] {
        var (red, green, blue, alpha) = (CGFloat(0), CGFloat(0), CGFloat(0), CGFloat(0))
        color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return [red, green, blue, alpha].map(Double.init)
    }

    private func over(_ top: [Double], _ alpha: Double, _ below: [Double]) -> [Double] {
        zip(top, below).prefix(3).map { $0 * alpha + $1 * (1 - alpha) } + [1]
    }

    private func contrast(_ one: [Double], _ other: [Double]) -> Double {
        func light(_ parts: [Double]) -> Double {
            let linear = parts.prefix(3).map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        }
        let values = [light(one), light(other)].sorted()
        return (values[1] + 0.05) / (values[0] + 0.05)
    }

    func testContrastItselfIsMeasuredCorrectly() {
        XCTAssertEqual(contrast([0, 0, 0], [1, 1, 1]), 21, accuracy: 0.001)
        XCTAssertEqual(contrast([1, 1, 1], [1, 1, 1]), 1, accuracy: 0.001)
        // A known pair: #767676 is the lightest gray that passes on white.
        XCTAssertEqual(contrast([0x76, 0x76, 0x76].map { Double($0) / 255 }, [1, 1, 1]), 4.54, accuracy: 0.01)
    }

    func testTextIsLegibleInEveryAppearance() {
        let pages = [("ink", Tone.ink), ("paper", .paper), ("row", row)]
        for dark in [true, false] {
            for strong in [true, false] {
                func check(_ name: String, _ top: Tone, _ below: Tone, alpha: Double = 1, atLeast least: Double) {
                    let traits = traits(dark: dark, strong: strong)
                    let base = parts(below.color.resolvedColor(with: traits))
                    let color = over(parts(top.color.resolvedColor(with: traits)), alpha, base)
                    XCTAssertGreaterThanOrEqual(contrast(color, base), least, "\(name), dark \(dark), strong \(strong)")
                }
                // What people read in a chat.
                check("text on ink", text, .ink, atLeast: 7)
                check("received", text, .bubble, atLeast: 7)
                check("sent", .onGlow, .glow, atLeast: 7)
                check("marks on sent", .onGlow, .glow, alpha: 0.78, atLeast: 4.5)
                check("marks on received", .muted, .bubble, atLeast: 4.5)
                for (name, page) in pages {
                    for (tone, top) in [("muted", Tone.muted), ("glow", .glow), ("caution", .caution), ("danger", .danger),
                                        ("photo", .photo), ("message", .message)] {
                        check("\(tone) on \(name)", top, page, atLeast: 4.5)
                    }
                }
                for (tone, top) in [("text", text), ("glow", .glow), ("danger", .danger), ("muted", .muted)] {
                    check("\(tone) on lagoon", top, .lagoon, atLeast: 4.5)
                }
            }
        }
    }

    func testStrongerContrastIsNeverWeaker() {
        for tone in [Tone.muted, .glow, .caution] {
            for dark in [true, false] {
                let page = parts(Tone.ink.color.resolvedColor(with: traits(dark: dark)))
                let normal = contrast(parts(tone.color.resolvedColor(with: traits(dark: dark))), page)
                let strong = contrast(parts(tone.color.resolvedColor(with: traits(dark: dark, strong: true))), page)
                XCTAssertGreaterThan(strong, normal)
            }
        }
    }

    func testInitialsAreLegibleForEveryName() {
        for name in ["Maya", "Connor", "Zoë", "李雷", "A", "b", "Sam Lee", "Priya", "Oluwaseun", "x9"] {
            for scheme in [ColorScheme.dark, .light] {
                var environment = EnvironmentValues()
                environment.colorScheme = scheme
                func resolve(_ color: Color) -> [Double] {
                    let color = color.resolve(in: environment)
                    return [color.red, color.green, color.blue].map(Double.init)
                }
                let tint = Initials.tint(of: name), letters = resolve(Initials.ink(on: tint, in: scheme))
                for page in [Color.ink, .paper] {
                    for alpha in Initials.strengths(in: scheme) {
                        XCTAssertGreaterThanOrEqual(contrast(letters, over(resolve(tint), alpha, resolve(page))), 4.5,
                                                    "\(name), \(scheme), \(alpha)")
                    }
                }
            }
        }
    }

    func testWhatIsChosenDecidesThePageAndTheWindow() {
        XCTAssertEqual(Appearance.system.style, .unspecified)
        XCTAssertEqual(Appearance.light.style, .light)
        XCTAssertEqual(Appearance.dark.style, .dark)
        XCTAssertEqual(Appearance.system.scheme(system: .light), .light)
        XCTAssertEqual(Appearance.system.scheme(system: .dark), .dark)
        XCTAssertNil(Appearance.system.scheme(system: .unspecified))
        XCTAssertEqual(Appearance.light.scheme(system: .dark), .light)
        XCTAssertEqual(Appearance.dark.scheme(system: .light), .dark)
        // Stored on people's phones, so these never change.
        XCTAssertEqual(Appearance.allCases.map(\.rawValue), ["System", "Light", "Dark"])
        XCTAssertEqual(Appearance.key, "appearance")
    }

    func testTheWindowTakesTheStyleAndTellsWhatTheIPhoneUses() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let probe = WindowStyle.Probe()
        var told: [UIUserInterfaceStyle] = []
        probe.report = { told.append($0) }
        probe.style = .dark
        XCTAssertEqual(window.overrideUserInterfaceStyle, .unspecified)
        window.addSubview(probe)
        XCTAssertEqual(window.overrideUserInterfaceStyle, .dark)
        probe.style = .light
        XCTAssertEqual(window.overrideUserInterfaceStyle, .light)
        probe.style = .unspecified
        XCTAssertEqual(window.overrideUserInterfaceStyle, .unspecified)
        for _ in 0..<100 where told.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        // Its own style must not pass for the iPhone's.
        XCTAssertEqual(told, [scene.traitCollection.userInterfaceStyle])
    }

    func testAnAlertSaysWhatHappenedInItsTitle() {
        let two = Notice("Couldn’t save this nickname. Use up to 45 characters.")
        XCTAssertEqual(two.title, "Couldn’t save this nickname.")
        XCTAssertEqual(two.advice, "Use up to 45 characters.")
        let three = Notice("This code doesn’t match. Make sure you scan it. If it still doesn’t, stop.")
        XCTAssertEqual(three.title, "This code doesn’t match.")
        XCTAssertEqual(three.advice, "Make sure you scan it. If it still doesn’t, stop.")
        let one = Notice("Couldn’t open this snap.")
        XCTAssertEqual(one.title, "Couldn’t open this snap.")
        XCTAssertEqual(one.advice, "")
        XCTAssertEqual(Notice("").title, "")
        let named = Notice(VideoReview.CapabilityError.updateRequired.message(friend: "Dr. Kim") + " Then try again.")
        XCTAssertEqual(named.title, "Ask Dr.\u{A0}Kim to update and open Mirage.")
        XCTAssertEqual(named.advice, "Then try again.")
    }
}

import SwiftUI

/// Chosen in Settings. It isn't in the vault, because the app needs it before it can open that.
enum Appearance: String, CaseIterable {
    case system = "System", light = "Light", dark = "Dark"

    static let key = "appearance"

    var style: UIUserInterfaceStyle {
        switch self {
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
    }

    /// Nil until it's known what the iPhone uses.
    func scheme(system: UIUserInterfaceStyle) -> ColorScheme? {
        ColorScheme(self == .system ? system : style)
    }
}

extension EnvironmentValues {
    /// The look of every page that isn't always dark.
    @Entry var pageScheme: ColorScheme?
}

extension View {
    /// Keeps the chosen look beside the camera, for which the whole window turns dark.
    func followsAppearance() -> some View { modifier(PageScheme()) }

    /// For the camera and what it took. Around it, the window and its status bar have to be dark as well.
    func alwaysDark() -> some View { environment(\.colorScheme, .dark) }
}

private struct PageScheme: ViewModifier {
    @Environment(\.pageScheme) private var page
    @Environment(\.colorScheme) private var current

    func body(content: Content) -> some View { content.environment(\.colorScheme, page ?? current) }
}

/// Gives the window its look, which also reaches alerts, sheets and the status bar.
struct WindowStyle: UIViewRepresentable {
    let style: UIUserInterfaceStyle
    /// What the iPhone itself uses, now and after every change.
    let system: (UIUserInterfaceStyle) -> Void

    func makeUIView(context: Context) -> Probe { Probe() }

    func updateUIView(_ probe: Probe, context: Context) {
        probe.report = system
        probe.style = style
    }

    final class Probe: UIView {
        var report: ((UIUserInterfaceStyle) -> Void)?
        var style = UIUserInterfaceStyle.unspecified { didSet { apply() } }
        private var changes: (any UITraitChangeRegistration)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            apply()
            guard changes == nil, let scene = window?.windowScene else { return }
            // The scene's own traits, which the window's style doesn't change.
            changes = scene.registerForTraitChanges([UITraitUserInterfaceStyle.self]) { [weak self] (scene: UIWindowScene, _) in
                self?.tell(scene.traitCollection.userInterfaceStyle)
            }
            tell(scene.traitCollection.userInterfaceStyle)
        }

        private func apply() {
            guard let window, window.overrideUserInterfaceStyle != style else { return }
            window.overrideUserInterfaceStyle = style
        }

        private func tell(_ style: UIUserInterfaceStyle) {
            // Not during an update of the view that listens.
            Task { [weak self] in self?.report?(style) }
        }
    }
}

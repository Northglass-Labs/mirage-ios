import SwiftUI
import UIKit

@MainActor
final class PrivacyCover: NSObject {
    private var shields: [UIView] = []
    private var covered = false
    private var generation = UUID()
    weak var session: Session?

    override init() {
        super.init()
        let center = NotificationCenter.default
        for event in [UIApplication.willResignActiveNotification, UIScene.willDeactivateNotification] {
            center.addObserver(self, selector: #selector(cover), name: event, object: nil)
        }
        // Closing the app from the app switcher skips the background.
        for event in [UIApplication.protectedDataWillBecomeUnavailableNotification, UIScene.didEnterBackgroundNotification,
                      UIScene.didDisconnectNotification, UIApplication.willTerminateNotification] {
            center.addObserver(self, selector: #selector(leave), name: event, object: nil)
        }
        center.addObserver(self, selector: #selector(reveal), name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(windowAppeared), name: UIWindow.didBecomeVisibleNotification, object: nil)
    }

    @objc private func windowAppeared(_ note: Notification) {
        if covered, let window = note.object as? UIWindow { shield(window) }
    }

    private func shield(_ window: UIWindow) {
        if let existing = shields.first(where: { $0.superview === window }) {
            window.bringSubviewToFront(existing)
            return
        }
        let view = UIView(frame: window.bounds)
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // As the launch screen, so that the app switcher shows Mirage and not an empty page.
        view.backgroundColor = UIColor(named: "Launch") ?? .black
        view.accessibilityViewIsModal = true
        let logo = UIImageView(image: UIImage(named: "Logo"))
        logo.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(logo)
        NSLayoutConstraint.activate([logo.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                                     logo.centerYAnchor.constraint(equalTo: view.centerYAnchor)])
        window.addSubview(view)
        shields.append(view)
    }

    /// Control Center, Siri, an alert or the first step of leaving.
    @objc func cover() {
        hide()
        session?.setActive(false)
    }

    /// The app is in the background or closing, or the phone is locking.
    @objc func leave() {
        hide()
        session?.leave()
    }

    private func hide() {
        generation = UUID()
        covered = true
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            scene.windows.forEach { shield($0) }
        }
    }

    @objc func reveal() {
        guard UIApplication.shared.isProtectedDataAvailable else { return }
        let current = generation
        session?.setActive(true)
        guard let returning = session?.returning else { return lift(current) }
        // Until then, what was on the screen before the app was left is still under it.
        Task {
            await returning.value
            lift(current)
        }
    }

    private func lift(_ current: UUID) {
        // Let SwiftUI remove the invalidated capture/viewer before lifting the shield.
        DispatchQueue.main.async { [self] in
            guard current == generation else { return }
            covered = false
            shields.forEach { $0.removeFromSuperview() }
            shields.removeAll()
        }
    }
}

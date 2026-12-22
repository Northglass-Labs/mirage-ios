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
        for event in [UIApplication.willResignActiveNotification, UIScene.willDeactivateNotification,
                      UIApplication.protectedDataWillBecomeUnavailableNotification, UIScene.didEnterBackgroundNotification] {
            center.addObserver(self, selector: #selector(cover), name: event, object: nil)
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
        view.backgroundColor = UIColor(Color.ink)
        view.accessibilityViewIsModal = true
        window.addSubview(view)
        shields.append(view)
    }

    @objc func cover() {
        generation = UUID()
        covered = true
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            scene.windows.forEach { shield($0) }
        }
        session?.setActive(false)
    }

    @objc func reveal() {
        guard UIApplication.shared.isProtectedDataAvailable else { return }
        let current = generation
        session?.setActive(true)
        // Let SwiftUI remove the invalidated capture/viewer before lifting the shield.
        DispatchQueue.main.async { [weak self] in
            guard let self, current == self.generation else { return }
            self.covered = false
            self.shields.forEach { $0.removeFromSuperview() }
            self.shields.removeAll()
        }
    }
}

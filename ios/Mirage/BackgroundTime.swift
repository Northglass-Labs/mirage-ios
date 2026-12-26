import UIKit

/// The time that iOS grants after the app leaves. Tests stand in for it.
struct BackgroundTime: Sendable {
    /// Takes what to do when the time is up, and returns how to give it back. iOS ends an app that keeps it longer.
    var begin: @MainActor (_ expired: @escaping @MainActor () -> Void) -> (@MainActor () -> Void)

    static let system = BackgroundTime { expired in
        let app = UIApplication.shared
        let id = app.beginBackgroundTask(withName: "Finish", expirationHandler: expired)
        // iOS grants none.
        if id == .invalid { Task { expired() } }
        return { app.endBackgroundTask(id) }
    }
}

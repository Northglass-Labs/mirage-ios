import UIKit
import UserNotifications

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Before the launch ends, or the tap that launched Mirage is lost.
        UNUserNotificationCenter.current().delegate = Alerts.shared
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        Alerts.shared.received(token)
    }
}

/// What the relay needs to reach this phone. An empty one takes the phone off its list.
struct PushRegistration: Encodable, Equatable {
    var token: String?
    var environment: String?
    var topic: String?
    var key: Data?

    init() {}

    init(token: Data, key: Data, topic: String, sandbox: Bool) {
        self.token = token.map { String(format: "%02x", $0) }.joined()
        self.key = key
        self.topic = topic
        environment = sandbox ? "sandbox" : "production"
    }

    /// Apple keeps the tokens of builds signed for development apart. Only those carry their profile.
    static var sandboxed: Bool {
        guard let file = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let bytes = try? Data(contentsOf: file) else { return false }
        return isDevelopment(profile: bytes)
    }

    static func isDevelopment(profile: Data) -> Bool {
        String(decoding: profile, as: UTF8.self)
            .range(of: #"<key>aps-environment</key>\s*<string>development</string>"#, options: .regularExpression) != nil
    }
}

extension Exchange {
    func register(_ registration: PushRegistration) async throws {
        let account = try await vault.inspect { state, _ in try state.enrolled() }
        _ = try await relay.authenticated(account).post(.push, registration, as: Empty.self)
    }
}

/// Asks to notify, tells the relay where to, and opens the chat of a tapped notification.
@MainActor
final class Alerts: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Alerts()

    private weak var session: Session?
    private var names: PushNames?
    private var token: Data?
    private var requested = false
    private var checking = false
    private var registered: PushRegistration?
    private var refused: PushRegistration?
    private var tapped: PushNames.Note?
    /// Without an App Group the extension finds no names, but a tap can still find its chat.
    private let file = PushNames.sharedFile
        ?? URL.applicationSupportDirectory.appending(path: "PushNames.json")

    private var center: UNUserNotificationCenter { .current() }

    func opened() {
        center.removeAllDeliveredNotifications()
        // Whatever failed or was refused gets one more try each time Mirage opens.
        requested = false
        refused = nil
    }

    func received(_ token: Data) {
        self.token = token
        if let session { update(session) }
    }

    /// After every refresh.
    func update(_ session: Session) {
        self.session = session
        guard session.inbox.card != nil else { return }
        save(session.inbox)
        guard session.active else { return }
        if let tapped {
            self.tapped = nil
            session.open(tapped)
        }
        guard !checking else { return }
        checking = true
        Task {
            await check(session)
            checking = false
        }
    }

    private func save(_ inbox: Inbox) {
        let old = names ?? PushNames.load(from: file)
        let next = (old ?? PushNames()).naming(inbox)
        // The phone can be locked, or storage full. The next refresh tries again.
        if next == old || (try? next.save(to: file)) != nil { names = next }
    }

    private func check(_ session: Session) async {
        switch await center.notificationSettings().authorizationStatus {
        case .notDetermined:
            guard session.canAskForAlerts,
                  (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
        // They may have said yes before, so the relay is told once per launch.
        case .denied: return await register(PushRegistration(), session)
        default: break
        }
        guard let token else {
            if !requested {
                requested = true
                UIApplication.shared.registerForRemoteNotifications()
            }
            return
        }
        guard let names, let topic = Bundle.main.bundleIdentifier else { return }
        await register(.init(token: token, key: names.key, topic: topic, sandbox: PushRegistration.sandboxed), session)
    }

    private func register(_ next: PushRegistration, _ session: Session) async {
        guard next != registered, next != refused else { return }
        do {
            try await session.exchange.register(next)
            registered = next
        } catch Relay.Failure.status {
            // A relay without notifications, or one that doesn't know this app.
            refused = next
        } catch {}
    }

    private func note(_ sealed: String?) -> PushNames.Note? {
        (names ?? PushNames.load(from: file))?.note(sealed)
    }

    // MARK: Delivery

    private func presentation(_ sealed: String?) -> UNNotificationPresentationOptions {
        session?.presentation(of: note(sealed)) ?? [.banner, .list, .sound]
    }

    private func tap(_ sealed: String?) {
        guard let note = note(sealed) else { return }
        // Mirage may still be starting, or not be active yet.
        if let session, session.active, session.loaded { session.open(note) } else { tapped = note }
    }

    // UIKit wants its answers on the main thread, which the async forms of these don't promise.

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        let sealed = notification.request.content.userInfo[PushNames.field] as? String
        nonisolated(unsafe) let done = done
        Task { @MainActor in done(self.presentation(sealed)) }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler done: @escaping () -> Void) {
        let sealed = response.notification.request.content.userInfo[PushNames.field] as? String
        nonisolated(unsafe) let done = done
        Task { @MainActor in
            self.tap(sealed)
            done()
        }
    }
}

extension PushNames {
    func naming(_ inbox: Inbox) -> PushNames {
        var next = PushNames(key: key)
        next.friends = Dictionary(inbox.friends.map { ($0.id, $0.name) }) { $1 }
        next.groups = Dictionary(inbox.groups.filter(\.active).map { ($0.id, $0.title) }) { $1 }
        next.members = inbox.memberNames
        next.asked = inbox.requests.asked.filter { id, _ in !inbox.friends.contains { $0.id == id && $0.canSend } }
        return next
    }

    static func thread(of note: Note) -> ConversationID { note.group.map(ConversationID.group) ?? .direct(note.sender) }
}

extension Session {
    /// Once there is someone to hear from, and never over the camera or an open snap.
    var canAskForAlerts: Bool {
        guard active, loaded, alert == nil, review == nil, cameraIdle, !showsSnaps, !stories.isOpen,
              inbox.friends.contains(where: \.canSend) || inbox.groups.contains(where: \.active) else { return false }
        if case .conversation = path.last { return true }
        return path.isEmpty && page == .chats
    }

    /// Nothing for the chat on screen. No sound or banner over a recording or a review.
    func presentation(of note: PushNames.Note?) -> UNNotificationPresentationOptions {
        if let note, active, path.last == .conversation(PushNames.thread(of: note)) { return [] }
        return review != nil || !cameraIdle || viewer.isPresenting || stories.isOpen ? [.list] : [.banner, .list, .sound]
    }

    func open(_ note: PushNames.Note) {
        // A photo or video that waits to be sent is worth more than a shortcut.
        guard active, review == nil, cameraIdle else { return }
        let thread = PushNames.thread(of: note)
        let known = switch thread {
        case .direct(let id): friend(id) != nil
        case .group(let id): inbox.groups.contains { $0.id == id }
        }
        stories.close()
        page = .chats
        // A friend request waits at the top of Chats.
        guard known else { return path = [] }
        if path != [.conversation(thread)] { path = [.conversation(thread)] }
        awaitNews(in: thread)
    }
}

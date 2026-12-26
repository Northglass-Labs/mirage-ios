import CryptoKit
import SignalKit
import Synchronization
import UIKit
import UserNotifications
import XCTest
@testable import Mirage

@MainActor
final class AlertsTests: XCTestCase {
    private let namespaces = (0..<4).map { _ in UUID() }
    private let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let sender = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private let group = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
    // Sealed the way the relay does it, with the key 0…31.
    private let direct = "BwcHBwcHBwcHBwcHdEjVOQFrsobkpzGxsWDFqpBtvF65xrAo049vyzXzCioWddxPsHHFozPPkMzzJugEl2reLLHIYCmnjoCOHt3+rPX5fcjhZXlsk+IoVTsyvA=="
    private let inGroup = "BwcHBwcHBwcHBwcHdEjVOQFrsobkpzGxsWDFqpBtvF65xrAo049vyzXzCioWddxPsHHFozPPkMzzJugEl2rUO7rUcSmnytPQX4qxwneX3QC7+hjseOkFcsq7Iuj2FWAShJx5Bt0IVWxaFSWn7OLqybcqNrU7Dr1D7a7z2A7FZtmA5fxBA2Frc2Q="

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: file)
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: id.uuidString))
        }
    }

    func testOnlyThisPhoneCanReadItsNotes() throws {
        let names = PushNames(key: Data(0..<32))
        XCTAssertEqual(names.note(direct), .init(sender: sender, group: nil, media: false))
        XCTAssertEqual(names.note(inGroup), .init(sender: sender, group: group, media: true))
        XCTAssertNil(PushNames().note(direct))
        for broken in [nil, "", "?", String(direct.dropLast(4)), "AAAA" + direct.dropFirst(4)] {
            XCTAssertNil(names.note(broken))
        }
        XCTAssertNil(PushNames(key: Data(0..<16)).note(direct))
        XCTAssertNotEqual(PushNames().key, PushNames().key)
        XCTAssertEqual(PushNames().key.count, 32)
    }

    /// The title, the text and the thread of a notification, which the relay sends with a plain text.
    private func shown(_ note: PushNames.Note, by names: PushNames, first: Bool = true) -> [String] {
        let content = UNMutableNotificationContent()
        (content.title, content.body) = ("Mirage", "New message")
        names.describe(note, first: first, in: content)
        return [content.title, content.body, content.threadIdentifier]
    }

    func testNotificationsSayWhoAndWhereWithoutTheMessage() throws {
        var names = PushNames(key: Data(0..<32))
        func shown(_ note: PushNames.Note, first: Bool = true) -> [String] { self.shown(note, by: names, first: first) }
        let text = PushNames.Note(sender: sender, media: false), photo = PushNames.Note(sender: sender, media: true)
        let post = PushNames.Note(sender: sender, group: group, media: false)
        // Someone this phone doesn't know can only be asking to connect.
        XCTAssertEqual(shown(text), ["Mirage", "New friend request", sender.uuidString])
        XCTAssertEqual(shown(photo), ["Mirage", "New message", sender.uuidString])
        XCTAssertEqual(shown(post), ["Mirage", "New message", group.uuidString])
        names.members = [sender: "Avery"]
        XCTAssertEqual(shown(text), ["Avery", "New friend request", sender.uuidString], "Someone from a group")
        names.members = [:]
        names.asked = [sender: "Avery"]
        XCTAssertEqual(shown(text), ["Avery", "Accepted your friend request", sender.uuidString])
        XCTAssertEqual(shown(text, first: false), ["Avery", "Sent a chat", sender.uuidString])
        XCTAssertEqual(shown(photo), ["Avery", "Sent a photo or video", sender.uuidString])
        names.asked = nil
        names.friends = [sender: "Avery"]
        names.groups = [group: "Trip"]
        XCTAssertEqual(shown(text), ["Avery", "Sent a chat", sender.uuidString])
        XCTAssertEqual(shown(photo), ["Avery", "Sent a photo or video", sender.uuidString])
        for (video, words) in [(false, "Sent a photo"), (true, "Sent a video")] {
            let note = try JSONDecoder().decode(PushNames.Note.self, from: Data("""
            {"sender":"\(sender.uuidString.lowercased())","media":true,"video":\(video)}
            """.utf8))
            XCTAssertEqual(shown(note), ["Avery", words, sender.uuidString])
        }
        XCTAssertEqual(shown(post), ["Trip", "Sent a chat", group.uuidString])
        names.members = [sender: "Avery"]
        XCTAssertEqual(shown(post), ["Trip", "Avery sent a chat", group.uuidString])
        for (video, words) in [(false, "a photo"), (true, "a video"), (nil, "a photo or video")] {
            let note = PushNames.Note(sender: sender, group: group, media: true, video: video)
            names.members = [sender: "Avery"]
            XCTAssertEqual(shown(note), ["Trip", "Avery sent \(words)", group.uuidString])
            names.members = [:]
            XCTAssertEqual(shown(note), ["Trip", "Sent \(words)", group.uuidString])
        }
        names.members = [sender: "Avery"]

        try names.save(to: file)
        XCTAssertEqual(PushNames.load(from: file), names)
        // The file that Build 9 left has a field this build no longer reads.
        try Data(#"{"key":"AAAA","friends":[],"members":[],"groups":[],"approved":["\#(sender.uuidString)"]}"#.utf8).write(to: file)
        XCTAssertEqual(PushNames.load(from: file)?.key, Data(count: 3))
        XCTAssertEqual(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    func testAReactionsNotificationSaysWhoReactedAndToWhat() throws {
        for (kind, words) in [("snap", "Reacted to your snap"), ("chat", "Reacted to your message")] {
            let note = try JSONDecoder().decode(PushNames.Note.self, from: Data("""
            {"sender":"\(sender.uuidString.lowercased())","media":false,"reaction":"\(kind)"}
            """.utf8))
            var names = PushNames()
            // Nobody this phone can name. It is still no friend request.
            XCTAssertEqual(shown(note, by: names), ["Mirage", "New message", sender.uuidString])
            names.friends = [sender: "Avery"]
            XCTAssertEqual(shown(note, by: names), ["Avery", words, sender.uuidString])
            names.friends = [:]
            names.asked = [sender: "Avery"]
            for first in [true, false] {
                XCTAssertEqual(shown(note, by: names, first: first), ["Avery", words, sender.uuidString], "Not an answer")
            }
            names.asked = nil
            names.members = [sender: "Avery"]
            XCTAssertEqual(shown(note, by: names), ["Avery", words, sender.uuidString], "Someone from a group")
        }
    }

    /// The first thing that someone asked sends is their yes, unless it is a reaction in a group.
    func testAReactionStillShownIsNoAnswer() throws {
        let names = PushNames()
        func shown(_ note: PushNames.Note?, in thread: UUID) throws -> UNNotificationContent {
            let content = UNMutableNotificationContent()
            content.threadIdentifier = thread.uuidString
            let clear = try note.map { try JSONEncoder().encode($0) }
            let box = try clear.map { try AES.GCM.seal($0, using: SymmetricKey(data: names.key)).combined }
            content.userInfo[PushNames.field] = box??.base64EncodedString() ?? "?"
            return content
        }
        let text = PushNames.Note(sender: sender, media: false), post = PushNames.Note(sender: sender, group: group, media: false)
        let reactions = try ["snap", "chat"].map {
            try shown(PushNames.Note(sender: sender, media: false, reaction: $0), in: sender)
        }
        XCTAssertNotNil(names.note(reactions[0].userInfo[PushNames.field] as? String)?.reaction)
        XCTAssertTrue(names.isFirst(text, among: []))
        XCTAssertTrue(names.isFirst(text, among: reactions))
        XCTAssertFalse(names.isFirst(text, among: [try shown(text, in: sender)]))
        XCTAssertFalse(names.isFirst(text, among: reactions + [try shown(text, in: sender)]))
        XCTAssertFalse(names.isFirst(text, among: [try shown(nil, in: sender)]), "It may have been their answer")
        // What they wrote in a group is in another thread.
        XCTAssertTrue(names.isFirst(text, among: [try shown(post, in: group)]))
        XCTAssertFalse(names.isFirst(post, among: [try shown(post, in: group)]))
    }

    func testRegistrationHasExactlyTheFieldsTheRelayTakes() throws {
        func json(_ value: PushRegistration) throws -> NSDictionary {
            try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? NSDictionary)
        }
        XCTAssertEqual(try json(PushRegistration()), [:])
        let key = Data(0..<32)
        XCTAssertEqual(try json(PushRegistration(token: Data([0, 171, 255]), key: key, topic: "app", sandbox: true)),
                       ["token": "00abff", "environment": "sandbox", "topic": "app", "key": key.base64EncodedString()])
        XCTAssertEqual(PushRegistration(token: Data(), key: key, topic: "app", sandbox: false).environment, "production")
        func profile(_ value: String) -> Data {
            Data([0x30, 0x82, 0xff]) + Data("<key>aps-environment</key>\n\t\t<string>\(value)</string>".utf8)
        }
        XCTAssertTrue(PushRegistration.isDevelopment(profile: profile("development")))
        XCTAssertFalse(PushRegistration.isDevelopment(profile: profile("production")))
        XCTAssertFalse(PushRegistration.isDevelopment(profile: Data()))
    }

    func testANotificationOpensItsChatAndStaysQuietThere() async throws {
        let (a, b, c, _) = try await GroupMailbox().phones(namespaces)
        let group = try await a.service.create(title: "Trip", peers: [b.id, c.id])
        let session = Session(vault: a.vault, relay: a.relay, camera: Camera())
        session.active = true
        await session.refresh()
        let direct = PushNames.Note(sender: b.id, media: false)
        let post = PushNames.Note(sender: b.id, group: group, media: true)
        let stranger = PushNames.Note(sender: UUID(), media: false)
        let banner: UNNotificationPresentationOptions = [.banner, .list, .sound]

        let names = PushNames().naming(session.inbox)
        XCTAssertEqual(names.groups, [group: "Trip"])
        XCTAssertEqual(names.friends.keys.sorted { $0.uuidString < $1.uuidString },
                       session.inbox.friends.map(\.id).sorted { $0.uuidString < $1.uuidString })
        XCTAssertNotNil(names.members[b.id])
        try await a.service.close(group)
        let after = try await PushNames().naming(Inbox(a.state()))
        XCTAssertEqual(after.groups, [:])
        XCTAssertEqual(after.members, [:], "Names go with the group")

        // Nobody is asked over the camera.
        XCTAssertEqual(session.page, .camera)
        XCTAssertFalse(session.canAskForAlerts)
        session.open(direct)
        XCTAssertEqual(session.path, [.conversation(.direct(b.id))])
        XCTAssertTrue(session.canAskForAlerts)
        XCTAssertEqual(session.presentation(of: direct), [])
        XCTAssertEqual(session.presentation(of: post), banner)
        XCTAssertEqual(session.presentation(of: nil), banner)
        session.open(post)
        XCTAssertEqual(session.path, [.conversation(.group(group))])
        XCTAssertEqual(session.presentation(of: post), [])
        XCTAssertEqual(session.presentation(of: direct), banner)
        session.open(stranger)
        XCTAssertEqual(session.path, [])
        XCTAssertEqual(session.page, .chats)

        // A recording goes on, without a banner or a sound in it.
        session.captureID = UUID()
        session.open(direct)
        XCTAssertEqual(session.path, [])
        XCTAssertEqual(session.presentation(of: direct), [.list])
        XCTAssertFalse(session.canAskForAlerts)
        session.captureID = nil
        session.active = false
        session.open(direct)
        XCTAssertEqual(session.path, [])
    }

    func testAReactionsNotificationOpensTheChatTheReactionIsIn() async throws {
        let mail = ReactionRelay(), all = try await mail.groups.phones(namespaces)
        let phones = try [all.0, all.1, all.2].map { phone in
            GroupPhone(namespace: phone.namespace, card: phone.card, vault: phone.vault,
                       relay: try Relay(base: phone.relay.base) { try await mail.respond($0) })
        }
        let (a, b, c) = (phones[0], phones[1], phones[2])
        let group = try await a.service.create(title: "Trip", peers: [b.id, c.id])
        for phone in [b, c] { try await phone.service.refresh() }
        try await b.verify(c, in: group)
        try await c.verify(b, in: group)
        for phone in [b, c, b, a] { try await phone.sync() }
        let text = try await a.exchange.sendText("Hi", to: b.id, expectedPolicy: .initial)
        let post = try await a.exchange.sendGroup(.text("Hello all"), expected: a.state().audience(for: group))
        for phone in [a, b, c, a] { try await phone.sync() }

        let session = Session(vault: a.vault, relay: a.relay, camera: Camera())
        session.active = true
        await session.refresh()
        // Nobody refreshes. The session hears of it from its store.
        func react(_ phone: GroupPhone, _ emoji: String = "👍", to message: UUID, in chat: ConversationID) async throws {
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            try await phone.vault.transaction { state in
                let item = try XCTUnwrap(state.history.values.first { $0.reference?.message == message })
                try state.react(emoji, to: item.id, now: now)
            }
            for phone in [phone, a] { try await phone.sync() }
            try await wait("heard where they reacted") { session.inbox.reactionChats[phone.id] == chat }
        }
        func open(_ note: PushNames.Note) async -> [Screen] {
            session.open(note)
            await session.syncing?.value
            return session.path
        }
        let reaction = PushNames.Note(sender: b.id, media: false, reaction: "chat")
        let message = PushNames.Note(sender: b.id, media: false)
        let banner: UNNotificationPresentationOptions = [.banner, .list, .sound]
        // Before the reaction itself is here.
        var path = await open(reaction)
        XCTAssertEqual(path, [.conversation(.direct(b.id))])

        try await react(b, to: post, in: .group(group))
        path = await open(reaction)
        XCTAssertEqual(path, [.conversation(.group(group))])
        XCTAssertEqual(session.presentation(of: reaction), [])
        XCTAssertEqual(session.presentation(of: message), banner, "The group is open, not the chat with them")
        path = await open(message)
        XCTAssertEqual(path, [.conversation(.direct(b.id))])
        XCTAssertEqual(session.presentation(of: message), [])
        XCTAssertEqual(session.presentation(of: reaction), banner)

        // Each person's by itself, and only the last one counts.
        try await react(c, to: post, in: .group(group))
        try await react(b, to: text, in: .direct(b.id))
        XCTAssertEqual(session.presentation(of: reaction), [])
        let other = PushNames.Note(sender: c.id, media: false, reaction: "chat")
        path = await open(other)
        XCTAssertEqual(path, [.conversation(.group(group))])
        XCTAssertEqual(session.presentation(of: reaction), banner)
        path = await open(reaction)
        XCTAssertEqual(path, [.conversation(.direct(b.id))])
        // Nobody this phone knows.
        path = await open(PushNames.Note(sender: UUID(), media: false, reaction: "snap"))
        XCTAssertEqual(path, [])
        XCTAssertEqual(session.page, .chats)

        // A new reaction can't be in a group that one of the two has left, so it is in the chat between them.
        try await react(b, "🔥", to: post, in: .group(group))
        try await c.service.leave(group)
        try await a.service.refresh()
        await session.refresh()
        var known = try await a.state().reactionChats
        XCTAssertEqual(known?[c.id], "group.\(group)")
        path = await open(other)
        XCTAssertEqual(path, [.conversation(.direct(c.id))])
        path = await open(reaction)
        XCTAssertEqual(path, [.conversation(.group(group))])
        // Whether or not the entry has gone with it.
        var closed = try await a.state()
        XCTAssertEqual(Inbox(closed).groups(with: b.id).map(\.id), [group])
        closed.groups[group]?.archive()
        XCTAssertEqual(Inbox(closed).groups(with: b.id).map(\.id), [])
        try await a.service.close(group)
        await session.refresh()
        XCTAssertEqual(session.inbox.groups.map(\.active), [false], "It can still be read")
        path = await open(reaction)
        XCTAssertEqual(path, [.conversation(.direct(b.id))])
        known = try await a.state().reactionChats
        XCTAssertEqual(known, [:])
    }

    // MARK: The icon

    /// Stands in for iOS: the number on the icon, and what the person was asked for.
    @MainActor
    final class HomeScreen {
        var status = UNAuthorizationStatus.notDetermined
        /// What the person says to iOS's question.
        var allows = false
        private(set) var asked: [UNAuthorizationOptions] = []
        /// Every number that the app gave the icon, one after the other.
        var badges: [Int] = []

        var center: AlertCenter {
            AlertCenter { self.status } ask: { [self] in
                asked.append($0)
                if status == .notDetermined, allows { status = .authorized }
                return status == .authorized
            } setBadge: { self.badges.append($0) } clear: {}
        }
    }

    func testTheIconGoesDownWithEverySnapAndTextThatIsOpened() async throws {
        let (a, b, session) = try await friends(VideoMailbox(), Gate()), home = HomeScreen()
        session.alerts = Alerts(center: home.center, file: file)
        await session.refresh()
        XCTAssertEqual(home.badges, [1])
        let size = CGSize(width: 6, height: 6)
        let photo = try PhotoCodec.prepare(UIGraphicsImageRenderer(size: size).jpegData(withCompressionQuality: 1) {
            $0.fill(CGRect(origin: .zero, size: size))
        })
        for _ in 0..<2 { _ = try await a.exchange.send(photo, to: b.id, seconds: nil, retention: .replay, expectedPolicy: .initial) }
        try await a.sync()
        session.sync()
        try await wait("counted the snaps") { home.badges.last == 3 }
        await session.syncing?.value

        session.path = [.conversation(a.id)]
        try await wait("opened the chat") { session.thread(for: a.id).count == 3 }
        let snaps = session.thread(for: a.id).filter(\.isUnopenedSnap)
        let text = try XCTUnwrap(session.thread(for: a.id).first { $0.content == .text("Hi") })
        _ = try await session.viewer.open(snaps[0].id, now: .now)
        try await wait("counted the first one as opened") { home.badges.last == 2 }
        XCTAssertTrue(session.viewer.isPresenting, "It doesn't wait for the snap to be closed")
        session.viewer.dismiss()
        await session.markSeen(text.id)
        XCTAssertEqual(home.badges.last, 1)
        _ = try await session.viewer.open(snaps[1].id, now: .now)
        try await wait("took the number away") { home.badges.last == 0 }
        session.viewer.dismiss()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(Array(home.badges.suffix(4)), [3, 2, 1, 0], "\(home.badges)")
        XCTAssertEqual(session.inbox.unread, 0)
    }

    func testTheBadgeIsAskedForWithTheRestAndOncePerLaunchAfterThat() async throws {
        let (a, b, _, _) = try await GroupMailbox().phones(namespaces)
        try await b.vault.transaction {
            $0.record(.text("Hi"), id: UUID(), peer: a.id, issuedAt: 1_000, outgoing: false, policy: .initial)
        }
        let relay = try Relay(base: b.relay.base) { _ in throw URLError(.notConnectedToInternet) }
        let everything: UNAuthorizationOptions = [.alert, .sound, .badge]
        func launch(_ home: HomeScreen) async -> Session {
            let session = Session(vault: b.vault, relay: relay, camera: Camera()), alerts = Alerts(center: home.center, file: file)
            // Or it would ask iOS for one.
            alerts.received(Data([1]))
            session.alerts = alerts
            session.active = true
            await session.refresh()
            return session
        }
        /// Mirage is opened again and again, and nothing more comes of it.
        func assertNothingMore(_ session: Session, _ home: HomeScreen, line: UInt = #line) async throws {
            let asked = home.asked
            for _ in 0..<3 {
                try await Task.sleep(for: .milliseconds(50))
                session.alerts?.opened()
                await session.refresh()
            }
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(home.asked, asked, line: line)
        }

        // They said yes before there was a badge. iOS has no question for them, so it can be done over the camera.
        let before = HomeScreen()
        before.status = .authorized
        for launches in 1...2 {
            before.badges = []
            let session = await launch(before)
            XCTAssertEqual(session.page, .camera)
            try await wait("asked for the badge") { before.asked.count == launches }
            // iOS refused the number until then.
            try await wait("gave the number again") { before.badges == [1, 1] }
            try await assertNothingMore(session, before)
            XCTAssertEqual(before.asked, Array(repeating: everything, count: launches))
        }

        // iOS has a question for these.
        for allows in [true, false] {
            let new = HomeScreen()
            new.allows = allows
            let session = await launch(new)
            try await assertNothingMore(session, new)
            XCTAssertEqual(new.asked, [], "Not over the camera")
            session.page = .chats
            await session.refresh()
            try await wait("asked") { !new.asked.isEmpty }
            XCTAssertEqual(new.asked.first, everything)
            if allows { try await assertNothingMore(session, new) }
        }

        let never = HomeScreen()
        never.status = .denied
        let session = await launch(never)
        session.page = .chats
        try await assertNothingMore(session, never)
        XCTAssertEqual(never.asked, [])
    }

    // MARK: What arrived

    /// Holds back what the relay answers to one route, until the test lets it go.
    final class Gate: Sendable {
        private struct State {
            var held: Set<String> = []
            var waiting: [(String, CheckedContinuation<Void, Never>)] = []
            var failing: Set<String> = []
        }
        private let state = Mutex(State())
        func hold(_ route: String) { state.withLock { _ = $0.held.insert(route) } }
        func fail(_ route: String) { state.withLock { _ = $0.failing.insert(route) } }
        func waits(at route: String) -> Bool { state.withLock { $0.waiting.contains { $0.0 == route } } }

        /// The next request goes on, or every one from now on.
        func release(_ route: String, all: Bool = true) {
            let ready = state.withLock { state in
                if all { state.held.remove(route) }
                let ready = state.waiting.filter { $0.0 == route }
                state.waiting.removeAll { $0.0 == route }
                return ready
            }
            for (_, next) in ready { next.resume() }
        }

        func pass(_ request: URLRequest) async throws {
            guard let route = request.url?.lastPathComponent else { return }
            await withCheckedContinuation { next in
                let held = state.withLock { state in
                    guard state.held.contains(route) else { return false }
                    state.waiting.append((route, next))
                    return true
                }
                if !held { next.resume() }
            }
            if state.withLock({ $0.failing.contains(route) }) { throw URLError(.notConnectedToInternet) }
        }
    }

    private func wait(_ what: String, until condition: () async throws -> Bool) async throws {
        for _ in 0..<300 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Never \(what)")
    }

    private func connected(_ phone: GroupPhone, to mail: VideoMailbox, through gate: Gate? = nil) throws -> GroupPhone {
        let relay = try Relay(base: phone.relay.base) { request in
            try await gate?.pass(request)
            return try await mail.respond(request)
        }
        return GroupPhone(namespace: phone.namespace, card: phone.card, vault: phone.vault, relay: relay)
    }

    /// Two friends who have a chat, and the second one's app.
    private func friends(_ mail: VideoMailbox, _ gate: Gate) async throws -> (GroupPhone, GroupPhone, Session) {
        let phones = try await mail.groups.phones(namespaces)
        let (a, b) = try (connected(phones.0, to: mail), connected(phones.1, to: mail, through: gate))
        _ = try await a.exchange.sendText("Hi", to: b.id, expectedPolicy: .initial)
        try await a.sync()
        try await b.sync()
        let session = Session(vault: b.vault, relay: b.relay, camera: Camera())
        session.active = true
        session.page = .chats
        await session.refresh()
        return (a, b, session)
    }

    private func texts(_ session: Session, from peer: UUID) -> [ChatItem.Content] {
        session.thread(for: peer).map(\.content)
    }

    func testATextShowsWhileTheRestOfItsSyncGoesOn() async throws {
        let mail = VideoMailbox(), gate = Gate()
        let (a, b, session) = try await friends(mail, gate)
        session.path = [.conversation(a.id)]
        try await wait("opened the chat") { session.isViewing(a.id) }
        XCTAssertEqual(texts(session, from: a.id), [.text("Hi")])

        // A story's photo loads by itself, long after the text was stored.
        _ = try await a.exchange.sendText("Look at this", to: b.id, expectedPolicy: .initial)
        let photo = try VideoParts.seal(Data(repeating: 7, count: 5_000), in: a.vault.videoFiles.staging, id: UUID())
        _ = try await a.exchange.postStory(photo, content: StoryContent(media: .photo, preview: Data([1, 2, 3])))
        for _ in 0..<4 { _ = try await a.exchange.sync(now: Date()) }
        for route in ["count", "video-read"] { gate.hold(route) }
        session.sync()
        try await wait("showed the text") { texts(session, from: a.id).last == .text("Look at this") }
        // Not even for whether new keys are needed.
        try await wait("asked for the keys") { gate.waits(at: "count") }
        gate.release("count")
        try await wait("asked for the photo") { gate.waits(at: "video-read") }
        XCTAssertNotNil(session.syncing)
        XCTAssertTrue(gate.waits(at: "video-read"))
        XCTAssertEqual(session.inbox.activity[a.id]?.unread, 2)
        try await wait("showed the ring too") { session.shelf.friends.count == 1 }
        XCTAssertTrue(gate.waits(at: "video-read"))
        gate.release("video-read")
        await session.syncing?.value
        XCTAssertFalse(session.offline)
    }

    /// A sync can move videos and stories for a while. That holds up neither them nor anything new.
    func testNewsAndFinishedVideosShowWhileOthersLoad() async throws {
        let mail = VideoMailbox(), gate = Gate()
        let (a, b, session) = try await friends(mail, gate)
        session.path = [.conversation(a.id)]
        try await wait("opened the chat") { session.isViewing(a.id) }
        for _ in 0..<4 {
            let clip = try VideoParts.seal(Data(repeating: 7, count: 5_000), in: a.vault.videoFiles.staging, id: UUID())
            _ = try await a.exchange.sendVideo(clip, draft: VideoMetadata(quality: .hd60, durationMS: 2_345, hasAudio: true),
                                               to: .direct(b.id), playback: .loop, retention: .saved,
                                               expectedPolicy: .initial, audience: nil)
        }
        for _ in 0..<8 { _ = try await a.exchange.sync(now: Date()) }
        let before = await mail.count("list")
        session.offline = true
        gate.hold("video-read")
        session.sync()
        try await wait("asked for a video") { gate.waits(at: "video-read") }
        gate.release("video-read", all: false)
        try await wait("asked for the next one") { gate.waits(at: "video-read") }
        try await wait("showed the first one") { texts(session, from: a.id).count == 2 }
        XCTAssertFalse(session.offline)
        var lists = await mail.count("list")
        XCTAssertEqual(lists, before + 1)

        // The relay says that something is here.
        _ = try await a.exchange.sendText("Look at this", to: b.id, expectedPolicy: .initial)
        try await a.sync()
        let told = await mail.count("list")
        session.sync()
        gate.release("video-read", all: false)
        try await wait("showed the text") { texts(session, from: a.id).contains(.text("Look at this")) }
        lists = await mail.count("list")
        XCTAssertEqual(lists, told + 1)
        let reads = await mail.reads
        XCTAssertLessThan(reads.count, 4, "It didn't wait for the other videos")
        gate.release("video-read")
        await session.syncing?.value
        try await wait("showed the rest") { texts(session, from: a.id).count == 6 }
    }

    /// A sync that moves videos can go on long after something else in it has failed.
    func testAFailureShowsWhileTheVideosOfItsSyncLoad() async throws {
        let mail = VideoMailbox(), gate = Gate()
        let (a, b, session) = try await friends(mail, gate)
        for _ in 0..<2 {
            let clip = try VideoParts.seal(Data(repeating: 7, count: 5_000), in: a.vault.videoFiles.staging, id: UUID())
            _ = try await a.exchange.sendVideo(clip, draft: VideoMetadata(quality: .hd60, durationMS: 2_345, hasAudio: true),
                                               to: .direct(b.id), playback: .loop, retention: .saved,
                                               expectedPolicy: .initial, audience: nil)
        }
        for _ in 0..<4 { _ = try await a.exchange.sync(now: Date()) }
        XCTAssertFalse(session.offline)
        gate.fail("count")
        gate.hold("video-read")
        session.sync()
        try await wait("asked for a video") { gate.waits(at: "video-read") }
        XCTAssertFalse(session.offline)
        gate.release("video-read", all: false)
        try await wait("showed that something failed") { session.offline }
        try await wait("asked for the next video") { gate.waits(at: "video-read") }
        XCTAssertNotNil(session.syncing)
        gate.release("video-read")
        await session.syncing?.value
        XCTAssertTrue(session.offline)
    }

    /// The refresh that opens a chat may end while a newer one is under way, which knows about a new message.
    func testOpeningAChatKeepsNewerNews() async throws {
        let (a, b, session) = try await friends(VideoMailbox(), Gate())
        let vault = b.vault, peer = a.id
        let holding = DispatchSemaphore(value: 0), (entered, enters) = AsyncStream<Void>.makeStream()
        // The vault is busy, so everything below waits for it in this order.
        let busy = Task.detached {
            try await vault.transaction { _ in
                enters.yield()
                _ = holding.wait(timeout: .now() + 5)
            }
        }
        for await _ in entered { break }
        session.path = [.conversation(peer)]
        let storing = Task {
            try await vault.transaction { state in
                state.record(.text("News"), id: UUID(), peer: peer, issuedAt: Int64(Date().timeIntervalSince1970 * 1000),
                             outgoing: false, policy: .initial)
            }
        }
        let newer = Task { await session.refresh() }
        for _ in 0..<20 { await Task.yield() }
        holding.signal()
        try await busy.value
        try await storing.value
        await newer.value
        XCTAssertEqual(texts(session, from: peer).last, .text("News"))
    }

    func testAChatOpenedByANotificationLoadsUntilTheInboxIsTaken() async throws {
        let mail = VideoMailbox(), gate = Gate()
        let (a, b, session) = try await friends(mail, gate)
        let thread = ConversationID.direct(a.id), note = PushNames.Note(sender: a.id, media: false)
        // Opened from Chats.
        session.path = [.conversation(thread)]
        XCTAssertFalse(session.isLoading(thread))
        session.path = []

        // This sync asked before the tap, so what the notification was about may have come since.
        gate.hold("list")
        session.sync()
        try await wait("asked for the inbox") { gate.waits(at: "list") }
        session.open(note)
        XCTAssertEqual(session.path, [.conversation(thread)])
        XCTAssertTrue(session.isLoading(thread))
        gate.release("list", all: false)
        try await wait("asked again") { gate.waits(at: "list") }
        XCTAssertTrue(session.isLoading(thread))
        _ = try await a.exchange.sendText("Look at this", to: b.id, expectedPolicy: .initial)
        _ = try await a.sync()
        // It ends with the message on the screen, not before.
        gate.hold("send")
        gate.release("list")
        try await wait("ended") { !session.isLoading(thread) }
        XCTAssertEqual(texts(session, from: a.id).last, .text("Look at this"))
        XCTAssertNotNil(session.syncing)
        gate.release("send")
        await session.syncing?.value

        // The chat was still open. Nothing is new this time.
        session.open(note)
        XCTAssertTrue(session.isLoading(thread))
        await session.syncing?.value
        XCTAssertFalse(session.isLoading(thread))

        // The chat is left.
        gate.hold("list")
        session.open(note)
        session.path = []
        XCTAssertFalse(session.isLoading(thread))
        session.path = [.conversation(thread)]
        XCTAssertFalse(session.isLoading(thread))
        gate.release("list")
        await session.syncing?.value

        // Control Center covers it. The sync after that finds the message.
        gate.hold("list")
        session.open(note)
        session.setActive(false)
        gate.release("list")
        XCTAssertTrue(session.isLoading(thread))
        session.active = true
        session.sync()
        await session.syncing?.value
        XCTAssertFalse(session.isLoading(thread))

        // The relay can't be reached.
        gate.fail("list")
        session.open(note)
        XCTAssertTrue(session.isLoading(thread))
        await session.syncing?.value
        XCTAssertTrue(session.offline)
        XCTAssertFalse(session.isLoading(thread))
        session.setActive(false)
    }

    /// What it stored, the vault says itself, also what comes after that.
    func testASyncTellsOnceThatItHasTheInbox() async throws {
        let mail = VideoMailbox(), phones = try await mail.groups.phones(namespaces)
        let (a, b, c) = try (connected(phones.0, to: mail), connected(phones.1, to: mail), connected(phones.2, to: mail))
        func told() async throws -> [Bool?] {
            let heard = Mutex<[Bool?]>([])
            _ = try await Exchange.$taken.withValue({ failed in heard.withLock { $0.append(failed) } }) {
                try await b.exchange.syncAll(now: Date())
            }
            return heard.withLock { $0 }
        }
        var heard = try await told()
        XCTAssertEqual(heard, [nil])
        for text in ["One", "Two", "Three"] { _ = try await a.exchange.sendText(text, to: b.id, expectedPolicy: .initial) }
        try await a.sync()
        heard = try await told()
        XCTAssertEqual(heard, [nil])

        // Someone who has a link of theirs. What strangers send is looked at last.
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        for phone in [b, c] { try await phone.vault.transaction { try $0.setUsername("Sam", now: now) } }
        let link = try await Pairing(vault: b.vault, relay: b.relay).issueLink(now: now)
        let asking = Pairing(vault: c.vault, relay: c.relay)
        try await asking.request(asking.previewLink(link, now: now))
        try await c.sync()
        let changes = b.vault.changes(), last = UUID()
        heard = try await told()
        XCTAssertEqual(heard, [nil])
        try await b.vault.transaction {
            $0.record(.text("The last one"), id: UUID(), peer: last, issuedAt: 1_000, outgoing: false, policy: .initial)
        }
        var said = StoreChange()
        for await change in changes {
            if change.chats.contains(.direct(last)) { break }
            said.formUnion(change)
        }
        XCTAssertTrue(said.people)
        let asked = try await b.state().pendingFriendRequests?.count
        XCTAssertEqual(asked, 1)
    }

    func testAnOpenAppSyncsWhenTheRelaySaysSoAndReconnects() async throws {
        let (_, b, _, _) = try await GroupMailbox().phones(namespaces)
        let lists = Mutex(0), requests = Mutex<[URLRequest]>([])
        let (connections, connected) = AsyncStream.makeStream(of: AsyncThrowingStream<LiveEvent, Error>.Continuation.self)
        let transport: Relay.Transport = { request in
            switch request.url?.lastPathComponent {
            case "count": return (200, Data(#"{"count":12}"#.utf8))
            case "group-list": return (200, Data(#"{"entries":[],"capacity":16}"#.utf8))
            case "list":
                lists.withLock { $0 += 1 }
                return (200, Data(#"{"entries":[]}"#.utf8))
            default: return (204, Data())
            }
        }
        let relay = try Relay(base: b.relay.base, transport: transport) { request in
            requests.withLock { $0.append(request) }
            return AsyncThrowingStream { connected.yield($0) }
        }
        let quiet = try Relay(base: b.relay.base, transport: transport)
        let none = try await Exchange(vault: b.vault, relay: quiet).live()
        XCTAssertNil(none, "A test never opens a real connection")

        let session = Session(vault: b.vault, relay: relay, camera: Camera())
        var waits: [Int] = []
        session.retryDelay = { waits.append($0); return .zero }
        func settle(_ ready: () -> Bool) async throws {
            for _ in 0..<500 where !ready() { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(ready())
        }
        session.setActive(true)
        var next = connections.makeAsyncIterator()
        let first = await next.next()
        try await settle { lists.withLock { $0 } > 0 }
        XCTAssertFalse(session.live)
        let request = try XCTUnwrap(requests.withLock { $0.first })
        XCTAssertEqual(request.url?.absoluteString, "wss://fixture.invalid/v1/live")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Mirage-Device"), b.id.relayID)
        XCTAssertNotNil(request.value(forHTTPHeaderField: "Authorization"))

        // Whatever came before the connection is fetched, a quiet pong fetches nothing, and news does.
        for (event, more) in [(LiveEvent.alive, true), (.alive, false), (.changed, true)] {
            try await Task.sleep(for: .milliseconds(150))
            let before = lists.withLock { $0 }
            first?.yield(event)
            if more { try await settle { lists.withLock { $0 } > before } }
            else {
                try await Task.sleep(for: .milliseconds(150))
                XCTAssertEqual(lists.withLock { $0 }, before)
            }
            XCTAssertTrue(session.live)
        }

        first?.finish(throwing: URLError(.networkConnectionLost))
        let second = await next.next()
        XCTAssertFalse(session.live)
        XCTAssertEqual(waits, [1])
        second?.yield(.alive)
        try await settle { session.live }

        let closed = expectation(description: "closed")
        second?.onTermination = { _ in closed.fulfill() }
        // Control Center doesn't close it. Leaving does.
        session.setActive(false)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(session.live)
        session.leave()
        await fulfillment(of: [closed], timeout: 2)
        XCTAssertFalse(session.live)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(requests.withLock { $0.count }, 2)
    }
}

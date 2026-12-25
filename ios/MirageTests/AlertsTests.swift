import SignalKit
import Synchronization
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

    func testNotificationsSayWhoAndWhereWithoutTheMessage() throws {
        var names = PushNames(key: Data(0..<32))
        func shown(_ note: PushNames.Note, first: Bool = true) -> [String] {
            let content = UNMutableNotificationContent()
            (content.title, content.body) = ("Mirage", "New message")
            names.describe(note, first: first, in: content)
            return [content.title, content.body, content.threadIdentifier]
        }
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
        XCTAssertEqual(shown(text, first: false), ["Avery", "New message", sender.uuidString])
        XCTAssertEqual(shown(photo), ["Avery", "Sent a photo or video", sender.uuidString])
        names.asked = nil
        names.friends = [sender: "Avery"]
        names.groups = [group: "Trip"]
        XCTAssertEqual(shown(text), ["Avery", "New message", sender.uuidString])
        XCTAssertEqual(shown(photo), ["Avery", "Sent a photo or video", sender.uuidString])
        for (video, words) in [(false, "Sent a photo"), (true, "Sent a video")] {
            let note = try JSONDecoder().decode(PushNames.Note.self, from: Data("""
            {"sender":"\(sender.uuidString.lowercased())","media":true,"video":\(video)}
            """.utf8))
            XCTAssertEqual(shown(note), ["Avery", words, sender.uuidString])
        }
        XCTAssertEqual(shown(post), ["Trip", "New message", group.uuidString])
        names.members = [sender: "Avery"]
        XCTAssertEqual(shown(post), ["Trip", "Avery: New message", group.uuidString])

        try names.save(to: file)
        XCTAssertEqual(PushNames.load(from: file), names)
        // The file that Build 9 left has a field this build no longer reads.
        try Data(#"{"key":"AAAA","friends":[],"members":[],"groups":[],"approved":["\#(sender.uuidString)"]}"#.utf8).write(to: file)
        XCTAssertEqual(PushNames.load(from: file)?.key, Data(count: 3))
        XCTAssertEqual(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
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

    // MARK: What arrived

    /// Holds back what the relay answers to one route, until the test lets it go.
    private final class Gate: Sendable {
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
        XCTAssertEqual(session.shelf.friends.count, 1, "The ring is there too")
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
        XCTAssertEqual(texts(session, from: a.id).count, 6)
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

    func testASyncTellsOnceAboutTheInboxAndOnceAboutStrangers() async throws {
        let mail = VideoMailbox(), phones = try await mail.groups.phones(namespaces)
        let (a, b, c) = try (connected(phones.0, to: mail), connected(phones.1, to: mail), connected(phones.2, to: mail))
        func told() async throws -> [Bool] {
            let heard = Mutex<[Bool]>([])
            _ = try await Exchange.$taken.withValue({ stored, _ in heard.withLock { $0.append(stored) } }) {
                try await b.exchange.syncAll(now: Date())
            }
            return heard.withLock { $0 }
        }
        var heard = try await told()
        XCTAssertEqual(heard, [false])
        for text in ["One", "Two", "Three"] { _ = try await a.exchange.sendText(text, to: b.id, expectedPolicy: .initial) }
        try await a.sync()
        heard = try await told()
        XCTAssertEqual(heard, [true])

        // Someone who has a link of theirs. What strangers send is looked at last.
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        for phone in [b, c] { try await phone.vault.transaction { try $0.setUsername("Sam", now: now) } }
        let link = try await Pairing(vault: b.vault, relay: b.relay).issueLink(now: now)
        let asking = Pairing(vault: c.vault, relay: c.relay)
        try await asking.request(asking.previewLink(link, now: now))
        try await c.sync()
        heard = try await told()
        XCTAssertEqual(heard, [false, true])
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
        session.setActive(false)
        await fulfillment(of: [closed], timeout: 2)
        XCTAssertFalse(session.live)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(requests.withLock { $0.count }, 2)
    }
}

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

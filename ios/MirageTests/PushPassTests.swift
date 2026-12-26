import SignalKit
import Synchronization
import UIKit
import XCTest
@testable import Mirage

/// What one phone asks of the relay in one pass, in the order in which it asks. A test can answer in the relay's place.
final class Line: Sendable {
    struct Request: Sendable {
        let http: URLRequest
        let route: Route
        let delivery: UUID?
        /// False if the phone wants the packet without its picture.
        let content: Bool?

        init(_ http: URLRequest) throws {
            self.http = http
            route = try XCTUnwrap(http.url.flatMap { Route(rawValue: $0.lastPathComponent) })
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(http.httpBody)) as? [String: Any])
            delivery = (body["deliveryID"] as? String).flatMap(UUID.init)
            content = body["content"] as? Bool
        }
    }

    typealias Answer = @Sendable (Request) async throws -> (Int, Data)?
    private let relay: Relay.Transport
    private let answer: Answer
    private let asked = Mutex<[Request]>([])

    init(_ relay: @escaping Relay.Transport, answer: @escaping Answer) {
        self.relay = relay
        self.answer = answer
    }

    var requests: [Request] { asked.withLock { $0 } }
    var routes: [Route] { requests.map(\.route) }
    func count(_ route: Route) -> Int { routes.count { $0 == route } }

    func respond(_ http: URLRequest) async throws -> (Int, Data) {
        let request = try Request(http)
        asked.withLock { $0.append(request) }
        if let given = try await answer(request) { return given }
        return try await relay(http)
    }
}

/// Turns true once, in the middle of something.
final class Flag: Sendable {
    private let value = Mutex(false)
    var isUp: Bool { value.withLock { $0 } }
    func raise() { value.withLock { $0 = true } }
    /// True for the first who asks.
    func take() -> Bool {
        value.withLock { taken in
            defer { taken = true }
            return !taken
        }
    }
}

/// What the notification extension does when a push arrives, run here by the app.
@MainActor
final class PushPassTests: XCTestCase {
    private let namespaces = (0..<5).map { _ in UUID() }
    private let mail = ReactionRelay()
    private let videos = VideoMailbox()
    private var clock: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    override func tearDown() async throws {
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: StoreLocation.namespace(id).directory)
        }
    }

    // MARK: Setup

    /// Only A is a friend of the others.
    private func phones() async throws -> [GroupPhone] {
        await mail.groups.listAttachments()
        let (a, b, c, d) = try await mail.groups.phones(Array(namespaces.prefix(4)))
        return try [a, b, c, d].map { phone in
            GroupPhone(namespace: phone.namespace, card: phone.card, vault: phone.vault,
                       relay: try Relay(base: phone.relay.base) { [mail] in try await mail.respond($0) })
        }
    }

    /// A and B have written to each other, and know each other's version. That is what a receipt needs.
    private func friends() async throws -> (GroupPhone, GroupPhone, ItemReference) {
        let all = try await phones(), (a, b) = (all[0], all[1])
        let before = try await text("Before", from: a, to: b)
        for phone in [b, a] { try await phone.sync() }
        return (a, b, before)
    }

    private func club(_ all: [GroupPhone]) async throws -> GroupAudience {
        let (a, b, c) = (all[0], all[1], all[2])
        let id = try await a.service.create(title: "Club", peers: [b.id, c.id])
        try await b.service.refresh()
        try await c.service.refresh()
        try await b.verify(c, in: id)
        try await c.verify(b, in: id)
        for phone in [b, c, b, a] { try await phone.sync() }
        return try await a.state().audience(for: id)
    }

    @discardableResult
    private func text(_ body: String, from sender: GroupPhone, to recipient: GroupPhone) async throws -> ItemReference {
        let message = try await sender.exchange.sendText(body, to: recipient.id, expectedPolicy: .initial)
        try await sender.sync()
        return ItemReference(author: sender.id, message: message)
    }

    @discardableResult
    private func post(_ content: GroupContent, from phone: GroupPhone, to roster: GroupAudience) async throws -> ItemReference {
        let message = try await phone.exchange.sendGroup(content, expected: roster)
        try await phone.sync()
        return ItemReference(author: phone.id, message: message)
    }

    private func photo(_ color: UIColor = .black) throws -> SealedPhoto {
        try PhotoCodec.prepare(UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).jpegData(withCompressionQuality: 1) {
            color.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
        })
    }

    @discardableResult
    private func snap(_ photo: SealedPhoto, from sender: GroupPhone, to recipient: GroupPhone) async throws -> ItemReference {
        let message = try await sender.exchange.send(photo, to: recipient.id, seconds: nil, retention: .replay)
        try await sender.sync()
        return ItemReference(author: sender.id, message: message)
    }

    /// Something that the sender's app would never send.
    private func deliver(_ packet: Packet, from sender: GroupPhone, to recipient: GroupPhone, picture: Data? = nil) async throws {
        let account = try await sender.state().enrolled()
        let envelope = Envelope(deliveryID: UUID().relayID, recipient: recipient.id.relayID, expiresAt: clock + 3_600_000,
                                kind: packet.kind, packet: packet.bytes, attachmentID: picture.map { _ in UUID().relayID },
                                ciphertext: picture, sender: nil)
        _ = try await sender.relay.authenticated(account).post(.send, envelope, as: Empty.self)
    }

    private func item(_ phone: GroupPhone, _ reference: ItemReference) async throws -> ChatItem? {
        try await phone.state().history.values.first { $0.reference == reference }
    }

    private func stage(_ phone: GroupPhone, _ reference: ItemReference) async throws -> ChatItem.Stage? {
        try await item(phone, reference)?.stage
    }

    private func react(_ phone: GroupPhone, _ emoji: String, to reference: ItemReference) async throws {
        let found = try await item(phone, reference), id = try XCTUnwrap(found?.id), now = clock
        try await phone.vault.transaction { try $0.react(emoji, to: id, now: now) }
        try await phone.sync()
    }

    private func see(_ reference: ItemReference, on phone: GroupPhone) async throws {
        let found = try await item(phone, reference), id = try XCTUnwrap(found?.id)
        try await phone.vault.transaction { $0.markSeen(id, at: Date()) }
    }

    private func line(_ answer: @escaping Line.Answer = { _ in nil }) -> Line {
        Line({ [mail] in try await mail.respond($0) }, answer: answer)
    }

    private func exchange(_ vault: Vault, _ phone: GroupPhone, over line: Line) throws -> Exchange {
        Exchange(vault: vault, relay: try Relay(base: phone.relay.base) { try await line.respond($0) })
    }

    private func push(_ phone: GroupPhone, over line: Line? = nil, at now: Date = Date(), for time: Duration = .seconds(60),
                      stop: @escaping @Sendable () -> Bool = { false }) async throws -> Exchange.Taken {
        try await exchange(phone.vault, phone, over: line ?? self.line())
            .receiveOnPush(now: now, deadline: .now + time, stop: stop)
    }

    /// The app sees to its queue, but nothing it asks of this kind gets through.
    private func sync(_ phone: GroupPhone, losing route: Route) async throws {
        _ = try await exchange(phone.vault, phone, over: line { request in
            if request.route == route { throw URLError(.networkConnectionLost) }
            return nil
        }).syncAll(now: Date())
    }

    /// Every file of a store, in all of its folders.
    private func files(of phone: GroupPhone) throws -> Set<String> {
        let folder = StoreLocation.namespace(phone.namespace).directory
        return Set(try FileManager.default.subpathsOfDirectory(atPath: folder.path).filter {
            try FileManager.default.attributesOfItem(atPath: folder.appending(path: $0).path)[.type] as? FileAttributeType != .typeDirectory
        })
    }

    /// The database, its log and the log's index.
    private let databaseFiles: Set<String> = ["store.sqlite", "store.sqlite-wal", "store.sqlite-shm"]

    // MARK: Direct chats

    func testATextIsStoredAndItsSenderHearsOfIt() async throws {
        let (a, b, _) = try await friends()
        let hello = try await text("Hello", from: a, to: b), line = line()
        let taken = try await push(b, over: line)
        XCTAssertEqual(taken, Exchange.Taken(stored: 1, left: 0))
        XCTAssertEqual(line.routes, [.list, .fetch, .ack, .groupList, .send])
        XCTAssertNil(line.requests.first { $0.route == .fetch }?.content, "It has no picture to leave out")
        let received = try await item(b, hello), left = await mail.groups.waiting(for: b.id)
        XCTAssertEqual(received?.content, .text("Hello"))
        XCTAssertNil(received?.seenAt)
        XCTAssertEqual(left, 0)
        var shown = try await stage(a, hello)
        XCTAssertEqual(shown, .sent)
        try await a.sync()
        shown = try await stage(a, hello)
        XCTAssertEqual(shown, .delivered)
    }

    func testAPhotoIsTakenWithItsPictureApart() async throws {
        let (a, b, _) = try await friends()
        let photo = try photo(.orange), sent = try await snap(photo, from: a, to: b), line = line()
        let taken = try await push(b, over: line)
        XCTAssertEqual(taken, Exchange.Taken(stored: 1, left: 0))
        XCTAssertEqual(line.routes, [.list, .fetch, .fetchContent, .ack, .groupList, .send])
        XCTAssertEqual(line.requests.first { $0.route == .fetch }?.content, false)
        let state = try await b.state(), asset = try XCTUnwrap(state.inbox.first?.assetID)
        XCTAssertNil(state.history[asset]?.seenAt)
        XCTAssertEqual(try files(of: b), databaseFiles.union([asset.uuidString]))

        // In the app it opens once, as any other.
        try await b.sync()
        let viewer = Viewer(vault: b.vault), shown = try await viewer.open(asset, now: Date())
        XCTAssertTrue(shown.dataProvider?.data == (try PhotoCodec.render(photo)).dataProvider?.data)
        viewer.dismiss()
        viewer.leaveConversation()
        do {
            _ = try await viewer.open(asset, now: Date())
            XCTFail("Opened twice")
        } catch {}
        XCTAssertEqual(try files(of: b), databaseFiles)
        try await a.sync()
        let told = try await stage(a, sent)
        XCTAssertEqual(told, .delivered)
    }

    /// Each item and photo without the ID that this phone gave it.
    private func contents(_ state: LocalState) throws -> Set<String> {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        func text(_ value: some Encodable, _ id: UUID) throws -> String {
            String(decoding: try encoder.encode(value), as: UTF8.self).replacingOccurrences(of: id.uuidString, with: "this")
        }
        return Set(try state.history.values.map { try text($0, $0.id) } + state.inbox.map { try text($0, $0.assetID) })
    }

    func testAPassAndASyncEndTheSame() async throws {
        let (a, b, _) = try await friends(), photo = try photo(.orange)
        try await text("One", from: a, to: b)
        try await snap(photo, from: a, to: b)
        try await text("Two", from: a, to: b)
        let before = try await b.state(), twin = try Vault(namespace: namespaces[4])
        try await twin.transaction { $0 = before }
        // The relay doesn't hear what the first one is done with, so the second finds the same inbox.
        try await exchange(twin, b, over: line { [.ack, .send, .publish].contains($0.route) ? (204, Data()) : nil }).sync(now: Date())
        let taken = try await push(b)
        XCTAssertEqual(taken, Exchange.Taken(stored: 3, left: 0))

        let (synced, pushed) = try await (twin.inspect { state, _ in state }, b.state())
        let different = LocalState.places.filter { $0.differs(synced, pushed) }.map(\.name)
        XCTAssertEqual(Set(different).subtracting(["records", "history", "inbox", "attachmentIDs"]), [])
        XCTAssertEqual(try contents(synced), try contents(pushed))
        XCTAssertEqual(try contents(pushed).count, 5)
        for (vault, state) in [(twin, synced), (b.vault, pushed)] {
            let asset = try XCTUnwrap(state.inbox.first?.assetID), bytes = try await vault.read(asset)
            XCTAssertEqual(state.attachmentIDs, [asset])
            XCTAssertTrue(bytes == photo.ciphertext)
        }
    }

    func testTheAppTakesNothingTwice() async throws {
        let (a, b, _) = try await friends()
        let one = try await text("One", from: a, to: b), snap = try await snap(photo(), from: a, to: b)
        // The relay doesn't hear that they arrived.
        var taken = try await push(b, over: line { request in
            if request.route == .ack { throw URLError(.networkConnectionLost) }
            return nil
        })
        XCTAssertEqual(taken, Exchange.Taken(stored: 2, left: 0))
        let stored = try await b.state()
        let line = line()
        taken = try await push(b, over: line)
        XCTAssertEqual(taken, Exchange.Taken())
        XCTAssertEqual(line.routes, [.list, .ack, .ack], "Neither fetched again nor told again")
        try await b.sync()
        let state = try await b.state()
        XCTAssertEqual(state.history, stored.history)
        XCTAssertEqual(state.inbox, stored.inbox)

        // The same after a pass that did reach it.
        let two = try await text("Two", from: a, to: b)
        _ = try await push(b)
        let known = try await b.state().history
        try await b.sync()
        let (after, acks) = try await (b.state().history, mail.acks)
        XCTAssertEqual(after, known)
        for reference in [one, snap, two] { XCTAssertEqual(acks.count { $0 == reference.message.relayID }, 1) }
    }

    // MARK: Pictures that can't be had

    func testAPictureThatCannotBeHadWaitsForTheApp() async throws {
        let (a, b, _) = try await friends()
        let snap = try await snap(photo(), from: a, to: b)
        let folder = StoreLocation.namespace(b.namespace).directory
        let answers: [(String, Line.Answer)] = [
            ("gone", { _ in (404, Data()) }),
            ("lost", { _ in throw URLError(.networkConnectionLost) }),
            ("shorter than any", { _ in (200, Data(count: 28)) }),
            // The app was launched meanwhile, and removes what it finds half done.
            ("swept", { _ in
                for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) where name.hasPrefix(".arriving-") {
                    try FileManager.default.removeItem(at: folder.appending(path: name))
                }
                return nil
            })
        ]
        for (name, answer) in answers {
            let after = try await text(name, from: a, to: b)
            let line = line { $0.route == .fetchContent ? try await answer($0) : nil }
            let taken = try await push(b, over: line), state = try await b.state(), acks = await mail.acks
            XCTAssertEqual(taken, Exchange.Taken(stored: 1, left: 1), name)
            XCTAssertEqual(line.count(.fetchContent), 1, name)
            XCTAssertTrue(state.history.values.contains { $0.reference == after }, name)
            XCTAssertTrue(state.inbox.isEmpty && state.attachmentIDs.isEmpty, name)
            XCTAssertTrue(acks.contains(after.message.relayID), name)
            XCTAssertFalse(acks.contains(snap.message.relayID), name)
            XCTAssertEqual(try files(of: b), databaseFiles, name)
        }
        // Its packet is still unopened, so the app can take both together.
        try await b.sync()
        let state = try await b.state()
        XCTAssertEqual(state.inbox.count, 1)
    }

    func testARelayThatAlwaysSendsThePictureKeepsThePhoto() async throws {
        let (a, b, _) = try await friends()
        try await snap(photo(), from: a, to: b)
        let after = try await text("After", from: a, to: b)
        let taken = try await push(b, over: line { $0.content == false ? (400, Data()) : nil })
        XCTAssertEqual(taken, Exchange.Taken(stored: 1, left: 1))
        let received = try await item(b, after)
        XCTAssertNotNil(received)
        try await b.sync()
        let state = try await b.state()
        XCTAssertEqual(state.inbox.count, 1)
    }

    /// The extension has little memory, and a reply is read whole.
    func testAPassReadsNoReplyLargerThanAPacketNeeds() async throws {
        let (a, b, _) = try await friends()
        try await text("Hello", from: a, to: b)
        try await snap(photo(), from: a, to: b)
        let taken = try await push(b, over: line { [mail] request in
            guard request.route == .fetch else { return nil }
            let (status, reply) = try await mail.respond(request.http)
            return (status, reply + Data(repeating: 0x20, count: 131_072))
        })
        XCTAssertEqual(taken, Exchange.Taken(stored: 0, left: 2))
        try await b.sync()
        let state = try await b.state()
        XCTAssertEqual(state.history.count, 3)
    }

    func testAPhotoThatWouldBePutOffIsNotDownloaded() async throws {
        let (a, b, _) = try await friends()
        try await snap(photo(), from: a, to: b)
        // They haven't said yet that they compared numbers.
        try await b.vault.transaction { $0.contacts[a.id]?.remoteVerified = false }
        var line = line(), taken = try await push(b, over: line)
        XCTAssertEqual(taken, Exchange.Taken(stored: 0, left: 1))
        XCTAssertEqual(Set(line.routes), [.list, .fetch])
        try await b.vault.transaction { $0.contacts[a.id]?.remoteVerified = true }
        taken = try await push(b)
        XCTAssertEqual(taken, Exchange.Taken(stored: 1, left: 0))

        // Someone else has their account, or they have a new phone.
        let bundle = try await b.vault.transaction { state in
            let engine = SignalEngine(id: b.id, records: state.records, pins: [:]), bundle = try engine.bootstrap()
            state.records = try engine.records()
            return bundle
        }
        try await deliver(.underAnotherKey(from: a.id, to: bundle), from: a, to: b, picture: photo().ciphertext)
        line = self.line()
        taken = try await push(b, over: line)
        XCTAssertEqual(taken, Exchange.Taken(stored: 0, left: 1))
        XCTAssertEqual(line.routes, [.list, .fetch])
        let state = try await b.state()
        XCTAssertEqual(state.contacts[a.id]?.changed, true, "The warning is kept")
    }

    // MARK: Videos and stories

    /// A and B have written to each other.
    private func watchers() async throws -> [GroupPhone] {
        let (a, b, c, _) = try await videos.groups.phones(Array(namespaces.prefix(4)))
        let phones = try [a, b, c].map { phone in
            GroupPhone(namespace: phone.namespace, card: phone.card, vault: phone.vault,
                       relay: try Relay(base: phone.relay.base) { [videos] in try await videos.respond($0) })
        }
        try await text("Before", from: phones[0], to: phones[1])
        for phone in [phones[1], phones[0]] { try await drain(phone) }
        return phones
    }

    @discardableResult
    private func film(from phone: GroupPhone, to thread: ConversationID, _ roster: GroupAudience? = nil) async throws -> SealedVideo {
        let files = try phone.vault.videoFiles, bytes = Data(repeating: 7, count: 5_000)
        let url = try files.newRecording(reserving: bytes.count)
        try bytes.write(to: url, options: .completeFileProtection)
        let clip = try files.sealRecording(file: url, id: UUID())
        _ = try await phone.exchange.sendVideo(clip, draft: VideoMetadata(quality: .hd60, durationMS: 2_345, hasAudio: true), to: thread,
                                               playback: .loop, retention: .replay, expectedPolicy: nil, audience: roster)
        try await drain(phone)
        return clip
    }

    private func drain(_ phone: GroupPhone) async throws {
        for _ in 0..<12 {
            if try await !phone.exchange.sync(now: Date()) { return }
        }
        XCTFail("Retry loop failed to yield")
    }

    /// Its envelope is stored in the first pass, and the second has nothing to do.
    private func pushTwice(_ phone: GroupPhone, asking routes: [Route] = [.list, .fetch]) async throws -> LocalState {
        let line = Line({ [videos] in try await videos.respond($0) }) { _ in nil }, acks = await videos.acks
        for stored in [1, 0] {
            let taken = try await push(phone, over: line)
            XCTAssertEqual(taken, Exchange.Taken(stored: stored, left: 0))
        }
        XCTAssertEqual(line.routes, routes + [.list])
        let after = await videos.acks
        XCTAssertEqual(after, acks)
        return try await phone.state()
    }

    func testOnlyTheEnvelopeOfAVideoIsStored() async throws {
        let all = try await watchers(), b = all[1], clip = try await film(from: all[0], to: .direct(b.id))
        let state = try await pushTwice(b)
        XCTAssertEqual(state.videoInbox.count, 1)
        XCTAssertNotNil(state.videoInbox.values.first?.descriptor, "Signal's key for it doesn't last")
        XCTAssertTrue(state.videos.isEmpty)
        XCTAssertEqual(state.history.count, 1, "It shows once it can be played")
        try await drain(b)
        let after = try await b.state(), waiting = await videos.waiting(for: b.id)
        XCTAssertEqual(after.videos.values.first?.key, clip.key)
        XCTAssertEqual(waiting, 0)
    }

    /// Its packet is sealed once all of it is up.
    func testAVideoThatIsUpWaitsSealed() async throws {
        let all = try await watchers(), (a, b) = (all[0], all[1])
        let sender = GroupPhone(namespace: a.namespace, card: a.card, vault: a.vault,
                                relay: try Relay(base: a.relay.base) { [videos] request in
            if request.url?.lastPathComponent == Route.videoCommit.rawValue { throw URLError(.networkConnectionLost) }
            return try await videos.respond(request)
        })
        do {
            try await film(from: sender, to: .direct(b.id))
            XCTFail("Reached the relay")
        } catch is URLError {}
        var people = try await a.state().unsentRecipients
        XCTAssertEqual(people, [b.id])
        try await a.vault.transaction { state in for id in state.videoOutbox.keys { state.videoOutbox[id]?.retry = VideoRetry() } }
        try await drain(a)
        people = try await a.state().unsentRecipients
        XCTAssertEqual(people, [])
    }

    func testTheEnvelopeOfAGroupsVideoIsStoredOnceTheGroupIsKnown() async throws {
        let all = try await watchers(), b = all[1], roster = try await club(all)
        let clip = try await film(from: all[0], to: .group(roster.id), roster)
        let state = try await pushTwice(b, asking: [.list, .fetch, .groupList, .fetch])
        XCTAssertEqual(state.videoInbox.values.map(\.groupID), [roster.id])
        XCTAssertNotNil(state.videoInbox.values.first?.descriptor)
        try await drain(b)
        let after = try await b.state()
        XCTAssertEqual(after.videos.values.first?.key, clip.key)
    }

    func testOnlyTheEnvelopeOfAStoryIsStored() async throws {
        let all = try await watchers(), (a, b) = (all[0], all[1])
        let sealed = try VideoParts.seal(Data(repeating: 7, count: 5_000), in: a.vault.videoFiles.staging, id: UUID())
        let posted = try await a.exchange.postStory(sealed, content: StoryContent(media: .photo, preview: Data([1, 2, 3])))
        try await drain(a)
        let state = try await pushTwice(b)
        XCTAssertEqual(state.stories.values.map(\.reference), [posted.reference])
        XCTAssertEqual(state.videoInbox.values.map(\.story), [true])
        try await drain(b)
        let after = try await b.state(), waiting = await videos.waiting(for: b.id)
        XCTAssertEqual(after.stories.count, 1)
        XCTAssertTrue(after.videoInbox.isEmpty)
        XCTAssertEqual(waiting, 0)
    }

    // MARK: Groups

    func testTextsInAGroupAreTakenAfterOneLookAtTheGroups() async throws {
        let all = try await phones(), (a, b) = (all[0], all[1]), roster = try await club(all)
        // A change of this phone that the relay hasn't got.
        let lost = line { request in
            if request.route == .groupChange { throw URLError(.networkConnectionLost) }
            return nil
        }
        do {
            let relay = try Relay(base: a.relay.base) { try await lost.respond($0) }
            _ = try await GroupService(vault: a.vault, relay: relay).create(title: "Later", peers: [all[2].id, all[3].id])
            XCTFail("Reached the relay")
        } catch is URLError {}
        var waiting = try await a.state().pendingGroupChanges?.count
        XCTAssertEqual(waiting, 1)
        let one = try await post(.text("One"), from: b, to: roster), two = try await post(.text("Two"), from: b, to: roster)
        let line = line(), taken = try await push(a, over: line)
        XCTAssertEqual(taken, Exchange.Taken(stored: 2, left: 0))
        XCTAssertEqual(line.count(.groupList), 1)
        XCTAssertEqual(Set(line.routes), [.list, .fetch, .groupList, .ack, .send])
        let state = try await a.state()
        waiting = state.pendingGroupChanges?.count
        XCTAssertEqual(waiting, 1)
        for reference in [one, two] { XCTAssertTrue(state.history.values.contains { $0.reference == reference }) }
        try await b.sync()
        for reference in [one, two] {
            let shown = try await stage(b, reference)
            XCTAssertEqual(shown, .delivered)
        }
    }

    func testAGroupThatCannotBeLookedAtWaitsForTheApp() async throws {
        let all = try await phones(), (a, b) = (all[0], all[1]), roster = try await club(all)
        let one = try await post(.text("One"), from: b, to: roster), direct = try await text("Direct", from: b, to: a)
        let two = try await post(.text("Two"), from: b, to: roster)
        let line = line { $0.route == .groupList ? (503, Data()) : nil }
        let taken = try await push(a, over: line)
        XCTAssertEqual(taken, Exchange.Taken(stored: 1, left: 2))
        XCTAssertEqual(line.count(.groupList), 1, "Once in a pass, whatever comes of it")
        XCTAssertEqual(line.count(.ack), 1)
        for (reference, isHere) in [(one, false), (direct, true), (two, false)] {
            let received = try await item(a, reference)
            XCTAssertEqual(received != nil, isHere)
        }
        try await a.sync()
        for reference in [one, two] {
            let received = try await item(a, reference)
            XCTAssertNotNil(received)
        }
    }

    /// Its receipt covers the picture as the relay would send it, so it can't be checked from a file.
    func testAGroupsPhotoWaitsForTheApp() async throws {
        let all = try await phones(), (a, b) = (all[0], all[1]), roster = try await club(all)
        let sent = try await post(.photo(photo(), seconds: nil, retention: .replay), from: b, to: roster), line = line()
        let taken = try await push(a, over: line)
        XCTAssertEqual(taken, Exchange.Taken(stored: 0, left: 1))
        XCTAssertEqual(line.routes, [.list, .fetch])
        XCTAssertEqual(line.requests.last?.content, false)
        try await a.sync()
        let received = try await item(a, sent)
        XCTAssertNotNil(received)
    }

    /// Its packet says that it is for the app, and the groups change nothing about that.
    func testAGroupsPhotoIsLookedAtOnce() async throws {
        let all = try await phones(), (a, b) = (all[0], all[1]), roster = try await club(all)
        for _ in 0..<2 { try await post(.photo(photo(), seconds: nil, retention: .replay), from: b, to: roster) }
        let text = try await post(.text("After them"), from: b, to: roster)
        let line = line(), taken = try await push(a, over: line)
        XCTAssertEqual(taken, Exchange.Taken(stored: 1, left: 2))
        XCTAssertEqual(line.count(.groupList), 1)
        let fetched = line.requests.filter { $0.route == .fetch }.compactMap(\.delivery)
        // The text a second time, once its group is known.
        XCTAssertEqual(Set(fetched).count, 3)
        XCTAssertEqual(fetched.count, 4)
        let received = try await item(a, text)
        XCTAssertNotNil(received)
    }

    /// It travels as an event between two people, and nothing around its packet says that it is for a group.
    func testAGroupsReactionFindsItsChat() async throws {
        let all = try await phones(), (a, b) = (all[0], all[1]), roster = try await club(all)
        let posted = try await post(.text("Club"), from: a, to: roster), direct = try await text("Direct", from: a, to: b)
        try await b.sync()
        try await a.sync()
        try await react(b, "👍", to: posted)
        var line = line(), taken = try await push(a, over: line)
        XCTAssertEqual(taken, Exchange.Taken(stored: 1, left: 0))
        XCTAssertEqual(line.routes, [.list, .fetch, .ack, .groupList])
        var state = try await a.state()
        XCTAssertEqual(state.history.values.first { $0.reference == posted }?.reactions?[b.id]?.emoji, "👍")
        XCTAssertEqual(state.reactionChats, [b.id: ConversationID.group(roster.id).rowKey()])
        XCTAssertEqual(state.heldEvents?.isEmpty, true)

        // The last one counts, although the first had to wait for its group.
        try await react(b, "🔥", to: posted)
        try await react(b, "❤️", to: direct)
        line = self.line()
        taken = try await push(a, over: line)
        XCTAssertEqual(taken, Exchange.Taken(stored: 2, left: 0))
        XCTAssertEqual(line.count(.groupList), 1)
        state = try await a.state()
        XCTAssertEqual(state.history.values.first { $0.reference == posted }?.reactions?[b.id]?.emoji, "🔥")
        XCTAssertEqual(state.reactionChats, [b.id: ConversationID.direct(b.id).rowKey()])
    }

    func testAMemberWhoIsNoFriendIsTakenAndAStrangerIsLeft() async throws {
        let all = try await phones(), (b, c, d) = (all[1], all[2], all[3]), roster = try await club(all)
        let mine = try await post(.text("From B"), from: b, to: roster)
        for phone in [c, b] { try await phone.sync() }
        let theirs = try await post(.text("From C"), from: c, to: roster)
        var line = line(), taken = try await push(b, over: line)
        XCTAssertEqual(taken, Exchange.Taken(stored: 1, left: 0))
        XCTAssertEqual(line.routes.prefix(3), [.list, .groupList, .fetch])
        let received = try await item(b, theirs)
        XCTAssertNotNil(received)
        try await c.sync()
        try await react(c, "👍", to: mine)
        taken = try await push(b)
        XCTAssertEqual(taken, Exchange.Taken(stored: 1, left: 0))
        let chats = try await b.state().reactionChats
        XCTAssertEqual(chats, [c.id: ConversationID.group(roster.id).rowKey()])

        // D knows B's ID, and is neither a friend nor in the group.
        await mail.forgetAcks()
        for picture in [nil, try photo().ciphertext] {
            try await deliver(Packet(kind: 2, bytes: Data([1])), from: d, to: b, picture: picture)
        }
        line = self.line()
        taken = try await push(b, over: line)
        XCTAssertEqual(taken, Exchange.Taken(stored: 0, left: 2))
        XCTAssertEqual(line.routes, [.list])
        let (acks, muted) = await (mail.acks, mail.groups.muted)
        XCTAssertEqual(acks, [])
        XCTAssertEqual(muted, [])
    }

    /// A reaction to something in the group is all that they send.
    func testAMemberWhomThisPhoneAskedToBeAFriendIsTaken() async throws {
        let all = try await phones(), (b, c) = (all[1], all[2]), roster = try await club(all), now = clock
        let mine = try await post(.text("From B"), from: b, to: roster)
        for phone in [c, b] { try await phone.sync() }
        try await Pairing(vault: b.vault, relay: b.relay).setUsername("Blake")
        try await b.vault.transaction { state in
            state.adopt(Username(name: "Casey", at: now), from: c.id, now: now)
            try state.offerFriendship(to: c.id, in: roster.id, now: now)
        }
        try await b.sync()
        try await react(c, "👍", to: mine)
        let line = line(), taken = try await push(b, over: line), state = try await b.state()
        XCTAssertEqual(taken, Exchange.Taken(stored: 1, left: 0))
        XCTAssertEqual(line.routes, [.list, .groupList, .fetch, .ack])
        XCTAssertEqual(state.reactionChats, [c.id: ConversationID.group(roster.id).rowKey()])
    }

    /// Whoever asks this phone is a stranger until someone has looked at the request. Whom it asked isn't.
    func testAnAnswerToAFriendRequestIsTakenAndARequestIsLeft() async throws {
        let all = try await phones(), (issuer, requester) = (all[1], all[2]), now = clock
        let owner = Pairing(vault: issuer.vault, relay: issuer.relay), guest = Pairing(vault: requester.vault, relay: requester.relay)
        let link = try await owner.issueLink(now: now)
        try await guest.request(guest.previewLink(link, now: now), name: "River")
        try await requester.sync()
        var line = line(), taken = try await push(issuer, over: line)
        XCTAssertEqual(taken, Exchange.Taken(stored: 0, left: 1))
        XCTAssertEqual(line.routes, [.list])
        try await issuer.sync()
        let review = try await issuer.state().pendingFriendRequests?.values.first?.reviewID
        try await owner.decide(XCTUnwrap(review), approve: true)
        try await issuer.sync()

        line = self.line()
        taken = try await push(requester, over: line)
        XCTAssertEqual(taken, Exchange.Taken(stored: 1, left: 0))
        XCTAssertEqual(line.routes, [.list, .fetch, .ack])
        let state = try await requester.state()
        XCTAssertEqual(state.contacts[issuer.id]?.connectedByLink, true)
        XCTAssertEqual(state.friendOutbox.count, 1, "The app confirms it")
        XCTAssertEqual(state.unsentRecipients, [issuer.id])
    }

    func testSomeoneRemovedIsLeftForTheApp() async throws {
        let (a, b, _) = try await friends()
        try await Pairing(vault: b.vault, relay: b.relay).removeFriend(a.card)
        try await text("Hello?", from: a, to: b)
        try await snap(photo(), from: a, to: b)
        let line = line(), taken = try await push(b, over: line)
        XCTAssertEqual(taken, Exchange.Taken(stored: 0, left: 2))
        XCTAssertEqual(line.routes, [.list])
    }

    func testWhatWasSkippedBeforeTheGroupsWereKnownGetsAnotherLook() async throws {
        let all = try await phones(), (a, b) = (all[0], all[1]), roster = try await club(all)
        let direct = try await text("Direct", from: b, to: a), posted = try await post(.text("Club"), from: b, to: roster)
        let first = Flag()
        let line = line { $0.route == .fetch && first.take() ? (404, Data()) : nil }
        let taken = try await push(a, over: line)
        XCTAssertEqual(taken, Exchange.Taken(stored: 2, left: 0))
        for reference in [direct, posted] {
            let received = try await item(a, reference)
            XCTAssertNotNil(received)
        }
    }

    func testWhatALaterConfirmationAllowsGetsAnotherLook() async throws {
        let (a, b, _) = try await friends()
        // As if A had only now compared numbers.
        try await b.vault.transaction { $0.contacts[a.id]?.remoteVerified = false }
        let hello = try await text("Hello", from: a, to: b), snap = try await snap(photo(), from: a, to: b)
        try await Pairing(vault: a.vault, relay: a.relay).resend(b.card)
        try await a.sync()
        let line = line(), taken = try await push(b, over: line)
        XCTAssertEqual(taken, Exchange.Taken(stored: 3, left: 0))
        XCTAssertEqual(line.count(.fetch), 5)
        XCTAssertEqual(line.routes.suffix(2), [.groupList, .send], "Not for the other look")
        for reference in [hello, snap] {
            let received = try await item(b, reference)
            XCTAssertNotNil(received)
        }
    }

    // MARK: What can't be opened

    /// A sync reports such a packet once and then never looks at it again. A pass has nobody to report it to.
    func testAPacketThatCannotBeOpenedIsReportedByTheApp() async throws {
        let (a, b, _) = try await friends()
        try await deliver(Packet(kind: 2, bytes: Data([1])), from: a, to: b)
        let hello = try await text("Hello", from: a, to: b)
        for stored in [1, 0] {
            let line = line(), taken = try await push(b, over: line)
            XCTAssertEqual(taken, Exchange.Taken(stored: stored, left: 1))
            XCTAssertEqual(line.count(.send), 0, "The app may still open it, for all that a pass knows")
        }
        let rejections = try await b.state().videoRejections
        XCTAssertTrue(rejections.isEmpty)
        var result = try await b.exchange.syncAll(now: Date())
        XCTAssertTrue(result.failure is UnreadablePacket)
        result = try await b.exchange.syncAll(now: Date())
        XCTAssertNil(result.failure)
        try await a.sync()
        var shown = try await stage(a, hello)
        XCTAssertEqual(shown, .delivered)

        // Now that it is settled, it holds nothing up.
        let next = try await text("Next", from: a, to: b)
        let taken = try await push(b)
        XCTAssertEqual(taken, Exchange.Taken(stored: 1, left: 1))
        try await a.sync()
        shown = try await stage(a, next)
        XCTAssertEqual(shown, .delivered)
    }

    func testAPassRemembersNothingOfAVideoThatItCannotOpen() async throws {
        let all = try await watchers(), b = all[1]
        try await film(from: all[0], to: .direct(b.id))
        let line = Line({ [videos] in try await videos.respond($0) }) { [videos] request in
            guard request.route == .fetch else { return nil }
            let (status, reply) = try await videos.respond(request.http)
            var envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: reply) as? [String: Any])
            envelope["kind"] = 2
            envelope["packet"] = Data([1]).base64EncodedString()
            return (status, try JSONSerialization.data(withJSONObject: envelope))
        }
        let before = try await b.state(), taken = try await push(b, over: line), after = try await b.state()
        XCTAssertEqual(taken, Exchange.Taken(stored: 0, left: 1))
        XCTAssertEqual(line.routes, [.list, .fetch])
        XCTAssertTrue(before == after)
    }

    /// Signal opens a packet once. The app and a pass can both have the same one in hand.
    func testTheSecondCopyIsOnlyAcknowledged() async throws {
        let all = try await phones(), (a, b) = (all[0], all[1]), roster = try await club(all)
        let second = try Vault(location: .namespace(a.namespace), recovers: false)
        for isPhoto in [true, false] {
            for isPass in [true, false] {
                let name = "\(isPhoto ? "A photo" : "A group's text"), held by \(isPass ? "a pass" : "the app")"
                let sent = try await isPhoto ? snap(photo(), from: b, to: a) : post(.text(name), from: b, to: roster)
                let other = try exchange(second, a, over: line()), groupsAreKnown = Flag()
                let holder = try exchange(a.vault, a, over: line { [mail] request in
                    if request.route == .groupList { groupsAreKnown.raise() }
                    guard request.route == (isPhoto && isPass ? .fetchContent : .fetch), isPhoto || groupsAreKnown.isUp else { return nil }
                    let reply = try await mail.respond(request.http)
                    if isPass { _ = try await other.syncAll(now: Date()) }
                    else { _ = try await other.receiveOnPush(now: Date(), deadline: .now + .seconds(60)) { false } }
                    return reply
                })
                if isPass {
                    let taken = try await holder.receiveOnPush(now: Date(), deadline: .now + .seconds(60)) { false }
                    XCTAssertEqual(taken.left, 0, name)
                } else {
                    let result = try await holder.syncAll(now: Date())
                    XCTAssertNil(result.failure, name)
                }
                let state = try await a.state()
                XCTAssertEqual(state.history.values.count { $0.reference == sent }, 1, name)
                XCTAssertTrue(state.videoRejections.isEmpty, name)
                XCTAssertEqual(try files(of: a), databaseFiles.union(state.attachmentIDs.map(\.uuidString)), name)
                try await b.sync()
            }
        }
        let photos = try await a.state().inbox.count
        XCTAssertEqual(photos, 2)
    }

    // MARK: What this phone has to say

    func testNothingElseOfThisPhoneIsSent() async throws {
        let all = try await phones(), (a, b, c) = (all[0], all[1], all[2])
        try await text("Before", from: a, to: b)
        try await b.sync()
        let before = try await text("Hi", from: b, to: a)
        for phone in [a, b] { try await phone.sync() }
        let queued = try await a.exchange.sendText("For C", to: c.id, expectedPolicy: .initial)
        let found = try await item(a, before), id = try XCTUnwrap(found?.id), now = clock
        try await a.vault.transaction { try $0.react("👍", to: id, now: now) }
        let hello = try await text("Hello", from: b, to: a), line = line()
        _ = try await push(a, over: line)
        XCTAssertEqual(line.routes, [.list, .fetch, .ack, .groupList, .send])
        XCTAssertNotEqual(line.requests.last?.delivery, queued)
        let state = try await a.state()
        XCTAssertEqual(state.contacts[c.id]?.outbox.map(\.deliveryID), [queued])
        XCTAssertEqual(state.pendingEvents?.values.map(\.packet), [nil])
        try await b.sync()
        let shown = try await stage(b, hello)
        XCTAssertEqual(shown, .delivered)
    }

    /// Each receipt begins another turn of the conversation, and Signal keeps the keys of only five. The app tries to
    /// send first what is still to go, and a pass doesn't. So it has to leave alone whoever that is for.
    func testNoReceiptOvertakesATextThatWaits() async throws {
        let (a, b, _) = try await friends()
        let queued = try await b.exchange.sendText("Queued", to: a.id, expectedPolicy: .initial)
        try await sync(b, losing: .send)
        var sent: [ItemReference] = []
        for index in 1...8 {
            sent.append(try await text("\(index)", from: a, to: b))
            let line = line(), taken = try await push(b, over: line)
            XCTAssertEqual(taken, Exchange.Taken(stored: 1, left: 0))
            XCTAssertEqual(line.count(.send), 0, "Text \(index)")
            try await a.sync()
        }
        for phone in [b, a] { try await phone.sync() }
        let late = try await item(a, ItemReference(author: b.id, message: queued))
        XCTAssertNotNil(late, "Signal can't open it any more")
        for reference in sent {
            let shown = try await stage(a, reference)
            XCTAssertEqual(shown, .delivered)
        }
    }

    func testNoReceiptOvertakesAnythingThatWaitsSealed() async throws {
        let all = try await phones(), (a, b) = (all[0], all[1]), roster = try await club(all)
        let before = try await text("Before", from: b, to: a), snap = try await snap(photo(), from: b, to: a)
        for phone in [a, b] { try await phone.sync() }
        let lost = line { request in
            if request.route == .groupChange { throw URLError(.networkConnectionLost) }
            return nil
        }
        let offline = GroupService(vault: a.vault, relay: try Relay(base: a.relay.base) { try await lost.respond($0) })
        let cases: [(String, () async throws -> Void)] = [
            ("a reaction", { [self] in
                let found = try await item(a, before), id = try XCTUnwrap(found?.id), now = clock
                try await a.vault.transaction { try $0.react("👍", to: id, now: now) }
                try await sync(a, losing: .send)
            }),
            ("an open receipt", { [self] in
                let found = try await item(a, snap), id = try XCTUnwrap(found?.id)
                try await a.vault.transaction { state in
                    state.markSeen(id, at: Date())
                    state.noteSnapDisplayed(id, at: Date())
                }
                try await sync(a, losing: .send)
            }),
            ("a group's text", { _ = try await a.exchange.sendGroup(.text("Club"), expected: roster) }),
            ("a new group", {
                do {
                    _ = try await offline.create(title: "Later", peers: [b.id, all[2].id])
                    XCTFail("Reached the relay")
                } catch is URLError {}
            })
        ]
        for (name, seal) in cases {
            try await seal()
            let hello = try await text(name, from: b, to: a), line = line(), taken = try await push(a, over: line)
            XCTAssertEqual(taken, Exchange.Taken(stored: 1, left: 0), name)
            XCTAssertEqual(line.routes, [.list, .fetch, .ack], name)
            for phone in [a, b, a] { try await phone.sync() }
            let shown = try await stage(b, hello)
            XCTAssertEqual(shown, .delivered, name)
        }
    }

    func testAConfirmationForAMemberWaitsSealed() async throws {
        let club = try await phones(), (b, c) = (club[1], club[2])
        let id = try await club[0].service.create(title: "Club", peers: [b.id, c.id])
        for phone in [b, c] { try await phone.service.refresh() }
        var people = try await b.state().unsentRecipients
        XCTAssertEqual(people, [])
        try await b.verify(c, in: id)
        people = try await b.state().unsentRecipients
        XCTAssertEqual(people, [c.id])
        try await b.sync()
        people = try await b.state().unsentRecipients
        XCTAssertEqual(people, [])
    }

    /// The same the other way round. What a pass leaves is still sealed, and its sender goes on writing.
    func testNoReceiptMakesWhatIsLeftImpossibleToOpen() async throws {
        let all = try await phones(), (a, b) = (all[0], all[1]), roster = try await club(all)
        let left = try await post(.photo(photo(), seconds: nil, retention: .replay), from: b, to: roster)
        var sent: [ItemReference] = []
        for index in 1...8 {
            sent.append(try await post(.text("\(index)"), from: b, to: roster))
            let line = line(), taken = try await push(a, over: line)
            XCTAssertEqual(taken, Exchange.Taken(stored: 1, left: 1))
            XCTAssertEqual(line.count(.send), 0, "Text \(index)")
            try await b.sync()
        }
        for phone in [a, b] { try await phone.sync() }
        let received = try await item(a, left)
        XCTAssertNotNil(received, "Signal can't open it any more")
        for reference in sent + [left] {
            let shown = try await stage(b, reference)
            XCTAssertEqual(shown, .delivered)
        }
    }

    /// The relay keeps the packet that tells of a new group, or of its new timer, with the group. No list of the inbox
    /// shows it, and nobody has to write there.
    func testNoReceiptMakesANewGroupImpossibleToOpen() async throws {
        let all = try await phones(), (a, b) = (all[0], all[1])
        try await text("Before", from: a, to: b)
        for phone in [b, a] { try await phone.sync() }
        let id = try await a.service.create(title: "Club", peers: [b.id, all[2].id])
        let sent = try await write(8, from: a, to: b)
        let result = try await b.exchange.syncAll(now: Date()), group = try await b.state().groups[id]
        XCTAssertNil(result.failure)
        XCTAssertEqual(group?.active, true, "Signal can't open it any more")
        try await a.sync()
        for reference in sent {
            let shown = try await stage(a, reference)
            XCTAssertEqual(shown, .delivered)
        }
    }

    func testNoReceiptMakesAGroupsNewTimerImpossibleToOpen() async throws {
        let all = try await phones(), (a, b) = (all[0], all[1]), roster = try await club(all)
        _ = try await a.exchange.sendGroup(.timer(.oneDay), expected: roster)
        try await a.sync()
        try await write(8, from: a, to: b)
        let result = try await b.exchange.syncAll(now: Date()), group = try await b.state().groups[roster.id]
        XCTAssertNil(result.failure)
        XCTAssertNil(group?.pendingPolicy, "Signal can't open it any more")
        // Both can write under the new timer.
        let theirs = try await post(.text("Theirs"), from: a, to: a.state().audience(for: roster.id))
        try await b.sync()
        let received = try await item(b, theirs)
        XCTAssertNotNil(received)
        let mine = try await post(.text("Mine"), from: b, to: b.state().audience(for: roster.id))
        try await a.sync()
        let answer = try await item(a, mine)
        XCTAssertNotNil(answer)
    }

    /// Each is taken by a pass before the next is written.
    @discardableResult
    private func write(_ count: Int, from sender: GroupPhone, to recipient: GroupPhone) async throws -> [ItemReference] {
        var sent: [ItemReference] = []
        for index in 1...count {
            sent.append(try await text("\(index)", from: sender, to: recipient))
            let taken = try await push(recipient)
            XCTAssertEqual(taken, Exchange.Taken(stored: 1, left: 0))
            try await sender.sync()
        }
        return sent
    }

    func testNobodyIsToldBeforeTheGroupsAreRead() async throws {
        let all = try await phones(), (a, b) = (all[0], all[1])
        try await text("Before", from: a, to: b)
        for phone in [b, a] { try await phone.sync() }
        let id = try await a.service.create(title: "Club", peers: [b.id, all[2].id])
        var sent: [ItemReference] = []
        // None of them, and then only this one.
        for route in [Route.groupList, .groupRead] {
            sent.append(try await text(route.rawValue, from: a, to: b))
            let line = line { $0.route == route ? (503, Data()) : nil }, taken = try await push(b, over: line)
            XCTAssertEqual(taken, Exchange.Taken(stored: 1, left: 0), route.rawValue)
            XCTAssertEqual(line.count(route), 1, "Once in a pass")
            XCTAssertEqual(line.count(.send), 0, route.rawValue)
        }
        let line = line()
        _ = try await push(b, over: line)
        XCTAssertEqual(line.routes, [.list, .groupList, .groupRead, .send])
        let group = try await b.state().groups[id]
        XCTAssertEqual(group?.active, true)
        try await a.sync()
        for reference in sent {
            let shown = try await stage(a, reference)
            XCTAssertEqual(shown, .delivered)
        }
    }

    /// Whoever sent something that wasn't listed can't be known.
    func testNobodyIsToldBeforeTheWholeInboxIsListed() async throws {
        let (a, b, _) = try await friends()
        let one = try await text("One", from: a, to: b), two = try await text("Two", from: a, to: b)
        await mail.fail("nextPage")
        var line = line(), taken = try await push(b, over: line)
        XCTAssertEqual(taken, Exchange.Taken(stored: 1, left: 0))
        XCTAssertEqual(line.routes, [.list, .fetch, .ack, .list])
        line = self.line()
        taken = try await push(b, over: line)
        XCTAssertEqual(taken, Exchange.Taken(stored: 1, left: 0))
        XCTAssertEqual(line.routes, [.list, .fetch, .ack, .groupList, .send])
        try await a.sync()
        for reference in [one, two] {
            let shown = try await stage(a, reference)
            XCTAssertEqual(shown, .delivered)
        }
    }

    /// The look at the groups costs a request, so a pass with nobody to tell does without.
    func testAPassWithNobodyToTellAsksForNoGroups() async throws {
        let (a, b, _) = try await friends()
        let mine = try await text("Mine", from: b, to: a)
        for phone in [a, b] { try await phone.sync() }
        var line = line()
        _ = try await push(b, over: line)
        XCTAssertEqual(line.routes, [.list], "Nothing came")
        let hello = try await text("Hello", from: a, to: b)
        try await b.sync()
        try await see(hello, on: b)
        try await react(a, "👍", to: mine)
        line = self.line()
        _ = try await push(b, over: line)
        XCTAssertEqual(line.routes, [.list, .fetch, .ack], "A reaction, while a read mark waits for the app")
        _ = try await b.exchange.sendText("Queued", to: a.id, expectedPolicy: .initial)
        try await text("Hello again", from: a, to: b)
        line = self.line()
        _ = try await push(b, over: line)
        XCTAssertEqual(line.routes, [.list, .fetch, .ack], "They can't be told now")
    }

    /// Also one that the app didn't get to. The rest of what the sender has to hear waits for the app.
    func testEveryDeliveredGoesAndNothingElse() async throws {
        let (a, b, before) = try await friends()
        try await see(before, on: b)
        let found = try await item(b, before), id = try XCTUnwrap(found?.id), now = clock
        try await b.vault.transaction { $0.noteDelivered(id, now: now) }
        try await Pairing(vault: b.vault, relay: b.relay).setUsername("River")
        let hello = try await text("Hello", from: a, to: b)
        _ = try await push(b)
        let after = try await b.state().pendingMarks
        XCTAssertEqual(after?.values.map(\.tellsName), [true])
        XCTAssertEqual(after?.values.first?.waiting.map(\.stage), [.seen])
        XCTAssertNil(after?.values.first?.sending)
        try await a.sync()
        var stages = try await [stage(a, before), stage(a, hello)], name = try await a.state().usernames?[b.id]?.name
        XCTAssertEqual(stages, [.delivered, .delivered])
        XCTAssertNil(name)
        for phone in [b, a] { try await phone.sync() }
        stages = try await [stage(a, before), stage(a, hello)]
        name = try await a.state().usernames?[b.id]?.name
        XCTAssertEqual(stages, [.read, .delivered])
        XCTAssertEqual(name, "River")
    }

    /// The first pass got as far as sealing it. The relay may have it, so it goes again as it is, and first.
    func testADeliveredThatWasLostGoesWithTheNextPass() async throws {
        let (a, b, before) = try await friends()
        try await see(before, on: b)
        let one = try await text("One", from: a, to: b)
        _ = try await push(b, over: line { request in
            if request.route == .send { throw URLError(.networkConnectionLost) }
            return nil
        })
        let sealed = try await b.state().pendingMarks?.values.first?.sending
        XCTAssertEqual(sealed?.marks.map(\.item), [one])
        let two = try await text("Two", from: a, to: b), line = line()
        _ = try await push(b, over: line)
        XCTAssertEqual(line.routes, [.list, .fetch, .ack, .groupList, .send, .send])
        XCTAssertEqual(line.requests.first { $0.route == .send }?.delivery, sealed?.id)
        let pending = try await b.state().pendingMarks?.values.first
        XCTAssertEqual(pending?.waiting.map(\.stage), [.seen])
        XCTAssertNil(pending?.sending)
        try await a.sync()
        let stages = try await [stage(a, before), stage(a, one), stage(a, two)]
        XCTAssertEqual(stages, [.delivered, .delivered, .delivered])
    }

    /// The rule about what is sealed holds for what goes again, too.
    func testALostDeliveredDoesNotOvertakeATextQueuedSince() async throws {
        let (a, b, _) = try await friends()
        let one = try await text("One", from: a, to: b)
        _ = try await push(b, over: line { request in
            if request.route == .send { throw URLError(.networkConnectionLost) }
            return nil
        })
        let sealed = try await b.state().pendingMarks?.values.first?.sending
        XCTAssertEqual(sealed?.marks.map(\.item), [one])
        let queued = try await b.exchange.sendText("Queued", to: a.id, expectedPolicy: .initial)
        let two = try await text("Two", from: a, to: b), line = line()
        _ = try await push(b, over: line)
        XCTAssertEqual(line.routes, [.list, .fetch, .ack])
        let pending = try await b.state().pendingMarks?.values.first
        XCTAssertEqual(pending?.sending, sealed)
        XCTAssertEqual(pending?.waiting.map(\.item), [two])
        for phone in [b, a] { try await phone.sync() }
        let late = try await item(a, ItemReference(author: b.id, message: queued))
        XCTAssertNotNil(late)
        let stages = try await [stage(a, one), stage(a, two)]
        XCTAssertEqual(stages, [.delivered, .delivered])
    }

    /// Two people have one conversation in Signal, whatever they share in Mirage.
    func testADeliveredFromAnotherChatGoesFirst() async throws {
        let all = try await phones(), (a, b) = (all[0], all[1]), roster = try await club(all)
        let one = try await post(.text("One"), from: b, to: roster)
        _ = try await push(a, over: line { request in
            if request.route == .send { throw URLError(.networkConnectionLost) }
            return nil
        })
        let sealed = try await a.state().pendingMarks?.values.first?.sending
        XCTAssertEqual(sealed?.marks.map(\.item), [one])
        let direct = try await text("Direct", from: b, to: a), line = line()
        _ = try await push(a, over: line)
        XCTAssertEqual(line.routes, [.list, .fetch, .ack, .groupList, .send, .send])
        XCTAssertEqual(line.requests.first { $0.route == .send }?.delivery, sealed?.id)
        try await b.sync()
        for reference in [one, direct] {
            let shown = try await stage(b, reference)
            XCTAssertEqual(shown, .delivered)
        }
    }

    func testADeliveredThatWasRefusedGoesOnceItsWaitIsOver() async throws {
        let (a, b, _) = try await friends()
        let one = try await text("One", from: a, to: b), two = try await text("Two", from: a, to: b)
        // Their inbox is full.
        _ = try await push(b, over: line { $0.route == .send ? (429, Data()) : nil })
        var line = line()
        _ = try await push(b, over: line)
        XCTAssertEqual(line.routes, [.list])
        line = self.line()
        _ = try await push(b, over: line, at: Date() + 120)
        XCTAssertEqual(line.routes, [.list, .groupList, .send])
        try await a.sync()
        let stages = try await [stage(a, one), stage(a, two)]
        XCTAssertEqual(stages, [.delivered, .delivered])
    }

    /// The app may have got as far as sealing more than that together, and only it sends such a packet.
    func testASealedPacketWaitsForTheApp() async throws {
        let (a, b, before) = try await friends()
        try await see(before, on: b)
        try await sync(b, losing: .send)
        let sealed = try await b.state().pendingMarks?.values.first?.sending
        XCTAssertEqual(sealed?.marks.map(\.stage), [.seen])
        let hello = try await text("Hello", from: a, to: b), line = line()
        _ = try await push(b, over: line)
        XCTAssertEqual(line.routes, [.list, .fetch, .ack])
        let pending = try await b.state().pendingMarks?.values.first
        XCTAssertEqual(pending?.sending, sealed)
        XCTAssertEqual(pending?.waiting.map(\.item), [hello])
        for phone in [b, a] { try await phone.sync() }
        let stages = try await [stage(a, before), stage(a, hello)]
        XCTAssertEqual(stages, [.read, .delivered])
    }

    func testAGroupsNewIconWaitsForTheApp() async throws {
        let all = try await phones(), (a, b) = (all[0], all[1]), roster = try await club(all), now = clock
        let icon = GroupEmoji(emoji: "🎲", at: now)
        try await a.vault.transaction { $0.tell(b.id, in: .group(roster.id)) { $0.icon = icon } }
        let posted = try await post(.text("Club"), from: b, to: roster)
        _ = try await push(a)
        let pending = try await a.state().pendingMarks
        XCTAssertEqual(pending?.values.map(\.icon), [icon])
        XCTAssertEqual(pending?.values.map(\.waiting), [[]])
        try await b.sync()
        let shown = try await stage(b, posted)
        XCTAssertEqual(shown, .delivered)
    }

    // MARK: Time

    func testNothingBeginsAfterTheEnd() async throws {
        let (a, b, _) = try await friends()
        try await text("Hello", from: a, to: b)
        let before = try await b.state()
        for (time, stopped) in [(Duration.seconds(-1), false), (.seconds(60), true)] {
            let line = line(), taken = try await push(b, over: line, for: time) { stopped }
            XCTAssertEqual(taken, Exchange.Taken())
            XCTAssertEqual(line.routes, [])
        }
        let after = try await b.state()
        XCTAssertTrue(after == before)
    }

    func testAPassEndsWithTheTextInHand() async throws {
        let (a, b, _) = try await friends()
        let one = try await text("One", from: a, to: b), two = try await text("Two", from: a, to: b)
        let stopped = Flag(), asked = Flag()
        let line = line { request in
            if request.route == .fetch {
                stopped.raise()
                // Longer than it takes to notice.
                try await Task.sleep(for: .milliseconds(500))
            }
            return nil
        }
        // Once is enough.
        let taken = try await push(b, over: line) { stopped.isUp && asked.take() }
        XCTAssertEqual(taken, Exchange.Taken(stored: 1, left: 1))
        XCTAssertEqual(line.routes, [.list, .fetch, .ack])
        var received = try await [item(b, one), item(b, two)]
        XCTAssertNotNil(received[0])
        XCTAssertNil(received[1])
        // The app goes on from there.
        for phone in [b, a] { try await phone.sync() }
        received = try await [item(b, one), item(b, two)]
        XCTAssertEqual(received.compactMap { $0 }.count, 2)
        for reference in [one, two] {
            let shown = try await stage(a, reference)
            XCTAssertEqual(shown, .delivered)
        }
    }

    /// iOS gives the extension no more time than it has, so nothing in hand may hold it up for long.
    func testATextInHandHasFiveSeconds() async throws {
        let (a, b, _) = try await friends()
        try await text("Hello", from: a, to: b)
        let start = ContinuousClock.now
        let taken = try await push(b, over: line { request in
            if request.route == .fetch { try await Task.sleep(for: .seconds(60)) }
            return nil
        }, for: .milliseconds(500))
        let time = ContinuousClock.now - start
        XCTAssertEqual(taken, Exchange.Taken(stored: 0, left: 1))
        XCTAssertGreaterThan(time, .seconds(5))
        XCTAssertLessThan(time, .seconds(8))
    }

    /// A picture can take minutes. Its packet stays unopened, so nothing is lost by ending at once.
    func testAPictureInHandEndsAtOnce() async throws {
        let (a, b, _) = try await friends()
        let one = try await text("One", from: a, to: b)
        try await snap(photo(), from: a, to: b)
        try await text("Two", from: a, to: b)
        for isStopped in [false, true] {
            let asked = Flag(), start = ContinuousClock.now
            let line = line { request in
                if request.route == .fetchContent {
                    asked.raise()
                    try await Task.sleep(for: .seconds(60))
                }
                return nil
            }
            let taken = try await push(b, over: line, for: isStopped ? .seconds(60) : .seconds(3)) { isStopped && asked.isUp }
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(6))
            // The text before it was taken the first time.
            XCTAssertEqual(taken, Exchange.Taken(stored: isStopped ? 0 : 1, left: 2))
            XCTAssertEqual(line.routes, isStopped ? [.list, .fetch, .fetchContent] : [.list, .fetch, .ack, .fetch, .fetchContent])
            XCTAssertEqual(try files(of: b), databaseFiles)
        }
        let received = try await item(b, one)
        XCTAssertNotNil(received)
        try await b.sync()
        let state = try await b.state()
        XCTAssertEqual(state.inbox.count, 1)
        XCTAssertEqual(state.history.count, 4)
    }

    /// iOS suspends the extension as soon as it is done, and ends a process that it suspends while that writes here.
    func testNothingIsWrittenOnceThePassHasReturned() async throws {
        let (a, b, _) = try await friends()
        try await text("Hello", from: a, to: b)
        try await snap(photo(), from: a, to: b)
        let folder = StoreLocation.namespace(b.namespace).directory
        func traces() throws -> [[String]] {
            try ["store.sqlite", "store.sqlite-wal"].map { name in
                let file = try FileManager.default.attributesOfItem(atPath: folder.appending(path: name).path)
                return ["\(name)", "\(file[.size] ?? "")", "\((file[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"]
            }
        }
        for isStopped in [true, false] {
            let asked = Flag()
            let line = line { request in
                if request.route == .fetchContent, isStopped {
                    asked.raise()
                    try await Task.sleep(for: .seconds(60))
                }
                return nil
            }
            _ = try await push(b, over: line) { asked.isUp }
            let (end, requests) = (try traces(), line.routes)
            try await Task.sleep(for: .seconds(2))
            XCTAssertEqual(try traces(), end)
            XCTAssertEqual(line.routes, requests)
        }
        let state = try await b.state()
        XCTAssertEqual(state.inbox.count, 1)
    }

    /// The app may want to write at any time. It waits five seconds at the most.
    func testTheStoreIsFreeWhileTheRelayIsAsked() async throws {
        let (a, b, _) = try await friends()
        try await text("Hello", from: a, to: b)
        try await snap(photo(), from: a, to: b)
        let app = try Vault(location: .namespace(b.namespace), recovers: false)
        let line = line { request in
            try await app.transaction { $0.friendRequestName = request.route.rawValue }
            return nil
        }
        let taken = try await push(b, over: line), state = try await b.state()
        XCTAssertEqual(taken, Exchange.Taken(stored: 2, left: 0))
        XCTAssertEqual(state.friendRequestName, Route.send.rawValue)
        XCTAssertEqual(state.inbox.count, 1)
    }

    func testAPassWithoutAListFails() async throws {
        let (a, b, _) = try await friends()
        try await text("Hello", from: a, to: b)
        do {
            _ = try await push(b, over: line { _ in throw URLError(.notConnectedToInternet) })
            XCTFail("Nobody knows what waits there")
        } catch is URLError {}
    }
}

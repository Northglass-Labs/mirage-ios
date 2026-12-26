import Network
import SignalKit
import Synchronization
import UIKit
import XCTest
@testable import Mirage

private actor Mailbox {
    private var bundles = RelayBundles()
    var messages: [[String: Any]] = []
    var uploads: [Data] = []
    var acks = 0
    var fetched: [String] = []
    var faults: Set<String> = []
    var substitute: Data?
    var malformed = false
    var paginate = false
    var newestOnly = false
    /// What the relay answers when something is sent to this person.
    private var refusals: [String: Int] = [:]
    func refuse(_ peer: UUID, with status: Int?) { refusals[peer.relayID] = status }
    /// Everything that was posted for this person, whatever came of it.
    func attempts(for peer: UUID) throws -> Int {
        try uploads.map { try JSONDecoder().decode(Envelope.self, from: $0) }.count { $0.recipient == peer.relayID }
    }
    func showNewestOnly(_ value: Bool) { newestOnly = value }
    func changeNewest(id: UUID, expiry: Int64) {
        guard !messages.isEmpty else { return XCTFail("Expected a pending delivery") }
        messages[0]["deliveryID"] = id.uuidString.lowercased()
        messages[0]["expiresAt"] = expiry
    }
    func replaceSender(of recipient: UUID, from sender: UUID) throws {
        let target = try XCTUnwrap(bundles.next(of: recipient))
        let replacement = SignalEngine(id: sender, records: .init(), pins: [recipient: target.identityKey])
        _ = try replacement.bootstrap()
        try replacement.establish(target)
        let packet = try replacement.seal(Data([1]), to: recipient)
        messages[0]["packet"] = packet.bytes.base64EncodedString()
        messages[0]["kind"] = packet.kind
        paginate = true
    }

    func corruptNewest() { malformed = true }

    func fail(_ route: String) { faults.insert(route) }
    func swap(_ data: Data?) { substitute = data }

    func respond(_ request: URLRequest) throws -> (Int, Data) {
        let bytes = try XCTUnwrap(request.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let device = request.value(forHTTPHeaderField: "X-Mirage-Device")
        let id = body["deliveryID"] as? String
        func json(_ value: Any, status: Int = 200) throws -> (Int, Data) {
            (status, try JSONSerialization.data(withJSONObject: value))
        }
        switch request.url?.lastPathComponent {
        case "enroll": return try json(["id": try XCTUnwrap(body["id"])], status: 201)
        case "publish": return (try bundles.publish(bytes, by: try XCTUnwrap(device)), Data())
        case "count": return try json(["count": 18])
        case "group-list": return try json(["capacity": 16, "entries": []])
        case "claim": return try bundles.claim(bytes)
        case "send":
            uploads.append(bytes)
            if let recipient = body["recipient"] as? String, let status = refusals[recipient] { return (status, Data()) }
            if !messages.contains(where: { $0["deliveryID"] as? String == id }) {
                var message = body
                message["sender"] = device
                messages.insert(message, at: 0) // Newest first, including photos before confirmations.
            }
            if faults.remove("send") != nil { throw URLError(.timedOut) }
        case "list":
            let entries = messages.filter { $0["recipient"] as? String == device }.map {
                $0.filter { ["sender", "deliveryID", "expiresAt"].contains($0.key) }
            }
            if paginate { return try json(["entries": entries, "cursor": 1]) }
            if newestOnly { return try json(["entries": Array(entries.prefix(1))]) }
            return try json(["entries": entries])
        case "fetch":
            fetched.append(try XCTUnwrap(id))
            var message = try XCTUnwrap(messages.first { $0["deliveryID"] as? String == id })
            if malformed, id == messages.first?["deliveryID"] as? String {
                message["packet"] = "!"
            }
            if let substitute { message["ciphertext"] = substitute.base64EncodedString() }
            return try json(message)
        case "ack":
            acks += 1
            if faults.remove("ack") != nil { throw URLError(.timedOut) }
            messages.removeAll { $0["deliveryID"] as? String == id }
        default: throw URLError(.badURL)
        }
        return (204, Data())
    }
}

/// Answers over HTTP, for what a closure can't stand in for: the time in the relay's answer.
private final class LocalRelay: Sendable {
    typealias Answer = @Sendable (URLRequest) async throws -> (Int, Data)
    private let listener: NWListener

    init(date: @escaping @Sendable () -> Date, answer: @escaping Answer) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            _ = Task {
                defer { connection.cancel() }
                let (status, data) = try await answer(Self.request(on: connection))
                let format = DateFormatter()
                format.locale = Locale(identifier: "en_US_POSIX")
                format.timeZone = TimeZone(identifier: "GMT")
                format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
                let head = "HTTP/1.1 \(status) Answer\r\nDate: \(format.string(from: date()))\r\n"
                    + (status == 204 ? "" : "Content-Length: \(data.count)\r\n") + "Connection: close\r\n\r\n"
                await withCheckedContinuation { done in
                    connection.send(content: Data(head.utf8) + data, isComplete: true,
                                    completion: .contentProcessed { _ in done.resume() })
                }
            }
        }
    }

    func start() async throws -> Relay {
        let (states, reached) = AsyncStream<NWListener.State>.makeStream()
        listener.stateUpdateHandler = { reached.yield($0) }
        listener.start(queue: .global())
        for await state in states {
            if case .ready = state { break }
            if case .failed(let error) = state { throw error }
        }
        return try Relay(base: XCTUnwrap(URL(string: "http://127.0.0.1:\(XCTUnwrap(listener.port).rawValue)")))
    }

    func stop() { listener.cancel() }

    private static func request(on connection: NWConnection) async throws -> URLRequest {
        var bytes = Data()
        while true {
            bytes += try await withCheckedThrowingContinuation { (next: CheckedContinuation<Data, Error>) in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, _, error in
                    if let data { next.resume(returning: data) }
                    else { next.resume(throwing: error ?? NWError.posix(.ECONNRESET)) }
                }
            }
            guard let end = bytes.range(of: Data("\r\n\r\n".utf8)) else { continue }
            let lines = String(decoding: bytes[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            var request = try URLRequest(url: XCTUnwrap(URL(string: "http://127.0.0.1" + lines[0].split(separator: " ")[1])))
            for line in lines.dropFirst() {
                let field = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                request.setValue(field[1], forHTTPHeaderField: field[0])
            }
            let length = request.value(forHTTPHeaderField: "Content-Length").flatMap { Int($0) } ?? 0
            guard bytes.count - end.upperBound >= length else { continue }
            request.httpBody = Data(bytes[end.upperBound...])
            return request
        }
    }
}

@MainActor
final class ExchangeTests: XCTestCase {
    private let alice = UUID(), bob = UUID(), carol = UUID()
    private let mail = Mailbox()
    private var relay: Relay {
        get throws {
            try Relay(base: URL(string: "https://test.invalid")!) { [mail] in try await mail.respond($0) }
        }
    }

    override func tearDown() async throws {
        for id in [alice, bob, carol] {
            SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: "Mirage.Store",
                           kSecAttrAccount: id.uuidString] as CFDictionary)
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: id.uuidString))
        }
    }

    private func photo() throws -> SealedPhoto {
        try PhotoCodec.prepare(UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4))
            .jpegData(withCompressionQuality: 1) { $0.fill(CGRect(x: 0, y: 0, width: 4, height: 4)) })
    }

    private func pair() async throws -> (UUID, UUID) {
        let a = Pairing(vault: try Vault(namespace: alice), relay: try relay)
        let b = Pairing(vault: try Vault(namespace: bob), relay: try relay)
        let first = try await a.enroll()
        let second = try await b.enroll()
        let number = try await a.fingerprint(for: second).number
        try await a.verify(second, proof: .number(number))
        try await b.verify(first, proof: .number(number))
        return (first.id, second.id)
    }

    private func sync(_ id: UUID, now: Date = Date()) async throws {
        try await Exchange(vault: Vault(namespace: id), relay: relay).sync(now: now)
    }

    private func send(_ id: UUID, to peer: UUID, retention: Retention = .replay) async throws -> UUID {
        let vault = try Vault(namespace: id)
        let policy = try await vault.inspect { state, _ in state.policy(for: peer) }
        return try await Exchange(vault: vault, relay: relay)
            .send(photo(), to: peer, seconds: nil, retention: retention, expectedPolicy: policy)
    }

    func testCrossedVerification() async throws {
        let (a, b) = try await pair()
        do {
            _ = try await send(alice, to: b)
            XCTFail("Local verification alone must not enable send")
        } catch Pairing.Failure.notReady {}
        try await sync(alice)
        try await sync(bob)
        _ = try await send(bob, to: a)
        try await sync(bob)
        try await sync(alice)
        let first = try await Vault(namespace: alice).transaction { $0 }
        let aliceReady = first.contacts[b]?.canSend == true
        let bobReady = try await Vault(namespace: bob).transaction { $0.contacts[a]?.canSend == true }
        XCTAssertTrue(aliceReady && bobReady)
        XCTAssertEqual(first.inbox.count, 1)
    }

    private func ready() async throws -> UUID {
        let (_, b) = try await pair()
        try await sync(alice)
        try await sync(bob)
        try await sync(alice)
        return b
    }

    func testOpenReceiptSurvivesRetryAndOnlyChangesTheDisplayedSnap() async throws {
        let b = try await ready()
        _ = try await send(alice, to: b)
        _ = try await send(alice, to: b, retention: .saved)
        try await sync(alice)
        try await sync(bob)
        try await sync(alice)
        let sender = try Vault(namespace: alice)
        let receiver = try Vault(namespace: bob)
        let before = try await sender.inspect { state, _ in state.history }
        XCTAssertEqual(before.count, 2)
        XCTAssertTrue(before.values.allSatisfy { $0.openedCount == 0 })
        let saved = try await receiver.transaction { state -> UUID in
            let item = try XCTUnwrap(state.history.values.first { $0.temporaryExpiry == nil })
            state.markSeen(item.id, at: Date())
            state.noteSnapDisplayed(item.id, at: Date())
            state.noteSnapDisplayed(item.id, at: Date())
            return try XCTUnwrap(item.openToken)
        }
        let uploads = await mail.uploads.count
        await mail.fail("send")
        try? await sync(bob)
        try await sync(bob)
        let attempts = await mail.uploads.dropFirst(uploads)
        XCTAssertEqual(attempts.count, 2)
        let first = try JSONDecoder().decode(Envelope.self, from: XCTUnwrap(attempts.first))
        let retry = try JSONDecoder().decode(Envelope.self, from: XCTUnwrap(attempts.last))
        XCTAssertEqual(first.packet, retry.packet)
        XCTAssertEqual(first.deliveryID, retry.deliveryID)
        XCTAssertNil(first.attachmentID)
        XCTAssertFalse(attempts.contains { String(decoding: $0, as: UTF8.self).lowercased().contains(saved.relayID) })
        try await sync(alice)
        try await sync(bob)
        let after = try await Vault(namespace: alice).inspect { state, _ in state.history }
        XCTAssertEqual(after.count, before.count)
        for item in after.values {
            XCTAssertEqual(item.openedCount, item.temporaryExpiry == nil ? 1 : 0)
            XCTAssertEqual(item.deadline, before[item.id]?.deadline)
            XCTAssertEqual(item.status, .sent)
        }
        let total = await mail.uploads.count
        XCTAssertEqual(total, uploads + 2)
    }

    // MARK: Deliveries that open and can't be read

    /// Seals anything for someone, as a later build or a broken one might, and sends it like any other delivery.
    private func post(_ content: Data, from sender: UUID, to peer: UUID, delivery: UUID, attachment: UUID? = nil,
                      media: Data? = nil, issuedAt: Int64) async throws {
        let (account, packet) = try await Vault(namespace: sender).transaction { state in
            let account = try state.enrolled(), pin = try XCTUnwrap(state.contacts[peer]?.card.identityKey)
            let engine = SignalEngine(id: account.card.id, records: state.records, pins: [peer: pin])
            let packet = try engine.seal(content, to: peer)
            state.records = try engine.records()
            return (account, ControlPacket(packet))
        }
        let envelope = packet.delivery(to: peer, id: delivery, expiresAt: issuedAt + Snap.lifetimeMilliseconds,
                                       attachment: attachment, bytes: media)
        _ = try await relay.authenticated(account).post(.send, envelope, as: Empty.self)
    }

    private func replacing(_ old: String, with new: String, in content: Data) throws -> Data {
        let text = String(decoding: content, as: UTF8.self), changed = text.replacingOccurrences(of: old, with: new)
        XCTAssertNotEqual(changed, text)
        return Data(changed.utf8)
    }

    /// It was fetched once, nothing failed, and its Signal message is spent.
    private func assertSettled(_ delivery: UUID, from peer: UUID, _ name: String) async throws {
        let envelope = await mail.uploads.compactMap { try? JSONDecoder().decode(Envelope.self, from: $0) }
            .last { $0.deliveryID == delivery.relayID }
        let packet = try XCTUnwrap(envelope.map { Packet(kind: $0.kind, bytes: $0.packet) })
        for attempt in 1...2 {
            do { try await sync(bob) } catch { XCTFail("\(name), sync \(attempt): \(error)") }
            let fetched = await mail.fetched.filter { $0 == delivery.relayID }
            XCTAssertEqual(fetched.count, 1, "\(name), sync \(attempt)")
        }
        let state = try await Vault(namespace: bob).inspect { state, _ in state }
        XCTAssertTrue(state.history.isEmpty && state.attachmentIDs.isEmpty, name)
        let engine = try SignalEngine(id: state.enrolled().card.id, records: state.records,
                                      pins: [peer: XCTUnwrap(state.contacts[peer]?.card.identityKey)])
        XCTAssertThrowsError(try engine.open(packet, from: peer), name) { XCTAssertTrue($0 is UnreadablePacket, name) }
    }

    func testATextThatOpensAndCannotBeReadIsSettledOnce() async throws {
        let b = try await ready()
        let a = try await Vault(namespace: alice).inspect { state, _ in try state.enrolled().card.id }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        func text(body: String = "Hello", version: Int = 1, to recipient: UUID = b, lasting: Int64 = Snap.lifetimeMilliseconds,
                  _ delivery: UUID) throws -> Data {
            try JSONEncoder().encode(ChatPacket(version: version, deliveryID: delivery, senderID: a, recipientID: recipient,
                                                issuedAt: now, expiresAt: now + lasting,
                                                payload: .text(body: body, policy: .initial)))
        }
        let cases: [(String, (UUID) throws -> Data)] = [
            ("no shape", { _ in Data("untyped".utf8) }),
            ("unknown kind", { try self.replacing("\"text\"", with: "\"poll\"", in: text($0)) }),
            ("later version", { try text(version: 2, $0) }),
            ("blank", { try text(body: " \n", $0) }),
            ("for someone else", { try text(to: UUID(), $0) }),
            ("wrong lifetime", { try text(lasting: 1000, $0) }),
            ("broken receipt", { _ in Data("mirage-snap-open-v1\0{}".utf8) })
        ]
        for (name, content) in cases {
            let delivery = UUID()
            try await post(content(delivery), from: alice, to: b, delivery: delivery, issuedAt: now)
            try await assertSettled(delivery, from: a, name)
        }
        _ = try await Exchange(vault: Vault(namespace: alice), relay: relay).sendText("Still here", to: b, expectedPolicy: .initial)
        try await sync(alice)
        try await sync(bob)
        let after = try await Vault(namespace: bob).inspect { state, _ in state }
        XCTAssertEqual(after.history.values.map(\.content), [.text("Still here")])
        // Remembered for as long as the relay lists them.
        XCTAssertEqual(after.videoRejections.count, cases.count)
        var later = after
        _ = later.sweepVideoTransfers(at: now + Snap.lifetimeMilliseconds)
        XCTAssertTrue(later.videoRejections.isEmpty)
    }

    func testAPhotoThatOpensAndCannotBeReadIsSettledOnce() async throws {
        let b = try await ready()
        let a = try await Vault(namespace: alice).inspect { state, _ in try state.enrolled().card.id }
        let now = Int64(Date().timeIntervalSince1970 * 1000), image = try photo()
        func snap(_ delivery: UUID, _ attachment: UUID, group: UUID? = nil) throws -> Data {
            try JSONEncoder().encode(Snap(senderID: a, recipientID: b, issuedAt: now, digest: image.digest, key: image.key,
                                          messageID: delivery, attachmentID: attachment, groupID: group))
        }
        let cases: [(String, (UUID, UUID) throws -> Data)] = [
            ("no shape", { _, _ in Data("untyped".utf8) }),
            ("unknown kind", { try self.replacing("\"replay\"", with: "\"thrice\"", in: snap($0, $1)) }),
            ("for a group", { try snap($0, $1, group: UUID()) })
        ]
        for (name, content) in cases {
            let delivery = UUID(), attachment = UUID()
            try await post(content(delivery, attachment), from: alice, to: b, delivery: delivery, attachment: attachment,
                           media: image.ciphertext, issuedAt: now)
            try await assertSettled(delivery, from: a, name)
        }
        _ = try await send(alice, to: b)
        try await sync(alice)
        try await sync(bob)
        let after = try await Vault(namespace: bob).inspect { state, _ in state }
        XCTAssertEqual(after.inbox.count, 1)
    }

    // They are good. They stay on the relay until this phone's clock is right.
    func testATextAndAPhotoAreTriedAgainWhileTheClockIsSlow() async throws {
        let b = try await ready()
        _ = try await Exchange(vault: Vault(namespace: alice), relay: relay).sendText("Hello", to: b, expectedPolicy: .initial)
        _ = try await send(alice, to: b)
        try await sync(alice)
        for attempt in 1...2 {
            do {
                try await sync(bob, now: Date() - 360)
                XCTFail("Expected another try later")
            } catch ChatPacket.Failure.wrongClock {}
            let fetched = await mail.fetched.suffix(attempt * 2)
            XCTAssertEqual(Set(fetched).count, 2)
            XCTAssertEqual(fetched.count, attempt * 2)
        }
        try await sync(bob)
        let state = try await Vault(namespace: bob).inspect { state, _ in state }
        XCTAssertEqual(state.history.count, 2)
        XCTAssertEqual(state.inbox.count, 1)
    }

    // MARK: Sending again

    /// Alice's other friend, who never syncs here.
    private func thirdFriend() async throws -> UUID {
        let card = try await Pairing(vault: Vault(namespace: carol), relay: relay).enroll()
        let pairing = Pairing(vault: try Vault(namespace: alice), relay: try relay)
        try await pairing.verify(card, proof: .number(pairing.fingerprint(for: card).number))
        try await Vault(namespace: alice).transaction { $0.contacts[card.id]?.remoteVerified = true }
        try await sync(alice)
        return card.id
    }

    func testAFriendWithoutRoomIsTriedLessAndLessWhileOthersAreNot() async throws {
        let b = try await ready(), c = try await thirdFriend()
        let sender = try Exchange(vault: Vault(namespace: alice), relay: relay)
        var tried = [try await mail.attempts(for: b), try await mail.attempts(for: c)]
        /// How many posts one sync makes for each of the two.
        func posts(at date: Date) async throws -> [Int] {
            let result = try await sender.syncAll(now: date)
            XCTAssertNil(result.failure, "Nothing is wrong with the connection")
            let now = [try await mail.attempts(for: b), try await mail.attempts(for: c)]
            defer { tried = now }
            return zip(now, tried).map(-)
        }
        for round in 1...2 {
            await mail.refuse(b, with: 429)
            var date = Date() + Double(round) * 2_000
            let text = try await sender.sendText("Hello", to: b, expectedPolicy: .initial)
            _ = try await sender.sendText("Hello", to: c, expectedPolicy: .initial)
            var made = try await posts(at: date)
            XCTAssertEqual(made, [1, 1])
            _ = try await sender.sendText("One second later", to: c, expectedPolicy: .initial)
            made = try await posts(at: date + 1)
            XCTAssertEqual(made, [0, 1])
            for wait in [2, 4, 8, 16, 32, 64, 128, 256, 300, 300] as [Double] {
                made = try await posts(at: date + wait - 1)
                XCTAssertEqual(made, [0, 0], "\(wait) seconds aren't over")
                date += wait + 1
                made = try await posts(at: date)
                XCTAssertEqual(made, [1, 0], "\(wait) seconds are over")
            }
            var status = try await Vault(namespace: alice).inspect { state, _ in state.statuses[text]?.status }
            XCTAssertEqual(status, .queued)
            // It goes out, and the next refusal starts over.
            await mail.refuse(b, with: nil)
            made = try await posts(at: date + 301)
            XCTAssertEqual(made, [1, 0])
            status = try await Vault(namespace: alice).inspect { state, _ in state.statuses[text]?.status }
            XCTAssertEqual(status, .sent)
        }
    }

    func testAServerErrorWaitsTooAndALostConnectionDoesNot() async throws {
        let b = try await ready(), start = Date()
        let sender = try Exchange(vault: Vault(namespace: alice), relay: relay)
        _ = try await sender.sendText("Hello", to: b, expectedPolicy: .initial)
        let before = try await mail.attempts(for: b)
        await mail.fail("send")
        var result = try await sender.syncAll(now: start)
        XCTAssertNotNil(result.failure, "The connection was lost")
        await mail.refuse(b, with: 503)
        result = try await sender.syncAll(now: start)
        XCTAssertNotNil(result.failure, "It isn't only about this friend")
        var made = try await mail.attempts(for: b) - before
        XCTAssertEqual(made, 2)
        result = try await sender.syncAll(now: start + 1)
        made = try await mail.attempts(for: b) - before
        XCTAssertEqual(made, 2)
        // The clock went back meanwhile. No wait is longer than five minutes.
        await mail.refuse(b, with: nil)
        try await sync(alice, now: start - 3_600)
        made = try await mail.attempts(for: b) - before
        XCTAssertEqual(made, 3)
    }

    func testOnlyALostConnectionShowsAsOffline() async throws {
        let b = try await ready(), lost = Mutex(false)
        let relay = try Relay(base: URL(string: "https://test.invalid")!) { [mail] request in
            if lost.withLock({ $0 }) { throw URLError(.notConnectedToInternet) }
            return try await mail.respond(request)
        }
        let session = Session(vault: try Vault(namespace: alice), relay: relay, camera: Camera())
        session.active = true
        await session.refresh()
        _ = try await session.exchange.sendText("Hello", to: b, expectedPolicy: .initial)
        await mail.refuse(b, with: 429)
        session.sync()
        await session.syncing?.value
        XCTAssertFalse(session.offline)
        lost.withLock { $0 = true }
        session.sync()
        await session.syncing?.value
        XCTAssertTrue(session.offline)
    }

    /// The live connection is up, so nothing else would sync for up to a minute.
    func testARefusedMessageIsDueOnceItsWaitIsOver() async throws {
        let b = try await ready(), start = Date(), clock = Mutex(start)
        let relay = try Relay(base: URL(string: "https://test.invalid")!, transport: { [mail] in try await mail.respond($0) },
                              listener: { _ in AsyncThrowingStream { $0.yield(.alive) } })
        let session = Session(vault: try Vault(namespace: alice), relay: relay, camera: Camera(),
                              wall: { clock.withLock { $0 } })
        session.setActive(true)
        defer { session.leave() }
        // Before the first load there is no account to sync with, and the connection can be up by then.
        for _ in 0..<500 where session.inbox.card == nil || !session.live || session.syncing != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(session.live)
        /// Sets the clock and syncs. Returns how often B was tried so far.
        func sync(at seconds: Double) async throws -> Int {
            clock.withLock { $0 = start + seconds }
            session.sync()
            await session.syncing?.value
            XCTAssertFalse(session.offline)
            return try await mail.attempts(for: b)
        }
        let before = try await sync(at: 0)
        XCTAssertFalse(session.syncsSoon(at: start + 600), "Nothing waits")

        // Refused until it waits five minutes, which leaves room for a slow Mac.
        await mail.refuse(b, with: 429)
        _ = try await session.exchange.sendText("Hello", to: b, expectedPolicy: .initial)
        for round in 1...9 {
            let tries = try await sync(at: Double(round) * 400)
            XCTAssertEqual(tries, before + round)
        }
        XCTAssertFalse(session.syncsSoon(at: start + 3_600 + 299))
        XCTAssertTrue(session.syncsSoon(at: start + 3_600 + 360))
        // A new message, or news from the relay, doesn't move the moment.
        _ = try await session.exchange.sendText("Hello?", to: b, expectedPolicy: .initial)
        var tries = try await sync(at: 3_600 + 200)
        XCTAssertEqual(tries, before + 9)
        XCTAssertFalse(session.syncsSoon(at: start + 3_600 + 299))
        XCTAssertTrue(session.syncsSoon(at: start + 3_600 + 360))

        await mail.refuse(b, with: nil)
        tries = try await sync(at: 3_600 + 360)
        XCTAssertEqual(tries, before + 11)
        XCTAssertFalse(session.syncsSoon(at: start + 7_200), "Everything went out")
    }

    func testAWrongClockIsNamedOnceWhenASendIsRefused() async throws {
        let b = try await ready(), advice = "Check this iPhone’s date and time."
        // How far the relay's clock is from this phone's, in seconds.
        for (offset, expected) in [(360, advice), (-360, advice), (240, nil), (0, nil)] as [(Double, String?)] {
            let local = try LocalRelay(date: { Date() + offset }) { [mail] in try await mail.respond($0) }
            defer { local.stop() }
            let session = Session(vault: try Vault(namespace: alice), relay: try await local.start(), camera: Camera())
            session.active = true
            await session.refresh()
            // A clock that is only seen to be wrong is no reason to interrupt anyone.
            session.sync()
            await session.syncing?.value
            XCTAssertFalse(session.offline, "\(offset)")
            XCTAssertNil(session.alert, "\(offset)")

            await mail.refuse(b, with: 409)
            for alert in [expected, nil] {
                let text = try await session.exchange.sendText("Hello", to: b, expectedPolicy: .initial)
                session.sync()
                await session.syncing?.value
                XCTAssertEqual(session.alert, alert, "\(offset)")
                let status = try await Vault(namespace: alice).inspect { state, _ in state.statuses[text]?.status }
                XCTAssertEqual(status, .failed, "\(offset)")
                session.alert = nil
            }
            await mail.refuse(b, with: nil)
        }
    }

    func testDeletedAndLegacyPhotosNeverSendAnOpenReceipt() async throws {
        let peer = try await ready()
        _ = try await send(alice, to: peer, retention: .saved)
        try await sync(alice)
        try await sync(bob)
        let vault = try Vault(namespace: bob)
        try await vault.transaction { state in
            let saved = try XCTUnwrap(state.inbox.first)
            let now = Date()
            state.markSeen(saved.id, at: now)
            var old = state
            old.history[saved.id]?.openToken = nil
            old.noteSnapDisplayed(saved.id, at: now)
            XCTAssertNil(old.pendingOpens?[saved.id])
            state.noteSnapDisplayed(saved.id, at: now)
            XCTAssertNotNil(state.pendingOpens?[saved.id])
            state.spend(saved)
            XCTAssertNil(state.pendingOpens?[saved.id])
        }
        let uploads = await mail.uploads.count
        try await sync(bob)
        let after = await mail.uploads.count
        XCTAssertEqual(after, uploads)
    }

    func testOpenReceiptIgnoresWrongDeliveriesAndStaleOrUnrelatedMedia() async throws {
        let peer = try await ready()
        _ = try await send(alice, to: peer)
        try await sync(alice)
        var sender = try await Vault(namespace: alice).inspect { state, _ in state }
        let sent = try XCTUnwrap(sender.history.values.first)
        let target = try XCTUnwrap(sent.openTargets?[peer])
        let account = try sender.enrolled().card.id
        let now = sent.issuedAt + 1000
        let expiry = now + Snap.lifetimeMilliseconds
        let notice = SnapOpen(deliveryID: UUID(), expiresAt: expiry, sender: peer, recipient: account,
                              groupID: nil, token: target.token)
        try sender.acceptOpen(notice, from: peer, delivery: UUID(), expiry: expiry, now: now, ready: [])
        try sender.acceptOpen(notice, from: UUID(), delivery: notice.deliveryID, expiry: expiry, now: now, ready: [])
        XCTAssertEqual(sender.history[sent.id]?.openedCount, 0)
        let unrelated = SnapOpen(deliveryID: UUID(), expiresAt: expiry, sender: peer, recipient: account,
                                 groupID: nil, token: UUID())
        try sender.acceptOpen(unrelated, from: peer, delivery: unrelated.deliveryID, expiry: expiry, now: now, ready: [])
        try sender.acceptOpen(notice, from: peer, delivery: notice.deliveryID, expiry: expiry, now: expiry - 500, ready: [])
        // Times that don't belong together are wrong on every clock, and a wrong clock doesn't change that.
        let slow = now - 300_001
        for (author, id, end) in [(peer, UUID(), expiry), (UUID(), notice.deliveryID, expiry),
                                  (peer, notice.deliveryID, expiry + 1), (peer, notice.deliveryID, expiry - 300_001)] {
            for time in [now, slow] {
                XCTAssertNoThrow(try sender.acceptOpen(notice, from: author, delivery: id, expiry: end, now: time, ready: []))
            }
        }
        XCTAssertThrowsError(try sender.acceptOpen(notice, from: peer, delivery: notice.deliveryID, expiry: expiry,
                                                   now: slow, ready: []))
        XCTAssertEqual(sender.history[sent.id]?.openedCount, 0)
        var counted = sender
        try counted.acceptOpen(notice, from: peer, delivery: notice.deliveryID, expiry: expiry, now: slow + 1, ready: [])
        XCTAssertEqual(counted.history[sent.id]?.openedCount, 1)
        sender.history[sent.id] = nil
        try sender.acceptOpen(notice, from: peer, delivery: notice.deliveryID, expiry: expiry, now: now, ready: [])
        XCTAssertTrue(sender.history.isEmpty)
    }

    // Trying it again would show Mirage as offline until it expires, for nothing.
    func testOpenReceiptWithAnInvalidWindowIsDiscarded() async throws {
        let peer = try await ready()
        _ = try await send(alice, to: peer, retention: .saved)
        try await sync(alice)
        try await sync(bob)
        try await Vault(namespace: bob).transaction { state in
            let photo = try XCTUnwrap(state.inbox.first)
            state.markSeen(photo.id, at: Date())
            state.noteSnapDisplayed(photo.id, at: Date())
        }
        try await sync(bob)
        let uploaded = await mail.uploads.last
        let receipt = try JSONDecoder().decode(Envelope.self, from: XCTUnwrap(uploaded))
        let id = try XCTUnwrap(UUID(uuidString: receipt.deliveryID))
        let acks = await mail.acks
        await mail.changeNewest(id: id, expiry: receipt.expiresAt - 300_001)
        try await sync(alice)
        try await sync(alice)
        let after = await mail.acks
        XCTAssertEqual(after, acks + 1, "It is finished with")
        let state = try await Vault(namespace: alice).inspect { state, _ in state }
        XCTAssertEqual(state.history.values.map(\.openedCount), [0])
        // It can claim any lifetime, so only the relay's counts.
        XCTAssertEqual(state.receipts[.delivery(sender: peer, id: id)], receipt.expiresAt - 300_001)
        // The session goes on.
        let me = try state.enrolled().card.id
        _ = try await Exchange(vault: Vault(namespace: bob), relay: relay).sendText("Hello", to: me, expectedPolicy: .initial)
        try await sync(bob)
        try await sync(alice)
        let texts = try await Vault(namespace: alice).inspect { state, _ in state.history.values.map(\.content) }
        XCTAssertTrue(texts.contains(.text("Hello")))
    }

    // The receipt is good. It stays on the relay until this phone's clock is right.
    func testOpenReceiptIsKeptWhileTheClockIsSlowAndCountedOnceItIsRight() async throws {
        let peer = try await ready()
        _ = try await send(alice, to: peer, retention: .saved)
        try await sync(alice)
        try await sync(bob)
        try await Vault(namespace: bob).transaction { state in
            let photo = try XCTUnwrap(state.inbox.first)
            state.markSeen(photo.id, at: Date())
            state.noteSnapDisplayed(photo.id, at: Date())
        }
        try await sync(bob)
        let acks = await mail.acks
        for _ in 0..<2 {
            do {
                try await sync(alice, now: Date() - 360)
                XCTFail("Expected another try later")
            } catch ChatPacket.Failure.wrongClock {}
        }
        let kept = await mail.acks
        XCTAssertEqual(kept, acks)
        let before = try await Vault(namespace: alice).inspect { state, _ in state.history.values.map(\.openedCount) }
        XCTAssertEqual(before, [0])
        // Signal opens a packet once, so this also shows that its session hadn't moved.
        try await sync(alice)
        let finished = await mail.acks
        XCTAssertEqual(finished, acks + 1)
        let after = try await Vault(namespace: alice).inspect { state, _ in state.history.values.map(\.openedCount) }
        XCTAssertEqual(after, [1])
    }

    func testLostResponseDoesNotHoldBackOtherReceipts() async throws {
        let peer = try await ready()
        for _ in 0..<2 { _ = try await send(alice, to: peer, retention: .saved) }
        try await sync(alice)
        try await sync(bob)
        try await Vault(namespace: bob).transaction { state in
            for photo in state.inbox {
                state.markSeen(photo.id, at: Date())
                state.noteSnapDisplayed(photo.id, at: Date())
            }
            XCTAssertEqual(state.pendingOpens?.count, 2)
        }
        await mail.fail("send")
        do {
            try await sync(bob)
            XCTFail("The lost response should be reported")
        } catch URLError.timedOut {}
        let remaining = try await Vault(namespace: bob).inspect { state, _ in state.pendingOpens?.count }
        XCTAssertEqual(remaining, 1)
        try await sync(bob)
        try await sync(alice)
        let received = try await Vault(namespace: alice).inspect { state, _ in state.history }
        XCTAssertEqual(received.count, 2)
        XCTAssertTrue(received.values.allSatisfy { $0.openedCount == 1 })
    }

    func testIdentityChangeCancelsEvenAPreparedReceipt() async throws {
        let peer = try await ready()
        _ = try await send(alice, to: peer, retention: .saved)
        try await sync(alice)
        try await sync(bob)
        let vault = try Vault(namespace: bob)
        try await vault.transaction { state in
            let item = try XCTUnwrap(state.history.values.first)
            let now = Date()
            let milliseconds = Int64(now.timeIntervalSince1970 * 1000)
            let account = try state.enrolled()
            state.markSeen(item.id, at: now)
            state.noteSnapDisplayed(item.id, at: now)
            XCTAssertNotNil(try state.prepareOpen(item.id, account: account, ready: [], now: milliseconds))
            state.suspend(item.peer)
            XCTAssertNil(try state.prepareOpen(item.id, account: account, ready: [], now: milliseconds))
            state.pruneOpens(now: milliseconds)
            XCTAssertNil(state.pendingOpens?[item.id])
        }
        let uploads = await mail.uploads.count
        try await sync(bob)
        let after = await mail.uploads.count
        XCTAssertEqual(after, uploads)
    }

    func testCrossedText() async throws {
        let (a, b) = try await pair()
        let sender = try Exchange(vault: Vault(namespace: bob), relay: relay)
        do {
            _ = try await sender.sendText("blocked", to: a, expectedPolicy: .initial)
            XCTFail("Local verification alone must not enable text")
        } catch Pairing.Failure.notReady {}
        do {
            _ = try await sender.setDuration(.never, for: a)
            XCTFail("Local verification alone must not enable timer changes")
        } catch Pairing.Failure.notReady {}
        try await sync(alice)
        try await sync(bob)
        let body = "first 👋"
        let delivery = try await sender.sendText(body, to: a, expectedPolicy: .initial)
        await mail.fail("send")
        do {
            try await sync(bob)
            XCTFail("Lost text response should be reported")
        } catch URLError.timedOut {}
        let queued = try await Vault(namespace: bob).transaction { $0.history[delivery]?.status }
        XCTAssertEqual(queued, .queued)
        try await sync(bob)
        let sent = try await Vault(namespace: bob).transaction { $0 }
        XCTAssertEqual(sent.history.count, 1)
        XCTAssertEqual(sent.history[delivery]?.status, .sent)
        let uploads = await mail.uploads
        XCTAssertEqual(uploads.last, uploads.dropLast().last)
        XCTAssertFalse(uploads.contains { $0.range(of: Data(body.utf8)) != nil })
        let upload = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(uploads.last)) as? [String: Any])
        XCTAssertEqual(Set(upload.keys), ["deliveryID", "recipient", "expiresAt", "kind", "packet", "alert"])
        XCTAssertEqual(upload["alert"] as? Bool, true)

        await mail.showNewestOnly(true)
        let before = await mail.acks
        try await sync(alice)
        let deferred = try await Vault(namespace: alice).transaction { $0 }
        XCTAssertFalse(deferred.contacts[b]!.canSend)
        XCTAssertTrue(deferred.history.isEmpty)
        XCTAssertNil(deferred.receipts[.delivery(sender: b, id: delivery)])
        let acks = await mail.acks
        XCTAssertEqual(acks, before)

        await mail.showNewestOnly(false)
        try await sync(alice)
        let first = try await Vault(namespace: alice).transaction { $0 }
        XCTAssertTrue(first.contacts[b]!.canSend)
        XCTAssertEqual(first.history.values.map(\.content), [.text("first 👋")])
        XCTAssertEqual(first.history.values.first?.isUnread, true)
        XCTAssertNil(first.history.values.first?.deadline)
        XCTAssertNotNil(first.receipts[.delivery(sender: b, id: delivery)])
    }

    func testTimerDeliveryAndRetry() async throws {
        let b = try await ready()
        let vault = try Vault(namespace: alice)
        let sender = try Exchange(vault: vault, relay: relay)
        let notice = try await sender.setDuration(.fiveMinutes, for: b)
        let shortPolicy = try await vault.inspect { state, _ in state.policy(for: b) }
        let text = try await sender.sendText("short", to: b, expectedPolicy: shortPolicy)
        let before = await mail.uploads.count
        await mail.fail("send")
        do {
            try await sync(alice)
            XCTFail("Lost response should leave a queued send")
        } catch URLError.timedOut {}
        let partial = try await vault.transaction { $0 }
        XCTAssertEqual(partial.history[notice]?.status, .queued)
        XCTAssertEqual(partial.history[text]?.status, .sent)
        let short = try XCTUnwrap(partial.history[text])
        XCTAssertEqual(short.deadline, short.sent + 300)
        let longer = try await sender.setDuration(.fourteenDays, for: b)
        let saved = try await send(alice, to: b, retention: .saved)
        try await sync(alice)
        let attempts = await mail.uploads.dropFirst(before)
        XCTAssertEqual(attempts.count, 5)
        XCTAssertEqual(attempts.first, attempts.dropFirst(2).first)
        let sent = try await vault.transaction { $0 }
        XCTAssertEqual(sent.history[notice]?.status, .sent)
        XCTAssertEqual(sent.history[longer]?.status, .sent)
        XCTAssertEqual(sent.history[text]?.deadline, short.deadline)
        let asset = try XCTUnwrap(sent.statuses[saved]?.assetID)
        XCTAssertEqual(sent.history[asset]?.policy?.duration, .fourteenDays)
        XCTAssertEqual(sent.history[asset]?.status, .sent)

        // Newest first. The saved photo must convey the policy without its control event.
        let a = try sent.enrolled().card.id
        await mail.showNewestOnly(true)
        try await sync(bob)
        let photo = try await Vault(namespace: bob).transaction { $0 }
        XCTAssertEqual(photo.policy(for: a).duration.rawValue, 1_209_600)
        XCTAssertEqual(photo.inbox.first?.snap.policy?.revision, 2)
        XCTAssertEqual(photo.history.count, 2)
        let inferred = try XCTUnwrap(photo.history.values.first { $0.content == .setting })
        XCTAssertEqual(inferred.policy, ChatPolicy(duration: .fourteenDays, revision: 2, author: a))
        XCTAssertNil(inferred.status)
        let opened = Date()
        try await Vault(namespace: bob).transaction { $0.markSeen(inferred.id, at: opened) }

        await mail.showNewestOnly(false)
        await mail.fail("ack")
        do {
            try await sync(bob)
            XCTFail("Lost ACK should be reported")
        } catch URLError.timedOut {}
        try await sync(bob)
        let received = try await Vault(namespace: bob).transaction { $0 }
        XCTAssertEqual(received.policy(for: a), ChatPolicy(duration: .fourteenDays, revision: 2, author: a))
        XCTAssertEqual(received.history.count, 4)
        XCTAssertEqual(received.history.values.filter { $0.content == .setting }.count, 2)
        XCTAssertEqual(received.history[inferred.id]?.issuedAt, sent.history[longer]?.issuedAt)
        XCTAssertEqual(received.history[inferred.id]?.seenAt, opened)
        XCTAssertNil(received.history[inferred.id]?.status)
        let oldText = try XCTUnwrap(received.history.values.first { $0.content == .text("short") })
        XCTAssertEqual(oldText.policy?.duration, .fiveMinutes)
        XCTAssertNil(oldText.deadline)
    }

    func testControlBeforeContentAndTextWithoutControl() async throws {
        let b = try await ready()
        let vault = try Vault(namespace: alice)
        let sender = try Exchange(vault: vault, relay: relay)
        let a = try await vault.inspect { state, _ in try state.enrolled().card.id }
        _ = try await sender.setDuration(.fiveMinutes, for: b)
        try await sync(alice)
        try await sync(bob)
        _ = try await sender.sendText("first", to: b, expectedPolicy: ChatPolicy(duration: .fiveMinutes, revision: 1, author: a))
        _ = try await send(alice, to: b, retention: .saved)
        try await sync(alice)
        try await sync(bob)
        let initial = try await Vault(namespace: bob).transaction { $0 }
        XCTAssertEqual(initial.history.count, 3)
        XCTAssertEqual(initial.history.values.filter { $0.content == .setting }.map(\.policy),
                       [ChatPolicy(duration: .fiveMinutes, revision: 1, author: a)])

        _ = try await sender.setDuration(.never, for: b)
        _ = try await sender.sendText("later", to: b, expectedPolicy: ChatPolicy(duration: .never, revision: 2, author: a))
        try await sync(alice)
        await mail.showNewestOnly(true)
        try await sync(bob)
        let received = try await Vault(namespace: bob).inspect { state, vault in
            VerifiedThread(for: a, state: state, vault: vault)?.items
        }
        let items = try XCTUnwrap(received)
        XCTAssertEqual(items.count, 5)
        XCTAssertEqual(items.suffix(2).map(\.content), [.setting, .text("later")])
        XCTAssertEqual(items.suffix(2).first?.policy, ChatPolicy(duration: .never, revision: 2, author: a))
        XCTAssertEqual(ChatActivity(items)?.label, "New message")
    }

    func testStalledAcknowledgementCannotExtendDraftsBeyondDisplayedTimer() async throws {
        let b = try await ready()
        let vault = try Vault(namespace: alice)
        let a = try await vault.inspect { state, _ in try state.enrolled().card.id }
        let peer = try Exchange(vault: Vault(namespace: bob), relay: relay)
        _ = try await peer.setDuration(.fiveMinutes, for: a)
        try await sync(bob)
        try await sync(alice)
        let (arrivals, started) = AsyncStream<Void>.makeStream()
        let (paused, release) = AsyncStream<Void>.makeStream()
        let slow = try Relay(base: URL(string: "https://test.invalid")!) { [mail] request in
            if request.url?.lastPathComponent == "ack" {
                started.yield()
                for await _ in paused { break }
            }
            return try await mail.respond(request)
        }
        let session = Session(vault: vault, relay: slow, camera: Camera())
        session.path = [.conversation(b)]
        session.active = true
        await session.refresh()
        let displayed = session.policy(for: b)
        XCTAssertEqual(displayed.duration, .fiveMinutes)
        session.message(for: b).wrappedValue = "Draft"
        let review = Session(vault: vault, relay: slow, camera: Camera())
        review.active = true
        await review.refresh()
        review.capture(for: b)
        let image = try photo()
        review.draft = try Draft(photo: image, image: PhotoCodec.render(image))
        _ = try await peer.setDuration(.never, for: a)
        try await sync(bob)
        let syncing = Task {
            defer { started.finish() }
            try await session.exchange.sync(now: Date())
        }
        defer { release.finish() }
        var iterator = arrivals.makeAsyncIterator()
        let blocked: Void? = await iterator.next()
        XCTAssertNotNil(blocked)
        let before = try await vault.inspect { state, _ in state }
        XCTAssertEqual(before.policy(for: b).duration, .never)
        // Both screens show the new timer by themselves. These taps were for the old one.
        await session.sendMessage(to: b, expectedPolicy: displayed)
        XCTAssertEqual(session.message(for: b).wrappedValue, "Draft")
        XCTAssertEqual(session.policy(for: b).duration, .never)
        XCTAssertNotNil(session.alert)

        await review.sendPhoto(to: b, seconds: nil, retention: .saved, expectedPolicy: displayed)
        XCTAssertEqual(review.draft?.photo.digest, image.digest)
        XCTAssertEqual(review.path.last, .capture(b))
        XCTAssertEqual(review.friend(b)?.policy.duration, .never)
        XCTAssertNotNil(review.alert)
        let after = try await vault.inspect { state, _ in state }
        XCTAssertEqual(after.history, before.history)
        XCTAssertTrue(after.inbox.isEmpty && after.attachmentIDs.isEmpty && after.contacts[b]!.outbox.isEmpty)
        XCTAssertTrue(after.statuses.isEmpty)
        release.finish()
        try await syncing.value
        let retried = try await session.exchange.sendText("Draft", to: b, expectedPolicy: after.policy(for: b))
        let sent = try await vault.inspect { state, _ in state.history[retried] }
        XCTAssertEqual(sent?.policy?.duration, .never)
    }

    func testTextLimitsAndSuspension() async throws {
        let b = try await ready()
        let vault = try Vault(namespace: alice)
        let sender = try Exchange(vault: vault, relay: relay)
        let limit = String(repeating: "👋", count: 1_024)
        for invalid in ["", " \n\t ", limit + "x"] {
            do {
                _ = try await sender.sendText(invalid, to: b, expectedPolicy: .initial)
                XCTFail("Invalid text should not queue")
            } catch ChatPacket.Failure.invalidText {}
        }
        let text = try await sender.sendText(limit, to: b, expectedPolicy: .initial)
        let timer = try await sender.setDuration(.never, for: b)
        let before = await mail.uploads.count
        try await vault.transaction { $0.contacts[b]?.remoteVerified = false }
        try await sync(alice)
        let held = await mail.uploads.count
        XCTAssertEqual(held, before)
        try await vault.transaction { $0.contacts[b]?.remoteVerified = true }
        let interrupting = try Relay(base: URL(string: "https://test.invalid")!) { [mail] request in
            if request.url?.lastPathComponent == "send" { try await vault.transaction { $0.suspend(b) } }
            return try await mail.respond(request)
        }
        try await Exchange(vault: vault, relay: interrupting).sync(now: Date())
        let after = try await vault.transaction { $0 }
        XCTAssertTrue(after.contacts[b]!.changed)
        XCTAssertTrue(after.contacts[b]!.outbox.isEmpty)
        XCTAssertEqual(after.history.count, 2)
        for id in [text, timer] {
            XCTAssertEqual(after.statuses[id]?.status, .failed)
            XCTAssertEqual(after.history[id]?.status, .failed)
        }
        let uploads = await mail.uploads.count
        XCTAssertEqual(uploads, before + 1)
    }

    func testExhaustedRevisionCannotQueueInvalidPolicy() async throws {
        let b = try await ready()
        let vault = try Vault(namespace: alice)
        try await vault.transaction { $0.contacts[b]?.policy = ChatPolicy(duration: .oneDay, revision: .max - 1, author: b) }
        do {
            _ = try await Exchange(vault: vault, relay: relay).setDuration(.never, for: b)
            XCTFail("Timer revision is exhausted")
        } catch ChatPacket.Failure.invalidPolicy {}
        let state = try await vault.transaction { $0 }
        XCTAssertTrue(state.history.isEmpty && state.contacts[b]!.outbox.isEmpty)
        XCTAssertEqual(state.policy(for: b).revision, .max - 1)
    }

    /// Bob's phone sends whatever revision it likes. The timer on Alice's stays one that both can change.
    func testTheTimerCanBeChangedWhateverRevisionAFriendSends() async throws {
        let b = try await ready()
        let left = try Vault(namespace: alice), right = try Vault(namespace: bob)
        let a = try await left.inspect { state, _ in try state.enrolled().card.id }
        func change(_ duration: ChatDuration, on phone: UUID, for peer: UUID) async throws -> ChatPolicy {
            _ = try await Exchange(vault: Vault(namespace: phone), relay: relay).setDuration(duration, for: peer)
            for next in [phone, phone == alice ? bob : alice] { try await sync(next) }
            return try await left.inspect { state, _ in state.policy(for: b) }
        }

        try await right.transaction { $0.contacts[a]?.policy = ChatPolicy(duration: .never, revision: .max - 3, author: b) }
        _ = try await send(bob, to: a, retention: .saved)
        _ = try await Exchange(vault: right, relay: relay).sendText("Hi", to: a, expectedPolicy: right.inspect { state, _ in state.policy(for: a) })
        let refused = try await change(.fiveMinutes, on: bob, for: a)
        XCTAssertEqual(refused, .initial)
        let received = try await left.inspect { state, _ in state.history.values.map(\.content) }
        XCTAssertEqual(received.count, 2)
        XCTAssertTrue(received.contains(.text("Hi")) && received.contains(.photo(retention: .saved, seconds: nil)))
        let own = try await change(.oneHour, on: alice, for: b)
        XCTAssertEqual(own, ChatPolicy(duration: .oneHour, revision: 1, author: a))

        // The furthest step that counts, and then one from each side.
        try await right.transaction { $0.contacts[a]?.policy = ChatPolicy(duration: .never, revision: 1 << 32, author: b) }
        for (index, phone) in [bob, alice, bob].enumerated() {
            let peer = phone == alice ? b : a, author = phone == alice ? a : b
            let expected = ChatPolicy(duration: .sevenDays, revision: (1 << 32) + 1 + UInt64(index), author: author)
            let changed = try await change(.sevenDays, on: phone, for: peer)
            XCTAssertEqual(changed, expected)
            let theirs = try await right.inspect { state, _ in state.policy(for: a) }
            XCTAssertEqual(theirs, expected, "Both phones agree")
        }
    }

    func testTextRejectsChangedDeliveryAndPrematureExpiry() async throws {
        let b = try await ready()
        let vault = try Vault(namespace: alice)
        let id = try await Exchange(vault: vault, relay: relay).sendText("bound", to: b, expectedPolicy: .initial)
        let expiry = try await vault.transaction { try XCTUnwrap($0.contacts[b]?.outbox.first?.expiresAt) }
        try await sync(alice)
        let before = await mail.acks
        var now = Date()
        for (delivery, deadline) in [(UUID(), expiry), (id, expiry - 300_001), (id, expiry + 1)] {
            await mail.changeNewest(id: delivery, expiry: deadline)
            for attempt in 1...2 {
                let fetched = await mail.fetched.count
                try await sync(bob, now: now)
                let after = await mail.fetched.count
                XCTAssertEqual(after, fetched + (attempt == 1 ? 1 : 0), "It waits before it's downloaded again")
            }
            now += 301
        }
        let acks = await mail.acks
        XCTAssertEqual(acks, before)
        let invalid = try await Vault(namespace: bob).transaction { $0 }
        XCTAssertTrue(invalid.history.isEmpty)
        // The session hadn't moved, so the message still opens once the relay has it right.
        await mail.changeNewest(id: id, expiry: expiry - 300_000)
        try await sync(bob, now: now)
        let received = try await Vault(namespace: bob).transaction { $0 }
        XCTAssertEqual(received.history.values.map(\.content), [.text("bound")])
    }

    func testAuthenticatedInvalidPayloadDoesNotAdvanceSession() async throws {
        let b = try await ready()
        let sender = try await Vault(namespace: alice).transaction { $0 }
        let a = try sender.enrolled().card.id
        let pin = try XCTUnwrap(sender.contacts[b]?.card.identityKey)
        let id = UUID(), now: Int64 = 1_000_000, expires: Int64 = 87_400_000
        func encoded(_ payload: ChatPacket.Payload, from: UUID = a, to: UUID = b,
                     issued: Int64 = now, expiry: Int64 = expires) throws -> Data {
            try JSONEncoder().encode(ChatPacket(version: 1, deliveryID: id, senderID: from, recipientID: to,
                                                issuedAt: issued, expiresAt: expiry, payload: payload))
        }
        // Start each candidate from the same test snapshot. Only the last one should be consumed.
        var receiver = try await Vault(namespace: bob).transaction { $0 }
        func receive(_ bytes: Data) throws -> Bool {
            let engine = SignalEngine(id: a, records: sender.records, pins: [b: pin])
            return try receiver.receiveChat(engine.seal(bytes, to: b), from: a, deliveryID: id,
                                            relayExpiry: expires, now: now)
        }
        let valid = ChatPacket.Payload.text(body: "valid", policy: .initial)
        let invalid: [Data] = try [
            Data("untyped".utf8), encoded(valid, from: UUID()), encoded(valid, to: UUID()),
            encoded(valid, issued: now + 300_001, expiry: expires + 300_001),
            encoded(valid, issued: now + 1), encoded(valid, expiry: .max),
            encoded(.text(body: " \t", policy: .initial)),
            encoded(.text(body: String(repeating: "é", count: 2_049), policy: .initial)),
            encoded(.text(body: "wrong", policy: ChatPolicy(duration: .never, revision: 1, author: UUID()))),
            encoded(.setting(policy: ChatPolicy(duration: .never, revision: 1, author: b))),
            encoded(.setting(policy: ChatPolicy(duration: .never, revision: .max, author: a))),
            encoded(.setting(policy: .initial)),
            encoded(.confirmation(senderKey: Data(), recipientKey: pin))
        ]
        for bytes in invalid { XCTAssertThrowsError(try receive(bytes)) }
        XCTAssertNil(receiver.receipts[.delivery(sender: a, id: id)])
        XCTAssertTrue(receiver.history.isEmpty)
        XCTAssertEqual(receiver.policy(for: a), .initial)
        XCTAssertTrue(try receive(encoded(valid)))
        XCTAssertEqual(receiver.history.values.map(\.content), [.text("valid")])
    }

    func testTextRollbackOnWriteFailure() async throws {
        let b = try await ready()
        let blocked = try Vault(namespace: alice, beforeCommit: { throw CocoaError(.fileWriteOutOfSpace) })
        do {
            _ = try await Exchange(vault: blocked, relay: relay).sendText("uncommitted", to: b, expectedPolicy: .initial)
            XCTFail("Expected a failed commit")
        } catch CocoaError.fileWriteOutOfSpace {}
        let sender = try Vault(namespace: alice)
        let failed = try await sender.transaction { $0 }
        XCTAssertTrue(failed.history.isEmpty && failed.contacts[b]!.outbox.isEmpty)
        _ = try await Exchange(vault: sender, relay: relay).sendText("committed", to: b, expectedPolicy: .initial)
        try await sync(alice)
        let fetched = Mutex(false)
        let recipient = try Vault(namespace: bob, beforeCommit: {
            if fetched.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
        })
        let network = try Relay(base: URL(string: "https://test.invalid")!) { [mail] request in
            if request.url?.lastPathComponent == "fetch" { fetched.withLock { $0 = true } }
            return try await mail.respond(request)
        }
        let before = await mail.acks
        do {
            try await Exchange(vault: recipient, relay: network).sync(now: Date())
            XCTFail("Expected a failed commit")
        } catch CocoaError.fileWriteOutOfSpace {}
        let acks = await mail.acks
        XCTAssertEqual(acks, before)
        let missing = try await Vault(namespace: bob).transaction { $0.history.isEmpty }
        XCTAssertTrue(missing)
        try await sync(bob)
        let delivered = try await Vault(namespace: bob).transaction { $0 }
        XCTAssertEqual(delivered.history.values.map(\.content), [.text("committed")])
    }

    /// Mirage can end right after a text was queued, and then the chat may not bring it back as something still to be sent.
    func testAQueuedTextIsNoLongerTyped() async throws {
        let b = try await ready(), chat = ConversationID.direct(b), commits = Mutex(1)
        let vault = try Vault(namespace: alice, beforeCommit: {
            let left = commits.withLock { left in
                left -= 1
                return left
            }
            if left < 0 { throw CocoaError(.fileWriteOutOfSpace) }
        })
        let exchange = try Exchange(vault: vault, relay: relay), story = ItemReference(author: b, message: UUID())
        func typed() async throws -> String? { try await vault.inspect { state, _ in state.typedText?[chat.rowKey()] } }
        try await vault.transaction { $0.keepTyped("Hello", in: chat) }
        // None of these is what was typed in the chat.
        commits.withLock { $0 = 3 }
        _ = try await exchange.sendText("Nice", to: b, reply: story, story: true, expectedPolicy: .initial)
        _ = try await exchange.send(photo(), to: b, seconds: nil, retention: .saved, expectedPolicy: .initial)
        _ = try await exchange.setDuration(.sevenDays, for: b)
        var kept = try await typed()
        XCTAssertEqual(kept, "Hello")

        let policy = try await vault.inspect { state, _ in state.policy(for: b) }
        commits.withLock { $0 = 1 }
        _ = try await exchange.sendText("Hello", to: b, expectedPolicy: policy)
        kept = try await typed()
        XCTAssertNil(kept)
        let queued = try await Vault(namespace: alice).inspect { state, _ in
            (state.typedText, state.history.values.contains { $0.content == .text("Hello") })
        }
        XCTAssertNil(queued.0)
        XCTAssertTrue(queued.1)
    }

    func testReceiveRejectsPartialWrites() async throws {
        let b = try await ready()
        _ = try await send(alice, to: b)
        let verifiedUploads = await mail.uploads.count
        await mail.fail("send")
        try? await sync(alice)
        try await sync(alice)
        let attempts = await mail.uploads.dropFirst(verifiedUploads)
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(attempts.first, attempts.last)
        let before = await mail.acks
        let folder = URL.applicationSupportDirectory.appending(path: bob.uuidString).path
        for code in [CocoaError.Code.fileWriteNoPermission, .fileWriteOutOfSpace] {
            let vault = try Vault(namespace: bob, beforeCommit: {
                let names = try FileManager.default.contentsOfDirectory(atPath: folder)
                if names.contains(where: { UUID(uuidString: $0) != nil }) { throw CocoaError(code) }
            })
            do {
                try await Exchange(vault: vault, relay: relay).sync(now: Date())
                XCTFail("Expected a failed commit")
            } catch let error as CocoaError { XCTAssertEqual(error.code, code) }
            let acksAfterFailedWrite = await mail.acks - before
            XCTAssertEqual(acksAfterFailedWrite, 0)
        }
        await mail.fail("ack")
        try? await sync(bob)
        try await sync(bob)
        let reloadedInboxCount = try await Vault(namespace: bob).transaction { $0.inbox.count }
        XCTAssertEqual(reloadedInboxCount, 1)
        let retries = await mail.acks - before
        XCTAssertEqual(retries, 2)
    }

    func testRejectedAttachment() async throws {
        let b = try await ready()
        _ = try await send(alice, to: b)
        try await sync(alice)
        await mail.swap(try photo().ciphertext)
        try? await sync(bob)
        let swappedPhotoCount = try await Vault(namespace: bob).transaction { $0.inbox.count }
        XCTAssertEqual(swappedPhotoCount, 0)
        await mail.swap(nil)
        try await sync(bob, now: Date() + 61)
        let count = try await Vault(namespace: bob).transaction { $0.inbox.count }
        XCTAssertEqual(count, 1)
    }

    func testExpiredUploadsKeepOnlySavedCopy() async throws {
        let b = try await ready()
        let saved = try await send(alice, to: b, retention: .saved)
        _ = try await send(alice, to: b)
        try await sync(alice, now: Date().addingTimeInterval(86_401))
        let state = try await Vault(namespace: alice).transaction { $0 }
        XCTAssertEqual(state.statuses[saved]?.status, .failed)
        XCTAssertEqual(state.inbox.count, 1)
        XCTAssertEqual(state.attachmentIDs, Set(state.inbox.map(\.assetID)))
        XCTAssertTrue(state.contacts[b]!.outbox.isEmpty)
    }

    func testMalformedNewestCannotBlockOlderPhoto() async throws {
        let b = try await ready()
        let older = try await send(alice, to: b, retention: .replay)
        _ = try await send(alice, to: b)
        try await sync(alice)
        await mail.corruptNewest()
        do {
            try await sync(bob)
            XCTFail("Malformed packet should be reported")
        } catch is DecodingError {}
        let recipient = try Vault(namespace: bob)
        let inbox = try await recipient.transaction { $0.inbox }
        XCTAssertEqual(inbox.map(\.snap.retention), [.replay])
        let item = try XCTUnwrap(inbox.first)
        let bytes = try await recipient.read(item.assetID)
        let image = try PhotoCodec.render(SealedPhoto(ciphertext: bytes, digest: item.snap.digest, key: item.snap.key))
        XCTAssertGreaterThan(image.width, 0)
        let sender = try await Vault(namespace: alice).transaction { $0 }
        XCTAssertEqual(sender.statuses[older]?.status, .sent)
        XCTAssertTrue(sender.attachmentIDs.isEmpty && sender.inbox.isEmpty)
    }

    func testSuspensionEndsViewAndReplayWhileNextPageIsBlocked() async throws {
        let (a, b) = try await pair()
        try await sync(alice)
        try await sync(bob)
        try await sync(alice)
        _ = try await send(alice, to: b, retention: .replay)
        try await sync(alice)
        try await sync(bob)
        let vault = try Vault(namespace: bob)
        let asset = try await vault.transaction { try XCTUnwrap($0.inbox.first?.id) }
        let viewer = Viewer(vault: vault)
        _ = try await viewer.open(asset, now: Date())
        XCTAssertNotNil(viewer.image)

        _ = try await send(alice, to: b)
        try await sync(alice)
        try await mail.replaceSender(of: b, from: a)
        let (requests, started) = AsyncStream<Void>.makeStream()
        let (release, resume) = AsyncStream<Void>.makeStream()
        let slow = try Relay(base: URL(string: "https://test.invalid")!) { [mail] request in
            if request.url?.lastPathComponent == "list",
               let body = request.httpBody, try JSONDecoder().decode([String: Int].self, from: body)["cursor"] != nil {
                started.yield()
                for await _ in release { break }
                return (200, Data(#"{"entries":[]}"#.utf8))
            }
            return try await mail.respond(request)
        }
        let syncing = Task {
            defer { started.finish() }
            try await Exchange(vault: vault, relay: slow).sync(now: Date())
        }
        defer { resume.finish() }
        var iterator = requests.makeAsyncIterator()
        let blocked: Void? = await iterator.next()
        XCTAssertNotNil(blocked)
        let changed = try await vault.transaction { $0.contacts[a]?.changed }
        XCTAssertEqual(changed, true)
        XCTAssertNil(viewer.image)
        viewer.dismiss()
        XCTAssertNil(viewer.replayID)
        XCTAssertThrowsError(try viewer.replay())
        resume.finish()
        try await syncing.value
    }

    func testSuspensionKeepsSavedCopyAndReleasesDeletedUpload() async throws {
        let b = try await ready()
        let kept = try await send(alice, to: b, retention: .saved)
        _ = try await send(alice, to: b, retention: .saved)
        let vault = try Vault(namespace: alice)
        let deleted = try await vault.transaction { state in
            let id = try XCTUnwrap(state.inbox.last?.assetID)
            state.removePhoto(assetID: id)
            return id
        }
        _ = try await vault.read(deleted)
        try await vault.transaction { $0.suspend(b) }
        let after = try await Vault(namespace: alice).transaction { $0 }
        XCTAssertEqual(after.statuses[kept]?.status, .failed)
        XCTAssertTrue(after.contacts[b]!.outbox.isEmpty)
        XCTAssertEqual(after.attachmentIDs.count, 1)
        XCTAssertEqual(after.attachmentIDs, Set(after.inbox.map(\.assetID)))
    }
}

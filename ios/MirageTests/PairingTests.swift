import Security
import SignalKit
import XCTest
@testable import Mirage

private actor Directory {
    var bundles = RelayBundles()
    /// What was published without a last-resort bundle.
    var batches: [[PublicBundle]] { get throws { try bundles.published.map(\.keys).filter { !$0.isEmpty } } }
    var enrollments: [Data] = []
    /// How many the relay says are left.
    private var count: Int
    var failures: Set<String>
    var rejection: Int?
    /// The answer to the next publication, which the relay doesn't take.
    private var refusal: Int?

    init(failures: Set<String> = [], rejection: Int? = nil, count: Int = 4) {
        self.failures = failures
        self.rejection = rejection
        self.count = count
    }

    func setCount(_ value: Int) { count = value }
    func fail(_ path: String) { failures.insert(path) }
    func refusePublication(with status: Int) { refusal = status }
    func useUpKeys(of owner: UUID) { bundles.empty(owner) }
    func setOlder(_ value: Bool) { bundles.isOlder = value }
    func answerLastResort(with status: Int?) { bundles.lastResortAnswer = status }

    func respond(_ request: URLRequest) throws -> (Int, Data) {
        let body = try XCTUnwrap(request.httpBody)
        let path = try XCTUnwrap(request.url?.path)
        if path != "/v1/enroll" {
            let device = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Mirage-Device"))
            XCTAssertEqual(device, device.lowercased())
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer ") == true)
        }
        switch path {
        case "/v1/enroll":
            enrollments.append(body)
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Mirage-Device"))
            let fields = try JSONDecoder().decode([String: String].self, from: body)
            XCTAssertEqual(Set(fields.keys), ["id", "credential", "identityKey"])
            let id = try XCTUnwrap(fields["id"])
            XCTAssertEqual(id, id.lowercased())
            if let rejection {
                self.rejection = nil
                return (rejection, Data())
            }
            if failures.remove(path) != nil { throw URLError(.timedOut) }
            return (201, try JSONEncoder().encode(["id": id]))
        case "/v1/publish":
            let device = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Mirage-Device"))
            if let refusal {
                self.refusal = nil
                return (refusal, Data())
            }
            let status = try bundles.publish(body, by: device)
            if failures.remove(path) != nil { throw URLError(.timedOut) }
            return (status, Data())
        case "/v1/count":
            return (200, try JSONEncoder().encode(Pairing.Count(count: count)))
        case "/v1/claim":
            return try bundles.claim(body)
        default: throw URLError(.badURL)
        }
    }
}

@MainActor
final class PairingTests: XCTestCase {
    private var namespaces: [UUID] = []

    override func tearDown() async throws {
        for id in namespaces {
            SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: "Mirage.Vault",
                           kSecAttrAccount: id.uuidString] as CFDictionary)
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: id.uuidString))
        }
    }

    private func phone(_ directory: Directory) throws -> Pairing {
        let id = UUID()
        namespaces.append(id)
        return Pairing(vault: try Vault(namespace: id),
                       relay: try Relay(base: URL(string: "https://test.invalid")!) {
                           try await directory.respond($0)
                       })
    }

    private func checkPublicExamples() throws {
        let url = try XCTUnwrap(Bundle(for: PairingTests.self).url(forResource: "v1", withExtension: "json"))
        let contract = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? NSDictionary)
        let routes = try XCTUnwrap(contract["routes"] as? [String: NSDictionary])
        func example<T: Codable>(_ route: Route, _ field: String, as type: T.Type) throws -> T {
            let endpoint = try XCTUnwrap(routes["/v1/" + route.rawValue])
            XCTAssertEqual(endpoint["status"] as? Int, route.status)
            let body = try XCTUnwrap(endpoint[field] as? NSDictionary)
            let decoded = try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: body))
            let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded))
            XCTAssertTrue(body.isEqual(encoded))
            return decoded
        }

        let enrollment = try example(.enroll, "request", as: Pairing.Enrollment.self)
        let device = try example(.enroll, "response", as: Pairing.Device.self)
        let publication = try example(.publish, "request", as: Pairing.Publish.self)
        let count = try example(.count, "response", as: Pairing.Count.self)
        let target = try example(.claim, "request", as: Pairing.Device.self)
        let bundle = try example(.claim, "response", as: PublicBundle.self)
        XCTAssertEqual(enrollment.id, device.id)
        XCTAssertEqual(enrollment.identityKey, bundle.identityKey)
        XCTAssertEqual(target.id, bundle.owner)
        XCTAssertEqual(count.count, publication.keys.count)
        XCTAssertTrue(publication.keys.first == bundle)
    }

    func testVerificationNeedsBothSides() async throws {
        try checkPublicExamples()
        let directory = Directory()
        let alice = try phone(directory), bob = try phone(directory)
        let a = try await alice.enroll()
        let b = try await bob.enroll()
        let left = try await alice.fingerprint(for: b)
        try await bob.addFriend(a, name: "Alice")
        let right = try await bob.fingerprint(for: a)
        let aliceNumber = left.number, bobNumber = right.number
        XCTAssertEqual(aliceNumber, bobNumber)
        do {
            try await alice.verify(b, proof: .qr(left.scannable))
            XCTFail("Own QR")
        } catch Pairing.Failure.invalidProof {}
        do {
            try await bob.verify(a, proof: .number(String(aliceNumber.dropLast())))
            XCTFail("Incomplete number")
        } catch Pairing.Failure.invalidProof {}
        try await alice.verify(b, proof: .qr(right.scannable))
        let localOnly = try await alice.vault.transaction { try XCTUnwrap($0.contacts[b.id]) }
        XCTAssertFalse(localOnly.canSend)
        let outgoing = try XCTUnwrap(localOnly.outbox.first)
        let reply = try await bob.vault.transaction { state in
            try state.receiveConfirmation(outgoing.packet, from: a.id, deliveryID: outgoing.deliveryID)
            return try XCTUnwrap(state.contacts[a.id])
        }
        XCTAssertFalse(reply.canSend)
        XCTAssertTrue(reply.remoteVerified)
        try await bob.verify(a, proof: .number(aliceNumber))
        let verified = try await bob.vault.transaction { try XCTUnwrap($0.contacts[a.id]) }
        XCTAssertTrue(verified.canSend)
        let confirmation = try XCTUnwrap(verified.outbox.first)
        let mutual = try await alice.vault.transaction { state in
            try state.receiveConfirmation(confirmation.packet, from: b.id, deliveryID: confirmation.deliveryID)
            state.contacts[b.id]?.outbox.append(Outgoing(deliveryID: UUID(), expiresAt: outgoing.expiresAt,
                                                        packet: outgoing.packet, attachmentID: UUID()))
            return try XCTUnwrap(state.contacts[b.id])
        }
        XCTAssertTrue(mutual.canSend)
        XCTAssertFalse(mutual.pendingPhotos.isEmpty)
        let changed = try await alice.vault.transaction { state in
            let bundle = try SignalEngine(id: a.id, records: state.records, pins: [:]).bootstrap()
            XCTAssertFalse(try state.checkIdentity(.underAnotherKey(from: b.id, to: bundle), from: b.id))
            XCTAssertFalse(state.records.hasSession(with: b.id))
            return try XCTUnwrap(state.contacts[b.id])
        }
        XCTAssertFalse(changed.canSend)
        XCTAssertTrue(changed.pendingPhotos.isEmpty)
        XCTAssertTrue(changed.changed)
        XCTAssertEqual(changed.card, b, "Until their numbers are compared, nobody knows whose key the new one is")
        XCTAssertFalse(changed.localVerified || changed.remoteVerified)
    }

    /// Anyone can make a card with a friend's ID on it.
    func testACardWithAnotherKeyDoesNotMatchAndChangesNothing() async throws {
        let directory = Directory()
        let alice = try phone(directory), bob = try phone(directory)
        let a = try await alice.enroll()
        let b = try await bob.enroll()
        try await alice.addFriend(b, name: "Bob")
        let number = try await bob.fingerprint(for: a).number
        try await alice.verify(b, proof: .number(number))
        let other = try SignalEngine(id: b.id, records: SignalRecords(), pins: [:]).bootstrap()
        let card = Card(id: b.id, identityKey: other.identityKey)
        let folder = URL.applicationSupportDirectory.appending(path: try XCTUnwrap(namespaces.first).uuidString)
        let before = try Data(contentsOf: folder.appending(path: "snapshot"))
        let attempts: [(String, () async throws -> Void)] = [
            ("number", { _ = try await alice.fingerprint(for: card) }),
            ("scan", { try await alice.addFriend(card, name: "Bob") }),
            ("check", { try await alice.verify(card, proof: .number(number)) }),
        ]
        for (name, attempt) in attempts {
            do {
                try await attempt()
                XCTFail("Took another key for a friend: \(name)")
            } catch Pairing.Failure.identityChanged {}
            // Every commit seals the vault anew.
            XCTAssertEqual(try Data(contentsOf: folder.appending(path: "snapshot")), before, name)
        }
        let known = try await alice.fingerprint(for: b).number
        XCTAssertEqual(known, number)
        let contact = try await alice.vault.transaction { try XCTUnwrap($0.contacts[b.id]) }
        XCTAssertEqual(contact.card, b)
        XCTAssertTrue(contact.canConfirm)
        XCTAssertEqual(contact.outbox.count, 1)
    }

    func testResendCannotReverifySuspendedContact() async throws {
        let directory = Directory()
        let alice = try phone(directory), bob = try phone(directory)
        let a = try await alice.enroll()
        let b = try await bob.enroll()
        try await bob.addFriend(a, name: "Alice")
        let number = try await bob.fingerprint(for: a).number
        try await alice.verify(b, proof: .number(number))
        try await alice.resend(b)
        let confirmation = try await alice.vault.transaction { state in
            let contact = try XCTUnwrap(state.contacts[b.id])
            XCTAssertEqual(contact.outbox.count, 2)
            XCTAssertFalse(contact.canSend)
            return try XCTUnwrap(contact.outbox.last)
        }
        try await bob.vault.transaction { state in
            let accepted = try state.receiveConfirmation(confirmation.packet, from: a.id,
                                                         deliveryID: confirmation.deliveryID)
            XCTAssertTrue(accepted)
        }
        try await alice.vault.transaction { $0.suspend(b.id) }
        do {
            try await alice.resend(b)
            XCTFail("Resend cleared an identity warning")
        } catch Pairing.Failure.identityChanged {}
        try await alice.vault.transaction { state in
            let contact = try XCTUnwrap(state.contacts[b.id])
            XCTAssertTrue(contact.changed)
            XCTAssertFalse(contact.localVerified)
            XCTAssertTrue(contact.outbox.isEmpty)
            XCTAssertFalse(state.records.hasSession(with: b.id))
        }
    }

    func testSuspensionDuringDirectClaimRequiresAnotherVerification() async throws {
        let directory = Directory()
        let alice = try phone(directory), bob = try phone(directory)
        let a = try await alice.enroll()
        let b = try await bob.enroll()
        try await alice.addFriend(b, name: "Bob")
        let proof = try await bob.fingerprint(for: a).scannable
        let relay = try Relay(base: URL(string: "https://test.invalid")!) { request in
            try await alice.vault.transaction { $0.suspend(b.id) }
            return try await directory.respond(request)
        }
        do {
            try await Pairing(vault: alice.vault, relay: relay).verify(b, proof: .qr(proof))
            XCTFail("In-flight direct verification cleared a later suspension")
        } catch Pairing.Failure.identityChanged {}
        let blocked = try await alice.vault.transaction { $0 }
        let contact = try XCTUnwrap(blocked.contacts[b.id])
        XCTAssertTrue(contact.changed)
        XCTAssertFalse(contact.localVerified)
        XCTAssertTrue(contact.outbox.isEmpty)
        XCTAssertFalse(blocked.records.hasSession(with: b.id))

        try await alice.verify(b, proof: .qr(proof))
        let fresh = try await alice.vault.transaction { try XCTUnwrap($0.contacts[b.id]) }
        XCTAssertTrue(fresh.canConfirm)
        XCTAssertEqual(fresh.outbox.count, 1)
    }

    func testRelayCannotReplaceCardDuringClaim() async throws {
        let directory = Directory()
        let alice = try phone(directory), bob = try phone(directory)
        _ = try await alice.enroll()
        let b = try await bob.enroll()
        let other = try SignalEngine(id: b.id, records: SignalRecords(), pins: [:]).bootstrap()
        let card = Card(id: b.id, identityKey: other.identityKey)
        let view = try await alice.fingerprint(for: card)
        do {
            try await alice.verify(card, proof: .number(view.number))
            XCTFail("Relay supplied another identity")
        } catch Pairing.Failure.identityChanged {}
        _ = try await alice.fingerprint(for: card)
        let blocked = try await alice.vault.transaction { try XCTUnwrap($0.contacts[b.id]) }
        XCTAssertTrue(blocked.changed)
        XCTAssertTrue(blocked.card == card)
        XCTAssertTrue(blocked.outbox.isEmpty)
        XCTAssertFalse(blocked.canSend)
    }

    func testRelayRejectsInsecureOriginsAndOversizedResponses() async throws {
        XCTAssertThrowsError(try Relay(base: URL(string: "http://example.invalid")!))
        XCTAssertThrowsError(try Relay(base: URL(string: "https://test.invalid?secret=1")!))
        let relay = try Relay(base: URL(string: "https://test.invalid")!) { _ in
            (201, Data("{}".utf8) + Data(repeating: 32, count: 65_536))
        }
        do {
            _ = try await relay.post(.enroll, Empty(), as: Empty.self)
            XCTFail("Oversized response accepted")
        } catch Relay.Failure.invalidResponse {}
    }

    func testConflictRetriesWithFreshIdentity() async throws {
        let directory = Directory(rejection: 409)
        let alice = try phone(directory)
        do {
            _ = try await alice.enroll()
            XCTFail()
        } catch Relay.Failure.status(409) {}
        _ = try await alice.enroll()
        let requests = try await directory.enrollments.map { try JSONDecoder().decode(Pairing.Enrollment.self, from: $0) }
        XCTAssertEqual(requests.count, 2)
        XCTAssertNotEqual(requests.first?.id, requests.last?.id)
        XCTAssertNotEqual(requests.first?.identityKey, requests.last?.identityKey)
    }

    func testEnrollmentResponseCannotCompleteOrEraseAReplacementAccount() async throws {
        for status in [201, 409] {
            let vault = try phone(Directory()).vault
            let replacement = Data(repeating: 4, count: 32)
            let relay = try Relay(base: URL(string: "https://test.invalid")!) { request in
                guard request.url?.lastPathComponent == "enroll" else {
                    XCTFail("Published for an unregistered credential")
                    return (204, Data())
                }
                let id = try await vault.transaction { state in
                    let old = try XCTUnwrap(state.account)
                    state.account = Account(card: old.card, credential: replacement, enrollmentPending: true,
                                            pending: old.pending)
                    return old.card.id.uuidString.lowercased()
                }
                return (status, try JSONEncoder().encode(["id": id]))
            }
            do {
                _ = try await Pairing(vault: vault, relay: relay).enroll()
                XCTFail("Accepted response for an obsolete credential")
            } catch Pairing.Failure.notReady where status == 201 {}
            catch Relay.Failure.status(409) where status == 409 {}
            try await vault.inspect { state, _ in
                XCTAssertTrue(state.account?.credential == replacement)
                XCTAssertThrowsError(try state.enrolled())
            }
        }
    }

    func testCapacityAndRevocationLeaveSameUnauthenticatedAccountPending() async throws {
        for status in [429, 401] {
            let directory = Directory(rejection: status)
            let alice = try phone(directory)
            do {
                _ = try await alice.enroll()
                XCTFail("Rejection treated as success")
            } catch Relay.Failure.status(let code) { XCTAssertEqual(code, status) }
            let pending = try await alice.vault.inspect { state, _ in
                XCTAssertThrowsError(try state.enrolled())
                XCTAssertNil(Inbox(state).card)
                return try XCTUnwrap(state.account)
            }
            do {
                _ = try await alice.relay.authenticated(pending).post(.count, Empty(), as: Pairing.Count.self)
                XCTFail("Pending account authenticated")
            } catch Relay.Failure.unauthorized {}
            let restarted = Pairing(vault: try Vault(namespace: XCTUnwrap(namespaces.last)), relay: alice.relay)
            let card = try await restarted.enroll()
            XCTAssertEqual(card, pending.card)
            let requests = await directory.enrollments
            XCTAssertEqual(requests.count, 2)
            XCTAssertTrue(requests.first == requests.last)
            let batches = try await directory.batches
            XCTAssertTrue(batches == [pending.pending])
        }
    }

    func testBuildTwoAccountsResumeOnlyUnfinishedEnrollmentAndDiscardOldCode() async throws {
        struct LegacyAccount: Encodable {
            let card: Card
            let credential: Data
            let invite: Data?
            let pending: [PublicBundle]
            let generation: Int
        }
        let code = Data(repeating: 3, count: 32)
        for unfinished in [true, false] {
            let directory = Directory()
            let alice = try phone(directory)
            let id = UUID()
            let engine = SignalEngine(id: id, records: SignalRecords(), pins: [:])
            let key = try engine.bootstrap()
            let records = try engine.records()
            let card = Card(id: id, identityKey: key.identityKey)
            let credential = Data(repeating: 5, count: 32)
            let legacy = LegacyAccount(card: card, credential: credential, invite: unfinished ? code : nil,
                                       pending: [key], generation: 7)
            let bytes = try PropertyListEncoder().encode(legacy)
            try await alice.vault.transaction { state in
                state.records = records
                state.account = try PropertyListDecoder().decode(Account.self, from: bytes)
                XCTAssertNil(try PropertyListEncoder().encode(state).range(of: code))
                XCTAssertEqual(Inbox(state).card, unfinished ? nil : card)
            }
            let resumed = try await alice.enroll()
            XCTAssertEqual(resumed, card)
            let active = try await alice.vault.inspect { state, _ in try state.enrolled() }
            XCTAssertTrue(active.credential == credential)
            XCTAssertEqual(active.generation, 7)
            XCTAssertTrue(active.pending.isEmpty)
            let requests = await directory.enrollments
            XCTAssertEqual(requests.count, unfinished ? 1 : 0)
            if unfinished {
                let body = try JSONDecoder().decode(Pairing.Enrollment.self, from: XCTUnwrap(requests.first))
                XCTAssertTrue(body.credential == credential)
                XCTAssertEqual(body.identityKey, card.identityKey)
                XCTAssertEqual(body.id, card.id.uuidString.lowercased())
            }
            let batches = try await directory.batches
            XCTAssertTrue(batches == [[key]])
        }
    }

    func testEnrollmentAndPublicationSurviveLostResponses() async throws {
        let directory = Directory(failures: ["/v1/enroll", "/v1/publish"])
        let alice = try phone(directory)
        for _ in 0..<2 {
            do { _ = try await alice.enroll(); XCTFail() }
            catch URLError.timedOut {}
        }
        _ = try await alice.enroll()
        try await alice.publishKeys(clock: SyncTime(Date()))
        let requests = await directory.enrollments
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first, requests.last)
        let batches = try await directory.batches
        XCTAssertEqual(batches.map(\.count), [20, 20, 16])
        XCTAssertTrue(batches.first == batches.dropFirst().first)
        XCTAssertEqual(batches.last?.first?.oneTimeID, 21)
    }

    // MARK: The last-resort bundle

    private let start = Date()
    /// The clock goes on during a test, so the times below are six minutes on either side of a limit.
    private func at(_ hours: Double) -> SyncTime { SyncTime(start + hours * 3_600) }

    /// The IDs in every publication so far: the ordinary bundles, and the last-resort one.
    private func published(_ directory: Directory) async throws -> [[UInt32]] {
        try await directory.bundles.published.map { $0.keys.map(\.oneTimeID) + ($0.lastResort.map { [$0.oneTimeID] } ?? []) }
    }

    private func lastResorts(_ directory: Directory) async throws -> [PublicBundle] {
        try await directory.bundles.published.compactMap(\.lastResort)
    }

    /// Whether the first message of someone new, sealed for this bundle, opens on that phone now. Nothing is saved.
    private func opens(_ bundle: PublicBundle, on phone: Pairing) async throws -> Bool {
        let sender = UUID(), me = try XCTUnwrap(UUID(uuidString: bundle.owner))
        let engine = SignalEngine(id: sender, records: .init(), pins: [me: bundle.identityKey])
        let key = try engine.bootstrap().identityKey
        try engine.establish(bundle)
        let packet = try engine.seal(Data([1]), to: me)
        let records = try await phone.vault.inspect { state, _ in state.records }
        do { return try SignalEngine(id: me, records: records, pins: [sender: key]).open(packet, from: sender) == Data([1]) }
        catch is UnreadablePacket { return false }
    }

    func testALastResortBundleGoesOutAtTheFirstSyncAndEvery48Hours() async throws {
        let directory = Directory(count: 20), alice = try phone(directory)
        let a = try await alice.enroll()
        var sent = try await lastResorts(directory)
        XCTAssertTrue(sent.isEmpty, "Setting up has to work with an older relay")
        try await alice.publishKeys(clock: at(0))
        let body = await directory.bundles.publications.last
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(body)) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["keys", "lastResort"])
        XCTAssertEqual((fields["keys"] as? [Any])?.count, 0)
        for (hours, expected) in [(0.1, [21]), (24, [21]), (47.9, [21]), (48.1, [21, 22]), (96, [21, 22]),
                                  (96.2, [21, 22, 23]), (50, [21, 22, 23])] as [(Double, [UInt32])] {
            for counting in [false, true] { try await alice.publishKeys(counting: counting, clock: at(hours)) }
            sent = try await lastResorts(directory)
            XCTAssertEqual(sent.map(\.oneTimeID), expected, "\(hours)")
            let offered = await directory.bundles.lastResort(of: a.id)
            XCTAssertEqual(offered, sent.last)
        }
        // The clock was a month ahead when the one on offer was made.
        try await alice.publishKeys(clock: at(-700))
        sent = try await lastResorts(directory)
        XCTAssertEqual(sent.count, 4)
    }

    func testALastResortBundleGoesOutOnceNoOtherWaits() async throws {
        let directory = Directory(), alice = try phone(directory)
        let a = try await alice.enroll()
        await directory.fail("/v1/publish")
        do { try await alice.publishKeys(clock: at(0)); XCTFail("Lost answer") } catch URLError.timedOut {}
        var sent = try await published(directory)
        XCTAssertEqual(sent, [Array(1...20), Array(21...36)])
        try await alice.publishKeys(counting: false, clock: at(0))
        sent = try await published(directory)
        XCTAssertEqual(sent, [Array(1...20), Array(21...36), Array(21...36), [37]])
        try await alice.publishKeys(clock: at(48.1))
        sent = try await published(directory)
        XCTAssertEqual(sent.dropFirst(4), [Array(38...53), [54]])
        let offered = await directory.bundles.lastResort(of: a.id)
        XCTAssertEqual(offered?.oneTimeID, 54, "The relay took every one")
    }

    /// Nothing stops another sync from making keys while this one waits for the relay.
    func testALastResortBundleWaitsForKeysMadeMeanwhile() async throws {
        let directory = Directory(count: 20), first = try phone(directory), vault = first.vault
        _ = try await first.enroll()
        let alice = Pairing(vault: vault, relay: try Relay(base: URL(string: "https://test.invalid")!) { request in
            let answer = try await directory.respond(request)
            try await vault.transaction { state in
                guard var account = state.account, account.generation == 0 else { return }
                let engine = SignalEngine(id: account.card.id, records: state.records, pins: [:])
                account.pending = [try engine.bootstrap()]
                account.generation = 1
                state.account = account
                state.records = try engine.records()
            }
            return answer
        })
        try await alice.publishKeys(clock: at(0))
        var sent = try await published(directory)
        XCTAssertEqual(sent, [Array(1...20)], "21 has to go out before any later one")
        try await alice.publishKeys(clock: at(0))
        sent = try await published(directory)
        XCTAssertEqual(sent, [Array(1...20), [21], [22]])
    }

    func testALastResortBundleIsSentAgainAsItWasUntilTheRelayAnswers() async throws {
        let directory = Directory(count: 20), alice = try phone(directory)
        let a = try await alice.enroll()
        for _ in 0..<2 {
            await directory.fail("/v1/publish")
            do { try await alice.publishKeys(clock: at(0)); XCTFail("Lost answer") } catch URLError.timedOut {}
        }
        try await alice.publishKeys(counting: false, clock: at(1))
        try await alice.publishKeys(counting: false, clock: at(1))
        let bodies = await directory.bundles.publications.dropFirst()
        XCTAssertEqual(bodies.count, 3)
        XCTAssertEqual(Set(bodies).count, 1)

        // Others go out before the next one is repeated. The relay would refuse that one for good.
        await directory.fail("/v1/publish")
        do { try await alice.publishKeys(clock: at(48.1)); XCTFail("Lost answer") } catch URLError.timedOut {}
        await directory.setCount(4)
        try await alice.publishKeys(clock: at(49))
        let sent = try await published(directory).dropFirst(4)
        XCTAssertEqual(sent, [[22], Array(23...38), [39]])
        let offered = await directory.bundles.lastResort(of: a.id)
        XCTAssertEqual(offered?.oneTimeID, 39)
        for bundle in try await lastResorts(directory) {
            let isOpen = try await opens(bundle, on: alice)
            XCTAssertTrue(isOpen, "The relay may have given anyone \(bundle.oneTimeID)")
        }
    }

    func testAReplacedLastResortBundleStillOpensFor32Days() async throws {
        let directory = Directory(count: 20), alice = try phone(directory)
        _ = try await alice.enroll()
        for hours in [0, 48.1] { try await alice.publishKeys(clock: at(hours)) }
        let sent = try await lastResorts(directory), first = try XCTUnwrap(sent.first)
        XCTAssertEqual(sent.map(\.oneTimeID), [21, 22])
        for (days, expected) in [(2 + 30.0, true), (2 + 32, true), (2 + 32.01, false)] {
            // Before anything is asked of the relay, so also while none of its answers arrive.
            await directory.fail("/v1/publish")
            do { try await alice.publishKeys(counting: false, clock: at(days * 24)); XCTFail("Lost answer") }
            catch URLError.timedOut {}
            let isOpen = try await opens(first, on: alice)
            XCTAssertEqual(isOpen, expected, "\(days)")
        }
        let later = try await lastResorts(directory).dropFirst()
        XCTAssertEqual(later.map(\.oneTimeID), [22, 23, 23, 23], "The third one is still unanswered")
        for bundle in later {
            let isOpen = try await opens(bundle, on: alice)
            XCTAssertTrue(isOpen, "Nothing has replaced \(bundle.oneTimeID)")
        }
    }

    /// The relay may have taken it at an earlier try, and still give it to people.
    func testARefusedLastResortBundleKeepsItsKeysUntilLongAfterTheNextOne() async throws {
        let directory = Directory(count: 20), alice = try phone(directory)
        _ = try await alice.enroll()
        await directory.fail("/v1/publish")
        do { try await alice.publishKeys(clock: at(0)); XCTFail("Lost answer") } catch URLError.timedOut {}
        let lost = try await lastResorts(directory), refused = try XCTUnwrap(lost.first)
        await directory.refusePublication(with: 409)
        try await alice.publishKeys(clock: at(1))
        await directory.refusePublication(with: 503)
        do { try await alice.publishKeys(clock: at(40 * 24)); XCTFail("Unavailable") } catch Relay.Failure.status(503) {}
        var isOpen = try await opens(refused, on: alice)
        XCTAssertTrue(isOpen, "Nothing has replaced it")
        try await alice.publishKeys(clock: at(40 * 24))
        let sent = try await lastResorts(directory).map(\.oneTimeID)
        XCTAssertEqual(sent, [21, 22])
        for (days, expected) in [(40 + 31.99, true), (40 + 32.01, false)] {
            try await alice.publishKeys(clock: at(days * 24))
            isOpen = try await opens(refused, on: alice)
            XCTAssertEqual(isOpen, expected, "\(days)")
        }
    }

    /// An older relay always answers 400. This phone keeps the keys of whatever it has sent, so it mustn't send one
    /// at every sync. The others go out as usual meanwhile.
    func testARelayThatTakesNoLastResortBundleIsAskedOnceADay() async throws {
        for status in [400, 409] {
            let directory = Directory(), alice = try phone(directory)
            _ = try await alice.enroll()
            if status == 400 { await directory.setOlder(true) } else { await directory.answerLastResort(with: status) }
            var expected: [[UInt32]] = [Array(1...20)]
            for (hours, counted, ids) in [(0.0, 4, [Array(21...36), [37]]), (0.1, 20, []), (0.2, 20, []),
                                          (23.9, 4, [Array(38...53)]), (24.1, 20, [[54]]), (48, 20, []),
                                          (-30, 20, [[55]])] as [(Double, Int, [[UInt32]])] { // The clock was ahead.
                await directory.setCount(counted)
                try await alice.publishKeys(clock: at(hours))
                expected += ids
                let sent = try await published(directory)
                XCTAssertEqual(sent, expected, "\(status) after \(hours) hours")
            }
            await directory.setOlder(false)
            await directory.answerLastResort(with: nil)
            try await alice.publishKeys(clock: at(48.2))
            let sent = try await lastResorts(directory)
            XCTAssertEqual(sent.map(\.oneTimeID), [37, 54, 55, 56], "\(status)")
            for bundle in sent {
                let isOpen = try await opens(bundle, on: alice)
                XCTAssertTrue(isOpen, "\(status)")
            }
            try await alice.publishKeys(clock: at(48.3 + 32 * 24))
            var left: [Bool] = []
            for bundle in sent { left.append(try await opens(bundle, on: alice)) }
            XCTAssertEqual(left, [false, false, false, true], "\(status)")
        }
    }

    func testAComparisonFallsBackToTheirLastResortBundle() async throws {
        let directory = Directory(count: 20), bob = try phone(directory)
        let b = try await bob.enroll()
        /// Whether each claim asked for the last-resort bundle.
        func compare() async throws -> (Card, [Bool]) {
            let other = try phone(directory), card = try await other.enroll()
            try await bob.addFriend(card, name: nil)
            try await other.addFriend(b, name: nil)
            let before = await directory.bundles.claims.count
            let number = try await bob.fingerprint(for: card).number
            var failure: Error?
            do { try await other.verify(b, proof: .number(number)) } catch { failure = error }
            let asked = try await directory.bundles.asked(since: before)
            // The relay refuses anything but these. It would look as if they had no bundle left.
            let bodies = await directory.bundles.claims.dropFirst(before).map { String(decoding: $0, as: UTF8.self) }
            let id = #""id":"\#(b.id.relayID)""#
            XCTAssertEqual(bodies, asked.map { $0 ? #"{\#(id),"lastResort":true}"# : "{\(id)}" })
            if let failure {
                guard case Relay.Failure.status(409) = failure else { throw failure }
                return (card, asked)
            }
            let item = try await other.vault.inspect { state, _ in try XCTUnwrap(state.contacts[b.id]?.outbox.first) }
            try await bob.vault.transaction { state in
                XCTAssertTrue(try state.receiveConfirmation(item.packet, from: card.id, deliveryID: item.deliveryID))
            }
            return (card, asked)
        }
        func isCompared(_ card: Card) async throws -> Bool {
            try await bob.vault.inspect { state, _ in state.compared(by: card.id) }
        }
        for (stocked, offered, older, asked, works) in [(true, false, false, [false], true), (true, false, true, [false], true),
                                                        (false, false, false, [false, true], false),
                                                        (false, true, false, [false, true], true),
                                                        (false, true, false, [false, true], true),
                                                        (false, true, true, [false, true], false)] {
            if !stocked { await directory.useUpKeys(of: b.id) }
            if offered { try await bob.publishKeys(clock: at(0)) }
            await directory.setOlder(older)
            let (card, claims) = try await compare()
            XCTAssertEqual(claims, asked, "\((stocked, offered, older))")
            let arrived = try await isCompared(card)
            XCTAssertEqual(arrived, works, "\((stocked, offered, older))")
        }
    }

    func testAComparisonClaimsANewBundleAfter30DaysWithoutAnAnswer() async throws {
        let directory = Directory(count: 20), bob = try phone(directory), b = try await bob.enroll()
        for (age, answered, claims) in [(tooLongUnanswered, false, [false]), (400 * 86_400, true, [])] as [(TimeInterval, Bool, [Bool])] {
            let alice = try phone(directory), a = try await alice.enroll()
            try await alice.addFriend(b, name: nil)
            try await bob.addFriend(a, name: nil)
            try await alice.vault.startSession(with: bob.vault, age, answered: answered)
            let before = await directory.bundles.claims.count
            try await alice.verify(b, proof: .number(bob.fingerprint(for: a).number))
            let asked = try await directory.bundles.asked(since: before)
            XCTAssertEqual(asked, claims)
            let item = try await alice.vault.inspect { state, _ in try XCTUnwrap(state.contacts[b.id]?.outbox.first) }
            try await bob.vault.transaction { state in
                XCTAssertTrue(try state.receiveConfirmation(item.packet, from: a.id, deliveryID: item.deliveryID))
            }
        }
    }

    func testAComparisonSentAgainClaimsANewBundleAfter30DaysWithoutAnAnswer() async throws {
        let directory = Directory(count: 20), alice = try phone(directory), bob = try phone(directory)
        let a = try await alice.enroll(), b = try await bob.enroll()
        try await alice.addFriend(b, name: nil)
        try await bob.addFriend(a, name: nil)
        var before = await directory.bundles.claims.count
        do { try await alice.resend(b); XCTFail("They were never compared") } catch Pairing.Failure.identityChanged {}
        var asked = try await directory.bundles.asked(since: before)
        XCTAssertEqual(asked, [])
        try await alice.verify(b, proof: .number(bob.fingerprint(for: a).number))
        for (age, claims) in [(tooLongUnanswered, [false]), (3600, [])] as [(TimeInterval, [Bool])] {
            try await alice.vault.startSession(with: bob.vault, age)
            before = await directory.bundles.claims.count
            try await alice.resend(b)
            asked = try await directory.bundles.asked(since: before)
            XCTAssertEqual(asked, claims)
            let item = try await alice.vault.inspect { state, _ in try XCTUnwrap(state.contacts[b.id]?.outbox.last) }
            try await bob.vault.transaction { state in
                XCTAssertTrue(try state.receiveConfirmation(item.packet, from: a.id, deliveryID: item.deliveryID))
            }
        }
    }

    func testSafetyNumberInTwelveGroups() {
        let number = (0..<60).map { String($0 % 10) }.joined()
        let rows = SafetyNumber.rows(number)
        XCTAssertEqual(rows.map(\.count), [4, 4, 4])
        XCTAssertEqual(rows.joined().joined(), number)
        XCTAssertEqual(SafetyNumber.rows("01234 56789\n01234"), [["01234", "56789", "01234"]])
        XCTAssertEqual(SafetyNumber.rows(number, columns: 2).flatMap(\.self), rows.flatMap(\.self))
        XCTAssertEqual(SafetyNumber.message(number), """
            Our Mirage Safety Number:
            01234 56789 01234 56789
            01234 56789 01234 56789
            01234 56789 01234 56789
            """)
    }
}

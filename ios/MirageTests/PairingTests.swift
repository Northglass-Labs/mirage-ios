import Security
import SignalKit
import XCTest
@testable import Mirage

private actor Directory {
    var batches: [[PublicBundle]] = []
    var enrollments: [Data] = []
    var failures: Set<String>
    var rejection: Int?

    init(failures: Set<String> = [], rejection: Int? = nil) {
        self.failures = failures
        self.rejection = rejection
    }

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
            let values = try JSONDecoder().decode([String: [PublicBundle]].self, from: body)
            batches.append(try XCTUnwrap(values["keys"]))
            if failures.remove(path) != nil { throw URLError(.timedOut) }
            return (204, Data())
        case "/v1/count":
            return (200, Data(#"{"count":4}"#.utf8))
        case "/v1/claim":
            let id = try JSONDecoder().decode([String: String].self, from: body)["id"]
            let key = try XCTUnwrap(batches.compactMap(\.first).first { $0.owner == id })
            return (200, try JSONEncoder().encode(key))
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
        let replacement = try SignalEngine(id: b.id, records: SignalRecords(), pins: [:]).bootstrap()
        _ = try await alice.fingerprint(for: Card(id: b.id, identityKey: replacement.identityKey))
        let changed = try await alice.vault.transaction { state in
            XCTAssertFalse(state.records.hasSession(with: b.id))
            return try XCTUnwrap(state.contacts[b.id])
        }
        XCTAssertFalse(changed.canSend)
        XCTAssertTrue(changed.pendingPhotos.isEmpty)
        XCTAssertTrue(changed.changed)
        XCTAssertFalse(changed.localVerified || changed.remoteVerified)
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
            let batches = await directory.batches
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
            let batches = await directory.batches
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
        try await alice.replenish()
        let requests = await directory.enrollments
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first, requests.last)
        let batches = await directory.batches
        XCTAssertEqual(batches.map(\.count), [20, 20, 16])
        XCTAssertTrue(batches.first == batches.dropFirst().first)
        XCTAssertEqual(batches.last?.first?.oneTimeID, 21)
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

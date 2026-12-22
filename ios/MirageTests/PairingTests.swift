import Security
import SignalKit
import XCTest
@testable import Mirage

private actor Directory {
    var batches: [[PublicBundle]] = []
    var enrollments: [Data] = []
    var failures: Set<String>

    init(failures: Set<String> = []) { self.failures = failures }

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
            if failures.remove("expired") != nil { return (401, Data()) }
            if failures.remove(path) != nil { throw URLError(.timedOut) }
            let fields = try JSONDecoder().decode([String: String].self, from: body)
            let id = try XCTUnwrap(fields["id"])
            XCTAssertEqual(id, id.lowercased())
            XCTAssertNotEqual(fields["credential"], fields["invite"])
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
        let a = try await alice.enroll(invite: Data(repeating: 1, count: 32))
        let b = try await bob.enroll(invite: Data(repeating: 2, count: 32))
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
        let a = try await alice.enroll(invite: Data(repeating: 1, count: 32))
        let b = try await bob.enroll(invite: Data(repeating: 2, count: 32))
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
        let a = try await alice.enroll(invite: Data(repeating: 1, count: 32))
        let b = try await bob.enroll(invite: Data(repeating: 2, count: 32))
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
        _ = try await alice.enroll(invite: Data(repeating: 1, count: 32))
        let b = try await bob.enroll(invite: Data(repeating: 2, count: 32))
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

    func testCanCorrectRejectedInvite() async throws {
        let alice = try phone(Directory(failures: ["expired"]))
        do {
            _ = try await alice.enroll(invite: Data(repeating: 0, count: 32))
            XCTFail()
        } catch Relay.Failure.status(401) {}
        _ = try await alice.enroll(invite: Data(repeating: 1, count: 32))
    }

    func testEnrollmentAndPublicationSurviveLostResponses() async throws {
        let directory = Directory(failures: ["/v1/enroll", "/v1/publish"])
        let alice = try phone(directory)
        let invite = Data(repeating: 1, count: 32)
        for _ in 0..<2 {
            do { _ = try await alice.enroll(invite: invite); XCTFail() }
            catch URLError.timedOut {}
        }
        _ = try await alice.enroll(invite: invite)
        try await alice.replenish()
        let requests = await directory.enrollments
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first, requests.last)
        let batches = await directory.batches
        XCTAssertEqual(batches.map(\.count), [20, 20, 16])
        XCTAssertTrue(batches.first == batches.dropFirst().first)
        XCTAssertEqual(batches.last?.first?.oneTimeID, 21)
    }
}

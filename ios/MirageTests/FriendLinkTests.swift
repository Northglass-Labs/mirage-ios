import CryptoKit
import SignalKit
import XCTest
@testable import Mirage

@MainActor
final class FriendLinkTests: XCTestCase {
    private let origin = URL(string: "https://test.invalid")!
    private let issued: Int64 = 1_700_000_000_000
    // Contract example card, bytes E0...FF, issue 1700000000000, expiry 1700086400000.
    private let encoded = "ERERERERQRGBEREREREREQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBeDh4uPk5ebn6Onq6-zt7u_w8fLz9PX29_j5-vv8_f7_AAABi8_laAAAAAGL1QvEAA"
    private var url: URL { URL(string: "https://test.invalid/add#v1." + encoded)! }

    func testLinksFromAFormerAddressStillOpen() throws {
        let new = try XCTUnwrap(URL(string: "https://new.invalid"))
        let link = try FriendLink.parse(url, origins: [new, origin], now: issued)
        XCTAssertEqual(link.issuer.identityKey, Data(repeating: 5, count: 33))
        XCTAssertTrue(try link.url(origin: new).absoluteString.hasPrefix("https://new.invalid/add#"))
        XCTAssertNoThrow(try FriendLink.parse(link.url(origin: new), origins: [new, origin], now: issued))
        XCTAssertThrowsError(try FriendLink.parse(url, origins: [new], now: issued))
        XCTAssertThrowsError(try FriendLink.parse(url, origins: [new, origin], now: issued + 86_400_000))
        XCTAssertThrowsError(try FriendLink.parse(url, origins: [], now: issued))
    }

    func testExactOriginAndExpiry() throws {
        let link = try FriendLink.parse(url, origin: origin, now: issued)
        XCTAssertEqual(link.issuer.id.uuidString, "11111111-1111-4111-8111-111111111111")
        XCTAssertEqual(link.issuer.identityKey, Data(repeating: 5, count: 33))
        XCTAssertTrue(link.challenge == Data(224...255))
        XCTAssertEqual(link.issuedAt, issued)
        XCTAssertEqual(link.expiresAt, issued + 86_400_000)
        XCTAssertNoThrow(try FriendLink.parse(url, origin: origin, now: issued + 86_399_999))
        XCTAssertThrowsError(try FriendLink.parse(url, origin: origin, now: issued + 86_400_000))
        XCTAssertNoThrow(try FriendLink.parse(url, origin: origin, now: issued - 300_000))
        XCTAssertThrowsError(try FriendLink.parse(url, origin: origin, now: issued - 300_001))
        XCTAssertThrowsError(try FriendLink.parse(url, origin: origin, now: .max))

        for prefix in [
            "http://test.invalid/add", "https://test.invalid.attacker.invalid/add", "https://other.invalid/add",
            "https://test.invalid@other.invalid/add", "https://name:pass@test.invalid/add", "https://@test.invalid/add",
            "https://test.invalid:443/add", "https://test.invalid:8443/add", "https://test.invalid:/add",
            "https://test.invalid/%61dd", "https://test.invalid/../add", "https://test.invalid/add/",
            "https://test.invalid/add?", "https://test.invalid/add?v=1&v=1"
        ] {
            let bad = try XCTUnwrap(URL(string: prefix + "#v1." + encoded))
            XCTAssertThrowsError(try FriendLink.parse(bad, origin: origin, now: issued), prefix)
        }
        for base in ["http://test.invalid", "https://test.invalid:443", "https://test.invalid/private"] {
            let badOrigin = try XCTUnwrap(URL(string: base))
            XCTAssertThrowsError(try FriendLink.parse(url, origin: badOrigin, now: issued))
        }
    }

    private func link(tail: some Sequence<UInt8>) throws -> FriendLink {
        var payload = try XCTUnwrap(Data(base64Encoded: encoded.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/") + "=="))
        payload.append(contentsOf: tail)
        let text = payload.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return try FriendLink.parse(try XCTUnwrap(URL(string: "https://test.invalid/add#v1." + text)),
                                    origin: origin, now: issued)
    }

    func testALinkSaysWhoItIsFrom() throws {
        let plain = try FriendLink.parse(url, origin: origin, now: issued)
        XCTAssertNil(plain.username)
        XCTAssertEqual(try plain.url(origin: origin), url, "Without a name nothing changed")
        for name in ["Al", "Zoë", "Maya Chen", "山田 🌙", String(repeating: "é", count: 45)] {
            let link = try FriendLink(issuer: plain.issuer, username: name, now: issued)
            let shared = try link.url(origin: origin)
            let read = try FriendLink.parse(shared, origin: origin, now: issued)
            XCTAssertEqual(read.username, name)
            XCTAssertEqual(read.challenge, link.challenge)
            XCTAssertEqual(read.issuer, link.issuer)

            // Build 9 took whatever follows the fixed part for the name of the person who opens the
            // link, if it was a valid one.
            let text = shared.absoluteString.dropFirst("https://test.invalid/add#v1.".count)
                .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            let bytes = try XCTUnwrap(Data(base64Encoded: text + String(repeating: "=", count: (4 - text.count % 4) % 4)))
            XCTAssertFalse(FriendLink.isValidName(try XCTUnwrap(String(bytes: bytes.dropFirst(97), encoding: .utf8))))
        }
        // A bad one doesn't spoil the link.
        for name in ["", " Al", "A\nB", String(repeating: "A", count: 46), String(repeating: "🏳️", count: 40)] {
            XCTAssertNil(try FriendLink(issuer: plain.issuer, username: name, now: issued).username)
        }
        for bytes in [[1, 0xff], [1] + Array("A\nB".utf8), [1] + Array(repeating: 65, count: 300), [1]] as [[UInt8]] {
            XCTAssertNil(try link(tail: bytes).username)
        }
        XCTAssertEqual(try link(tail: [1] + Array("Al".utf8)).username, "Al")
        XCTAssertNil(try link(tail: Array("Al".utf8)).username, "In Build 9 that was a name for the friend")
    }

    func testOnlyCanonicalFragmentAccepted() throws {
        for fragment in [
            "v2." + encoded, "v1." + encoded + ".v1." + encoded, "v1." + encoded + "==",
            "v1." + encoded.dropLast(), "v1." + encoded.dropLast() + "B",
            "v1." + encoded.replacingOccurrences(of: "-", with: "+"),
            "v1." + encoded.replacingOccurrences(of: "_", with: "/"),
            "v1.%45" + encoded.dropFirst(), "v1." + String(repeating: "x", count: 1024)
        ] {
            let bad = try XCTUnwrap(URL(string: "https://test.invalid/add#" + fragment))
            XCTAssertThrowsError(try FriendLink.parse(bad, origin: origin, now: issued))
        }
    }

    func testRejectsMalformedCardChallengeAndTimes() throws {
        let base64 = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let original = try XCTUnwrap(Data(base64Encoded: base64 + "=="))
        let replacements: [(Range<Int>, Data)] = [
            (16..<17, Data([4])), (17..<49, Data(repeating: 0, count: 32)),
            (49..<81, Data(repeating: 0, count: 32)), (49..<81, Data(repeating: 1, count: 31)),
            (81..<89, Data(repeating: 0xff, count: 8)), (89..<97, Data(repeating: 0, count: 8)),
            (96..<97, Data([1])), (96..<97, Data([0xff])), (89..<97, Data(repeating: 0xff, count: 8))
        ]
        for (range, replacement) in replacements {
            var bytes = original
            bytes.replaceSubrange(range, with: replacement)
            let text = bytes.base64EncodedString().replacingOccurrences(of: "=", with: "")
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            let bad = try XCTUnwrap(URL(string: "https://test.invalid/add#v1." + text))
            XCTAssertThrowsError(try FriendLink.parse(bad, origin: origin, now: issued))
        }
    }

    private let namespace = UUID()

    override func tearDown() async throws {
        DeviceKey(account: namespace.uuidString).rollbackCreation()
        try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: namespace.uuidString))
    }

    private func phone() async throws -> Pairing {
        let vault = try Vault(namespace: namespace)
        let relay = try Relay(base: origin) { _ in throw URLError(.notConnectedToInternet) }
        try await vault.transaction { state in
            let id = UUID(), engine = SignalEngine(id: id, records: state.records, pins: [:])
            let card = Card(id: id, identityKey: try engine.bootstrap().identityKey)
            state.records = try engine.records()
            state.account = Account(card: card, credential: Data(repeating: 2, count: 32), pending: [])
        }
        return Pairing(vault: vault, relay: relay)
    }

    func testIssuePersistsOnlyDigestAndMetadataBeforeReturning() async throws {
        let pairing = try await phone()
        try await pairing.setUsername("  Avery ")
        let shared = try await pairing.issueLink(now: issued, note: "  Private note  ")
        let link = try FriendLink.parse(shared, origin: origin, now: issued)
        let relaunched = try Vault(namespace: namespace)
        let state = try await relaunched.inspect { state, _ in state }
        let invite = try XCTUnwrap(state.friendInvites?.values.first)
        XCTAssertEqual(invite.issuer, try state.enrolled().card)
        XCTAssertEqual(link.issuer, invite.issuer)
        XCTAssertEqual(invite.issuedAt, issued)
        XCTAssertEqual(invite.expiresAt, issued + 86_400_000)
        XCTAssertEqual(invite.label, "Private note")
        XCTAssertEqual(invite.challengeDigest, Data(SHA256.hash(data: link.challenge)))
        let bytes = try PropertyListEncoder().encode(state)
        XCTAssertNil(bytes.range(of: link.challenge))
        XCTAssertNil(bytes.range(of: Data(shared.absoluteString.utf8)))
        XCTAssertEqual(link.username, "Avery", "The note stays on this phone")
        XCTAssertTrue(state.contacts.isEmpty)
    }

    func testNoLinkOnFailedCommit() async throws {
        let pairing = try await phone()
        let failing = try Vault(namespace: namespace, replace: { _, _ in throw CocoaError(.fileWriteOutOfSpace) })
        do {
            _ = try await Pairing(vault: failing, relay: pairing.relay).issueLink(now: issued)
            XCTFail("Returned an invitation despite a failed write")
        } catch CocoaError.fileWriteOutOfSpace {}
        let count = try await pairing.vault.inspect { state, _ in state.friendInvites?.count ?? 0 }
        XCTAssertEqual(count, 0)
    }

    func testPreviewRejectsSelfAndUnenrolledAccountsWithoutMutations() async throws {
        let pairing = try await phone()
        let own = try await pairing.issueLink(now: issued)
        do {
            _ = try await pairing.previewLink(own, now: issued)
            XCTFail("Preview accepted own link")
        } catch Pairing.Failure.invalidInvite {}
        let preview = try await pairing.previewLink(url, now: issued)
        XCTAssertEqual(preview.issuer.id.uuidString, "11111111-1111-4111-8111-111111111111")
        try await pairing.vault.transaction { state in
            XCTAssertTrue(state.contacts.isEmpty)
            XCTAssertEqual(state.friendInvites?.count, 1)
            XCTAssertNil(state.pendingFriendRequests)
            state.account?.enrollmentPending = true
        }
        do {
            _ = try await pairing.previewLink(url, now: issued)
            XCTFail("Preview during enrollment")
        } catch Pairing.Failure.notReady {}
        do {
            _ = try await pairing.issueLink(now: issued)
            XCTFail("Issued during enrollment")
        } catch Pairing.Failure.notReady {}
    }

    func testPreviewCannotReplaceOrResumeAPin() async throws {
        let pairing = try await phone()
        let issuer = try FriendLink.parse(url, origin: origin, now: issued).issuer
        let other = try SignalEngine(id: issuer.id, records: .init(), pins: [:]).bootstrap()
        let replacement = Card(id: issuer.id, identityKey: other.identityKey)
        for pin in [Contact(card: replacement), Contact(card: issuer, changed: true)] {
            try await pairing.vault.transaction { $0.contacts[issuer.id] = pin }
            do {
                _ = try await pairing.previewLink(url, now: issued)
                XCTFail("Accepted a conflicting or suspended identity")
            } catch Pairing.Failure.identityChanged {}
            let after = try await pairing.vault.inspect { state, _ in state.contacts[issuer.id] }
            XCTAssertEqual(after?.card, pin.card)
            XCTAssertEqual(after?.changed, pin.changed)
            XCTAssertEqual(after?.suspensionGeneration, pin.suspensionGeneration)
        }
    }

    func testNoLinkFromInsecureOrUnconfiguredRelay() async throws {
        let pairing = try await phone()
        for base in ["http://127.0.0.1:8787", "https://unconfigured.invalid", "https://test.invalid:443"] {
            do {
                let relay = try Relay(base: XCTUnwrap(URL(string: base))) { _ in throw URLError(.badURL) }
                _ = try await Pairing(vault: pairing.vault, relay: relay).issueLink(now: issued)
                XCTFail("Returned an unusable link")
            } catch Relay.Failure.invalidEndpoint {}
        }
        let count = try await pairing.vault.inspect { state, _ in state.friendInvites?.count ?? 0 }
        XCTAssertEqual(count, 0)
    }

    func testInvalidIssueTimeAndLabel() async throws {
        let pairing = try await phone()
        for time in [Int64(-1), .max] {
            do {
                _ = try await pairing.issueLink(now: time)
                XCTFail("Invalid issue time")
            } catch Pairing.Failure.invalidInvite {}
        }
        do {
            _ = try await pairing.issueLink(now: issued, note: String(repeating: "A", count: 46))
            XCTFail("Oversized note")
        } catch Pairing.Failure.invalidInvite {}
    }

    func testNinthActiveLinkFailsUntilCancellationOrExpiry() async throws {
        let pairing = try await phone()
        var challenges: Set<Data> = []
        for _ in 0..<8 {
            let shared = try await pairing.issueLink(now: issued)
            let link = try FriendLink.parse(shared, origin: origin, now: issued)
            XCTAssertTrue(challenges.insert(link.challenge).inserted)
        }
        do {
            _ = try await pairing.issueLink(now: issued + 86_399_999)
            XCTFail("Exceeded eight active invitations")
        } catch Pairing.Failure.linkLimit {}
        let ids = try await pairing.vault.inspect { state, _ in Set(try XCTUnwrap(state.friendInvites).keys) }
        let id = try XCTUnwrap(ids.first)
        try await pairing.cancelLink(id: id, now: issued + 1)
        _ = try await pairing.issueLink(now: issued + 1)
        let active = try await pairing.vault.inspect { state, _ in Set(try XCTUnwrap(state.friendInvites).keys) }
        XCTAssertEqual(active.count, 8)
        XCTAssertEqual(ids.intersection(active), ids.subtracting([id]))
        _ = try await pairing.issueLink(now: issued + 86_400_000)
        let count = try await pairing.vault.inspect { state, _ in state.friendInvites?.count }
        XCTAssertEqual(count, 2)
    }

    private func outstanding(_ pairing: Pairing) async throws -> FriendInvite {
        _ = try await pairing.issueLink(now: issued)
        let requester = try FriendLink.parse(url, origin: origin, now: issued).issuer
        return try await pairing.vault.transaction { state in
            let invite = try XCTUnwrap(state.friendInvites?.values.first)
            let contact = Contact(card: requester)
            state.contacts[requester.id] = contact
            let request = PendingFriendRequest(id: UUID(), inviteID: invite.id, issuer: invite.issuer,
                                               requester: requester, peerGeneration: contact.suspensionGeneration,
                                               challengeDigest: invite.challengeDigest, issuedAt: invite.issuedAt,
                                               expiresAt: invite.expiresAt, name: "Alice")
            state.pendingFriendRequests = [request.id: request]
            return invite
        }
    }

    func testClockCorrectionAndAnotherCancellationDoNotRevokeALiveRequest() async throws {
        let pairing = try await phone()
        let first = try await outstanding(pairing)
        _ = try await pairing.issueLink(now: issued - 300_001)
        let ids = try await pairing.vault.inspect { state, _ in Set(try XCTUnwrap(state.friendInvites).keys) }
        let second = try XCTUnwrap(ids.first { $0 != first.id })
        try await pairing.cancelLink(id: second, now: issued)
        try await pairing.vault.inspect { state, _ in
            XCTAssertEqual(state.friendInvites?.count, 1)
            XCTAssertEqual(state.pendingFriendRequests?.values.first?.inviteID, first.id)
        }
    }

    func testCancelAfterRelaunchRevokesOutstandingRequest() async throws {
        let pairing = try await phone()
        let invite = try await outstanding(pairing)
        let relaunched = Pairing(vault: try Vault(namespace: namespace), relay: pairing.relay)
        let count = try await relaunched.vault.inspect { state, _ in state.pendingFriendRequests?.count }
        XCTAssertEqual(count, 1)
        try await relaunched.cancelLink(id: invite.id, now: issued + 1)
        try await assertRevoked(relaunched.vault)
    }

    func testStartupAndOfflineSyncPruneExpiredRequests() async throws {
        let pairing = try await phone()
        let invite = try await outstanding(pairing)
        let expiry = Date(timeIntervalSince1970: Double(invite.expiresAt) / 1000)
        let relaunched = try Vault(namespace: namespace)
        let session = Session(vault: relaunched, relay: pairing.relay, camera: Camera(), wall: { expiry })
        await session.refresh()
        try await assertRevoked(relaunched)
        _ = try await outstanding(session.pairing)
        do {
            try await session.exchange.sync(now: expiry)
            XCTFail("Expected offline sync")
        } catch URLError.notConnectedToInternet {}
        try await assertRevoked(relaunched)
    }

    func testChangingOnlyCredentialRevokesLiveInviteAndIncomingRequest() async throws {
        let pairing = try await phone()
        _ = try await outstanding(pairing)
        _ = try await pairing.issueLink(now: issued)
        try await pairing.vault.transaction { state in
            XCTAssertEqual(state.friendInvites?.count, 2)
            XCTAssertEqual(state.pendingFriendRequests?.count, 1)
            let old = try state.enrolled()
            let next = Data(repeating: 0x42, count: 32)
            XCTAssertNotEqual(next, old.credential)
            state.account = Account(card: old.card, credential: next, pending: old.pending,
                                    generation: old.generation)
        }
        try await assertRevoked(Vault(namespace: namespace))
    }

    func testReplacingAccountWithSameIDRevokesOutstandingRequests() async throws {
        let pairing = try await phone()
        let invite = try await outstanding(pairing)
        let other = try FriendLink.parse(url, origin: origin, now: issued).issuer
        try await pairing.vault.transaction { state in
            let replacement = Card(id: invite.issuer.id, identityKey: other.identityKey)
            state.account = Account(card: replacement, credential: Data([3]), pending: [])
        }
        try await assertRevoked(pairing.vault)
    }

    private func assertRevoked(_ vault: Vault) async throws {
        try await vault.inspect { state, _ in
            XCTAssertTrue(state.friendInvites?.isEmpty ?? true)
            XCTAssertTrue(state.pendingFriendRequests?.isEmpty ?? true)
            XCTAssertFalse(state.contacts.values.contains { $0.isFriend })
        }
    }
}

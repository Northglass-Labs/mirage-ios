import SignalKit
import XCTest
@testable import Mirage

private actor KeyDirectory {
    var bundles: [String: [PublicBundle]] = [:]

    func publish(_ keys: [PublicBundle]) {
        for key in keys { bundles[key.owner, default: []].append(key) }
    }

    func claim(_ request: URLRequest) throws -> (Int, Data) {
        XCTAssertEqual(request.url?.path, "/v1/claim")
        let target = try JSONDecoder().decode(Pairing.Device.self, from: XCTUnwrap(request.httpBody))
        guard bundles[target.id]?.isEmpty == false else { throw URLError(.resourceUnavailable) }
        return (200, try JSONEncoder().encode(bundles[target.id]?.removeFirst()))
    }
}

@MainActor
final class FriendConsentTests: XCTestCase {
    private let directory = KeyDirectory()
    private let base = URL(string: "https://fixture.invalid")!
    private var namespaces: [UUID] = []
    private var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    override func tearDown() async throws {
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: id.uuidString))
        }
    }

    private func phone() async throws -> GroupPhone {
        let id = UUID()
        namespaces.append(id)
        let engine = SignalEngine(id: id, records: .init(), pins: [:])
        let keys = try (0..<4).map { _ in try engine.bootstrap() }
        await directory.publish(keys)
        let card = Card(id: id, identityKey: keys[0].identityKey)
        let vault = try Vault(namespace: id), records = try engine.records()
        try await vault.transaction { state in
            state.account = Account(card: card, credential: Data(repeating: 1, count: 32), pending: [])
            state.records = records
        }
        let relay = try Relay(base: base) { [directory] in try await directory.claim($0) }
        return GroupPhone(namespace: id, card: card, vault: vault, relay: relay)
    }

    private func pairing(_ phone: GroupPhone) throws -> Pairing {
        // Reopen at every step to exercise crash recovery.
        Pairing(vault: try Vault(namespace: phone.namespace), relay: phone.relay)
    }

    private func issue(_ issuer: GroupPhone, age: Int64 = 0) async throws -> FriendLink {
        let url = try await pairing(issuer).issueLink(now: now - age, note: "School")
        return try FriendLink.parse(url, origin: base, now: now)
    }

    private func outgoing(_ phone: GroupPhone) async throws -> FriendDelivery {
        try await pairing(phone).vault.inspect { state, _ in
            XCTAssertEqual(state.friendOutbox.count, 1)
            return try XCTUnwrap(state.friendOutbox.values.first)
        }
    }

    private func receive(_ item: FriendDelivery, from sender: GroupPhone, at recipient: GroupPhone,
                         time: Int64? = nil) async throws -> Bool {
        let stamp = time ?? now
        return try await pairing(recipient).vault.transaction { state in
            try state.receiveFriendControl(item.packet, from: sender.id, delivery: item.deliveryID,
                                           expiry: item.expiresAt, now: stamp)
        }
    }

    func testOneClaimantWins() async throws {
        let issuer = try await phone(), a = try await phone(), b = try await phone()
        let link = try await issue(issuer)
        try await pairing(a).request(link, name: "  Anna  ")
        try await pairing(a).request(link, name: "Repeat")
        try await pairing(b).request(link, name: "Beth")
        let first = try await outgoing(a), second = try await outgoing(b)
        let claimed = try await receive(first, from: a, at: issuer)
        XCTAssertTrue(claimed)
        let duplicate = try await receive(first, from: a, at: issuer)
        XCTAssertTrue(duplicate)
        let displaced = try await receive(second, from: b, at: issuer)
        XCTAssertFalse(displaced)
        let state = try await issuer.state()
        XCTAssertEqual(state.pendingFriendRequests?.count, 1)
        let request = try XCTUnwrap(state.pendingFriendRequests?.values.first)
        XCTAssertEqual(request.requester, a.card)
        XCTAssertEqual(request.name, "Anna")
        XCTAssertEqual(request.expiresAt, link.expiresAt)
        XCTAssertEqual(state.friendInvites?[try XCTUnwrap(request.inviteID)]?.label, "School")
        XCTAssertEqual(state.contacts[a.id]?.isFriend, false)
        XCTAssertEqual(state.contacts[a.id]?.canSend, false)
        XCTAssertNil(state.contacts[b.id])
        XCTAssertFalse(state.records.hasSession(with: b.id))
        let requester = try await a.state()
        XCTAssertEqual(requester.contacts[issuer.id]?.canSend, false)
        XCTAssertNil(first.packet.bytes.range(of: link.challenge))
        XCTAssertNil(first.packet.bytes.range(of: Data("Anna".utf8)))
        XCTAssertNil(try PropertyListEncoder().encode(requester).range(of: link.challenge))
    }

    private func start(_ issuer: GroupPhone, _ requester: GroupPhone,
                       age: Int64 = 0) async throws -> (FriendDelivery, UUID) {
        let link = try await issue(issuer, age: age)
        try await pairing(requester).request(link, name: "Luc")
        let item = try await outgoing(requester)
        let claimed = try await receive(item, from: requester, at: issuer)
        XCTAssertTrue(claimed)
        let state = try await issuer.state()
        let reviewID = try XCTUnwrap(state.pendingFriendRequests?[item.requestID]?.reviewID)
        return (item, reviewID)
    }

    func testApprovalReceiptAndIndependentLocalComparisonAcrossRestarts() async throws {
        let a = try await phone(), b = try await phone()
        let (_, reviewID) = try await start(a, b)
        try await pairing(a).decide(reviewID, approve: true)
        let before = try await a.state()
        XCTAssertEqual(before.contacts[b.id]?.canSend, true, "They can be written to at once")
        XCTAssertTrue(before.awaitsFriendConfirmation(b.id), "But nothing overtakes the approval")
        XCTAssertTrue(before.pendingFriendRequests?.isEmpty == true)
        XCTAssertTrue(before.friendInvites?.isEmpty == true)
        let acceptance = try await outgoing(a)
        for _ in 0..<2 {
            let delivered = try await receive(acceptance, from: a, at: b)
            XCTAssertTrue(delivered)
        }
        let ack = try await outgoing(b)
        XCTAssertEqual(ack.expiresAt, acceptance.expiresAt)
        let accepted = try await b.state()
        let linked = try XCTUnwrap(accepted.contacts[a.id])
        XCTAssertFalse(linked.comparedLocally)
        XCTAssertTrue(linked.canSend)
        XCTAssertTrue(linked.connectedByLink)
        XCTAssertFalse(linked.remoteVerified || linked.localVerified)
        XCTAssertEqual(accepted.receipts[.delivery(sender: a.id, id: acceptance.deliveryID)], ack.expiresAt)
        XCTAssertTrue(accepted.history.isEmpty)
        let received = try await receive(ack, from: b, at: a)
        XCTAssertTrue(received)
        let connected = try await a.state()
        XCTAssertEqual(connected.contacts[b.id]?.canSend, true)
        XCTAssertEqual(connected.contacts[b.id]?.comparedLocally, false)
        XCTAssertTrue(connected.friendOutbox.isEmpty)
        _ = try await a.exchange.sendText("Hello", to: b.id, expectedPolicy: .initial)
        let number = try await pairing(a).fingerprint(for: b.card).number
        try await pairing(a).verify(b.card, proof: .number(number))
        let compared = try await a.state()
        XCTAssertEqual(compared.contacts[b.id]?.comparedLocally, true)
        XCTAssertEqual(compared.contacts[b.id]?.connectedByLink, true)
        XCTAssertEqual(compared.contacts[b.id]?.canSend, true)
        try await a.vault.transaction { state in
            state.suspend(b.id)
            XCTAssertEqual(state.contacts[b.id]?.comparedLocally, false)
            XCTAssertEqual(state.contacts[b.id]?.connectedByLink, false)
            XCTAssertEqual(state.contacts[b.id]?.canSend, false)
        }
    }

    func testApprovedNameStaysWithTheFriend() async throws {
        let a = try await phone(), b = try await phone()
        let (_, reviewID) = try await start(a, b)
        try await pairing(a).decide(reviewID, approve: true)
        let acceptance = try await outgoing(a)
        _ = try await receive(acceptance, from: a, at: b)
        let ack = try await outgoing(b)
        _ = try await receive(ack, from: b, at: a)
        var inbox = Inbox(try await a.state())
        XCTAssertEqual(inbox.friends.map(\.name), ["Luc"])
        let time = now
        try await b.vault.transaction { $0.finishFriendDelivery(ack, uploaded: true, now: time) }

        // A nickname outlasts what they call themselves.
        try await a.vault.transaction { $0.friendNames = [b.id: "My Luc"] }
        let link = try await issue(a)
        try await pairing(b).request(link, name: "Other")
        let again = try await outgoing(b)
        _ = try await receive(again, from: b, at: a)
        let request = try await a.state().pendingFriendRequests?[again.requestID]
        try await pairing(a).decide(try XCTUnwrap(request?.reviewID), approve: true)
        inbox = Inbox(try await a.state())
        XCTAssertEqual(inbox.friends.map(\.name), ["My Luc"])
        XCTAssertEqual(inbox.friends.map(\.username), ["Other"])
    }

    func testSomeoneNewCannotPassForAFriend() async throws {
        let a = try await phone(), b = try await phone(), friend = UUID()
        _ = try await start(a, b)
        var state = try await a.state()
        XCTAssertNil(FriendRequests(state).incoming.first?.suffix)
        state.contacts[friend] = Contact(card: Card(id: friend, identityKey: a.card.identityKey), isFriend: true)
        for (name, nickname) in [("Luc", nil), ("LÚC", nil), ("Someone", "luc")] {
            state.usernames = [friend: Username(name: name, at: 2), b.id: Username(name: "Luc", at: 2)]
            state.friendNames = nickname.map { [friend: $0] }
            let review = try XCTUnwrap(FriendRequests(state).incoming.first)
            XCTAssertEqual(review.name, "Luc")
            XCTAssertEqual(review.suffix, String(b.id.uuidString.prefix(6)), name)
        }
        state.friendNames = [friend: "Someone else"]
        XCTAssertNil(FriendRequests(state).incoming.first?.suffix, "They show under the nickname")
    }

    func testDeclinedNameIsNotKept() async throws {
        let a = try await phone(), b = try await phone()
        let (_, reviewID) = try await start(a, b)
        try await pairing(a).decide(reviewID, approve: false)
        let state = try await a.state()
        XCTAssertNil(state.name(of: b.id))
    }

    func testTimelyAcceptanceCanFinishAfterLinkExpiryWithoutExtendingReceiptWindow() async throws {
        let a = try await phone(), b = try await phone()
        let (add, reviewID) = try await start(a, b, age: 86_300_000)
        try await pairing(a).decide(reviewID, approve: true)
        let acceptance = try await outgoing(a)
        let late = add.expiresAt + 1
        for phone in [a, b] {
            try await phone.vault.transaction { state in
                state.pruneFriendLinks(now: late)
                XCTAssertTrue(state.pendingFriendRequests?.isEmpty == true)
            }
        }
        let accepted = try await receive(acceptance, from: a, at: b, time: late)
        XCTAssertTrue(accepted)
        let ack = try await outgoing(b)
        XCTAssertEqual(ack.expiresAt, acceptance.expiresAt)
        let tooLate = try await receive(ack, from: b, at: a, time: ack.expiresAt)
        XCTAssertFalse(tooLate)
        let inTime = try await receive(ack, from: b, at: a, time: ack.expiresAt - 1)
        XCTAssertTrue(inTime)
    }

    func testAnApprovalThatNobodyConfirmsEndsTheConnection() async throws {
        for older in [false, true] {
            let a = try await phone(), b = try await phone()
            let (_, reviewID) = try await start(a, b)
            let grant = UUID()
            if older { try await a.vault.transaction { 
                $0.contacts[b.id]?.linkConsent = grant
                $0.contacts[b.id]?.isFriend = true
            } }
            try await pairing(a).decide(reviewID, approve: true)
            let approval = try await outgoing(a)
            let sent = try await a.exchange.sendText("Hello", to: b.id, expectedPolicy: .initial)
            let stamp = now, before = UUID()
            try await a.vault.transaction { state in
                // From a friendship that ended earlier.
                state.record(.text("Old"), id: before, peer: b.id, issuedAt: stamp - 3_600_000, outgoing: true, policy: nil)
                state.history[before]?.status = .sent
                state.finishFriendDelivery(approval, uploaded: true, now: stamp)
                XCTAssertFalse(state.awaitsFriendConfirmation(b.id), "The text follows the approval")
                if let item = state.contacts[b.id]?.outbox.first { state.finish(item, peer: b.id, status: .sent) }
                state.pruneFriendLinks(now: approval.expiresAt - 1)
                XCTAssertEqual(state.contacts[b.id]?.canSend, true)
                XCTAssertEqual(state.history[sent]?.status, .sent)
                state.pruneFriendLinks(now: approval.expiresAt)
            }
            let state = try await a.state()
            let friend = try XCTUnwrap(Inbox(state).friends.first)
            XCTAssertEqual(friend.canSend, older, "What an earlier link gave them stays")
            XCTAssertEqual(friend.unconfirmed, !older)
            XCTAssertEqual(state.history[sent]?.status, older ? .sent : .failed)
            XCTAssertEqual(state.history[before]?.status, .sent)
            guard !older else { continue }
            XCTAssertEqual(friend.state, "Hasn’t connected")

            // A new invite makes up for it.
            let link = try await issue(a)
            try await b.vault.transaction { state in
                state.friendOutbox = [:]
                state.pendingFriendRequests = [:]
            }
            try await pairing(b).request(link, name: "Luc")
            let again = try await outgoing(b)
            let claimed = try await receive(again, from: b, at: a)
            XCTAssertTrue(claimed)
            let review = try await a.state().pendingFriendRequests?[again.requestID]?.reviewID
            try await pairing(a).decide(XCTUnwrap(review), approve: true)
            let renewed = try await a.state()
            let back = try XCTUnwrap(Inbox(renewed).friends.first)
            XCTAssertTrue(back.canSend)
            XCTAssertFalse(back.unconfirmed)
        }
    }

    func testAnApprovalTheRelayRefusesEndsTheConnection() async throws {
        let a = try await phone(), b = try await phone()
        let (_, reviewID) = try await start(a, b)
        try await pairing(a).decide(reviewID, approve: true)
        let approval = try await outgoing(a)
        let sent = try await a.exchange.sendText("Hello", to: b.id, expectedPolicy: .initial)
        let stamp = now
        try await a.vault.transaction { $0.finishFriendDelivery(approval, uploaded: false, now: stamp) }
        let state = try await a.state()
        XCTAssertEqual(Inbox(state).friends.map(\.state), ["Hasn’t connected"])
        XCTAssertEqual(state.history[sent]?.status, .failed)
        XCTAssertEqual(state.contacts[b.id]?.outbox.isEmpty, true)
    }

    func testAnApprovalFromBuild9OpensTheChatAfterTheUpdate() async throws {
        let a = try await phone(), b = try await phone()
        let (_, reviewID) = try await start(a, b)
        try await pairing(a).decide(reviewID, approve: true)
        let stamp = now
        try await a.vault.transaction { state in
            state.contacts[b.id]?.linkConsent = nil
            state.pruneFriendLinks(now: stamp)
            XCTAssertEqual(state.contacts[b.id]?.canSend, true)
        }
    }

    func testDeclineAndCancellationConsumeTheClaim() async throws {
        for cancel in [true, false] {
            let a = try await phone(), b = try await phone()
            let (add, reviewID) = try await start(a, b)
            if cancel {
                let state = try await a.state()
                try await pairing(a).cancelLink(id: XCTUnwrap(state.friendInvites?.keys.first), now: now)
            } else {
                try await pairing(a).decide(reviewID, approve: false)
                let refusal = try await outgoing(a)
                let delivered = try await receive(refusal, from: a, at: b)
                XCTAssertTrue(delivered)
                let declined = try await b.state()
                XCTAssertTrue(declined.pendingFriendRequests?.isEmpty == true)
                XCTAssertTrue(declined.friendOutbox.isEmpty)
            }
            _ = try await receive(add, from: b, at: a)
            let state = try await a.state()
            XCTAssertTrue(state.friendInvites?.isEmpty == true)
            XCTAssertTrue(state.pendingFriendRequests?.isEmpty == true)
            XCTAssertEqual(state.contacts[b.id]?.isFriend, false)
            do {
                try await pairing(a).decide(reviewID, approve: true)
                XCTFail("A revoked request was approved")
            } catch Pairing.Failure.invalidInvite {}
        }
    }

    func testDeclinedLinkCannotBePreviewedAgain() async throws {
        let a = try await phone(), b = try await phone()
        let link = try await issue(a), url = try link.url(origin: base)
        try await pairing(b).request(link, name: "Sam")
        _ = try await pairing(b).previewLink(url, now: now)
        let ask = try await outgoing(b)
        _ = try await receive(ask, from: b, at: a)
        let pending = try await a.state()
        let review = try XCTUnwrap(pending.pendingFriendRequests?[ask.requestID]?.reviewID)
        try await pairing(a).decide(review, approve: false)
        let refusal = try await outgoing(a)
        let received = try await receive(refusal, from: a, at: b)
        XCTAssertTrue(received)
        do {
            _ = try await pairing(b).previewLink(url, now: now)
            XCTFail("A declined link should be unavailable before Add")
        } catch Pairing.Failure.invalidInvite {}
    }

    func testInvalidNameDoesNotStartAClaim() async throws {
        let a = try await phone(), b = try await phone()
        let link = try await issue(a)
        for name in ["  ", "x\ny", String(repeating: "é", count: 46)] {
            do {
                try await pairing(b).request(link, name: name)
                XCTFail("Invalid name")
            } catch Pairing.Failure.invalidInvite {}
        }
        let state = try await b.state()
        XCTAssertTrue(state.contacts.isEmpty)
        XCTAssertTrue(state.friendOutbox.isEmpty)
        XCTAssertFalse(state.records.hasSession(with: a.id))
    }

    func testSuspensionDuringClaimAndAfterApprovalCannotBeUndone() async throws {
        let a = try await phone(), b = try await phone()
        let link = try await issue(a)
        try await b.vault.transaction { $0.observe(a.card) }
        let relay = try Relay(base: base) { [directory] request in
            try await b.vault.transaction { state in
                state.suspend(a.id)
                state.contacts[a.id]?.changed = false
            }
            return try await directory.claim(request)
        }
        do {
            try await Pairing(vault: b.vault, relay: relay).request(link, name: "B")
            XCTFail("A stale Add survived a generation change")
        } catch Pairing.Failure.identityChanged {}
        let unchanged = try await b.state()
        XCTAssertFalse(unchanged.records.hasSession(with: a.id))
        XCTAssertTrue(unchanged.friendOutbox.isEmpty)
        let (_, reviewID) = try await start(a, b)
        try await pairing(a).decide(reviewID, approve: true)
        let approval = try await outgoing(a)
        let accepted = try await receive(approval, from: a, at: b)
        XCTAssertTrue(accepted)
        let receipt = try await outgoing(b)
        try await a.vault.transaction { $0.suspend(b.id) }
        let result = try await receive(receipt, from: b, at: a)
        XCTAssertFalse(result)
        let blocked = try await a.state()
        XCTAssertEqual(blocked.contacts[b.id]?.changed, true)
        XCTAssertEqual(blocked.contacts[b.id]?.canSend, false)
        XCTAssertTrue(blocked.friendOutbox.isEmpty)
    }

    func testSimultaneousCrossedRequestsKeepTheirOwnSessionsAndApprovals() async throws {
        let a = try await phone(), b = try await phone()
        let left = try await issue(a), right = try await issue(b)
        try await pairing(a).request(right, name: "Alice")
        try await pairing(b).request(left, name: "Bob")
        let askA = try await outgoing(b), askB = try await outgoing(a)
        for (item, sender, recipient) in [(askA, b, a), (askB, a, b)] {
            let delivered = try await receive(item, from: sender, at: recipient)
            XCTAssertTrue(delivered)
            let state = try await recipient.state()
            XCTAssertEqual(state.pendingFriendRequests?.count, 2)
            XCTAssertEqual(state.contacts[sender.id]?.canSend, false)
            try await recipient.vault.transaction { $0.friendOutbox[item == askA ? askB.deliveryID : askA.deliveryID] = nil }
            let reviewID = try XCTUnwrap(state.pendingFriendRequests?[item.requestID]?.reviewID)
            try await pairing(recipient).decide(reviewID, approve: true)
        }
        let answerA = try await outgoing(a), answerB = try await outgoing(b)
        for (item, sender, recipient) in [(answerA, a, b), (answerB, b, a)] {
            let delivered = try await receive(item, from: sender, at: recipient)
            XCTAssertTrue(delivered)
            try await sender.vault.transaction { $0.friendOutbox[item.deliveryID] = nil }
        }
        for (sender, recipient) in [(a, b), (b, a)] {
            let ack = try await outgoing(sender)
            let delivered = try await receive(ack, from: sender, at: recipient)
            XCTAssertTrue(delivered)
            let state = try await recipient.state()
            XCTAssertEqual(state.contacts.count, 1)
            XCTAssertEqual(state.contacts[sender.id]?.canSend, true)
            XCTAssertTrue(state.pendingFriendRequests?.isEmpty == true)
        }
    }

    func testGroupPinAndExistingSessionSurviveUnrelatedRequestsAndOldConfirmation() async throws {
        let a = try await phone(), b = try await phone()
        let group = UUID()
        let roster = GroupAudience(id: group, revision: 1, members: [a.card, b.card].map {
            GroupMember(card: $0, period: UUID())
        }, policy: .initial)
        for (phone, other) in [(a, b), (b, a)] {
            try await phone.vault.transaction { state in
                state.observe(other.card)
                state.groups[group] = GroupState(title: "School", creator: a.id, roster: roster)
                let check = try state.groupProof(for: other.card, in: group)
                state.groups[group]?.proofs = [check, check.reversed]
            }
        }
        let (_, reviewID) = try await start(a, b)
        try await pairing(a).decide(reviewID, approve: false)
        let refusal = try await outgoing(a)
        _ = try await receive(refusal, from: a, at: b)
        let next = try await issue(a)
        let offline = try Relay(base: base) { _ in throw URLError(.notConnectedToInternet) }
        try await Pairing(vault: b.vault, relay: offline).request(next, name: "B")
        let ask = try await outgoing(b)
        let claimed = try await receive(ask, from: b, at: a)
        XCTAssertTrue(claimed)
        let previous = try await b.state()
        let engine = SignalEngine(id: b.id, records: previous.records, pins: [a.id: a.card.identityKey])
        let stamp = now, delivery = UUID()
        let legacy = ChatPacket(version: 1, deliveryID: delivery, senderID: b.id, recipientID: a.id,
                                issuedAt: stamp, expiresAt: stamp + 86_400_000,
                                payload: .confirmation(senderKey: b.card.identityKey, recipientKey: a.card.identityKey))
        let packet = try engine.seal(JSONEncoder().encode(legacy), to: a.id)
        try await a.vault.transaction { state in
            XCTAssertFalse(try state.receiveFriendControl(packet, from: b.id, delivery: delivery,
                                                         expiry: legacy.expiresAt, now: stamp))
            XCTAssertFalse(try state.receiveConfirmation(packet, from: b.id, deliveryID: delivery))
            XCTAssertTrue(state.canMessage(b.id, in: .group(group)))
            XCTAssertEqual(state.groups[group]?.proofs.count, 2)
            XCTAssertFalse(state.canMessage(b.id, in: .direct(b.id)))
            XCTAssertEqual(state.contacts[b.id]?.isFriend, false)
        }
    }

    func testInvalidSignalPayloadsAndWrongRoutingNeverConsumeTheInviteOrSession() async throws {
        let a = try await phone(), b = try await phone()
        let link = try await issue(a)
        try await pairing(b).request(link, name: "B")
        let ask = try await outgoing(b)
        var state = try await a.state()
        let sender = try await b.state()
        let engine = SignalEngine(id: b.id, records: sender.records, pins: [a.id: a.card.identityKey])
        let delivery = ask.deliveryID
        let wrongIssuer = Card(id: UUID(), identityKey: a.card.identityKey)
        let wrongKey = Card(id: b.id, identityKey: a.card.identityKey)
        let forged = Card(id: b.id, identityKey: try SignalEngine(id: b.id, records: .init(), pins: [:]).bootstrap().identityKey)
        let stamp = now
        for (owner, claimant, challenge, name) in [
            (wrongIssuer, b.card, link.challenge, "B"), (a.card, wrongKey, link.challenge, "B"),
            (a.card, forged, link.challenge, "B"), (a.card, b.card, link.challenge, " B"),
            (a.card, b.card, link.challenge, String(repeating: "B", count: 46)),
            (a.card, b.card, Data(repeating: 1, count: 32), "B")
        ] {
            let binding = FriendBinding(id: ask.requestID, issuer: owner, requester: claimant,
                                        challengeDigest: link.challengeDigest, issuedAt: link.issuedAt,
                                        expiresAt: link.expiresAt)
            let control = FriendControl(binding: binding, deliveryID: delivery, expiresAt: link.expiresAt,
                                        action: .request(challenge: challenge, name: name))
            let bad = try engine.seal(control.encode(), to: a.id)
            XCTAssertFalse(try state.receiveFriendControl(bad, from: b.id, delivery: delivery,
                                                         expiry: ask.expiresAt, now: stamp))
        }
        for (id, peer, expiry) in [(UUID(), b.id, ask.expiresAt), (delivery, UUID(), ask.expiresAt),
                                   (delivery, b.id, ask.expiresAt + 1), (delivery, b.id, ask.expiresAt - 300_001)] {
            XCTAssertFalse(try state.receiveFriendControl(ask.packet, from: peer, delivery: id, expiry: expiry, now: stamp))
        }
        XCTAssertTrue(state.receipts.isEmpty)
        XCTAssertTrue(state.contacts.isEmpty)
        XCTAssertFalse(state.records.hasSession(with: b.id))
        XCTAssertTrue(try state.receiveFriendControl(ask.packet, from: b.id, delivery: delivery,
                                                    expiry: ask.expiresAt - 300_000, now: stamp))
        let reviewID = try XCTUnwrap(state.pendingFriendRequests?[ask.requestID]?.reviewID)
        XCTAssertThrowsError(try state.decideFriendRequest(reviewID, approve: true, now: ask.expiresAt))
        XCTAssertTrue(state.friendOutbox.isEmpty)
    }

    func testWrongApprovalDeliveryAndChangedDeadlinesCannotGrantConsent() async throws {
        let a = try await phone(), b = try await phone()
        let (ask, reviewID) = try await start(a, b)
        let pending = try await a.state()
        let binding = FriendBinding(try XCTUnwrap(pending.pendingFriendRequests?[ask.requestID]))
        try await pairing(a).decide(reviewID, approve: true)
        let acceptance = try await outgoing(a)
        var state = try await a.state()
        let sender = try await b.state()
        let engine = SignalEngine(id: b.id, records: sender.records, pins: [a.id: a.card.identityKey])
        for (id, end) in [(UUID(), acceptance.expiresAt), (acceptance.deliveryID, acceptance.expiresAt + 1)] {
            let control = FriendControl(binding: binding, deliveryID: UUID(), expiresAt: end,
                                        action: .acknowledgement(acceptanceID: id))
            let packet = try engine.seal(control.encode(), to: a.id)
            XCTAssertFalse(try state.receiveFriendControl(packet, from: b.id, delivery: control.deliveryID,
                                                         expiry: end, now: now))
        }
        XCTAssertEqual(state.friendWaits?.count, 1, "Still not confirmed")
        XCTAssertTrue(state.canUploadFriend(acceptance, now: now))
        state.account = Account(card: a.card, credential: Data([2]), pending: [])
        XCTAssertFalse(state.canUploadFriend(acceptance, now: now))
        XCTAssertFalse(state.expectsFriendControl(from: b.id, now: now))
    }

    func testMismatchedClaimNeverImportsAKeyOrOverwritesAnExistingPin() async throws {
        let a = try await phone(), b = try await phone()
        let link = try await issue(a)
        let other = try SignalEngine(id: a.id, records: .init(), pins: [:]).bootstrap()
        let relay = try Relay(base: base) { _ in (200, try JSONEncoder().encode(other)) }
        try await b.vault.transaction { $0.observe(a.card) }
        do {
            try await Pairing(vault: b.vault, relay: relay).request(link, name: "B")
            XCTFail("Accepted another identity")
        } catch Pairing.Failure.identityChanged {}
        let state = try await b.state()
        XCTAssertEqual(state.contacts[a.id]?.card, a.card)
        XCTAssertEqual(state.contacts[a.id]?.changed, true)
        XCTAssertTrue(state.friendOutbox.isEmpty)
        XCTAssertFalse(state.records.hasSession(with: a.id))
    }

    func testClaimIDCannotBeRecycledAfterDeclineToReplaceAReviewedRequest() async throws {
        let a = try await phone(), b = try await phone()
        let (ask, reviewID) = try await start(a, b)
        try await pairing(a).decide(reviewID, approve: false)
        let link = try await issue(a)
        var state = try await a.state()
        let sender = try await b.state()
        let engine = SignalEngine(id: b.id, records: sender.records, pins: [a.id: a.card.identityKey])
        let binding = FriendBinding(id: ask.requestID, issuer: a.card, requester: b.card,
                                    challengeDigest: link.challengeDigest, issuedAt: link.issuedAt,
                                    expiresAt: link.expiresAt)
        let replacement = FriendControl(binding: binding, deliveryID: UUID(), expiresAt: link.expiresAt,
                                        action: .request(challenge: link.challenge, name: "Another name"))
        let packet = try engine.seal(replacement.encode(), to: a.id)
        XCTAssertFalse(try state.receiveFriendControl(packet, from: b.id, delivery: replacement.deliveryID,
                                                     expiry: link.expiresAt, now: now))
        XCTAssertTrue(state.hasOpenFriendInvite(now: now))
        XCTAssertThrowsError(try state.decideFriendRequest(reviewID, approve: true, now: now))
    }

    func testFailedReceiptCommitCanReplayTheOriginalAcceptance() async throws {
        let a = try await phone(), b = try await phone()
        let (ask, reviewID) = try await start(a, b)
        try await pairing(a).decide(reviewID, approve: true)
        let approval = try await outgoing(a)
        let failing = try Vault(namespace: b.namespace, replace: { _, _ in throw CocoaError(.fileWriteOutOfSpace) })
        let stamp = now
        do {
            try await failing.transaction { state in
                let received = try state.receiveFriendControl(approval.packet, from: a.id,
                                                              delivery: approval.deliveryID,
                                                              expiry: approval.expiresAt, now: stamp)
                XCTAssertTrue(received)
            }
            XCTFail("Published a failed snapshot")
        } catch CocoaError.fileWriteOutOfSpace {}
        let after = try await b.state()
        XCTAssertEqual(after.contacts[a.id]?.canSend, false)
        XCTAssertNil(after.receipts[.delivery(sender: a.id, id: approval.deliveryID)])
        XCTAssertEqual(after.friendOutbox[ask.deliveryID], ask)
        let retried = try await receive(approval, from: a, at: b)
        XCTAssertTrue(retried)
        let ack = try await outgoing(b)
        let confirmed = try await receive(ack, from: b, at: a)
        XCTAssertTrue(confirmed)
    }

    func testExpiredReviewCannotApproveNewClaimantAfterRequestIDReceiptIsSwept() async throws {
        let issuer = try await phone(), first = try await phone(), next = try await phone()
        let (original, oldReview) = try await start(issuer, first)
        let later = original.expiresAt + 86_400_000
        try await issuer.vault.transaction { state in
            _ = state.sweepPhotos(at: Date(timeIntervalSince1970: Double(later) / 1000))
            XCTAssertNil(state.receipts[.friendRequest(id: original.requestID)])
            XCTAssertTrue(state.pendingFriendRequests?.isEmpty == true)
        }

        let url = try await pairing(issuer).issueLink(now: later)
        let link = try FriendLink.parse(url, origin: base, now: later)
        let claimant = try await next.state()
        let target = Pairing.Device(id: issuer.id.uuidString.lowercased())
        let bundle = try await next.relay.authenticated(claimant.enrolled()).post(.claim, target, as: PublicBundle.self)
        let engine = SignalEngine(id: next.id, records: claimant.records, pins: [issuer.id: issuer.card.identityKey])
        try engine.establish(bundle)
        let binding = FriendBinding(id: original.requestID, issuer: issuer.card, requester: next.card,
                                    challengeDigest: link.challengeDigest, issuedAt: link.issuedAt, expiresAt: link.expiresAt)
        let replacement = FriendControl(binding: binding, deliveryID: UUID(), expiresAt: link.expiresAt,
                                        action: .request(challenge: link.challenge, name: "New person"))
        let packet = try engine.seal(replacement.encode(), to: issuer.id)
        try await issuer.vault.transaction { state in
            XCTAssertTrue(try state.receiveFriendControl(packet, from: next.id, delivery: replacement.deliveryID,
                                                        expiry: link.expiresAt, now: later))
        }
        try await pairing(issuer).vault.transaction { state in
            let newRequest = try XCTUnwrap(state.pendingFriendRequests?[original.requestID])
            XCTAssertEqual(newRequest.requester, next.card)
            XCTAssertThrowsError(try state.decideFriendRequest(oldReview, approve: true, now: later))
            XCTAssertTrue(state.friendOutbox.isEmpty)
            XCTAssertEqual(state.pendingFriendRequests?.count, 1)
            let newReview = try XCTUnwrap(newRequest.reviewID)
            XCTAssertNotEqual(newReview, oldReview)
            try state.decideFriendRequest(newReview, approve: true, now: later)
            XCTAssertEqual(state.friendOutbox.values.first?.peer, next.card)
        }
    }
}

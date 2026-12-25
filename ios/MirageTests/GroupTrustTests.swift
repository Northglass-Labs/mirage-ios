import SignalKit
import XCTest
@testable import Mirage

@MainActor
final class GroupTrustTests: XCTestCase {
    private let left = UUID(), right = UUID()
    private let first = UUID(), second = UUID()

    override func tearDown() async throws {
        for id in [left, right] {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: id.uuidString))
        }
    }

    private struct Phone {
        let pairing: Pairing
        let card: Card
        var vault: Vault { pairing.vault }
    }

    private func phones() async throws -> (Phone, Phone, Card) {
        let a = UUID(), b = UUID()
        let alice = SignalEngine(id: a, records: .init(), pins: [:])
        let bob = SignalEngine(id: b, records: .init(), pins: [:])
        let aBundle = try alice.bootstrap(), bBundle = try bob.bootstrap()
        let me = Card(id: a, identityKey: aBundle.identityKey)
        let peer = Card(id: b, identityKey: bBundle.identityKey)
        let founder = try SignalEngine(id: UUID(), records: .init(), pins: [:]).bootstrap()
        let creator = Card(id: try XCTUnwrap(UUID(uuidString: founder.owner)), identityKey: founder.identityKey)
        let members = [me, peer, creator].map { GroupMember(card: $0, period: UUID()) }
        let groups = [first, second].map {
            GroupState(title: "Friends", creator: creator.id,
                       roster: GroupAudience(id: $0, revision: 1, members: members, policy: .initial))
        }
        func phone(_ namespace: UUID, _ card: Card, _ records: SignalRecords,
                   _ other: Card, _ claim: PublicBundle) async throws -> Phone {
            let vault = try Vault(namespace: namespace)
            let engine = SignalEngine(id: card.id, records: records, pins: [creator.id: creator.identityKey])
            try engine.establish(founder)
            let connected = try engine.records()
            try await vault.transaction { state in
                state.account = Account(card: card, credential: Data(), pending: [])
                state.records = connected
                state.contacts[creator.id] = Contact(card: creator, isFriend: true,
                                                      localVerified: true, remoteVerified: true)
                state.observe(other)
                state.friendNames = [creator.id: "River", other.id: "River"]
                for group in groups { state.groups[group.roster.id] = group }
            }
            let relay = try Relay(base: URL(string: "https://fixture.invalid")!) { request in
                guard request.url?.lastPathComponent == "claim" else { throw URLError(.badURL) }
                return (200, try JSONEncoder().encode(claim))
            }
            return Phone(pairing: Pairing(vault: vault, relay: relay), card: card)
        }
        let one = try await phone(left, me, alice.records(), peer, bBundle)
        let two = try await phone(right, peer, bob.records(), me, aBundle)
        return (one, two, creator)
    }

    private func verify(_ a: Phone, _ b: Phone, in group: UUID) async throws -> PendingGroupConfirmation {
        let proof = try await b.pairing.fingerprint(for: a.card)
        try await a.pairing.verify(b.card, proof: .qr(proof.scannable), in: group)
        return try await a.vault.transaction { try XCTUnwrap($0.groups[group]?.pendingConfirmations.last) }
    }

    private func accept(_ pending: PendingGroupConfirmation, on phone: Phone) async throws {
        try await phone.vault.transaction { state in
            let expected = pending.confirmation
            let accepted = try state.receiveGroupConfirmation(pending.packet, expected: expected,
                                                              relayExpiry: expected.expiresAt)
            XCTAssertTrue(accepted)
        }
    }

    func testAReviewedGroupCheckCannotConfirmARejoinedMember() async throws {
        let (a, b, _) = try await phones()
        let group = first
        let check = try await a.vault.inspect { state, _ in try state.review(for: b.card, in: group) }
        let number = try await a.pairing.fingerprint(for: b.card, review: check).number
        try await a.vault.transaction { state in
            let roster = try state.roster(for: group)
            var members = roster.members
            members[1] = GroupMember(card: b.card, period: UUID(), startRevision: 3)
            state.groups[group]?.reconcile(GroupAudience(id: group, revision: 3, members: members, policy: .initial))
        }
        do {
            try await a.pairing.verify(b.card, proof: .number(number), in: group, review: check)
            XCTFail("A confirmation escaped its reviewed period")
        } catch Pairing.Failure.identityChanged {}
        let pending = try await a.vault.inspect { state, _ in state.groups[group]?.pendingConfirmations }
        XCTAssertEqual(pending?.count, 0)
    }

    func testGroupDetailsSuppressOldChangesAfterRejoining() async throws {
        let (a, _, creator) = try await phones()
        var state = try await a.vault.inspect { state, _ in state }
        let roster = try state.roster(for: first)
        state.groups[first]?.reconcile(GroupAudience(id: first, revision: 2,
            members: roster.members.filter { $0.id == creator.id || $0.id == a.card.id }, policy: .initial))
        let removed = try XCTUnwrap(GroupDetails(first, state: state))
        XCTAssertTrue(removed.notice?.contains("no longer") == true)
        state.groups[first]?.archive()
        let members = [GroupMember(card: a.card, period: UUID(), startRevision: 4), roster.members[2]]
        state.groups[first]?.reconcile(GroupAudience(id: first, revision: 4, members: members, policy: .initial))
        let returned = try XCTUnwrap(GroupDetails(first, state: state))
        XCTAssertNil(returned.notice)
    }

    func testRejoiningPeerProducesOneNoticeAndKeepsTheGroupOpen() async throws {
        let (a, b, _) = try await phones()
        _ = try await verify(a, b, in: first)
        var state = try await a.vault.inspect { state, _ in state }
        XCTAssertTrue(Inbox(state).groups.first { $0.id == first }?.canSend == true)
        let roster = try state.roster(for: first)
        var members = roster.members
        members[1] = GroupMember(card: b.card, period: UUID(), startRevision: 3)
        state.groups[first]?.reconcile(GroupAudience(id: first, revision: 3, members: members, policy: .initial))
        let details = try XCTUnwrap(GroupDetails(first, state: state))
        let summary = try XCTUnwrap(Inbox(state).groups.first { $0.id == first })
        XCTAssertEqual(details.notice, "\(details.name(b.card.id)) rejoined this group.")
        XCTAssertNil(summary.keyProblem)
        XCTAssertTrue(summary.canSend)
        XCTAssertEqual(details.members.first { $0.id == b.card.id }?.compared, true, "Their key is the same")
        state.suspend(b.card.id)
        let blocked = try XCTUnwrap(Inbox(state).groups.first { $0.id == first })
        XCTAssertEqual(blocked.keyProblem, .changed)
        XCTAssertEqual(GroupDetails(first, state: state)?.members.filter { !$0.canSend }.map(\.id), [b.card.id])
        XCTAssertFalse(blocked.canSend)
    }

    func testMembershipLetsPeopleWriteOnlyInTheirGroups() async throws {
        let (a, b, creator) = try await phones()
        let bob = b.card.id
        let before = try await a.vault.transaction { $0 }
        XCTAssertTrue(before.canMessage(creator.id, in: .group(first)))
        XCTAssertTrue(before.canMessage(bob, in: .group(first)), "The creator vouches for them")
        XCTAssertFalse(before.canMessage(bob, in: .direct(bob)))
        XCTAssertFalse(before.canMessage(bob, in: .group(UUID())))
        XCTAssertThrowsError(try before.audience(for: first), "Nothing could be sealed for them yet")
        XCTAssertEqual(before.strangers(in: [first, second]).map(\.id), [bob])
        let proof = try await verify(a, b, in: first)
        let state = try await Vault(namespace: left).transaction { $0 }
        XCTAssertEqual(state.strangers(in: [first, second]), [])
        for group in [first, second] { XCTAssertEqual(try state.audience(for: group).members.count, 3) }
        XCTAssertFalse(state.canMessage(bob, in: .direct(bob)))
        XCTAssertEqual(Inbox(state).friends.map(\.id), [creator.id])
        XCTAssertTrue(state.contacts[bob]?.outbox.isEmpty == true)
        let exchange = Exchange(vault: a.vault, relay: a.pairing.relay)
        do {
            _ = try await exchange.sendText("Direct", to: bob, expectedPolicy: .initial)
            XCTFail("Group membership allowed direct send")
        } catch Pairing.Failure.notReady {}

        // A stranger to the roster, or the same person with another key, gets nothing.
        var other = state
        let forged = try SignalEngine(id: bob, records: .init(), pins: [:]).bootstrap().identityKey
        other.contacts[bob] = Contact(card: Card(id: bob, identityKey: forged))
        XCTAssertFalse(other.canMessage(bob, in: .group(first)))

        // Older builds still get their confirmations, one for each group.
        try await a.pairing.resend(b.card, in: first)
        let later = try await a.vault.transaction { $0 }
        let queued = [first, second].map { later.groups[$0]?.pendingConfirmations.count }
        XCTAssertEqual(queued, [2, 1])
        try await accept(proof, on: b)
        let remote = try await b.vault.transaction { $0 }
        XCTAssertTrue(remote.compared(by: a.card.id))
        XCTAssertFalse(remote.compared(with: a.card.id))
    }

    func testConfirmationCannotMoveBetweenGroupsOrBecomeDirect() async throws {
        let (a, b, _) = try await phones()
        let pending = try await verify(a, b, in: first)
        let sent = pending.confirmation
        try await b.pairing.addFriend(a.card, name: "Alex")
        var receiver = try await b.vault.transaction { $0 }
        let swapped = GroupConfirmation(proof: try receiver.groupProof(for: a.card, in: second).reversed,
                                        revision: sent.revision, messageID: sent.messageID,
                                        deliveryID: sent.deliveryID, expiresAt: sent.expiresAt)
        XCTAssertThrowsError(try receiver.receiveGroupConfirmation(pending.packet, expected: swapped,
                                                                  relayExpiry: sent.expiresAt))
        XCTAssertThrowsError(try receiver.receiveConfirmation(pending.packet, from: a.card.id,
                                                              deliveryID: sent.deliveryID))
        XCTAssertFalse(receiver.records.hasSession(with: a.card.id))
        XCTAssertTrue(receiver.receipts.isEmpty)
        XCTAssertTrue(try receiver.receiveGroupConfirmation(pending.packet, expected: sent,
                                                           relayExpiry: sent.expiresAt))
        XCTAssertTrue(receiver.groups[second]?.proofs.isEmpty == true)
        XCTAssertFalse(try XCTUnwrap(receiver.contacts[a.card.id]).remoteVerified)
    }

    func testRejoinDuringClaimCannotObtainFreshProof() async throws {
        let (a, b, _) = try await phones()
        let group = first
        let number = try await b.pairing.fingerprint(for: a.card).number
        let relay = try Relay(base: URL(string: "https://fixture.invalid")!) { request in
            try await a.vault.transaction { state in
                let roster = try state.roster(for: group)
                var members = roster.members
                members[1] = GroupMember(card: b.card, period: UUID(), startRevision: 3)
                state.groups[group]?.roster = GroupAudience(id: group, revision: 3, members: members, policy: .initial)
            }
            let bundle = try await b.vault.transaction { state in
                try SignalEngine(id: b.card.id, records: state.records, pins: [:]).bootstrap()
            }
            return (200, try JSONEncoder().encode(bundle))
        }
        do {
            try await Pairing(vault: a.vault, relay: relay).verify(b.card, proof: .number(number), in: group)
            XCTFail("A new membership inherited an in-flight safety number check")
        } catch Pairing.Failure.identityChanged {}
        let state = try await a.vault.transaction { $0 }
        XCTAssertEqual(try state.roster(for: first).revision, 3)
        XCTAssertFalse(state.records.hasSession(with: b.card.id))
        XCTAssertTrue(state.groups[first]?.pendingConfirmations.isEmpty == true)
    }

    func testAGroupClaimCannotClearANewerSuspension() async throws {
        let (a, b, _) = try await phones()
        let peer = b.card.id
        try await a.vault.transaction { $0.suspend(peer) }
        let number = try await b.pairing.fingerprint(for: a.card).number
        let relay = try Relay(base: URL(string: "https://fixture.invalid")!) { _ in
            try await a.vault.transaction { $0.suspend(peer) }
            let bundle = try await b.vault.transaction { state in
                try SignalEngine(id: peer, records: state.records, pins: [:]).bootstrap()
            }
            return (200, try JSONEncoder().encode(bundle))
        }
        do {
            try await Pairing(vault: a.vault, relay: relay).verify(b.card, proof: .number(number), in: first)
            XCTFail("A stale group verification cleared a later suspension")
        } catch Pairing.Failure.identityChanged {}
        let blocked = try await a.vault.transaction { $0 }
        XCTAssertTrue(blocked.contacts[peer]?.changed == true)
        XCTAssertFalse(blocked.records.hasSession(with: peer))
        XCTAssertTrue(blocked.groups[first]?.proofs.isEmpty == true)
        XCTAssertTrue(blocked.groups[first]?.pendingConfirmations.isEmpty == true)

        _ = try await verify(a, b, in: first)
        let fresh = try await a.vault.transaction { $0 }
        XCTAssertTrue(fresh.contacts[peer]?.changed == false)
        XCTAssertEqual(fresh.groups[first]?.pendingConfirmations.count, 1)
        XCTAssertFalse(fresh.canMessage(peer, in: .direct(peer)))
    }

    func testAnOldConfirmationDoesNotCountAfterARejoin() async throws {
        let (a, b, _) = try await phones()
        let outbound = try await verify(a, b, in: first)
        let state = try await a.vault.transaction { $0 }
        let original = try state.audience(for: first)
        for index in [0, 1] {
            for newPeriod in [true, false] {
                var members = original.members
                let old = members[index]
                members[index] = GroupMember(card: old.card, period: newPeriod ? UUID() : old.period,
                                             startRevision: newPeriod ? 1 : 3)
                let roster = GroupAudience(id: first, revision: 3, members: members, policy: .initial)
                var rejoined = state
                rejoined.groups[first]?.roster = roster
                XCTAssertTrue(rejoined.canMessage(b.card.id, in: .group(first)))
                var recipient = try await b.vault.transaction { $0 }
                recipient.groups[first]?.roster = roster
                let received = try recipient.receiveGroupConfirmation(outbound.packet, expected: outbound.confirmation,
                                                                      relayExpiry: outbound.confirmation.expiresAt)
                XCTAssertFalse(received)
            }
        }
        var archived = state
        archived.groups[first]?.active = false
        XCTAssertThrowsError(try archived.audience(for: first))
        XCTAssertFalse(archived.canMessage(b.card.id, in: .group(first)))
    }

    func testChangedPin() async throws {
        let (a, b, _) = try await phones()
        for group in [first, second] {
            let proof = try await verify(a, b, in: group)
            try await accept(proof, on: b)
            let reply = try await verify(b, a, in: group)
            try await accept(reply, on: a)
        }
        let peer = b.card.id
        let before = try await a.vault.transaction { $0 }
        XCTAssertTrue(before.canMessage(peer, in: .group(first)))
        XCTAssertTrue(before.canMessage(peer, in: .group(second)))
        let changed = try await a.vault.transaction { state in
            let bundle = try SignalEngine(id: a.card.id, records: state.records, pins: [:]).bootstrap()
            XCTAssertFalse(try state.checkIdentity(.underAnotherKey(from: peer, to: bundle), from: peer))
            return state
        }
        XCTAssertFalse(changed.records.hasSession(with: peer))
        XCTAssertTrue(changed.contacts[peer]?.changed == true)
        XCTAssertFalse(Inbox(changed).friends.contains { $0.id == peer })
        for group in [first, second] {
            XCTAssertFalse(changed.canMessage(peer, in: .group(group)))
            XCTAssertTrue(changed.groups[group]?.pendingConfirmations.isEmpty == true)
            XCTAssertTrue(changed.groups[group]?.proofs.isEmpty == true)
        }
        do {
            try await a.pairing.resend(b.card, in: first)
            XCTFail("Resend cleared an identity warning")
        } catch Pairing.Failure.identityChanged {}
    }

    func testPendingTimerReplacementRequiresRemainingPeersAndAuthorDeparture() async throws {
        let (a, b, _) = try await phones()
        _ = try await verify(a, b, in: first)
        var state = try await a.vault.transaction { $0 }
        let departed = UUID()
        let unavailable = PolicyStamp(ChatPolicy(duration: .never, revision: 7, author: departed))
        state.groups[first]?.pendingPolicy = unavailable
        let proposal = try state.timerAudience(for: first)
        XCTAssertEqual(proposal.expectedPolicy, unavailable)
        XCTAssertEqual(proposal.audience.members.count, 3)
        XCTAssertThrowsError(try state.audience(for: first))
        state.groups[first]?.pendingPolicy = PolicyStamp(ChatPolicy(duration: .never, revision: 8, author: b.card.id))
        XCTAssertThrowsError(try state.timerAudience(for: first))
        state.groups[first]?.pendingPolicy = unavailable
        state.suspend(b.card.id)
        XCTAssertThrowsError(try state.timerAudience(for: first))
    }

    func testLoneCreatorCanRecoverOnlyAPendingForeignTimer() async throws {
        let (a, b, _) = try await phones()
        var state = try await a.vault.transaction { $0 }
        let me = GroupMember(card: a.card, period: UUID())
        let solo = GroupAudience(id: first, revision: 3, members: [me], policy: .initial)
        state.groups[first] = GroupState(title: "Group", creator: a.card.id, roster: solo)
        XCTAssertThrowsError(try state.audience(for: first))
        XCTAssertThrowsError(try state.timerAudience(for: first))
        let unknown = PolicyStamp(ChatPolicy(duration: .never, revision: 8, author: b.card.id))
        state.groups[first]?.pendingPolicy = unknown
        XCTAssertEqual(try state.timerAudience(for: first).expectedPolicy, unknown)
        XCTAssertThrowsError(try state.audience(for: first))
        state.groups[first]?.pendingPolicy = PolicyStamp(ChatPolicy(duration: .never, revision: 8, author: a.card.id))
        XCTAssertThrowsError(try state.timerAudience(for: first))
        state.groups[first]?.pendingPolicy = unknown
        state.groups[first]?.active = false
        XCTAssertThrowsError(try state.timerAudience(for: first))
    }

    /// Neither of the two is the other's friend. A has compared numbers with B, and B with nobody.
    func testAScannedCardReplacesOnlyAMembersKeyThatWasNeverCompared() async throws {
        let (a, b, _) = try await phones()
        _ = try await verify(a, b, in: first)
        for (phone, peer, compared) in [(a, b.card, true), (b, a.card, false)] {
            let other = try SignalEngine(id: peer.id, records: .init(), pins: [:]).bootstrap()
            let card = Card(id: peer.id, identityKey: other.identityKey)
            do {
                try await phone.pairing.addFriend(card, name: "Alex")
                XCTAssertFalse(compared, "Took another key for someone who was compared")
            } catch Pairing.Failure.identityChanged { XCTAssertTrue(compared, "The key only came from the creator") }
            let state = try await phone.vault.inspect { state, _ in state }
            XCTAssertEqual(state.contacts[peer.id]?.card, compared ? peer : card)
            XCTAssertEqual(state.contacts[peer.id]?.changed, !compared)
            XCTAssertEqual(state.contacts[peer.id]?.isFriend, !compared)
            XCTAssertEqual(state.compared(with: peer.id), compared)
            XCTAssertEqual(state.canMessage(peer.id, in: .group(first)), compared)
        }
        try await b.pairing.addFriend(a.card, name: "Alex")
        let back = try await b.vault.inspect { state, _ in state.contacts[a.card.id] }
        XCTAssertEqual(back?.card, a.card)
        XCTAssertEqual(back?.changed, true, "Their own card is no proof either")
    }

    /// B isn't a friend, and the second group names them with another key than the first.
    func testAGroupWithADifferentKeySaysSoUnlessTheKnownKeyIsInDoubt() async throws {
        let (a, b, _) = try await phones()
        let peer = b.card.id
        _ = try await verify(a, b, in: first)
        var state = try await a.vault.inspect { state, _ in state }
        let other = try SignalEngine(id: peer, records: .init(), pins: [:]).bootstrap().identityKey
        let members = try state.roster(for: second).members.map { member in
            member.id != peer ? member : GroupMember(card: Card(id: peer, identityKey: other), period: member.period)
        }
        state.groups[second]?.roster = GroupAudience(id: second, revision: 1, members: members, policy: .initial)
        func person(in group: UUID) throws -> GroupDetails.Person {
            try XCTUnwrap(GroupDetails(group, state: state)?.members.first { $0.id == peer })
        }
        let here = try person(in: first), there = try person(in: second)
        XCTAssertEqual([here.compared, here.changed, here.differentKey], [true, false, false])
        XCTAssertEqual([there.compared, there.changed, there.differentKey], [false, true, true])
        XCTAssertNotNil(here.review)
        XCTAssertNil(there.review)

        // Now it may be the known key that is wrong, and their page has to say how to mend that.
        state.suspend(peer)
        for group in [first, second] {
            let person = try person(in: group)
            XCTAssertEqual([person.compared, person.changed, person.differentKey], [false, true, false])
        }
    }

    /// Nobody can compare a key that only the group has, so nothing may ask for that. Whoever made the group can mend it.
    func testAGroupHeldUpOnlyByADifferentKeyIsNotCalledChanged() async throws {
        let (a, b, creator) = try await phones()
        let peer = b.card.id
        var state = try await a.vault.inspect { state, _ in state }
        let other = try SignalEngine(id: peer, records: .init(), pins: [:]).bootstrap().identityKey
        let members = try state.roster(for: second).members.map { member in
            member.id != peer ? member : GroupMember(card: Card(id: peer, identityKey: other), period: member.period)
        }
        state.groups[second]?.roster = GroupAudience(id: second, revision: 1, members: members, policy: .initial)
        func check(_ group: UUID, _ expected: KeyProblem?, _ message: String, line: UInt = #line) {
            XCTAssertEqual(Inbox(state).groups.first { $0.id == group }?.keyProblem, expected, message, line: line)
            XCTAssertEqual(GroupDetails(group, state: state)?.keyProblem, expected, message, line: line)
        }
        func notes(_ group: UUID) throws -> [UUID: String] {
            let people = try XCTUnwrap(GroupDetails(group, state: state)?.members)
            return Dictionary(uniqueKeysWithValues: people.compactMap { person in person.keyNote.map { (person.id, $0) } })
        }
        check(first, nil, "Everyone has the key that this phone knows")
        check(second, .different, "Only the group's key for them is another")
        XCTAssertEqual(try notes(first), [:])
        XCTAssertEqual(try notes(second), [peer: "Different key in this group"])

        // The owner of this phone can compare that one.
        let settled = state
        state.suspend(creator.id)
        check(first, .changed, "A safety number changed")
        check(second, .changed, "One changed, and another member has a different key")
        XCTAssertEqual(try notes(second), [creator.id: "Safety number changed", peer: "Different key in this group"])
        state = settled
        state.suspend(peer)
        check(second, .changed, "Now the known key is in doubt")
        XCTAssertEqual(try notes(second), [peer: "Safety number changed"])
        state = settled
        state.groups[second]?.archive()
        check(second, nil, "Nobody writes to an archived group")
    }

    /// The page was opened from a group that lists another key for this friend. Their own changed, and is compared there.
    func testAnOpenComparisonShowsItsResultAlsoInAGroupWithADifferentKey() async throws {
        let (a, b, _) = try await phones()
        let peer = b.card.id, group = second
        let other = try SignalEngine(id: peer, records: .init(), pins: [:]).bootstrap().identityKey
        try await a.vault.transaction { state in
            let members = try state.roster(for: group).members.map { member in
                member.id != peer ? member : GroupMember(card: Card(id: peer, identityKey: other), period: member.period)
            }
            state.groups[group]?.roster = GroupAudience(id: group, revision: 1, members: members, policy: .initial)
            state.befriend(peer)
            state.suspend(peer)
        }
        func targets() async throws -> (live: SafetyNumberTarget?, offered: SafetyNumberTarget?) {
            let state = try await a.vault.inspect { state, _ in state }
            let friend = Inbox(state).friends.first { $0.id == peer }
            let member = GroupDetails(group, state: state)?.members.first { $0.id == peer }
            return (.live(friend, member), .offered(friend, member))
        }
        let before = try await targets()
        XCTAssertEqual(before.live?.verified, false)
        XCTAssertEqual(before.offered, before.live, "The changed number can be compared here")

        try await a.pairing.verify(b.card, proof: .number(a.pairing.fingerprint(for: b.card).number))
        let mine = try await targets()
        XCTAssertNil(mine.offered, "The page offers nothing for a key that only the group has")
        XCTAssertEqual(mine.live?.card, b.card)
        XCTAssertEqual(mine.live?.verified, true, "The open sheet has to say so")
        XCTAssertEqual(mine.live?.canRepeat, true)
        XCTAssertEqual(mine.live?.verifiedByThem, false)

        // Then the check mark ends it.
        try await a.vault.transaction { $0.contacts[peer]?.remoteVerified = true }
        let both = try await targets()
        XCTAssertEqual([both.live?.verified, both.live?.verifiedByThem], [true, true])
        XCTAssertNil(both.offered)
    }

    /// It names a way out only if there is one.
    func testTheNoteOnADifferentKeySaysWhoCanMendIt() async throws {
        let (a, b, creator) = try await phones()
        var state = try await a.vault.inspect { state, _ in state }
        state.friendNames = [creator.id: "River", b.card.id: "Alex"]
        func note(on peer: UUID) throws -> String {
            let details = try XCTUnwrap(GroupDetails(first, state: state))
            return details.differentKeyNote(for: try XCTUnwrap(details.members.first { $0.id == peer }), name: "Alex")
        }
        let fact = "This group has another key for Alex than the one you know, so nothing can be sent here."
        XCTAssertEqual(try note(on: b.card.id), "\(fact) Only River can add or remove people.")
        XCTAssertEqual(try note(on: creator.id), fact, "Nobody can remove whoever made the group")
        state.friendNames = nil
        XCTAssertEqual(try note(on: b.card.id), fact, "Nobody knows who “Friend · 1A2B3C” is")

        state.groups[first] = GroupState(title: "Friends", creator: a.card.id, roster: try state.roster(for: first))
        XCTAssertEqual(try note(on: b.card.id), "\(fact) Remove them from the group.", "Only a friend can be added")
        state.contacts[b.card.id] = Contact(card: b.card, isFriend: true, localVerified: true)
        XCTAssertEqual(try note(on: b.card.id), "\(fact) Remove them from the group.", "They still have to verify this phone")
        state.contacts[b.card.id]?.remoteVerified = true
        XCTAssertEqual(try note(on: b.card.id), "\(fact) Remove them from the group and add them again.")
    }

    func testAClaimThatFailsStillConnectsTheOtherMembers() async throws {
        func device() throws -> (Card, PublicBundle, SignalRecords) {
            let id = UUID(), engine = SignalEngine(id: id, records: .init(), pins: [:])
            let bundle = try engine.bootstrap()
            return (Card(id: id, identityKey: bundle.identityKey), bundle, try engine.records())
        }
        let (me, _, records) = try device(), (creator, founding, _) = try device()
        let strangers = try (0..<3).map { _ in try device() }.sorted { $0.0.id.uuidString < $1.0.id.uuidString }
        let engine = SignalEngine(id: me.id, records: records, pins: [creator.id: creator.identityKey])
        try engine.establish(founding)
        let connected = try engine.records(), account = Account(card: me, credential: Data(), pending: [])
        let members = ([me, creator] + strangers.map(\.0)).map { GroupMember(card: $0, period: UUID()) }
        let vault = try Vault(namespace: left), group = first
        func change(_ bundle: PublicBundle, _ body: (inout [String: Any]) -> Void) throws -> Data {
            var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(bundle)) as? [String: Any])
            body(&fields)
            return try JSONSerialization.data(withJSONObject: fields)
        }
        let bundle = strangers[0].1
        let answers: [(String, Int, Data)] = try [
            ("refused", 429, Data()),
            ("mixed IDs", 200, change(bundle) { $0["oneTimeID"] = 999 }),
            ("bad signature", 200, change(bundle) { fields in
                var key = fields["signed"] as? [String: Any]
                key?["signature"] = Data(repeating: 1, count: 64).base64EncodedString()
                fields["signed"] = key
            }),
            ("unreadable", 200, Data("{}".utf8)),
        ]
        let start: @Sendable (inout LocalState) -> Void = { state in
            state = LocalState()
            state.account = account
            state.records = connected
            state.contacts[creator.id] = Contact(card: creator, isFriend: true, localVerified: true, remoteVerified: true)
            for (card, _, _) in strangers { state.observe(card) }
            state.groups[group] = GroupState(title: "Friends", creator: creator.id,
                                             roster: GroupAudience(id: group, revision: 1, members: members, policy: .initial))
        }
        let order = strangers.map(\.0.id), bundles = Dictionary(uniqueKeysWithValues: strangers.map { ($0.0.id.relayID, $0.1) })
        for (name, status, answer) in answers {
            try await vault.transaction(start)
            let before = try await vault.inspect { state, _ in state.strangers(in: [group]).map(\.id) }
            XCTAssertEqual(before, order, name)
            let relay = try Relay(base: URL(string: "https://fixture.invalid")!) { request in
                guard request.url?.lastPathComponent == "claim" else { throw URLError(.badURL) }
                let id = try JSONDecoder().decode(Pairing.Device.self, from: XCTUnwrap(request.httpBody)).id
                if id == order[0].relayID { return (status, answer) }
                return (200, try JSONEncoder().encode(XCTUnwrap(bundles[id])))
            }
            do {
                let service = GroupService(vault: vault, relay: relay)
                let problem = try await service.connect(account: account, clock: SyncTime(Date()), ready: [group], pauses: ClaimPauses())
                XCTAssertEqual(problem == nil, status == 429, name)
            } catch { XCTFail("\(name): \(error)") }
            let after = try await vault.inspect { state, _ in order.map { state.records.hasSession(with: $0) } }
            XCTAssertEqual(after, [false, true, true], name)
        }
    }

    func testFingerprintAndDirectConfirmationDoNotAddFriend() async throws {
        let (a, b, _) = try await phones()
        let number = try await b.pairing.fingerprint(for: a.card).number
        try await a.pairing.verify(b.card, proof: .number(number))
        let direct = try await a.vault.transaction { try XCTUnwrap($0.contacts[b.card.id]?.outbox.first) }
        let inspected = try await b.vault.transaction { state in
            let accepted = try state.receiveConfirmation(direct.packet, from: a.card.id, deliveryID: direct.deliveryID)
            XCTAssertFalse(accepted)
            return state
        }
        XCTAssertFalse(Inbox(inspected).friends.contains { $0.id == a.card.id })
        XCTAssertFalse(inspected.canMessage(a.card.id, in: .direct(a.card.id)))
        XCTAssertFalse(inspected.records.hasSession(with: a.card.id))
        try await b.pairing.addFriend(a.card, name: "Alex")
        try await b.pairing.verify(a.card, proof: .number(number))
        let mutual = try await b.vault.transaction { state in
            try state.receiveConfirmation(direct.packet, from: a.card.id, deliveryID: direct.deliveryID)
            return state
        }
        XCTAssertTrue(mutual.canMessage(a.card.id, in: .direct(a.card.id)))
        XCTAssertTrue(mutual.canMessage(a.card.id, in: .group(first)))
        XCTAssertTrue(mutual.canMessage(a.card.id, in: .group(second)))
        XCTAssertFalse(mutual.canMessage(a.card.id, in: .direct(b.card.id)))
    }
}

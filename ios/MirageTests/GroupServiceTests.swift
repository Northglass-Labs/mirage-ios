import SignalKit
import Synchronization
import XCTest
@testable import Mirage

@MainActor
final class GroupServiceTests: XCTestCase {
    private let namespaces = (0..<4).map { _ in UUID() }
    private let mail = GroupMailbox()

    override func tearDown() async throws {
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: id.uuidString))
        }
    }

    func testLostReplyRecovery() async throws {
        let (a, b, c, _) = try await mail.phones(namespaces)
        await mail.fail("change")
        do {
            _ = try await a.service.create(title: "  First group  ", peers: [b.id, c.id])
            XCTFail("Expected a lost response")
        } catch URLError.timedOut {}
        try await b.service.refresh()
        let bState = try await b.state()
        let committed = try XCTUnwrap(bState.groups.values.first).roster
        let vault = try Vault(namespace: a.namespace)
        try await GroupService(vault: vault, relay: a.relay).refresh()
        let reopened = try await vault.inspect { state, _ in try state.audience(for: committed.id) }
        XCTAssertEqual(reopened.revision, committed.revision)
        XCTAssertEqual(reopened, committed)
        let requests = await mail.requests
        XCTAssertEqual(requests.count, 2)
        let originalRequest = try XCTUnwrap(requests.first)
        let resubmittedBytes = try XCTUnwrap(requests.last)
        XCTAssertEqual(resubmittedBytes, originalRequest)
        let payload = String(decoding: originalRequest, as: UTF8.self)
        XCTAssertFalse(payload.contains("First group"))
        XCTAssertFalse(payload.contains("identityKey"))
        XCTAssertTrue(payload.contains(committed.id.uuidString.lowercased()))
        XCTAssertTrue(payload.contains(b.id.uuidString.lowercased()))
        XCTAssertFalse(payload.contains(b.id.uuidString))
        let state = try await b.state()
        XCTAssertEqual(state.groups[committed.id]?.title, "First group")
        XCTAssertEqual(state.contacts[c.id]?.card, c.card)
        XCTAssertFalse(state.canMessage(c.id, in: .direct(c.id)))
    }

    func testDeparturesMustStillMatchTheConfirmationDialog() async throws {
        let (a, b, c, d) = try await mail.phones(namespaces)
        let id = try await a.service.create(title: "Moonrise", peers: [b.id, c.id])
        let before = try await a.state().roster(for: id)
        try await a.service.replace(before, peers: [b.id, c.id, d.id])
        try await b.service.refresh()
        do {
            try await b.service.leave(id, expected: before)
            XCTFail("Left a changed group without confirmation")
        } catch GroupService.Failure.conflict {}
        do {
            try await a.service.close(id, expected: before)
            XCTFail("Closed a changed group without confirmation")
        } catch GroupService.Failure.conflict {}
        let requests = await mail.requests
        XCTAssertEqual(requests.count, 2)
    }

    func testNoHistoryInSnapshot() async throws {
        let (a, b, c, d) = try await mail.phones(namespaces)
        let group = try await a.service.create(title: "Circle", peers: [b.id, c.id])
        let old = try await a.state().roster(for: group)
        _ = try await a.exchange.sendText("secret history", to: b.id, expectedPolicy: .initial)
        try await a.service.replace(old, peers: [b.id, c.id, d.id])
        try await d.sync(now: Date() + 90_000)
        let state = try await d.state()
        let current = try state.roster(for: group)
        XCTAssertEqual(current.member(d.id)?.startRevision, 2)
        XCTAssertEqual(current.member(b.id), old.member(b.id))
        let newcomerHistory = state.history
        XCTAssertTrue(newcomerHistory.isEmpty)
        XCTAssertTrue(state.inbox.isEmpty)
        XCTAssertNoThrow(try state.audience(for: group), "They can write at once")
        try await d.service.leave(group)
        let left = try await d.state()
        XCTAssertFalse(try XCTUnwrap(left.groups[group]).active)
    }

    func testStaleReadAfterAcceptedReplacementKeepsCreatorCopy() async throws {
        let (a, b, c, d) = try await mail.phones(namespaces)
        let id = try await a.service.create(title: "Circle", peers: [b.id, c.id])
        let old = try await a.state().roster(for: id)
        await mail.fail("staleRead")
        do {
            try await a.service.replace(old, peers: [b.id, d.id])
            XCTFail("Consumed the pending introduction on a stale read")
        } catch Relay.Failure.invalidResponse {}
        let stale = try await a.state()
        XCTAssertThrowsError(try stale.audience(for: id))
        try await a.service.refresh()
        let current = try await a.state().audience(for: id)
        XCTAssertEqual(current.revision, 2)
        XCTAssertEqual(Set(current.members.map(\.id)), [a.id, b.id, d.id])
    }

    func testRepeatCreateBeforeSyncRecoversOneGroup() async throws {
        let (a, b, c, _) = try await mail.phones(namespaces)
        await mail.fail("change")
        do {
            _ = try await a.service.create(title: "Circle", peers: [b.id, c.id])
            XCTFail("Expected a lost reply")
        } catch URLError.timedOut {}
        let id = try await a.service.create(title: "Circle", peers: [c.id, b.id])
        try await b.service.refresh()
        let state = try await b.state()
        XCTAssertEqual(Array(state.groups.keys), [id])
        let requests = await mail.requests
        XCTAssertEqual(requests.first, requests.last)
    }

    func testEvictedReplyCanRecoverCreatorCopyEvenAfterDeparture() async throws {
        let (a, b, c, d) = try await mail.phones(namespaces)
        let id = try await a.service.create(title: "Circle", peers: [b.id, c.id])
        let original = try await a.state().roster(for: id)
        await mail.fail("change")
        do {
            try await a.service.replace(original, peers: [b.id, c.id, d.id])
            XCTFail("Expected lost replacement reply")
        } catch URLError.timedOut {}
        try await c.service.refresh()
        try await c.service.leave(id)
        await mail.evictChangeReceipts()
        let vault = try Vault(namespace: a.namespace)
        try await GroupService(vault: vault, relay: a.relay).refresh()
        let state = try await vault.inspect { state, _ in state }
        XCTAssertNil(state.pendingGroupChanges?[id])
        let current = try state.audience(for: id)
        XCTAssertEqual(current.revision, 3)
        XCTAssertEqual(Set(current.members.map(\.id)), [a.id, b.id, d.id])
    }

    func testUntrustedIntroductionDoesNotBlockHealthyGroup() async throws {
        let (a, b, c, d) = try await mail.phones(namespaces)
        let healthy = try await a.service.create(title: "Circle", peers: [b.id, c.id])
        try await b.service.refresh()
        try await c.service.refresh()
        try await b.verify(c, in: healthy)
        try await c.verify(b, in: healthy)
        let bad = try await a.service.create(title: "Other", peers: [b.id, c.id])
        let data = try await mail.save(bad)
        var snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var head = try XCTUnwrap(snapshot["head"] as? [String: Any])
        head["creator"] = d.id.relayID
        snapshot["head"] = head
        try await mail.restore(JSONSerialization.data(withJSONObject: snapshot))
        for phone in [b, c, b] { try await phone.sync() }
        for phone in [b, c] {
            let state = try await phone.state()
            XCTAssertNil(state.groups[bad])
            XCTAssertEqual(try state.audience(for: healthy).members.count, 3)
        }
    }

    func testPendingVerificationReachesContinuousPeerAfterThirdPersonLeaves() async throws {
        let (a, b, c, d) = try await mail.phones(namespaces)
        let group = try await a.service.create(title: "Circle", peers: [b.id, c.id, d.id])
        for phone in [b, c, d] { try await phone.service.refresh() }
        try await b.verify(c, in: group)
        try await c.verify(b, in: group)
        try await c.sync()
        try await d.service.leave(group)
        try await b.sync()
        try await c.sync()
        for phone in [b, c] {
            let state = try await phone.state()
            XCTAssertEqual(try state.audience(for: group).revision, 2)
            XCTAssertTrue(state.groups[group]?.pendingConfirmations.isEmpty == true)
        }
    }

    func testExpiredUnsentVerificationCanStillComplete() async throws {
        let (a, b, c, _) = try await mail.phones(namespaces)
        let group = try await a.service.create(title: "Circle", peers: [b.id, c.id])
        try await b.service.refresh()
        try await c.service.refresh()
        try await b.verify(c, in: group)
        try await c.verify(b, in: group)
        let later = Date() + 90_000
        for phone in [b, c, b] { try await phone.sync(now: later) }
        for phone in [b, c] {
            let state = try await phone.state()
            XCTAssertEqual(try state.audience(for: group).members.count, 3)
            XCTAssertTrue(state.groups[group]?.pendingConfirmations.isEmpty == true)
        }
    }

    private func installTimer(_ packet: Packet, in roster: GroupAudience, from author: GroupPhone,
                              to recipient: GroupPhone, revision: UInt64 = 1) async throws -> PolicyStamp {
        let stamp = PolicyStamp(ChatPolicy(duration: .never, revision: revision, author: author.id))
        let base = revision == 1 ? .initial : ChatPolicy(duration: .never, revision: revision - 1, author: author.id)
        let copy = ControlPacket(packet)
        let expiresAt = Int64(Date().timeIntervalSince1970 * 1000) + Snap.lifetimeMilliseconds
        let delivery = UUID()
        let receipt = try GroupReceipt(groupID: roster.id, revision: roster.revision,
                                       sender: GroupParticipant(XCTUnwrap(roster.member(author.id))),
                                       messageID: UUID(), expiresAt: expiresAt, expectedPolicy: PolicyStamp(base),
                                       verificationPeer: nil, recipient: GroupParticipant(XCTUnwrap(roster.member(recipient.id))),
                                       deliveryID: delivery,
                                       digest: copy.delivery(to: recipient.id, id: delivery, expiresAt: expiresAt)
                                           .digest(sender: author.id))
        try await mail.timer(TimerSetting(group: receipt, copy: copy), policy: stamp)
        return stamp
    }

    private func suspendedTimer(_ group: UUID, creator a: GroupPhone, author c: GroupPhone) async throws -> PolicyStamp {
        let roster = try await a.state().roster(for: group)
        let stamp = try await installTimer(Packet(kind: 2, bytes: Data([1])), in: roster, from: c, to: a)
        try await a.vault.transaction { $0.suspend(c.id) }
        try await a.service.refresh()
        return stamp
    }

    func testInvalidTimerPayloadStillAllowsRemovalAndExplicitReset() async throws {
        let (a, b, c, _) = try await mail.phones(namespaces)
        let id = try await a.service.create(title: "Circle", peers: [b.id, c.id])
        try await c.service.refresh()
        let roster = try await a.state().roster(for: id)
        let sender = try await c.state()
        let engine = SignalEngine(id: c.id, records: sender.records, pins: [a.id: a.card.identityKey])
        // A valid Signal packet and routing digest with mismatched inner control IDs.
        let update = GroupTimerPacket(proof: try sender.groupProof(for: a.card, in: id), revision: 1,
                                      messageID: UUID(), deliveryID: UUID(), expiresAt: Snap.lifetimeMilliseconds,
                                      expectedPolicy: PolicyStamp(.initial),
                                      policy: ChatPolicy(duration: .never, revision: 1, author: c.id))
        let packet = try engine.seal(JSONEncoder().encode(update), to: a.id)
        let stamp = try await installTimer(packet, in: roster, from: c, to: a)
        do {
            try await a.service.remove(c.id, from: roster)
            XCTFail("A policy conflict needs a fresh choice")
        } catch GroupService.Failure.conflict {}
        let pending = try await a.state()
        XCTAssertNil(pending.pendingGroupChanges?[id])
        XCTAssertNil(pending.groups[id]?.appliedTimer)
        XCTAssertEqual(pending.groups[id]?.pendingPolicy, stamp)
        XCTAssertEqual(try pending.roster(for: id).policy, .initial)
        XCTAssertTrue(pending.history.isEmpty)
        XCTAssertThrowsError(try pending.audience(for: id))
        XCTAssertThrowsError(try pending.timerAudience(for: id))
        try await a.service.remove(c.id, from: pending.roster(for: id))
        let reduced = try await a.state()
        // The invalid control must not have consumed a successful Signal open.
        let check = SignalEngine(id: a.id, records: reduced.records, pins: [c.id: c.card.identityKey])
        XCTAssertNoThrow(try check.open(packet, from: c.id))
        XCTAssertTrue(reduced.history.isEmpty)
        XCTAssertNil(reduced.pendingGroupChanges?[id])
        let choice = try reduced.timerAudience(for: id)
        XCTAssertEqual(choice.expectedPolicy, stamp)
        XCTAssertEqual(choice.audience.members.map(\.id), [a.id, b.id])
        _ = try await a.exchange.sendGroup(.timer(.oneHour), expected: choice.audience)
        try await a.sync()
        let recovered = try await a.state()
        XCTAssertEqual(try recovered.audience(for: id).policy, ChatPolicy(duration: .oneHour, revision: 2, author: a.id))
        XCTAssertEqual(recovered.history.values.map(\.content), [.setting])
    }

    /// The relay counts one up for each change, so only a relay that lies can name a revision like these.
    func testAGroupTimerRevisionFarAheadIsIgnored() async throws {
        let (a, b, c, _) = try await mail.phones(namespaces)
        let id = try await a.service.create(title: "Circle", peers: [b.id, c.id])
        let roster = try await a.state().roster(for: id)
        let furthest: UInt64 = 1 << 32
        for revision in [PolicyStamp.maximumRevision, furthest + 1] {
            _ = try await installTimer(Packet(kind: 2, bytes: Data([1])), in: roster, from: c, to: a, revision: revision)
            do {
                try await a.service.refresh()
                XCTFail("Took revision \(revision)")
            } catch Relay.Failure.invalidResponse {}
            let state = try await a.state()
            XCTAssertEqual(state.groups[id]?.stamp, PolicyStamp(.initial))
        }
        let stamp = try await installTimer(Packet(kind: 2, bytes: Data([1])), in: roster, from: c, to: a, revision: furthest)
        try await a.service.refresh()
        let pending = try await a.state()
        XCTAssertEqual(pending.groups[id]?.stamp, stamp)
        try await a.service.remove(c.id, from: pending.roster(for: id))
        let choice = try await a.state().timerAudience(for: id)
        _ = try await a.exchange.sendGroup(.timer(.oneHour), expected: choice.audience)
        try await a.sync()
        let changed = try await a.state()
        XCTAssertEqual(try changed.audience(for: id).policy, ChatPolicy(duration: .oneHour, revision: furthest + 1, author: a.id))
    }

    func testUnreadableTimerAfterSessionLossStillAllowsLeave() async throws {
        let (a, b, c, _) = try await mail.phones(namespaces)
        let id = try await a.service.create(title: "Circle", peers: [b.id, c.id])
        try await b.service.refresh()
        let roster = try await b.state().roster(for: id)
        // Complete the creator's prekey exchange, then lose B's old session.
        let reply = try await SignalEngine(id: b.id, records: b.state().records, pins: [a.id: a.card.identityKey])
            .seal(Data([1]), to: a.id)
        try await a.vault.transaction { state in
            let engine = SignalEngine(id: a.id, records: state.records, pins: [b.id: b.card.identityKey])
            _ = try engine.open(reply, from: b.id)
            state.records = try engine.records()
        }
        _ = try await a.exchange.sendGroup(.timer(.sevenDays), expected: roster)
        try await a.sync()
        try await b.vault.transaction { state in
            state.suspend(a.id)
            state.contacts[a.id] = Contact(card: a.card, isFriend: true, localVerified: true, remoteVerified: true)
        }
        do {
            try await b.service.leave(id, expected: roster)
            XCTFail("A stale leave must require confirmation again")
        } catch GroupService.Failure.conflict {}
        let pending = try await b.state()
        XCTAssertNil(pending.pendingGroupChanges?[id])
        XCTAssertTrue(pending.history.isEmpty)
        XCTAssertFalse(pending.records.hasSession(with: a.id))
        let fresh = try pending.roster(for: id)
        XCTAssertEqual(fresh.unavailablePolicy, PolicyStamp(ChatPolicy(duration: .sevenDays, revision: 1, author: a.id)))
        XCTAssertEqual(fresh.policy, .initial)
        try await b.service.leave(id, expected: fresh)
        let left = try await b.state()
        XCTAssertNil(left.pendingGroupChanges?[id])
        XCTAssertEqual(left.groups[id]?.active, false)
    }

    func testTimerWithChangedIdentitySuspendsAuthorWithoutPromotingSetting() async throws {
        let (a, b, c, _) = try await mail.phones(namespaces)
        let id = try await a.service.create(title: "Circle", peers: [b.id, c.id])
        let roster = try await a.state().roster(for: id)
        let bundle = try await SignalEngine(id: a.id, records: a.state().records, pins: [:]).bootstrap()
        let replacement = SignalEngine(id: c.id, records: .init(), pins: [a.id: a.card.identityKey])
        _ = try replacement.bootstrap()
        try replacement.establish(bundle)
        let stamp = try await installTimer(replacement.seal(Data([1]), to: a.id), in: roster, from: c, to: a)
        do {
            try await a.service.refresh()
            XCTFail("Changed timer identity must warn")
        } catch Pairing.Failure.identityChanged {}
        let pending = try await a.state()
        XCTAssertEqual(pending.contacts[c.id]?.changed, true)
        XCTAssertFalse(pending.records.hasSession(with: c.id))
        XCTAssertTrue(pending.history.isEmpty)
        XCTAssertEqual(pending.groups[id]?.pendingPolicy, stamp)
        XCTAssertEqual(try pending.roster(for: id).policy, .initial)
        try await a.service.remove(c.id, from: pending.roster(for: id))
    }

    func testMisroutedTimerCannotSupplyAPendingStamp() async throws {
        let (a, b, c, _) = try await mail.phones(namespaces)
        let id = try await a.service.create(title: "Circle", peers: [b.id, c.id])
        let roster = try await a.state().roster(for: id)
        _ = try await installTimer(Packet(kind: 2, bytes: Data([1])), in: roster, from: c, to: b)
        do {
            try await a.service.refresh()
            XCTFail("The creator must reject a different recipient's setting")
        } catch Relay.Failure.invalidResponse {}
        let state = try await a.state()
        XCTAssertNil(state.groups[id]?.pendingPolicy)
        XCTAssertEqual(try state.audience(for: id), roster)
    }

    func testTimerOnFirstIntroductionRemainsVisibleAfterClosure() async throws {
        let (a, b, c, _) = try await mail.phones(namespaces)
        let id = try await a.service.create(title: "Circle", peers: [b.id, c.id])
        let roster = try await a.state().roster(for: id)
        _ = try await a.exchange.sendGroup(.timer(.fiveMinutes), expected: roster)
        try await a.sync()
        try await b.sync()
        let first = try await b.state()
        let item = try XCTUnwrap(first.history.values.first)
        XCTAssertEqual(item.content, .setting)
        XCTAssertEqual(item.senderGeneration, first.contacts[a.id]?.suspensionGeneration)
        XCTAssertTrue(first.canView(item))
        try await a.service.close(id)
        try await b.sync()
        let reopened = try Vault(namespace: b.namespace)
        let thread = try await reopened.inspect { state, vault in
            VerifiedThread(for: .group(id), state: state, vault: vault)
        }
        XCTAssertEqual(thread?.items.map(\.id), [item.id])
    }

    func testRemoveSuspendedTimerAuthorWithoutFallback() async throws {
        let (a, b, c, _) = try await mail.phones(namespaces)
        let group = try await a.service.create(title: "Circle", peers: [b.id, c.id])
        let stamp = try await suspendedTimer(group, creator: a, author: c)
        let pending = try await a.state()
        XCTAssertEqual(pending.groups[group]?.pendingPolicy, stamp)
        try await a.service.replace(try pending.roster(for: group), peers: [b.id])
        let state = try await a.state()
        XCTAssertEqual(try state.roster(for: group).members.map(\.id), [a.id, b.id])
        XCTAssertEqual(state.groups[group]?.pendingPolicy, stamp)
        XCTAssertThrowsError(try state.audience(for: group))
        XCTAssertEqual(try state.timerAudience(for: group).expectedPolicy, stamp)
    }

    func testLoneCreatorResetsTimerBeforeAddingVerifiedFriend() async throws {
        let (a, b, c, d) = try await mail.phones(namespaces)
        let group = try await a.service.create(title: "Circle", peers: [b.id, c.id])
        try await b.service.refresh()
        try await b.service.leave(group)
        try await a.service.refresh()
        let stamp = try await suspendedTimer(group, creator: a, author: c)
        let prior = try await a.state().roster(for: group)
        try await a.service.remove(c.id, from: prior)
        let alone = try await a.state()
        let solo = try alone.roster(for: group)
        XCTAssertEqual(solo.members.map(\.id), [a.id])
        XCTAssertThrowsError(try alone.audience(for: group))
        let expiry = Int64(Date().timeIntervalSince1970 * 1000) + Snap.lifetimeMilliseconds
        let proposal = try await a.vault.transaction { state in
            XCTAssertThrowsError(try state.prepareTimerReset(.never, expected: solo, stamp: PolicyStamp(.initial),
                                                             messageID: UUID(), expiresAt: expiry))
            XCTAssertThrowsError(try state.prepareTimerReset(.never, expected: prior, stamp: stamp,
                                                             messageID: UUID(), expiresAt: expiry))
            return try state.prepareTimerReset(.fiveMinutes, expected: solo, stamp: stamp,
                                               messageID: UUID(), expiresAt: expiry)
        }
        XCTAssertTrue(proposal.batch.entries.isEmpty)
        XCTAssertTrue(proposal.copies.isEmpty)
        XCTAssertEqual(proposal.batch.expectedPolicy, stamp)
        let queued = try await a.state()
        XCTAssertEqual(queued.groups[group]?.pendingPolicy, stamp)
        XCTAssertThrowsError(try queued.audience(for: group))
        var competing = queued
        XCTAssertThrowsError(try competing.prepareTimerReset(.never, expected: solo, stamp: stamp,
                                                            messageID: UUID(), expiresAt: expiry))
        do {
            try await a.service.replace(solo, peers: [d.id])
            XCTFail("Used an uncommitted timer proposal")
        } catch GroupService.Failure.conflict {}
        let account = try queued.enrolled()
        _ = try await a.relay.authenticated(account).post(.groupTimer, proposal, as: PolicyStamp.self)
        // Recover the winning policy from the saved proposal after losing the reply.
        let vault = try Vault(namespace: a.namespace)
        let service = GroupService(vault: vault, relay: a.relay)
        try await service.refresh()
        let recovered = try await vault.inspect { state, _ in state }
        let ready = try recovered.roster(for: group)
        let expected = ChatPolicy(duration: .fiveMinutes, revision: 2, author: a.id)
        XCTAssertEqual(ready.policy, expected)
        XCTAssertNil(recovered.groups[group]?.pendingPolicy)
        XCTAssertThrowsError(try recovered.audience(for: group))
        try await service.replace(ready, peers: [d.id])
        try await d.service.refresh()
        let newcomer = try await d.state()
        XCTAssertEqual(try newcomer.audience(for: group).policy, expected)
        XCTAssertEqual(try newcomer.audience(for: group).members.map(\.id), [a.id, d.id])
        XCTAssertTrue(newcomer.history.isEmpty)
    }

    func testDepartureWhileCreatorOffline() async throws {
        let (a, b, c, _) = try await mail.phones(namespaces)
        let group = try await a.service.create(title: "Circle", peers: [b.id, c.id])
        try await b.service.refresh()
        try await c.service.refresh()
        try await b.verify(c, in: group)
        try await c.service.leave(group)
        let reopened = try Vault(namespace: b.namespace)
        try await GroupService(vault: reopened, relay: b.relay).refresh()
        let state = try await reopened.inspect { state, _ in state }
        let remaining = try state.audience(for: group).members.map(\.id)
        let alice = a.id, bob = b.id
        XCTAssertEqual(Set(remaining), [alice, bob])
        XCTAssertTrue(state.groups[group]?.pendingConfirmations.isEmpty == true)
        XCTAssertTrue(state.groups[group]?.proofs.isEmpty == true)
        try await a.service.refresh()
        try await a.service.close(group)
        try await GroupService(vault: reopened, relay: b.relay).refresh()
        let last = try await reopened.inspect { state, _ in state }
        XCTAssertFalse(try XCTUnwrap(last.groups[group]).active)
        XCTAssertThrowsError(try last.roster(for: group))
    }

    func testCrossedConfirmationsRequireValidReceiptAndExpireOnRejoin() async throws {
        let (a, b, c, _) = try await mail.phones(namespaces)
        let group = try await a.service.create(title: "Group", peers: [b.id, c.id])
        try await b.sync()
        try await c.sync()
        try await b.verify(c, in: group)
        try await c.verify(b, in: group)
        try await b.sync()
        await mail.fail("proof")
        do { try await c.sync() } catch Relay.Failure.invalidResponse {}
        let untrusted = try await c.state()
        XCTAssertFalse(untrusted.compared(by: b.id))
        try await c.sync()
        try await b.sync()
        for (phone, peer) in [(b, c), (c, b)] {
            let state = try await phone.state()
            XCTAssertEqual(try state.audience(for: group).members.count, 3)
            XCTAssertFalse(state.canMessage(peer.id, in: .direct(peer.id)))
            XCTAssertTrue(state.history.isEmpty)
            XCTAssertTrue(state.groups[group]?.pendingConfirmations.isEmpty == true)
        }
        let original = try await a.state().roster(for: group)
        try await a.service.replace(original, peers: [b.id])
        let reduced = try await a.state().roster(for: group)
        try await a.service.replace(reduced, peers: [b.id, c.id])
        try await b.sync(now: Date() + 90_000)
        let refreshed = try await b.state()
        XCTAssertNoThrow(try refreshed.audience(for: group))
        let returned = try XCTUnwrap(refreshed.roster(for: group).member(c.id))
        XCTAssertEqual(returned.startRevision, 3)
        // Only this phone's own check is repeated.
        XCTAssertEqual(refreshed.groups[group]?.proofs.map(\.sender.id), [b.id])
        XCTAssertEqual(refreshed.groups[group]?.proofs.first?.recipient, returned)
    }

    func testRejectBadIntroducerAndRollback() async throws {
        let (a, b, c, d) = try await mail.phones(namespaces)
        let group = try await a.service.create(title: "Circle", peers: [b.id, c.id])
        let original = try await mail.save(group)
        var snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        var head = try XCTUnwrap(snapshot["head"] as? [String: Any])
        head["creator"] = c.id.uuidString.lowercased()
        snapshot["head"] = head
        try await mail.restore(JSONSerialization.data(withJSONObject: snapshot))
        do {
            try await b.service.refresh()
            XCTFail("Accepted an unverified introducer")
        } catch {}
        let empty = try await b.state()
        XCTAssertNil(empty.groups[group])
        XCTAssertNil(empty.contacts[c.id])
        try await mail.restore(original)
        try await b.service.refresh()
        try await a.service.replace(try await a.state().roster(for: group), peers: [b.id, d.id])
        try await b.service.refresh()
        try await mail.restore(original)
        do {
            try await b.service.refresh()
            XCTFail("Accepted rollback")
        } catch {}
        let state = try await b.state()
        XCTAssertEqual(try state.roster(for: group).revision, 2)
        XCTAssertNil(try state.roster(for: group).member(c.id))
    }

    func testPaginationOmissionAndConflictRequireFreshChoice() async throws {
        let (a, b, c, d) = try await mail.phones(namespaces)
        let group = try await a.service.create(title: "First", peers: [b.id, c.id])
        _ = try await a.service.create(title: "Second", peers: [b.id, c.id])
        try await b.service.refresh()
        let state = try await b.state()
        XCTAssertEqual(state.groups.count, 2)
        await mail.fail("omit")
        try await b.service.refresh()
        let after = try await b.state()
        XCTAssertTrue(after.groups.values.allSatisfy(\.active))
        let stale = try await a.state().roster(for: group)
        try await c.service.refresh()
        try await c.service.leave(group)
        do {
            try await a.service.replace(stale, peers: [b.id, c.id, d.id])
            XCTFail("Stale choice was resubmitted")
        } catch {}
        let updated = try await a.state().roster(for: group)
        XCTAssertEqual(Set(updated.members.map(\.id)), [a.id, b.id])
    }

    func testInvalidSelectionsAndCapacity() async throws {
        let (a, b, c, d) = try await mail.phones(namespaces)
        await mail.limit(3)
        try await a.vault.transaction { $0.contacts[d.id]?.remoteVerified = false }
        for (title, peers) in [("  ", [b.id, c.id]), (String(repeating: "👋", count: 33), [b.id, c.id]),
                               ("Name", [b.id]), ("Name", [b.id, b.id]), ("Name", [b.id, d.id]),
                               ("Name", [a.id, b.id])] {
            do {
                _ = try await a.service.create(title: title, peers: peers)
                XCTFail("Invalid selection")
            } catch {}
        }
        try await a.vault.transaction { $0.contacts[d.id]?.remoteVerified = true }
        do {
            _ = try await a.service.create(title: "Name", peers: [b.id, c.id, d.id])
            XCTFail("Exceeded server capacity")
        } catch {}
        let state = try await a.state()
        XCTAssertTrue(state.groups.isEmpty)
        XCTAssertEqual(state.groupCapacity, 3)
        _ = try await a.service.create(title: String(repeating: "👋", count: 32), peers: [b.id, c.id])
    }

    func testGroupRefreshFailureDoesNotBlockDM() async throws {
        let (a, b, _, _) = try await mail.phones(namespaces)
        _ = try await a.exchange.sendText("Hi", to: b.id, expectedPolicy: .initial)
        try await a.sync()
        await mail.fail("list")
        do { try await b.sync() } catch URLError.timedOut {}
        let state = try await b.state()
        XCTAssertEqual(state.history.values.map(\.content), [.text("Hi")])
    }

    func testTimerRetainedAfterExpiryAndDeparture() async throws {
        let (a, b, c, _) = try await mail.phones(namespaces)
        let group = try await a.service.create(title: "Circle", peers: [b.id, c.id])
        try await b.service.refresh()
        try await c.service.refresh()
        try await b.verify(c, in: group)
        try await c.verify(b, in: group)
        try await b.sync()
        try await c.sync()
        try await b.sync()
        let policy = ChatPolicy(duration: .oneHour, revision: 1, author: c.id)
        let expiry = Int64(Date().timeIntervalSince1970 * 1000) - 3_600_000
        let timer = try await c.vault.transaction { state in
            let proof = try state.groupProof(for: b.card, in: group)
            let engine = SignalEngine(id: c.id, records: state.records, pins: [b.id: b.card.identityKey])
            let control = GroupTimerPacket(proof: proof, revision: 1, messageID: UUID(), deliveryID: UUID(),
                                           expiresAt: expiry, expectedPolicy: PolicyStamp(.initial), policy: policy)
            let sealed = try engine.seal(JSONEncoder().encode(control), to: b.id)
            state.records = try engine.records()
            state.groups[group]?.roster.policy = policy
            let copy = ControlPacket(sealed)
            let digest = try copy.delivery(to: b.id, id: control.deliveryID, expiresAt: expiry).digest(sender: c.id)
            let receipt = GroupReceipt(groupID: group, revision: 1, sender: GroupParticipant(proof.sender),
                                       messageID: control.messageID, expiresAt: expiry,
                                       expectedPolicy: PolicyStamp(.initial), verificationPeer: nil,
                                       recipient: GroupParticipant(proof.recipient), deliveryID: control.deliveryID,
                                       digest: digest)
            return TimerSetting(group: receipt, copy: copy)
        }
        try await mail.timer(timer, policy: PolicyStamp(policy))
        try await c.service.leave(group)
        try await b.service.refresh()
        let updated = try await b.state()
        XCTAssertEqual(try updated.roster(for: group).policy, policy)
        await mail.fail("omit")
        let reopened = try Vault(namespace: b.namespace)
        try await GroupService(vault: reopened, relay: b.relay).refresh()
        let after = try await reopened.inspect { state, _ in try state.roster(for: group) }
        XCTAssertEqual(after.policy, policy)
        XCTAssertEqual(after.revision, 2)
    }

    func testFailedCommitSendsNothing() async throws {
        let (a, b, c, _) = try await mail.phones(namespaces)
        let writes = Mutex(0)
        let vault = try Vault(namespace: a.namespace, writeFile: { data, url, options in
            // Let the capacity update through. Fail the introduction transaction.
            if writes.withLock({ count in count += 1; return count }) == 2 { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: url, options: options)
        })
        do {
            _ = try await GroupService(vault: vault, relay: a.relay).create(title: "Circle", peers: [b.id, c.id])
            XCTFail("Sent without persisting Signal progress")
        } catch CocoaError.fileWriteOutOfSpace {}
        let sent = await mail.requests
        XCTAssertTrue(sent.isEmpty)
        let after = try await a.state()
        XCTAssertNil(after.pendingGroupChanges)
        XCTAssertTrue(after.groups.isEmpty)
        let group = try await a.service.create(title: "Circle", peers: [b.id, c.id])
        try await b.service.refresh()
        let received = try await b.state()
        XCTAssertEqual(try received.roster(for: group).revision, 1)
    }

    func testSuspensionAfterLostResponseRecoversWithoutResubmitting() async throws {
        let (a, b, c, _) = try await mail.phones(namespaces)
        await mail.fail("change")
        do {
            _ = try await a.service.create(title: "Circle", peers: [b.id, c.id])
            XCTFail("Expected a lost response")
        } catch URLError.timedOut {}
        try await a.vault.transaction { $0.suspend(c.id) }
        do {
            try await a.service.refresh()
            XCTFail("Suspended identity was accepted")
        } catch Pairing.Failure.identityChanged {}
        let sent = await mail.requests
        XCTAssertEqual(sent.count, 1)
        let after = try await a.state()
        let group = try XCTUnwrap(after.groups.keys.first)
        XCTAssertEqual(try after.roster(for: group).revision, 1)
        XCTAssertThrowsError(try after.audience(for: group))
        try await a.service.replace(try after.roster(for: group), peers: [b.id])
        let managed = try await a.state()
        XCTAssertEqual(try managed.audience(for: group).members.count, 2)
    }

    func testDigestMatchesSharedVector() throws {
        let sender = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let delivery = Envelope(deliveryID: UUID().uuidString.lowercased(),
                                recipient: "22222222-2222-4222-8222-222222222222", expiresAt: 1_800_000_000_000,
                                kind: 2, packet: Data([255, 239]), attachmentID: nil, ciphertext: nil, sender: nil)
        XCTAssertEqual(try delivery.digest(sender: sender).base64EncodedString(), "CIY7vNVnnJSl/ChIynfedb4jndk2ptC/bqBpOWCASwg=")
    }
}

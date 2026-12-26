import SignalKit
import Synchronization
import UIKit
import XCTest
@testable import Mirage

@MainActor
final class GroupExchangeTests: XCTestCase {
    private let namespaces = (0..<4).map { _ in UUID() }
    private let mail = GroupMailbox()

    override func tearDown() async throws {
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: id.uuidString))
        }
    }

    private func photo() throws -> SealedPhoto {
        try PhotoCodec.prepare(UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4))
            .jpegData(withCompressionQuality: 1) { $0.fill(CGRect(x: 0, y: 0, width: 4, height: 4)) })
    }

    private func setup(verified: Bool = true) async throws -> (GroupPhone, GroupPhone, GroupPhone, GroupAudience) {
        let (a, b, c, _) = try await mail.phones(namespaces)
        let id = try await a.service.create(title: "Group", peers: [b.id, c.id])
        try await b.service.refresh()
        try await c.service.refresh()
        if verified {
            try await b.verify(c, in: id)
            try await c.verify(b, in: id)
            for phone in [b, c, b] { try await phone.sync() }
        }
        return (a, b, c, try await a.state().audience(for: id))
    }

    // C has sent a scoped check. B has both proofs and can post, but its
    // reciprocal check is still waiting in C's inbox.
    private func lateProof() async throws -> (GroupPhone, GroupPhone, GroupPhone, GroupAudience) {
        let (a, b, c, roster) = try await setup(verified: false)
        try await c.verify(b, in: roster.id)
        try await b.verify(c, in: roster.id)
        try await c.sync()
        try await b.sync()
        return (a, b, c, roster)
    }

    /// As for one friend: one commit has both.
    func testAQueuedTextIsNoLongerTyped() async throws {
        let (a, _, _, roster) = try await setup(), chat = ConversationID.group(roster.id), commits = Mutex(1)
        let vault = try Vault(namespace: a.namespace, beforeCommit: {
            let left = commits.withLock { left in
                left -= 1
                return left
            }
            if left < 0 { throw CocoaError(.fileWriteOutOfSpace) }
        })
        let exchange = Exchange(vault: vault, relay: a.relay)
        func typed() async throws -> String? { try await vault.inspect { state, _ in state.typedText?[chat.rowKey()] } }
        try await vault.transaction { $0.keepTyped("Dinner?", in: chat) }
        commits.withLock { $0 = 1 }
        _ = try await exchange.sendGroup(.photo(photo(), seconds: nil, retention: .saved), expected: roster)
        var kept = try await typed()
        XCTAssertEqual(kept, "Dinner?")
        commits.withLock { $0 = 1 }
        _ = try await exchange.sendGroup(.text("Dinner?"), expected: roster)
        kept = try await typed()
        XCTAssertNil(kept)
        let queued = try await Vault(namespace: a.namespace).inspect { state, _ in
            (state.typedText, state.history.values.contains { $0.content == .text("Dinner?") })
        }
        XCTAssertNil(queued.0)
        XCTAssertTrue(queued.1)
    }

    func testLateProofAfterAuthorDepartureUnlocksTimerAndEarlierContent() async throws {
        let (_, b, c, roster) = try await lateProof()
        _ = try await b.exchange.sendGroup(.timer(.sevenDays), expected: roster)
        try await b.sync()
        let updated = try await b.state().audience(for: roster.id)
        _ = try await b.exchange.sendGroup(.text("before departure"), expected: updated)
        try await b.sync()
        try await b.service.leave(roster.id)
        await mail.fail("contentFirst")
        try await c.sync()
        try await c.sync()
        let state = try await c.state()
        let group = try XCTUnwrap(state.groups[roster.id])
        XCTAssertEqual(group.roster.policy, ChatPolicy(duration: .sevenDays, revision: 1, author: b.id))
        XCTAssertNil(group.pendingPolicy)
        XCTAssertEqual(state.history.values.filter { $0.content == .setting }.count, 1)
        XCTAssertEqual(state.history.values.filter { $0.content == .text("before departure") }.count, 1)
        XCTAssertEqual(group.previous.first?.proofs.count, 2)
        XCTAssertTrue(group.proofs.isEmpty)
        XCTAssertFalse(state.canMessage(b.id, in: .group(roster.id)))
        XCTAssertFalse(state.canMessage(b.id, in: .direct(b.id)))
    }

    func testLateProofAfterRejoinOnlyCompletesOldPeriod() async throws {
        let (a, b, c, roster) = try await lateProof()
        _ = try await b.exchange.sendGroup(.text("old membership"), expected: roster)
        try await b.sync()
        try await b.service.leave(roster.id)
        try await a.sync()
        let reduced = try await a.state().roster(for: roster.id)
        try await a.service.replace(reduced, peers: [b.id, c.id])
        await mail.fail("contentFirst")
        try await c.sync()
        let state = try await c.state()
        let group = try XCTUnwrap(state.groups[roster.id])
        XCTAssertNotEqual(group.roster.member(b.id)?.period, roster.member(b.id)?.period)
        XCTAssertEqual(group.roster.member(b.id)?.startRevision, 3)
        XCTAssertEqual(state.history.values.map(\.content), [.text("old membership")])
        XCTAssertEqual(state.history.values.first?.group?.sender, roster.member(b.id))
        XCTAssertEqual(group.previous.first?.proofs.count, 2)
        // This phone repeats its own check for the new membership. Theirs was for the old one.
        XCTAssertEqual(group.proofs.map(\.sender.id), [c.id])
        XCTAssertEqual(group.proofs.first?.recipient, group.roster.member(b.id))
        XCTAssertNoThrow(try state.audience(for: roster.id))
    }

    func testLateProofAndMissedTimerAfterRecipientRemovalStayInArchive() async throws {
        let (a, b, c, roster) = try await lateProof()
        _ = try await b.exchange.sendGroup(.timer(.fiveMinutes), expected: roster)
        try await b.sync()
        let updated = try await b.state().audience(for: roster.id)
        let saved = try photo()
        _ = try await b.exchange.sendGroup(.text("sent before removal"), expected: updated)
        _ = try await b.exchange.sendGroup(.photo(saved, seconds: 3, retention: .saved), expected: updated)
        try await b.sync()
        try await a.sync()
        try await a.service.remove(c.id, from: updated)
        await mail.fail("contentFirst")
        try await c.sync()
        let state = try await c.state()
        let group = try XCTUnwrap(state.groups[roster.id])
        XCTAssertFalse(group.active)
        XCTAssertTrue(group.proofs.isEmpty)
        XCTAssertEqual(group.previous.first?.proofs.count, 2)
        XCTAssertEqual(group.roster.policy, .initial)
        XCTAssertEqual(group.previous.first?.roster.policy, .initial)
        XCTAssertNil(group.appliedTimer)
        XCTAssertNil(group.pendingPolicy)
        XCTAssertEqual(state.history.count, 2)
        XCTAssertTrue(state.history.values.contains { $0.content == .text("sent before removal") })
        XCTAssertEqual(state.inbox.first?.snap.key, saved.key)
        for item in state.history.values {
            XCTAssertEqual(item.policy, ChatPolicy(duration: .fiveMinutes, revision: 1, author: b.id))
            XCTAssertNil(item.deadline)
        }
        XCTAssertFalse(state.canMessage(b.id, in: .group(roster.id)))
    }

    func testSkippedAdmissionBeforeAuthorLeaves() async throws {
        try await checkSkippedAdmission(.authorLeft)
    }

    func testSkippedAdmissionBeforeRecipientRemoval() async throws {
        try await checkSkippedAdmission(.removed)
    }

    func testSkippedAdmissionBeforeRecipientRejoinsDoesNotIncludeGap() async throws {
        try await checkSkippedAdmission(.rejoined)
    }

    private enum Departure { case authorLeft, removed, rejoined }

    private func checkSkippedAdmission(_ departure: Departure) async throws {
        let (a, b, c, d) = try await mail.phones(namespaces)
        let id = try await a.service.create(title: "Circle", peers: [b.id, c.id, d.id])
        for phone in [b, c, d] { try await phone.service.refresh() }
        try await c.verify(b, in: id)
        try await c.sync()
        let first = try await mail.save(id)
        try await d.service.leave(id)
        try await b.sync()
        try await b.verify(c, in: id)
        let roster = try await b.state().audience(for: id)
        XCTAssertEqual(roster.revision, 2)
        let text = try await b.exchange.sendGroup(.text("before departure"), expected: roster)
        let image = try await b.exchange.sendGroup(.photo(photo(), seconds: 3, retention: .saved), expected: roster)
        try await b.sync()
        if departure == .authorLeft {
            try await b.service.leave(id)
        } else {
            try await a.sync()
            try await a.service.remove(c.id, from: roster)
            if departure == .rejoined {
                try await b.sync()
                let reduced = try await b.state().audience(for: id)
                _ = try await b.exchange.sendGroup(.text("during absence"), expected: reduced)
                try await b.sync()
                try await a.service.replace(reduced, peers: [b.id, c.id])
            }
        }

        // Simulate an active listing which has not caught up with the deliveries.
        let latest = try await mail.save(id)
        try await mail.restore(first)
        try await c.sync()
        let stale = try await c.state()
        XCTAssertTrue(stale.history.isEmpty && stale.inbox.isEmpty)
        try await mail.restore(latest)
        await mail.fail("contentFirst")
        try await c.sync()
        let state = try await c.state()
        let group = try XCTUnwrap(state.groups[id])
        XCTAssertEqual(group.active, departure != .removed)
        switch departure {
        case .authorLeft: XCTAssertEqual(group.roster.revision, 3)
        case .removed: XCTAssertEqual(group.roster.revision, 1)
        case .rejoined:
            XCTAssertEqual(group.roster.member(c.id)?.startRevision, 4)
            XCTAssertNotEqual(group.roster.member(c.id)?.period, roster.member(c.id)?.period)
            XCTAssertNoThrow(try state.audience(for: id))
        }
        XCTAssertEqual(group.previous.first?.proofs.count, 2)
        XCTAssertEqual(group.proofs.map(\.sender.id), departure == .rejoined ? [c.id] : [])
        XCTAssertEqual(state.canMessage(b.id, in: .group(id)), departure == .rejoined)
        XCTAssertEqual(state.history.count, 2)
        XCTAssertEqual(state.inbox.count, 1)
        for item in state.history.values {
            XCTAssertEqual(item.group?.revision, 2)
            XCTAssertEqual(item.group?.owner, roster.member(c.id))
            XCTAssertEqual(item.group?.sender, roster.member(b.id))
            XCTAssertNil(item.deadline)
        }

        // Viewing an accepted local copy outlives the short delivery archive.
        try await c.vault.transaction { $0.groups[id]?.previous = [] }
        let reopened = try Vault(namespace: c.namespace)
        let thread = try await reopened.inspect { state, vault in
            VerifiedThread(for: .group(id), state: state, vault: vault)
        }
        let row = try XCTUnwrap(thread?.items.first { $0.group?.messageID == text })
        let saved = try XCTUnwrap(thread?.items.first { $0.group?.messageID == image })
        let viewer = Viewer(vault: reopened)
        viewer.update(thread, deadline: nil)
        defer { viewer.setActive(false) }
        XCTAssertFalse(viewer.canReveal(row))
        XCTAssertFalse(viewer.canReveal(saved))
        let marked = try await viewer.markSeen(row.id, in: .group(id))
        XCTAssertTrue(marked)
        _ = try await viewer.open(saved.id, now: Date())
        let seen = try await reopened.inspect { state, _ in Array(state.history.values) }
        for item in seen {
            XCTAssertEqual(item.deadline, try XCTUnwrap(item.seenAt) + 86_400)
        }
    }

    func testLateProofCannotReviveExpiredOrSuspendedGrant() async throws {
        let (_, b, c, roster) = try await setup(verified: false)
        try await c.verify(b, in: roster.id)
        try await b.verify(c, in: roster.id)
        let sender = try await b.state()
        let pending = try XCTUnwrap(sender.groups[roster.id]?.pendingConfirmations.first)
        try await b.service.leave(roster.id)
        try await c.service.refresh()
        let state = try await c.state()
        let proof = pending.confirmation
        var expired = state
        let prior = try XCTUnwrap(state.groups[roster.id]?.previous.first)
        expired.groups[roster.id]?.previous = [PreviousRoster(roster: prior.roster, proofs: prior.proofs,
                                                              expiresAt: .distantPast)]
        XCTAssertFalse(try expired.receiveGroupConfirmation(pending.packet, expected: proof, relayExpiry: proof.expiresAt))
        var suspended = state
        suspended.suspend(b.id)
        XCTAssertFalse(try suspended.receiveGroupConfirmation(pending.packet, expected: proof, relayExpiry: proof.expiresAt))
        XCTAssertTrue(suspended.groups[roster.id]?.previous.first?.proofs.isEmpty == true)
        XCTAssertFalse(suspended.records.hasSession(with: b.id))
        var unchanged = state
        XCTAssertTrue(try unchanged.receiveGroupConfirmation(pending.packet, expected: proof, relayExpiry: proof.expiresAt))
    }

    func testOpenReceiptsAreScopedToOriginalGroupCopies() async throws {
        let (a, b, c, roster) = try await setup()
        let message = try await b.exchange.sendGroup(.photo(photo(), seconds: 4, retention: .saved), expected: roster)
        try await b.sync()
        let first = try await b.state()
        let sent = try XCTUnwrap(first.history.values.first { $0.group?.messageID == message })
        let targets = try XCTUnwrap(sent.openTargets)
        XCTAssertEqual(Set(targets.values.map(\.token)).count, 2)
        XCTAssertFalse(first.canMessage(c.id, in: .direct(c.id)))

        for phone in [c, a] {
            try await phone.sync()
            try await phone.vault.transaction { state in
                let item = try XCTUnwrap(state.history.values.first { $0.group?.messageID == message })
                XCTAssertEqual(item.openToken, targets[phone.id]?.token)
                state.markSeen(item.id, at: Date())
                state.noteSnapDisplayed(item.id, at: Date())
                XCTAssertEqual(state.pendingOpens?.count, 1)
            }
            try await phone.sync()
            try await b.sync()
            let updated = try await b.state()
            XCTAssertEqual(updated.history[sent.id]?.openedCount, phone.id == c.id ? 1 : 2)
            XCTAssertEqual(updated.history.count, first.history.count)
            XCTAssertFalse(updated.canMessage(c.id, in: .direct(c.id)))
        }
        // A receipt for one recipient cannot be used by another or as a DM.
        var copy = first
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let token = try XCTUnwrap(targets[c.id]?.token)
        for (sender, scope) in [(a.id, Optional(roster.id)), (c.id, nil), (c.id, UUID())] {
            let notice = SnapOpen(deliveryID: UUID(), expiresAt: now + Snap.lifetimeMilliseconds,
                                  sender: sender, recipient: b.id, groupID: scope, token: token)
            try copy.acceptOpen(notice, from: sender, delivery: notice.deliveryID,
                                expiry: notice.expiresAt, now: now, ready: [roster.id])
            XCTAssertEqual(copy.history[sent.id]?.openedCount, 0)
            XCTAssertFalse(copy.holdsOpens)
        }
        // One that arrives while the group can't refresh is kept, and checked again before it counts.
        let notice = SnapOpen(deliveryID: UUID(), expiresAt: now + Snap.lifetimeMilliseconds,
                              sender: c.id, recipient: b.id, groupID: roster.id, token: token)
        try copy.acceptOpen(notice, from: c.id, delivery: notice.deliveryID,
                            expiry: notice.expiresAt, now: now, ready: [])
        XCTAssertTrue(copy.holdsOpens)
        XCTAssertEqual(copy.history[sent.id]?.openedCount, 0)
        for trusted in [true, false] {
            var later = copy
            if !trusted { later.suspend(c.id) }
            later.settleOpens(now: now, ready: [roster.id])
            XCTAssertEqual(later.history[sent.id]?.openedBy, trusted ? [c.id] : nil)
            XCTAssertFalse(later.holdsOpens)
        }
    }

    func testLeavingBeforeSyncDropsPendingGroupOpen() async throws {
        let (_, b, c, roster) = try await setup()
        _ = try await b.exchange.sendGroup(.photo(photo(), seconds: nil, retention: .saved), expected: roster)
        try await b.sync()
        try await c.sync()
        try await c.vault.transaction { state in
            let item = try XCTUnwrap(state.inbox.first)
            state.markSeen(item.id, at: Date())
            state.noteSnapDisplayed(item.id, at: Date())
            XCTAssertEqual(state.pendingOpens?.count, 1)
        }
        try await c.service.leave(roster.id)
        try await c.sync()
        try await b.sync()
        let after = try await c.state()
        XCTAssertTrue(after.pendingOpens?.isEmpty != false)
        let result = try await b.state()
        XCTAssertTrue(result.history.values.allSatisfy { $0.openedCount == 0 })
    }

    func testSingleHistoryRow() async throws {
        let (a, b, c, roster) = try await setup()
        let message = try await a.exchange.sendGroup(.text("one logical message"), expected: roster)
        let queued = try await a.state()
        let item = try XCTUnwrap(queued.history.values.first)
        XCTAssertEqual(queued.history.count, 1)
        XCTAssertEqual(item.conversation, .group(roster.id))
        XCTAssertEqual(item.author, a.id)
        XCTAssertEqual(item.group?.messageID, message)
        XCTAssertNotEqual(item.id, message)
        XCTAssertEqual(item.status, .queued)
        try await a.sync()
        let uploads = await mail.uploads.filter { $0.messageID == message }.map(\.delivery)
        XCTAssertEqual(Set(uploads.map(\.recipient)), [b.id.relayID, c.id.relayID])
        XCTAssertEqual(Set(uploads.map(\.packet)).count, 2)
        XCTAssertEqual(Set(uploads.map(\.deliveryID)).count, 2)
        XCTAssertFalse(uploads.contains { $0.deliveryID == message.relayID || $0.deliveryID == item.id.relayID })
        let sent = try await a.state()
        XCTAssertEqual(sent.history[item.id]?.status, .sent)
        XCTAssertEqual(sent.history[item.id]?.progress?.sent, 2)
        for phone in [b, c] {
            try await phone.sync()
            let received = try await phone.state()
            XCTAssertEqual(received.history.values.map(\.content), [.text("one logical message")])
            XCTAssertEqual(received.history.values.first?.author, a.id)
            XCTAssertEqual(received.history.values.first?.group?.messageID, message)
            XCTAssertTrue(Inbox(received).activity.isEmpty)
        }
    }

    func testTextBoundariesAndMissingProof() async throws {
        let (_, b, c, roster) = try await setup(verified: false)
        do {
            _ = try await b.exchange.sendGroup(.text("not yet"), expected: roster)
            XCTFail("Unverified member")
        } catch Pairing.Failure.notReady {}
        try await b.verify(c, in: roster.id)
        try await c.verify(b, in: roster.id)
        try await c.sync()
        try await b.sync()
        let body = String(repeating: "é", count: 2048)
        do {
            _ = try await b.exchange.sendGroup(.text(body + "!"), expected: roster)
            XCTFail("4,097 bytes")
        } catch ChatPacket.Failure.invalidText {}
        _ = try await b.exchange.sendGroup(.text(body), expected: roster)
        try await b.sync()
        await mail.fail("contentFirst")
        try await c.sync()
        let state = try await c.state()
        XCTAssertEqual(state.history.values.map(\.content), [.text(body)])
        XCTAssertFalse(state.canMessage(b.id, in: .direct(b.id)))
    }

    func testStaleQueuedAudience() async throws {
        let (a, b, c, roster) = try await setup()
        let id = try await b.exchange.sendGroup(.photo(photo(), seconds: 10, retention: .replay), expected: roster)
        try await a.service.remove(c.id, from: roster)
        try await b.sync()
        let stale = try await b.state()
        let uploads = await mail.uploads
        XCTAssertTrue(uploads.filter { $0.messageID == id }.isEmpty)
        XCTAssertTrue(stale.attachmentIDs.isEmpty)
        XCTAssertTrue(stale.inbox.isEmpty)
        XCTAssertEqual(stale.history.values.first?.status, .failed)
        XCTAssertEqual(stale.history.values.first?.progress?.requiresReview, true)
        do {
            _ = try await b.exchange.sendGroup(.text("changed"), expected: roster)
            XCTFail("Accepted stale review")
        } catch GroupService.Failure.conflict {}
    }

    func testUncertainAdmissionAfterRemoval() async throws {
        let (a, b, c, roster) = try await setup()
        let id = try await b.exchange.sendGroup(.text("before removal"), expected: roster)
        await mail.fail("admitted")
        do { try await b.sync(); XCTFail("Lost reply") } catch URLError.timedOut {}
        try await a.service.remove(c.id, from: roster)
        let restart = Exchange(vault: try Vault(namespace: b.namespace), relay: b.relay)
        try await restart.sync(now: Date() + 90)
        let attempts = await mail.admissions.filter { $0.messageID == id }
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(attempts.first, attempts.last)
        for phone in [a, c] {
            try await phone.sync()
            let state = try await phone.state()
            XCTAssertEqual(state.history.values.map(\.content), [.text("before removal")])
            XCTAssertEqual(state.history.values.first?.group?.revision, 1)
        }
        let removed = try await c.state()
        XCTAssertEqual(removed.groups[roster.id]?.active, false)
    }

    func testAMemberWithoutRoomHoldsUpNobodyElse() async throws {
        let (a, b, c, roster) = try await setup()
        let first = try await a.exchange.sendGroup(.text("One"), expected: roster)
        let second = try await a.exchange.sendGroup(.text("Two"), expected: roster)
        await mail.fail("quota-" + b.id.relayID)
        let start = Date()
        for (seconds, waiting, next) in [(0.0, [b.id], 60), (20, [b.id], 40), (62, [], nil)] as [(Double, [UUID], Int?)] {
            let resend = try await a.resend(now: start + seconds)
            assertClose(resend, next, "\(seconds)")
            let sent = try await a.state()
            for (message, expected) in [(first, waiting), (second, [])] {
                let item = try XCTUnwrap(sent.history.values.first { $0.group?.messageID == message })
                XCTAssertEqual(item.progress?.recipients.filter { $0.value == .queued }.map(\.key), expected, "\(seconds)")
            }
            for (phone, texts) in [(b, waiting.isEmpty ? 2 : 1), (c, 2)] {
                try await phone.sync()
                let received = try await phone.state().history.count
                XCTAssertEqual(received, texts, "\(seconds)")
            }
        }
    }

    /// The clock was ten hours ahead when the relay refused, and each wait ends by that clock.
    func testAGroupMessageIsSentAgainOnceTheClockIsRight() async throws {
        let (a, b, c, roster) = try await setup()
        for fault in ["admitted", "quota-" + b.id.relayID] {
            _ = try await a.exchange.sendGroup(.text(fault), expected: roster)
            await mail.fail(fault)
            do { try await a.sync(now: Date() + 36_000) } catch URLError.timedOut where fault == "admitted" {}
            var state = try await a.state()
            XCTAssertEqual(state.groupOutbox.count, 1, fault)
            try await a.sync()
            state = try await a.state()
            XCTAssertTrue(state.groupOutbox.isEmpty, fault)
        }
        for phone in [b, c] {
            try await phone.sync()
            let received = try await phone.state().history.count
            XCTAssertEqual(received, 2)
        }
    }

    func testACheckWaitsForAMemberWithoutRoomWhileAnotherGoesOut() async throws {
        let (a, b, c, d) = try await mail.phones(namespaces)
        let id = try await a.service.create(title: "Group", peers: [b.id, c.id, d.id])
        try await b.service.refresh()
        for member in [c, d] { try await b.verify(member, in: id) }
        let start = Date()
        await mail.fail("quota-" + c.id.relayID)
        for (seconds, tries, expected, next) in [(0.0, 1, [c.id], 2), (1, 1, [c.id], 1),
                                                 (30, 2, [], nil)] as [(Double, Int, [UUID], Int?)] {
            let resend = try await b.resend(now: start + seconds)
            assertClose(resend, next, "\(seconds)")
            let sent = await mail.uploads.map(\.delivery.recipient)
            XCTAssertEqual([c, d].map { phone in sent.count { $0 == phone.id.relayID } }, [tries, 1], "\(seconds)")
            let waiting = try await b.state().groups[id]?.pendingConfirmations.map(\.confirmation.proof.recipient.id)
            XCTAssertEqual(waiting, expected, "\(seconds)")
        }
    }

    func testPartialRetry() async throws {
        let (a, b, c, roster) = try await setup()
        let message = try await a.exchange.sendGroup(.text("backoff"), expected: roster)
        await mail.fail("quota-" + c.id.relayID)
        try await a.sync()
        let partial = try await a.state()
        let item = try XCTUnwrap(partial.history.values.first)
        XCTAssertEqual(item.status, .partial)
        XCTAssertEqual(item.progress?.sent, 1)
        XCTAssertEqual(item.progress?.queued, 1)
        try await a.sync()
        let stalled = await mail.uploads.filter { $0.messageID == message }
        XCTAssertEqual(stalled.count, 2)
        try await a.sync(now: Date() + 120)
        let retried = await mail.uploads.filter { $0.messageID == message }.map(\.delivery)
        XCTAssertEqual(retried.filter { $0.recipient == b.id.relayID }.count, 1)
        let attempts = retried.filter { $0.recipient == c.id.relayID }
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(attempts.first?.packet, attempts.last?.packet)
        XCTAssertEqual(attempts.first?.deliveryID, attempts.last?.deliveryID)
        let sent = try await a.state()
        XCTAssertEqual(sent.history[item.id]?.status, .sent)
    }

    /// Admits and sends anything as a group message, the way a later build or a broken one might.
    private func post(_ content: (GroupMessageContext, UUID, UUID) throws -> Data, from sender: GroupPhone, to peer: GroupPhone,
                      in roster: GroupAudience, media: Data? = nil, video: Bool = false, issuedAt: Int64) async throws -> UUID {
        let delivery = UUID(), attachment = UUID(), expiry = issuedAt + Snap.lifetimeMilliseconds
        let context = try GroupMessageContext(groupID: roster.id, revision: roster.revision, messageID: UUID(),
                                              sender: XCTUnwrap(roster.member(sender.id)), owner: XCTUnwrap(roster.member(peer.id)))
        let bytes = try content(context, delivery, attachment)
        let packet = try await sender.vault.transaction { state in
            let engine = SignalEngine(id: sender.id, records: state.records, pins: [peer.id: peer.card.identityKey])
            let packet = try engine.seal(bytes, to: peer.id)
            state.records = try engine.records()
            return ControlPacket(packet)
        }
        var envelope = packet.delivery(to: peer.id, id: delivery, expiresAt: expiry,
                                       attachment: media == nil && !video ? nil : attachment, bytes: media)
        if video { envelope.videoManifest = manifest(attachment) }
        let entry = GroupEntry(recipient: GroupParticipant(context.owner), deliveryID: delivery,
                               digest: try envelope.digest(sender: sender.id))
        let batch = GroupBatch(groupID: roster.id, revision: roster.revision, sender: GroupParticipant(context.sender),
                               messageID: context.messageID, expiresAt: expiry,
                               expectedPolicy: media == nil ? PolicyStamp(.initial) : nil, verificationPeer: nil, entries: [entry])
        let relay = try await sender.relay.authenticated(sender.state().enrolled())
        _ = try await relay.post(.groupAdmit, batch, as: GroupAdmission.self)
        _ = try await relay.post(.groupSend, GroupUpload(groupID: roster.id, messageID: context.messageID, delivery: envelope),
                                 as: Empty.self)
        return delivery
    }

    private func manifest(_ attachment: UUID) -> VideoManifest {
        VideoManifest(attachmentID: attachment, parts: [.init(index: 0, size: 100, digest: Data(repeating: 7, count: 32))])
    }

    func testAGroupMessageThatOpensAndCannotBeReadIsSettledOnce() async throws {
        let (a, b, _, roster) = try await setup()
        let now = Int64(Date().timeIntervalSince1970 * 1000), image = try photo()
        func packet(_ context: GroupMessageContext, _ delivery: UUID, version: Int = 1,
                    _ payload: GroupPacket.Payload) throws -> Data {
            try JSONEncoder().encode(GroupPacket(version: version, context: context, deliveryID: delivery, issuedAt: now,
                                                 expiresAt: now + Snap.lifetimeMilliseconds, payload: payload))
        }
        func poll(_ content: Data, _ kind: String) -> Data {
            Data(String(decoding: content, as: UTF8.self).replacingOccurrences(of: "\"\(kind)\"", with: "\"poll\"").utf8)
        }
        func snap(_ context: GroupMessageContext, _ attachment: UUID, message: UUID? = nil) throws -> GroupPacket.Payload {
            .photo(try Snap(senderID: a.id, recipientID: b.id, issuedAt: now, digest: image.digest, key: image.key,
                            messageID: message ?? context.messageID, attachmentID: attachment, groupID: roster.id))
        }
        let cases: [(String, Data?, (GroupMessageContext, UUID, UUID) throws -> Data)] = [
            ("no shape", nil, { _, _, _ in Data("untyped".utf8) }),
            ("unknown kind", nil, { context, id, _ in try poll(packet(context, id, .text("Hello", .initial)), "text") }),
            ("later version", nil, { context, id, _ in try packet(context, id, version: 2, .text("Hello", .initial)) }),
            ("blank", nil, { context, id, _ in try packet(context, id, .text(" \n", .initial)) }),
            ("photo with no shape", image.ciphertext, { _, _, _ in Data("untyped".utf8) }),
            ("unknown kind of photo", image.ciphertext, { context, id, photo in
                try poll(packet(context, id, snap(context, photo)), "photo")
            }),
            ("photo of another message", image.ciphertext, { context, id, photo in
                try packet(context, id, snap(context, photo, message: UUID()))
            })
        ]
        for (name, media, content) in cases {
            let delivery = try await post(content, from: a, to: b, in: roster, media: media, issuedAt: now)
            for attempt in 1...2 {
                do { try await b.sync() } catch { XCTFail("\(name), sync \(attempt): \(error)") }
                let fetched = await mail.fetched.filter { $0 == delivery.relayID }
                XCTAssertEqual(fetched.count, 1, "\(name), sync \(attempt)")
            }
            let state = try await b.state()
            XCTAssertTrue(state.history.isEmpty && state.attachmentIDs.isEmpty, name)
            // Opening it moved the session, and that was kept.
            let upload = await mail.uploads.last { $0.delivery.deliveryID == delivery.relayID }?.delivery
            let packet = try XCTUnwrap(upload.map { Packet(kind: $0.kind, bytes: $0.packet) })
            let engine = SignalEngine(id: b.id, records: state.records, pins: [a.id: a.card.identityKey])
            XCTAssertThrowsError(try engine.open(packet, from: a.id), name) { XCTAssertTrue($0 is UnreadablePacket, name) }
        }
        _ = try await a.exchange.sendGroup(.text("Still here"), expected: roster)
        try await a.sync()
        try await b.sync()
        let after = try await b.state()
        XCTAssertEqual(after.history.values.map(\.content), [.text("Still here")])
    }

    func testAGroupMessageIsTriedAgainWhileTheClockIsSlow() async throws {
        let (a, b, _, roster) = try await setup()
        _ = try await a.exchange.sendGroup(.text("Hello"), expected: roster)
        try await a.sync()
        let before = await mail.fetched.count
        for attempt in 1...2 {
            do {
                try await b.sync(now: Date() - 360)
                XCTFail("Expected another try later")
            } catch ChatPacket.Failure.wrongClock {}
            let fetched = await mail.fetched.count
            XCTAssertEqual(fetched, before + attempt)
        }
        try await b.sync()
        let state = try await b.state()
        XCTAssertEqual(state.history.values.map(\.content), [.text("Hello")])
    }

    // MARK: Direct deliveries from a member who isn't a friend

    /// Sends directly to someone who only shares a group with this phone, as if they were friends.
    private func postDirect(from sender: GroupPhone, to peer: GroupPhone, media: Data? = nil, video: Bool = false,
                            _ content: (UUID, UUID, Int64) throws -> Data) async throws -> Envelope {
        let delivery = UUID(), attachment = UUID(), now = Int64(Date().timeIntervalSince1970 * 1000)
        let bytes = try content(delivery, attachment, now)
        let packet = try await sender.vault.transaction { state in
            let engine = SignalEngine(id: sender.id, records: state.records, pins: [peer.id: peer.card.identityKey])
            let packet = try engine.seal(bytes, to: peer.id)
            state.records = try engine.records()
            return ControlPacket(packet)
        }
        var envelope = packet.delivery(to: peer.id, id: delivery, expiresAt: now + Snap.lifetimeMilliseconds,
                                       attachment: media == nil && !video ? nil : attachment, bytes: media)
        if video { envelope.videoManifest = manifest(attachment) }
        let relay = try await sender.relay.authenticated(sender.state().enrolled())
        _ = try await relay.post(.send, envelope, as: Empty.self)
        return envelope
    }

    private func directText(_ body: String, from sender: GroupPhone, to peer: GroupPhone) async throws -> Envelope {
        try await postDirect(from: sender, to: peer) { delivery, _, now in
            try JSONEncoder().encode(ChatPacket(version: 1, deliveryID: delivery, senderID: sender.id, recipientID: peer.id,
                                                issuedAt: now, expiresAt: now + Snap.lifetimeMilliseconds,
                                                payload: .text(body: body, policy: .initial)))
        }
    }

    private func fetches(of envelope: Envelope) async -> Int {
        await mail.fetched.filter { $0 == envelope.deliveryID }.count
    }

    func testDirectDeliveriesFromAMemberWhoIsNotAFriendAreSettledOnce() async throws {
        let (_, b, c, roster) = try await setup()
        let image = try photo()
        let text = try await directText("Hello", from: b, to: c)
        let photo = try await postDirect(from: b, to: c, media: image.ciphertext) { delivery, attachment, now in
            try JSONEncoder().encode(Snap(senderID: b.id, recipientID: c.id, issuedAt: now, digest: image.digest, key: image.key,
                                          messageID: delivery, attachmentID: attachment))
        }
        let video = try await postDirect(from: b, to: c, video: true) { _, _, _ in Data("untyped".utf8) }
        for attempt in 1...2 {
            try await c.sync()
            for (name, envelope) in [("text", text), ("photo", photo), ("video", video)] {
                let count = await fetches(of: envelope)
                XCTAssertEqual(count, 1, "\(name), sync \(attempt)")
            }
        }
        let state = try await c.state()
        XCTAssertTrue(state.history.isEmpty && state.attachmentIDs.isEmpty && state.videoInbox.isEmpty)
        XCTAssertFalse(state.canMessage(b.id, in: .direct(b.id)))
        let engine = SignalEngine(id: c.id, records: state.records, pins: [b.id: b.card.identityKey])
        XCTAssertThrowsError(try engine.open(Packet(kind: text.kind, bytes: text.packet), from: b.id)) {
            XCTAssertTrue($0 is UnreadablePacket, "Opening the text moved the session, and that was kept")
        }
        _ = try await b.exchange.sendGroup(.text("To everyone"), expected: roster)
        try await b.sync()
        try await c.sync()
        let after = try await c.state()
        XCTAssertEqual(after.history.values.map(\.content), [.text("To everyone")])
    }

    func testDirectContentWaitsForAnAnswerToThisPhonesRequest() async throws {
        let (_, b, c, _) = try await setup()
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let request = PendingFriendRequest(id: UUID(), inviteID: nil, issuer: b.card, requester: c.card,
                                           peerGeneration: try await c.state().contacts[b.id]!.suspensionGeneration,
                                           challengeDigest: Data(repeating: 1, count: 32), issuedAt: now,
                                           expiresAt: now + FriendLink.lifetime, name: "Casey")
        try await c.vault.transaction { state in state.store(request, pin: try XCTUnwrap(state.contacts[b.id])) }
        let text = try await directText("Hello", from: b, to: c)
        for _ in 1...2 { try await c.sync() }
        let waiting = await fetches(of: text)
        XCTAssertGreaterThan(waiting, 1, "Nothing remembers it as finished with")

        // They said yes. The answer to that hasn't left this phone yet.
        try await c.vault.transaction { state in
            state.pendingFriendRequests = nil
            let pin = try XCTUnwrap(state.contacts[b.id])
            let engine = SignalEngine(id: c.id, records: state.records, pins: [b.id: b.card.identityKey])
            let item = FriendDelivery(owner: c.card, peer: b.card, peerGeneration: pin.suspensionGeneration,
                                      requestID: request.id, deliveryID: UUID(), expiresAt: now + FriendLink.lifetime,
                                      packet: try engine.seal(Data("yes".utf8), to: b.id), isAcknowledgement: true)
            state.records = try engine.records()
            state.friendOutbox[item.deliveryID] = item
            XCTAssertTrue(state.awaitsFriendConfirmation(b.id))
        }
        for _ in 1...2 { try await c.sync() }
        let state = try await c.state()
        XCTAssertEqual(state.history.values.map(\.content), [.text("Hello")])
    }

    /// Both compare numbers, one after the other.
    private func befriend(_ b: GroupPhone, _ c: GroupPhone) async throws {
        for (phone, peer) in [(b, c), (c, b)] {
            let pairing = Pairing(vault: phone.vault, relay: phone.relay)
            let number = try await pairing.fingerprint(for: peer.card).number
            try await pairing.verify(peer.card, proof: .number(number))
            for next in [phone, peer, peer] { try await next.sync() }
        }
    }

    /// They compared numbers first. Theirs has to be there when this phone's owner does the same.
    func testAComparisonFromAMemberWhoIsNotAFriendIsKept() async throws {
        let (_, b, c, _) = try await setup()
        try await befriend(b, c)
        let state = try await c.state()
        XCTAssertTrue(state.canMessage(b.id, in: .direct(b.id)))
    }

    private func comparison(from sender: GroupPhone, to peer: GroupPhone) async throws -> Envelope {
        try await postDirect(from: sender, to: peer) { delivery, _, now in
            try JSONEncoder().encode(ChatPacket(
                version: 1, deliveryID: delivery, senderID: sender.id, recipientID: peer.id, issuedAt: now,
                expiresAt: now + Snap.lifetimeMilliseconds,
                payload: .confirmation(senderKey: sender.card.identityKey, recipientKey: peer.card.identityKey)))
        }
    }

    /// The clock was ahead when the wait began, the second time so far that the day was nearly over.
    func testAWaitIsOverOnceTheClockIsSetBackButWhatIsSettledStaysSo() async throws {
        let (_, b, c, _) = try await setup()
        for ahead in [36_000.0, 86_370] {
            let comparison = try await comparison(from: b, to: c), text = try await directText("Hello", from: b, to: c)
            let start = Date()
            for (date, expected) in [(start + ahead, 1), (start + ahead + 1, 1), (start, 2), (start + 1, 2)] {
                try await c.sync(now: date)
                let counts = await [fetches(of: comparison), fetches(of: text)]
                XCTAssertEqual(counts, [expected, 1], "\(ahead) s ahead, \(date.timeIntervalSince(start)) s")
            }
        }
    }

    /// None of it is of use today, and a member can send as much of it as they like.
    func testWhatMayStillCountFromAMemberIsFetchedLessAndLess() async throws {
        let (_, b, c, roster) = try await setup()
        let member = try await b.state()
        let proof = try XCTUnwrap(member.groups[roster.id]?.proofs.first)
        // D has answered the same link. C still has it, and may turn D down.
        await mail.listAttachments()
        let vault = try Vault(namespace: namespaces[3])
        let card = try await vault.inspect { state, _ in try state.enrolled().card }
        let d = GroupPhone(namespace: namespaces[3], card: card, vault: vault, relay: c.relay)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let url = try await Pairing(vault: c.vault, relay: c.relay).issueLink(now: now)
        for phone in [d, b] {
            let pairing = Pairing(vault: phone.vault, relay: phone.relay)
            try await pairing.request(pairing.previewLink(url, now: now), name: "Drew")
        }
        try await d.sync()
        let start = Date()
        try await c.sync(now: start - 1)
        let claimed = try await c.state()
        XCTAssertEqual(claimed.pendingFriendRequests?.values.map(\.requester), [d.card])
        let comparison = try await comparison(from: b, to: c)
        let text = try await postDirect(from: b, to: c) { delivery, _, now in
            let sender = GroupMember(card: b.card, period: UUID())
            let context = GroupMessageContext(groupID: roster.id, revision: 1, messageID: UUID(), sender: sender, owner: sender)
            return try JSONEncoder().encode(GroupPacket(version: 1, context: context, deliveryID: delivery, issuedAt: now,
                                                        expiresAt: now + Snap.lifetimeMilliseconds,
                                                        payload: .text("Hello", .initial)))
        }
        let check = try await postDirect(from: b, to: c) { delivery, _, now in
            try JSONEncoder().encode(VerificationPacket(verification: GroupConfirmation(
                proof: proof, revision: 1, messageID: UUID(), deliveryID: delivery, expiresAt: now + Snap.lifetimeMilliseconds)))
        }
        let asked = try await b.state()
        let item = try XCTUnwrap(asked.friendOutbox.values.first)
        let request = Envelope(deliveryID: item.deliveryID.relayID, recipient: c.id.relayID, expiresAt: item.expiresAt,
                               kind: item.packet.kind, packet: item.packet.bytes, attachmentID: nil, ciphertext: nil, sender: nil)
        _ = try await b.relay.authenticated(b.state().enrolled()).post(.send, request, as: Empty.self)

        for (seconds, expected) in [(0.0, 1), (1, 1), (62, 2), (63, 2)] {
            try await c.sync(now: start + seconds)
            for (name, envelope) in [("comparison", comparison), ("text", text), ("check", check), ("request", request)] {
                let count = await fetches(of: envelope)
                XCTAssertEqual(count, expected, "\(name) after \(seconds) s")
            }
        }
        // C compares too. That ends the wait.
        let pairing = Pairing(vault: c.vault, relay: c.relay)
        try await pairing.verify(b.card, proof: .number(pairing.fingerprint(for: b.card).number))
        try await c.sync(now: start + 64)
        let state = try await c.state()
        XCTAssertTrue(state.canMessage(b.id, in: .direct(b.id)))
    }

    // MARK: A friend's key

    /// From now on A names C with a key that isn't C's.
    private func forge(_ c: GroupPhone, on a: GroupPhone) async throws -> Card {
        let bundle = try SignalEngine(id: c.id, records: .init(), pins: [:]).bootstrap()
        let card = Card(id: c.id, identityKey: bundle.identityKey)
        try await a.vault.transaction { state in
            state.records.forgetSession(with: c.id)
            let engine = SignalEngine(id: a.id, records: state.records, pins: [c.id: card.identityKey])
            try engine.establish(bundle)
            state.records = try engine.records()
            state.contacts[c.id] = Contact(card: card, isFriend: true, localVerified: true, remoteVerified: true)
        }
        return card
    }

    /// B doesn't know C. A makes a group of the three, and names C with a key that isn't C's.
    private func misnamed() async throws -> (GroupPhone, GroupPhone) {
        let (a, b, c, _) = try await mail.phones(namespaces)
        let forged = try await forge(c, on: a)
        _ = try await a.service.create(title: "Group", peers: [b.id, c.id])
        try await b.sync()
        let contact = try await b.state().contacts[c.id]
        XCTAssertEqual(contact?.card, forged)
        XCTAssertEqual(contact?.changed, true, "The relay has another key for C")
        return (b, c)
    }

    /// Nothing leaves B for C, and nothing from C shows.
    private func checkHeld(_ c: GroupPhone, on b: GroupPhone, waiting: Int = 0, _ step: String) async throws {
        do {
            _ = try await b.exchange.sendText("Held", to: c.id, expectedPolicy: .initial)
            XCTFail("Wrote before the numbers were compared: \(step)")
        } catch Pairing.Failure.notReady {}
        try await b.sync()
        let state = try await b.state(), sent = await mail.waiting(for: c.id)
        XCTAssertEqual(state.contacts[c.id]?.changed, true, step)
        XCTAssertFalse(state.records.hasSession(with: c.id), step)
        XCTAssertFalse(state.compared(with: c.id) || state.compared(by: c.id), step)
        XCTAssertTrue(state.history.isEmpty, step)
        XCTAssertEqual(sent, waiting, step)
    }

    /// Both have compared. C did so first.
    private func checkTheyTalk(_ b: GroupPhone, _ c: GroupPhone) async throws {
        try await b.sync()
        _ = try await b.exchange.sendText("Hello", to: c.id, expectedPolicy: .initial)
        try await b.sync()
        _ = try await c.exchange.syncAll(now: Date()) // A's group stays closed to C.
        let state = try await b.state(), received = try await c.state()
        XCTAssertEqual(state.contacts[c.id]?.card, c.card)
        XCTAssertTrue(state.compared(with: c.id) && state.compared(by: c.id))
        XCTAssertEqual(received.history.values.map(\.content), [.text("Hello")])
    }

    func testACardScannedInPersonReplacesAWrongKeyFromAGroup() async throws {
        let (b, c) = try await misnamed()
        let mine = Pairing(vault: b.vault, relay: b.relay), theirs = Pairing(vault: c.vault, relay: c.relay)
        try await theirs.addFriend(b.card, name: "Blair")
        let number = try await theirs.fingerprint(for: b.card).number
        try await theirs.verify(b.card, proof: .number(number))
        _ = try await c.exchange.syncAll(now: Date())
        try await checkHeld(c, on: b, "Named by the group")

        try await mine.addFriend(c.card, name: "Casey")
        let taken = try await b.state().contacts[c.id]
        XCTAssertEqual(taken?.card, c.card)
        try await checkHeld(c, on: b, "Scanned")

        try await mine.verify(c.card, proof: .number(number))
        try await checkTheyTalk(b, c)
    }

    /// Someone else can show a card with C's ID on it, too.
    func testAFalseCardScannedInPersonNeverCountsAsCompared() async throws {
        let (b, c) = try await misnamed()
        let mine = Pairing(vault: b.vault, relay: b.relay), theirs = Pairing(vault: c.vault, relay: c.relay)
        let other = try SignalEngine(id: c.id, records: .init(), pins: [:]).bootstrap()
        let card = Card(id: c.id, identityKey: other.identityKey)
        try await mine.addFriend(card, name: "Casey")
        let taken = try await b.state().contacts[c.id]
        XCTAssertEqual(taken?.card, card)
        try await checkHeld(c, on: b, "Scanned")

        let real = try await theirs.fingerprint(for: b.card)
        for proof in [Proof.qr(real.scannable), .number(real.number)] {
            do {
                try await mine.verify(card, proof: proof)
                XCTFail("C's own phone has another number")
            } catch Pairing.Failure.invalidProof {}
        }
        try await checkHeld(c, on: b, "Compared with C's phone")
        // B only looks at its own screen. The relay still has C's key.
        do {
            try await mine.verify(card, proof: .number(mine.fingerprint(for: card).number))
            XCTFail("Verified a key that isn't C's")
        } catch Pairing.Failure.identityChanged {}
        try await checkHeld(c, on: b, "Compared with nobody")

        try await mine.addFriend(c.card, name: "Casey")
        try await mine.verify(c.card, proof: .number(real.number))
        let state = try await b.state()
        XCTAssertTrue(state.compared(with: c.id))
        XCTAssertEqual(state.contacts[c.id]?.card, c.card)
    }

    func testTheCardOfAFriendWhoseKeyChangedIsTaken() async throws {
        let (_, b, c, _) = try await setup()
        try await befriend(b, c)
        // The relay takes no second key for an ID, so an honest phone never has one.
        let engine = SignalEngine(id: c.id, records: .init(), pins: [:])
        let bundles = try (0..<6).map { _ in try engine.bootstrap() }, records = try engine.records()
        await mail.replaceKeys(of: c.id, with: bundles)
        let vault = try Vault(namespace: namespaces[3])
        let new = GroupPhone(namespace: namespaces[3], card: Card(id: c.id, identityKey: bundles[0].identityKey),
                             vault: vault, relay: c.relay)
        try await vault.transaction { state in
            state = LocalState()
            state.account = Account(card: new.card, credential: Data([1]), pending: [])
            state.records = records
        }
        let mine = Pairing(vault: b.vault, relay: b.relay), theirs = Pairing(vault: vault, relay: new.relay)
        try await theirs.addFriend(b.card, name: "Blair")
        let number = try await theirs.fingerprint(for: b.card).number
        try await theirs.verify(b.card, proof: .number(number))
        let waiting = await mail.waiting(for: c.id)
        _ = try await new.exchange.syncAll(now: Date())
        try await b.sync()
        let warned = try await b.state().contacts[c.id]
        XCTAssertEqual(warned?.card, c.card)
        XCTAssertEqual(warned?.changed, true)

        try await mine.addFriend(new.card, name: "Casey")
        let taken = try await b.state().contacts[c.id]
        XCTAssertEqual(taken?.card, new.card)
        try await checkHeld(new, on: b, waiting: waiting, "Scanned")
        try await mine.verify(new.card, proof: .number(number))
        try await checkTheyTalk(b, new)
    }

    /// Only a card shown in person does. A link or a request can come from anyone.
    func testALinkOrARequestDoesNotReplaceAWrongKeyFromAGroup() async throws {
        let (b, c) = try await misnamed()
        let mine = Pairing(vault: b.vault, relay: b.relay), theirs = Pairing(vault: c.vault, relay: c.relay)
        let before = try await b.state().contacts[c.id]?.card
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let url = try await theirs.issueLink(now: now)
        let link = try FriendLink.parse(url, origins: [c.relay.base] + FriendLink.formerOrigins, now: now)
        for attempt in [{ _ = try await mine.previewLink(url, now: now) }, { try await mine.request(link, name: "Blair") }] {
            do {
                try await attempt()
                XCTFail("Took the card in a link")
            } catch Pairing.Failure.identityChanged {}
        }
        let own = try await mine.issueLink(now: now)
        try await theirs.request(theirs.previewLink(own, now: now), name: "Casey")
        _ = try await c.exchange.syncAll(now: Date())
        let arrived = await mail.waiting(for: b.id)
        XCTAssertEqual(arrived, 1)
        try await checkHeld(c, on: b, "Asked")
        let state = try await b.state()
        XCTAssertEqual(state.contacts[c.id]?.card, before)
        XCTAssertTrue(state.pendingFriendRequests?.isEmpty != false)
    }

    /// B and C are friends. A makes a group of the three and names C with a key that isn't C's.
    func testAGroupThatNamesAFriendWithAnotherKeyStopsOnlyThatGroup() async throws {
        let (a, b, c, first) = try await setup()
        try await befriend(b, c)
        _ = try await b.exchange.setDuration(.sevenDays, for: c.id)
        _ = try await b.exchange.sendText("Queued", to: c.id, expectedPolicy: b.state().policy(for: c.id))
        let forged = try await forge(c, on: a)
        func friend(_ state: LocalState) throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return try encoder.encode(XCTUnwrap(state.contacts[c.id]))
        }
        let before = try await b.state()
        let id = try await a.service.create(title: "Other", peers: [b.id, c.id])
        try await b.service.refresh()

        let after = try await b.state()
        let roster = try after.roster(for: id)
        XCTAssertEqual(roster.member(c.id)?.card, forged)
        XCTAssertEqual(try friend(after), try friend(before))
        XCTAssertEqual(after.contacts[c.id]?.outbox.count, 2)
        XCTAssertEqual(after.contacts[c.id]?.policy.duration, .sevenDays)
        XCTAssertTrue(after.records.hasSession(with: c.id))
        XCTAssertTrue(after.compared(with: c.id) && after.compared(by: c.id))
        XCTAssertEqual(after.groups[first.id]?.proofs, before.groups[first.id]?.proofs)
        XCTAssertTrue(after.canMessage(c.id, in: .direct(c.id)))
        XCTAssertTrue(after.canMessage(c.id, in: .group(first.id)))
        XCTAssertFalse(after.canMessage(c.id, in: .group(id)))
        let inbox = Inbox(after)
        XCTAssertEqual(inbox.friends.first { $0.id == c.id }?.state, "Connected")
        XCTAssertEqual(inbox.groups.first { $0.id == id }?.keyProblem, .different)
        XCTAssertNil(try XCTUnwrap(inbox.groups.first { $0.id == first.id }).keyProblem)
        for (group, wrong) in [(id, true), (first.id, false)] {
            let person = try XCTUnwrap(GroupDetails(group, state: after)?.members.first { $0.id == c.id })
            XCTAssertEqual(person.compared, !wrong, "Nobody compared the key in this group")
            XCTAssertEqual(person.comparedByThem, !wrong)
            XCTAssertEqual(person.changed, wrong)
            XCTAssertEqual(person.differentKey, wrong)
            XCTAssertEqual(person.canSend, !wrong)
            XCTAssertEqual(person.review == nil, wrong, "There is no number to compare")
        }

        do {
            _ = try await b.exchange.sendGroup(.text("Not to that key"), expected: roster)
            XCTFail("Sent to a group with a member under another key")
        } catch Pairing.Failure.notReady {}
        try await b.sync()
        let admitted = await mail.admissions.filter { $0.groupID == id }
        XCTAssertTrue(admitted.isEmpty)

        // C can't open what was sealed for the other key, so its own groups fail. The two still talk.
        _ = try await c.exchange.syncAll(now: Date())
        _ = try await c.exchange.sendText("Hello", to: b.id, expectedPolicy: c.state().policy(for: b.id))
        _ = try await c.exchange.syncAll(now: Date())
        try await b.sync()
        let texts = try await (c.state(), b.state())
        XCTAssertTrue(texts.0.history.values.contains { $0.content == .text("Queued") })
        XCTAssertTrue(texts.1.history.values.contains { $0.content == .text("Hello") })
        XCTAssertEqual(texts.1.contacts[c.id]?.changed, false)
    }

    /// A made a group while its phone had another key for C, and has compared numbers with C's own phone since.
    /// The group keeps the key it began with, so A can write there again only after removing and adding C.
    func testRemovingAndAddingAMemberWithADifferentKeyPutsTheGroupRight() async throws {
        let (a, b, c, _) = try await setup()
        try await befriend(b, c)
        let forged = try await forge(c, on: a)
        let id = try await a.service.create(title: "Other", peers: [b.id, c.id])
        try await a.vault.transaction { $0.suspend(c.id) }
        try await Pairing(vault: a.vault, relay: a.relay).addFriend(c.card, name: "Casey")
        for (phone, peer) in [(a, c), (c, a)] {
            let pairing = Pairing(vault: phone.vault, relay: phone.relay)
            try await pairing.verify(peer.card, proof: .number(pairing.fingerprint(for: peer.card).number))
            for next in [phone, peer, peer] { _ = try await next.exchange.syncAll(now: Date()) }
        }

        let held = try await a.state(), wrong = try held.roster(for: id)
        XCTAssertEqual(wrong.member(c.id)?.card, forged)
        XCTAssertTrue(held.canMessage(c.id, in: .direct(c.id)))
        let people = try XCTUnwrap(GroupDetails(id, state: held)?.members)
        XCTAssertEqual(people.filter(\.differentKey).map(\.id), [c.id])
        XCTAssertEqual(people.filter { !$0.canSend }.map(\.id), [c.id], "Only C holds it up")
        XCTAssertEqual(people.first { $0.id == c.id }?.canReturn, true)
        do {
            _ = try await a.exchange.sendGroup(.text("Held"), expected: wrong)
            XCTFail("Sent to a group with a member under another key")
        } catch Pairing.Failure.notReady {}

        try await a.service.remove(c.id, from: wrong)
        let without = try await a.state().roster(for: id)
        XCTAssertEqual(Set(without.members.map(\.id)), [a.id, b.id])
        try await a.service.replace(without, peers: [b.id, c.id])
        for phone in [b, c, a, b, c] { _ = try await phone.exchange.syncAll(now: Date()) }

        let mended = try await a.state(), roster = try mended.audience(for: id)
        XCTAssertEqual(roster.member(c.id)?.card, c.card)
        XCTAssertEqual(Inbox(mended).groups.first { $0.id == id }?.canSend, true)
        _ = try await a.exchange.sendGroup(.text("Hello"), expected: roster)
        for phone in [a, b, c] { _ = try await phone.exchange.syncAll(now: Date()) }
        for phone in [b, c] {
            let texts = try await phone.state().history.values.filter { $0.group?.groupID == id }.map(\.content)
            XCTAssertEqual(texts, [.text("Hello")])
        }
    }

    /// C is B's friend and writes to a group whose creator gave B another key for C.
    func testWhatComesUnderADifferentKeyThanTheGroupsIsFetchedLessAndLess() async throws {
        let (_, b, c, roster) = try await setup()
        try await befriend(b, c)
        let forged = try SignalEngine(id: c.id, records: .init(), pins: [:]).bootstrap().identityKey
        let members = roster.members.map { member in
            member.id != c.id ? member : GroupMember(card: Card(id: c.id, identityKey: forged), period: member.period,
                                                     startRevision: member.startRevision)
        }
        try await b.vault.transaction { state in
            state.groups[roster.id]?.roster = GroupAudience(id: roster.id, revision: roster.revision, members: members,
                                                            policy: roster.policy)
        }
        let start = Date(), issuedAt = Int64(start.timeIntervalSince1970 * 1000)
        func text(_ context: GroupMessageContext, _ delivery: UUID, _: UUID) throws -> Data {
            try JSONEncoder().encode(GroupPacket(version: 1, context: context, deliveryID: delivery, issuedAt: issuedAt,
                                                 expiresAt: issuedAt + Snap.lifetimeMilliseconds,
                                                 payload: .text("Hello", .initial)))
        }
        let sent = try await [
            ("text", post(text, from: c, to: b, in: roster, issuedAt: issuedAt)),
            ("photo", post(text, from: c, to: b, in: roster, media: photo().ciphertext, issuedAt: issuedAt)),
            ("video", post(text, from: c, to: b, in: roster, video: true, issuedAt: issuedAt)),
        ]
        for (seconds, expected) in [(0.0, 1), (1, 1), (62, 2), (63, 2)] {
            try await b.sync(now: start + seconds)
            for (name, id) in sent {
                let count = await mail.fetched.filter { $0 == id.relayID }.count
                XCTAssertEqual(count, expected, "\(name) after \(seconds) s")
            }
        }
        // The creator puts it right.
        try await b.vault.transaction { $0.groups[roster.id]?.roster = roster }
        _ = try await b.exchange.syncAll(now: start + 400)
        let state = try await b.state()
        XCTAssertEqual(state.history.values.map(\.content), [.text("Hello")])
    }

    /// B can't connect to C with what the relay has for C. That says nothing about A.
    func testABadBundleDoesNotHoldBackAnotherMembersConfirmation() async throws {
        let (a, b, c, roster) = try await setup(verified: false)
        try await b.verify(a, in: roster.id)
        let good = try await SignalEngine(id: c.id, records: c.state().records, pins: [:]).bootstrap()
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(good)) as? [String: Any])
        fields["oneTimeID"] = 999
        let bad = try JSONDecoder().decode(PublicBundle.self, from: JSONSerialization.data(withJSONObject: fields))
        await mail.replaceKeys(of: c.id, with: [bad])
        let result = try await b.exchange.syncAll(now: Date())
        guard case Relay.Failure.invalidResponse? = result.failure else { return XCTFail("\(String(describing: result.failure))") }
        let waiting = await mail.waiting(for: a.id), state = try await b.state()
        XCTAssertEqual(waiting, 1)
        XCTAssertEqual(state.groups[roster.id]?.pendingConfirmations.count, 0)
        XCTAssertFalse(state.records.hasSession(with: c.id))
    }

    /// B and C are in A's group. C hasn't written since B first did.
    func testAMemberGetsANewSessionAfter30DaysWithoutAnAnswer() async throws {
        let (_, b, c, roster) = try await setup(verified: false)
        try await b.sync()
        var texts: [String] = []
        for (age, answered, claims) in [(tooLongUnanswered - 86_400, false, []), (tooLongUnanswered, false, [false]),
                                        (60 * 86_400, true, []), (400 * 86_400, true, [])] as [(TimeInterval, Bool, [Bool])] {
            try await b.vault.startSession(with: c.vault, age, answered: answered)
            let stale = !claims.isEmpty
            var state = try await b.state(), group = try XCTUnwrap(Inbox(state).groups.first)
            XCTAssertEqual(group.canSend, !stale, "\(age) \(answered)")
            XCTAssertEqual(group.connecting.count, stale ? 1 : 0, "\(age) \(answered)")

            let before = await mail.bundles.claims.count
            try await b.sync()
            let asked = try await mail.bundles.asked(since: before)
            XCTAssertEqual(asked, claims, "\(age) \(answered)")
            state = try await b.state()
            group = try XCTUnwrap(Inbox(state).groups.first)
            XCTAssertTrue(group.canSend && group.connecting.isEmpty)
            texts.append("After \(age) s")
            _ = try await b.exchange.sendGroup(.text(texts.last!), expected: b.state().audience(for: roster.id))
            try await b.sync()
            try await c.sync()
            let arrived = try await c.state().history.values.sorted { $0.issuedAt < $1.issuedAt }.map(\.content)
            XCTAssertEqual(arrived, texts.map { .text($0) })
        }
    }

    private func write(_ text: String, from phone: GroupPhone, in group: UUID, at date: Date) async throws {
        let time = Int64(date.timeIntervalSince1970 * 1000)
        try await phone.vault.transaction { state in
            try state.queueGroup(.text(text), expected: state.audience(for: group, now: time), message: UUID(), localID: UUID(),
                                 issuedAt: time)
        }
        try await phone.sync(now: date)
    }

    /// B has written to C once, with something that nothing answers. As with a greeting, C writes on the session that
    /// B began, and B can't know that it arrived.
    private func greet() async throws -> (a: GroupPhone, b: GroupPhone, c: GroupPhone, group: UUID) {
        let (a, b, c, roster) = try await setup(verified: false)
        await mail.useUpKeys(of: b.id)
        await mail.setOlder(true) // So C has no session of its own when it reads that.
        try await b.verify(c, in: roster.id)
        for phone in [b, c] { try await phone.sync() }
        await mail.setOlder(false)
        let (greeting, greeted) = (try await b.state(), try await c.state()), later = Int64.max / 2
        XCTAssertTrue(greeting.records.hasSession(with: c.id) && !greeting.records.canSeal(for: c.id, now: later))
        XCTAssertTrue(greeted.records.canSeal(for: b.id, now: later))
        return (a, b, c, roster.id)
    }

    func testAMembersComparisonSentAgainClaimsANewBundle() async throws {
        let (_, b, c, roster) = try await setup(verified: false)
        try await b.verify(c, in: roster.id)
        try await b.vault.startSession(with: c.vault, tooLongUnanswered)
        try await b.vault.transaction { $0.groups[roster.id]?.pendingConfirmations = [] } // It expired long ago.
        let before = await mail.bundles.claims.count
        try await Pairing(vault: b.vault, relay: b.relay).resend(c.card, in: roster.id)
        let asked = try await mail.bundles.asked(since: before)
        XCTAssertEqual(asked, [false])
        for phone in [b, c] { try await phone.sync() }
        let state = try await c.state()
        XCTAssertTrue(state.compared(by: b.id))
    }

    /// A new session would push the old one aside, and then the message counts as one that nobody can open.
    func testAMemberWhoseSessionIsDamagedLosesNoMessage() async throws {
        let (_, b, c, group) = try await greet(), exchange = b.exchange, intact = try await b.state().records
        try await b.vault.transaction { $0.records = try intact.damaged() }
        try await write("Still here", from: c, in: group, at: Date())
        let before = await mail.bundles.claims.count
        for _ in 1...2 { do { try await exchange.sync(now: Date()); XCTFail("Damaged") } catch {} }
        let asked = try await mail.bundles.asked(since: before)
        XCTAssertEqual(asked, [])
        try await b.vault.transaction { $0.records = intact }
        try await exchange.sync(now: Date())
        let arrived = try await texts(b)
        XCTAssertEqual(arrived, [.text("Still here")])
    }

    /// The session that C writes on, which a claim of B's has replaced.
    func testAMemberWhoseReplacedSessionIsDamagedLosesNoMessage() async throws {
        let (_, b, c, group) = try await greet(), exchange = b.exchange, later = Date() + 31 * 86_400
        try await exchange.sync(now: later)
        let intact = try await b.state().records
        try await b.vault.transaction { $0.records = try intact.damaged(replaced: true) }
        try await write("Still here", from: c, in: group, at: later + 60)
        for _ in 1...2 { do { try await exchange.sync(now: later + 120); XCTFail("Damaged") } catch {} }
        try await b.vault.transaction { $0.records = intact }
        try await exchange.sync(now: later + 180)
        let arrived = try await texts(b)
        XCTAssertEqual(arrived, [.text("Still here")])
    }

    private func texts(_ phone: GroupPhone) async throws -> [ChatItem.Content] {
        try await phone.state().history.values.sorted { $0.issuedAt < $1.issuedAt }.map(\.content)
    }

    func testTwoMembersWhoWriteNothingForMonthsStillReachEachOther() async throws {
        let (_, b, c, group) = try await greet(), start = Date(), before = await mail.bundles.claims.count
        for month in 1...4 {
            for phone in [b, c] { try await phone.sync(now: start + Double(month) * 31 * 86_400) }
        }
        let claims = await mail.bundles.claims.count
        XCTAssertGreaterThanOrEqual(claims - before, 4)
        let end = start + 4 * 31 * 86_400
        try await write("From C", from: c, in: group, at: end + 60)
        try await b.sync(now: end + 120)
        var arrived = try await texts(b)
        XCTAssertEqual(arrived, [.text("From C")])
        try await write("From B", from: b, in: group, at: end + 180)
        try await c.sync(now: end + 240)
        arrived = try await texts(c)
        XCTAssertEqual(arrived, [.text("From C"), .text("From B")])
    }

    func testAMemberWhoComesBackAfterMonthsIsHeardAndHears() async throws {
        let (a, b, c, group) = try await greet(), start = Date()
        for month in 1...5 {
            for phone in [a, b] { try await phone.sync(now: start + Double(month) * 31 * 86_400) }
        }
        let back = start + 5 * 31 * 86_400 + 90_000
        try await write("I'm back", from: c, in: group, at: back)
        for phone in [a, b] {
            try await phone.sync(now: back + 60)
            let arrived = try await texts(phone)
            XCTAssertEqual(arrived, [.text("I'm back")])
        }
        try await write("Welcome", from: a, in: group, at: back + 120)
        try await write("At last", from: b, in: group, at: back + 180)
        try await c.sync(now: back + 240)
        let arrived = try await texts(c)
        XCTAssertEqual(arrived, [.text("I'm back"), .text("Welcome"), .text("At last")])
    }

    /// The claims of one sync. True is one that also takes a last-resort bundle.
    private func claims(_ exchange: Exchange, at date: Date) async throws -> [Bool] {
        let before = await mail.bundles.claims.count, result = try await exchange.syncAll(now: date)
        XCTAssertNil(result.failure)
        return try await mail.bundles.asked(since: before)
    }

    /// C's phone is off for months and has no bundle left on the relay.
    func testASilentMemberWithoutABundleIsAskedForOneOnlyOnceAnHour() async throws {
        let (_, b, c, group) = try await greet(), exchange = b.exchange, start = Date()
        var asked = try await claims(exchange, at: start + 31 * 86_400)
        XCTAssertEqual(asked, [false], "Now B has a second session. C knows only the first")
        await mail.useUpKeys(of: c.id)
        let end = start + 62 * 86_400
        for (minutes, expected) in [(0, [false, true]), (1, []), (30, []), (59, []), (61, [false, true]), (62, [])] as [(Double, [Bool])] {
            asked = try await claims(exchange, at: end + minutes * 60)
            XCTAssertEqual(asked, expected, "\(minutes)")
        }
        try await write("Back", from: c, in: group, at: end + 63 * 60)
        await mail.useUpKeys(of: c.id)
        asked = try await claims(exchange, at: end + 64 * 60)
        XCTAssertEqual(asked, [], "A sync asks before it takes what has arrived")
        let (texts, state) = (try await texts(b), try await b.state())
        XCTAssertEqual(texts, [.text("Back")])
        XCTAssertFalse(state.records.canSeal(for: c.id, now: Int64((end.timeIntervalSince1970 + 3900) * 1000)))
        asked = try await claims(exchange, at: end + 65 * 60)
        XCTAssertEqual(asked, [false, true], "C is there, and has published a last-resort bundle")
        asked = try await claims(exchange, at: end + 66 * 60)
        XCTAssertEqual(asked, [])
    }

    func testASilentFriendWithoutABundleIsAskedForOneOnlyOnceAnHour() async throws {
        let (a, b, _, _) = try await mail.phones(namespaces), exchange = a.exchange, start = Date()
        try await a.vault.startSession(with: b.vault, tooLongUnanswered)
        await mail.useUpKeys(of: b.id)
        for (minutes, expected) in [(0, [false, true]), (59, []), (61, [false, true])] as [(Double, [Bool])] {
            let asked = try await claims(exchange, at: start + minutes * 60)
            XCTAssertEqual(asked, expected, "\(minutes)")
        }
        // The owner is waiting for this one.
        let before = await mail.bundles.claims.count, pairing = Pairing(vault: a.vault, relay: a.relay)
        do {
            try await pairing.verify(b.card, proof: .number(pairing.fingerprint(for: b.card).number))
            XCTFail("B had no bundle")
        } catch Relay.Failure.status(409) {}
        let asked = try await mail.bundles.asked(since: before)
        XCTAssertEqual(asked, [false, true])
    }

    func testAMemberThisPhoneHasNeverReachedIsAskedForWithEverySync() async throws {
        let (_, b, c, _) = try await setup(verified: false), exchange = b.exchange
        await mail.useUpKeys(of: c.id)
        for _ in 1...3 {
            let asked = try await claims(exchange, at: Date())
            XCTAssertEqual(asked, [false, true])
        }
    }

    /// B and C are strangers in A's group.
    func testAMemberIsReachedThroughTheirLastResortBundle() async throws {
        let (_, b, c, roster) = try await setup(verified: false)
        func connect() async throws -> [Bool] {
            let before = await mail.bundles.claims.count
            let result = try await b.exchange.syncAll(now: Date())
            XCTAssertNil(result.failure)
            return try await mail.bundles.asked(since: before)
        }
        func isReady() async throws -> Bool {
            try await b.vault.inspect { state, _ in (try? state.audience(for: roster.id)) != nil }
        }
        await mail.useUpKeys(of: c.id)
        var asked = try await connect(), ready = try await isReady()
        XCTAssertEqual(asked, [false, true], "C has published none")
        XCTAssertFalse(ready)
        try await Pairing(vault: c.vault, relay: c.relay).publishKeys(clock: SyncTime(Date()))
        await mail.setOlder(true)
        asked = try await connect()
        ready = try await isReady()
        XCTAssertEqual(asked, [false, true], "This relay knows none")
        XCTAssertFalse(ready)
        await mail.setOlder(false)
        asked = try await connect()
        XCTAssertEqual(asked, [false, true])
        _ = try await b.exchange.sendGroup(.text("Hello"), expected: b.state().audience(for: roster.id))
        asked = try await connect()
        XCTAssertEqual(asked, [])
        try await c.sync()
        let texts = try await c.state().history.values.map(\.content)
        XCTAssertEqual(texts, [.text("Hello")])
    }

    func testAMemberIsReachedThroughAnOrdinaryBundleWhileThereIsOne() async throws {
        let (_, b, c, _) = try await setup(verified: false)
        try await Pairing(vault: c.vault, relay: c.relay).publishKeys(clock: SyncTime(Date()))
        try await b.sync()
        let asked = try await mail.bundles.asked()
        XCTAssertEqual(asked, [false])
    }

    /// The other half: a new key that C's own phone uses holds the chat until B has compared numbers.
    func testAFriendsOwnMessageUnderAnotherKeyHoldsTheChat() async throws {
        let (_, b, c, _) = try await setup()
        try await befriend(b, c)
        let delivery = try await b.vault.transaction { state in
            let bundle = try SignalEngine(id: b.id, records: state.records, pins: [:]).bootstrap()
            return try ControlPacket(.underAnotherKey(from: c.id, to: bundle))
                .delivery(to: b.id, id: UUID(), expiresAt: Int64(Date().timeIntervalSince1970 * 1000) + Snap.lifetimeMilliseconds)
        }
        _ = try await c.relay.authenticated(c.state().enrolled()).post(.send, delivery, as: Empty.self)
        for _ in 1...2 {
            try await b.sync()
            let state = try await b.state()
            let contact = try XCTUnwrap(state.contacts[c.id])
            XCTAssertTrue(contact.changed)
            XCTAssertEqual(contact.card, c.card)
            XCTAssertFalse(state.records.hasSession(with: c.id))
            XCTAssertEqual(Inbox(state).friends.first { $0.id == c.id }?.state, "Safety number changed")
            do {
                _ = try await b.exchange.sendText("Held", to: c.id, expectedPolicy: .initial)
                XCTFail("Wrote to a friend whose key changed")
            } catch Pairing.Failure.notReady {}
        }
        let pairing = Pairing(vault: b.vault, relay: b.relay)
        let number = try await Pairing(vault: c.vault, relay: c.relay).fingerprint(for: b.card).number
        try await pairing.verify(c.card, proof: .number(number))
        let compared = try await b.state()
        XCTAssertEqual(compared.contacts[c.id]?.changed, false)
        XCTAssertTrue(compared.records.hasSession(with: c.id))
    }

    /// The same when the relay is what names another key. C hasn't answered for 30 days, so B's sync claims a bundle.
    /// Nobody asked for that, and until B has compared numbers it costs them every session with C.
    func testABundleUnderAnotherKeyHoldsTheChat() async throws {
        let (_, b, c, roster) = try await setup(), later = Date() + 31 * 86_400
        try await befriend(b, c)
        /// How many people there are with a session that a claim has replaced.
        func replaced(_ state: LocalState) throws -> Int {
            let fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(state.records)) as? [String: Any]
            return try XCTUnwrap(fields?["setAside"] as? [Any]).count / 2
        }
        try await b.vault.startSession(with: c.vault, tooLongUnanswered)
        try await b.sync()
        var state = try await b.state()
        XCTAssertEqual(try replaced(state), 1)
        XCTAssertEqual(state.contacts[c.id]?.changed, false)

        await mail.replaceKeys(of: c.id, with: [try SignalEngine(id: c.id, records: .init(), pins: [:]).bootstrap()])
        let before = await mail.bundles.claims.count
        for _ in 1...2 {
            try await b.sync(now: later)
            state = try await b.state()
            let contact = try XCTUnwrap(state.contacts[c.id])
            XCTAssertTrue(contact.changed)
            XCTAssertEqual(contact.card, c.card)
            XCTAssertFalse(state.records.hasSession(with: c.id))
            XCTAssertEqual(try replaced(state), 0)
            XCTAssertEqual(Inbox(state).friends.first { $0.id == c.id }?.state, "Safety number changed")
            do {
                _ = try await b.exchange.sendText("Held", to: c.id, expectedPolicy: .initial)
                XCTFail("Wrote to a friend whose key changed")
            } catch Pairing.Failure.notReady {}
            do {
                _ = try await b.exchange.sendGroup(.text("Held"), expected: roster)
                XCTFail("Wrote to a group with them")
            } catch Pairing.Failure.notReady {}
        }
        let asked = try await mail.bundles.asked(since: before)
        XCTAssertEqual(asked, [false], "Nothing is claimed for someone whose key changed")

        // The card is still the right one, so the numbers match.
        let bundle = try await c.vault.transaction { state in
            let engine = SignalEngine(id: c.id, records: state.records, pins: [:]), bundle = try engine.bootstrap()
            state.records = try engine.records()
            return bundle
        }
        await mail.replaceKeys(of: c.id, with: [bundle])
        let number = try await Pairing(vault: c.vault, relay: c.relay).fingerprint(for: b.card).number
        try await Pairing(vault: b.vault, relay: b.relay).verify(c.card, proof: .number(number))
        state = try await b.state()
        XCTAssertEqual(state.contacts[c.id]?.changed, false)
        XCTAssertEqual(state.contacts[c.id]?.card, c.card)
        XCTAssertTrue(state.records.hasSession(with: c.id))
        // B has also forgotten that C once compared them.
        XCTAssertFalse(state.canMessage(c.id, in: .direct(c.id)))
        for phone in [b, c] { try await phone.sync() }
        try await Pairing(vault: c.vault, relay: c.relay).resend(b.card)
        for phone in [c, b] { try await phone.sync() }
        _ = try await b.exchange.sendText("Again", to: c.id, expectedPolicy: .initial)
    }

    /// Neither of the two is the other's friend, so without its receipt this looks like a direct message.
    func testAMembersCheckAndTextOutliveAMissingReceipt() async throws {
        let (_, b, c, roster) = try await setup(verified: false)
        try await c.verify(b, in: roster.id)
        try await b.verify(c, in: roster.id)
        var now = Date()
        for step in ["check", "text"] {
            if step == "text" { _ = try await b.exchange.sendGroup(.text("Hello"), expected: roster) }
            try await b.sync(now: now)
            await mail.fail("stripReceipt")
            try await c.sync(now: now)
            now += 301
            try await c.sync(now: now)
            let state = try await c.state()
            XCTAssertEqual(state.groups[roster.id]?.proofs.contains { $0.sender.id == b.id }, true, step)
            XCTAssertEqual(state.history.values.map(\.content), step == "text" ? [.text("Hello")] : [], step)
        }
    }

    /// A's text comes without its receipt and is put off. The two talk on, until no key opens it any more.
    func testWhatTheConversationOutrunsWhileItWaitsIsSettledQuietly() async throws {
        let (a, b, _, roster) = try await setup()
        let start = Date()
        _ = try await a.exchange.sendGroup(.text("Outrun"), expected: roster)
        try await a.sync(now: start)
        await mail.fail("stripReceipt")
        try await b.sync(now: start)
        let waiting = try await b.state()
        let receipt = try XCTUnwrap(waiting.videoRejections.keys.first)
        XCTAssertEqual(waiting.videoRejections[receipt]?.isSettled, false)
        guard case .delivery(_, let id) = receipt else { return XCTFail("Not a delivery") }
        for round in 1...10 {
            for (sender, recipient) in [(a, b), (b, a)] {
                _ = try await sender.exchange.sendText("\(round)", to: recipient.id, expectedPolicy: .initial)
                try await sender.sync(now: start + 1)
                try await recipient.sync(now: start + 1)
            }
        }
        for seconds in [62.0, 400] {
            try await b.sync(now: start + seconds) // Throws if this looks like a lost connection.
            let state = try await b.state()
            XCTAssertEqual(state.videoRejections[receipt]?.isSettled, true, "\(seconds)")
            XCTAssertFalse(state.history.values.contains { $0.content == .text("Outrun") }, "\(seconds)")
            let fetched = await mail.fetched.filter { $0 == id.relayID }.count
            XCTAssertEqual(fetched, 2, "\(seconds)")
        }
    }

    // MARK: Senders this phone doesn't know yet

    /// B writes to a group that C can't place, because its creator isn't a friend. They could become one.
    func testWhatSomeoneInAnUnknownGroupSentIsKept() async throws {
        await mail.listAttachments()
        let (a, b, c, _) = try await mail.phones(namespaces)
        let creator = try await c.vault.transaction { state in
            defer { state.contacts = [:] }
            return state.contacts[a.id]
        }
        let id = try await a.service.create(title: "Group", peers: [b.id, c.id])
        try await b.service.refresh()
        try await b.verify(c, in: id)
        let roster = try await b.state().audience(for: id)
        _ = try await b.exchange.sendGroup(.text("Hello"), expected: roster)
        _ = try await b.exchange.sendGroup(.photo(photo(), seconds: nil, retention: .saved), expected: roster)
        try await b.sync()
        for _ in 1...2 { try await c.sync() }
        let acks = await mail.acknowledged, muted = await mail.muted, fetched = await mail.fetched
        XCTAssertTrue(acks.isEmpty && muted.isEmpty && fetched.isEmpty)

        try await c.vault.transaction { $0.contacts[a.id] = creator }
        try await c.service.refresh()
        try await c.verify(b, in: id)
        for _ in 1...2 { try await c.sync() }
        let state = try await c.state()
        XCTAssertEqual(state.history.count, 2)
    }

    /// C has a link out, so it looks at what B sent. B may be in a group with C, so it can't be thrown away.
    func testADirectTextFromAnUnplacedGroupDoesNotReadTheGroupsTwice() async throws {
        await mail.listAttachments()
        let (a, b, c, _) = try await mail.phones(namespaces)
        try await c.vault.transaction { $0.contacts = [:] }
        let id = try await a.service.create(title: "Group", peers: [b.id, c.id])
        try await b.service.refresh()
        try await b.verify(c, in: id)
        try await b.sync()
        _ = try await Pairing(vault: c.vault, relay: c.relay).issueLink(now: Int64(Date().timeIntervalSince1970 * 1000))
        let text = try await directText("Hello", from: b, to: c), lists = Mutex(0)
        let relay = try Relay(base: c.relay.base) { [mail] request in
            if request.url?.lastPathComponent == "group-list" { lists.withLock { $0 += 1 } }
            return try await mail.respond(request)
        }
        for sync in 1...2 {
            try await Exchange(vault: c.vault, relay: relay).sync(now: Date())
            XCTAssertEqual(lists.withLock { $0 }, sync)
        }
        let acks = await mail.acknowledged, muted = await mail.muted, looks = await fetches(of: text)
        XCTAssertTrue(acks.isEmpty && muted.isEmpty)
        XCTAssertGreaterThan(looks, 0)
    }

    /// The relay names no group for it, and C, who knows nobody, is in none.
    func testAStrangerCannotKeepADeliveryByWritingToAGroupThatIsNotThere() async throws {
        await mail.listAttachments()
        let (a, _, c, _) = try await mail.phones(namespaces)
        try await c.vault.transaction { $0.contacts = [:] }
        let sent = try await postDirect(from: a, to: c) { delivery, _, now in
            let sender = GroupMember(card: a.card, period: UUID())
            let context = GroupMessageContext(groupID: UUID(), revision: 1, messageID: UUID(), sender: sender, owner: sender)
            return try JSONEncoder().encode(GroupPacket(version: 1, context: context, deliveryID: delivery, issuedAt: now,
                                                        expiresAt: now + Snap.lifetimeMilliseconds,
                                                        payload: .text("Hello", .initial)))
        }
        try await c.sync()
        let acks = await mail.acknowledged, muted = await mail.muted
        XCTAssertEqual(acks, [sent.deliveryID])
        XCTAssertEqual(muted.count, 1)
    }

    /// The group is made, and B writes to it, after C has looked at its groups and before it lists its inbox.
    func testWhatSomeoneSentWhileThisPhoneSyncedIsKept() async throws {
        await mail.listAttachments()
        let (a, b, c, _) = try await mail.phones(namespaces)
        let late = Mutex(true), image = try photo()
        let relay = try Relay(base: c.relay.base) { [mail] request in
            if request.url?.lastPathComponent == "list", late.withLock({ first in defer { first = false }; return first }) {
                let id = try await a.service.create(title: "Group", peers: [b.id, c.id])
                try await b.service.refresh()
                try await b.verify(c, in: id)
                let roster = try await b.state().audience(for: id)
                _ = try await b.exchange.sendGroup(.text("Hello"), expected: roster)
                _ = try await b.exchange.sendGroup(.photo(image, seconds: nil, retention: .saved), expected: roster)
                try await b.sync()
            }
            return try await mail.respond(request)
        }
        try await Exchange(vault: c.vault, relay: relay).sync(now: Date())
        let acks = await mail.acknowledged, muted = await mail.muted
        XCTAssertTrue(acks.isEmpty && muted.isEmpty)
        let created = try await a.state()
        let id = try XCTUnwrap(created.groups.keys.first)
        try await c.service.refresh()
        try await c.verify(b, in: id)
        for _ in 1...2 { try await c.sync() }
        let state = try await c.state()
        XCTAssertEqual(state.history.count, 2)
    }

    func testStorageFailure() async throws {
        let (a, b, _, roster) = try await setup()
        let directory = URL.applicationSupportDirectory.appending(path: a.namespace.uuidString)
        let stored = try StoredVault(a.namespace), before = try stored.rows(), counter = try stored.counter()
        let failing = try Vault(namespace: a.namespace, beforeCommit: { throw CocoaError(.fileWriteOutOfSpace) })
        do {
            _ = try await Exchange(vault: failing, relay: a.relay)
                .sendGroup(.photo(photo(), seconds: nil, retention: .saved), expected: roster)
            XCTFail("Disk full")
        } catch CocoaError.fileWriteOutOfSpace {}
        let after = try await a.state()
        XCTAssertEqual(try stored.rows(), before)
        XCTAssertEqual(try stored.counter(), counter)
        XCTAssertTrue(after.history.isEmpty)
        XCTAssertTrue(after.attachmentIDs.isEmpty)
        XCTAssertTrue(after.groupOutbox.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(),
                       ["store.sqlite", "store.sqlite-shm", "store.sqlite-wal"])
        _ = try await a.exchange.sendGroup(.text("after failure"), expected: roster)
        try await a.sync()
        try await b.sync()
        let received = try await b.state()
        XCTAssertEqual(received.history.values.map(\.content), [.text("after failure")])
    }

    func testExpiryWithTwoPendingUploads() async throws {
        let (a, b, c, roster) = try await setup()
        _ = try await a.exchange.sendGroup(.timer(.fiveMinutes), expected: roster)
        try await a.sync()
        let audience = try await a.state().audience(for: roster.id)
        XCTAssertEqual(audience.policy.duration, .fiveMinutes)
        let image = try photo()
        let message = try await a.exchange.sendGroup(.photo(image, seconds: nil, retention: .saved), expected: audience)
        let initial = try await a.state()
        let id = try XCTUnwrap(initial.inbox.first?.id)
        XCTAssertEqual(initial.attachmentIDs, [id])
        let expiry = Date() + 301
        _ = try await a.vault.transaction { $0.sweepPhotos(at: expiry) }
        let expired = try await a.state()
        XCTAssertNil(expired.history[id])
        XCTAssertTrue(expired.inbox.isEmpty)
        XCTAssertEqual(expired.attachmentIDs, [id])
        await mail.fail("quota-" + b.id.relayID)
        try await a.sync(now: expiry)
        let retained = try await a.vault.read(id)
        XCTAssertEqual(retained, image.ciphertext)
        try await a.sync(now: expiry + 120)
        let done = try await a.state()
        XCTAssertTrue(done.attachmentIDs.isEmpty)
        let uploads = await mail.uploads.filter { $0.messageID == message }.map(\.delivery)
        XCTAssertTrue(uploads.allSatisfy { $0.ciphertext == image.ciphertext && $0.deliveryID != id.relayID })
        for phone in [b, c] {
            try await phone.sync()
            let state = try await phone.state()
            let snap = try XCTUnwrap(state.inbox.first?.snap)
            XCTAssertEqual(snap.key, image.key)
            XCTAssertEqual(snap.policy?.duration, .fiveMinutes)
        }
    }

    func testConcurrentTimerAndStaleText() async throws {
        let (a, b, c, roster) = try await setup()
        let (low, high) = b.id < c.id ? (b, c) : (c, b)
        _ = try await a.exchange.sendGroup(.text("stale"), expected: roster)
        _ = try await a.exchange.sendGroup(.photo(photo(), seconds: 4, retention: .saved), expected: roster)
        _ = try await low.exchange.sendGroup(.timer(.never), expected: roster)
        _ = try await high.exchange.sendGroup(.timer(.oneHour), expected: roster)
        try await low.sync()
        try await high.sync()
        // No membership change yet. The policy alone must block the queued copies.
        try await a.sync()
        let blocked = try await a.state().history.values.filter { $0.content != .setting }
        XCTAssertEqual(blocked.count, 2)
        XCTAssertTrue(blocked.allSatisfy { $0.status == .failed && $0.progress?.requiresReview == true })
        XCTAssertTrue(blocked.allSatisfy { $0.policy == .initial })
        try await high.service.leave(roster.id)
        for phone in [a, low] {
            try await phone.sync()
            try await phone.sync()
            let updated = try await phone.state()
            let policy = try updated.roster(for: roster.id).policy
            XCTAssertEqual(policy, ChatPolicy(duration: .oneHour, revision: 1, author: high.id))
            XCTAssertEqual(updated.history.values.filter { $0.content == .setting && $0.author == high.id }.count, 1)
        }
    }

    func testWrongContextAndLostAck() async throws {
        let (a, b, _, roster) = try await setup()
        _ = try await a.exchange.sendGroup(.text("bound context"), expected: roster)
        try await a.sync()
        var now = Date()
        for fault in ["stripReceipt", "logical", "proof"] {
            await mail.fail(fault)
            // The first two show once it's open, and wait before they're downloaded again.
            do {
                try await b.sync(now: now)
                XCTAssertNotEqual(fault, "proof")
            } catch { XCTAssertEqual(fault, "proof", "\(error)") }
            let rejected = try await b.state()
            XCTAssertTrue(rejected.history.isEmpty)
            now += 301
        }
        await mail.fail("ack")
        do { try await b.sync(now: now); XCTFail("Lost ack") } catch URLError.timedOut {}
        let committed = try await b.state()
        XCTAssertEqual(committed.history.values.map(\.content), [.text("bound context")])
        try await b.sync()
        let deduplicated = try await b.state()
        XCTAssertEqual(deduplicated.history.count, 1)
    }

    func testGroupPhotoAndDMIsolation() async throws {
        let (a, b, _, roster) = try await setup()
        let photo = try photo()
        _ = try await a.exchange.sendGroup(.photo(photo, seconds: nil, retention: .replay), expected: roster)
        let queued = try await a.state()
        XCTAssertTrue(queued.inbox.isEmpty)
        XCTAssertNil(try PropertyListEncoder().encode(queued).range(of: photo.key))
        try await a.sync()
        try await b.sync()
        let received = try await b.state()
        let id = try XCTUnwrap(received.inbox.first?.id)
        let viewer = Viewer(vault: b.vault, wall: Date.init, monotonic: { .now })
        do {
            _ = try await viewer.open(id, now: Date())
            XCTFail("Direct viewer consumed group photo")
        } catch Viewer.Failure.unavailable {}
        let contact = try XCTUnwrap(received.contacts[a.id])
        let filtered = try await b.vault.inspect { state, vault in
            var shared = state
            shared.contacts[roster.id] = Contact(card: Card(id: roster.id, identityKey: contact.card.identityKey),
                                                isFriend: true, localVerified: true, remoteVerified: true)
            for peer in [a.id, roster.id] {
                XCTAssertTrue(VerifiedThread(for: peer, state: shared, vault: vault)?.items.isEmpty == true)
            }
            return Inbox(shared)
        }
        XCTAssertTrue(filtered.activity.isEmpty)
        XCTAssertTrue(filtered.blockedCopies.isEmpty)
    }

    func testOfflineSweepExpiresQueuedTemporaryAsset() async throws {
        let (a, _, _, roster) = try await setup()
        _ = try await a.exchange.sendGroup(.photo(photo(), seconds: 5, retention: .replay), expected: roster)
        _ = try await a.vault.transaction { $0.sweepPhotos(at: Date() + 86_401) }
        let state = try await a.state()
        XCTAssertTrue(state.history.isEmpty)
        XCTAssertTrue(state.attachmentIDs.isEmpty)
        XCTAssertTrue(state.groupOutbox.isEmpty)
    }

    func testRevocationAndIdentityChangeStopOutstandingRecipients() async throws {
        let (a, b, c, roster) = try await setup()
        let id = try await a.exchange.sendGroup(.photo(photo(), seconds: nil, retention: .replay), expected: roster)
        await mail.fail("quota-" + b.id.relayID)
        await mail.fail("revoked-" + c.id.relayID)
        try await a.sync()
        try await a.vault.transaction { $0.suspend(b.id) }
        try await a.sync(now: Date() + 120)
        let attempts = await mail.uploads.filter { $0.messageID == id }
        XCTAssertEqual(attempts.count, 2)
        let state = try await a.state()
        XCTAssertTrue(state.attachmentIDs.isEmpty)
        XCTAssertEqual(state.history.values.first?.progress?.failed, 2)
    }

    func testLostTimerResponseKeepsWinningDurationWithoutDuplicateNotice() async throws {
        let (a, b, _, roster) = try await setup()
        _ = try await a.exchange.sendGroup(.timer(.thirtyDays), expected: roster)
        await mail.fail("timer")
        do { try await a.sync(); XCTFail("Lost reply") } catch URLError.timedOut {}
        try await a.sync(now: Date() + 90)
        try await b.sync()
        for phone in [a, b] {
            let state = try await phone.state()
            XCTAssertEqual(try state.audience(for: roster.id).policy.duration, .thirtyDays)
            XCTAssertEqual(state.history.values.map(\.content), [.setting])
            XCTAssertNil(state.groups[roster.id]?.proposedPolicy)
            XCTAssertTrue(state.groupOutbox.isEmpty)
        }
    }

    func testUnverifiableTimerAndSoloCreatorReset() async throws {
        let (a, b, c, roster) = try await setup()
        _ = try await c.exchange.sendGroup(.timer(.sevenDays), expected: roster)
        try await c.sync()
        try await a.vault.transaction { $0.suspend(c.id) }
        try await a.sync()
        let untrusted = try await a.state()
        XCTAssertThrowsError(try untrusted.audience(for: roster.id))
        XCTAssertTrue(untrusted.history.isEmpty)
        XCTAssertEqual(untrusted.groups[roster.id]?.roster.policy, .initial)
        try await c.service.leave(roster.id)
        try await b.sync()
        try await b.service.leave(roster.id)
        try await a.sync()
        let choice = try await a.state().timerAudience(for: roster.id)
        XCTAssertEqual(choice.audience.members.count, 1)
        _ = try await a.exchange.sendGroup(.timer(.fourteenDays), expected: choice.audience)
        try await a.sync()
        let state = try await a.state()
        XCTAssertEqual(try state.roster(for: roster.id).policy, ChatPolicy(duration: .fourteenDays, revision: 2, author: a.id))
        XCTAssertNil(state.groups[roster.id]?.proposedPolicy)
        XCTAssertTrue(state.groupOutbox.isEmpty)
        XCTAssertEqual(state.history.values.first?.status, .sent)
    }

    func testSessionCanResetUnknownTimerWhenOnlyCreatorRemains() async throws {
        let (a, b, c, roster) = try await setup()
        _ = try await c.exchange.sendGroup(.timer(.sevenDays), expected: roster)
        try await c.sync()
        try await a.vault.transaction { $0.suspend(c.id) }
        try await a.sync()
        try await c.service.leave(roster.id)
        try await b.sync()
        try await b.service.leave(roster.id)
        try await a.sync()

        let session = Session(vault: a.vault, relay: a.relay, camera: Camera())
        session.active = true
        session.path = [.conversation(.group(roster.id)), .groupDetails(roster.id)]
        await session.refresh()
        let target = try XCTUnwrap(session.destination(for: roster.id))
        XCTAssertFalse(target.canSend)
        let expected = try XCTUnwrap(target.timerAudience)
        XCTAssertNotNil(expected.unavailablePolicy)
        let queued = await session.sendGroup(.timer(.oneDay), expected: expected)
        XCTAssertTrue(queued)
        try await a.sync()
        let after = try await a.state()
        XCTAssertEqual(try after.roster(for: roster.id).policy, ChatPolicy(duration: .oneDay, revision: 2, author: a.id))
    }

    func testTheTimerCanBeSeenAndChangedOnItsPagesAndNotInTheChat() async throws {
        let (a, b, _, roster) = try await setup()
        let session = Session(vault: a.vault, relay: a.relay, camera: Camera())
        let group = ConversationID.group(roster.id), friend = ConversationID.direct(b.id)
        session.active = true
        for duration in [ChatDuration.oneHour, .never] {
            session.path = [.conversation(group), .groupDetails(roster.id)]
            await session.refresh()
            XCTAssertTrue(session.showsTimer(of: group))
            XCTAssertFalse(session.showsTimer(of: friend))
            let expected = try XCTUnwrap(session.destination(for: roster.id)?.timerAudience)
            let sent = await session.sendGroup(.timer(duration), expected: expected)
            XCTAssertTrue(sent)
            try await a.sync()
            await session.refresh()
            XCTAssertEqual(session.timer(of: group), duration)
        }
        _ = try await session.exchange.setDuration(.sevenDays, for: b.id)
        for page in [Screen.profile(b.id), .member(group: roster.id, peer: b.id)] {
            session.path = [.conversation(group), .groupDetails(roster.id), page]
            await session.refresh()
            XCTAssertTrue(session.showsTimer(of: friend))
            XCTAssertFalse(session.showsTimer(of: group))
            XCTAssertEqual(session.timer(of: friend), .sevenDays)
        }
        // Not from anywhere else.
        session.path = [.groupDetails(roster.id)]
        await session.refresh()
        let expected = try XCTUnwrap(session.destination(for: roster.id)?.timerAudience)
        for page in [Screen.conversation(group), .member(group: roster.id, peer: b.id), .settings, .conversation(friend), .groupDetails(UUID())] {
            session.path = [page]
            await session.refresh()
            if case .conversation(let thread) = page { XCTAssertTrue(session.isViewing(thread)) }
            XCTAssertFalse(session.showsTimer(of: group))
            if case .conversation = page { XCTAssertFalse(session.showsTimer(of: friend)) }
            let sent = await session.sendGroup(.timer(.oneDay), expected: expected)
            XCTAssertFalse(sent)
        }
    }

    func testReviewCannotSurviveSuspensionEvenWhenSameCardVerifiedAgain() async throws {
        let (a, b, _, roster) = try await setup()
        let session = Session(vault: a.vault, relay: a.relay, camera: Camera())
        let thread = ConversationID.group(roster.id)
        session.active = true
        session.path = [.conversation(thread)]
        await session.refresh()
        let displayed = try XCTUnwrap(session.destination(for: roster.id))
        session.message(for: thread).wrappedValue = "Keep this draft"
        session.capture(for: thread)
        let image = try photo()
        session.draft = try Draft(photo: image, image: PhotoCodec.render(image))
        try await a.vault.transaction { state in
            let records = state.records
            state.suspend(b.id)
            state.records = records
            state.contacts[b.id] = Contact(card: b.card, isFriend: true, localVerified: true, remoteVerified: true)
        }
        do {
            _ = try await a.exchange.sendGroup(.timer(.oneHour), expected: roster, access: displayed.access)
            XCTFail("A revoked timer sheet cannot queue a change")
        } catch GroupService.Failure.conflict {}
        await session.refresh()
        let sent = await session.sendGroup(.photo(image, seconds: 10, retention: .replay), expected: roster)
        XCTAssertFalse(sent)
        XCTAssertEqual(session.draft?.photo.digest, image.digest)
        session.path = [.conversation(thread)]
        await session.refresh()
        XCTAssertEqual(session.message(for: thread).wrappedValue, "Keep this draft")
        let textSent = await session.sendGroup(.text("Keep this draft"), expected: roster)
        XCTAssertFalse(textSent)
        let after = try await a.state()
        XCTAssertTrue(after.history.isEmpty)
        XCTAssertTrue(after.groupOutbox.isEmpty)
        XCTAssertTrue(after.attachmentIDs.isEmpty)
        session.leave()
        XCTAssertEqual(session.message(for: thread).wrappedValue, "")
    }

    func testRemoteTimerChangesRequireReviewOfEachPendingDraft() async throws {
        let (a, b, _, roster) = try await setup()
        let thread = ConversationID.group(roster.id)
        let composer = Session(vault: a.vault, relay: a.relay, camera: Camera())
        let camera = Session(vault: a.vault, relay: a.relay, camera: Camera())
        for view in [composer, camera] {
            view.active = true
            view.path = [.conversation(thread)]
            await view.refresh()
        }
        composer.message(for: thread).wrappedValue = "Dinner?"
        camera.capture(for: thread)
        let image = try photo()
        camera.draft = try Draft(photo: image, image: PhotoCodec.render(image))
        await camera.refresh()

        _ = try await b.exchange.sendGroup(.timer(.never), expected: roster)
        try await b.sync()
        try await a.sync()
        // Both views still display the old policy at the instant of the tap.
        let snap = GroupContent.photo(image, seconds: nil, retention: .saved)
        let oldText = await composer.sendGroup(.text("Dinner?"), expected: roster)
        let oldPhoto = await camera.sendGroup(snap, expected: roster)
        XCTAssertFalse(oldText || oldPhoto)
        XCTAssertEqual(composer.message(for: thread).wrappedValue, "Dinner?")
        XCTAssertEqual(camera.draft?.photo.digest, image.digest)
        let target = try XCTUnwrap(composer.destination(for: roster.id))
        XCTAssertEqual(target.roster.policy.duration, .never)
        let implicitText = await composer.sendGroup(.text("Dinner?"), expected: target.roster)
        let implicitPhoto = await camera.sendGroup(snap, expected: target.roster)
        XCTAssertFalse(implicitText || implicitPhoto)
        let before = try await a.state()
        XCTAssertEqual(before.history.values.map(\.content), [.setting])
        XCTAssertTrue(before.attachmentIDs.isEmpty)
        composer.approveMessage(target)
        let queued = await composer.sendGroup(.text("Dinner?"), expected: target.roster)
        XCTAssertTrue(queued)
        XCTAssertEqual(composer.message(for: thread).wrappedValue, "")
        XCTAssertEqual(camera.draft?.photo.digest, image.digest)
    }

    func testSubmittedGroupTextCannotBeEditedDuringCommit() async throws {
        let (a, _, _, roster) = try await setup()
        let armed = Mutex(false)
        let (writing, started) = AsyncStream<Void>.makeStream()
        let resume = DispatchSemaphore(value: 0)
        let vault = try Vault(namespace: a.namespace, beforeCommit: {
            if armed.withLock({ enabled in
                defer { enabled = false }
                return enabled
            }) {
                started.yield()
                guard resume.wait(timeout: .now() + 5) == .success else { throw URLError(.timedOut) }
            }
        })
        let thread = ConversationID.group(roster.id)
        let session = Session(vault: vault, relay: a.relay, camera: Camera())
        session.path = [.conversation(thread)]
        session.active = true
        defer { session.setActive(false) }
        await session.refresh()
        let field = session.message(for: thread)
        field.wrappedValue = "First"
        armed.withLock { $0 = true }
        let send = Task {
            defer { started.finish() }
            return await session.sendGroup(.text("First"), expected: roster)
        }
        var iterator = writing.makeAsyncIterator()
        let committing: Void? = await iterator.next()
        XCTAssertNotNil(committing)
        field.wrappedValue += "Second"
        XCTAssertEqual(field.wrappedValue, "First")
        resume.signal()
        let queued = await send.value
        XCTAssertTrue(queued)
        XCTAssertEqual(field.wrappedValue, "")
        field.wrappedValue = "Second"
        XCTAssertEqual(field.wrappedValue, "Second")
        let history = try await vault.inspect { state, _ in state.history.values.map(\.content) }
        XCTAssertEqual(history, [.text("First")])
    }

    func testPendingCaptureCannotFollowAuthorIntoNewMembership() async throws {
        let (creator, author, other, roster) = try await setup()
        let session = Session(vault: author.vault, relay: author.relay, camera: Camera())
        let thread = ConversationID.group(roster.id)
        session.path = [.conversation(thread)]
        session.active = true
        await session.refresh()
        session.capture(for: thread)
        XCTAssertEqual(session.path.last, .capture(thread))
        XCTAssertEqual(session.photoReview?.roster, roster)
        let request = session.camera.generation
        let image = try photo()
        let delayed = try Draft(photo: image, image: PhotoCodec.render(image))

        // The original author leaves and rejoins before the camera callback.
        try await creator.service.remove(author.id, from: roster)
        try await creator.service.remove(other.id, from: creator.state().roster(for: roster.id))
        try await creator.service.replace(creator.state().roster(for: roster.id), peers: [author.id])
        try await author.service.refresh()
        await session.refresh()
        XCTAssertNotEqual(request, session.camera.generation)
        session.finishCapture(delayed, generation: request)
        XCTAssertEqual(session.path, [.conversation(thread)])
        XCTAssertNotNil(session.alert)
        XCTAssertNil(session.photoReview)
        XCTAssertNil(session.draft)
        XCTAssertFalse(session.canReviewPhoto)

        session.alert = nil
        await session.refresh()
        session.capture(for: thread)
        XCTAssertEqual(session.path, [.conversation(thread), .capture(thread)])
        let next = try XCTUnwrap(session.photoReview)
        XCTAssertNotEqual(next.roster.member(author.id), roster.member(author.id))
        XCTAssertEqual(next.recipients.map(\.id), [creator.id])
        session.finishCapture(delayed, generation: request)
        XCTAssertNil(session.draft)
        let fresh = try photo()
        let replacement = try Draft(photo: fresh, image: PhotoCodec.render(fresh))
        session.finishCapture(replacement, generation: session.camera.generation)
        XCTAssertEqual(session.draft?.photo.digest, fresh.digest)
        XCTAssertTrue(session.canReviewPhoto)
    }

    func testGroupCameraRequiresBoundReviewToRevealPhoto() async throws {
        let (a, _, _, roster) = try await setup()
        let thread = ConversationID.group(roster.id)
        let session = Session(vault: a.vault, relay: a.relay, camera: Camera())
        session.path = [.conversation(thread), .capture(thread)]
        session.active = true
        await session.refresh()
        XCTAssertNil(session.photoReview)
        let image = try photo()
        let unbound = try Draft(photo: image, image: PhotoCodec.render(image))
        session.draft = unbound
        XCTAssertFalse(session.canReviewPhoto)
        session.draft = nil
        session.finishCapture(unbound, generation: session.camera.generation)
        XCTAssertNil(session.draft)
        XCTAssertEqual(session.path, [.conversation(thread)])
    }

    // Simulate disk pressure during a camera reply with text underneath.
    // Use a real vault and Signal queue. The commit fails. So does the refresh after it, which has an
    // expired receipt to remove.
    private func interruptedWrite() async throws -> (Session, Vault, GroupAudience, SealedPhoto) {
        let (a, _, _, roster) = try await setup()
        let full = Mutex(false), refused = Mutex(0)
        let vault = try Vault(namespace: a.namespace, beforeCommit: {
            if full.withLock({ $0 }) {
                refused.withLock { $0 += 1 }
                throw CocoaError(.fileWriteOutOfSpace)
            }
        })
        let session = Session(vault: vault, relay: a.relay, camera: Camera())
        let thread = ConversationID.group(roster.id)
        session.path = [.conversation(thread)]
        session.active = true
        session.typingPause = .seconds(60) // The writes are counted.
        await session.refresh()
        session.message(for: thread).wrappedValue = "On the way"
        session.capture(for: thread)
        let image = try photo()
        session.draft = try Draft(photo: image, image: PhotoCodec.render(image))
        await session.refresh()
        try await vault.transaction { $0.receipts[.friendRequest(id: UUID())] = 1 }
        full.withLock { $0 = true }
        let queued = await session.sendGroup(.photo(image, seconds: 5, retention: .saved), expected: roster)
        XCTAssertFalse(queued)
        XCTAssertNotNil(session.alert)
        XCTAssertNil(session.destination(for: roster.id))
        XCTAssertNil(session.photoReview)
        XCTAssertFalse(session.canReviewPhoto)
        XCTAssertNil(session.messageReview(for: roster.id))
        XCTAssertEqual(session.message(for: thread).wrappedValue, "")
        XCTAssertEqual(refused.withLock { $0 }, 2, "The photo and the refresh")
        let before = try await vault.inspect { state, _ in state }
        XCTAssertTrue(before.history.isEmpty && before.groupOutbox.isEmpty && before.attachmentIDs.isEmpty)
        full.withLock { $0 = false }
        session.alert = nil
        return (session, vault, roster, image)
    }

    func testGroupDraftsRecoverAfterFailedRefresh() async throws {
        let (session, _, roster, image) = try await interruptedWrite()
        defer { session.setActive(false) }
        await session.refresh()
        XCTAssertEqual(session.photoReview?.roster, roster)
        XCTAssertTrue(session.canReviewPhoto)
        XCTAssertEqual(session.draft?.photo.digest, image.digest)
        let retried = await session.sendGroup(.photo(image, seconds: 5, retention: .saved), expected: roster)
        XCTAssertTrue(retried)
        let thread = ConversationID.group(roster.id)
        XCTAssertEqual(session.path, [.conversation(thread)])
        // Once the chat has loaded.
        for _ in 0..<500 where session.message(for: thread).wrappedValue.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(session.message(for: thread).wrappedValue, "On the way")
        let sent = await session.sendGroup(.text("On the way"), expected: roster)
        XCTAssertTrue(sent)
    }

    func testGroupDraftsKeepTheirAudienceThroughFailedRefresh() async throws {
        let (session, vault, roster, image) = try await interruptedWrite()
        try await vault.transaction { state in
            let owner = try state.enrolled().card.id
            let departing = try XCTUnwrap(roster.members.first { $0.id != owner })
            let smaller = GroupAudience(id: roster.id, revision: 2, members: roster.members.filter { $0 != departing },
                                        policy: roster.policy)
            state.groups[roster.id]?.reconcile(smaller)
        }
        await session.refresh()
        let current = try XCTUnwrap(session.destination(for: roster.id))
        XCTAssertEqual(current.recipients.count, 1)
        XCTAssertEqual(session.photoReview?.roster, roster)
        let photoSent = await session.sendGroup(.photo(image, seconds: 5, retention: .saved), expected: current.roster)
        XCTAssertFalse(photoSent)
        let thread = ConversationID.group(roster.id)
        session.path = [.conversation(thread)]
        await session.refresh()
        XCTAssertEqual(session.message(for: thread).wrappedValue, "On the way")
        XCTAssertEqual(session.messageReview(for: roster.id)?.roster, roster)
        let textSent = await session.sendGroup(.text("On the way"), expected: current.roster)
        XCTAssertFalse(textSent)
    }

    func testFailedRefreshCannotRestoreDraftsAfterRejoining() async throws {
        let (session, vault, roster, _) = try await interruptedWrite()
        try await vault.transaction { state in
            let me = try state.enrolled().card
            let members = roster.members.map { $0.id == me.id ? GroupMember(card: me, period: UUID(), startRevision: 3) : $0 }
            state.groups[roster.id]?.reconcile(GroupAudience(id: roster.id, revision: 3, members: members,
                                                            policy: roster.policy))
        }
        await assertDiscarded(session, roster)
    }

    func testFailedRefreshCannotTransferDraftsToAnotherMember() async throws {
        let (session, vault, roster, _) = try await interruptedWrite()
        try await vault.transaction { state in
            let owner = try state.enrolled().card.id
            let other = try XCTUnwrap(roster.members.first { $0.id != owner })
            state.account = Account(card: other.card, credential: Data([1]), pending: [])
        }
        await assertDiscarded(session, roster)
    }

    func testInterruptionDuringFailedRefreshKeepsOnlyTheReview() async throws {
        let (session, _, roster, image) = try await interruptedWrite()
        session.setActive(false)
        session.setActive(true)
        defer { session.leave() }
        await session.refresh()
        XCTAssertEqual(session.draft?.photo.digest, image.digest)
        XCTAssertEqual(session.photoReview?.roster, roster)
        XCTAssertEqual(session.message(for: .group(roster.id)).wrappedValue, "")
        session.setActive(false)
        session.leave()
        session.setActive(true)
        await session.refresh()
        XCTAssertNil(session.photoReview)
        XCTAssertNil(session.draft)
        // The words come back with the chat, for the group as it is now.
        let thread = ConversationID.group(roster.id)
        session.path = [.conversation(thread)]
        await session.refresh()
        XCTAssertEqual(session.message(for: thread).wrappedValue, "On the way")
        let current = try XCTUnwrap(session.destination(for: roster.id))
        XCTAssertNil(current.change(since: try XCTUnwrap(session.messageReview(for: roster.id))))
    }

    private func assertDiscarded(_ session: Session, _ roster: GroupAudience) async {
        await session.refresh()
        XCTAssertNil(session.photoReview)
        XCTAssertNil(session.draft)
        let thread = ConversationID.group(roster.id)
        session.path = [.conversation(thread)]
        await session.refresh()
        XCTAssertNil(session.messageReview(for: roster.id))
        XCTAssertEqual(session.message(for: thread).wrappedValue, "")
    }

    func testNeverAdmitBeforeSuccessfulRefresh() async throws {
        let (a, _, _, roster) = try await setup()
        let message = try await a.exchange.sendGroup(.text("offline"), expected: roster)
        await mail.fail("list")
        do { try await a.sync(); XCTFail("Refresh failed") } catch URLError.timedOut {}
        let attempts = await mail.admissions.filter { $0.messageID == message }
        XCTAssertTrue(attempts.isEmpty)
        try await a.sync()
        let state = try await a.state()
        XCTAssertEqual(state.history.values.first?.status, .sent)
    }

    func testTimerCannotStandInForScopedConfirmation() async throws {
        let (_, b, c, roster) = try await setup(verified: false)
        try await b.verify(c, in: roster.id)
        try await c.verify(b, in: roster.id)
        let expected = try await b.state().groupProof(for: c.card, in: roster.id)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let forged = GroupConfirmation(proof: expected, revision: roster.revision, messageID: UUID(),
                                       deliveryID: UUID(), expiresAt: now + Snap.lifetimeMilliseconds)
        let update = GroupTimerPacket(proof: expected, revision: roster.revision, messageID: forged.messageID,
                                      deliveryID: forged.deliveryID, expiresAt: forged.expiresAt,
                                      expectedPolicy: PolicyStamp(.initial),
                                      policy: ChatPolicy(duration: .never, revision: 1, author: b.id))
        let engine = try await SignalEngine(id: b.id, records: b.state().records, pins: [c.id: c.card.identityKey])
        let sealed = try engine.seal(JSONEncoder().encode(update), to: c.id)
        var state = try await c.state()
        XCTAssertThrowsError(try state.receiveGroupConfirmation(sealed, expected: forged,
                                                               relayExpiry: forged.expiresAt, now: now))
        XCTAssertFalse(state.compared(by: b.id))
    }

    func testSameLogicalIDAcrossThreadsAndFreshDuplicateSeal() async throws {
        let (a, b, _, roster) = try await setup()
        let message = try await a.exchange.sendText("direct", to: b.id, expectedPolicy: .initial)
        try await a.sync()
        try await b.sync()
        let context = try GroupMessageContext(groupID: roster.id, revision: roster.revision, messageID: message,
                                              sender: XCTUnwrap(roster.member(a.id)), owner: XCTUnwrap(roster.member(b.id)))
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let expiry = now + Snap.lifetimeMilliseconds
        let engine = try await SignalEngine(id: a.id, records: a.state().records, pins: [b.id: b.card.identityKey])
        var state = try await b.state()
        for body in ["first", "duplicate"] {
            let id = UUID()
            let plain = GroupPacket(version: 1, context: context, deliveryID: id, issuedAt: now, expiresAt: expiry,
                                    payload: .text(body, .initial))
            let packet = try engine.seal(JSONEncoder().encode(plain), to: b.id)
            var envelope = Envelope(deliveryID: id.relayID, recipient: b.id.relayID, expiresAt: expiry,
                                    kind: packet.kind, packet: packet.bytes, attachmentID: nil, ciphertext: nil,
                                    sender: a.id.relayID)
            let receipt = try GroupReceipt(groupID: roster.id, revision: 1, sender: GroupParticipant(context.sender),
                                           messageID: message, expiresAt: expiry, expectedPolicy: PolicyStamp(.initial),
                                           verificationPeer: nil, recipient: GroupParticipant(context.owner),
                                           deliveryID: id, digest: envelope.digest(sender: a.id))
            var unadmitted = state
            unadmitted.groups[roster.id]?.archive()
            XCTAssertThrowsError(try unadmitted.receiveGroup(envelope, receipt: receipt, localID: UUID(),
                                                             now: now, ready: []))
            XCTAssertNil(unadmitted.receipts[.delivery(sender: a.id, id: id)])
            envelope.group = receipt
            _ = try state.receiveGroup(envelope, receipt: receipt, localID: UUID(), now: now, ready: [roster.id])
            XCTAssertEqual(state.receipts[.delivery(sender: a.id, id: id)], expiry)
        }
        let direct = state.history.values.filter { $0.conversation == .direct(a.id) }
        let group = state.history.values.filter { $0.conversation == .group(roster.id) }
        XCTAssertEqual(direct.map(\.content), [.text("direct")])
        XCTAssertEqual(group.map(\.content), [.text("first")])
    }
}

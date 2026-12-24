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
        let id = try await b.exchange.sendGroup(.photo(photo(), seconds: 10, retention: .once), expected: roster)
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

    func testPartialRetry() async throws {
        let (a, b, c, roster) = try await setup()
        let message = try await a.exchange.sendGroup(.text("backoff"), expected: roster)
        await mail.fail("quota-" + c.id.relayID)
        do { try await a.sync(); XCTFail("Quota") } catch Relay.Failure.status(429) {}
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

    func testStorageFailure() async throws {
        let (a, b, _, roster) = try await setup()
        let directory = URL.applicationSupportDirectory.appending(path: a.namespace.uuidString)
        let snapshot = directory.appending(path: "snapshot")
        let before = try Data(contentsOf: snapshot)
        let failing = try Vault(namespace: a.namespace, replace: { _, _ in throw CocoaError(.fileWriteOutOfSpace) })
        do {
            _ = try await Exchange(vault: failing, relay: a.relay)
                .sendGroup(.photo(photo(), seconds: nil, retention: .saved), expected: roster)
            XCTFail("Disk full")
        } catch CocoaError.fileWriteOutOfSpace {}
        let after = try await a.state()
        XCTAssertEqual(before, try Data(contentsOf: snapshot))
        XCTAssertTrue(after.history.isEmpty)
        XCTAssertTrue(after.attachmentIDs.isEmpty)
        XCTAssertTrue(after.groupOutbox.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["snapshot"])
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
        do { try await a.sync(now: expiry); XCTFail("Quota") } catch Relay.Failure.status(429) {}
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
        for fault in ["stripReceipt", "logical", "proof"] {
            await mail.fail(fault)
            do { try await b.sync(); XCTFail("Accepted \(fault)") } catch {}
            let rejected = try await b.state()
            XCTAssertTrue(rejected.history.isEmpty)
        }
        await mail.fail("ack")
        do { try await b.sync(); XCTFail("Lost ack") } catch URLError.timedOut {}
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
        _ = try await a.exchange.sendGroup(.photo(photo(), seconds: 5, retention: .once), expected: roster)
        _ = try await a.vault.transaction { $0.sweepPhotos(at: Date() + 86_401) }
        let state = try await a.state()
        XCTAssertTrue(state.history.isEmpty)
        XCTAssertTrue(state.attachmentIDs.isEmpty)
        XCTAssertTrue(state.groupOutbox.isEmpty)
    }

    func testRevocationAndIdentityChangeStopOutstandingRecipients() async throws {
        let (a, b, c, roster) = try await setup()
        let id = try await a.exchange.sendGroup(.photo(photo(), seconds: nil, retention: .once), expected: roster)
        await mail.fail("quota-" + b.id.relayID)
        await mail.fail("revoked-" + c.id.relayID)
        do { try await a.sync(); XCTFail("Quota") } catch Relay.Failure.status(429) {}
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
        session.path = [.conversation(.group(roster.id))]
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

    func testTheTimerCanBeSeenAndChangedInTheChatAndOnItsDetails() async throws {
        let (a, b, _, roster) = try await setup()
        let session = Session(vault: a.vault, relay: a.relay, camera: Camera())
        let group = ConversationID.group(roster.id), friend = ConversationID.direct(b.id)
        session.active = true
        for (path, duration) in [([Screen.conversation(group)], ChatDuration.oneHour),
                                 ([.conversation(group), .groupDetails(roster.id)], .never)] {
            session.path = path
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
        let expected = try XCTUnwrap(session.destination(for: roster.id)?.timerAudience)
        for page in [Screen.member(group: roster.id, peer: b.id), .settings, .conversation(.direct(b.id)), .groupDetails(UUID())] {
            session.path = [page]
            XCTAssertFalse(session.showsTimer(of: group))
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
        let sent = await session.sendGroup(.photo(image, seconds: 10, retention: .once), expected: roster)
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
        session.setActive(false)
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
        let vault = try Vault(namespace: a.namespace, replace: { source, target in
            if armed.withLock({ enabled in
                defer { enabled = false }
                return enabled
            }) {
                started.yield()
                guard resume.wait(timeout: .now() + 5) == .success else { throw URLError(.timedOut) }
            }
            guard rename(source.path, target.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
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
    // Use a real vault and Signal queue. Only the snapshot write can fail.
    private func interruptedWrite() async throws -> (Session, Vault, GroupAudience, SealedPhoto) {
        let (a, _, _, roster) = try await setup()
        let full = Mutex(false)
        let vault = try Vault(namespace: a.namespace, replace: { source, target in
            if full.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
            guard rename(source.path, target.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        })
        let session = Session(vault: vault, relay: a.relay, camera: Camera())
        let thread = ConversationID.group(roster.id)
        session.path = [.conversation(thread)]
        session.active = true
        await session.refresh()
        session.message(for: thread).wrappedValue = "On the way"
        session.capture(for: thread)
        let image = try photo()
        session.draft = try Draft(photo: image, image: PhotoCodec.render(image))
        await session.refresh()
        full.withLock { $0 = true }
        let queued = await session.sendGroup(.photo(image, seconds: 5, retention: .saved), expected: roster)
        XCTAssertFalse(queued)
        XCTAssertNotNil(session.alert)
        XCTAssertNil(session.destination(for: roster.id))
        XCTAssertNil(session.photoReview)
        XCTAssertFalse(session.canReviewPhoto)
        XCTAssertNil(session.messageReview(for: roster.id))
        XCTAssertEqual(session.message(for: thread).wrappedValue, "")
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
        await assertDiscarded(session, roster)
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

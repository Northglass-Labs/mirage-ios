import Synchronization
import UIKit
import XCTest
@testable import Mirage

@MainActor
final class GroupViewerTests: XCTestCase {
    private let namespaces = (0..<4).map { _ in UUID() }
    private let alice = GroupMember(card: Card(id: UUID(), identityKey: Data([1])), period: UUID())
    private let bob = GroupMember(card: Card(id: UUID(), identityKey: Data([2])), period: UUID())
    private let casey = GroupMember(card: Card(id: UUID(), identityKey: Data([3])), period: UUID())
    private var wall = Date(timeIntervalSince1970: 1_100)

    // Deliberately collide the DM and group UUIDs, including the creator's authored items.
    private var thread: ConversationID { .group(alice.id) }
    private var short: ChatPolicy { ChatPolicy(duration: .fiveMinutes, revision: 1, author: alice.id) }

    override func tearDown() async throws {
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: id.uuidString))
        }
    }

    private func session(_ vault: Vault, in destination: ConversationID? = nil) async throws -> Session {
        let relay = try Relay(base: URL(string: "https://fixture.invalid")!) { _ in throw Relay.Failure.invalidEndpoint }
        let app = Session(vault: vault, relay: relay, camera: Camera(), wall: { self.wall })
        app.path = [.conversation(destination ?? thread)]
        app.active = true
        await app.refresh()
        return app
    }

    private func seed(_ owner: GroupMember, vault: Vault? = nil) async throws -> Vault {
        let store = try vault ?? Vault(namespace: namespaces[owner == bob ? 0 : 1])
        let creator = alice, peer = owner == bob ? casey : bob
        let roster = GroupAudience(id: creator.id, revision: 1, members: [creator, bob, casey], policy: short)
        let proof = GroupProof(groupID: creator.id, sender: owner, recipient: peer)
        try await store.transaction { state in
            state.account = Account(card: owner.card, credential: Data(), pending: [])
            state.contacts[creator.id] = Contact(card: creator.card, isFriend: true, localVerified: true, remoteVerified: true)
            state.contacts[peer.id] = Contact(card: peer.card)
            state.groups[creator.id] = GroupState(title: "Group", creator: creator.id, roster: roster,
                                                  proofs: [proof, proof.reversed])
        }
        return store
    }

    private func image() throws -> SealedPhoto {
        try PhotoCodec.prepare(UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4))
            .jpegData(withCompressionQuality: 1) { $0.fill(CGRect(x: 0, y: 0, width: 4, height: 4)) })
    }

    private func photo(_ vault: Vault, from author: GroupMember, retention: Retention = .saved,
                       seconds: Int? = nil, message: UUID = UUID(), direct: Bool = false) async throws -> UUID {
        let sealed = try image(), id = UUID(), group = alice.id
        try await vault.transaction(staging: sealed.ciphertext, id: id) { state in
            let roster = try state.roster(for: group)
            let owner = try XCTUnwrap(roster.member(state.enrolled().card.id))
            let snap = try Snap(senderID: author.id, recipientID: owner.id, issuedAt: 1_000_000,
                                digest: sealed.digest, key: sealed.key, seconds: seconds, retention: retention,
                                messageID: message, policy: retention == .saved ? (direct ? .initial : roster.policy) : nil,
                                groupID: direct ? nil : group)
            if direct {
                state.recordPhoto(StoredPhoto(snap: snap, assetID: id), outgoing: false)
            } else {
                let context = GroupMessageContext(groupID: group, revision: roster.revision, messageID: message,
                                                  sender: author, owner: owner)
                state.recordGroup(.photo(retention: retention, seconds: seconds), context: context, id: id,
                                  issuedAt: snap.issuedAt, policy: snap.policy, photo: snap)
            }
        }
        return id
    }

    func testIndependentTimers() async throws {
        let first = try await seed(bob), second = try await seed(casey)
        let message = UUID()
        let b = try await photo(first, from: alice, seconds: 3, message: message)
        let c = try await photo(second, from: alice, seconds: 3, message: message)
        let left = try await session(first), right = try await session(second)
        let prefetched = try? await left.viewer.preview(b, in: thread)
        XCTAssertNil(prefetched)
        await left.markSeen(b)
        XCTAssertNil(left.thread(for: thread).first?.deadline)
        let bobFirstView = wall
        _ = try await left.viewer.open(b, now: wall)
        left.viewer.dismiss()
        wall += 90
        _ = try await left.viewer.open(b, now: wall)
        let bobDeadline = left.thread(for: thread).first?.deadline
        XCTAssertEqual(bobDeadline, bobFirstView.addingTimeInterval(300))
        let caseyUnread = try XCTUnwrap(right.thread(for: thread).first)
        XCTAssertNil(caseyUnread.deadline)
        XCTAssertTrue(caseyUnread.isUnread)
        _ = try await right.viewer.open(c, now: wall)
        XCTAssertEqual(right.thread(for: thread).first?.deadline, wall + 300)
        wall += 210
        XCTAssertNil(left.viewer.image)
        XCTAssertNotNil(right.viewer.image)
        try await left.viewer.sweep()
        let expired = try? await first.read(b)
        XCTAssertNil(expired)
        let retained = try await second.read(c)
        XCTAssertFalse(retained.isEmpty)
    }

    func testSevenDurationsAndRestart() async throws {
        let vault = try await seed(bob)
        let author = casey, owner = bob, group = alice.id
        let choices: [(ChatDuration, TimeInterval?)] = [
            (.fiveMinutes, 300), (.oneHour, 3600), (.oneDay, 86400), (.sevenDays, 604800),
            (.fourteenDays, 1209600), (.thirtyDays, 2592000), (.never, nil)
        ]
        try await vault.transaction { state in
            for (index, choice) in choices.enumerated() {
                let context = GroupMessageContext(groupID: group, revision: 1, messageID: UUID(), sender: author, owner: owner)
                let policy = ChatPolicy(duration: choice.0, revision: UInt64(index + 1), author: author.id)
                state.recordGroup(.text("Test"), context: context, id: UUID(), issuedAt: 1_000_000 + Int64(index), policy: policy)
            }
        }
        let app = try await session(vault)
        XCTAssertEqual(app.inbox.groupActivity[group]?.unread, 7)
        let unread = app.thread(for: thread)
        XCTAssertEqual(unread.count, 7)
        XCTAssertFalse(unread.contains(where: app.canReveal))
        for item in unread { await app.markSeen(item.id) }
        let seen = app.thread(for: thread)
        XCTAssertTrue(seen.allSatisfy(app.canReveal))
        XCTAssertEqual(seen.map(\.deadline), choices.map { $0.1.map { wall + $0 } })
        app.setActive(false)
        wall += 2_592_000
        let restarted = try await session(Vault(namespace: namespaces[0]))
        XCTAssertEqual(restarted.thread(for: thread).map(\.id), [try XCTUnwrap(seen.last).id])
        XCTAssertNil(restarted.thread(for: thread).first?.deadline)
    }

    func testReplayIsolation() async throws {
        let first = try await seed(bob), second = try await seed(casey)
        let message = UUID()
        let b = try await photo(first, from: alice, retention: .replay, message: message)
        let c = try await photo(second, from: alice, retention: .replay, message: message)
        let once = try await photo(first, from: casey, retention: .once)
        let left = try await session(first), right = try await session(second)
        _ = try await left.viewer.open(once, now: wall)
        left.viewer.dismiss()
        XCTAssertThrowsError(try left.viewer.replay())
        let spent = try? await left.viewer.open(once, now: wall)
        XCTAssertNil(spent)
        _ = try await left.viewer.open(b, now: wall)
        _ = try await right.viewer.open(c, now: wall)
        left.viewer.dismiss()
        right.viewer.dismiss()
        _ = try left.viewer.replay()
        left.viewer.dismiss()
        let bobCanReplay = (try? left.viewer.replay()) != nil
        let caseyCanReplay = (try? right.viewer.replay()) != nil
        XCTAssertTrue(caseyCanReplay)
        XCTAssertFalse(bobCanReplay)
        let consumed = try await first.inspect { state, _ in state }
        XCTAssertTrue(consumed.inbox.isEmpty)
        XCTAssertTrue(consumed.attachmentIDs.isEmpty)
        XCTAssertEqual(consumed.history.count, 2)
        XCTAssertTrue(consumed.history.values.allSatisfy { !$0.isUnread })
        wall = Date(timeIntervalSince1970: 87_400)
        try await left.viewer.sweep()
        try await right.viewer.sweep()
        XCTAssertNil(right.viewer.image)
        let cleared = try await first.inspect { state, _ in state.history.isEmpty }
        XCTAssertTrue(cleared)
    }

    func testGroupSnapsOpenFromChatsAndLeaveTheirReplaysToTheGroup() async throws {
        let vault = try await seed(bob)
        let first = try await photo(vault, from: alice, retention: .replay)
        let second = try await photo(vault, from: casey, retention: .replay)
        let personal = try await photo(vault, from: alice, retention: .once, direct: true)
        let app = try await session(vault)
        app.path = []
        app.viewer.tapDelay = .zero
        app.openSnaps(in: thread)
        for _ in 0..<2 {
            for _ in 0..<500 where !app.viewer.isPresenting { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(app.viewer.isPresenting)
            app.viewer.tap()
        }
        for _ in 0..<500 where app.showsSnaps { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(app.showsSnaps)
        let state = try await vault.inspect { state, _ in state }
        XCTAssertEqual(state.history.values.filter(\.isUnread).map(\.id), [personal], "Never another chat")
        app.path = [.conversation(thread)]
        await app.refresh()
        XCTAssertEqual(app.viewer.replayIDs, [first, second])
        _ = try app.viewer.replay(second)
        app.viewer.dismiss()
        XCTAssertEqual(app.viewer.replayIDs, [first])
    }

    func testGroupAndDMIsolationIncludingArchive() async throws {
        let vault = try await seed(bob)
        let shared = try await photo(vault, from: alice)
        let personal = try await photo(vault, from: alice, direct: true)
        let app = try await session(vault)
        let dm = ConversationID.direct(alice.id)
        XCTAssertEqual(app.thread(for: thread).map(\.id), [shared])
        XCTAssertTrue(app.thread(for: alice.id).isEmpty)
        XCTAssertEqual(app.policy(for: thread), short)
        XCTAssertEqual(app.inbox.activity[alice.id]?.unread, 1)
        XCTAssertEqual(app.inbox.groupActivity[alice.id]?.unread, 1)
        _ = try await app.viewer.preview(shared, in: thread)
        let misrouted = try? await app.viewer.preview(shared, peer: alice.id)
        XCTAssertNil(misrouted)
        let wrongOpen = try? await app.viewer.open(personal, now: wall)
        XCTAssertNil(wrongOpen)
        await app.markSeen(personal)
        let deletion: Void? = try? await app.deleteItem(personal)
        XCTAssertNil(deletion)
        app.path = [.conversation(alice.id)]
        await app.refresh()
        XCTAssertTrue(app.thread(for: thread).isEmpty)
        XCTAssertEqual(app.thread(for: dm).map(\.id), [personal])
        XCTAssertTrue(try XCTUnwrap(app.thread(for: dm).first).isUnread)
        _ = try await app.viewer.preview(personal, peer: alice.id)
        let archivedOpen = try? await app.viewer.open(shared, now: wall)
        XCTAssertNil(archivedOpen)
        _ = try await app.viewer.open(personal, now: wall)
        let id = alice.id
        try await vault.transaction { $0.groups[id]?.archive() }
        XCTAssertNotNil(app.viewer.image)
        app.path = [.conversation(thread)]
        await app.refresh()
        XCTAssertNil(app.viewer.image)
        XCTAssertEqual(app.thread(for: thread).map(\.id), [shared])
        _ = try await app.viewer.preview(shared, in: thread)
    }

    func testFirstViewWriteFailuresAndInterruption() async throws {
        let failing = Mutex(false)
        let vault = try await seed(bob, vault: Vault(namespace: namespaces[0], replace: { source, target in
            if failing.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
            guard rename(source.path, target.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        }))
        let inline = try await photo(vault, from: casey)
        let timed = try await photo(vault, from: casey, seconds: 5)
        let temporary = try await photo(vault, from: casey, retention: .replay)
        let app = try await session(vault)
        _ = try await app.viewer.preview(inline, in: thread)
        failing.withLock { $0 = true }
        let result = await app.markSeen(inline)
        XCTAssertFalse(result)
        for id in [timed, temporary] {
            let opened = try? await app.viewer.open(id, now: wall)
            XCTAssertNil(opened)
        }
        XCTAssertFalse(app.thread(for: thread).contains(where: app.canReveal))
        XCTAssertNil(app.viewer.image)
        XCTAssertNil(app.viewer.replayID)
        let state = try await vault.inspect { state, _ in state }
        XCTAssertTrue(state.history.values.allSatisfy(\.isUnread))
        XCTAssertEqual(state.inbox.count, 3)
        failing.withLock { $0 = false }
        wall += 60
        await app.markSeen(inline)
        let item = try XCTUnwrap(app.thread(for: thread).first { $0.id == inline })
        XCTAssertTrue(app.canReveal(item))
        XCTAssertEqual(item.deadline, wall + 300)
        _ = try await app.viewer.open(temporary, now: wall)
        app.viewer.dismiss()
        XCTAssertEqual(app.viewer.replayID, temporary)
        app.setActive(false)
        XCTAssertThrowsError(try app.viewer.replay())
        XCTAssertFalse(app.canReveal(item))
    }

    func testBindingAGroupDropsStandaloneDirectReplayAndScopesDeletion() async throws {
        let vault = try await seed(bob)
        let direct = try await photo(vault, from: alice, retention: .replay, direct: true)
        let personal = try await photo(vault, from: alice, direct: true)
        let saved = try await photo(vault, from: alice)
        let viewer = Viewer(vault: vault, wall: { self.wall }, monotonic: { .now })
        _ = try await viewer.open(direct, now: wall)
        viewer.dismiss()
        XCTAssertEqual(viewer.replayID, direct)
        let group = thread
        let projection = try await vault.inspect { state, vault in
            VerifiedThread(for: group, state: state, vault: vault)
        }
        viewer.update(projection, deadline: nil)
        XCTAssertNil(viewer.replayID)
        XCTAssertThrowsError(try viewer.replay())
        let wrong: Void? = try? await viewer.deleteSaved(personal)
        XCTAssertNil(wrong)
        try await viewer.deleteSaved(saved)
        let remaining = try await vault.inspect { state, _ in state.inbox.map(\.id) }
        XCTAssertEqual(remaining, [personal])
        viewer.setActive(false)
    }

    func testRevocationBeforeFailedCommitAndAfterAuthorDeparture() async throws {
        let vault = try await seed(bob)
        let saved = try await photo(vault, from: casey)
        let id = alice.id, peer = casey.id
        let app = try await session(vault)
        _ = try await app.viewer.open(saved, now: wall)
        do {
            try await vault.transaction { state in
                state.groups[id]?.proofs = []
                state.attachmentIDs.insert(UUID()) // No staged file, so the snapshot can't commit.
            }
            XCTFail("Invalid snapshot committed")
        } catch CocoaError.fileReadNoSuchFile {}
        XCTAssertNil(app.viewer.image)
        await app.refresh()
        _ = try await app.viewer.open(saved, now: wall)
        let remaining = GroupAudience(id: id, revision: 2, members: [alice, bob], policy: short)
        try await vault.transaction { state in
            state.groups[id]?.reconcile(remaining)
            state.groups[id]?.previous = []
        }
        XCTAssertNil(app.viewer.image)
        await app.refresh()
        _ = try await app.viewer.open(saved, now: wall)
        try await vault.transaction { $0.suspend(peer) }
        XCTAssertNil(app.viewer.image)
        await app.refresh()
        XCTAssertTrue(app.thread(for: thread).isEmpty)
        XCTAssertEqual(app.inbox.blockedCopies(for: thread).map(\.id), [saved])
        XCTAssertNil(app.inbox.groupActivity[id])
    }

    func testRevocationWhileDecoding() async throws {
        let vault = try await seed(bob)
        let inline = try await photo(vault, from: casey)
        let replay = try await photo(vault, from: casey, retention: .replay)
        let own = try await photo(vault, from: bob)
        let app = try await session(vault)
        let suspendedViewer = app.viewer
        _ = try await suspendedViewer.open(replay, now: wall)
        let (decoded, started) = AsyncStream<Void>.makeStream()
        let (gate, resume) = AsyncStream<Void>.makeStream()
        let load = Task {
            defer { started.finish() }
            return try? await suspendedViewer.preview(inline, in: thread) { sealed in
                let image = try await PhotoCodec.preview(sealed)
                started.yield()
                for await _ in gate { break }
                return image
            }
        }
        var iterator = decoded.makeAsyncIterator()
        let decoding: Void? = await iterator.next()
        XCTAssertNotNil(decoding)
        let author = casey.id
        try await vault.transaction { $0.observe(Card(id: author, identityKey: Data([9]))) }
        XCTAssertNil(suspendedViewer.image)
        XCTAssertTrue(app.thread(for: thread).isEmpty)
        resume.finish()
        let late = await load.value
        XCTAssertNil(late)
        XCTAssertThrowsError(try suspendedViewer.replay())
        await app.refresh()
        XCTAssertEqual(app.thread(for: thread).map(\.id), [own])
        _ = try await suspendedViewer.preview(own, in: thread)
        XCTAssertEqual(app.inbox.blockedCopies(for: thread).map(\.id), [inline])
        XCTAssertTrue(app.inbox.blockedCopies.isEmpty)
        try await app.deleteItem(inline)
        let gone = try? await vault.read(inline)
        XCTAssertNil(gone)
        XCTAssertTrue(app.inbox.blockedCopies(for: thread).isEmpty)
    }

    func testArchiveAndRejoinPreserveOnlyPriorCopies() async throws {
        let vault = try await seed(bob)
        let inline = try await photo(vault, from: casey)
        let replay = try await photo(vault, from: casey, retention: .replay)
        let app = try await session(vault)
        _ = try await app.viewer.open(replay, now: wall)
        app.viewer.dismiss()
        XCTAssertEqual(app.viewer.replayID, replay)
        let id = alice.id
        try await vault.transaction { state in
            state.groups[id]?.archive()
            state.groups[id]?.previous = []
        }
        XCTAssertThrowsError(try app.viewer.replay())
        XCTAssertTrue(app.thread(for: thread).isEmpty)
        app.setActive(false)
        wall += 90_000
        let restarted = try Vault(namespace: namespaces[0])
        let archive = try await session(restarted)
        XCTAssertEqual(archive.thread(for: thread).map(\.id), [inline])
        await archive.markSeen(inline)
        let deadline = wall + 300
        _ = try await archive.viewer.open(inline, now: wall)
        let returned = GroupMember(card: bob.card, period: UUID(), startRevision: 3)
        let members = [alice, returned, casey], author = casey
        try await restarted.transaction { state in
            let roster = GroupAudience(id: id, revision: 3, members: members, policy: .initial)
            state.groups[id]?.reconcile(roster)
            let context = GroupMessageContext(groupID: id, revision: 3, messageID: UUID(), sender: author, owner: returned)
            state.recordGroup(.text("no new grant"), context: context, id: UUID(), issuedAt: 91_000_000, policy: .initial)
        }
        XCTAssertNil(archive.viewer.image)
        await archive.refresh()
        XCTAssertEqual(archive.thread(for: thread).map(\.id), [inline])
        XCTAssertEqual(archive.thread(for: thread).first?.deadline, deadline)
        XCTAssertEqual(archive.inbox.blockedCopies(for: thread).count, 1)
        _ = try await archive.viewer.preview(inline, in: thread)
        let current = try await restarted.inspect { state, _ in state }
        XCTAssertFalse(current.canMessage(casey.id, in: thread))
        XCTAssertThrowsError(try current.audience(for: id))
        wall = deadline
        await archive.refresh()
        XCTAssertTrue(archive.thread(for: thread).isEmpty)
        let expired = try? await restarted.read(inline)
        XCTAssertNil(expired)
    }

    func testReverifiedCopiesSurviveArchiveAndRestart() async throws {
        let vault = try await seed(bob)
        let saved = try await photo(vault, from: casey)
        let fromFriend = try await photo(vault, from: alice)
        let app = try await session(vault)
        await app.markSeen(saved)
        let deadline = wall + 300
        let peer = casey.id, id = alice.id
        let proof = GroupProof(groupID: id, sender: bob, recipient: casey)
        try await vault.transaction { state in
            state.suspend(peer)
            state.suspend(id)
        }
        try await vault.transaction { state in
            state.contacts[peer]?.changed = false
            state.groups[id]?.proofs.insert(proof)
            state.contacts[id]?.changed = false
            state.contacts[id]?.localVerified = true
        }
        await app.refresh()
        XCTAssertTrue(app.thread(for: thread).isEmpty)
        _ = try await vault.transaction { $0.groups[id]?.proofs.insert(proof.reversed) }
        await app.refresh()
        XCTAssertEqual(app.thread(for: thread).map(\.id), [saved])
        try await vault.transaction { $0.contacts[id]?.remoteVerified = true }
        await app.refresh()
        XCTAssertEqual(Set(app.thread(for: thread).map(\.id)), [saved, fromFriend])
        app.setActive(false)
        try await vault.transaction { state in
            state.groups[id]?.archive()
            state.groups[id]?.previous = []
        }
        wall += 75
        let archive = try await session(Vault(namespace: namespaces[0]))
        let items = archive.thread(for: thread)
        XCTAssertEqual(Set(items.map(\.id)), [saved, fromFriend])
        XCTAssertEqual(items.first(where: { $0.id == saved })?.deadline, deadline)
        XCTAssertTrue(try XCTUnwrap(items.first { $0.id == fromFriend }).isUnread)
        _ = try await archive.viewer.preview(saved, in: thread)
        _ = try await archive.viewer.preview(fromFriend, in: thread)
    }

    func testReverificationCannotPromoteSuspendedCopiesAcrossPeriods() async throws {
        for index in namespaces.indices {
            let vault = try await seed(bob, vault: Vault(namespace: namespaces[index]))
            let old = try await photo(vault, from: casey)
            // Vary only one component of the owner's or author's membership.
            let prior = index < 2 ? bob : casey
            let replacement = GroupMember(card: prior.card, period: index.isMultiple(of: 2) ? UUID() : prior.period,
                                          startRevision: index.isMultiple(of: 2) ? 1 : 3)
            let owner = index < 2 ? replacement : bob, sender = index < 2 ? casey : replacement
            let roster = GroupAudience(id: alice.id, revision: 3, members: [alice, owner, sender], policy: short)
            let proof = GroupProof(groupID: roster.id, sender: owner, recipient: sender)
            try await vault.transaction { state in
                state.suspend(sender.id)
                state.groups[roster.id]?.reconcile(roster)
            }
            try await vault.transaction { state in
                state.contacts[sender.id]?.changed = false
                state.groups[roster.id]?.proofs = [proof, proof.reversed]
            }
            let fresh = try await photo(vault, from: sender)
            let app = try await session(vault)
            XCTAssertEqual(app.thread(for: thread).map(\.id), [fresh])
            try await vault.transaction { $0.groups[roster.id]?.archive() }
            await app.refresh()
            XCTAssertEqual(app.thread(for: thread).map(\.id), [fresh])
            XCTAssertEqual(app.inbox.blockedCopies(for: thread).map(\.id), [old])
            app.setActive(false)
        }
    }

    func testSavedCopyDeletionAndDeliveryKeepSeparateReferences() async throws {
        let (a, b, c, _) = try await GroupMailbox().phones(namespaces)
        let id = try await a.service.create(title: "Trip", peers: [b.id, c.id])
        let roster = try await a.state().audience(for: id)
        let sealed = try image()
        let first = try await a.exchange.sendGroup(.photo(sealed, seconds: nil, retention: .saved), expected: roster)
        let second = try await a.exchange.sendGroup(.photo(try image(), seconds: nil, retention: .saved), expected: roster)
        let queued = try await a.state()
        let removed = try XCTUnwrap(queued.groupOutbox[first]?.assetID)
        let kept = try XCTUnwrap(queued.groupOutbox[second]?.assetID)
        let app = try await session(a.vault, in: .group(id))
        _ = try await app.viewer.preview(removed, in: .group(id))
        try await app.deleteItem(removed)
        let ready = try await a.vault.read(removed)
        XCTAssertEqual(ready, sealed.ciphertext)
        try await a.sync()
        let delivered = try await a.state()
        XCTAssertTrue(delivered.groupOutbox.isEmpty)
        XCTAssertEqual(delivered.attachmentIDs, [kept])
        let released = try? await a.vault.read(removed)
        XCTAssertNil(released)
        try await app.deleteItem(kept)
        let deleted = try? await a.vault.read(kept)
        XCTAssertNil(deleted)
    }
}

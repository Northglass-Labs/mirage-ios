import Foundation
import SignalKit
import XCTest
@testable import Mirage

// Real Signal sessions and vaults. Only the relay is replaced.
@MainActor
final class StoryExchangeTests: XCTestCase {
    private let namespaces = (0..<4).map { _ in UUID() }
    private let mail = VideoMailbox()
    private let clip = StoryMedia.video(quality: .hd30, durationMS: 2_345, hasAudio: true)
    private let bytes = Data(repeating: 7, count: 5_000)

    override func tearDown() async throws {
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: id.uuidString))
        }
    }

    private func phones() async throws -> (GroupPhone, GroupPhone, GroupPhone, GroupPhone) {
        func connected(_ phone: GroupPhone) throws -> GroupPhone {
            let relay = try Relay(base: phone.relay.base) { [mail] in try await mail.respond($0) }
            return GroupPhone(namespace: phone.namespace, card: phone.card, vault: phone.vault, relay: relay)
        }
        let (a, b, c, d) = try await mail.groups.phones(namespaces)
        return try (connected(a), connected(b), connected(c), connected(d))
    }

    private func drain(_ phone: GroupPhone, now: Date = Date()) async throws {
        for _ in 0..<12 {
            if try await !phone.exchange.sync(now: now) { return }
        }
        XCTFail("Retry loop failed to yield")
    }

    @discardableResult
    private func post(_ phone: GroupPhone, _ media: StoryMedia = .photo, _ bytes: Data? = nil, now: Date = Date()) async throws -> Story {
        let sealed = try VideoParts.seal(bytes ?? self.bytes, in: phone.vault.videoFiles.staging, id: UUID())
        return try await phone.exchange.postStory(sealed, content: StoryContent(media: media, preview: Data([1, 2, 3])), now: now)
    }

    /// A session for both directions. The mailbox gives one only to the first phone.
    private func greet(_ a: GroupPhone, _ others: GroupPhone...) async throws {
        for phone in others { _ = try await a.exchange.sendText("Hi", to: phone.id, expectedPolicy: .initial) }
        try await drain(a)
        for phone in others { try await drain(phone) }
    }

    private func files(_ phone: GroupPhone) throws -> [String] {
        let files = try phone.vault.videoFiles
        return try [files.committed, files.staging].flatMap { try FileManager.default.contentsOfDirectory(atPath: $0.path) }
    }

    private func content(_ story: Story, on phone: GroupPhone) throws -> Data {
        try VideoParts.read(story.sealed, in: phone.vault.videoFiles.committed, limit: 10_000_000)
    }

    func testPhotoReachesEveryFriendWithOneUploadAndNoChat() async throws {
        let (a, b, c, _) = try await phones()
        let posted = try await post(a)
        try await drain(a)
        let (uploads, commits) = await (mail.uploaded, mail.commits)
        XCTAssertEqual(uploads, [0])
        XCTAssertEqual(commits.count, 1)
        for phone in [b, c] {
            try await drain(phone)
            let state = try await phone.state()
            let story = try XCTUnwrap(state.stories.values.first)
            XCTAssertEqual(state.stories.count, 1)
            XCTAssertEqual(story.reference, posted.reference)
            XCTAssertEqual(story.content, posted.content)
            XCTAssertNil(story.recipients)
            XCTAssertNotNil(state.videoAssets[story.asset], "A photo loads by itself")
            XCTAssertEqual(try content(story, on: phone), bytes)
            XCTAssertTrue(state.history.isEmpty)
            XCTAssertTrue(state.videoInbox.isEmpty)
        }
        let mine = try await a.state()
        XCTAssertEqual(mine.stories[posted.asset]?.recipients?.values.filter { $0 == .sent }.count, 3)
        XCTAssertNotNil(mine.videoAssets[posted.asset], "The author can watch it too")
        XCTAssertTrue(mine.videoOutbox.isEmpty)
        XCTAssertTrue(mine.history.isEmpty)
        let acknowledged = await mail.acks
        XCTAssertEqual(acknowledged.count, 2)
    }

    func testVideoWaitsOnTheRelayUntilItIsOpened() async throws {
        let (a, b, _, _) = try await phones()
        let big = Data(repeating: 9, count: VideoManifest.clearPartSize + 10)
        let posted = try await post(a, clip, big)
        try await drain(a)
        try await drain(b)
        try await drain(b)
        var state = try await b.state()
        let story = try XCTUnwrap(state.stories.values.first)
        XCTAssertEqual(story.content.preview, posted.content.preview)
        XCTAssertNil(state.videoAssets[story.asset])
        var (reads, acks, fetches) = await (mail.reads, mail.acks, mail.fetches)
        XCTAssertTrue(reads.isEmpty && acks.isEmpty)
        XCTAssertEqual(fetches, 1)
        let parts = Parts()
        try await b.exchange.loadStory(story.reference) { parts.add($0) }
        XCTAssertEqual(parts.all, [0.5, 1])
        (reads, acks, fetches) = await (mail.reads, mail.acks, mail.fetches)
        XCTAssertEqual(reads, [0, 1])
        XCTAssertEqual(acks.count, 1)
        state = try await b.state()
        XCTAssertEqual(try content(XCTUnwrap(state.stories.values.first), on: b), big)
        try await b.exchange.loadStory(story.reference)
        let again = await mail.reads
        XCTAssertEqual(again, [0, 1], "It is here already")
    }

    func testInterruptedVideoGoesOnWithTheNextSync() async throws {
        let (a, b, _, _) = try await phones()
        try await post(a, clip, Data(repeating: 9, count: VideoManifest.clearPartSize + 10))
        try await drain(a)
        try await drain(b)
        let stored = try await b.state()
        let story = try XCTUnwrap(stored.stories.values.first)
        await mail.fail("delay")
        do {
            try await b.exchange.loadStory(story.reference)
            XCTFail("Expected a lost part")
        } catch URLError.timedOut {}
        try await drain(b, now: Date() + 60)
        let state = try await b.state()
        XCTAssertNotNil(state.videoAssets[story.asset])
    }

    func testDamagedPartsAreLoadedAgainForTheSameStory() async throws {
        let (a, b, _, _) = try await phones()
        let posted = try await post(a)
        try await drain(a)
        await mail.fail("corrupt")
        try? await b.sync()
        try await drain(b, now: Date() + 120)
        let state = try await b.state()
        let story = try XCTUnwrap(state.story(posted.reference))
        XCTAssertEqual(state.stories.count, 1)
        XCTAssertEqual(state.stories[story.asset], story)
        XCTAssertEqual(try content(story, on: b), bytes)
    }

    func testStoryTheRelayNoLongerHasDisappears() async throws {
        let (a, b, _, _) = try await phones()
        try await post(a, clip)
        try await drain(a)
        try await drain(b)
        let stored = try await b.state()
        let story = try XCTUnwrap(stored.stories.values.first)
        let packets = try await b.state().videoInbox.values.map(\.deliveryID)
        await mail.lose(packets[0])
        do {
            try await b.exchange.loadStory(story.reference)
            XCTFail("Expected it to be gone")
        } catch Viewer.Failure.unavailable {}
        try await drain(b)
        let state = try await b.state()
        XCTAssertTrue(state.stories.isEmpty && state.videoInbox.isEmpty && state.videoDownloads.isEmpty)
    }

    func testOnlyFriendsWithStoriesWhoAreNotLeftOutGetIt() async throws {
        let (a, b, c, d) = try await phones()
        await mail.withoutStories(b.id)
        try await a.vault.transaction { $0.storySettings.excluded = [c.id] }
        let posted = try await post(a)
        try await drain(a)
        let state = try await a.state()
        XCTAssertEqual(state.stories[posted.asset]?.recipients, [d.id: .sent])
        let reserved = await mail.reservation
        let reservation = try JSONSerialization.jsonObject(with: XCTUnwrap(reserved)) as? [String: Any]
        let audience = try XCTUnwrap(reservation?["story"] as? [String: Any])
        XCTAssertEqual((audience["entries"] as? [[String: String]])?.map { $0["recipient"] }, [d.id.relayID])
        XCTAssertEqual(state.contacts[b.id].flatMap(state.storyAccess), .needsUpdate)
        XCTAssertEqual(state.contacts[c.id].flatMap(state.storyAccess), .excluded)
        XCTAssertEqual(state.contacts[d.id].flatMap(state.storyAccess), .included)
        let sent = await mail.requests.map { String(decoding: $0, as: UTF8.self) }
        XCTAssertFalse(sent.contains { $0.contains("story") && $0.contains(c.id.relayID) })
    }

    func testNobodyWithStoriesEndsTheUploadButKeepsYourCopy() async throws {
        let (a, b, c, d) = try await phones()
        for phone in [b, c, d] { await mail.withoutStories(phone.id) }
        let posted = try await post(a)
        try await drain(a)
        let state = try await a.state()
        XCTAssertEqual(state.stories[posted.asset]?.recipients, [:])
        XCTAssertNotNil(state.videoAssets[posted.asset])
        XCTAssertTrue(state.videoOutbox.isEmpty)
        let reserves = await mail.reserves
        XCTAssertTrue(reserves.isEmpty)
    }

    func testAFriendLostDuringTheUploadIsLeftOutOfTheCommit() async throws {
        let (a, b, c, d) = try await phones()
        let posted = try await post(a, clip, Data(repeating: 9, count: VideoManifest.clearPartSize + 10))
        _ = try await a.exchange.sync(now: Date())
        var state = try await a.state()
        XCTAssertNotNil(state.videoOutbox[posted.asset]?.uploadID)
        try await a.vault.transaction { state in
            try state.removeFriend(b.card, now: 0)
            state.contacts[c.id]?.changed = true
        }
        try await drain(a)
        state = try await a.state()
        XCTAssertEqual(state.stories[posted.asset]?.recipients, [d.id: .sent])
        let commits = await mail.commits
        let commit = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(commits.last)) as? [String: Any])
        XCTAssertEqual((commit["deliveries"] as? [[String: Any]])?.map { $0["recipient"] as? String }, [d.id.relayID])
        try await drain(b)
        let lost = try await b.state()
        XCTAssertTrue(lost.stories.isEmpty)
    }

    func testLosingEveryFriendCancelsTheUpload() async throws {
        let (a, b, c, d) = try await phones()
        let posted = try await post(a, clip, Data(repeating: 9, count: VideoManifest.clearPartSize + 10))
        _ = try await a.exchange.sync(now: Date())
        try await a.vault.transaction { state in
            for phone in [b, c, d] { try state.removeFriend(phone.card, now: 0) }
        }
        try await drain(a)
        let (commits, cancelled) = await (mail.commits, mail.cancellations)
        XCTAssertTrue(commits.isEmpty)
        XCTAssertEqual(cancelled.count, 1)
        let state = try await a.state()
        XCTAssertNotNil(state.stories[posted.asset])
        XCTAssertTrue(state.videoOutbox.isEmpty)
    }

    func testLostRepliesNeverPostTwice() async throws {
        let (a, b, _, _) = try await phones()
        try await post(a)
        for (index, fault) in ["reserve", "part", "commit"].enumerated() {
            await mail.fail(fault)
            do {
                try await drain(a, now: Date() + Double(index * 120))
                XCTFail("Expected to lose \(fault)")
            } catch URLError.timedOut {}
        }
        try await drain(a, now: Date() + 600)
        let commits = await mail.commits
        XCTAssertEqual(Set(commits).count, 1, "Every commit is the same")
        try await drain(b)
        let state = try await b.state()
        XCTAssertEqual(state.stories.count, 1)
    }

    func testFullInboxGetsItLaterAndNobodyElseTwice() async throws {
        let (a, b, c, _) = try await phones()
        let start = Date()
        await mail.refuse(b.id, with: 429)
        let posted = try await post(a, now: start)
        try await drain(a, now: start)
        try await drain(c, now: start)
        var state = try await a.state()
        XCTAssertEqual(state.stories[posted.asset]?.recipients?[b.id], .queued)
        XCTAssertEqual(state.stories[posted.asset]?.recipients?[c.id], .sent)
        await mail.refuse(b.id, with: nil)
        try await drain(a, now: start + 60)
        var commits = await mail.commits
        XCTAssertEqual(commits.count, 1, "Nobody waits for it, so it isn't tried all the time")
        try await drain(a, now: start + 400)
        commits = await mail.commits
        XCTAssertEqual(commits.count, 2)
        try await drain(b, now: start + 400)
        try await drain(c, now: start + 400)
        let (left, right) = try await (b.state(), c.state())
        XCTAssertEqual(left.stories.count, 1)
        XCTAssertEqual(right.stories.count, 1)
        state = try await a.state()
        XCTAssertTrue(state.videoOutbox.isEmpty)
    }

    func testEverythingGoesAfterADay() async throws {
        let (a, b, _, _) = try await phones()
        try await post(a)
        try await post(a, clip)
        for phone in [a, b] { try await drain(phone) }
        for phone in [a, b] {
            let next = try await phone.vault.transaction { $0.sweepPhotos(at: Date()) }
            XCTAssertLessThanOrEqual(try XCTUnwrap(next).timeIntervalSinceNow, 86_400)
            _ = try await phone.vault.transaction { $0.sweepPhotos(at: Date() + 86_401) }
            let state = try await phone.state()
            XCTAssertTrue(state.stories.isEmpty && state.videoAssets.isEmpty && state.videoDownloads.isEmpty)
            XCTAssertEqual(try files(phone), [])
        }
    }

    func testRemovingAFriendRemovesEachOthersStoriesHere() async throws {
        let (a, b, _, _) = try await phones()
        try await greet(a, b)
        let (mine, _) = try await (post(a), post(b))
        try await post(b, clip)
        for _ in 0..<2 { for phone in [a, b] { try await drain(phone) } }
        var state = try await a.state()
        XCTAssertEqual(state.stories.values.filter { $0.author == b.id }.count, 2)
        XCTAssertEqual(state.stories[mine.asset]?.recipients?[b.id], .sent)
        try await a.vault.transaction { try $0.removeFriend(b.card, now: 0) }
        state = try await a.state()
        XCTAssertEqual(Array(state.stories.keys), [mine.asset])
        XCTAssertNil(state.stories[mine.asset]?.recipients?[b.id])
        XCTAssertEqual(try files(a), [mine.asset.uuidString])
        // The relay's copies are finished with, and nothing comes back.
        try await drain(a)
        state = try await a.state()
        XCTAssertEqual(state.stories.count, 1)
        let left = await mail.waiting(for: a.id)
        XCTAssertEqual(left, 0)
    }

    func testANewAccountStartsWithoutStories() async throws {
        let (a, b, _, _) = try await phones()
        try await greet(a, b)
        try await post(b)
        try await drain(b)
        try await drain(a)
        try await post(a)
        try await a.vault.transaction { state in
            let old = try XCTUnwrap(state.account)
            state.account = Account(card: Card(id: UUID(), identityKey: old.card.identityKey), credential: Data([2]), pending: [])
        }
        let state = try await a.state()
        XCTAssertTrue(state.stories.isEmpty && state.videoAssets.isEmpty && state.videoOutbox.isEmpty)
        XCTAssertEqual(try files(a), [])
    }

    func testAnUnopenedStoryDoesNotHoldBackAReaction() async throws {
        let (a, b, _, _) = try await phones()
        try await greet(a, b)
        try await post(b, clip)
        try await drain(b)
        try await drain(a)
        let state = try await a.state()
        XCTAssertEqual(state.videoInbox.count, 1)
        // One for something this phone never had.
        let reference = ItemReference(author: b.id, message: UUID())
        let event = ChatEvent(deliveryID: UUID(), issuedAt: 0, expiresAt: Int64(Date().timeIntervalSince1970 * 1000) + 60_000,
                              sender: b.id, recipient: a.id, groupID: nil, kind: .reaction(reference, Reaction(emoji: "❤️", revision: 1)))
        try await a.vault.transaction { state in
            let generation = try XCTUnwrap(state.contacts[b.id]?.suspensionGeneration)
            state.heldEvents = ["x": HeldEvent(event: event, generation: generation)]
        }
        try await drain(a)
        let after = try await a.state()
        XCTAssertEqual(after.heldEvents?.count ?? 0, 0)
    }
}

// What friends do with a story, and taking it back.
extension StoryExchangeTests {
    private var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    /// Posts it and brings it to these friends.
    private func shared(_ a: GroupPhone, with friends: [GroupPhone], _ media: StoryMedia = .photo) async throws -> Story {
        let story = try await post(a, media)
        try await drain(a)
        for phone in friends { try await drain(phone) }
        return story
    }

    func testViewAndHeartArriveTogetherAndOnlyOnce() async throws {
        let (a, b, _, _) = try await phones()
        let first = try await shared(a, with: [b]), second = try await shared(a, with: [b])
        let time = now
        try await b.vault.transaction { state in
            state.noteStorySeen(first.reference, now: time)
            state.noteStorySeen(first.reference, now: time + 5_000)
            state.noteStorySeen(second.reference, now: time + 6_000)
            XCTAssertTrue(state.setStoryHeart(true, on: first.reference, now: time + 7_000))
            XCTAssertEqual(state.pendingEvents?.count, 1)
        }
        try await drain(b)
        let sent = await mail.waiting(for: a.id)
        XCTAssertEqual(sent, 1, "One delivery for all of it")
        try await drain(a)
        var state = try await a.state()
        XCTAssertEqual(state.stories[first.asset]?.responses?[b.id],
                       StoryResponse(message: first.message, watchedAt: time, hearted: true, revision: 2))
        XCTAssertEqual(state.stories[second.asset]?.responses?[b.id]?.hearted, false)
        XCTAssertEqual(state.viewers(of: try XCTUnwrap(state.stories[first.asset])).map(\.hearted), [true])
        // Taking the heart back keeps the view.
        try await b.vault.transaction { _ = $0.setStoryHeart(false, on: first.reference, now: time + 9_000) }
        try await drain(b)
        try await drain(a)
        state = try await a.state()
        XCTAssertEqual(state.stories[first.asset]?.responses?[b.id]?.watchedAt, time)
        XCTAssertEqual(state.stories[first.asset]?.responses?[b.id]?.hearted, false)
        XCTAssertTrue(state.history.isEmpty)
    }

    func testAnOlderAnswerChangesNothing() async throws {
        let (a, b, _, d) = try await phones()
        try await a.vault.transaction { $0.storySettings.excluded = [d.id] }
        let story = try await shared(a, with: [b])
        let time = now
        try await a.vault.transaction { state in
            func answer(_ revision: UInt64, _ hearted: Bool, from peer: UUID, at watched: Int64? = nil) {
                state.acceptStoryResponses([StoryResponse(message: story.message, watchedAt: watched, hearted: hearted,
                                                          revision: revision)], from: peer, now: time)
            }
            answer(3, true, from: b.id, at: time + 900_000_000)
            answer(2, false, from: b.id)
            answer(3, false, from: b.id)
            XCTAssertEqual(state.stories[story.asset]?.responses?[b.id]?.hearted, true)
            XCTAssertEqual(state.stories[story.asset]?.responses?[b.id]?.watchedAt, max(time, story.issuedAt), "Their clock is wrong")
            // Neither someone who was left out nor a stranger can answer.
            answer(1, true, from: d.id)
            answer(1, true, from: UUID())
            XCTAssertEqual(state.stories[story.asset]?.responses?.count, 1)
        }
    }

    func testHiddenViewsSendOnlyAHeart() async throws {
        let (a, b, _, _) = try await phones()
        let story = try await shared(a, with: [b])
        let time = now
        try await b.vault.transaction { state in
            state.storySettings.hidesViews = true
            state.noteStorySeen(story.reference, now: time)
            XCTAssertNil(state.pendingEvents?.values.first)
            XCTAssertNotNil(state.story(story.reference)?.seenAt, "It isn't new any more")
            _ = state.setStoryHeart(true, on: story.reference, now: time)
        }
        try await drain(b)
        try await drain(a)
        let state = try await a.state()
        let mine = try XCTUnwrap(state.stories[story.asset])
        XCTAssertEqual(mine.responses?[b.id], StoryResponse(message: story.message, watchedAt: nil, hearted: true, revision: 1))
        XCTAssertEqual(state.viewers(of: mine), [Story.Viewer(peer: b.id, watched: nil, hearted: true)])
        // Whoever hides their views doesn't see others' either.
        try await a.vault.transaction { state in
            state.acceptStoryResponses([StoryResponse(message: story.message, watchedAt: time, revision: 5)], from: b.id, now: time)
            XCTAssertEqual(state.viewers(of: state.stories[story.asset]!).count, 1)
            state.storySettings.hidesViews = true
            XCTAssertTrue(state.viewers(of: state.stories[story.asset]!).isEmpty)
        }
    }

    func testDeletingTakesItBackFromEveryone() async throws {
        let (a, b, c, _) = try await phones()
        let photo = try await shared(a, with: [b])
        let video = try await shared(a, with: [b], clip)
        let time = now
        try await a.vault.transaction { state in
            state.deleteStory(photo.reference, now: time)
            state.deleteStory(video.reference, now: time)
            XCTAssertEqual(state.pendingEvents?.count, 3, "One for each friend")
        }
        var state = try await a.state()
        XCTAssertTrue(state.stories.isEmpty && state.videoAssets.isEmpty)
        XCTAssertEqual(try files(a), [])
        try await drain(a)
        for phone in [b, c] {
            // The second one meets the stories and their deletion at once.
            try await drain(phone)
            try await drain(phone)
            state = try await phone.state()
            XCTAssertTrue(state.stories.isEmpty && state.videoAssets.isEmpty && state.videoInbox.isEmpty)
            XCTAssertEqual(try files(phone), [])
        }
        let left = await mail.waiting(for: b.id, c.id)
        XCTAssertEqual(left, 0, "The relay's copies are finished with")
    }

    func testACopyAfterItsDeletionNeverAppears() async throws {
        let (a, b, _, _) = try await phones()
        let story = try await post(a)
        try await drain(a)
        let time = now
        try await b.vault.transaction { $0.acceptStoryDeletion([story.message], from: a.id, now: time) }
        try await drain(b)
        let state = try await b.state()
        XCTAssertTrue(state.stories.isEmpty && state.videoInbox.isEmpty && state.videoDownloads.isEmpty)
        // Someone else can't delete it.
        let other = try await shared(a, with: [b])
        try await b.vault.transaction { state in
            state.acceptStoryDeletion([other.message], from: UUID(), now: time)
            XCTAssertNotNil(state.story(other.reference))
        }
    }

    func testDeletingBeforeTheUploadTellsNobody() async throws {
        let (a, _, _, _) = try await phones()
        let story = try await post(a)
        let time = now
        try await a.vault.transaction { $0.deleteStory(story.reference, now: time) }
        try await drain(a)
        let state = try await a.state()
        XCTAssertTrue(state.stories.isEmpty && state.videoOutbox.isEmpty && (state.pendingEvents ?? [:]).isEmpty)
        let reserves = await mail.reserves
        XCTAssertTrue(reserves.isEmpty)
    }

    func testAReplyIsAMessageThatKnowsItsStory() async throws {
        let (a, b, _, _) = try await phones()
        let story = try await shared(a, with: [b])
        _ = try await b.exchange.sendText("Save me a pancake", to: a.id, reply: story.reference, story: true, expectedPolicy: .initial)
        try await drain(b)
        try await drain(a)
        for phone in [a, b] {
            let state = try await phone.state()
            let item = try XCTUnwrap(state.history.values.first)
            XCTAssertEqual(item.content, .text("Save me a pancake"))
            XCTAssertEqual(item.reply, story.reference)
            XCTAssertEqual(item.answersStory, true)
        }
    }
}

/// Collects what a @Sendable closure hears.
private final class Parts: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []
    var all: [Double] { lock.withLock { values } }
    func add(_ value: Double) { lock.withLock { values.append(value) } }
}

// Who still gets it, and what goes first.
extension StoryExchangeTests {
    private func recipients(_ commit: Data?) throws -> [String] {
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(commit)) as? [String: Any]
        return try XCTUnwrap(body?["deliveries"] as? [[String: Any]]).compactMap { $0["recipient"] as? String }
    }

    private func film(_ phone: GroupPhone, to peer: UUID) async throws -> UUID {
        let sealed = try VideoParts.seal(Data(repeating: 9, count: VideoManifest.clearPartSize + 10),
                                         in: phone.vault.videoFiles.staging, id: UUID())
        return try await phone.exchange.sendVideo(
            sealed, draft: VideoMetadata(quality: .hd30, durationMS: 2_345, hasAudio: true), to: .direct(peer),
            playback: .once, retention: .once, expectedPolicy: .initial, audience: nil)
    }

    func testAFriendRemovedAfterTheCommitGetsNoRepeat() async throws {
        let (a, b, c, d) = try await phones()
        let start = Date()
        for phone in [b, c, d] { await mail.refuse(phone.id, with: 429) }
        let posted = try await post(a, now: start)
        try await drain(a, now: start)
        try await a.vault.transaction { state in
            try state.removeFriend(b.card, now: 0)
            state.contacts[c.id]?.changed = true
        }
        for phone in [b, c, d] { await mail.refuse(phone.id, with: nil) }
        try await drain(a, now: start + 400)
        let commits = await mail.commits
        XCTAssertEqual(commits.count, 2)
        XCTAssertEqual(Set(try recipients(commits.first)), Set([b, c, d].map(\.id.relayID)))
        XCTAssertEqual(try recipients(commits.last), [d.id.relayID])
        let state = try await a.state()
        XCTAssertEqual(state.stories[posted.asset]?.recipients, [c.id: .failed, d.id: .sent])
        XCTAssertTrue(state.videoOutbox.isEmpty)
        for phone in [b, c] {
            let waiting = await mail.waiting(for: phone.id)
            XCTAssertEqual(waiting, 0)
        }
    }

    func testAFriendRemovedAfterALostCommitGetsNoRepeat() async throws {
        let (a, b, c, d) = try await phones()
        let start = Date()
        await mail.fail("lostCommit")
        try await post(a, now: start)
        do {
            try await drain(a, now: start)
            XCTFail("Expected to lose the commit")
        } catch URLError.timedOut {}
        try await a.vault.transaction { try $0.removeFriend(b.card, now: 0) }
        try await drain(a, now: start + 120)
        let commits = await mail.commits
        XCTAssertEqual(commits.count, 2)
        XCTAssertEqual(Set(try recipients(commits.last)), Set([c, d].map(\.id.relayID)))
    }

    func testLeavingSomeoneOutCountsForAStoryThatStillWaits() async throws {
        let (a, b, c, d) = try await phones()
        await mail.withoutStories(b.id)
        let first = try await post(a)
        // Someone whose Mirage is too old or whose number changed can be left out as well.
        try await a.vault.transaction { state in
            state.contacts[c.id]?.changed = true
            state.storySettings.excluded = [b.id, c.id]
            XCTAssertEqual(state.contacts[b.id].flatMap(state.storyAccess), .excluded)
            XCTAssertEqual(state.contacts[c.id].flatMap(state.storyAccess), .excluded)
            state.contacts[c.id]?.changed = false
        }
        await mail.withStories(b.id)
        try await drain(a)
        var state = try await a.state()
        XCTAssertEqual(state.stories[first.asset]?.recipients, [d.id: .sent])
        // It is uploading already.
        try await a.vault.transaction { $0.storySettings.excluded = [] }
        let second = try await post(a, clip, Data(repeating: 9, count: VideoManifest.clearPartSize + 10))
        _ = try await a.exchange.sync(now: Date())
        try await a.vault.transaction { $0.storySettings.excluded = [d.id] }
        try await drain(a)
        state = try await a.state()
        XCTAssertEqual(state.stories[second.asset]?.recipients, [b.id: .sent, c.id: .sent])
    }

    func testVideosForChatsGoBeforeStories() async throws {
        let (a, b, _, _) = try await phones()
        try await greet(a, b)
        try await post(a)
        try await post(a)
        _ = try await film(a, to: b.id)
        try await drain(a)
        let reserved = await mail.reserves.map { String(decoding: $0, as: UTF8.self) }
        XCTAssertEqual(reserved.map { $0.contains("\"story\"") }, [false, true, true])

        _ = try await film(b, to: a.id)
        var steps = 0
        while try await b.exchange.sync(now: Date()) {
            steps += 1
            XCTAssertLessThan(steps, 12)
            let state = try await b.state()
            guard state.stories.keys.contains(where: { state.videoAssets[$0] != nil }) else { continue }
            XCTAssertTrue(state.videoOutbox.isEmpty, "Their own video waits for a story")
            XCTAssertFalse(state.videoInbox.values.contains { $0.descriptor != nil }, "A video for them waits for a story")
        }
        let state = try await b.state()
        XCTAssertEqual(state.stories.count, 2)
        XCTAssertTrue(state.stories.keys.allSatisfy { state.videoAssets[$0] != nil })
        XCTAssertTrue(state.videoOutbox.isEmpty && state.videoInbox.isEmpty)
    }

    func testALostAcknowledgementDoesNotHideWhatIsHere() async throws {
        let (a, b, _, _) = try await phones()
        let story = try await shared(a, with: [b], clip)
        await mail.fail("ack")
        try await b.exchange.loadStory(story.reference)
        let state = try await b.state()
        XCTAssertNotNil(state.story(story.reference).flatMap { state.videoAssets[$0.asset] })
        try await drain(b)
        let waiting = await mail.waiting(for: b.id)
        XCTAssertEqual(waiting, 0)
    }

    func testHidingViewsHoldsBackThoseThatStillWait() async throws {
        let (a, b, _, _) = try await phones()
        let seen = try await shared(a, with: [b]), liked = try await shared(a, with: [b])
        let time = now
        try await b.vault.transaction { state in
            state.noteStorySeen(seen.reference, now: time)
            state.noteStorySeen(liked.reference, now: time)
            _ = state.setStoryHeart(true, on: liked.reference, now: time)
            state.changeStorySettings { $0.hidesViews = true }
        }
        try await drain(b)
        try await drain(a)
        let state = try await a.state()
        XCTAssertNil(state.stories[seen.asset]?.responses?[b.id])
        XCTAssertEqual(state.stories[liked.asset]?.responses?[b.id],
                       StoryResponse(message: liked.message, watchedAt: nil, hearted: true, revision: 3))
        // Alone, a view that was hidden in time leaves nothing to send.
        let third = try await shared(a, with: [b])
        try await b.vault.transaction { state in
            state.changeStorySettings { $0.hidesViews = false }
            state.noteStorySeen(third.reference, now: time)
            state.changeStorySettings { $0.hidesViews = true }
            XCTAssertEqual(state.pendingEvents?.count ?? 0, 0)
            XCTAssertNil(state.story(third.reference)?.response)
        }
    }
}

import Foundation
import XCTest
@testable import Mirage

@MainActor
final class StoryPlayerTests: XCTestCase {
    private let namespace = UUID()
    private var time = Date()

    override func tearDown() async throws {
        DeviceKey(account: namespace.uuidString).rollbackCreation()
        try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: namespace.uuidString))
    }

    private struct Fixture {
        let vault: Vault
        let player: StoryPlayer
        let me: UUID
        let friend: Card
        var stories: [ItemReference]
    }

    /// `seen` tells how many of the friend's stories were watched before.
    private func fixture(photos: Int = 3, seen: Int = 0, mine: Bool = false, hours: Double = 24,
                         media: StoryMedia = .photo) async throws -> Fixture {
        let vault = try Vault(namespace: namespace), me = UUID()
        let friend = Card(id: UUID(), identityKey: Data(repeating: 1, count: 33))
        let start = Int64(time.timeIntervalSince1970 * 1000)
        try await vault.transaction { state in
            state.account = Account(card: Card(id: me, identityKey: Data(repeating: 2, count: 33)), credential: Data([1]), pending: [])
            state.contacts[friend.id] = Contact(card: friend, isFriend: true, localVerified: true, remoteVerified: true)
        }
        let jpeg = try PhotoCodec.copy(PhotoCodec.seal(StoryTests.picture(90, 160)))
        var references: [ItemReference] = []
        for index in 0..<photos {
            let sealed = try VideoParts.seal(jpeg, in: vault.videoFiles.staging, id: UUID())
            var story = Story(asset: sealed.assetID, author: mine ? me : friend.id, message: UUID(), issuedAt: start + Int64(index),
                              expiresAt: start + Int64(hours * 3_600_000), manifest: sealed.manifest, key: sealed.key,
                              content: StoryContent(media: media, preview: jpeg), recipients: mine ? [friend.id: .sent] : nil)
            if index < seen { story.seenAt = start }
            references.append(story.reference)
            try await vault.transaction(publishingVideo: sealed) { [story] in $0.stories[story.asset] = story }
        }
        let relay = try Relay(base: URL(string: "https://test.invalid")!) { _ in throw URLError(.notConnectedToInternet) }
        let player = StoryPlayer(exchange: Exchange(vault: vault, relay: relay), vault: vault) { [weak self] in self?.time ?? Date() }
        return Fixture(vault: vault, player: player, me: me, friend: friend, stories: references)
    }

    private func shelf(_ f: Fixture) async throws -> StoryShelf {
        let now = time
        return try await f.vault.inspect { state, _ in StoryShelf(state, now: now) }
    }

    private func open(_ f: Fixture) async throws {
        let shelf = try await shelf(f)
        f.player.open(try XCTUnwrap(shelf.friends.first))
    }

    private func wait(_ what: String, until condition: () async throws -> Bool) async throws {
        for _ in 0..<200 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Never \(what)")
    }

    /// The screen shows each picture as it comes.
    private func show(_ f: Fixture, _ index: Int) async throws {
        try await wait("loaded \(index)") { f.player.index == index && f.player.image != nil }
        f.player.didDisplay()
    }

    private func seen(_ f: Fixture) async throws -> [Bool] {
        try await f.vault.inspect { state, _ in f.stories.map { state.story($0)?.seenAt != nil } }
    }

    func testStartsAtTheFirstUnseenAndClosesAfterTheLast() async throws {
        let f = try await fixture(seen: 1)
        f.player.photoTime = .milliseconds(60)
        try await open(f)
        XCTAssertEqual(f.player.index, 1)
        XCTAssertEqual(f.player.progress(), 0, "Nothing is visible yet")
        try await show(f, 1)
        try await show(f, 2)
        XCTAssertTrue(f.player.isOpen)
        try await wait("closed") { !f.player.isOpen }
        XCTAssertNotNil(f.player.image, "The picture stays while the screen closes")
        f.player.clear()
        XCTAssertNil(f.player.image)
        XCTAssertNil(f.player.reel)
        try await wait("noted") { try await self.seen(f) == [true, true, true] }
        let next = try await shelf(f)
        XCTAssertFalse(next.hasNew)
        XCTAssertEqual(next.friends.first?.start, 0, "Next time it starts from the beginning")
    }

    func testOnlyAVisibleStoryCountsAsSeen() async throws {
        let f = try await fixture()
        let heard = expectation(description: "Told the session")
        f.player.noted = { heard.fulfill() }
        try await open(f)
        try await wait("loaded") { f.player.image != nil }
        try await Task.sleep(for: .milliseconds(50))
        var state = try await seen(f)
        XCTAssertEqual(state, [false, false, false])
        f.player.didDisplay()
        await fulfillment(of: [heard], timeout: 2)
        state = try await seen(f)
        XCTAssertEqual(state, [true, false, false])
    }

    func testLeftRightAndTheEnds() async throws {
        let f = try await fixture(photos: 2)
        try await open(f)
        try await show(f, 0)
        f.player.back()
        XCTAssertEqual(f.player.index, 0)
        XCTAssertFalse(f.player.visible, "The first one starts again")
        f.player.forward()
        try await show(f, 1)
        f.player.back()
        try await show(f, 0)
        f.player.forward()
        f.player.forward()
        XCTAssertFalse(f.player.isOpen)
    }

    func testHoldingAndTypingStopTheTime() async throws {
        let f = try await fixture(photos: 1)
        f.player.photoTime = .milliseconds(150)
        try await open(f)
        try await show(f, 0)
        f.player.pause(.finger)
        f.player.pause(.typing)
        let progress = f.player.progress()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(f.player.isOpen)
        XCTAssertEqual(f.player.progress(), progress)
        f.player.resume(.finger)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(f.player.isOpen, "Still typing")
        f.player.resume(.typing)
        try await wait("closed") { !f.player.isOpen }
    }

    /// Nothing else runs on the main actor meanwhile. A sleep of the player's that ends now is over, but what
    /// follows it has to wait, as when the finger comes down in that very moment.
    private func block(for seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }

    func testATimeThatRanOutAsTheFingerCameDownDoesNothing() async throws {
        let f = try await fixture()
        f.player.photoTime = .milliseconds(500)
        try await open(f)
        try await show(f, 0)
        try await Task.sleep(for: .milliseconds(20))
        block(for: 0.9)
        f.player.pause(.finger)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(f.player.index, 0, "It is held")
        XCTAssertTrue(f.player.visible)
    }

    func testATimeThatRanOutAsSomeoneWentOnSkipsNothing() async throws {
        let f = try await fixture()
        f.player.photoTime = .milliseconds(500)
        try await open(f)
        try await show(f, 0)
        try await Task.sleep(for: .milliseconds(20))
        block(for: 0.9)
        f.player.forward()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(f.player.index, 1)
    }

    func testTheEndOfOneStorysDayLeavesTheNextOneOpen() async throws {
        let f = try await fixture(photos: 2), posted = time
        time = posted + 86_400 - 0.5
        let shelf = try await shelf(f)
        try f.player.open(XCTUnwrap(shelf.friends.first))
        try await Task.sleep(for: .milliseconds(20))
        block(for: 0.9)
        time = posted
        f.player.forward()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(f.player.isOpen)
        XCTAssertEqual(f.player.index, 1)
    }

    func testRemovalClosesAtOnce() async throws {
        let f = try await fixture()
        try await open(f)
        try await show(f, 0)
        try await f.vault.transaction { try $0.removeFriend(f.friend, now: 0) }
        try await wait("closed") { !f.player.isOpen }
        XCTAssertNil(f.player.image)
    }

    func testAChangedSafetyNumberClosesAtOnce() async throws {
        let f = try await fixture()
        try await open(f)
        try await show(f, 0)
        try await f.vault.transaction { $0.suspend(f.friend.id) }
        try await wait("closed") { f.player.image == nil }
        let after = try await shelf(f)
        XCTAssertTrue(after.friends.isEmpty)
    }

    func testDeletionClosesItAndOthersMoveUp() async throws {
        let f = try await fixture()
        try await open(f)
        f.player.forward()
        try await show(f, 1)
        let now = Int64(time.timeIntervalSince1970 * 1000)
        try await f.vault.transaction { $0.acceptStoryDeletion([f.stories[0].message], from: f.friend.id, now: now) }
        f.player.update(try await shelf(f))
        XCTAssertEqual(f.player.index, 0)
        XCTAssertEqual(f.player.item?.id, f.stories[1])
        XCTAssertNotNil(f.player.image)
        try await f.vault.transaction { $0.acceptStoryDeletion([f.stories[1].message], from: f.friend.id, now: now) }
        f.player.update(try await shelf(f))
        XCTAssertFalse(f.player.isOpen)
        XCTAssertNil(f.player.image)
    }

    func testItEndsWithItsDay() async throws {
        let f = try await fixture(photos: 1, hours: 0.5 / 3_600)
        try await open(f)
        try await show(f, 0)
        try await wait("closed") { !f.player.isOpen }
        XCTAssertNil(f.player.image)
        time += 1
        let after = try await shelf(f)
        XCTAssertTrue(after.friends.isEmpty)
    }

    func testWhatCannotLoadSaysSoAndCanBeTriedAgain() async throws {
        let f = try await fixture(photos: 2)
        let shelf = try await shelf(f)
        let reel = try XCTUnwrap(shelf.friends.first)
        let root = try f.vault.videoFiles.committed
        let asset = try await f.vault.inspect { state, _ in state.story(f.stories[0])!.asset }
        let part = root.appending(path: "\(asset.uuidString)/0.part"), aside = root.appending(path: "aside")
        try FileManager.default.moveItem(at: part, to: aside)
        f.player.open(reel)
        try await wait("failed") { f.player.failed }
        XCTAssertFalse(f.player.visible)
        try FileManager.default.moveItem(at: aside, to: part)
        f.player.retry()
        try await show(f, 0)
        XCTAssertFalse(f.player.failed)
    }

    /// The time for its first frame can run out while the screen closes.
    func testAVideoClosedBeforeItsFirstFrameHasNotFailed() async throws {
        let f = try await fixture(photos: 1, media: .video(quality: .hd30, durationMS: 2_000, hasAudio: true))
        f.player.frameTimeout = .milliseconds(200)
        try await open(f)
        try await wait("loaded") { f.player.video != nil }
        f.player.close()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(f.player.failed)
    }

    func testYourOwnStoryPlaysWithoutAView() async throws {
        let f = try await fixture(photos: 2, mine: true)
        f.player.noted = { XCTFail("Nobody viewed it") }
        let shelf = try await shelf(f)
        XCTAssertTrue(shelf.friends.isEmpty)
        XCTAssertFalse(shelf.hasNew)
        try f.player.open(XCTUnwrap(shelf.mine))
        try await show(f, 0)
        try await Task.sleep(for: .milliseconds(50))
        let pending = try await f.vault.inspect { state, _ in state.pendingEvents?.count ?? 0 }
        XCTAssertEqual(pending, 0)
    }

    // MARK: The order on the page

    func testNewStoriesComeFirstThenTheLatest() async throws {
        let now = time, base = Int64(now.timeIntervalSince1970 * 1000)
        let ids = (0..<4).map { _ in UUID() }
        var state = LocalState()
        let me = Card(id: UUID(), identityKey: Data(repeating: 2, count: 33))
        state.account = Account(card: me, credential: Data([1]), pending: [])
        try StoryTests.befriend(ids, in: &state)
        let people = try ids.map { try XCTUnwrap(state.contacts[$0]).card }
        func add(_ author: UUID, minutes: Int64, seen: Bool = false) -> UUID {
            var story = Story(asset: UUID(), author: author, message: UUID(), issuedAt: base - minutes * 60_000,
                              expiresAt: base - minutes * 60_000 + 86_400_000,
                              manifest: VideoManifest(attachmentID: UUID(), parts: []), key: Data(),
                              content: StoryContent(media: .photo, preview: Data([1])), recipients: author == me.id ? [people[0].id: .failed] : nil)
            if seen { story.seenAt = base }
            state.stories[story.asset] = story
            return story.asset
        }
        _ = add(people[0].id, minutes: 1, seen: true)
        _ = add(people[1].id, minutes: 60)
        _ = add(people[2].id, minutes: 90, seen: true)
        let unseen = add(people[2].id, minutes: 5)
        _ = add(people[2].id, minutes: 3)
        _ = add(people[3].id, minutes: 24 * 60)
        let own = add(me.id, minutes: 2)
        state.storyPeers = [people[0].id, people[1].id, people[2].id]
        state.storySettings.excluded = [people[1].id]

        var shelf = StoryShelf(state, now: now)
        XCTAssertEqual(shelf.friends.map(\.author), [people[2].id, people[1].id, people[0].id], "The fourth has ended")
        XCTAssertEqual(shelf.friends[0].unseen, 2)
        XCTAssertEqual(shelf.friends[0].cover.id, state.stories[unseen]?.reference)
        XCTAssertTrue(shelf.hasNew)
        XCTAssertNotNil(shelf.news(from: people[1].id))
        XCTAssertNil(shelf.news(from: people[0].id), "All seen")
        XCTAssertEqual(shelf.audience, 1 + 1)
        XCTAssertEqual(shelf.excluded, 1)
        XCTAssertEqual(shelf.readers.first { $0.id == people[3].id }?.access, .needsUpdate)
        XCTAssertEqual(shelf.mine?.latest.delivery, .failed)
        XCTAssertEqual([shelf.views, shelf.hearts], [0, 0])

        state.stories[own]?.recipients = [people[0].id: .sent, people[2].id: .queued]
        state.stories[own]?.responses = [people[0].id: StoryResponse(message: UUID(), watchedAt: base, hearted: true, revision: 1),
                                         people[2].id: StoryResponse(message: UUID(), watchedAt: base, revision: 1)]
        state.storySettings.hidesInChats = true
        shelf = StoryShelf(state, now: now)
        XCTAssertEqual(shelf.mine?.latest.delivery, .sent)
        XCTAssertEqual([shelf.views, shelf.hearts], [2, 1])
        XCTAssertNil(shelf.news(from: people[1].id), "Turned off for Chats")
        state.storySettings.hidesViews = true
        shelf = StoryShelf(state, now: now)
        XCTAssertEqual([shelf.views, shelf.hearts], [0, 1])
    }
}

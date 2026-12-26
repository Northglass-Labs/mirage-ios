import SwiftUI
import XCTest
@testable import Mirage

/// Posting and watching as the screens do it, with friends from the demo.
@MainActor
final class StorySessionTests: XCTestCase {
    private let namespace = UUID()

    override func tearDown() async throws {
        DeviceKey(account: namespace.uuidString).rollbackCreation()
        try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: namespace.uuidString))
    }

    private func session(_ scenario: SyntheticScenario = .storiesFirst) async throws -> Session {
        let session = try await scenario.session(namespace: namespace)
        session.active = true
        await session.refresh()
        return session
    }

    private func wait(_ what: String, until condition: () async -> Bool) async throws {
        for _ in 0..<600 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Never \(what)")
    }

    private func film(in session: Session) async throws {
        session.page = .camera
        let clip = try await SyntheticScenario.movie(session.pairing.vault.videoFiles, quality: .hd60, audio: true)
        session.finishCapture(clip, generation: session.camera.generation)
        XCTAssertNotNil(session.videoReview)
    }

    func testAPhotoGoesToMyStory() async throws {
        let session = try await session()
        XCTAssertNil(session.shelf.mine)
        XCTAssertEqual(session.shelf.audience, 5)
        session.addToStory()
        XCTAssertEqual(session.page, .camera)
        XCTAssertTrue(session.postsStory)
        session.draft = try await Draft.prepare(SyntheticScenario.jpeg(), framing: CGSize(width: 390, height: 844))
        session.captionDraft.type("Lake day")
        session.captionDraft.finish()
        await session.postStory()
        XCTAssertNil(session.review)
        XCTAssertEqual(session.page, .stories)
        XCTAssertFalse(session.postsStory, "The next picture is an ordinary one again")
        XCTAssertNil(session.alert)
        try await wait("showed the story") { session.shelf.mine != nil }
        let item = try XCTUnwrap(session.shelf.mine?.items.first)
        XCTAssertTrue(item.isPhoto)
        XCTAssertNoThrow(try PhotoCodec.preview(from: item.preview))
        let story = try await session.pairing.vault.inspect { state, _ in state.story(item.id) }
        XCTAssertNil(story?.content.caption, "It is part of the picture")
        let history = try await session.pairing.vault.inspect { state, _ in state.history.values.count { $0.outgoing && $0.issuedAt >= story!.issuedAt } }
        XCTAssertEqual(history, 0, "Nothing appears in a chat")
    }

    func testAVideoGoesToMyStoryAndPlaysThere() async throws {
        let session = try await session()
        try await film(in: session)
        session.captionDraft.type("Lake day")
        session.captionDraft.finish()
        await session.postStory()
        XCTAssertNil(session.review)
        XCTAssertNil(session.alert)
        try await wait("showed the story") { session.shelf.mine != nil }
        let mine = try XCTUnwrap(session.shelf.mine)
        XCTAssertFalse(mine.latest.isPhoto)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        session.openStory(of: mine.author, from: .stories)
        XCTAssertTrue(session.stories.isOpen)
        session.stories.pause(.finger)
        window.rootViewController = UIHostingController(rootView: StoryViewer().environment(session))
        window.isHidden = false
        try await wait("visible") { session.stories.visible }
        XCTAssertEqual(session.stories.video?.marks.caption?.text, "Lake day")
        XCTAssertFalse(session.stories.failed)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(session.stories.isOpen, "It waits for the finger")
        session.stories.resume(.finger)
        try await wait("closed") { !session.stories.isOpen }
        XCTAssertFalse(session.stories.failed)
    }

    /// An eye is wider than a heart. Offered half the room each, the views lost part of their number.
    func testCountsKeepTheirDigitsAtTheirOwnWidth() {
        for (views, hearts) in [(0, 0), (7, 2), (12, 10), (12, 3), (3, 12)] {
            let host = UIHostingController(rootView: StoryCounts(views: views, hearts: hearts))
            let ideal = host.sizeThatFits(in: CGSize(width: 10_000, height: 10_000))
            XCTAssertEqual(host.sizeThatFits(in: ideal).width, ideal.width, "\(views) views, \(hearts) hearts")
        }
    }

    func testNobodyToPostTo() async throws {
        let session = try await session()
        let everyone = Set(session.inbox.friends.map(\.id))
        await session.changeStorySettings { $0.excluded = everyone }
        session.page = .camera
        session.draft = try await Draft.prepare(SyntheticScenario.jpeg(), framing: CGSize(width: 390, height: 844))
        XCTAssertNotNil(session.storyObstacle)
        await session.postStory()
        XCTAssertNotNil(session.review, "The photo is still there")
        XCTAssertNil(session.shelf.mine)
    }

    func testMoreFriendsThanAStoryReaches() async throws {
        let session = try await session()
        let known = session.shelf.audience
        try await session.pairing.vault.transaction { state in
            try StoryTests.befriend((known...Story.friendLimit).map { _ in UUID() }, in: &state)
            try StoryTests.befriend((0..<3).map { _ in UUID() }, withStories: false, in: &state)
        }
        await session.refresh()
        XCTAssertEqual(session.shelf.audience, 51)
        XCTAssertEqual(session.storyObstacle, "Choose up to 50 friends", "Nobody is left out without a word")
        let one = try XCTUnwrap(session.shelf.readers.first { $0.access == .included }).id
        await session.changeStorySettings { $0.excluded.insert(one) }
        try await wait("left one out") { session.shelf.audience == 50 }
        XCTAssertNil(session.storyObstacle, "Those who may not get it take nobody's place")
    }

    func testAddIsForgottenOnceTheAppIsLeft() async throws {
        let session = try await session()
        session.addToStory()
        XCTAssertTrue(session.postsStory)
        session.leave()
        XCTAssertFalse(session.postsStory)
    }

    func testWatchingFromChatsAndAnswering() async throws {
        let session = try await session(.stories)
        session.page = .chats
        let reel = try XCTUnwrap(session.shelf.friends.first)
        XCTAssertNotNil(session.shelf.news(from: reel.author))
        session.openStory(of: reel.author, from: .chats)
        let story = try XCTUnwrap(session.stories.item)
        await session.heartStory(true, story.id)
        try await wait("showed the heart") { session.stories.item?.hearted == true }
        let sent = await session.answerStory(story.id, "Wow")
        XCTAssertTrue(sent)
        XCTAssertTrue(session.stories.isOpen, "Answering doesn't end it")
        let answer = try await session.pairing.vault.inspect { state, _ in
            state.history.values.first { $0.content == .text("Wow") }
        }
        XCTAssertEqual(answer?.reply, story.id)
        XCTAssertEqual(answer?.answersStory, true)
        XCTAssertEqual(answer?.conversation, .direct(reel.author))
        let empty = await session.answerStory(story.id, "  ")
        XCTAssertFalse(empty)
        session.setActive(false)
        XCTAssertFalse(session.stories.isOpen)
        XCTAssertNil(session.stories.reel)
    }

    func testDeletingYourOwn() async throws {
        let session = try await session(.stories)
        let mine = try XCTUnwrap(session.shelf.mine)
        XCTAssertEqual(mine.items.count, 2)
        session.openStory(of: mine.author, from: .stories)
        await session.deleteStory(mine.items[0].id)
        XCTAssertFalse(session.stories.isOpen)
        try await wait("left the other one") { session.shelf.mine?.items.map(\.id) == [mine.items[1].id] }
        XCTAssertNil(session.alert)
    }
}

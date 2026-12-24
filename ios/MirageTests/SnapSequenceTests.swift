import SwiftUI
import XCTest
@testable import Mirage

/// Snaps opened from Chats, one after another.
@MainActor
final class SnapSequenceTests: XCTestCase {
    private let namespace = UUID()
    private let me = UUID(), friend = UUID(), other = UUID()
    private var wall = Date(timeIntervalSince1970: 1_000)
    private var vault: Vault!
    private var session: Session!
    /// Runs once on the main thread while the snap that is opening is being written as opened.
    @MainActor private final class Opening {
        weak var session: Session?
        var action: ((Session) -> Void)?
        var fails = false

        /// Whether the write goes through.
        func reached() -> Bool {
            guard let session, session.viewer.isOpening, let action else { return true }
            self.action = nil
            action(session)
            return !fails
        }
    }
    private let opening = Opening()
    private var chat: ConversationID { .direct(friend) }

    override func setUp() async throws {
        let opening = opening
        vault = try Vault(namespace: namespace, replace: { source, target in
            // Creating the vault writes too, on the main thread.
            guard Thread.isMainThread || DispatchQueue.main.sync(execute: { MainActor.assumeIsolated { opening.reached() } }) else {
                throw CocoaError(.fileWriteOutOfSpace)
            }
            guard rename(source.path, target.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        })
        let ids = [friend, other], me = me
        try await vault.transaction { state in
            state.account = Account(card: Card(id: me, identityKey: Data()), credential: Data(), pending: [])
            state.username = Username(name: "Morgan", at: 2) // Links wait until there is one.
            for id in ids {
                state.contacts[id] = Contact(card: Card(id: id, identityKey: Data()), isFriend: true,
                                             localVerified: true, remoteVerified: true)
            }
        }
        let relay = try Relay(base: URL(string: "https://fixture.invalid")!) { _ in throw Relay.Failure.invalidEndpoint }
        session = Session(vault: vault, relay: relay, camera: Camera(), wall: { self.wall })
        opening.session = session
        session.page = .chats
        session.active = true // Without a sync.
        session.viewer.tapDelay = .zero
    }

    override func tearDown() async throws {
        session.leave()
        session = nil
        vault = nil
        DeviceKey(account: namespace.uuidString).rollbackCreation()
        try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: namespace.uuidString))
    }

    private func snap(_ retention: Retention = .once, at second: Int64, from sender: UUID? = nil,
                      seconds: Int? = nil) async throws -> UUID {
        let size = CGSize(width: 6, height: 6), id = UUID()
        let photo = try PhotoCodec.prepare(UIGraphicsImageRenderer(size: size).jpegData(withCompressionQuality: 1) {
            $0.fill(CGRect(origin: .zero, size: size))
        })
        let snap = try Snap(senderID: sender ?? friend, recipientID: me, issuedAt: second * 1_000, digest: photo.digest,
                            key: photo.key, seconds: seconds, retention: retention)
        try await vault.transaction(staging: photo.ciphertext, id: id) {
            $0.recordPhoto(StoredPhoto(snap: snap, assetID: id), outgoing: false)
        }
        return id
    }

    private func unopened() async throws -> Set<UUID> {
        try await vault.inspect { state, _ in Set(state.history.values.filter(\.isUnopenedSnap).map(\.id)) }
    }

    private func wait(_ reason: String, file: StaticString = #filePath, line: UInt = #line, until done: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(5)
        while !done() {
            guard ContinuousClock.now < end else {
                XCTFail("Timed out: \(reason)", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func start(_ thread: ConversationID? = nil) async throws {
        await session.refresh()
        session.openSnaps(in: thread ?? chat)
        try await wait("the first snap") { session.viewer.isPresenting }
    }

    /// Taps, then waits for another snap or for Chats.
    private func next() async throws {
        let shown = session.viewer.appearance
        session.viewer.tap()
        XCTAssertFalse(session.viewer.isPresenting)
        try await wait("the next snap") { !session.showsSnaps || (session.viewer.isPresenting && session.viewer.appearance != shown) }
    }

    func testTapsGoFromTheOldestSnapToTheNewestAndBackToChats() async throws {
        let friend = friend, text = UUID()
        let newest = try await snap(.saved, at: 900)
        let oldest = try await snap(at: 700)
        let middle = try await snap(.saved, at: 800, seconds: 5)
        let elsewhere = try await snap(at: 600, from: other)
        try await vault.transaction {
            $0.record(.text("Hello"), id: text, peer: friend, issuedAt: 650_000, outgoing: false,
                      policy: ChatPolicy(duration: .fiveMinutes, revision: 1, author: friend))
        }
        await session.refresh()
        XCTAssertEqual(session.inbox.activity[friend]?.unread, 5, "With the timer notice")
        XCTAssertEqual(session.inbox.activity[friend]?.snaps, 3)
        try await start()
        var left = try await unopened()
        XCTAssertEqual(left, [middle, newest, elsewhere])
        // One more arrives meanwhile.
        let late = try await snap(at: 950)
        for remaining in [[newest, late, elsewhere], [late, elsewhere], [elsewhere]] as [Set<UUID>] {
            try await next()
            XCTAssertTrue(session.viewer.isPresenting)
            left = try await unopened()
            XCTAssertEqual(left, remaining)
        }
        XCTAssertFalse(left.contains(oldest))
        XCTAssertFalse(session.isViewing(friend), "Its chat never opened")
        XCTAssertTrue(session.thread(for: chat).isEmpty)
        await session.markSeen(text)
        try await next()
        XCTAssertFalse(session.showsSnaps)
        XCTAssertEqual(session.path, [])
        XCTAssertNil(session.alert)
        let read = try await vault.inspect { state, _ in state.history[text]?.seenAt }
        XCTAssertNil(read)
    }

    /// Beside the camera and a snap, the window is dark whatever was chosen. Everywhere else it isn't.
    func testOnlyTheCameraAndSnapsDarkenTheWindow() async throws {
        XCTAssertTrue(session.showsDarkPage, "Setup, until the account is known")
        _ = try await snap(at: 100)
        await session.refresh()
        for page in HomePage.allCases {
            session.page = page
            XCTAssertEqual(session.showsDarkPage, page == .camera, "\(page)")
        }
        // Pushed from the camera's tab too.
        for page in [HomePage.chats, .camera] {
            session.page = page
            for screen in [Screen.add, .settings, .newGroup, .conversation(chat), .profile(friend)] {
                session.path = [screen]
                XCTAssertFalse(session.showsDarkPage, "\(screen)")
            }
            session.path = [.conversation(chat), .capture(chat)]
            XCTAssertTrue(session.showsDarkPage)
        }
        session.path = []
        session.page = .chats
        try await start()
        XCTAssertTrue(session.showsDarkPage)
        try await next()
        XCTAssertFalse(session.showsSnaps)
        XCTAssertFalse(session.showsDarkPage)
    }

    func testASecondTapNeverSkipsASnap() async throws {
        for second in 1...3 as ClosedRange<Int64> { _ = try await snap(at: second * 100) }
        session.viewer.tapDelay = .milliseconds(300)
        await session.refresh()
        // A double tap on the row starts once. Its second tap can land on the snap that just appeared.
        session.openSnaps(in: chat)
        session.openSnaps(in: chat)
        try await wait("the first snap") { session.viewer.isPresenting }
        session.viewer.tap()
        XCTAssertTrue(session.viewer.isPresenting)
        try await Task.sleep(for: .milliseconds(320))
        session.viewer.tap()
        for _ in 0..<5 { session.viewer.tap() } // The next one is loading.
        try await wait("the second snap") { session.viewer.isPresenting }
        session.viewer.tap()
        XCTAssertTrue(session.viewer.isPresenting)
        let left = try await unopened()
        XCTAssertEqual(left.count, 1)
    }

    func testInsideAChatATapOnlyCloses() async throws {
        let first = try await snap(.replay, at: 100), second = try await snap(at: 200)
        session.path = [.conversation(chat)]
        await session.refresh()
        session.openSnap(first, in: chat)
        try await wait("the snap") { session.viewer.isPresenting }
        session.viewer.tap()
        XCTAssertFalse(session.showsSnaps)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(session.showsSnaps)
        XCTAssertEqual(session.path, [.conversation(chat)])
        XCTAssertEqual(session.viewer.replayIDs, [first])
        let left = try await unopened()
        XCTAssertEqual(left, [second])
    }

    func testCloseReturnsToChatsAtOnce() async throws {
        let first = try await snap(.replay, at: 100), second = try await snap(at: 200)
        try await start()
        session.closeSnap()
        XCTAssertFalse(session.showsSnaps)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(session.showsSnaps)
        var left = try await unopened()
        XCTAssertEqual(left, [second])
        session.path = [.conversation(chat)]
        await session.refresh()
        XCTAssertEqual(session.viewer.replayIDs, [first])
        // While one loads.
        session.path = []
        session.openSnaps(in: chat)
        session.closeSnap()
        XCTAssertFalse(session.showsSnaps)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(session.showsSnaps)
        XCTAssertNil(session.alert)
        left = try await unopened()
        XCTAssertEqual(left, [second])
    }

    // MARK: Replays

    private func viewTwo() async throws -> [UUID] {
        let ids = [try await snap(.replay, at: 100), try await snap(.replay, at: 200)]
        try await start()
        try await next()
        try await next()
        XCTAssertFalse(session.showsSnaps)
        await session.refresh()
        XCTAssertEqual(session.viewer.replayIDs, Set(ids))
        return ids
    }

    func testEveryReplayWaitsForItsChatAndWorksOnce() async throws {
        let ids = try await viewTwo()
        XCTAssertThrowsError(try session.viewer.replay(ids[0]), "Only in the chat")
        // Other places don't end them.
        session.path = [.add]
        session.path = []
        await session.refresh()
        session.path = [.conversation(chat)]
        await session.refresh()
        XCTAssertEqual(session.viewer.replayIDs, Set(ids))
        for id in ids {
            _ = try session.viewer.replay(id)
            session.viewer.dismiss()
            XCTAssertThrowsError(try session.viewer.replay(id))
        }
        XCTAssertEqual(session.viewer.replayIDs, [])
    }

    func testReplaysEndWithTheChatTheAppOrAnotherChat() async throws {
        _ = try await snap(at: 50, from: other)
        let ends: [(String, (Session) async throws -> Void)] = [
            ("leaving the chat", { [chat] in
                $0.path = [.conversation(chat)]
                await $0.refresh()
                $0.path = []
            }),
            ("another chat", { [other] in $0.path = [.conversation(other)] }),
            ("inactive", { $0.setActive(false); $0.active = true; $0.viewer.setActive(true) }),
            ("expiry", { [self] in
                wall += 90_000
                await $0.refresh()
            }),
        ]
        for (name, end) in ends {
            _ = try await viewTwo()
            try await end(session)
            XCTAssertEqual(session.viewer.replayIDs, [], name)
            session.path = [.conversation(chat)]
            await session.refresh()
            XCTAssertEqual(session.viewer.replayIDs, [], name)
            session.path = []
            wall = Date(timeIntervalSince1970: 1_000)
        }
        // Snaps from another chat.
        _ = try await viewTwo()
        _ = try await snap(at: 60, from: other)
        try await start(.direct(other))
        session.closeSnap()
        XCTAssertEqual(session.viewer.replayIDs, [])
        // Lost trust.
        _ = try await viewTwo()
        let friend = friend
        try await vault.transaction { $0.suspend(friend) }
        XCTAssertEqual(session.viewer.replayIDs, [])
    }

    func testWaitingReplaysDoNotHoldBackAFriendLink() async throws {
        _ = try await viewTwo()
        session.loaded = true
        session.openFriendLink(URL(string: "https://fixture.invalid")!)
        XCTAssertNotNil(session.readyFriendLinkID)
        session.path = [.conversation(chat)]
        await session.refresh()
        XCTAssertNil(session.readyFriendLinkID)
    }

    // MARK: What stops it

    func testASnapThatCannotOpenIsSkippedOnce() async throws {
        let broken = try await snap(at: 100), good = try await snap(at: 200)
        try await vault.transaction { state in
            state.inbox.removeAll { $0.id == broken }
        }
        try await start()
        var left = try await unopened()
        XCTAssertEqual(left, [broken])
        try await next()
        XCTAssertFalse(session.showsSnaps)
        XCTAssertEqual(session.alert, "Couldn’t open every snap.")
        session.alert = nil
        session.openSnaps(in: chat)
        try await wait("the end") { !session.showsSnaps }
        XCTAssertEqual(session.alert, "Couldn’t open this snap.")
        left = try await unopened()
        XCTAssertFalse(left.contains(good))
    }

    func testLosingTrustOrLeavingTheAppEndsIt() async throws {
        for leaves in [true, false] {
            let first = try await snap(at: 100), second = try await snap(at: 200)
            try await start()
            if leaves {
                session.setActive(false)
                XCTAssertFalse(session.showsSnaps)
                session.active = true
                session.viewer.setActive(true)
            } else {
                let friend = friend
                try await vault.transaction { $0.suspend(friend) }
                try await wait("the end") { !session.showsSnaps }
            }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertFalse(session.showsSnaps)
            let left = try await unopened()
            XCTAssertFalse(left.contains(first))
            XCTAssertTrue(left.contains(second))
        }
        await session.refresh()
        session.alert = nil
        session.openSnaps(in: chat)
        try await wait("the end") { !session.showsSnaps }
        XCTAssertFalse(session.viewer.isPresenting)
    }

    // Its view is gone. Hiding it would lose it unseen.
    func testCloseShowsASnapThatIsAlreadySpent() async throws {
        let second = try await snap(.replay, at: 200)
        let first = try await snap(at: 100)
        let third = try await snap(at: 300)
        try await start()
        let left = try await unopened()
        XCTAssertFalse(left.contains(first))
        let shown = session.viewer.appearance
        opening.action = { $0.closeSnap() }
        session.viewer.tap()
        session.viewer.tapDelay = .seconds(60)
        try await wait("the spent snap") { session.viewer.isPresenting && session.viewer.appearance != shown }
        XCTAssertTrue(session.showsSnaps)
        session.closeSnap()
        XCTAssertTrue(session.showsSnaps, "A double press")
        session.viewer.tapDelay = .zero
        session.closeSnap()
        XCTAssertFalse(session.showsSnaps)
        try await Task.sleep(for: .milliseconds(100))
        let kept = try await unopened()
        XCTAssertEqual(kept, [third])
        XCTAssertNil(session.alert)
        session.path = [.conversation(chat)]
        await session.refresh()
        XCTAssertEqual(session.viewer.replayIDs, [second])
    }

    func testAfterCloseTheSpentSnapIsTheLast() async throws {
        _ = try await snap(at: 100)
        let second = try await snap(at: 200)
        opening.action = { $0.closeSnap() }
        try await start()
        session.viewer.tap()
        XCTAssertFalse(session.showsSnaps)
        let left = try await unopened()
        XCTAssertEqual(left, [second])
    }

    func testCloseBeforeTheSnapIsSpentReturnsToChats() async throws {
        let first = try await snap(at: 100), second = try await snap(at: 200)
        opening.action = { $0.closeSnap() }
        opening.fails = true
        await session.refresh()
        session.openSnaps(in: chat)
        try await wait("the end") { !session.showsSnaps }
        opening.fails = false
        XCTAssertNil(session.alert)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(session.showsSnaps)
        let left = try await unopened()
        XCTAssertEqual(left, [first, second])
    }

    func testLeavingTheAppWhileASnapOpensNeverShowsIt() async throws {
        let first = try await snap(at: 100), second = try await snap(at: 200)
        await session.refresh()
        for close in [false, true] {
            opening.action = {
                if close { $0.closeSnap() }
                $0.setActive(false)
            }
            session.openSnaps(in: chat)
            try await wait("the end") { !session.showsSnaps && !session.viewer.isOpening }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertFalse(session.showsSnaps)
            session.active = true
            session.viewer.setActive(true)
            await session.refresh()
            XCTAssertFalse(session.showsSnaps)
            let left = try await unopened()
            XCTAssertEqual(left, close ? [] : [second])
            XCTAssertFalse(left.contains(first))
        }
    }

    // Each timer starts only once its own picture is on screen.
    func testTimersMoveOnByThemselves() async throws {
        let ids = [try await snap(at: 100, seconds: 1), try await snap(at: 200, seconds: 1)]
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: SnapView().environment(session))
        window.isHidden = false
        defer { window.isHidden = true }
        let begin = ContinuousClock.now
        try await start()
        try await wait("the end") { !session.showsSnaps }
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - begin, .seconds(2))
        let left = try await unopened()
        XCTAssertTrue(left.isDisjoint(with: ids))
        XCTAssertNil(session.alert)
    }
}

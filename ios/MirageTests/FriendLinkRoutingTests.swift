import SignalKit
import SwiftUI
import Synchronization
import XCTest
@testable import Mirage

@MainActor
final class FriendLinkRoutingTests: XCTestCase {
    private let namespace = UUID()
    private let peer = UUID()
    private let origin = URL(string: "https://fixture.invalid")!

    override func tearDown() async throws {
        DeviceKey(account: namespace.uuidString).rollbackCreation()
        try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: namespace.uuidString))
    }

    private func fixture(_ vault: Vault, path: [Screen]) async throws -> (Session, URL) {
        let peer = peer
        let issuer = try await vault.transaction { state in
            let bundle = try SignalEngine(id: peer, records: SignalRecords(), pins: [:]).bootstrap()
            let issuer = Card(id: peer, identityKey: bundle.identityKey)
            let me = UUID()
            let engine = SignalEngine(id: me, records: state.records, pins: [peer: issuer.identityKey])
            let card = try Card(id: me, identityKey: engine.bootstrap().identityKey)
            try engine.establish(bundle)
            state.account = Account(card: card, credential: Data(repeating: 0, count: 32), pending: [])
            state.records = try engine.records()
            state.contacts[peer] = Contact(card: issuer, isFriend: true, linkConsent: UUID())
            try state.setUsername("Avery", now: 1)
            return issuer
        }
        let relay = try Relay(base: origin) { _ in throw URLError(.notConnectedToInternet) }
        let session = Session(vault: vault, relay: relay, camera: Camera())
        session.path = path
        session.active = true
        await session.refresh()
        return (session, try FriendLink(issuer: issuer, now: session.friendTime).url(origin: origin))
    }

    /// The buttons in the bar of a page, from left to right. The window has to stay for them to work.
    private func buttons(above page: HomePage, _ session: Session) async throws -> (window: UIWindow, buttons: [UIBarButtonItem]) {
        session.page = page
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        // In a stack, as in the app. Without it, iOS 18 keeps the buttons in another property.
        let home = NavigationStack { HomeView().toolbar(.hidden, for: .navigationBar) }
        window.rootViewController = UIHostingController(rootView: home.environment(session))
        window.isHidden = false
        func bars(in view: UIView) -> [UINavigationBar] {
            view.subviews.flatMap { ($0 as? UINavigationBar).map { [$0] } ?? bars(in: $0) }
        }
        var item: UINavigationItem?
        for _ in 0..<200 where item == nil {
            try await Task.sleep(for: .milliseconds(10))
            item = bars(in: window).compactMap(\.topItem).first { $0.title == page.rawValue }
        }
        let found = try XCTUnwrap(item)
        return (window, (found.leftBarButtonItems ?? []) + (found.rightBarButtonItems ?? []))
    }

    private func check(_ actions: [UIAction], open screens: [Screen], in session: Session) {
        XCTAssertEqual(actions.count, screens.count)
        for (action, screen) in zip(actions, screens) {
            session.path = []
            action.performWithSender(nil, target: nil)
            action.performWithSender(nil, target: nil)
            XCTAssertEqual(session.path, [screen], "A fast second tap must not open it twice")
        }
    }

    func testTheButtonsAboveChatsOpenTheirPages() async throws {
        let (session, _) = try await fixture(try Vault(namespace: namespace), path: [])
        let (window, buttons) = try await buttons(above: .chats, session)
        defer { window.isHidden = true }
        XCTAssertEqual(buttons.map(\.accessibilityLabel), ["Settings", "Add"])
        let menu = try XCTUnwrap(buttons.last?.menu).children.compactMap { $0 as? UIAction }
        XCTAssertEqual(menu.map(\.title), ["Add Friend", "New Group"])
        XCTAssertNil(buttons.last?.primaryAction, "A tap has to open the menu")
        check([try XCTUnwrap(buttons.first?.primaryAction)] + menu, open: [.settings, .add, .newGroup], in: session)
    }

    func testTheButtonAboveStoriesOpensTheSameSettings() async throws {
        let (session, _) = try await fixture(try Vault(namespace: namespace), path: [])
        let (window, buttons) = try await buttons(above: .stories, session)
        defer { window.isHidden = true }
        XCTAssertEqual(buttons.map(\.accessibilityLabel), ["Settings"])
        check(try buttons.map { try XCTUnwrap($0.primaryAction) }, open: [.settings], in: session)
    }

    func testDirectSendMustRestoreTheDraftBeforeReviewCanNavigate() async throws {
        let failOnce = Mutex(false)
        let release = DispatchSemaphore(value: 0)
        let (writes, blocked) = AsyncStream.makeStream(of: Void.self)
        let vault = try Vault(namespace: namespace, writeFile: { data, url, options in
            let fail = failOnce.withLock { enabled in
                defer { enabled = false }
                return enabled
            }
            if fail {
                blocked.yield()
                _ = release.wait(timeout: .now() + 5)
                throw CocoaError(.fileWriteOutOfSpace)
            }
            try data.write(to: url, options: options)
        })
        let (session, link) = try await fixture(vault, path: [.conversation(peer)])
        session.message(for: peer).wrappedValue = "Keep this"
        failOnce.withLock { $0 = true }
        let send = Task {
            defer { blocked.finish() }
            await session.sendMessage(to: peer, expectedPolicy: .initial)
        }
        defer { release.signal() }
        var iterator = writes.makeAsyncIterator()
        let entered: Void? = await iterator.next()
        XCTAssertNotNil(entered)
        XCTAssertEqual(session.message(for: peer).wrappedValue, "")
        session.openFriendLink(link)
        XCTAssertNil(session.readyFriendLinkID, "An uncommitted send may still need to restore the draft")
        session.message(for: peer).wrappedValue = "Next"
        release.signal()
        await send.value
        XCTAssertEqual(session.message(for: peer).wrappedValue, "Keep this\nNext")
        session.alert = nil
        await session.reviewFriendLink()
        XCTAssertEqual(session.path, [.conversation(peer)])
        session.message(for: peer).wrappedValue = ""
        await session.reviewFriendLink()
        XCTAssertEqual(session.path, [.conversation(peer), .reviewLink])
    }

    func testArrivalImmediatelySuspendsAddAndResolvesOnlyNewestLink() async throws {
        let (session, original) = try await fixture(Vault(namespace: namespace), path: [.add])
        session.openFriendLink(original)
        await session.reviewFriendLink()
        XCTAssertEqual(session.pendingFriendLink?.issuer.id, peer)
        let id = UUID()
        let key = try SignalEngine(id: id, records: .init(), pins: [:]).bootstrap().identityKey
        let other = try FriendLink(issuer: Card(id: id, identityKey: key), now: session.friendTime)
        session.active = false
        session.openFriendLink(try other.url(origin: origin))
        XCTAssertNil(session.pendingFriendLink)
        session.active = true
        await session.reviewFriendLink()
        XCTAssertEqual(session.pendingFriendLink?.issuer.id, id)
        XCTAssertEqual(session.path, [.add, .reviewLink])
        session.path = [.add]
        session.pasteFriendLink("\n \(try other.url(origin: origin).absoluteString)\n")
        await session.reviewFriendLink()
        XCTAssertEqual(session.pendingFriendLink?.issuer.id, id, "What was copied around a link doesn't matter")
        XCTAssertEqual(session.path, [.add, .reviewLink])
        session.pasteFriendLink("https://wrong.invalid/add#broken")
        XCTAssertNil(session.pendingFriendLink)
        await session.reviewFriendLink()
        XCTAssertNil(session.pendingFriendLink)
        XCTAssertNil(session.readyFriendLinkID)
        session.path.removeLast()
        await session.reviewFriendLink()
        XCTAssertEqual(session.path, [.add])
        let state = try await session.pairing.vault.inspect { state, _ in state }
        XCTAssertTrue(state.friendOutbox.isEmpty)
    }

    func testLockedLaunchRetriesSessionCreationAndReviewsExactlyOnceAfterUnlock() async throws {
        let (session, link) = try await fixture(Vault(namespace: namespace), path: [])
        session.active = false
        var attempts = 0
        let launch = AppLaunch {
            attempts += 1
            if attempts == 1 { throw CocoaError(.fileReadNoPermission) }
            return session
        }
        launch.open(link)
        await launch.start()
        XCTAssertTrue(launch.failed)
        XCTAssertNil(launch.session)
        await launch.recover()
        XCTAssertTrue(launch.session === session)
        XCTAssertFalse(launch.failed)
        XCTAssertNil(session.readyFriendLinkID)
        session.active = true
        await session.reviewFriendLink()
        XCTAssertEqual(session.pendingFriendLink?.issuer.id, peer)
        XCTAssertEqual(session.path, [.reviewLink])
        session.path = []
        await launch.recover()
        await session.reviewFriendLink()
        XCTAssertTrue(session.path.isEmpty)
        XCTAssertEqual(attempts, 2)
        let state = try await session.pairing.vault.inspect { state, _ in state }
        XCTAssertTrue(state.friendOutbox.isEmpty)
    }

    func testUnlockRetriesFirstVaultRefreshAndClearsOnlyTheStartupAlert() async throws {
        let locked = Mutex(false)
        let vault = try Vault(namespace: namespace, deviceKey: DeviceKey(account: namespace.uuidString, copy: { query, item in
            locked.withLock { $0 } ? errSecInteractionNotAllowed : SecItemCopyMatching(query, item)
        }))
        let (session, link) = try await fixture(vault, path: [])
        session.loaded = false
        let launch = AppLaunch { session }
        launch.open(link)
        await launch.start()
        locked.withLock { $0 = true }
        await session.refresh()
        XCTAssertNotNil(session.alert)
        XCTAssertNil(session.readyFriendLinkID)
        locked.withLock { $0 = false }
        await launch.recover()
        XCTAssertNil(session.alert)
        await session.reviewFriendLink()
        XCTAssertEqual(session.path, [.reviewLink])
        session.alert = "Keep this"
        await launch.recover()
        XCTAssertEqual(session.alert, "Keep this")
    }

    func testUnavailableVaultPreviewRetriesSameLinkWithoutReplacementPrompt() async throws {
        let (session, link) = try await fixture(Vault(namespace: namespace), path: [])
        let folder = URL.applicationSupportDirectory.appending(path: namespace.uuidString)
        let snapshot = folder.appending(path: "snapshot")
        let held = folder.appending(path: "held")
        try FileManager.default.moveItem(at: snapshot, to: held)
        session.openFriendLink(link)
        await session.reviewFriendLink()
        XCTAssertTrue(session.canRetryPreview)
        XCTAssertNil(session.pendingFriendLink)
        try FileManager.default.moveItem(at: held, to: snapshot)
        session.retryPreview()
        await session.reviewFriendLink()
        XCTAssertFalse(session.canRetryPreview)
        XCTAssertFalse(session.replacingFriendLink)
        XCTAssertEqual(session.pendingFriendLink?.issuer.id, peer)
        XCTAssertEqual(session.path, [.reviewLink])
    }

    func testLaunchLinkWaitsForHeldShutterAndFinishedVideoDraft() async throws {
        let (session, link) = try await fixture(Vault(namespace: namespace), path: [])
        let launch = AppLaunch { session }
        let generation = session.camera.generation
        session.captureID = UUID()
        launch.open(link)
        await launch.start()
        XCTAssertNil(session.readyFriendLinkID)
        let movie = try await SyntheticScenario.movie(session.pairing.vault.videoFiles, quality: .hd60, audio: false)
        session.finishCapture(movie, generation: generation)
        session.captureID = nil
        XCTAssertNil(session.readyFriendLinkID)
        await session.reviewFriendLink()
        XCTAssertTrue(session.path.isEmpty)
        XCTAssertEqual(session.videoReview?.draft.url, movie.url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: movie.url.path))
        session.discardReview()
        XCTAssertNotNil(session.readyFriendLinkID)
        await session.reviewFriendLink()
        XCTAssertEqual(session.path, [.reviewLink])
        XCTAssertEqual(session.pendingFriendLink?.issuer.id, peer)
        let state = try await session.pairing.vault.inspect { state, _ in state }
        XCTAssertTrue(state.friendOutbox.isEmpty)
    }

    func testCaptureBlocksReviewUntilThePreparedDraftIsClosed() async throws {
        let (session, link) = try await fixture(Vault(namespace: namespace), path: [])
        let request = session.beginPhotoCapture()
        session.openFriendLink(link)
        await session.reviewFriendLink()
        XCTAssertEqual(session.page, .camera)
        XCTAssertTrue(session.path.isEmpty)
        let photo = try await Draft.prepare(SyntheticScenario.jpeg(), framing: CGSize(width: 390, height: 844))
        session.finishCapture(photo, generation: request)
        session.endPhotoCapture(request)
        XCTAssertEqual(session.draft?.photo.digest, photo.photo.digest)
        XCTAssertNil(session.readyFriendLinkID)
        session.draft = nil
        await session.reviewFriendLink()
        XCTAssertEqual(session.path, [.reviewLink])
    }
}

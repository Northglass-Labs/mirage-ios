import SignalKit
import SwiftUI
import Synchronization
import XCTest
@testable import Mirage

/// What goes on when something else takes the focus, what is finished after leaving, and what a return does.
@MainActor
final class SessionFocusTests: XCTestCase {
    /// The time that iOS grants, until it is up.
    @MainActor
    private final class Granted {
        private(set) var begun = 0, ended = 0
        private var expired: (@MainActor () -> Void)?
        func expire() { expired?() }

        var time: BackgroundTime {
            BackgroundTime { [self] expired in
                begun += 1
                self.expired = expired
                return { self.ended += 1 }
            }
        }
    }

    /// The connection over which the relay says that something waits. This one answers as soon as it is open, unless it
    /// is slow.
    private final class Line: Sendable {
        private struct State {
            var opened = 0, closed = 0, isSlow = false
            var end: AsyncThrowingStream<LiveEvent, Error>.Continuation?
        }
        private let state = Mutex(State())
        var opened: Int { state.withLock { $0.opened } }
        var closed: Int { state.withLock { $0.closed } }

        /// The next connection says nothing until this one answers.
        func slowDown() { state.withLock { $0.isSlow = true } }
        func answer() {
            state.withLock {
                $0.isSlow = false
                $0.end?.yield(.alive)
            }
        }

        func listen() -> AsyncThrowingStream<LiveEvent, Error> {
            AsyncThrowingStream { end in
                end.onTermination = { [self] _ in state.withLock { $0.closed += 1 } }
                let isSlow = state.withLock {
                    $0.opened += 1
                    $0.end = end
                    return $0.isSlow
                }
                if !isSlow { end.yield(.alive) }
            }
        }
    }

    /// Two friends, and the second one's app in front.
    private struct Stage {
        let mail: VideoMailbox, gate: AlertsTests.Gate, granted: Granted, line: Line
        let a: GroupPhone, b: GroupPhone, c: GroupPhone
        let session: Session
        /// The extension's, on the same file as the app's.
        let pushes: RelayLock
        /// Where that file is.
        let shared: URL

        var chat: ConversationID { .direct(a.id) }
        @MainActor var texts: [ChatItem.Content] { session.thread(for: a.id).map(\.content) }
        @MainActor var loads: Int { session.loads[.direct(a.id)] ?? 0 }
        var lists: Int { get async { await mail.count("list") } }

        /// What is stored, as another process reads it.
        func stored() async throws -> LocalState {
            try await other().inspect { state, _ in state }
        }
        func other() throws -> Vault { try Vault(location: .namespace(b.namespace), recovers: false) }
    }

    private var window: UIWindow?
    private var cover: PrivacyCover?

    override func tearDown() async throws {
        cover?.session = nil
        cover?.reveal()
        await withCheckedContinuation { lifted in DispatchQueue.main.async { lifted.resume() } }
        cover = nil
        window?.isHidden = true
        window = nil
    }

    private func stage(wall: @escaping () -> Date = Date.init) async throws -> Stage {
        let namespaces = (0..<4).map { _ in UUID() }
        let shared = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        let mail = VideoMailbox(), gate = AlertsTests.Gate(), granted = Granted(), line = Line()
        let phones = try await mail.groups.phones(namespaces)
        func connected(_ phone: GroupPhone, through gate: AlertsTests.Gate? = nil) throws -> GroupPhone {
            let transport: Relay.Transport = { request in
                try await gate?.pass(request)
                return try await mail.respond(request)
            }
            let listener: Relay.Listener = { _ in line.listen() }
            let relay = try Relay(base: phone.relay.base, transport: transport, listener: gate == nil ? nil : listener)
            return GroupPhone(namespace: phone.namespace, card: phone.card, vault: phone.vault, relay: relay)
        }
        let a = try connected(phones.0), b = try connected(phones.1, through: gate), c = try connected(phones.2)
        try await a.vault.transaction { $0.username = Username(name: "Avery", at: 1) }
        try await b.vault.transaction { $0.username = Username(name: "Morgan", at: 1) }
        _ = try await a.exchange.sendText("Hi", to: b.id, expectedPolicy: .initial)
        try await a.sync()
        try await b.sync()

        let session = Session(vault: b.vault, relay: b.relay, camera: Camera(), wall: wall)
        session.background = granted.time
        session.relayLock = RelayLock(directory: shared)
        session.page = .chats
        session.path = [.conversation(a.id)]
        addTeardownBlock { @MainActor in
            for route in ["send", "list", "group-change", "group-list", "video-capability"] { gate.release(route) }
            session.leave()
            for _ in 0..<300 where granted.ended < granted.begun { try? await Task.sleep(for: .milliseconds(10)) }
            for id in namespaces {
                DeviceKey(account: id.uuidString).rollbackCreation()
                try? FileManager.default.removeItem(at: StoreLocation.namespace(id).directory)
            }
            try? FileManager.default.removeItem(at: shared)
        }
        let stage = Stage(mail: mail, gate: gate, granted: granted, line: line, a: a, b: b, c: c, session: session,
                          pushes: RelayLock(directory: shared), shared: shared)
        session.setActive(true)
        try await settle(stage)
        XCTAssertEqual(stage.texts, [.text("Hi")])
        return stage
    }

    private func wait(_ what: String, line: UInt = #line, until condition: () async throws -> Bool) async throws {
        for _ in 0..<500 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Never \(what)", line: line)
        throw CancellationError()
    }

    /// Until the app listens and has nothing left to do.
    private func settle(_ stage: Stage, line: UInt = #line) async throws {
        let session = stage.session
        try await wait("settled", line: line) { session.loaded && session.live && session.syncing == nil }
        try await Task.sleep(for: .milliseconds(200))
        try await wait("settled", line: line) { session.syncing == nil }
    }

    private func leave(_ stage: Stage, line: UInt = #line) async throws {
        let ended = stage.granted.ended
        stage.session.leave()
        try await wait("finished", line: line) { stage.granted.ended == ended + 1 }
    }

    private func type(_ text: String, _ stage: Stage) {
        stage.session.message(for: stage.a.id).wrappedValue = text
    }
    private func typed(_ stage: Stage) -> String { stage.session.message(for: stage.a.id).wrappedValue }

    private func storedText(_ stage: Stage) async throws -> String? {
        try await stage.stored().typedText?[stage.chat.rowKey()]
    }

    private func send(_ text: String, _ stage: Stage) async {
        type(text, stage)
        await stage.session.sendMessage(to: stage.a.id, expectedPolicy: stage.session.policy(for: stage.a.id))
    }

    private func photo() throws -> SealedPhoto {
        let size = CGSize(width: 6, height: 6)
        return try PhotoCodec.prepare(UIGraphicsImageRenderer(size: size).jpegData(withCompressionQuality: 1) {
            $0.fill(CGRect(origin: .zero, size: size))
        })
    }

    /// Snaps that the friend sent, all of which are on this phone now.
    private func snaps(_ count: Int, _ stage: Stage) async throws -> [UUID] {
        for _ in 0..<count {
            _ = try await stage.a.exchange.send(try photo(), to: stage.b.id, seconds: nil, retention: .replay, expectedPolicy: .initial)
        }
        try await stage.a.sync()
        stage.session.sync()
        try await wait("got the snaps") { stage.session.thread(for: stage.a.id).filter(\.isUnopenedSnap).count == count }
        try await settle(stage)
        return stage.session.thread(for: stage.a.id).filter(\.isUnopenedSnap).map(\.id)
    }

    /// Keeps the vault of the app busy until the signal.
    private func occupy(_ stage: Stage, until release: DispatchSemaphore) async -> Task<Void, Error> {
        let vault = stage.b.vault, (entered, enters) = AsyncStream<Void>.makeStream()
        let busy = Task.detached(priority: .high) {
            try await vault.transaction { _ in
                enters.yield()
                _ = release.wait(timeout: .now() + 10)
            }
        }
        for await _ in entered { break }
        return busy
    }

    /// A group of all three, on the page with its details.
    private func club(_ stage: Stage) async throws -> UUID {
        let id = try await stage.a.service.create(title: "Club", peers: [stage.b.id, stage.c.id]), session = stage.session
        try await stage.b.service.refresh()
        session.path = [.groupDetails(id)]
        try await wait("showed the group") { session.details(for: id)?.active == true }
        try await settle(stage)
        return id
    }

    private func show(_ page: some View, _ session: Session) throws {
        Spoken.start()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: page.environment(session))
        window.makeKeyAndVisible()
        self.window = window
    }

    private func says(_ label: String) -> Bool {
        window.map { Spoken.elements(in: $0).contains { $0.label == label } } == true
    }

    /// Until the end of a pass of the main run loop, where the system draws a frame. On iOS 18 SwiftUI takes up what
    /// has changed only there, right before that.
    private func nextFrame() async {
        await withCheckedContinuation { drawn in
            let end = CFRunLoopActivity.beforeWaiting.rawValue
            let observer = CFRunLoopObserverCreateWithHandler(nil, end, false, .max) { _, _ in drawn.resume() }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        }
    }

    private func isCovered() -> Bool { window?.subviews.last?.accessibilityViewIsModal == true }

    // MARK: Without the focus

    func testLosingTheFocusKeepsTheChatAndEndsWhatIsOpen() async throws {
        let stage = try await stage(), session = stage.session, snaps = try await snaps(2, stage)
        _ = try await session.viewer.open(snaps[0], now: .now)
        session.viewer.dismiss()
        type("Half a thought", stage)
        _ = try await session.viewer.open(snaps[1], now: .now)
        let friend = stage.b.id
        _ = try await stage.a.exchange.sendText("Hello", to: friend, expectedPolicy: .initial)
        try await stage.a.sync()
        stage.gate.hold("list")
        session.sync()
        try await wait("asked for the inbox") { stage.gate.waits(at: "list") }

        session.setActive(false)
        XCTAssertFalse(session.viewer.isPresenting)
        XCTAssertNil(session.viewer.image)
        XCTAssertEqual(session.path, [.conversation(stage.a.id)])
        XCTAssertEqual(typed(stage), "Half a thought")
        XCTAssertEqual(session.viewer.replayIDs, Set(snaps))
        XCTAssertEqual(stage.texts.count, 3, "The chat stays under the cover")
        XCTAssertThrowsError(try session.viewer.replay(snaps[0]), "Nothing opens there")
        // What the relay was asked still counts.
        let lists = await stage.lists
        stage.gate.release("list")
        try await wait("took the inbox") {
            try await stage.stored().history.values.contains { $0.content == .text("Hello") }
        }
        try await wait("finished the sync") { session.syncing == nil }
        XCTAssertTrue(session.live)
        XCTAssertEqual(stage.line.closed, 0)
        XCTAssertEqual(stage.granted.begun, 0)
        XCTAssertFalse(stage.pushes.tryForExtension())
        XCTAssertEqual(stage.texts.count, 3, "Nothing is shown behind the cover")

        session.setActive(true)
        XCTAssertEqual(typed(stage), "Half a thought")
        try await wait("showed the text") { stage.texts.last == .text("Hello") }
        XCTAssertEqual(session.viewer.replayIDs, Set(snaps))
        _ = try session.viewer.replay(snaps[0])
        session.viewer.dismiss()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(typed(stage), "Half a thought")
        // A glance asks for nothing again.
        XCTAssertEqual(stage.line.opened, 1)
        let after = await stage.lists
        XCTAssertEqual(after, lists + 1)
        XCTAssertNil(session.alert)
    }

    /// The tap or the row came first, but the vault gets to it when the cover is already up.
    func testNothingIsSpentOrMarkedAsSeenOnceTheFocusIsGone() async throws {
        let stage = try await stage(), session = stage.session, snap = try await snaps(1, stage)[0]
        let text = try XCTUnwrap(session.thread(for: stage.a.id).first { $0.content == .text("Hi") })
        XCTAssertTrue(text.isUnread)
        let release = DispatchSemaphore(value: 0), busy = await occupy(stage, until: release)
        let marking = Task { await session.markSeen(text.id) }
        try await Task.sleep(for: .milliseconds(50))
        session.openPhoto(snap, in: stage.chat)
        try await wait("tried to open it") { session.viewer.isOpening }
        session.setActive(false)
        release.signal()
        try await busy.value
        let marked = await marking.value
        XCTAssertFalse(marked)
        try await Task.sleep(for: .milliseconds(200))
        var stored = try await stage.stored().history
        XCTAssertEqual(stored[snap]?.isUnopenedSnap, true)
        XCTAssertEqual(stored[text.id]?.isUnread, true)

        session.setActive(true)
        try await wait("showed the chat again") { session.thread(for: stage.a.id).contains { $0.id == snap && $0.isUnopenedSnap } }
        XCTAssertNil(session.alert, "Nobody did anything wrong")
        session.openPhoto(snap, in: stage.chat)
        try await wait("opened it") { session.viewer.isPresenting }
        session.viewer.dismiss()
        let seen = await session.markSeen(text.id)
        XCTAssertTrue(seen)
        stored = try await stage.stored().history
        XCTAssertEqual(stored[text.id]?.isUnread, false)
    }

    /// The time of what is under the cover goes on, and the load that takes it away can be slow.
    func testNothingWhoseTimeIsOverShowsOnceTheCoverLifts() async throws {
        let late = Shared(TimeInterval(0)), stage = try await stage { Date().addingTimeInterval(late.value) }
        let session = stage.session, friend = stage.a.id, now = session.friendTime
        try await stage.b.vault.transaction { state in
            for content in [ChatItem.Content.text("Short"), .video(retention: .saved, playback: .once, durationMS: 3_000)] {
                let id = UUID()
                state.record(content, id: id, peer: friend, issuedAt: now, outgoing: false,
                             policy: ChatPolicy(duration: .fiveMinutes, revision: 0, author: nil))
                state.history[id]?.seenAt = Date()
            }
            for ends in [now + 60_000, now + 3_600_000] {
                let story = Story(asset: UUID(), author: friend, message: UUID(), issuedAt: now, expiresAt: ends,
                                  manifest: VideoManifest(parts: []), key: Data(),
                                  content: StoryContent(media: .photo, preview: Data([1])))
                state.stories[story.asset] = story
            }
        }
        try show(ConversationView(thread: stage.chat), session)
        func shown() -> [String] { ["Hi", "Short", "Open saved video"].filter(says) }
        try await wait("showed them") { shown().count == 3 && session.shelf.friends.first?.items.count == 2 }
        try await settle(stage)
        let loads = stage.loads, cover = PrivacyCover()
        self.cover = cover
        cover.session = session

        cover.cover()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(isCovered())
        XCTAssertEqual(shown().count, 3)
        late.value = 600
        let release = DispatchSemaphore(value: 0), busy = await occupy(stage, until: release)
        cover.reveal()
        for _ in 0..<100 where isCovered() { await nextFrame() }
        XCTAssertFalse(isCovered())
        XCTAssertEqual(shown(), ["Hi"], "In the first frame without the cover")
        XCTAssertEqual(session.shelf.friends.first?.items.map(\.ends), [Date(timeIntervalSince1970: Double(now + 3_600_000) / 1000)])
        XCTAssertEqual(stage.loads, loads, "Before anything was loaded")
        release.signal()
        try await busy.value
        try await settle(stage)
        XCTAssertEqual(shown(), ["Hi"])
    }

    // MARK: Leaving

    func testWhatIsBeingSentArrivesAfterLeaving() async throws {
        let stage = try await stage(), session = stage.session
        stage.gate.hold("send")
        await send("On my way", stage)
        try await wait("sent it") { stage.gate.waits(at: "send") }
        session.setActive(false)
        for _ in 0..<2 { session.leave() } // The scene and the phone both say so.
        XCTAssertEqual(session.path, [.conversation(stage.a.id)])
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(stage.granted.begun, 1)
        XCTAssertEqual(stage.granted.ended, 0)
        XCTAssertFalse(stage.pushes.tryForExtension(), "The app still talks to the relay")

        stage.gate.release("send")
        try await wait("finished") { stage.granted.ended > 0 }
        XCTAssertEqual(stage.line.closed, 1)
        XCTAssertFalse(session.live)
        XCTAssertNil(session.syncing)
        XCTAssertTrue(stage.pushes.tryForExtension())
        XCTAssertFalse(stage.pushes.appAsked)
        stage.pushes.release()
        let log = StoreLocation.namespace(stage.b.namespace).directory.appending(path: "store.sqlite-wal")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: log.path)[.size] as? Int, 0)
        let sent = try await stage.stored().history.values.first { $0.content == .text("On my way") }?.status
        XCTAssertEqual(sent, .sent)
        try await stage.a.sync()
        let got = try await stage.a.state().history.values.contains { $0.content == .text("On my way") }
        XCTAssertTrue(got)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(stage.granted.begun, 1)
        XCTAssertEqual(stage.granted.ended, 1)
        XCTAssertEqual(stage.line.opened, 1)
    }

    /// A push gives way to the app until that has finished, so nobody else counts what arrives meanwhile.
    func testWhatArrivesWhileTheAppFinishesIsOnTheIcon() async throws {
        for timeIsUp in [false, true] {
            let stage = try await stage(), session = stage.session, home = AlertsTests.HomeScreen(), friend = stage.a.id
            let names = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            addTeardownBlock { try? FileManager.default.removeItem(at: names) }
            session.alerts = Alerts(center: home.center, file: names)
            await session.refresh()
            XCTAssertEqual(home.badges, [1])
            _ = try await stage.a.exchange.sendText("Hello", to: stage.b.id, expectedPolicy: .initial)
            try await stage.a.sync()
            for route in ["list", "send"] { stage.gate.hold(route) }
            session.sync()
            try await wait("asked for the inbox") { stage.gate.waits(at: "list") }
            session.setActive(false)
            session.leave()
            let loads = stage.loads
            stage.gate.release("list")
            // The text is stored, and the pass goes on.
            try await wait("said that it arrived") { stage.gate.waits(at: "send") }
            XCTAssertEqual(stage.granted.ended, 0)
            if timeIsUp { stage.granted.expire() } else { stage.gate.release("send") }
            try await wait("finished") { stage.granted.ended == 1 }
            XCTAssertEqual(home.badges, [1, 2], "Time is up: \(timeIsUp)")
            XCTAssertEqual(stage.loads, loads, "Nothing is loaded for it")
            XCTAssertEqual(session.inbox.unread, 1)

            // The vault rests. From now on a push counts, and then the return.
            try await stage.other().transaction {
                $0.record(.text("Later"), id: UUID(), peer: friend, issuedAt: 1_000, outgoing: false, policy: .initial)
            }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(home.badges, [1, 2], "Time is up: \(timeIsUp)")
            session.setActive(true)
            try await wait("counted it on the return") { home.badges.last == 3 }
            XCTAssertEqual(home.badges, [1, 2, 3])
        }
    }

    func testATextWhoseTimeIsUpStaysQueuedAndGoesOutAfterTheReturn() async throws {
        let stage = try await stage(), session = stage.session
        stage.gate.hold("send")
        await send("On my way", stage)
        try await wait("sent it") { stage.gate.waits(at: "send") }
        session.leave()
        stage.granted.expire()
        // It doesn't wait for the relay any more.
        try await wait("gave the time back") { stage.granted.ended == 1 }
        XCTAssertTrue(stage.gate.waits(at: "send"))
        XCTAssertEqual(stage.line.closed, 1)
        XCTAssertFalse(session.live)
        XCTAssertTrue(stage.pushes.tryForExtension())
        stage.pushes.release()
        func status() async throws -> SendStatus? {
            try await stage.stored().history.values.first { $0.content == .text("On my way") }?.status
        }
        var now = try await status()
        XCTAssertEqual(now, .queued)
        // The relay's answer comes when nobody may store it.
        stage.gate.release("send")
        try await Task.sleep(for: .milliseconds(200))
        now = try await status()
        XCTAssertEqual(now, .queued)

        session.setActive(true)
        try await wait("sent it") { try await status() == .sent }
        try await wait("said so") { session.thread(for: stage.a.id).last?.status == .sent }
        try await stage.a.sync()
        let got = try await stage.a.state().history.values.filter { $0.content == .text("On my way") }.count
        XCTAssertEqual(got, 1)
        XCTAssertEqual(stage.granted.ended, 1)
    }

    /// Its page asks the relay by itself, not with a sync.
    func testAGroupChangeIsFinishedAfterLeaving() async throws {
        let stage = try await stage(), session = stage.session, id = try await club(stage)
        try show(GroupDetailsView(id: id), session)
        try await wait("showed the button") { says("Leave Group") }
        stage.gate.hold("group-change")
        try await Spoken.confirm("Leave Group", in: try XCTUnwrap(window))
        try await wait("asked for it") { stage.gate.waits(at: "group-change") }
        session.leave()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(stage.granted.begun, 1)
        XCTAssertEqual(stage.granted.ended, 0)
        XCTAssertFalse(stage.pushes.tryForExtension())

        stage.gate.release("group-change")
        try await wait("finished") { stage.granted.ended == 1 }
        XCTAssertEqual(stage.line.closed, 1)
        XCTAssertTrue(stage.pushes.tryForExtension())
        stage.pushes.release()
        let stored = try await stage.stored()
        XCTAssertEqual(stored.groups[id]?.active, false)
        XCTAssertNil(stored.pendingGroupChanges?[id])
        XCTAssertNil(session.alert)
    }

    func testAGroupChangeWhoseTimeIsUpGoesOutAfterTheReturn() async throws {
        let stage = try await stage(), session = stage.session, id = try await club(stage)
        try show(GroupDetailsView(id: id), session)
        try await wait("showed the button") { says("Leave Group") }
        stage.gate.hold("group-change")
        try await Spoken.confirm("Leave Group", in: try XCTUnwrap(window))
        try await wait("asked for it") { stage.gate.waits(at: "group-change") }
        session.leave()
        try await Task.sleep(for: .milliseconds(100))
        stage.granted.expire()
        try await wait("gave the time back") { stage.granted.ended == 1 }
        XCTAssertTrue(stage.gate.waits(at: "group-change"))
        XCTAssertTrue(stage.pushes.tryForExtension())
        stage.pushes.release()
        // The relay's answer comes when nobody may store it.
        stage.gate.release("group-change")
        try await Task.sleep(for: .milliseconds(200))
        var stored = try await stage.stored()
        XCTAssertEqual(stored.groups[id]?.active, true)
        XCTAssertNotNil(stored.pendingGroupChanges?[id])

        session.setActive(true)
        try await wait("left the group") { session.details(for: id)?.active == false }
        stored = try await stage.stored()
        XCTAssertNil(stored.pendingGroupChanges?[id])
        XCTAssertNil(session.alert, "It waited, and nothing went wrong")
    }

    /// This phone knows the third one too then, and can make a group of all three.
    private func befriendTheThird(_ stage: Stage) async throws {
        let b = stage.b, c = stage.c
        let bundle = try await c.vault.transaction { state in
            let engine = SignalEngine(id: c.id, records: state.records, pins: [:]), bundle = try engine.bootstrap()
            state.records = try engine.records()
            return bundle
        }
        try await b.vault.transaction { state in
            let engine = SignalEngine(id: b.id, records: state.records, pins: [c.id: c.card.identityKey])
            try engine.establish(bundle)
            state.records = try engine.records()
            state.contacts[c.id] = Contact(card: c.card, isFriend: true, localVerified: true, remoteVerified: true)
        }
        await stage.session.refresh()
    }

    /// The form for a new group, up to a tap on its button. It waits for the relay at `route` then.
    private func makeClub(_ stage: Stage, waitingAt route: String) async throws {
        let session = stage.session
        try await befriendTheThird(stage)
        session.path = [.newGroup]
        try show(RootView(session: session), session)
        let window = try XCTUnwrap(window)
        func field(in view: UIView) -> UITextField? {
            view as? UITextField ?? view.subviews.lazy.compactMap { field(in: $0) }.first
        }
        try await wait("showed the form") { field(in: window) != nil && session.inbox.groupCapacity != nil }
        let name = try XCTUnwrap(field(in: window))
        name.becomeFirstResponder()
        name.insertText("Club")
        for friend in session.inbox.friends {
            try await wait("listed \(friend.groupName)") { Spoken.press(friend.groupName, in: window) }
        }
        try await settle(stage)
        try await wait("could make it") {
            Spoken.elements(in: window).contains { $0.label == "Create" && $0.isEnabled }
        }
        stage.gate.hold(route)
        XCTAssertTrue(Spoken.press("Create", in: window))
        try await wait("asked for it") { stage.gate.waits(at: route) }
        XCTAssertTrue(says("Creating"))
    }

    /// The form would look as if nothing had happened, and another tap would make a second group.
    func testLeavingWhileAGroupIsMadeLeavesNoFormToMakeItAgain() async throws {
        for timeIsUp in [false, true] {
            let stage = try await stage(), session = stage.session
            try await makeClub(stage, waitingAt: "group-change")
            session.leave()
            try await Task.sleep(for: .milliseconds(100))
            if timeIsUp { stage.granted.expire() } else { stage.gate.release("group-change") }
            try await wait("finished") { stage.granted.ended == 1 }
            stage.gate.release("group-change")
            try await Task.sleep(for: .milliseconds(200))

            session.setActive(true)
            // Where it was made in time, its chat is open. Otherwise the list of chats says what became of it.
            try await wait("showed the group") { says("Club") }
            try await settle(stage)
            let stored = try await stage.stored(), id = try XCTUnwrap(stored.groups.keys.first)
            XCTAssertEqual(stored.groups.count, 1)
            XCTAssertEqual(stored.groups[id]?.active, true)
            XCTAssertEqual(stored.pendingGroupChanges ?? [:], [:])
            XCTAssertEqual(session.path, timeIsUp ? [] : [.conversation(.group(id))])
            XCTAssertFalse(says("Create"), "Time is up: \(timeIsUp)")
            XCTAssertNil(session.alert)
            window?.isHidden = true
        }
    }

    /// Nothing waits then, so the form stays for another try. The words wait for whoever left.
    func testAGroupThatCouldNotBeMadeSaysSoOnTheReturn() async throws {
        let stage = try await stage(), session = stage.session
        try await makeClub(stage, waitingAt: "group-list")
        session.leave()
        stage.gate.fail("group-list")
        stage.gate.release("group-list")
        try await wait("finished") { stage.granted.ended == 1 }
        XCTAssertNil(session.alert, "Nothing shows over the cover")
        session.setActive(true)
        XCTAssertEqual(session.alert?.hasPrefix("Couldn’t confirm the group."), true)
        XCTAssertEqual(session.path, [.newGroup])
        let stored = try await stage.stored()
        XCTAssertEqual(stored.groups.count, 0)
    }

    /// A clip that isn't queued yet goes with the review. For a photo it is the same, and says so too.
    func testAVideoThatIsLeftWhileItIsSentSaysSoOnTheReturn() async throws {
        for isStory in [false, true] {
            for isBackBefore in [false, true] {
                let stage = try await stage(), session = stage.session, friend = stage.a.id, vault = stage.b.vault
                session.path = []
                session.page = .camera
                let clip = try await SyntheticScenario.movie(vault.videoFiles, quality: .hd60, audio: true)
                session.finishCapture(clip, generation: session.camera.generation)
                let video = try XCTUnwrap(session.videoReview), name = "Story: \(isStory), back before: \(isBackBefore)"
                if !isStory { stage.gate.hold("video-capability") }
                let sending = Task {
                    if isStory { await session.postStory() }
                    else {
                        await session.sendVideo(playback: .once, retention: .replay, to: .direct(friend), audience: nil, policy: nil)
                    }
                }
                try await wait("sent it") { video.submission != nil && (isStory || stage.gate.waits(at: "video-capability")) }
                session.setActive(false)
                // The cover first, and the Home Screen after it.
                if !isBackBefore {
                    stage.gate.release("video-capability")
                    await sending.value
                    XCTAssertTrue(session.videoReview === video, name)
                }
                session.leave()
                XCTAssertNil(session.review, name)
                if isBackBefore {
                    session.setActive(true)
                    XCTAssertNil(session.alert, name)
                    stage.gate.release("video-capability")
                    await sending.value
                } else {
                    XCTAssertNil(session.alert, name)
                    session.setActive(true)
                }
                XCTAssertEqual(session.alert, isStory ? "Couldn’t add this to My Story. Check storage and try again."
                                   : "Couldn’t queue the video. Check storage and try again.", name)
                let stored = try await vault.inspect { state, _ in state }
                XCTAssertEqual(stored.videoOutbox.count, 0, name)

                // It is said once.
                session.alert = nil
                session.setActive(false)
                session.leave()
                session.setActive(true)
                XCTAssertNil(session.alert, name)
            }
        }
    }

    func testSetupIsFinishedAfterLeaving() async throws {
        let id = UUID(), shared = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        let gate = AlertsTests.Gate(), granted = Granted(), pushes = RelayLock(directory: shared)
        let vault = try Vault(namespace: id), base = try XCTUnwrap(URL(string: "https://fixture.invalid"))
        // It began without a connection.
        let offline = try Relay(base: base) { _ in throw URLError(.notConnectedToInternet) }
        _ = try? await Pairing(vault: vault, relay: offline).enroll()
        let relay = try Relay(base: base) { request in
            try await gate.pass(request)
            switch request.url?.lastPathComponent {
            case "enroll":
                let asked = try JSONDecoder().decode(Pairing.Enrollment.self, from: request.httpBody ?? Data())
                return (201, try JSONEncoder().encode(Pairing.Device(id: asked.id)))
            case "count": return (200, Data(#"{"count":12}"#.utf8))
            case "group-list": return (200, Data(#"{"entries":[],"capacity":16}"#.utf8))
            case "list": return (200, Data(#"{"entries":[]}"#.utf8))
            default: return (204, Data())
            }
        }
        let session = Session(vault: vault, relay: relay, camera: Camera())
        session.background = granted.time
        session.relayLock = RelayLock(directory: shared)
        addTeardownBlock { @MainActor in
            gate.release("enroll")
            session.leave()
            for _ in 0..<300 where granted.ended < granted.begun { try? await Task.sleep(for: .milliseconds(10)) }
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: StoreLocation.namespace(id).directory)
            try? FileManager.default.removeItem(at: shared)
        }
        session.setActive(true)
        try show(SetupView(), session)
        try await wait("showed the button") { says("Retry Setup") }
        gate.hold("enroll")
        XCTAssertTrue(Spoken.press("Retry Setup", in: try XCTUnwrap(window)))
        try await wait("asked for it") { gate.waits(at: "enroll") }
        session.leave()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(granted.begun, 1)
        XCTAssertEqual(granted.ended, 0)
        gate.release("enroll")
        try await wait("finished") { granted.ended == 1 }
        XCTAssertTrue(pushes.tryForExtension())
        pushes.release()
        let account = try await Vault(location: .namespace(id), recovers: false).inspect { state, _ in state.account }
        XCTAssertEqual(account?.enrollmentPending, false)
        XCTAssertEqual(account?.pending.count, 0, "Its keys are out too")
    }

    /// Photos can take a while, and then the friend has to hear of it.
    func testASaveIsFinishedAfterLeaving() async throws {
        let stage = try await stage(), session = stage.session, library = FakeLibrary()
        session.saves.library = library
        try await stage.b.vault.transaction { $0.cameraRollExplained = true }
        // Each phone knows by now what the other's Mirage can do.
        for phone in [stage.a, stage.b, stage.a] { try await phone.sync() }
        _ = try await stage.a.exchange.send(try photo(), to: stage.b.id, seconds: nil, retention: .saved, expectedPolicy: .initial)
        try await stage.a.sync()
        session.sync()
        try await wait("got the photo") { stage.texts.last == .photo(retention: .saved, seconds: nil) }
        try await settle(stage)
        let id = try XCTUnwrap(session.thread(for: stage.a.id).last).id
        let photos = Shared<CheckedContinuation<Void, Never>?>(nil)
        await library.whileAdding { await withCheckedContinuation { photos.value = $0 } }
        let saving = Task { await session.saveItem(id) }
        try await wait("asked Photos") { photos.value != nil }
        session.leave()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(stage.granted.begun, 1)
        XCTAssertEqual(stage.granted.ended, 0)
        XCTAssertFalse(stage.pushes.tryForExtension())

        photos.value?.resume()
        await saving.value
        try await wait("finished") { stage.granted.ended == 1 }
        XCTAssertTrue(stage.pushes.tryForExtension())
        stage.pushes.release()
        let added = await library.added
        XCTAssertEqual(added, 1)
        try await stage.a.sync()
        let told = try await stage.a.state().history.values.count { if case .savedNotice = $0.content { true } else { false } }
        XCTAssertEqual(told, 1)
        XCTAssertEqual(session.alert, "Saved to camera roll.", "It waits for the return")
    }

    /// iOS ends an app that it suspends while it has the store open for writing, and a push can store something then.
    func testNothingTouchesTheStoreAfterLeaving() async throws {
        let stage = try await stage(), session = stage.session, friend = stage.a.id
        try await leave(stage)
        let loads = stage.loads, heard = Mutex(0), changes = stage.b.vault.changes()
        let listening = Task { for await _ in changes { heard.withLock { $0 += 1 } } }
        defer { listening.cancel() }
        try await stage.other().transaction { $0.friendNames = [friend: "Avery P."] }
        await session.refresh()
        await session.apply(StoreChange(rest: true))
        session.sync()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(stage.loads, loads)
        XCTAssertEqual(heard.withLock { $0 }, 0)
        XCTAssertNil(session.syncing)
        do {
            _ = try await stage.b.vault.inspect { state, _ in state }
            XCTFail("The store was read")
        } catch is CancellationError {}

        session.setActive(true)
        try await wait("showed the name") { session.friend(friend)?.localName == "Avery P." }
        XCTAssertNil(session.alert)
    }

    /// The extension opens nothing that is larger than its limit, so what is gone must not count for good.
    func testLeavingGivesBackWhatIsFree() async throws {
        let stage = try await stage(), vault = stage.b.vault, friend = stage.a.id
        let file = StoreLocation.namespace(stage.b.namespace).directory.appending(path: "store.sqlite").path
        func size(_ suffix: String = "") throws -> Int {
            try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file + suffix)[.size] as? Int)
        }
        let ids = Set((0..<2_000).map { _ in UUID() })
        try await vault.transaction { state in
            for id in ids { state.record(.text("Hi"), id: id, peer: friend, issuedAt: 1_000, outgoing: false, policy: .initial) }
        }
        await vault.cutLogNow()
        let full = try size()
        try await vault.transaction { state in state.history = state.history.filter { !ids.contains($0.key) } }
        try await settle(stage)
        XCTAssertGreaterThanOrEqual(try size(), full)
        try await leave(stage)
        XCTAssertLessThan(try size(), full / 2)
        XCTAssertEqual(try size("-wal"), 0)
        stage.session.setActive(true)
        try await settle(stage)
        XCTAssertEqual(stage.texts, [.text("Hi")])
    }

    /// The app is back before it has finished what it left.
    func testAReturnThatInterruptsTheFinishingKeepsTheRelay() async throws {
        let stage = try await stage(), session = stage.session
        stage.gate.hold("send")
        await send("On my way", stage)
        try await wait("sent it") { stage.gate.waits(at: "send") }
        session.leave()
        session.setActive(true)
        try await wait("gave the time back") { stage.granted.ended == 1 }
        XCTAssertFalse(stage.pushes.tryForExtension())
        try await wait("showed the chat") { stage.texts.last == .text("On my way") }
        stage.gate.release("send")
        try await wait("said it was sent") { session.thread(for: stage.a.id).last?.status == .sent }
        try await settle(stage)
        XCTAssertFalse(stage.pushes.tryForExtension())
        XCTAssertEqual(stage.line.opened - stage.line.closed, 1)
        XCTAssertEqual(stage.granted.ended, 1)
        await send("Nearly there", stage)
        try await wait("said it was sent") {
            session.thread(for: stage.a.id).last.map { $0.content == .text("Nearly there") && $0.status == .sent } == true
        }
    }

    // MARK: Coming back

    func testAReturnLoadsOnceAndAsksTheRelayOnce() async throws {
        let stage = try await stage(), session = stage.session, friend = stage.a.id
        try await leave(stage)
        // While the app was away.
        try await stage.other().transaction { $0.friendNames = [friend: "Avery P."] }
        let loads = stage.loads, lists = await stage.lists
        session.setActive(true)
        try await wait("showed the name") { session.friend(friend)?.localName == "Avery P." }
        XCTAssertEqual(stage.texts, [.text("Hi")])
        try await settle(stage)
        XCTAssertEqual(stage.line.opened, 2)
        XCTAssertEqual(stage.loads, loads + 1)
        let after = await stage.lists
        XCTAssertEqual(after, lists + 1)
        XCTAssertFalse(stage.pushes.tryForExtension())
    }

    /// The relay says by itself what comes after the connection's first word, so the inbox is read once that is there.
    func testAReturnWaitsForItsConnectionAndAsksOnce() async throws {
        let stage = try await stage(), session = stage.session
        session.connectionLimit = .seconds(60)
        try await leave(stage)
        _ = try await Exchange(vault: stage.other(), relay: stage.b.relay)
            .sendText("On my way", to: stage.a.id, expectedPolicy: .initial)
        let lists = await stage.lists, groups = await stage.mail.count("group-list")
        stage.line.slowDown()
        session.setActive(true)
        try await wait("sent what waited") { session.thread(for: stage.a.id).last?.status == .sent }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(session.live)
        XCTAssertNotNil(session.syncing)
        var now = [await stage.lists, await stage.mail.count("group-list")]
        XCTAssertEqual(now, [lists, groups])
        stage.line.answer()
        try await settle(stage)
        now = [await stage.lists, await stage.mail.count("group-list")]
        XCTAssertEqual(now, [lists + 1, groups + 1])
        XCTAssertEqual(stage.line.opened, 2)

        // The time can be up before there is a connection.
        stage.line.slowDown()
        try await leave(stage)
        session.setActive(true)
        try await wait("connected") { stage.line.opened == 3 && session.syncing != nil }
        session.leave()
        stage.granted.expire()
        try await wait("finished") { stage.granted.ended == 3 }
        try await Task.sleep(for: .milliseconds(200))
        now = [await stage.lists]
        XCTAssertEqual(now, [lists + 1])
    }

    /// Something can have arrived between the list and the connection's first word.
    func testAConnectionThatIsTooLateAsksOnceMore() async throws {
        let stage = try await stage(), session = stage.session
        session.connectionLimit = .milliseconds(100)
        for isAsking in [true, false] {
            try await leave(stage)
            let lists = await stage.lists
            stage.line.slowDown()
            if isAsking { stage.gate.hold("list") }
            session.setActive(true)
            if isAsking {
                try await wait("asked without it") { stage.gate.waits(at: "list") }
            } else {
                try await wait("asked without it") { await stage.lists == lists + 1 && session.syncing == nil }
            }
            XCTAssertFalse(session.live)
            stage.line.answer()
            try await wait("connected") { session.live }
            stage.gate.release("list")
            try await settle(stage)
            let after = await stage.lists
            XCTAssertEqual(after, lists + 2, "\(isAsking)")
        }
    }

    func testARelayWithoutConnectionsIsAskedAtOnce() async throws {
        let stage = try await stage(), mail = stage.mail
        try await leave(stage)
        let relay = try Relay(base: stage.b.relay.base) { try await mail.respond($0) }
        let next = Session(vault: try stage.other(), relay: relay, camera: Camera()), lists = await stage.lists
        next.connectionLimit = .seconds(60)
        next.setActive(true)
        defer { next.leave() }
        try await wait("asked") { await stage.lists == lists + 1 }
    }

    /// iOS can take the focus again for a moment, as when Notification Center was being pulled down. The load of the
    /// return is lost then, wherever it was, and whoever waits for it waits for the next one.
    func testAReturnThatLosesTheFocusStartsAgain() async throws {
        let stage = try await stage(), session = stage.session
        for delay in 0..<12 {
            try await leave(stage)
            XCTAssertEqual(stage.texts, [])
            session.setActive(true)
            try await Task.sleep(for: .microseconds(delay * 500))
            let isBack = session.returning == nil
            session.setActive(false)
            session.setActive(true)
            await session.returning?.value
            XCTAssertEqual(stage.texts, [.text("Hi")], "After \(delay), \(isBack)")
            try await settle(stage)
            XCTAssertEqual(stage.line.opened - stage.line.closed, 1)
        }
    }

    /// Whoever a notification is about can be new since the app was left.
    func testATapWaitsForWhatTheExtensionHasStored() async throws {
        let stage = try await stage(), session = stage.session, new = UUID(), old = stage.a.id
        try await leave(stage)
        try await stage.other().transaction { state in
            state.contacts[new] = Contact(card: Card(id: new, identityKey: Data()), isFriend: true, localVerified: true, remoteVerified: true)
        }
        let lists = await stage.lists
        // iOS gives the tap before it makes the app active, or after that.
        for isEarly in [true, false] {
            stage.gate.hold("list")
            if isEarly { session.tap(PushNames.Note(sender: new, media: false)) }
            session.setActive(true)
            if !isEarly { session.tap(PushNames.Note(sender: new, media: false)) }
            XCTAssertEqual(session.path, [.conversation(old)], "It is not decided yet")
            try await wait("opened the chat") { session.path == [.conversation(new)] }
            XCTAssertTrue(session.isLoading(.direct(new)))
            stage.gate.release("list")
            try await wait("waited for the message") { !session.isLoading(.direct(new)) }
            try await settle(stage)
            guard isEarly else { break }
            let after = await stage.lists
            XCTAssertEqual(after, lists + 1)
            session.path = [.conversation(old)]
            try await wait("went back") { !stage.texts.isEmpty }
            try await leave(stage)
        }
        // In the open app, at once.
        session.tap(PushNames.Note(sender: old, media: false))
        XCTAssertEqual(session.path, [.conversation(old)])
    }

    func testTheChatShowsWhileAPushStillHasTheRelay() async throws {
        let stage = try await stage(), session = stage.session, friend = stage.a.id
        try await leave(stage)
        let lists = await stage.lists
        XCTAssertTrue(stage.pushes.tryForExtension())
        try await stage.other().transaction { $0.friendNames = [friend: "Avery P."] }
        session.setActive(true)
        try await wait("showed the name") { session.friend(friend)?.localName == "Avery P." }
        try await wait("asked for its turn") { stage.pushes.appAsked }
        await send("Back", stage)
        try await wait("showed the text") { stage.texts.last == .text("Back") }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(session.syncing)
        XCTAssertEqual(stage.line.opened, 1)
        var now = await stage.lists
        XCTAssertEqual(now, lists)
        stage.pushes.release()
        // The pass lists what waits for this phone after everything else.
        try await wait("sent it and asked for the inbox") {
            let isSent = session.thread(for: friend).last?.status == .sent, now = await stage.lists
            return isSent && now > lists
        }
        try await settle(stage)
        now = await stage.lists
        XCTAssertEqual(now, lists + 1)
        XCTAssertFalse(stage.pushes.tryForExtension())
    }

    /// iOS can have suspended an extension that has the relay. The app goes on without it after a while, and says nothing.
    func testAReturnDoesNotWaitForEverForAPush() async throws {
        let stage = try await stage(), session = stage.session, friend = stage.a.id
        try await leave(stage)
        session.relayLock = RelayLock(directory: stage.shared, limit: .milliseconds(500))
        XCTAssertTrue(stage.pushes.tryForExtension())
        _ = try await stage.a.exchange.sendText("Are you there?", to: stage.b.id, expectedPolicy: .initial)
        try await stage.a.sync()
        session.setActive(true)
        try await wait("asked for its turn") { stage.pushes.appAsked }
        await send("Back", stage)
        try await wait("sent it") { session.thread(for: friend).contains { $0.content == .text("Back") && $0.status == .sent } }
        try await wait("received") { stage.texts.contains(.text("Are you there?")) }
        try await settle(stage)
        XCTAssertTrue(session.live)
        XCTAssertFalse(session.offline)
        XCTAssertNil(session.alert)
        // The next time off, and the next return, are like any other.
        try await leave(stage)
        stage.pushes.release()
        session.setActive(true)
        try await settle(stage)
        XCTAssertFalse(stage.pushes.tryForExtension())
        XCTAssertNil(session.alert)
    }

    /// A launch can be left before it has stored where the relay is. The extension asks nobody until it knows.
    func testAReturnStoresWhereTheRelayIsOnceItHasIt() async throws {
        let stage = try await stage(), session = stage.session, address = URL(string: "https://fixture.invalid")
        func stored() async throws -> URL? { try await stage.stored().relayAddress }
        try await leave(stage)
        session.relayAddress = address
        XCTAssertTrue(stage.pushes.tryForExtension())
        session.setActive(true)
        try await wait("asked for its turn") { stage.pushes.appAsked }
        try await leave(stage)
        stage.pushes.release()
        try await Task.sleep(for: .milliseconds(200))
        var known = try await stored()
        XCTAssertNil(known, "It was left again before its turn")

        session.setActive(true)
        try await wait("stored it") { try await stored() == address }
        try await settle(stage)
        // The next return finds it there.
        try await leave(stage)
        session.setActive(true)
        try await settle(stage)
        known = try await stored()
        XCTAssertEqual(known, address)
    }

    /// Nobody may give way to an app that isn't there any more.
    func testLeavingWhileAPushHasTheRelayAsksNoMore() async throws {
        let stage = try await stage(), session = stage.session
        try await leave(stage)
        XCTAssertTrue(stage.pushes.tryForExtension())
        session.setActive(true)
        try await wait("asked for its turn") { stage.pushes.appAsked }
        try await leave(stage)
        stage.pushes.release()
        XCTAssertTrue(stage.pushes.tryForExtension())
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(stage.pushes.appAsked)
        XCTAssertNil(session.syncing)
        XCTAssertEqual(stage.line.opened, 1)
        stage.pushes.release()
    }

    /// Under the cover is what was on the screen before the app was left.
    func testTheCoverStaysUntilTheReturnHasLoaded() async throws {
        let stage = try await stage(), session = stage.session
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene), cover = PrivacyCover()
        window.rootViewController = UIViewController()
        window.isHidden = false
        self.window = window
        self.cover = cover
        cover.session = session

        // A glance at Control Center changes nothing under it.
        cover.cover()
        XCTAssertTrue(isCovered())
        cover.reveal()
        await withCheckedContinuation { next in DispatchQueue.main.async { next.resume() } }
        XCTAssertFalse(isCovered())

        cover.leave()
        try await wait("finished") { stage.granted.ended == 1 }
        stage.b.vault.wake()
        let release = DispatchSemaphore(value: 0), busy = await occupy(stage, until: release)
        cover.reveal()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(isCovered())
        release.signal()
        try await busy.value
        try await wait("lifted the cover") { !isCovered() }
        XCTAssertEqual(stage.texts, [.text("Hi")])
    }

    // MARK: What was typed

    func testTypedTextComesBackWithItsChat() async throws {
        let stage = try await stage(), session = stage.session
        type("Half a th", stage)
        type("Half a thought", stage)
        var stored = try await storedText(stage)
        XCTAssertNil(stored, "Not with every key")
        try await wait("stored it") { try await storedText(stage) == "Half a thought" }
        // At once when the chat is left, and over what is stored.
        type("Half a thought more", stage)
        session.path = []
        session.path = [.conversation(stage.a.id)]
        XCTAssertEqual(typed(stage), "")
        try await wait("brought it back") { typed(stage) == "Half a thought more" }
        stored = try await storedText(stage)
        XCTAssertEqual(stored, "Half a thought more")
        // So does a page that the chat opens.
        session.path.append(.profile(stage.a.id))
        session.path.removeLast()
        try await wait("brought it back") { typed(stage) == "Half a thought more" }

        let next = Session(vault: try stage.other(), relay: stage.b.relay, camera: Camera())
        next.path = [.conversation(stage.a.id)]
        next.active = true
        await next.refresh()
        XCTAssertEqual(next.message(for: stage.a.id).wrappedValue, "Half a thought more")
        XCTAssertNil(session.alert)
    }

    func testTextThatWasSentOrEmptiedIsGone() async throws {
        let stage = try await stage(), session = stage.session
        type("On my way", stage)
        try await wait("stored it") { try await storedText(stage) == "On my way" }
        await send("On my way", stage)
        try await wait("forgot it") { try await storedText(stage) == nil }
        type("Never mind", stage)
        try await wait("stored it") { try await storedText(stage) == "Never mind" }
        type("", stage)
        try await wait("forgot it") { try await storedText(stage) == nil }
        session.path = []
        session.path = [.conversation(stage.a.id)]
        try await wait("showed the chat") { session.isViewing(stage.a.id) }
        try await settle(stage)
        XCTAssertEqual(typed(stage), "")
    }

    func testOnlyTextThatCanBeSentIsStored() async throws {
        let stage = try await stage(), session = stage.session
        session.typingPause = .milliseconds(20)
        let longest = String(repeating: "é", count: 2_048)
        type(longest, stage)
        try await wait("stored it") { try await storedText(stage) == longest }
        for text in [longest + "!", " \n"] {
            type(text, stage)
            try await wait("forgot it") { try await storedText(stage) == nil }
            XCTAssertEqual(typed(stage), text)
            session.path = []
            session.path = [.conversation(stage.a.id)]
            try await wait("showed the chat") { session.isViewing(stage.a.id) }
            XCTAssertEqual(typed(stage), "")
            type("Hi", stage)
            try await wait("stored it") { try await storedText(stage) == "Hi" }
        }
    }

    func testRemovingAFriendRemovesWhatWasTypedToThem() async throws {
        let stage = try await stage(), session = stage.session
        type("Hello", stage)
        try await wait("stored it") { try await storedText(stage) == "Hello" }
        type("Hello again", stage)
        session.removeFriend(stage.a.card)
        try await wait("removed them") { session.friend(stage.a.id) == nil }
        try await settle(stage)
        let stored = try await storedText(stage)
        XCTAssertNil(stored)
    }

    func testTextForAGroupGoesWithItsSendAndWithTheGroup() async throws {
        let stage = try await stage(), session = stage.session
        let (a, b, c) = (stage.a, stage.b, stage.c)
        let id = try await a.service.create(title: "Club", peers: [b.id, c.id]), group = ConversationID.group(id)
        for phone in [b, c] { try await phone.service.refresh() }
        try await b.verify(c, in: id)
        try await c.verify(b, in: id)
        session.path = [.conversation(group)]
        try await wait("showed the group") { session.isViewing(group) }
        func stored() async throws -> String? { try await stage.stored().typedText?[group.rowKey()] }
        let field = session.message(for: group)
        field.wrappedValue = "Dinner?"
        try await wait("stored it") { try await stored() == "Dinner?" }
        let sent = await session.sendGroup(.text("Dinner?"), expected: try XCTUnwrap(session.destination(for: id)).roster)
        XCTAssertTrue(sent)
        try await wait("forgot it") { try await stored() == nil }

        session.message(for: group).wrappedValue = "Or lunch"
        session.path = []
        try await wait("stored it") { try await stored() == "Or lunch" }
        session.path = [.conversation(group)]
        try await wait("brought it back") { session.message(for: group).wrappedValue == "Or lunch" }
        XCTAssertNotNil(session.messageReview(for: id), "It is for the group as it is now")
        try await a.service.close(id)
        try await b.service.refresh()
        try await wait("left the group") { session.destination(for: id)?.canSend != true }
        try await settle(stage)
        let left = try await stored()
        XCTAssertNil(left)
    }

    /// The last words are stored before the app gives back its time, and never after it.
    func testLeavingMirageStoresWhatWasTyped() async throws {
        let stage = try await stage(), session = stage.session
        session.setReply(try XCTUnwrap(session.thread(for: stage.a.id).first), in: stage.chat)
        type("Half a thought", stage)
        // A glance stores nothing sooner.
        session.setActive(false)
        try await leave(stage)
        var stored = try await storedText(stage)
        XCTAssertEqual(stored, "Half a thought")
        XCTAssertEqual(typed(stage), "")
        let log = StoreLocation.namespace(stage.b.namespace).directory.appending(path: "store.sqlite-wal")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: log.path)[.size] as? Int, 0)

        session.setActive(true)
        try await wait("brought it back") { typed(stage) == "Half a thought" }
        XCTAssertNil(session.reply(in: stage.chat), "Only the text is stored")
        // Without any time, too.
        type("Half a thought more", stage)
        session.leave()
        stage.granted.expire()
        try await wait("finished") { stage.granted.ended == 2 }
        stored = try await storedText(stage)
        XCTAssertEqual(stored, "Half a thought more")
        // Nobody writes for an app that was left.
        let key = stage.chat.rowKey()
        try await stage.other().transaction { $0.typedText?[key] = "From elsewhere" }
        try await Task.sleep(for: .milliseconds(700))
        stored = try await storedText(stage)
        XCTAssertEqual(stored, "From elsewhere")
    }

    /// What is being sent isn't brought back beside itself. If it couldn't be sent, it is.
    func testAChatThatIsLeftWhileItsTextIsSent() async throws {
        let stage = try await stage(), session = stage.session, a = stage.a.id
        for isSent in [true, false] {
            type("On my way", stage)
            try await wait("stored it") { try await storedText(stage) == "On my way" }
            let policy = isSent ? session.policy(for: a) : ChatPolicy(duration: .oneHour, revision: 9, author: a)
            let release = DispatchSemaphore(value: 0), busy = await occupy(stage, until: release)
            let sending = Task { await session.sendMessage(to: a, expectedPolicy: policy) }
            try await wait("began to send") { session.submissions == 1 }
            session.path = []
            session.path = [.conversation(a)]
            release.signal()
            try await busy.value
            await sending.value
            try await wait("showed the chat") { session.isViewing(a) }
            if isSent {
                try await wait("forgot it") { try await storedText(stage) == nil }
                try await wait("showed it") { stage.texts.last == .text("On my way") }
            } else {
                try await wait("brought it back") { typed(stage) == "On my way" }
            }
            try await settle(stage)
            XCTAssertEqual(typed(stage), isSent ? "" : "On my way")
            XCTAssertEqual(stage.texts.count, 2)
            session.alert = nil
        }
    }
}

import SwiftUI
import Synchronization
import XCTest
@testable import Mirage

/// The screens follow the store: whoever writes there, nobody has to ask for a refresh.
@MainActor
final class SessionFollowTests: XCTestCase {
    private let namespace = UUID()
    private var location: StoreLocation { .namespace(namespace) }
    private let me = UUID(), a = UUID(), b = UUID()
    /// Whether the next commits find room, one after the other. All later ones do.
    private final class Disk: Sendable { let room = Mutex<[Bool]>([]) }
    private let disk = Disk()
    private var wall: () -> Date = { Date(timeIntervalSince1970: 1_000) }
    private var vault: Vault!
    private var session: Session!
    private var window: UIWindow?

    /// Two friends, each with a text that nobody has read.
    override func setUp() async throws {
        vault = try Vault(location: location, moving: nil, beforeCommit: { [disk] in
            if !disk.room.withLock({ $0.isEmpty || $0.removeFirst() }) { throw CocoaError(.fileWriteOutOfSpace) }
        })
        let me = me, friends = [a, b]
        try await vault.transaction { state in
            state.account = Account(card: Card(id: me, identityKey: Data()), credential: Data(), pending: [])
            state.username = Username(name: "Morgan", at: 2)
            for id in friends {
                state.contacts[id] = Contact(card: Card(id: id, identityKey: Data()), isFriend: true,
                                             localVerified: true, remoteVerified: true)
                state.receive("First", from: id, at: 900)
            }
        }
        let relay = try Relay(base: URL(string: "https://fixture.invalid")!) { _ in throw Relay.Failure.invalidEndpoint }
        session = Session(vault: vault, relay: relay, camera: Camera(), wall: { [unowned self] in wall() })
        session.page = .chats
        // Without its loop, so without a sync or a poll.
        session.active = true
        await session.refresh()
    }

    override func tearDown() async throws {
        session.leave()
        session = nil
        window?.isHidden = true
        window = nil
        vault = nil
        DeviceKey(account: namespace.uuidString).rollbackCreation()
        try? FileManager.default.removeItem(at: location.directory)
    }

    private func wait(_ what: String, file: StaticString = #filePath, line: UInt = #line, until condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Never \(what). \(spoken.map(\.label))", file: file, line: line)
    }

    private func unread(_ peer: UUID) -> Int? { session.inbox.activity[peer]?.unread }
    private func texts(_ peer: UUID) -> [ChatItem.Content] { session.thread(for: peer).map(\.content) }
    private func loads(_ peer: UUID) -> Int { session.loads[.direct(peer)] ?? 0 }

    private func open(_ peer: UUID) async throws {
        session.path = [.conversation(peer)]
        try await wait("opened the chat") { session.isViewing(peer) && !texts(peer).isEmpty }
    }

    /// Keeps the vault busy from when it is this one's turn until `release` is signalled.
    private func occupy(until release: DispatchSemaphore, storing change: @escaping @Sendable (inout LocalState) -> Void = { _ in })
        -> (busy: Task<Void, Error>, entered: AsyncStream<Void>) {
        let vault = vault!, (entered, enters) = AsyncStream<Void>.makeStream()
        // As urgent as a load, or that would go first.
        let busy = Task.detached(priority: .high) {
            try await vault.transaction { state in
                change(&state)
                enters.yield()
                _ = release.wait(timeout: .now() + 10)
            }
        }
        return (busy, entered)
    }

    // MARK: What arrives

    func testATextFromASecondVaultShowsByItself() async throws {
        let extensions = try Vault(location: location, recovers: false), a = a
        try await open(a)
        try await extensions.transaction { $0.receive("Second", from: a, at: 901) }
        try await wait("showed the text") { texts(a) == [.text("First"), .text("Second")] }
        try await wait("counted it") { unread(a) == 2 }
        session.path = []
        try await extensions.transaction { $0.receive("Third", from: a, at: 902) }
        try await wait("counted it in the list") { unread(a) == 3 }
        try await extensions.transaction { $0.friendNames = [a: "Avery"] }
        try await wait("showed the name") { session.friend(a)?.name == "Avery" }
        XCTAssertNil(session.syncing)
    }

    func testAnArrivalLeavesTheOtherRowsUntouched() async throws {
        let a = a, b = b, before = session.loads
        XCTAssertEqual(session.inbox.friends.count, 2)
        try await vault.transaction { $0.receive("Second", from: b, at: 901) }
        try await wait("showed the text") { unread(b) == 2 }
        XCTAssertEqual(session.inbox.friends.first?.id, b, "The latest goes first")
        XCTAssertEqual(session.loads[.direct(b)], before[.direct(b), default: 0] + 1)
        XCTAssertEqual(session.loads[.direct(a)], before[.direct(a)])
        // A name can be in any row.
        try await vault.transaction { $0.friendNames = [b: "Avery"] }
        try await wait("showed the name") { session.friend(b)?.name == "Avery" }
        XCTAssertGreaterThan(loads(a), before[.direct(a), default: 0])
    }

    func testAnArrivalLeavesTheOpenChatOfSomeoneElseAlone() async throws {
        let a = a, b = b
        try await open(a)
        let drawnAgain = expectation(description: "The chat was drawn again")
        drawnAgain.isInverted = true
        withObservationTracking { _ = session.thread(for: a) } onChange: { drawnAgain.fulfill() }
        try await vault.transaction { $0.receive("Second", from: b, at: 901) }
        try await wait("showed the text") { unread(b) == 2 }
        await fulfillment(of: [drawnAgain], timeout: 0.2)
        try await vault.transaction { $0.receive("Second", from: a, at: 901) }
        try await wait("showed the other one") { texts(a).count == 2 }
    }

    func testAStoryAndASettingShowByThemselves() async throws {
        let a = a, before = session.loads
        try await vault.transaction { state in
            let story = Story(asset: UUID(), author: a, message: UUID(), issuedAt: 900_000, expiresAt: 2_000_000,
                              manifest: VideoManifest(parts: []), key: Data(), content: StoryContent(media: .photo, preview: Data([1])))
            state.stories[story.asset] = story
        }
        try await wait("showed the story") { session.shelf.friends.map(\.author) == [a] }
        try await vault.transaction { $0.defaultReaction = "👍" }
        try await wait("showed the reaction") { session.inbox.defaultReaction == "👍" }
        XCTAssertEqual(session.loads, before)
    }

    func testABurstEndsInTwoLoads() async throws {
        let a = a, before = loads(a)
        // Longer than twenty commits take on a busy Mac.
        session.loadPause = .seconds(2)
        for index in 0..<20 { try await vault.transaction { $0.receive("\(index)", from: a, at: 901) } }
        try await wait("showed them all") { unread(a) == 21 }
        XCTAssertLessThanOrEqual(loads(a) - before, 2)
        XCTAssertGreaterThan(loads(a), before)
    }

    /// As many as wait for a vault that is busy. Nothing has to pause then.
    func testWhatWaitsTogetherIsLoadedTogether() async throws {
        let a = a, before = loads(a), vault = vault!
        let holding = DispatchSemaphore(value: 0), (entered, enters) = AsyncStream<Void>.makeStream()
        session.loadPause = .zero
        let busy = Task.detached {
            try await vault.transaction { state in
                state.receive("Held", from: a, at: 901)
                enters.yield()
                _ = holding.wait(timeout: .now() + 5)
            }
        }
        for await _ in entered { break }
        let burst = (0..<19).map { index in
            Task { try await vault.transaction { $0.receive("\(index)", from: a, at: 902) } }
        }
        for _ in 0..<50 { await Task.yield() }
        holding.signal()
        try await busy.value
        for commit in burst { try await commit.value }
        try await wait("showed them all") { unread(a) == 21 }
        XCTAssertLessThanOrEqual(loads(a) - before, 2)
    }

    /// Entering a chat asks for everything, and so can whoever entered it.
    func testWhoeverAsksTogetherGetsOneLoad() async throws {
        let before = loads(a), session = session!
        let asked = (0..<3).map { _ in Task { await session.refresh() } }
        for task in asked { await task.value }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(loads(a) - before, 1)
    }

    // MARK: On the icon

    /// From now on the number goes there.
    private func home() async throws -> AlertsTests.HomeScreen {
        let home = AlertsTests.HomeScreen(), names = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: names) }
        session.alerts = Alerts(center: home.center, file: names)
        await session.refresh()
        return home
    }

    /// What the tab says, if it says anything.
    private var tab: String? {
        func bar(in view: UIView) -> UITabBar? { view as? UITabBar ?? view.subviews.lazy.compactMap { bar(in: $0) }.first }
        return window.flatMap { bar(in: $0) }?.items?.first?.badgeValue
    }

    /// The notification extension stores what it received in the same way.
    func testTheIconAndTheTabFollowASecondVault() async throws {
        let extensions = try Vault(location: location, recovers: false), a = a, home = try await home()
        XCTAssertEqual(home.badges, [2])
        try show(HomeView(), session)
        try await wait("showed the number") { tab == "2" }
        try await extensions.transaction { $0.receive("Second", from: a, at: 901) }
        try await wait("counted it") { home.badges == [2, 3] }
        try await wait("showed it on the tab") { tab == "3" }
        // Another change, and the same number.
        try await extensions.transaction { $0.friendNames = [a: "Avery"] }
        try await wait("showed the name") { session.friend(a)?.name == "Avery" }
        XCTAssertEqual(home.badges, [2, 3])
        try await extensions.transaction { $0.contacts[a]?.changed = true }
        try await wait("left out someone in doubt") { home.badges == [2, 3, 1] }
        try await wait("left them out on the tab") { tab == "1" }
        try await extensions.transaction { state in
            for id in state.history.keys { state.history[id]?.seenAt = Date(timeIntervalSince1970: 990) }
        }
        try await wait("took the number away") { home.badges == [2, 3, 1, 0] }
        try await wait("took it from the tab") { tab == nil }
        XCTAssertNil(session.syncing)
    }

    func testAfterLeavingOnlyTheReturnCounts() async throws {
        let extensions = try Vault(location: location, recovers: false), a = a, home = try await home()
        session.setActive(false)
        session.leave()
        try await extensions.transaction { $0.receive("Second", from: a, at: 901) }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(home.badges, [2])
        session.setActive(true)
        try await wait("counted it on the return") { home.badges == [2, 3] }
        // A push can have given the icon another number meanwhile, so the same one is no reason to be silent.
        session.setActive(false)
        session.leave()
        session.setActive(true)
        try await wait("gave the icon its number again") { home.badges == [2, 3, 3] }
    }

    /// The app still has the relay then, so a push leaves the number to it. The icon can be the next thing that is seen.
    func testTheIconCountsWhatIsStoredBehindTheCover() async throws {
        let a = a, home = try await home(), vault = vault!
        session.loadPause = .seconds(10)
        try await vault.transaction { $0.receive("Second", from: a, at: 901) }
        try await wait("counted it") { home.badges == [2, 3] }
        // This one waits for the next load, which the cover comes before.
        let changes = vault.changes()
        try await vault.transaction { $0.receive("Third", from: a, at: 902) }
        for await _ in changes { break }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(home.badges, [2, 3])
        let before = session.loads
        session.setActive(false)
        try await wait("counted what no load has shown") { home.badges == [2, 3, 4] }
        try await vault.transaction { $0.receive("Fourth", from: a, at: 903) }
        try await wait("counted what came later") { home.badges == [2, 3, 4, 5] }
        XCTAssertEqual(session.loads, before)
        XCTAssertEqual(unread(a), 2, "Nothing changes on the screen")
        XCTAssertEqual(session.inbox.unread, 3)
        // Whatever else the app hears from iOS meanwhile, what is on the screen is no news for the icon.
        session.alerts?.received(Data([1]))
        XCTAssertEqual(home.badges, [2, 3, 4, 5])
        session.setActive(true)
        try await wait("showed them on the return") { session.inbox.unread == 5 }
        XCTAssertEqual(home.badges.last, 5)
    }

    func testTheNumberIsTheSameForASessionThatIsMadeAgain() async throws {
        let a = a, before = try await home()
        try await vault.transaction { state in
            state.receive("Second", from: a, at: 901)
            state.contacts[a]?.changed = true
            state.receive("Third", from: a, at: 902)
        }
        try await wait("left out someone in doubt") { before.badges == [2, 1] }
        session.leave()
        vault = try Vault(location: location, moving: nil)
        let relay = try Relay(base: URL(string: "https://fixture.invalid")!) { _ in throw Relay.Failure.invalidEndpoint }
        session = Session(vault: vault, relay: relay, camera: Camera(), wall: { [unowned self] in wall() })
        session.active = true
        let after = try await home()
        XCTAssertEqual(after.badges, [1])
        XCTAssertEqual(session.inbox.unread, 1)
    }

    // MARK: What ends

    func testATextEndsOnTimeWithoutAPoll() async throws {
        let a = a, start = Date(timeIntervalSince1970: 1_000), began = ContinuousClock.now
        func passed() -> TimeInterval { (ContinuousClock.now - began) / .seconds(1) }
        wall = { start + passed() }
        try await open(a)
        try await vault.transaction { state in
            state.receive("Short", from: a, at: 901, lasting: .fiveMinutes)
            // Read 298 seconds ago.
            for (id, item) in state.history where item.content == .text("Short") {
                state.history[id]?.seenAt = Date(timeIntervalSince1970: 702)
            }
        }
        try await wait("showed the text") { texts(a) == [.text("First"), .text("Short")] }
        XCTAssertLessThan(passed(), 2)
        let left = expectation(description: "The chat was drawn again")
        withObservationTracking { _ = session.thread(for: a) } onChange: { left.fulfill() }
        await fulfillment(of: [left], timeout: 10)
        XCTAssertGreaterThanOrEqual(passed(), 2)
        try await wait("took the text away") { texts(a) == [.text("First")] }
        let stored = try await vault.inspect { state, _ in state.history.values.map(\.content) }
        XCTAssertFalse(stored.contains(.text("Short")))
    }

    func testTheNextEndIsTheEarliestThatAnyoneSees() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        func ends(_ body: (inout LocalState) -> Void) -> TimeInterval? {
            var state = LocalState()
            body(&state)
            return state.nextEnd(after: now)?.timeIntervalSince1970
        }
        XCTAssertNil(ends { _ in })
        func story(until end: Int64) -> Story {
            Story(asset: UUID(), author: a, message: UUID(), issuedAt: 900_000, expiresAt: end * 1_000, manifest: VideoManifest(parts: []),
                  key: Data(), content: StoryContent(media: .photo, preview: Data([1])))
        }
        func read(_ state: inout LocalState, at second: TimeInterval) {
            let id = UUID()
            state.record(.text("Read"), id: id, peer: a, issuedAt: 1_000, outgoing: false,
                         policy: ChatPolicy(duration: .fiveMinutes, revision: 0, author: nil))
            state.history[id]?.seenAt = Date(timeIntervalSince1970: second)
        }
        XCTAssertNil(ends { $0.receive("Unread", from: a, at: 900) })
        XCTAssertEqual(ends { read(&$0, at: 800); read(&$0, at: 750) }, 1_050)
        XCTAssertEqual(ends { read(&$0, at: 800); read(&$0, at: 600); $0.stories[UUID()] = story(until: 1_020) }, 1_020)
        // What has ended doesn't end again.
        XCTAssertNil(ends { read(&$0, at: 700); $0.stories[UUID()] = story(until: 1_000) })
        XCTAssertNil(ends { $0.receipts[.delivery(sender: a, id: UUID())] = 1_010_000 })
        let me = Card(id: me, identityKey: Data()), other = Card(id: b, identityKey: Data())
        let request = PendingFriendRequest(id: UUID(), inviteID: UUID(), issuer: me, requester: other, peerGeneration: UUID(),
                                           challengeDigest: Data(), issuedAt: 900_000, expiresAt: 1_030_000, name: "Avery")
        XCTAssertEqual(ends { $0.pendingFriendRequests = [request.id: request] }, 1_030)
        let invite = FriendInvite(id: UUID(), issuer: me, challengeDigest: Data(), issuedAt: 900_000, expiresAt: 1_040_000, label: nil)
        XCTAssertEqual(ends { $0.friendInvites = [invite.id: invite] }, 1_040)
    }

    // MARK: What can go wrong

    func testAFailedLoadKeepsTheScreen() async throws {
        let a = a, b = b
        try await open(a)
        session.message(for: a).wrappedValue = "A draft"
        // There is room for these two, but not for the load: it finds that one of them has ended, and has to store that.
        disk.room.withLock { $0 = [true, false] }
        try await vault.transaction { state in
            state.receive("Second", from: b, at: 901)
            state.receive("Short", from: a, at: 902, lasting: .fiveMinutes)
            for (id, item) in state.history where item.content == .text("Short") {
                state.history[id]?.seenAt = Date(timeIntervalSince1970: 690)
            }
        }
        try await wait("said so") { session.alert != nil }
        XCTAssertEqual(session.alert, "Unlock this iPhone and check available storage, then try again.")
        XCTAssertTrue(session.isViewing(a))
        XCTAssertEqual(texts(a), [.text("First")])
        XCTAssertEqual(session.message(for: a).wrappedValue, "A draft")
        XCTAssertEqual(session.inbox.friends.count, 2)
        XCTAssertEqual(unread(b), 1)

        // The next change is about someone else, and takes along what is still owed.
        session.alert = nil
        try await vault.transaction { $0.receive("Third", from: a, at: 903) }
        try await wait("showed the next text") { texts(a) == [.text("First"), .text("Third")] }
        try await wait("showed the one it owed") { unread(b) == 2 }
        XCTAssertNil(session.alert)
    }

    /// iOS ends an app that is suspended while it holds a lock on the store.
    func testNothingIsLoadedWhileTheAppIsInactive() async throws {
        let a = a, before = session.loads
        session.setActive(false)
        try await vault.transaction { $0.receive("Second", from: a, at: 901) }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(session.loads, before)
        XCTAssertEqual(unread(a), 1)
        session.setActive(true)
        try await wait("showed it on return") { unread(a) == 2 }
    }

    /// A load that was for another screen is thrown away. What it was about isn't.
    func testLeavingAChatLosesNoNews() async throws {
        let a = a, b = b, stored = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        session.loadPause = .zero
        try await open(a)
        let changes = vault.changes()
        let arrival = occupy(until: stored) { $0.receive("Second", from: b, at: 901) }
        for await _ in arrival.entered { break }
        // This one is next, so the load that the arrival sets off has to wait behind it.
        let other = occupy(until: release)
        try await Task.sleep(for: .milliseconds(200))
        stored.signal()
        try await arrival.busy.value
        for await _ in changes { break }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(unread(b), 1, "The load is still waiting")
        session.path = []
        release.signal()
        try await other.busy.value
        try await wait("showed the text") { unread(b) == 2 }
    }

    /// The end of a snap is the end of what a load was for. If that load fails, it says nothing, and somebody has to try again.
    func testALoadThatFailsUnseenIsTriedAgain() async throws {
        let b = b, release = DispatchSemaphore(value: 0)
        func latest() -> Date? { session.inbox.activity[b]?.sent }
        session.loadPause = .zero
        try await vault.transaction { state in
            state.receive("Short", from: b, at: 901, lasting: .fiveMinutes)
            for (id, item) in state.history where item.content == .text("Short") {
                state.history[id]?.seenAt = Date(timeIntervalSince1970: 800)
            }
        }
        try await wait("showed the text") { latest() == Date(timeIntervalSince1970: 901) }
        wall = { Date(timeIntervalSince1970: 1_101) }
        let other = occupy(until: release)
        for await _ in other.entered { break }
        let loading = Task { await session.refresh() }
        try await Task.sleep(for: .milliseconds(200))
        // The load has to store that the text has ended.
        disk.room.withLock { $0 = [false] }
        session.viewer.leaveConversation(keepingReplays: true)
        release.signal()
        try await other.busy.value
        await loading.value
        try await wait("took the text away") { latest() == Date(timeIntervalSince1970: 900) }
        XCTAssertNil(session.alert)
    }

    /// The vault ends a view before it stores why. If it can't store that, it has nothing to say.
    func testAViewThatEndedForNothingComesBack() async throws {
        let a = a, group = UUID(), people = [me, a, b].map { GroupMember(card: Card(id: $0, identityKey: Data()), period: UUID()) }
        func fail(_ change: @Sendable (inout LocalState) -> Void) async {
            disk.room.withLock { $0 = [false] }
            do {
                try await vault.transaction { change(&$0) }
                XCTFail("There was room")
            } catch {}
        }
        try await open(a)
        await fail { $0.suspend(a) }
        XCTAssertEqual(texts(a), [])
        try await wait("opened the chat again") { texts(a) == [.text("First")] }

        try await vault.transaction { state in
            let roster = GroupAudience(id: group, revision: 1, members: people, policy: .initial)
            state.groups[group] = GroupState(title: "Club", creator: people[0].id, roster: roster)
        }
        session.path = [.groupDetails(group)]
        try await wait("opened the group") { session.destination(for: group) != nil }
        await fail { $0.groups[group] = nil }
        XCTAssertNil(session.destination(for: group))
        try await wait("opened the group again") { session.destination(for: group) != nil }
        XCTAssertNil(session.alert)
    }

    // MARK: On the screens

    private var spoken: [Spoken.Element] { window.map { Spoken.elements(in: $0) } ?? [] }
    private func says(_ label: String, enabled: Bool = true) -> Bool {
        spoken.contains { $0.label == label && $0.isEnabled == enabled }
    }

    private func show(_ page: some View, _ session: Session) throws {
        Spoken.start()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: page.environment(session))
        window.makeKeyAndVisible()
        self.window = window
    }

    private func press(_ label: String, line: UInt = #line) throws {
        XCTAssertTrue(Spoken.press(label, in: try XCTUnwrap(window)), line: line)
    }

    private func confirm(_ label: String, line: UInt = #line) async throws {
        try await Spoken.confirm(label, in: try XCTUnwrap(window), line: line)
    }

    /// Four phones, the first of which is everyone's friend. They are gone after the test.
    private func phones() async throws -> (GroupPhone, GroupPhone, GroupPhone, GroupPhone) {
        let ids = (0..<4).map { _ in UUID() }
        addTeardownBlock {
            for id in ids {
                DeviceKey(account: id.uuidString).rollbackCreation()
                try? FileManager.default.removeItem(at: StoreLocation.namespace(id).directory)
            }
        }
        return try await GroupMailbox().phones(ids)
    }

    private func session(of phone: GroupPhone) async -> Session {
        let session = Session(vault: phone.vault, relay: phone.relay, camera: Camera())
        session.active = true
        await session.refresh()
        addTeardownBlock { @MainActor in session.leave() }
        return session
    }

    /// Whoever pressed a button waits for the row to go, not only for the commit.
    private func assertGoes(_ button: String, line: UInt = #line) async throws {
        var waits = false, free = false
        try press(button, line: line)
        try await wait("took it away", line: line) {
            waits = waits || says(button, enabled: false)
            free = free || waits && says(button)
            return !says(button) && !says(button, enabled: false)
        }
        XCTAssertFalse(free, "It could be pressed again", line: line)
    }

    func testADecidedRequestIsGoneBeforeAnotherTap() async throws {
        struct Page: View {
            @Environment(Session.self) private var session
            var body: some View { List { FriendRequestsView(requests: session.inbox.requests) } }
        }
        let (_, b, c, _) = try await phones(), now = Int64(Date().timeIntervalSince1970 * 1000)
        for phone in [b, c] { try await phone.vault.transaction { try $0.setUsername("Sam", now: now) } }
        let link = try await Pairing(vault: b.vault, relay: b.relay).issueLink(now: now)
        let asking = Pairing(vault: c.vault, relay: c.relay)
        try await asking.request(asking.previewLink(link, now: now))
        let asked = try await c.state(), request = try XCTUnwrap(asked.friendOutbox.values.first)
        try await b.vault.transaction { state in
            _ = try state.receiveFriendControl(request.packet, from: c.id, delivery: request.deliveryID,
                                               expiry: request.expiresAt, now: now)
        }
        let session = await session(of: b)
        XCTAssertEqual(session.inbox.requests.incoming.count, 1)
        // The load that this sets off is the last one for a while.
        session.loadPause = .seconds(10)
        try await b.vault.transaction { $0.defaultReaction = "👍" }
        try await wait("showed the reaction") { session.inbox.defaultReaction == "👍" }
        try show(Page(), session)
        try await wait("showed the buttons") { says("Approve") && says("Decline") }
        try await assertGoes("Decline")
        XCTAssertNil(session.alert)
    }

    func testACancelledLinkIsGoneBeforeAnotherTap() async throws {
        let invite = FriendInvite(id: UUID(), issuer: Card(id: me, identityKey: Data()), challengeDigest: Data(),
                                  issuedAt: 900_000, expiresAt: 2_000_000, label: "Avery")
        session.loadPause = .seconds(10)
        try await vault.transaction { $0.friendInvites = [invite.id: invite] }
        try await wait("showed the link") { session.inbox.requests.invites.count == 1 }
        try show(FriendLinkView(), session)
        try await wait("showed the button") { says("Cancel link") }
        try await assertGoes("Cancel link")
        XCTAssertNil(session.alert)
    }

    func testAClosedGroupIsArchivedOnceTheWaitIsOver() async throws {
        let (phone, b, c, _) = try await phones()
        let group = try await phone.service.create(title: "Club", peers: [b.id, c.id])
        let session = await session(of: phone)
        session.path = [.groupDetails(group)]
        try show(GroupDetailsView(id: group), session)
        try await wait("showed the button") { says("Close Group") && session.syncing == nil }
        try await Task.sleep(for: .milliseconds(300))
        // The load that shows the change on its way is the last one for a while.
        session.loadPause = .seconds(10)
        var lost = false
        try await confirm("Close Group")
        try await wait("closed it") {
            lost = lost || !says("Club") || says("Try Again")
            return says("Archived Group")
        }
        XCTAssertFalse(lost, "The page was empty for a moment, or offered to try again")
        XCTAssertNil(session.alert)
    }

    /// They have left the group before the page goes, and it slides away for a moment.
    func testThePageOfSomeoneRemovedShowsThemToTheEnd() async throws {
        let (phone, b, c, _) = try await phones()
        let group = try await phone.service.create(title: "Club", peers: [b.id, c.id])
        // Only the group knows them.
        try await phone.vault.transaction { $0.contacts[c.id]?.isFriend = false }
        let session = await session(of: phone)
        session.path = [.groupDetails(group), .member(group: group, peer: c.id)]
        try show(ProfileView(id: c.id, group: group), session)
        try await wait("showed the button") { says("Remove from Group") && session.syncing == nil }
        let name = try XCTUnwrap(session.details(for: group)?.members.first { $0.id == c.id }?.name)
        var lost = false
        func watch() { lost = lost || spoken.contains { $0.label.contains("Not Available") } }
        try await confirm("Remove from Group")
        try await wait("went back") {
            watch()
            return session.path == [.groupDetails(group)]
        }
        try await wait("took them out of the group") {
            watch()
            return session.details(for: group)?.members.contains { $0.id == c.id } == false
        }
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(10))
            watch()
        }
        XCTAssertFalse(lost)
        XCTAssertTrue(says(name), "\(spoken.map(\.label))")
        XCTAssertNil(session.alert)
    }

    /// Nothing is stored while the minutes pass, so nothing else draws these again.
    func testWhatIsSaidAboutTimeStaysTrue() async throws {
        let a = a, now = Date.now
        wall = { .now }
        try await vault.transaction { state in
            state.receive("Short", from: a, at: 901, lasting: .fiveMinutes)
            for (id, item) in state.history where item.content == .text("Short") {
                state.history[id]?.seenAt = now.addingTimeInterval(-147) // In 3 seconds it is half way.
            }
        }
        try await open(a)
        try await wait("showed the text") { texts(a).contains(.text("Short")) }
        let item = try XCTUnwrap(session.thread(for: a).first { $0.content == .text("Short") })
        try show(MessageRow(item: item).environment(ThreadControls()), session)
        func value() -> String { spoken.first { $0.label == "Short" }?.value ?? "" }
        try await wait("said how long it stays") { value().hasSuffix("Disappears in 3 minutes") }
        try await wait("said that it is less") { value().hasSuffix("Disappears in 2 minutes") }

        let viewer = Story.Viewer(peer: a, watched: .now.addingTimeInterval(-57), hearted: false)
        let story = StoryShelf.Item(id: ItemReference(author: me, message: UUID()), posted: now, ends: now.addingTimeInterval(86_400),
                                    isPhoto: true, preview: Data(), seen: true, hearted: false, delivery: .sent, viewers: [viewer])
        try show(StoryViewersView(item: story), session)
        try await wait("said when it was seen") { spoken.contains { $0.label.hasSuffix(", now") } }
        try await wait("said that a minute has passed") { spoken.contains { $0.label.hasSuffix(", 1m") } }
    }

    /// The vault has an account before the relay has agreed to it, and the session hears of it at once.
    func testSetupLooksTheSameWhileItRuns() async throws {
        let namespace = UUID(), vault = try Vault(namespace: namespace)
        defer {
            DeviceKey(account: namespace.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: StoreLocation.namespace(namespace).directory)
        }
        let (asked, asks) = AsyncStream<Void>.makeStream(), (released, releases) = AsyncStream<Void>.makeStream()
        let relay = try Relay(base: URL(string: "https://fixture.invalid")!) { _ in
            asks.yield()
            for await _ in released { break }
            throw URLError(.notConnectedToInternet)
        }
        let session = Session(vault: vault, relay: relay, camera: Camera())
        session.active = true
        await session.refresh()
        try show(SetupView(), session)
        let window = try XCTUnwrap(window)
        func field(in view: UIView) -> UITextField? {
            view as? UITextField ?? view.subviews.lazy.compactMap { field(in: $0) }.first
        }
        try await wait("showed the button") { says("Get Started", enabled: false) }
        try await wait("showed the field") { field(in: window) != nil }
        let name = try XCTUnwrap(field(in: window))
        name.becomeFirstResponder()
        name.insertText("Morgan")
        try await wait("took the name") { says("Get Started") }
        try press("Get Started")
        for await _ in asked { break }
        try await wait("heard of the account") { session.inbox.enrollmentPending }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(says("Welcome to Mirage"))
        XCTAssertFalse(says("Finish Setup"))
        releases.yield()
        try await wait("offered to try again") { says("Finish Setup") && says("Retry Setup") }
        session.leave()
    }

    func testRowsWorkedOutAgainAreTheSameAsAllOfThem() async throws {
        let (phone, b, c, _) = try await phones()
        let group = try await phone.service.create(title: "Club", peers: [b.id, c.id])
        for other in [b, c] { try await other.service.refresh() }
        let old = try await phone.state(), now = Date()
        _ = try await phone.exchange.sendGroup(.text("All"), expected: XCTUnwrap(old.groups[group]).roster)
        var new = try await phone.state()
        new.receive("Hello", from: b.id, at: 901)
        new.receive("Hello", from: c.id, at: 902)
        new.reactionChats = [b.id: ConversationID.group(group).rowKey()]
        func described(_ inbox: Inbox) -> [String] {
            inbox.friends.map { "\($0)" } + inbox.groups.sorted { $0.title < $1.title }.map { "\($0)" }
                + [b.id, c.id].map { "\(String(describing: inbox.activity[$0])) \(inbox.blockedCopies[$0]?.count ?? 0)" }
                + ["\(String(describing: inbox.groupActivity[group]))", "\(inbox.reactionChats)", "\(inbox.unread)"]
        }
        let all: Set<ConversationID> = [.direct(b.id), .direct(c.id), .group(group)]
        let updated = Inbox(old, now: now).updating(all, from: new, now: now)
        XCTAssertEqual(described(updated), described(Inbox(new, now: now)))
        XCTAssertEqual(updated.friends.first?.id, c.id)
        XCTAssertNotNil(updated.groups.first?.activity)
        XCTAssertEqual(updated.unread, 2)
        // And back, when the last message is gone.
        XCTAssertEqual(described(updated.updating(all, from: old, now: now)), described(Inbox(old, now: now)))
    }
}

private extension LocalState {
    mutating func receive(_ text: String, from peer: UUID, at second: Int64, lasting duration: ChatDuration = .oneDay) {
        record(.text(text), id: UUID(), peer: peer, issuedAt: second * 1_000, outgoing: false,
               policy: ChatPolicy(duration: duration, revision: 0, author: nil))
    }
}

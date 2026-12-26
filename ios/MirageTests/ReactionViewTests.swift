import SwiftUI
import XCTest
@testable import Mirage

/// The state behind the reaction bar, the counts and the list of people.
@MainActor
final class ReactionViewTests: XCTestCase {
    private let namespace = UUID()

    override func tearDown() async throws {
        DeviceKey(account: namespace.uuidString).rollbackCreation()
        try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: namespace.uuidString))
    }

    private func item(_ reactions: [UUID: String?] = [:], content: ChatItem.Content = .text("Hello"),
                      expiry: Date? = nil, status: SendStatus? = nil) -> ChatItem {
        var item = ChatItem(id: UUID(), peer: UUID(), issuedAt: 0, content: content, policy: .initial,
                            temporaryExpiry: expiry, status: status, directAuthor: UUID())
        item.directMessage = UUID()
        item.reactions = reactions.mapValues { Reaction(emoji: $0, revision: 1) }
        return item
    }

    // MARK: Counts

    func testCountsAreOrderedAndNameYourOwn() throws {
        let me = UUID()
        var reactions: [UUID: String?] = [me: "👍"]
        XCTAssertEqual(ReactionSummary(item(reactions), me: me)?.label, "👍, 1 reaction, including yours")
        for emoji in ["😂", "😂", "🔥", "❤️", "🌮", "🎂", "🎂"] { reactions[UUID()] = emoji }
        reactions[UUID()] = .some(nil)
        let summary = try XCTUnwrap(ReactionSummary(item(reactions), me: me))
        XCTAssertEqual(summary.shown.map(\.emoji), ["😂", "🎂", "❤️", "👍"])
        XCTAssertEqual(summary.shown.map(\.people), [2, 2, 1, 1])
        XCTAssertEqual(summary.shown.map(\.mine), [false, false, false, true])
        XCTAssertEqual(summary.more, 2)
        XCTAssertEqual(summary.label, "😂, 2 reactions. 🎂, 2 reactions. ❤️, 1 reaction. 👍, 1 reaction, including yours. 2 more emoji")
    }

    func testRemovedReactionsAreNotCounted() {
        XCTAssertNil(ReactionSummary(item(), me: nil))
        let me = UUID()
        XCTAssertNil(ReactionSummary(item([me: nil, UUID(): nil]), me: me))
        XCTAssertEqual(Reactor.list(item([me: nil]), me: me) { _ in "River" }, [])
    }

    func testEmojiThisPhoneCannotDrawIsNeverShownOrRead() throws {
        for emoji in Emoji.defaults + ["🏳️‍🌈", "👍🏽", "🇯🇵", "1️⃣", "🏴󠁧󠁢󠁳󠁣󠁴󠁿"] { XCTAssertTrue(Emoji.canDraw(emoji), emoji) }
        // Pictures that don't join, and places Unicode keeps for later emoji.
        let unknown = ["🔥\u{200D}🌮", "\u{1FAFF}", "\u{1FAFF}\u{1F3FD}"]
        for emoji in unknown {
            XCTAssertTrue(Emoji.isValid(emoji), "Can arrive from a friend")
            XCTAssertFalse(Emoji.canDraw(emoji), emoji)
        }
        let shown = item(Dictionary(uniqueKeysWithValues: unknown.map { (UUID(), $0) }))
        let summary = try XCTUnwrap(ReactionSummary(shown, me: nil))
        XCTAssertEqual(summary.counts, [.init(emoji: nil, people: 3)])
        XCTAssertEqual(summary.label, "Emoji this iPhone can’t show, 3 reactions")
        XCTAssertEqual(Reactor.list(shown, me: nil) { _ in "River" }.map(\.emoji), [nil, nil, nil])
    }

    func testPeopleAreListedByLocalNameWithYouFirst() {
        let me = UUID(), maya = UUID(), river = UUID()
        let names = [me: "Nobody", maya: "Maya Chen", river: "River"]
        let people = Reactor.list(item([river: "🔥", me: "👍", maya: "🔥"]), me: me) { names[$0]! }
        XCTAssertEqual(people.map(\.name), ["You", "Maya Chen", "River"])
        XCTAssertEqual(people.map(\.emoji), ["👍", "🔥", "🔥"])
    }

    // MARK: Which items

    func testOnlyOpenedOrDeliveredItemsTakeReactions() {
        let soon = Date() + 60
        let limited = ChatItem.Content.photo(retention: .replay, seconds: 3)
        XCTAssertTrue(item().takesReactions)
        XCTAssertFalse(item(content: .setting).takesReactions)
        XCTAssertFalse(item(status: .queued).takesReactions)
        XCTAssertTrue(item(status: .sent).takesReactions)
        var snap = item(content: limited, expiry: soon)
        XCTAssertFalse(snap.takesReactions, "Still to be opened")
        snap.seenAt = Date()
        XCTAssertTrue(snap.takesReactions)
        snap.directMessage = nil
        XCTAssertFalse(snap.takesReactions, "Saved by Build 6")
    }

    func testDeleteIsOnlyForTextsAndSavedMedia() {
        for retention in Retention.allCases {
            XCTAssertEqual(item(content: .photo(retention: retention, seconds: 3)).canDelete, retention == .saved)
            XCTAssertEqual(item(content: .video(retention: retention, playback: .once, durationMS: 1)).canDelete,
                           retention == .saved)
        }
        XCTAssertTrue(item().canDelete)
        XCTAssertFalse(item(content: .setting).canDelete)
    }

    // MARK: The bar

    func testMenuStaysOnScreenAndOffTheItemWhenItFits() {
        // The room below the title bar on iPhone 16e, with a chat bubble at the top, middle and bottom.
        let screen = CGSize(width: 390, height: 700), safe = CGRect(origin: .zero, size: screen).insetBy(dx: 8, dy: 8)
        let bar = CGSize(width: 318, height: 54), delete = CGSize(width: 160, height: 48)
        for actions in [delete, .zero] {
            for y in [-30.0, 4, 300, 640, 690] {
                for trailing in [false, true] {
                    let item = CGRect(x: trailing ? 300 : 16, y: y, width: 74, height: 44)
                    let spots = ItemMenuLayout.place(item: item, trailing: trailing, bar: bar, actions: actions, in: screen)
                    let top = CGRect(origin: spots.bar, size: bar)
                    XCTAssertTrue(safe.contains(top), "\(y)")
                    XCTAssertFalse(top.intersects(item) && y < 640, "\(y)")
                    guard actions != .zero else { continue }
                    let bottom = CGRect(origin: spots.actions, size: actions)
                    XCTAssertTrue(safe.contains(bottom), "\(y)")
                    XCTAssertFalse(bottom.intersects(top), "\(y)")
                }
            }
            // A text taller than the screen.
            let long = CGRect(x: 16, y: -200, width: 340, height: 1200)
            let spots = ItemMenuLayout.place(item: long, trailing: false, bar: bar, actions: actions, in: screen)
            XCTAssertTrue(safe.contains(CGRect(origin: spots.bar, size: bar)))
            if actions != .zero { XCTAssertTrue(safe.contains(CGRect(origin: spots.actions, size: actions))) }
        }
        // The usual order, as drawn in the design.
        let item = CGRect(x: 16, y: 300, width: 74, height: 44)
        let spots = ItemMenuLayout.place(item: item, trailing: false, bar: bar, actions: delete, in: screen)
        XCTAssertEqual(spots.bar, CGPoint(x: 16, y: 238))
        XCTAssertEqual(spots.actions, CGPoint(x: 16, y: 352))
    }

    func testMenuCoversTheConversation() {
        let controls = ThreadControls()
        XCTAssertFalse(controls.covered)
        controls.menu = .init(id: UUID(), support: .ready)
        XCTAssertTrue(controls.covered, "Nothing is read behind the menu")
        controls.menu = nil
        controls.picking = UUID()
        XCTAssertTrue(controls.covered)
        controls.picking = nil
        controls.reactors = UUID()
        XCTAssertTrue(controls.covered)
    }

    // The lazy list would drop the held row, and with it the menu.
    func testAnOpenMenuHoldsTheListStillUntilItCloses() {
        let controls = ThreadControls()
        XCTAssertTrue(controls.follow(), "At the end")
        XCTAssertFalse(controls.catchUp(), "Nothing was missed")
        controls.menu = .init(id: UUID(), support: .ready)
        XCTAssertFalse(controls.follow())
        // Lifting the finger that opened the menu ends a scroll phase, now above the new messages.
        controls.scrolled(moving: false, distance: 400)
        controls.menu = nil
        XCTAssertTrue(controls.catchUp())
        XCTAssertFalse(controls.catchUp(), "Once")
        XCTAssertTrue(controls.follow())

        // Someone reading further up stays there.
        controls.scrolled(moving: true, distance: 0)
        controls.scrolled(moving: false, distance: 400)
        controls.menu = .init(id: UUID(), support: .ready)
        XCTAssertFalse(controls.follow())
        controls.menu = nil
        XCTAssertFalse(controls.catchUp())
        XCTAssertFalse(controls.follow())
        controls.scrolled(moving: false, distance: 59)
        XCTAssertTrue(controls.follow())
    }

    private struct Rows: View {
        let controls: ThreadControls
        let ids: [UUID]

        var body: some View {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack {
                        ForEach(ids, id: \.self) { id in
                            Color.red.frame(height: 100)
                                .anchorPreference(key: ItemMenuAnchor.self, value: .bounds) { controls.menu?.id == id ? $0 : nil }
                        }
                    }
                }
                .onChange(of: controls.picking) { _, id in if let id { proxy.scrollTo(id, anchor: .bottom) } }
            }
            .modifier(ItemMenuHost(controls: controls) { _, _ in Text("Menu") })
        }
    }

    func testMenuClosesWhenItsRowGoesAway() async throws {
        let controls = ThreadControls(), ids = (0..<200).map { _ in UUID() }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: Rows(controls: controls, ids: ids))
        window.isHidden = false
        defer { window.isHidden = true }
        func closes() async throws -> Bool {
            for _ in 0..<100 where controls.menu != nil { try await Task.sleep(for: .milliseconds(20)) }
            return controls.menu == nil
        }
        try await Task.sleep(for: .milliseconds(200))
        controls.menu = .init(id: ids[1], support: .ready)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNotNil(controls.menu, "Its row is on screen")
        controls.picking = ids[199]
        let dropped = try await closes()
        XCTAssertTrue(dropped)
        // The row went away while the menu was being prepared.
        controls.menu = .init(id: ids[1], support: .ready)
        let missing = try await closes()
        XCTAssertTrue(missing)
    }

    func testHavingReactionsNeedsNoDrawing() {
        XCTAssertFalse(item().hasReactions)
        XCTAssertFalse(item([UUID(): nil]).hasReactions)
        XCTAssertTrue(item([UUID(): nil, UUID(): "👍"]).hasReactions)
    }

    // MARK: A conversation

    private func open(_ scenario: SyntheticScenario) async throws -> (Session, ConversationID) {
        let session = try await scenario.session(namespace: namespace)
        session.active = true // Without a sync.
        await session.refresh()
        let thread: ConversationID = if let group = session.inbox.groups.first { .group(group.id) }
            else { .direct(try XCTUnwrap(session.inbox.friends.first).id) }
        session.path = [.conversation(thread)]
        await session.refresh()
        XCTAssertTrue(session.isViewing(thread))
        return (session, thread)
    }

    func testReactingChangesOnlyTheReaction() async throws {
        for scenario in [SyntheticScenario.reactions, .groupReactions] {
            let (session, thread) = try await open(scenario)
            let me = try XCTUnwrap(session.inbox.card).id
            let before = session.thread(for: thread)
            let activity = Inbox.activity(session.inbox, thread)
            let target = try XCTUnwrap(before.first { $0.takesReactions && $0.isUnread })
            var support = await session.reactionSupport(for: target.id)
            XCTAssertEqual(support, .ready)
            func mine() -> String? { session.thread(for: thread).first { $0.id == target.id }?.reaction(of: me) }
            await session.react("🌮", to: target.id)
            // The chat hears of it from the store.
            for _ in 0..<500 where mine() != "🌮" { try await Task.sleep(for: .milliseconds(10)) }
            var after = session.thread(for: thread)
            XCTAssertEqual(after.map(\.id), before.map(\.id))
            XCTAssertEqual(after.filter(\.isUnread).map(\.id), before.filter(\.isUnread).map(\.id))
            XCTAssertEqual(mine(), "🌮")
            XCTAssertEqual(Inbox.activity(session.inbox, thread), activity)
            XCTAssertNil(session.alert)
            await session.react(nil, to: target.id)
            for _ in 0..<500 where mine() != nil { try await Task.sleep(for: .milliseconds(10)) }
            after = session.thread(for: thread)
            XCTAssertEqual(after.map(\.id), before.map(\.id))
            XCTAssertNil(mine())

            // An unopened snap stays closed and can't be reacted to.
            if let snap = before.first(where: { $0.temporaryExpiry != nil && $0.isUnread }) {
                support = await session.reactionSupport(for: snap.id)
                XCTAssertEqual(support, .unavailable)
                await session.react("👍", to: snap.id)
                let kept = try XCTUnwrap(session.thread(for: thread).first { $0.id == snap.id })
                XCTAssertTrue(kept.isUnread)
                XCTAssertNil(kept.reaction(of: me))
                XCTAssertNotNil(session.alert)
            } else { XCTFail("No unopened snap") }
            session.leave()
            try await tearDown()
        }
    }

    func testFriendsWithoutBuild7AreAskedToUpdate() async throws {
        for scenario in [SyntheticScenario.reactions, .groupReactions] {
            let (session, thread) = try await open(scenario)
            try await session.pairing.vault.transaction { $0.build7Peers = nil }
            let text = try XCTUnwrap(session.thread(for: thread).first { $0.takesReactions })
            let support = await session.reactionSupport(for: text.id)
            XCTAssertEqual(support, .needsUpdate)
            session.leave()
            try await tearDown()
        }
    }
}

private extension Inbox {
    static func activity(_ inbox: Inbox, _ thread: ConversationID) -> [String] {
        let activity = switch thread {
        case .direct(let id): inbox.activity[id]
        case .group(let id): inbox.groupActivity[id]
        }
        return [activity?.label ?? "", "\(activity?.unread ?? -1)", "\(activity?.sent ?? .distantPast)"]
    }
}

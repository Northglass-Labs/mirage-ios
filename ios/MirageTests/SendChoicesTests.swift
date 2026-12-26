import SwiftUI
import Synchronization
import UIKit
import XCTest
@testable import Mirage

@MainActor
final class SendChoicesTests: XCTestCase {
    private let namespace = UUID()
    private var session: Session?
    private var window: UIWindow?

    override func tearDown() async throws {
        session?.leave()
        session = nil
        window?.isHidden = true
        window = nil
        DeviceKey(account: namespace.uuidString).rollbackCreation()
        try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: namespace.uuidString))
    }

    private func choices(_ target: SendChoices.Target, video: Bool = false, held: Bool = false,
                         timerChanged: Bool = false) -> SendChoices {
        SendChoices(target: target, isVideo: video, holdsBoth: held, timerChanged: timerChanged)
    }

    func testAStoryHasOnlyTheLargeButton() {
        for video in [false, true] {
            let story = choices(.story, video: video)
            XCTAssertFalse(story.showsChat)
            XCTAssertFalse(story.canSendChat)
            XCTAssertTrue(story.canSendLimited)
            XCTAssertFalse(story.opensSendTo)
        }
    }

    func testWithoutATargetTheLargeButtonStandsAloneAndOpensSendTo() {
        for video in [false, true] {
            let nobody = choices(.none, video: video)
            XCTAssertFalse(nobody.showsChat)
            XCTAssertFalse(nobody.canSendChat)
            XCTAssertTrue(nobody.canSendLimited)
            XCTAssertTrue(nobody.opensSendTo)
        }
    }

    func testAFriendAndAGroupHaveBothButtons() {
        for target in [SendChoices.Target.friend, .group] {
            let both = choices(target)
            XCTAssertTrue(both.showsChat && both.canSendChat && both.canSendLimited)
            XCTAssertFalse(both.opensSendTo)
        }
    }

    func testAChangedTimerHoldsBackOnlyTheChatButton() {
        let changed = choices(.friend, video: true, timerChanged: true)
        XCTAssertTrue(changed.showsChat)
        XCTAssertFalse(changed.canSendChat)
        XCTAssertTrue(changed.canSendLimited)
    }

    func testWhatConcernsBothHoldsBackBoth() {
        for target in [SendChoices.Target.friend, .group, .story] {
            let held = choices(target, held: true)
            XCTAssertFalse(held.canSendChat)
            XCTAssertFalse(held.canSendLimited)
            XCTAssertEqual(held.showsChat, target != .story, "It stays in its place")
        }
    }

    func testOnlyAPhotoThatIsNotForAStoryHasAViewingTime() {
        for target in [SendChoices.Target.none, .friend, .group, .story] {
            XCTAssertEqual(choices(target).showsViewingTime, target != .story)
            XCTAssertFalse(choices(target, video: true).showsViewingTime)
        }
    }

    // MARK: On the screens

    private func open(_ scenario: SyntheticScenario = .capture,
                      capacity: @escaping VideoFiles.Capacity = VideoFiles.capacity) async throws -> Session {
        Spoken.start()
        let session = try await scenario.session(namespace: namespace, capacity: capacity)
        self.session = session
        session.active = true // Without a sync.
        await session.refresh()
        return session
    }

    private func photograph(_ session: Session) async throws -> Session.CaptureDraft {
        session.draft = try await Draft.prepare(SyntheticScenario.jpeg(), framing: CGSize(width: 402, height: 874))
        return try XCTUnwrap(session.review)
    }

    private func show(_ page: some View, _ session: Session) throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: page.environment(session))
        window.makeKeyAndVisible()
        self.window = window
    }

    private var spoken: [Spoken.Element] { window.map { Spoken.elements(in: $0) } ?? [] }

    private func wait(_ reason: String, file: StaticString = #filePath, line: UInt = #line, until done: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(10)
        while !done() {
            guard ContinuousClock.now < end else {
                XCTFail("Timed out: \(reason). \(spoken.map(\.label))", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Once it is there and can be tapped. A row of the list says more than its name.
    private func press(_ name: String, line: UInt = #line) async throws {
        let window = try XCTUnwrap(window)
        func label() -> String? {
            spoken.last { ($0.label == name || $0.label.hasPrefix("\(name), ")) && $0.isEnabled }?.label
        }
        try await wait(name, line: line) { label() != nil }
        XCTAssertTrue(Spoken.press(try XCTUnwrap(label()), in: window), name, line: line)
    }

    private func sends() -> [Spoken.Element] { spoken.filter { $0.label.hasPrefix("Send ") } }

    /// The page and what is over it.
    private func shown() -> [UIViewController] {
        Array(sequence(first: window?.rootViewController) { $0?.presentedViewController }.prefix { $0 != nil }.compactMap(\.self))
    }

    /// From the camera page, up to the bar that sends.
    private func mark(_ name: String, in session: Session, line: UInt = #line) async throws {
        try show(RootView(session: session), session)
        try await press("Send To", line: line)
        try await wait("the list", line: line) { shown().count == 2 }
        try await press(name, line: line)
        try await wait("the bar", line: line) { spoken.contains { $0.label == "To: \(name)" } }
    }

    /// Over the page itself, once the list is gone, and it waits for its OK.
    private func assertAlertAfterTheList(_ title: String, _ session: Session, line: UInt = #line) async throws {
        try await wait("the alert after the list", line: line) { shown().count == 2 && shown().last is UIAlertController }
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual((shown().last as? UIAlertController)?.title, title, line: line)
        XCTAssertEqual(session.alert?.hasPrefix(title), true, line: line)
    }

    func testInAChatEachButtonSaysWhatItSendsAndToWhom() async throws {
        let session = try await open(), friend = try XCTUnwrap(session.inbox.friends.first)
        try show(ReviewView(draft: try await photograph(session), replyTo: .direct(friend.id)), session)
        try await wait("the buttons") { sends().count == 2 }
        XCTAssertEqual(sends(), [.init(label: "Send into chat with \(friend.groupName)", value: "24 hours"),
                                 .init(label: "Send limited view to \(friend.groupName)", value: "")])
        XCTAssertTrue(spoken.contains { $0.label == "Timer" })
        XCTAssertFalse(spoken.contains { $0.label.contains("Chat timer") })
    }

    func testAStoryIsSentByTheLargeButtonAlone() async throws {
        let session = try await open(.storiesFirst)
        for fromTheList in [false, true] {
            if fromTheList { session.page = .camera } else { session.addToStory() }
            _ = try await photograph(session)
            if fromTheList {
                try await mark("My Story", in: session)
            } else {
                try show(RootView(session: session), session)
                try await wait("the button") { !sends().isEmpty }
                XCTAssertEqual(sends().map(\.label), ["Send to My Story"])
                XCTAssertFalse(spoken.contains { $0.label == "Timer" })
            }
            XCTAssertFalse(spoken.contains { $0.label.hasPrefix("Send into chat") || $0.label.hasPrefix("Send limited view") })
            try await press("Send to My Story")
            try await wait("the end of the review") { session.review == nil }
            try await wait("the end of the list") { shown().count == 1 }
            XCTAssertEqual(session.page, .stories)
            XCTAssertNil(session.alert)
            try await wait("it in My Story") { session.shelf.mine?.items.count == (fromTheList ? 2 : 1) }
            window?.isHidden = true
        }
    }

    func testSendingFromTheListClosesItAndTheReviewTogether() async throws {
        let session = try await open(), friend = try XCTUnwrap(session.inbox.friends.first)
        for (button, retention) in [("Send into chat with", Retention.saved), ("Send limited view to", .replay)] {
            session.path = []
            session.page = .camera
            _ = try await photograph(session)
            try show(RootView(session: session), session)
            try await wait("the review") { !sends().isEmpty }
            XCTAssertEqual(sends().map(\.label), ["Send To"], "It names nobody")
            try await press("Send To")
            try await wait("the list") { window?.rootViewController?.presentedViewController != nil }
            try await press(friend.groupName)
            try await wait("the bar") { spoken.contains { $0.label == "To: \(friend.groupName)" } }
            XCTAssertFalse(spoken.contains { $0.label.contains("Chat timer") })
            try await press("\(button) \(friend.groupName)")
            try await wait("the end of the review") { session.review == nil }
            try await wait("the end of the list") { window?.rootViewController?.presentedViewController == nil }
            XCTAssertEqual(session.path, [.conversation(friend.id)])
            XCTAssertNil(session.alert)
            let sent = try await session.pairing.vault.inspect { state, _ in state.history.values.map(\.content) }
            XCTAssertTrue(sent.contains(.photo(retention: retention, seconds: retention == .saved ? nil : 10)), "\(sent)")
            window?.isHidden = true
        }
    }

    func testAGroupIsSentToFromTheListAsAFriendIs() async throws {
        let session = try await open(.groupLake), group = try XCTUnwrap(session.inbox.groups.first)
        _ = try await photograph(session)
        try await mark(group.title, in: session)
        try await press("Send limited view to \(group.title)")
        try await wait("the end of the review") { session.review == nil }
        try await wait("the end of the list") { shown().count == 1 }
        XCTAssertEqual(session.path, [.conversation(.group(group.id))])
        XCTAssertNil(session.alert)
        let sent = try await session.pairing.vault.inspect { state, _ in
            state.history.values.filter { $0.outgoing && $0.conversation == .group(group.id) }.map(\.content)
        }
        XCTAssertTrue(sent.contains(.photo(retention: .replay, seconds: 10)), "\(sent)")
    }

    func testAFailureFromTheListIsShown() async throws {
        let session = try await open(), friend = try XCTUnwrap(session.inbox.friends.first)
        session.page = .camera
        _ = try await photograph(session)
        try show(RootView(session: session), session)
        try await press("Send To")
        try await press(friend.groupName)
        try await wait("the bar") { spoken.contains { $0.label == "To: \(friend.groupName)" } }
        // The other phone set another timer a moment ago.
        try await session.pairing.vault.transaction { state in
            state.contacts[friend.id]?.policy = ChatPolicy(duration: .oneHour, revision: friend.policy.revision + 1, author: friend.id)
        }
        try await press("Send into chat with \(friend.groupName)")
        try await wait("the alert") { session.alert != nil }
        XCTAssertEqual(session.alert, "The chat timer changed to 1 hour.")
        try await wait("the alert on the screen") { shown().contains { $0 is UIAlertController } }
        XCTAssertNotNil(session.review, "Nothing was sent")
        // As its OK does. The list is still there, and now knows the new timer, which nobody has confirmed yet.
        session.alert = nil
        try await wait("the end of the alert") { !shown().contains { $0 is UIAlertController } }
        try await press("Chat timer changed to 1 hour")
        try await press("Send into chat with \(friend.groupName)")
        try await wait("the end of the review") { session.review == nil }
        try await wait("the end of the list") { shown().count == 1 }
        XCTAssertNil(session.alert)
        // After the list, alerts are the app's own again.
        session.alert = "Later"
        try await wait("the next alert") { shown().contains { $0 is UIAlertController } }
    }

    // What was in review is gone, and the list with it. The words are all that is left.
    func testLosingTheMarkedGroupSaysSoAfterTheList() async throws {
        let session = try await open(.groupLake), group = try XCTUnwrap(session.inbox.groups.first)
        _ = try await photograph(session)
        try await mark(group.title, in: session)
        try await session.pairing.vault.transaction { $0.groups[group.id]?.archive() }
        await session.refresh()
        XCTAssertNil(session.review)
        try await assertAlertAfterTheList("Your group membership changed.", session)
    }

    func testAVideoThatFailsOnceItIsSealedSaysSoAfterTheList() async throws {
        let late = Mutex<(@Sendable () async throws -> Void)?>(nil)
        // The room is measured after the last look at the timer and before the clip is sealed. What changes then is
        // found only when the vault takes the clip.
        let session = try await open { url in
            if Thread.isMainThread, let change = late.withLock({ change in
                defer { change = nil }
                return change
            }) {
                let done = DispatchSemaphore(value: 0)
                Task.detached {
                    try? await change()
                    done.signal()
                }
                done.wait()
            }
            return try VideoFiles.capacity(at: url)
        }
        let friend = try XCTUnwrap(session.inbox.friends.first), vault = session.pairing.vault
        let clip = try await SyntheticScenario.movie(vault.videoFiles, quality: .hd60, audio: true)
        session.finishCapture(clip, generation: session.camera.generation)
        XCTAssertNotNil(session.videoReview)
        try await mark(friend.groupName, in: session)
        // The other phone sets another timer.
        let policy = ChatPolicy(duration: .oneHour, revision: friend.policy.revision + 1, author: friend.id)
        late.withLock { $0 = { try await vault.transaction { $0.contacts[friend.id]?.policy = policy } } }
        try await press("Send into chat with \(friend.groupName)")
        try await wait("the end of the review") { session.review == nil }
        try await assertAlertAfterTheList("The recipients or chat timer changed.", session)
    }

    func testAChangedGroupIsComparedAfterTheList() async throws {
        let session = try await open(.groupChanging), group = try XCTUnwrap(session.inbox.groups.first)
        _ = try await photograph(session)
        try await mark(group.title, in: session)
        XCTAssertEqual(session.photoReview?.recipients.count, 2)
        // The second look finds one member less.
        for _ in 0..<2 { _ = try await session.groups.refreshGroups() }
        await session.refresh()
        try await press("Group members changed. Tap to review before sending.")
        try await wait("the comparison instead of the list") {
            shown().count == 2 && !spoken.contains { $0.label == "To: \(group.title)" } && spoken.contains { $0.label == "Confirm" }
        }
        try await press("Confirm")
        try await wait("the review") { shown().count == 1 }
        XCTAssertEqual(session.photoReview?.recipients.count, 1)
        XCTAssertNotNil(session.review)
    }

    func testAChangedTimerIsAskedAboutOnlyBeforeTheChatButton() async throws {
        let session = try await open()
        for (isVideo, duration, label) in [(true, ChatDuration.oneHour, "1 hour"), (false, .sevenDays, "7 days")] {
            let friend = try XCTUnwrap(session.inbox.friends.first), old = friend.policy.duration.label
            XCTAssertNotEqual(old, label)
            if isVideo {
                let clip = try await SyntheticScenario.movie(session.pairing.vault.videoFiles, quality: .hd60, audio: true)
                session.finishCapture(clip, generation: session.camera.generation)
            } else {
                _ = try await photograph(session)
            }
            try show(ReviewView(draft: try XCTUnwrap(session.review), replyTo: .direct(friend.id)), session)
            let chat = "Send into chat with \(friend.groupName)", limited = "Send limited view to \(friend.groupName)"
            func canSend() -> [String] { sends().filter(\.isEnabled).map(\.label) }
            try await wait("the check") { canSend() == [chat, limited] }
            func notices() -> [String] { spoken.map(\.label).filter { $0.hasPrefix("Chat timer changed") } }
            XCTAssertEqual(notices(), [], "Video: \(isVideo)")
            _ = try await session.exchange.setDuration(duration, for: friend.id)
            await session.refresh()
            try await wait("the notice") { !notices().isEmpty }
            // The timer that a tap approves, not the one that the review opened with.
            let question = "Chat timer changed to \(label)"
            XCTAssertEqual(notices(), [question], "It was \(old)")
            XCTAssertEqual(canSend(), [limited])
            XCTAssertEqual(sends().count, 2)
            try await press(question)
            try await wait("the chat button") { canSend() == [chat, limited] }
            XCTAssertEqual(notices(), [])
            window?.isHidden = true
            session.discardReview()
        }
    }

    // MARK: In the chat

    /// With its bar, once that has its name.
    private func openChat(_ thread: ConversationID, titled title: String, in session: Session, line: UInt = #line) async throws {
        session.page = .chats
        session.path = [.conversation(thread)]
        await session.refresh()
        try show(RootView(session: session), session)
        try await wait("the chat", line: line) {
            spoken.contains { $0.label == title } && spoken.contains { $0.label == "Photo library" }
        }
    }

    private func speaks(_ label: String) -> Bool { spoken.contains { $0.label == label } }

    func testNoChatHasItsTimerInTheBar() async throws {
        let session = try await open(.groupLake), group = try XCTUnwrap(session.inbox.groups.first)
        let friend = try XCTUnwrap(session.inbox.friends.first(where: \.canSend))
        for (thread, title) in [(ConversationID.direct(friend.id), friend.name), (.group(group.id), group.title)] {
            try await openChat(thread, titled: title, in: session)
            XCTAssertFalse(speaks("Chat timer"), title)
            XCTAssertFalse(speaks("Set timer"), title)
            XCTAssertFalse(spoken.contains { $0.value == "24 hours" }, title)
            window?.isHidden = true
        }
    }

    // Nothing can be sent until somebody sets a new one, and only this says so.
    func testAGroupWhoseTimerCouldNotBeVerifiedAsksForANewOneInTheChat() async throws {
        let session = try await open(.groupLake), group = try XCTUnwrap(session.inbox.groups.first)
        let vault = session.pairing.vault, thread = ConversationID.group(group.id)
        try await openChat(thread, titled: group.title, in: session)
        XCTAssertFalse(speaks("Set timer"))
        // Whoever set it isn't in the group any more.
        let lost = PolicyStamp(ChatPolicy(duration: .sevenDays, revision: 1, author: UUID()))
        try await vault.transaction { $0.groups[group.id]?.pendingPolicy = lost }
        await session.refresh()
        XCTAssertEqual(session.destination(for: group.id)?.canSend, false)
        try await press("Set timer")
        try await wait("Group Details") { session.path == [.conversation(thread), .groupDetails(group.id)] }
        session.path.removeLast()
        // The page has asked the relay, which knows nothing of it.
        await session.syncing?.value
        try await vault.transaction { $0.groups[group.id]?.pendingPolicy = lost }
        await session.refresh()
        try await wait("the line") { speaks("Set timer") }
        let audience = try XCTUnwrap(session.destination(for: group.id)?.timerAudience)
        _ = try await session.exchange.sendGroup(.timer(.oneHour), expected: audience)
        await session.refresh()
        try await wait("the new one on its way") { speaks("Setting the chat timer to 1 hour") }
        XCTAssertFalse(speaks("Set timer"))
        XCTAssertFalse(speaks("Chat timer"))
    }

    // While whoever set it is still in the group, this phone can't set another one.
    func testATimerThatThisPhoneCannotSetSaysSoUnlessTheChatSaysWhy() async throws {
        let session = try await open(.groupLake), group = try XCTUnwrap(session.inbox.groups.first)
        let vault = session.pairing.vault, me = try XCTUnwrap(session.inbox.card?.id)
        try await openChat(.group(group.id), titled: group.title, in: session)
        let peer = try XCTUnwrap(session.destination(for: group.id)?.roster.members.first { $0.id != me }?.id)
        try await vault.transaction {
            $0.groups[group.id]?.pendingPolicy = PolicyStamp(ChatPolicy(duration: .sevenDays, revision: 1, author: peer))
        }
        await session.refresh()
        try await wait("the line") { spoken.contains(.init(label: "Chat timer", value: "Unavailable")) }
        XCTAssertFalse(speaks("Set timer"))
        // Its key changed, and the chat asks for that instead.
        try await vault.transaction { $0.suspend(peer) }
        await session.refresh()
        try await wait("the reason") { speaks("A safety number changed") }
        XCTAssertFalse(speaks("Chat timer"))
        XCTAssertFalse(speaks("Set timer"))
        // Nothing is sent to an archived group, with or without a timer.
        try await vault.transaction { $0.groups[group.id]?.archive() }
        await session.refresh()
        try await wait("the archive") { speaks("Archived Group") }
        XCTAssertFalse(speaks("Chat timer"))
        XCTAssertFalse(speaks("Set timer"))
    }

    /// How much wider a button in a bar is than what it shows, at each side. iOS 18 makes it larger for the finger.
    private func marginOfAButtonInABar(_ session: Session) async throws -> CGFloat {
        let label = "A button in a bar"
        try show(NavigationStack {
            Color.clear.toolbar {
                ToolbarItem(placement: .principal) {
                    Button {} label: { Color.clear.frame(width: 100, height: 44) }.accessibilityLabel(label)
                }
            }
        }, session)
        try await wait("a button in a bar") { speaks(label) }
        defer { window?.isHidden = true }
        return (try XCTUnwrap(Spoken.frame(of: label, in: XCTUnwrap(window))).width - 100) / 2
    }

    // The bar doesn't shorten a title. Only the bar of the phone that runs this is measured, with Back in it and without:
    // a folded iPhone Duo has Back at the side.
    func testALongTitleFillsTheRoomOfTheBarAndNoMore() async throws {
        let session = try await open(.groupLong), group = try XCTUnwrap(session.inbox.groups.first)
        let friend = try XCTUnwrap(session.inbox.friends.first(where: \.canSend)), name = "Maximiliana Alexandrina von Hohenberg-Lindau"
        try await session.pairing.vault.transaction { $0.friendNames?[friend.id] = name }
        await session.refresh()
        let margin = try await marginOfAButtonInABar(session)
        for (thread, title) in [(ConversationID.group(group.id), group.title), (.direct(friend.id), name)] {
            try await openChat(thread, titled: title, in: session)
            let window = try XCTUnwrap(window), edge = window.bounds.maxX - 16
            func place(_ title: String = title) -> CGRect { Spoken.frame(of: title, in: window)?.insetBy(dx: margin, dy: 0) ?? .zero }
            let back = try XCTUnwrap(Spoken.frame(of: "Back", in: window))
            try await wait("the title beside Back") { abs(place().maxX - edge) < 1 }
            XCTAssertGreaterThanOrEqual(place().minX, back.maxX, title)
            XCTAssertLessThan(place().minX, back.maxX + 16, title)
            XCTAssertEqual(spoken.count { $0.label == title }, 1, "The one that only takes up the room says nothing")
            if case .direct = thread {
                // A short one is as wide as its words, and in the middle.
                try await session.pairing.vault.transaction { $0.friendNames?[friend.id] = "Max" }
                await session.refresh()
                try await wait("the short title") {
                    speaks("Max") && place("Max").width < 120 && abs(place("Max").midX - window.bounds.midX) < 1
                }
                XCTAssertEqual(spoken.count { $0.label == "Max" }, 1)
                XCTAssertFalse(speaks(title))
                try await session.pairing.vault.transaction { $0.friendNames?[friend.id] = title }
                await session.refresh()
                try await wait("the long title again") { abs(place().maxX - edge) < 1 && place().minX >= back.maxX }
            }
            try XCTUnwrap(bar(in: window)?.topItem).hidesBackButton = true
            try await wait("the title without Back") { abs(place().maxX - edge) < 1 && abs(place().minX - 16) < 1 }
            // The room changes while another page is over the chat.
            session.path.append(.settings)
            // On iOS 18 its Back says where it goes, so the title's words are not gone.
            try await wait("the other page") { speaks("Settings") }
            session.path.removeLast()
            try await wait("the chat again") { speaks(title) && !speaks("Settings") }
            window.isHidden = true
        }
    }

    /// The one with Back in it.
    private func bar(in view: UIView) -> UINavigationBar? {
        if let bar = view as? UINavigationBar, (bar.items?.count ?? 0) > 1 { return bar }
        return view.subviews.lazy.compactMap { self.bar(in: $0) }.first
    }
}

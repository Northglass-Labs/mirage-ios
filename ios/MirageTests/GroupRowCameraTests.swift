import SwiftUI
import UIKit
import XCTest
@testable import Mirage

/// The camera on a group's row in Chats. It opens over the list, without the group's chat below it.
@MainActor
final class GroupRowCameraTests: XCTestCase {
    private let namespaces = (0..<4).map { _ in UUID() }
    private let mail = GroupMailbox()
    private var session: Session?
    private var window: UIWindow?
    /// Now, unless a test says otherwise.
    private var time: Date?

    override func tearDown() async throws {
        session?.leave()
        session = nil
        window?.isHidden = true
        window = nil
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: id.uuidString))
        }
    }

    private func setup() async throws -> (GroupPhone, GroupPhone, GroupPhone, GroupAudience) {
        let (a, b, c, _) = try await mail.phones(namespaces)
        let id = try await a.service.create(title: "Group", peers: [b.id, c.id])
        try await b.service.refresh()
        try await c.service.refresh()
        return (a, b, c, try await a.state().audience(for: id))
    }

    /// On the Chats list.
    private func list(of phone: GroupPhone) async throws -> Session {
        let session = Session(vault: phone.vault, relay: phone.relay, camera: Camera(), wall: { self.time ?? Date() })
        self.session = session
        session.active = true // Without a sync.
        session.page = .chats
        await session.refresh()
        XCTAssertEqual(session.path, [])
        return session
    }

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

    private func openCamera(for id: UUID, in session: Session, line: UInt = #line) async throws {
        session.capture(for: .group(id))
        try await wait("the camera", line: line) { !session.path.isEmpty }
        XCTAssertEqual(session.path, [.capture(.group(id))], line: line)
    }

    private func takePhoto(in session: Session) throws -> SealedPhoto {
        let photo = try PhotoCodec.prepare(UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4))
            .jpegData(withCompressionQuality: 1) { $0.fill(CGRect(x: 0, y: 0, width: 4, height: 4)) })
        session.finishCapture(try Draft(photo: photo, image: PhotoCodec.render(photo)), generation: session.camera.generation)
        XCTAssertEqual(session.draft?.photo.digest, photo.digest)
        return photo
    }

    // MARK: The tap

    func testATapOpensTheCameraForThatGroup() async throws {
        let (a, _, _, roster) = try await setup(), session = try await list(of: a)
        XCTAssertNil(session.destination(for: roster.id), "The list keeps no rosters")
        try await openCamera(for: roster.id, in: session)
        XCTAssertEqual(session.photoReview?.id, roster.id)
        XCTAssertEqual(session.photoReview?.roster, roster)
        // The load for the new screen finds the same group.
        await session.refresh()
        XCTAssertEqual(session.photoReview?.roster, roster)
        XCTAssertEqual(session.destination(for: roster.id)?.canSend, true)
        XCTAssertNil(session.alert)
        _ = try takePhoto(in: session)
        XCTAssertTrue(session.canReviewPhoto)
    }

    func testAGroupThatCannotBeSentToHasNoCamera() async throws {
        let (a, b, c, roster) = try await setup(), session = try await list(of: a)
        let id = roster.id, before = try await a.state()
        let me = try XCTUnwrap(roster.member(a.id))
        await mail.fail("change")
        do { try await a.service.remove(c.id, from: roster) } catch {}
        let removing = try await a.state().pendingGroupChanges?[id]
        XCTAssertNotNil(removing)
        let changes: [(String, @Sendable (inout LocalState) -> Void)] = [
            ("archived", { $0.groups[id]?.archive() }),
            ("with a change of this phone on its way", { $0.pendingGroupChanges = [id: removing!] }),
            ("with a new timer on its way", {
                $0.groups[id]?.proposedPolicy = ChatPolicy(duration: .oneHour, revision: 1, author: me.id)
            }),
            ("with a timer that couldn’t be verified", {
                $0.groups[id]?.pendingPolicy = PolicyStamp(ChatPolicy(duration: .oneHour, revision: 1, author: UUID()))
            }),
            ("with a key problem", { $0.suspend(b.id) }),
            ("with nobody else in it", {
                $0.groups[id]?.reconcile(GroupAudience(id: id, revision: 3, members: [me], policy: .initial))
            })
        ]
        for (name, change) in changes {
            try await a.vault.transaction { state in
                state = before
                change(&state)
            }
            await session.refresh()
            // What the row goes by is what the group's own chat goes by.
            XCTAssertEqual(session.inbox.groups.first?.canSend, false, name)
            let now = Date()
            let inChat = try await a.vault.inspect { state, vault in GroupDestination(id, state: state, vault: vault, now: now)?.canSend }
            XCTAssertEqual(inChat, false, name)
            session.capture(for: .group(id))
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(session.path, [], name)
            XCTAssertNil(session.photoReview, name)
            XCTAssertNil(session.alert, name)
        }
        try await a.vault.transaction { $0 = before }
        await session.refresh()
        XCTAssertEqual(session.inbox.groups.first?.canSend, true)
        try await openCamera(for: id, in: session)
    }

    func testWhatIsOpenedMeanwhileStaysAndASecondTapOpensNothingMore() async throws {
        let (a, b, _, roster) = try await setup(), session = try await list(of: a)
        session.capture(for: .group(roster.id))
        session.path = [.conversation(b.id)]
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(session.path, [.conversation(b.id)])
        XCTAssertNil(session.photoReview)
        session.path = []
        session.capture(for: .group(roster.id))
        session.page = .camera
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(session.path, [])
        XCTAssertNil(session.photoReview)
        session.page = .chats
        session.capture(for: .group(roster.id))
        try await openCamera(for: roster.id, in: session)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(session.path, [.capture(.group(roster.id))])
        XCTAssertNotNil(session.photoReview)
    }

    // The store can be busy for as long as a sync takes.
    func testNoCameraOpensForSomebodyWhoMovedOnAndCameBack() async throws {
        let (a, b, _, roster) = try await setup(), session = try await list(of: a)
        session.capture(for: .group(roster.id))
        session.path = [.conversation(b.id)]
        session.path = []
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(session.path, [], "After a chat")
        XCTAssertNil(session.photoReview)
        session.path = []
        session.capture(for: .group(roster.id))
        session.setActive(false)
        session.setActive(true)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(session.path, [], "After the app lost the focus")
        XCTAssertNil(session.photoReview)
        session.path = []
        try await openCamera(for: roster.id, in: session)
    }

    // A session that this phone began ends in time without an answer. Nothing changes in the store then.
    func testARefusedTapTakesTheCameraOffTheRow() async throws {
        let (a, _, _, roster) = try await setup(), session = try await list(of: a)
        time = Date() + 31 * 86_400
        XCTAssertEqual(session.inbox.groups.first?.canSend, true, "Nothing has loaded the list")
        session.capture(for: .group(roster.id))
        try await wait("the list") { session.inbox.groups.first?.canSend == false }
        XCTAssertEqual(session.path, [])
        XCTAssertNil(session.photoReview)
        XCTAssertNil(session.alert)
    }

    func testBackLeavesNothingBound() async throws {
        let (a, _, _, roster) = try await setup(), session = try await list(of: a)
        try await openCamera(for: roster.id, in: session)
        _ = try takePhoto(in: session)
        session.path.removeLast()
        for _ in 0..<2 {
            XCTAssertEqual(session.path, [])
            XCTAssertEqual(session.page, .chats)
            XCTAssertNil(session.photoReview)
            XCTAssertNil(session.review)
            XCTAssertNil(session.destination(for: roster.id))
            await session.refresh()
        }
        // One left behind would keep what the main camera takes from its review, until the next load finds it.
        try await openCamera(for: roster.id, in: session)
        session.path.removeLast()
        session.page = .camera
        _ = try takePhoto(in: session)
        XCTAssertTrue(session.canReviewPhoto)
    }

    // MARK: The send

    func testThePhotoReachesTheMembersAndTheGroupsChatOpens() async throws {
        let (a, b, c, roster) = try await setup(), session = try await list(of: a)
        try await openCamera(for: roster.id, in: session)
        let photo = try takePhoto(in: session)
        await session.refresh()
        let sent = await session.sendGroup(.photo(photo, seconds: 10, retention: .replay), expected: roster)
        XCTAssertTrue(sent)
        // As after one to a friend.
        XCTAssertEqual(session.page, .chats)
        XCTAssertEqual(session.path, [.conversation(.group(roster.id))])
        XCTAssertNil(session.review)
        XCTAssertNil(session.photoReview)
        XCTAssertNil(session.alert)
        await session.syncing?.value // The send has begun it.
        for phone in [b, c] {
            try await phone.sync()
            let state = try await phone.state()
            XCTAssertEqual(state.history.values.map(\.content), [.photo(retention: .replay, seconds: 10)])
            XCTAssertEqual(state.history.values.first?.conversation, .group(roster.id))
        }
    }

    func testChangedMembersAreReviewedBeforeTheSend() async throws {
        let (a, b, c, roster) = try await setup(), session = try await list(of: a)
        try await openCamera(for: roster.id, in: session)
        let photo = try takePhoto(in: session)
        try await a.service.remove(c.id, from: roster)
        await session.refresh()
        let current = try XCTUnwrap(session.destination(for: roster.id))
        XCTAssertEqual(current.change(since: try XCTUnwrap(session.photoReview)), "Group members changed")
        // Neither the old members nor, before anybody has looked at them, the new ones.
        for audience in [roster, current.roster] {
            let sent = await session.sendGroup(.photo(photo, seconds: 10, retention: .replay), expected: audience)
            XCTAssertFalse(sent)
        }
        let before = try await a.state()
        XCTAssertTrue(before.history.isEmpty && before.groupOutbox.isEmpty && before.attachmentIDs.isEmpty)
        XCTAssertEqual(session.path, [.capture(.group(roster.id))])
        XCTAssertEqual(session.draft?.photo.digest, photo.digest)
        session.photoReview = session.destination(for: roster.id) // As Confirm does.
        let sent = await session.sendGroup(.photo(photo, seconds: 10, retention: .replay), expected: current.roster)
        XCTAssertTrue(sent)
        let item = try await a.state().history.values.first
        XCTAssertEqual(item?.content, .photo(retention: .replay, seconds: 10))
        await session.syncing?.value // The send has begun it.
        let uploads = await mail.uploads.map { [$0.messageID.relayID, $0.delivery.recipient] }
        XCTAssertEqual(uploads, [[try XCTUnwrap(item?.group?.messageID.relayID), b.id.relayID]])
        try await b.sync()
        let received = try await b.state().history.values.map(\.content)
        XCTAssertEqual(received, [.photo(retention: .replay, seconds: 10)])
    }

    // MARK: On the screen

    private var spoken: [Spoken.Element] { window.map { Spoken.elements(in: $0) } ?? [] }

    private func open(_ scenario: SyntheticScenario) async throws -> (Session, GroupSummary) {
        Spoken.start()
        let session = try await scenario.session(namespace: namespaces[0])
        self.session = session
        session.active = true // Without a sync.
        session.page = .chats
        await session.refresh()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: RootView(session: session).environment(session))
        window.makeKeyAndVisible()
        self.window = window
        return (session, try XCTUnwrap(session.inbox.groups.first))
    }

    private func press(_ name: String, line: UInt = #line) async throws {
        try await wait(name, line: line) { spoken.contains { $0.label == name && $0.isEnabled } }
        XCTAssertTrue(Spoken.press(name, in: try XCTUnwrap(window)), name, line: line)
    }

    func testTheRowHasACameraForAsLongAsTheGroupCanBeSentTo() async throws {
        let (session, group) = try await open(.groupLake), label = "Send photo to Lake trip"
        XCTAssertEqual(group.title, "Lake trip")
        let friend = try XCTUnwrap(session.inbox.friends.first(where: \.canSend))
        try await wait("a friend’s camera") { spoken.contains { $0.label == "Send photo to \(friend.name)" } }
        XCTAssertEqual(spoken.filter { $0.label == label }.count, 1)
        try await press(label)
        try await wait("the camera") { spoken.contains { $0.label == "Take photo" } && spoken.contains { $0.label == "To Lake trip" } }
        XCTAssertEqual(session.path, [.capture(.group(group.id))])
        try await press("Cancel")
        try await wait("the list") { session.path.isEmpty && spoken.contains { $0.label == label } }
        XCTAssertNil(session.photoReview)
        try await session.pairing.vault.transaction { $0.groups[group.id]?.archive() }
        await session.refresh()
        try await wait("the row without it") { !spoken.contains { $0.label == label } }
        XCTAssertTrue(spoken.contains { $0.label == "Lake trip" })
        XCTAssertTrue(spoken.contains { $0.label == "Send photo to \(friend.name)" })
    }

    func testTheReviewOverTheListAsksAboutChangedMembers() async throws {
        let (session, group) = try await open(.groupChanging)
        try await press("Send photo to Lake trip")
        try await wait("the camera") { !session.path.isEmpty }
        session.draft = try await Draft.prepare(SyntheticScenario.jpeg(), framing: CGSize(width: 402, height: 874))
        let send = "Send limited view to Lake trip"
        try await wait("the send button") { spoken.contains { $0.label == send && $0.isEnabled } }
        // The second look finds one member less.
        for _ in 0..<2 { _ = try await session.groups.refreshGroups() }
        await session.refresh()
        try await wait("the question") { spoken.contains { $0.label == "Group members changed. Tap to review before sending." } }
        XCTAssertFalse(spoken.contains { $0.label == send && $0.isEnabled })
        XCTAssertEqual(session.path, [.capture(.group(group.id))])
    }
}

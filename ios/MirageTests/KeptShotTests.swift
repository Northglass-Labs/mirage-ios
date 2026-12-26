import PencilKit
import SwiftUI
import XCTest
@testable import Mirage

/// "Open Settings" from a review keeps the shot, because iOS can end Mirage when Photos access changes there.
@MainActor
final class KeptShotTests: XCTestCase {
    private let namespaces = (0..<4).map { _ in UUID() }
    private let mail = ReactionRelay()
    private let library = FakeLibrary()
    private let clock = Shared(Date())
    /// How often Settings was opened.
    private let opened = Shared(0)
    private var sessions: [Session] = []
    private var window: UIWindow?
    private let picture = CGRect(x: 0, y: 0, width: 402, height: 874)

    override func setUp() async throws { await library.deny() }

    override func tearDown() async throws {
        for session in sessions { session.leave() }
        sessions = []
        window?.isHidden = true
        window = nil
        await library.clear()
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: StoreLocation.namespace(id).directory)
        }
    }

    // MARK: Setup

    private func phones() async throws -> [GroupPhone] {
        let (a, b, c, _) = try await mail.groups.phones(namespaces)
        let phones = try [a, b, c].map { phone in
            GroupPhone(namespace: phone.namespace, card: phone.card, vault: phone.vault,
                       relay: try Relay(base: phone.relay.base) { [mail] in try await mail.respond($0) })
        }
        for phone in phones { try await phone.vault.transaction { $0.cameraRollExplained = true } }
        for phone in phones { try await phone.sync() }
        return phones
    }

    /// The second one's phone, and the group that all three are in.
    private func group() async throws -> (creator: GroupPhone, me: GroupPhone, other: GroupPhone, GroupAudience) {
        let phones = try await phones(), (a, b, c) = (phones[0], phones[1], phones[2])
        let id = try await a.service.create(title: "Group", peers: [b.id, c.id])
        for phone in [b, c] { try await phone.service.refresh() }
        try await b.verify(c, in: id)
        try await c.verify(b, in: id)
        for phone in [b, c, b] { try await phone.sync() }
        return (a, b, c, try await b.state().audience(for: id))
    }

    /// As after a launch. Opening Settings leaves Mirage at once.
    private func session(_ phone: GroupPhone, vault: Vault? = nil) async throws -> Session {
        let session = Session(vault: vault ?? phone.vault, relay: phone.relay, camera: Camera(), wall: { [clock] in clock.value })
        session.saves.library = library
        session.saves.showSettings = { [opened, weak session] in
            opened.update { $0 += 1 }
            session?.setActive(false)
            session?.leave()
            return true
        }
        sessions.append(session)
        session.active = true
        await session.refresh()
        return session
    }

    /// iOS ended Mirage. The next launch opens the store again, and removes every file that nothing refers to.
    private func launch(_ phone: GroupPhone, after seconds: TimeInterval = 5) async throws -> Session {
        clock.update { $0 += seconds }
        return try await session(phone, vault: Vault(namespace: phone.namespace))
    }

    /// As in the real app, which shares its store and is suspended after it was left.
    private struct Rest {
        let ended = Shared(0)
        let folder: URL

        @MainActor func follow(_ session: Session) {
            session.relayLock = RelayLock(directory: folder)
            session.background = BackgroundTime { [ended] _ in { ended.update { $0 += 1 } } }
        }
    }

    private func rest() throws -> Rest {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return Rest(folder: folder)
    }

    @discardableResult
    private func photograph(_ session: Session, shade: CGFloat = 0.5) throws -> SealedPhoto {
        let photo = try PhotoCodec.prepare(UIGraphicsImageRenderer(size: CGSize(width: 90, height: 180)).jpegData(withCompressionQuality: 1) {
            UIColor(white: shade, alpha: 1).setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 90, height: 180))
        })
        session.finishCapture(Draft(photo: photo, image: try PhotoCodec.render(photo)), generation: session.camera.generation)
        XCTAssertNotNil(session.draft)
        return photo
    }

    /// Returns what is in the file.
    @discardableResult
    private func film(_ session: Session) async throws -> Data {
        let clip = try await TestClip.record(session.pairing.vault.videoFiles, frames: 30)
        session.finishCapture(clip, generation: session.camera.generation)
        XCTAssertNotNil(session.videoReview)
        return try Data(contentsOf: clip.url)
    }

    private func write(_ text: String, on session: Session) {
        session.captionDraft.type(text)
        session.captionDraft.move(by: 120, in: picture.size)
        XCTAssertNotNil(session.captionDraft.caption)
    }

    /// Short lines all over the picture.
    private func scribble(_ count: Int, on session: Session, limit: Int?) {
        let strokes = (0..<count).map { index in
            let start = CGPoint(x: Double(index * 37 % 380), y: Double(index * 91 % 850))
            return PKStroke(ink: PKInk(.monoline, color: DrawingDraft.colors[index % 8].value), path: PKStrokePath(controlPoints: [0, 1].map {
                PKStrokePoint(location: CGPoint(x: start.x + 20 * $0, y: start.y + 9 * $0), timeOffset: $0, size: CGSize(width: 7, height: 7),
                              opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
            }, creationDate: .now))
        }
        XCTAssertTrue(session.drawingDraft.draw(PKDrawing(strokes: strokes), on: picture, limit: limit))
    }

    /// Save, no permission, and "Open Settings".
    private func openSettings(_ session: Session, line: UInt = #line) async {
        let before = opened.value
        await session.saveReview()
        XCTAssertEqual(session.saves.question, .settingsInReview, line: line)
        await session.openSettings()
        XCTAssertEqual(opened.value, before + 1, line: line)
        let isStored = try? await session.pairing.vault.inspect { state, _ in state.keptShot != nil }
        XCTAssertEqual(isStored, true, "Leaving leaves it alone", line: line)
    }

    /// What is stored, as another process reads it.
    private func stored(_ phone: GroupPhone) async throws -> LocalState {
        try await Vault(location: .namespace(phone.namespace), recovers: false).inspect { state, _ in state }
    }

    private func names(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { UUID(uuidString: $0) != nil }
    }

    /// The sealed files of photos, and of videos.
    private func files(_ phone: GroupPhone) -> (photos: [String], videos: [String]) {
        let folder = StoreLocation.namespace(phone.namespace).directory, videos = folder.appending(path: "videos")
        return (names(in: folder), names(in: videos.appending(path: "committed")) + names(in: videos.appending(path: "staging")))
    }

    private func checkNothingIsKept(_ phone: GroupPhone, _ reason: String = "", line: UInt = #line) async throws {
        let state = try await stored(phone), files = files(phone)
        XCTAssertNil(state.keptShot, reason, line: line)
        XCTAssertEqual(state.attachmentIDs, [], reason, line: line)
        XCTAssertEqual(state.videoAssets, [:], reason, line: line)
        XCTAssertEqual(files.photos + files.videos, [], reason, line: line)
    }

    private func wait(_ reason: String, line: UInt = #line, until done: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(15)
        while !done() {
            guard ContinuousClock.now < end else {
                XCTFail("Timed out: \(reason). \(spoken.map(\.label))", line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func show(_ page: some View, _ session: Session) throws {
        Spoken.start()
        window?.isHidden = true
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: page.environment(session))
        window.makeKeyAndVisible()
        self.window = window
    }

    private var spoken: [Spoken.Element] { window.map { Spoken.elements(in: $0) } ?? [] }

    // MARK: The card

    func testTheCardHasOneLineAndTwoButtons() async throws {
        let phones = try await phones(), (a, b) = (phones[0], phones[1])
        let session = try await session(a)
        func check(_ question: Saves.Question, line: UInt = #line) async throws {
            XCTAssertEqual(session.saves.question, question, line: line)
            XCTAssertEqual(question.title, "Mirage doesn’t have access to save to your camera roll", line: line)
            XCTAssertNil(question.message, line: line)
            try show(SaveStatus(), session)
            try await wait("the card", line: line) { !spoken.isEmpty }
            XCTAssertEqual(spoken.map(\.label), [question.title, "Cancel", "Open Settings"], line: line)
            XCTAssertTrue(Spoken.press("Cancel", in: try XCTUnwrap(window)), line: line)
            XCTAssertNil(session.saves.question, line: line)
        }
        try photograph(session)
        await session.saveReview()
        try await check(.settingsInReview)
        XCTAssertNotNil(session.draft)
        session.discardReview()

        let photo = try PhotoCodec.prepare(SyntheticScenario.jpeg())
        _ = try await a.exchange.send(photo, to: b.id, seconds: nil, retention: .saved, expectedPolicy: .initial)
        let state = try await a.state(), item = try XCTUnwrap(state.history.values.first { !$0.isNotice }).id
        session.page = .chats
        session.path = [.conversation(b.id)]
        await session.refresh()
        await session.saveItem(item)
        try await check(.settings)
        XCTAssertEqual(opened.value, 0)
        // The question before the first save still says what a copy means.
        XCTAssertNotNil(Saves.Question.first(.item(item)).message)
    }

    func testFromAChatNothingIsKept() async throws {
        let phones = try await phones(), (a, b) = (phones[0], phones[1])
        let session = try await session(a)
        _ = try await a.exchange.send(PhotoCodec.prepare(SyntheticScenario.jpeg()), to: b.id, seconds: nil, retention: .saved,
                                      expectedPolicy: .initial)
        let before = try await stored(a), item = try XCTUnwrap(before.history.values.first { !$0.isNotice }).id
        session.page = .chats
        session.path = [.conversation(b.id)]
        await session.refresh()
        await session.saveItem(item)
        XCTAssertEqual(session.saves.question, .settings)
        await session.openSettings()
        XCTAssertEqual(opened.value, 1)
        XCTAssertNil(session.saves.question)
        let after = try await stored(a)
        XCTAssertNil(after.keptShot)
        XCTAssertEqual(after.attachmentIDs, before.attachmentIDs)
        XCTAssertEqual(files(a).photos.count, before.attachmentIDs.count)
    }

    // MARK: There and back

    func testAPhotoComesBackAsItWas() async throws {
        let phones = try await phones(), (a, b) = (phones[0], phones[1])
        let session = try await session(a), leaves = session.saves.showSettings
        let photo = try photograph(session), width = session.draft?.image.width
        write("On the way", on: session)
        // More than a message could carry. On a photo that is allowed, and the store has to open with it.
        scribble(1_800, on: session, limit: nil)
        session.shotOptions.seconds = nil
        session.shotOptions.recipient = .direct(b.id)
        session.shotOptions.story = false
        let marks = session.reviewMarks, options = session.shotOptions
        XCTAssertGreaterThan(try XCTUnwrap(marks.drawing).data.count, SnapDrawing.maximumBytes)

        session.saves.showSettings = { [self] in
            let state = try? await stored(a)
            XCTAssertNotNil(state?.keptShot, "It is in the store before Settings opens")
            return await leaves()
        }
        await openSettings(session)
        XCTAssertNil(session.review)
        XCTAssertNil(session.saves.question)
        let state = try await stored(a), kept = try XCTUnwrap(state.keptShot)
        XCTAssertEqual(files(a).photos, [kept.assetID.uuidString])
        let file = StoreLocation.namespace(a.namespace).directory.appending(path: kept.assetID.uuidString)
        XCTAssertEqual(try Data(contentsOf: file), photo.ciphertext, "Sealed")

        let next = try await launch(a)
        XCTAssertEqual(next.draft?.photo, photo)
        XCTAssertEqual(next.draft?.image.width, width)
        XCTAssertTrue(next.canReviewPhoto)
        XCTAssertEqual(next.reviewMarks, marks)
        XCTAssertEqual(next.shotOptions, options)
        XCTAssertEqual(next.page, .camera)
        XCTAssertEqual(next.path, [])
        XCTAssertNil(next.alert)
        try await checkNothingIsKept(a)
        // More can be drawn, and the last line taken back.
        XCTAssertEqual(next.drawingDraft.ink.strokes.count, 1_800)
        next.drawingDraft.undo(on: picture, limit: nil)
        XCTAssertEqual(next.drawingDraft.drawing?.strokes.count, 1_799)

        // It can be saved now, and no load takes it away.
        await next.refresh()
        XCTAssertEqual(next.draft?.photo, photo)
        await library.allow()
        await next.saveReview()
        let saved = await library.photos.count
        XCTAssertEqual(saved, 1)

        // Only once.
        next.leave()
        let last = try await launch(a)
        XCTAssertNil(last.review)
    }

    func testAVideoComesBackOverItsChat() async throws {
        let phones = try await phones(), (a, b) = (phones[0], phones[1])
        let session = try await session(a), files = try a.vault.videoFiles
        session.page = .chats
        session.path = [.conversation(b.id)]
        await session.refresh()
        session.capture(for: b.id)
        await session.refresh()
        let bytes = try await film(session), clip = try XCTUnwrap(session.videoReview)
        clip.playback = .once
        clip.toggleMute()
        write("Look", on: session)
        scribble(3, on: session, limit: SnapDrawing.maximumBytes)
        session.shotOptions.approvedTimer = .initial
        let marks = session.reviewMarks, options = session.shotOptions
        await openSettings(session)
        XCTAssertNil(session.review)
        XCTAssertFalse(FileManager.default.fileExists(atPath: clip.draft.url.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: files.scratch.path), [], "Nothing in the clear")
        XCTAssertEqual(self.files(a).videos.count, 1)

        let next = try await launch(a), video = try XCTUnwrap(next.videoReview)
        XCTAssertEqual(try Data(contentsOf: video.draft.url), bytes)
        XCTAssertEqual(video.draft.url.deletingLastPathComponent().path, files.scratch.path)
        XCTAssertEqual(video.playback, .once)
        XCTAssertTrue(video.muted)
        XCTAssertFalse(video.soundLost)
        XCTAssertEqual(video.draft.picture, clip.draft.picture)
        XCTAssertEqual(video.draft.durationMS, clip.draft.durationMS)
        XCTAssertEqual(video.draft.quality, clip.draft.quality)
        XCTAssertTrue(video.draft.hasAudio, "The sound can come back")
        XCTAssertEqual(next.reviewMarks, marks)
        XCTAssertEqual(next.shotOptions, options)
        XCTAssertEqual(next.path, [.conversation(b.id), .capture(b.id)])
        XCTAssertTrue(next.canReviewPhoto)
        try await checkNothingIsKept(a)
        await next.refresh()
        XCTAssertTrue(next.videoReview === video, "It has the access that its chat has")
        XCTAssertTrue(video.hasAccess)
    }

    /// Allowing more photos than before doesn't end Mirage.
    func testItIsBackWhenTheCoverLifts() async throws {
        let a = try await phones()[0], session = try await session(a)
        session.setActive(false)
        session.setActive(true)
        await session.returning?.value
        let photo = try photograph(session)
        write("Still here", on: session)
        await openSettings(session)
        XCTAssertNil(session.review)
        clock.update { $0 += 30 }
        session.setActive(true)
        try await XCTUnwrap(session.returning).value
        XCTAssertEqual(session.draft?.photo, photo)
        XCTAssertEqual(session.captionDraft.caption?.text, "Still here")
        try await checkNothingIsKept(a)
        // Control Center.
        session.setActive(false)
        session.setActive(true)
        await session.returning?.value
        XCTAssertEqual(session.draft?.photo, photo)
        // Leaving in another way discards it.
        session.setActive(false)
        session.leave()
        session.setActive(true)
        try await XCTUnwrap(session.returning).value
        XCTAssertNil(session.review)
    }

    func testTheScreenShowsItAgain() async throws {
        let phones = try await phones(), (a, b) = (phones[0], phones[1])
        try await a.vault.transaction { $0.username = Username(name: "Avery", at: 1) }
        let session = try await session(a)
        session.page = .chats
        session.path = [.conversation(b.id)]
        await session.refresh()
        session.capture(for: b.id)
        try photograph(session)
        write("Look at this", on: session)
        session.shotOptions.seconds = 3
        await openSettings(session)
        let next = try await launch(a), name = try XCTUnwrap(next.friend(b.id)).groupName
        try show(RootView(session: next), next)
        try await wait("the review") { spoken.contains { $0.label == "Send limited view to \(name)" } }
        XCTAssertEqual(spoken.first { $0.label == "Timer" }?.value, "3 s")
        XCTAssertTrue(spoken.contains { $0.label == "Text on photo" && $0.value == "Look at this" }, "\(spoken)")
        XCTAssertTrue(spoken.contains { $0.label == "Send into chat with \(name)" && $0.isEnabled })
    }

    func testAShotForMyStoryComesBackForIt() async throws {
        let a = try await phones()[0], session = try await session(a)
        session.postsStory = true
        try photograph(session)
        await openSettings(session)
        XCTAssertFalse(session.postsStory)
        let next = try await launch(a)
        XCTAssertNotNil(next.draft)
        XCTAssertTrue(next.postsStory)
        XCTAssertNil(next.shotOptions.story)
    }

    // MARK: Ten minutes

    func testAfterTenMinutesItIsGoneUnseen() async throws {
        let a = try await phones()[0]
        XCTAssertEqual(Session.keptShotLife, 600)
        // Someone can also have set the clock back.
        for (isVideo, seconds) in [(false, 599.0), (false, 601), (true, 601), (false, -1), (true, -3_600)] {
            let session = try await session(a)
            if isVideo { try await film(session) } else { try photograph(session) }
            await openSettings(session)
            let kept = try await stored(a)
            XCTAssertEqual(kept.keptShot?.storedAt, Int64(clock.value.timeIntervalSince1970 * 1000))
            XCTAssertEqual(files(a).photos.count + files(a).videos.count, 1)
            let next = try await launch(a, after: seconds)
            XCTAssertTrue(next.loaded)
            XCTAssertEqual(next.review != nil, seconds == 599, "\(seconds)")
            XCTAssertNil(next.alert)
            try await checkNothingIsKept(a, "\(seconds)")
            next.leave()
        }
    }

    // MARK: One at most

    func testASecondOneTakesThePlaceOfTheFirst() async throws {
        let a = try await phones()[0], session = try await session(a)
        // The review is still there: iOS has yet to leave.
        session.saves.showSettings = { [opened] in
            opened.update { $0 += 1 }
            return true
        }
        try photograph(session)
        await openSettings(session)
        let first = try await stored(a)
        session.discardReview()
        try await film(session)
        await openSettings(session)
        let second = try await stored(a)
        XCTAssertNotNil(first.keptShot)
        XCTAssertNotEqual(second.keptShot?.assetID, first.keptShot?.assetID)
        XCTAssertEqual(second.attachmentIDs, [])
        XCTAssertEqual(files(a).photos, [])
        XCTAssertEqual(files(a).videos, [second.keptShot?.assetID.uuidString])
        session.discardReview()
        try photograph(session)
        await openSettings(session)
        let third = try await stored(a)
        XCTAssertEqual(third.videoAssets, [:])
        XCTAssertEqual(files(a).videos, [])
        XCTAssertEqual(files(a).photos, [third.keptShot?.assetID.uuidString])
    }

    // MARK: Only this button

    func testLeavingAnyOtherWayDiscardsTheShot() async throws {
        let a = try await phones()[0]
        let ways: [(String, @MainActor (Session) -> Void)] = [
            ("with the card open", { $0.leave() }),
            ("after Cancel", { $0.saves.cancel(); $0.setActive(false); $0.leave() }),
            ("for a chat", { $0.saves.cancel(); $0.path = [.settings] }),
            ("for Chats", { $0.saves.cancel(); $0.discardReview(); $0.page = .chats })
        ]
        for (way, leave) in ways {
            for isVideo in [false, true] {
                let session = try await session(a)
                if isVideo { try await film(session) } else { try photograph(session) }
                await session.saveReview()
                XCTAssertEqual(session.saves.question, .settingsInReview)
                leave(session)
                XCTAssertNil(session.review, way)
                try await checkNothingIsKept(a, way)
                session.leave()
                let next = try await launch(a)
                XCTAssertNil(next.review, way)
                next.leave()
            }
        }
        XCTAssertEqual(opened.value, 0)
    }

    func testLeavingWhileItIsStoredKeepsNothing() async throws {
        let a = try await phones()[0], leaves = Shared<Session?>(nil), rests = try rest()
        for isVideo in [false, true] {
            let vault = try Vault(namespace: a.namespace, beforeCommit: {
                guard let session = leaves.value else { return }
                leaves.value = nil
                DispatchQueue.main.sync { MainActor.assumeIsolated { session.leave() } }
            })
            let session = try await session(a, vault: vault)
            rests.follow(session)
            if isVideo { try await film(session) } else { try photograph(session) }
            await session.saveReview()
            leaves.value = session
            await session.openSettings()
            XCTAssertNil(leaves.value)
            XCTAssertNil(session.review)
            // The store rests only after that.
            try await wait("the end") { rests.ended.value == (isVideo ? 2 : 1) }
            try await checkNothingIsKept(a)
        }
        XCTAssertEqual(opened.value, 0)
    }

    func testIfItCannotBeStoredSettingsStaysClosed() async throws {
        let a = try await phones()[0], full = Shared(false)
        let vault = try Vault(namespace: a.namespace, beforeCommit: { if full.value { throw CocoaError(.fileWriteOutOfSpace) } })
        let session = try await session(a, vault: vault)
        for isVideo in [false, true] {
            session.discardReview()
            if isVideo { try await film(session) } else { try photograph(session) }
            write("Mine", on: session)
            await session.saveReview()
            full.value = true
            await session.openSettings()
            full.value = false
            XCTAssertEqual(session.saves.question, .settingsInReview)
            XCTAssertEqual(session.captionDraft.caption?.text, "Mine")
            XCTAssertEqual(session.videoReview != nil, isVideo)
            XCTAssertTrue(session.canReviewPhoto)
            XCTAssertNil(session.alert)
            try await checkNothingIsKept(a)
            session.saves.cancel()
            XCTAssertNil(session.saves.question)
        }
        // The next tap tries again.
        XCTAssertEqual(opened.value, 0)
        await openSettings(session)
        let state = try await stored(a)
        XCTAssertNotNil(state.keptShot)
    }

    func testIfSettingsDoesNotOpenNothingIsKept() async throws {
        let a = try await phones()[0], session = try await session(a)
        session.saves.showSettings = { [self] in
            let state = try? await stored(a)
            XCTAssertNotNil(state?.keptShot)
            return false
        }
        let photo = try photograph(session)
        await session.saveReview()
        await session.openSettings()
        XCTAssertNil(session.saves.question)
        XCTAssertEqual(session.draft?.photo, photo)
        try await checkNothingIsKept(a)
    }

    func testIfSettingsDoesNotOpenAsMirageIsLeftNothingIsKept() async throws {
        let a = try await phones()[0], rests = try rest(), session = try await session(a)
        rests.follow(session)
        session.saves.showSettings = { [weak session] in
            session?.setActive(false)
            session?.leave()
            // Longer than Mirage needs to finish.
            try? await Task.sleep(for: .milliseconds(500))
            return false
        }
        try photograph(session)
        await session.saveReview()
        await session.openSettings()
        try await wait("the end") { rests.ended.value == 1 }
        try await checkNothingIsKept(a)
    }

    /// There is nothing to keep then, and the button still does what it says.
    func testWithoutAReviewSettingsJustOpens() async throws {
        let (_, me, _, roster) = try await group(), thread = ConversationID.group(roster.id), ends = Shared<Session?>(nil)
        let vault = try Vault(namespace: me.namespace, beforeCommit: {
            guard let session = ends.value else { return }
            ends.value = nil
            DispatchQueue.main.sync { MainActor.assumeIsolated { session.discardReview() } }
        })
        for whileStoring in [true, false] {
            let session = try await session(me, vault: vault)
            session.page = .chats
            session.path = [.conversation(thread)]
            await session.refresh()
            session.capture(for: thread)
            try photograph(session)
            await session.saveReview()
            if whileStoring {
                ends.value = session
            } else {
                try await vault.transaction { $0.groups[roster.id]?.archive() }
                await session.refresh()
                XCTAssertNil(session.review)
            }
            XCTAssertEqual(session.saves.question, .settingsInReview)
            await session.openSettings()
            XCTAssertEqual(opened.value, whileStoring ? 1 : 2)
            XCTAssertNil(session.saves.question)
            try await checkNothingIsKept(me)
        }
    }

    func testALoadBeforeMirageIsLeftLeavesItInTheStore() async throws {
        let a = try await phones()[0], session = try await session(a), leaves = session.saves.showSettings
        let photo = try photograph(session)
        session.saves.showSettings = { [weak session] in
            await session?.refresh()
            session?.setActive(false)
            await session?.refresh()
            return await leaves()
        }
        await openSettings(session)
        let state = try await stored(a)
        XCTAssertNotNil(state.keptShot)
        let next = try await launch(a)
        XCTAssertEqual(next.draft?.photo, photo)
    }

    func testWithTheReviewStillOpenTheCopyGoes() async throws {
        let a = try await phones()[0], session = try await session(a)
        // iOS showed something over Mirage instead of leaving it.
        session.saves.showSettings = { [weak session] in
            session?.setActive(false)
            return true
        }
        let photo = try photograph(session)
        write("Mine", on: session)
        await session.saveReview()
        await session.openSettings()
        let state = try await stored(a)
        XCTAssertNotNil(state.keptShot)
        session.active = true
        await session.refresh()
        XCTAssertEqual(session.draft?.photo, photo)
        XCTAssertEqual(session.captionDraft.caption?.text, "Mine")
        try await checkNothingIsKept(a)
    }

    // MARK: Whom it is for

    /// Marked in Send To, or the one whose chat it answers.
    private func take(video: Bool, for friend: UUID, marked: Bool, in session: Session) async throws {
        if !marked {
            session.page = .chats
            session.path = [.conversation(friend)]
            await session.refresh()
            session.capture(for: friend)
        }
        if video { try await film(session) } else { try photograph(session) }
        write("Mine", on: session)
        if marked {
            session.shotOptions.recipient = .direct(friend)
            session.shotOptions.story = false
            await session.videoReview?.bind(session.pairing.vault.viewingAccess(for: friend))
        }
    }

    func testWithoutTheFriendItIsRemoved() async throws {
        let phones = try await phones(), (a, b) = (phones[0], phones[1])
        let friend = try await a.state().contacts[b.id]
        for marked in [false, true] {
            let session = try await session(a)
            try await take(video: false, for: b.id, marked: marked, in: session)
            await openSettings(session)
            try await a.vault.transaction { try $0.removeFriend(b.card, now: 1) }
            let next = try await launch(a)
            XCTAssertNil(next.review)
            XCTAssertNil(next.alert)
            XCTAssertEqual(next.path, [])
            try await checkNothingIsKept(a)
            next.leave()
            try await a.vault.transaction { $0.contacts[b.id] = friend }
        }
    }

    /// The trip changes nothing about it. Saving needs nobody to send to.
    func testAFriendWhoCannotBeSentToEndsOnlyWhatEndsWithoutTheTrip() async throws {
        let phones = try await phones(), (a, b) = (phones[0], phones[1])
        func trust(_ value: Bool) async throws { try await a.vault.transaction { $0.contacts[b.id]?.changed = !value } }
        for marked in [false, true] {
            for isVideo in [false, true] {
                let reason = "\(marked ? "marked" : "reply"), \(isVideo ? "video" : "photo")"
                let session = try await session(a)
                try await take(video: isVideo, for: b.id, marked: marked, in: session)
                session.setActive(false)
                try await trust(false)
                session.active = true
                await session.refresh()
                let stays = session.review != nil
                XCTAssertEqual(stays, marked || !isVideo, reason)
                session.leave()
                try await trust(true)

                let traveler = try await self.session(a)
                try await take(video: isVideo, for: b.id, marked: marked, in: traveler)
                await openSettings(traveler)
                try await trust(false)
                let next = try await launch(a)
                XCTAssertEqual(next.review != nil, stays, reason)
                XCTAssertEqual(next.videoReview != nil, stays && isVideo, reason)
                XCTAssertEqual(next.path, marked || !stays ? [] : [.conversation(b.id), .capture(b.id)], reason)
                XCTAssertNil(next.alert, reason)
                try await checkNothingIsKept(a, reason)
                if stays {
                    await next.refresh()
                    XCTAssertTrue(next.canReviewPhoto, reason)
                    XCTAssertEqual(next.captionDraft.caption?.text, "Mine", reason)
                    if isVideo {
                        await next.sendVideo(playback: .once, retention: .replay, to: .direct(b.id), audience: nil, policy: nil)
                    } else {
                        await next.sendPhoto(to: b.id, seconds: nil, retention: .replay, expectedPolicy: nil)
                    }
                    let history = try await a.state().history
                    XCTAssertTrue(history.isEmpty, reason)
                    XCTAssertNotNil(next.review, reason)
                    let before = await library.added
                    await library.allow()
                    await next.saveReview()
                    let after = await library.added
                    XCTAssertEqual(after, before + 1, reason)
                    XCTAssertNil(next.alert, reason)
                    await library.deny()
                }
                next.leave()
                try await trust(true)
            }
        }
    }

    func testTheScreenSaysThatAFriendCannotBeSentTo() async throws {
        let phones = try await phones(), (a, b) = (phones[0], phones[1])
        try await a.vault.transaction { $0.username = Username(name: "Avery", at: 1) }
        for marked in [false, true] {
            let session = try await session(a), name = try XCTUnwrap(session.friend(b.id)).groupName
            try await take(video: false, for: b.id, marked: marked, in: session)
            await openSettings(session)
            try await a.vault.transaction { $0.contacts[b.id]?.changed = true }
            let next = try await launch(a)
            try show(RootView(session: next), next)
            try await wait("the review") { spoken.contains { $0.label == (marked ? "Send To" : "Discard and Open Chats") } }
            XCTAssertTrue(spoken.contains { $0.label == "Save to camera roll" && $0.isEnabled })
            XCTAssertEqual(spoken.contains { $0.label == "Choose a connected friend or an active group in Chats to send a snap." }, !marked)
            XCTAssertFalse(spoken.contains { "\($0)".contains(name) }, "\(spoken)")
            next.leave()
            try await a.vault.transaction { $0.contacts[b.id]?.changed = false }
        }
    }

    func testAPausedGroupComesBackAndSaysSo() async throws {
        let (_, me, other, roster) = try await group(), thread = ConversationID.group(roster.id)
        try await me.vault.transaction { $0.username = Username(name: "Avery", at: 1) }
        let session = try await session(me)
        session.page = .chats
        session.path = [.conversation(thread)]
        await session.refresh()
        session.capture(for: thread)
        try photograph(session)
        await openSettings(session)
        try await me.vault.transaction { $0.contacts[other.id]?.changed = true }
        let next = try await launch(me)
        XCTAssertNotNil(next.draft)
        XCTAssertTrue(next.canReviewPhoto)
        XCTAssertEqual(next.destination(for: roster.id)?.canSend, false)
        try show(RootView(session: next), next)
        try await wait("the notice") { spoken.contains { $0.label == "Sending paused. Check group details." } }
        XCTAssertFalse(spoken.contains { $0.label.hasPrefix("Send limited view to") && $0.isEnabled })
        await library.allow()
        await next.saveReview()
        let saved = await library.added
        XCTAssertEqual(saved, 1)
        try await checkNothingIsKept(me)
    }

    func testAGroupThatChangedAsksBeforeSending() async throws {
        let (creator, me, other, roster) = try await group(), thread = ConversationID.group(roster.id)
        for marked in [false, true] {
            let session = try await session(me)
            if marked {
                try photograph(session)
                await session.refresh()
                session.shotOptions.recipient = thread
                session.photoReview = try XCTUnwrap(session.destination(for: roster.id))
            } else {
                session.page = .chats
                session.path = [.conversation(thread)]
                await session.refresh()
                session.capture(for: thread)
                try photograph(session)
            }
            let reviewed = try XCTUnwrap(session.photoReview).roster
            await openSettings(session)
            if marked {
                try await creator.service.remove(other.id, from: creator.state().roster(for: roster.id))
                try await me.service.refresh()
            }
            let next = try await launch(me)
            XCTAssertNotNil(next.draft)
            XCTAssertTrue(next.canReviewPhoto)
            XCTAssertEqual(next.path, marked ? [] : [.conversation(thread), .capture(thread)])
            for _ in 0..<2 {
                let prior = try XCTUnwrap(next.photoReview), current = try XCTUnwrap(next.destination(for: roster.id))
                XCTAssertEqual(prior.roster, reviewed)
                XCTAssertEqual(current.change(since: prior), marked ? "Group members changed" : nil)
                XCTAssertEqual(current.recipients.count, marked ? 1 : 2)
                await next.refresh()
            }
            try await checkNothingIsKept(me)
            next.leave()
        }
    }

    func testWithoutTheGroupItIsRemoved() async throws {
        let (_, me, _, roster) = try await group(), thread = ConversationID.group(roster.id)
        let session = try await session(me)
        session.page = .chats
        session.path = [.conversation(thread)]
        await session.refresh()
        session.capture(for: thread)
        try await film(session)
        await openSettings(session)
        try await me.vault.transaction { $0.groups[roster.id]?.archive() }
        let next = try await launch(me)
        XCTAssertNil(next.review)
        XCTAssertNil(next.alert)
        try await checkNothingIsKept(me)
    }

    // MARK: The store

    func testRemovingItCutsTheLogAtOnce() async throws {
        let a = try await phones()[0]
        for (isVideo, seconds) in [(false, 5.0), (true, 5), (false, 601)] {
            let session = try await session(a, vault: Vault(namespace: a.namespace)), rests = try rest()
            rests.follow(session)
            if isVideo { try await film(session) } else { try photograph(session) }
            await openSettings(session)
            // The next launch has the store to itself.
            try await wait("the end of the last one") { rests.ended.value == 1 }
            let folder = StoreLocation.namespace(a.namespace).directory
            let log = folder.appending(path: "store.sqlite-wal")
            // Nothing cuts it later, so only the removal can have done it.
            let vault = try Vault(location: .namespace(a.namespace), moving: nil, pauseBeforeCut: { try await Task.sleep(for: .seconds(600)) })
            try await vault.transaction { $0.friendRequestName = "\(isVideo) \(seconds)" }
            XCTAssertGreaterThan(try XCTUnwrap(FileManager.default.attributesOfItem(atPath: log.path)[.size] as? Int), 0)
            clock.update { $0 += seconds }
            let next = try await self.session(a, vault: vault)
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: log.path)[.size] as? Int, 0)
            try await checkNothingIsKept(a)
            next.leave()
        }
    }

    func testTheStoreRestsWithItUntilTheReturn() async throws {
        let a = try await phones()[0], rests = try rest(), session = try await session(a)
        rests.follow(session)
        let bytes = try await film(session)
        await openSettings(session)
        try await wait("the end") { rests.ended.value == 1 }
        let log = StoreLocation.namespace(a.namespace).directory.appending(path: "store.sqlite-wal")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: log.path)[.size] as? Int, 0)
        do {
            try await a.vault.transaction { $0.dropKeptShot() }
            XCTFail("The store rests")
        } catch is CancellationError {}
        let state = try await stored(a)
        XCTAssertNotNil(state.keptShot)
        session.setActive(true)
        try await XCTUnwrap(session.returning).value
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(session.videoReview).draft.url), bytes)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: log.path)[.size] as? Int, 0)
        try await checkNothingIsKept(a)
    }

    /// It can never be opened again. Everything else goes on.
    func testWithoutItsFileItIsGoneAndTheRestIsStored() async throws {
        let a = try await phones()[0]
        for isVideo in [false, true] {
            for damaged in [false, true] {
                let session = try await session(a)
                if isVideo { try await film(session) } else { try photograph(session) }
                await openSettings(session)
                let folder = StoreLocation.namespace(a.namespace).directory
                let name = try XCTUnwrap((files(a).photos + files(a).videos).first)
                let file = isVideo ? folder.appending(path: "videos/committed/\(name)/0.part") : folder.appending(path: name)
                if damaged {
                    var bytes = try Data(contentsOf: file)
                    bytes[bytes.count / 2] ^= 1
                    try bytes.write(to: file)
                } else {
                    try FileManager.default.removeItem(at: file)
                }
                let next = try await launch(a)
                XCTAssertTrue(next.loaded)
                XCTAssertNil(next.review)
                XCTAssertNil(next.alert)
                try await next.pairing.vault.transaction { $0.friendRequestName = "\(isVideo) \(damaged)" }
                try await checkNothingIsKept(a)
                next.leave()
            }
        }
    }

    func testAClipWaitsForSpace() async throws {
        let a = try await phones()[0], session = try await session(a), bytes = try await film(session)
        await openSettings(session)
        let full = try await self.session(a, vault: Vault(namespace: a.namespace, videoCapacity: { _ in 0 }))
        XCTAssertTrue(full.loaded)
        XCTAssertNil(full.review)
        XCTAssertNil(full.alert)
        try await full.pairing.vault.transaction { $0.friendRequestName = "The rest is stored" }
        let state = try await stored(a)
        XCTAssertNotNil(state.keptShot)
        full.leave()
        let next = try await launch(a)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(next.videoReview).draft.url), bytes)
        try await checkNothingIsKept(a)
    }
}

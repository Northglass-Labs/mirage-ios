import Photos
import SwiftUI
import UIKit
import XCTest
@testable import Mirage

@MainActor
final class SavesTests: XCTestCase {
    private let namespaces = (0..<4).map { _ in UUID() }
    private let mail = ReactionRelay()
    private let library = FakeLibrary()
    private var sessions: [Session] = []

    override func tearDown() async throws {
        for session in sessions { session.leave() }
        sessions = []
        await library.clear()
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: id.uuidString))
        }
    }

    // MARK: Setup

    private func friends(firstIsOlder: Bool = false) async throws -> (GroupPhone, GroupPhone) {
        let (a, b, _, _) = try await mail.groups.phones(namespaces)
        let phones = try [a, b].map { phone in
            GroupPhone(namespace: phone.namespace, card: phone.card, vault: phone.vault,
                       relay: try Relay(base: phone.relay.base) { [mail] in try await mail.respond($0) })
        }
        if firstIsOlder { await mail.downgrade(phones[0].id) }
        // Each learns which version the other has before anything is sent.
        for phone in phones { try await phone.sync() }
        return (phones[0], phones[1])
    }

    private func photo(_ shade: CGFloat = 0.5) throws -> SealedPhoto {
        try PhotoCodec.prepare(UIGraphicsImageRenderer(size: CGSize(width: 90, height: 180)).jpegData(withCompressionQuality: 1) {
            UIColor(white: shade, alpha: 1).setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 90, height: 180))
        })
    }

    /// The item as it is on the other phone.
    private func send(_ photo: SealedPhoto, _ retention: Retention = .saved, from a: GroupPhone, to b: GroupPhone) async throws -> UUID {
        let message = try await a.exchange.send(photo, to: b.id, seconds: nil, retention: retention, expectedPolicy: .initial)
        for phone in [a, b] { try await phone.sync() }
        return try await item(message, on: b)
    }

    private func item(_ message: UUID, on phone: GroupPhone) async throws -> UUID {
        let state = try await phone.state()
        return try XCTUnwrap(state.history.values.first { !$0.isNotice && $0.reference?.message == message }).id
    }

    /// The first save was explained long ago, unless it is what the test is about.
    private func session(_ phone: GroupPhone, vault: Vault? = nil, explained: Bool = true, chat: UUID? = nil,
                         wall: @escaping () -> Date = Date.init) async throws -> Session {
        let vault = vault ?? phone.vault
        if explained { try await vault.transaction { $0.cameraRollExplained = true } }
        let session = Session(vault: vault, relay: phone.relay, camera: Camera(), wall: wall)
        session.saves.library = library
        session.active = true
        if let chat {
            session.page = .chats
            session.path = [.conversation(chat)]
        }
        await session.refresh()
        sessions.append(session)
        return session
    }

    private nonisolated static func notices(_ vault: Vault) async throws -> [PendingEvent] {
        try await vault.inspect { state, _ in
            (state.pendingEvents ?? [:]).values.filter { if case .saved = $0.kind { true } else { false } }
        }
    }

    private func rows(_ phone: GroupPhone) async throws -> Int {
        try await phone.state().history.values.count { if case .savedNotice = $0.content { true } else { false } }
    }

    private func wait(_ reason: String, line: UInt = #line, until done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !done() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out: \(reason)", line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private func expect(asked: Int, added: Int, line: UInt = #line) async {
        let counts = await [library.asked, library.added]
        XCTAssertEqual(counts, [asked, added], line: line)
    }

    // MARK: Received and sent as Save in chat

    func testFirstSaveIsExplainedOnceAndEachSaveIsTold() async throws {
        let (a, b) = try await friends()
        let id = try await send(photo(), from: a, to: b)
        let session = try await session(b, explained: false, chat: a.id)
        await session.saveItem(id)
        XCTAssertEqual(session.saves.question, .first(.item(id)))
        XCTAssertEqual(session.saves.question?.message,
                       "The copy leaves Mirage. Chat timers won’t delete it, and iCloud Photos may upload it.")
        XCTAssertTrue(session.saves.covers)
        await expect(asked: 0, added: 0)
        // Turned down, so it is asked again.
        session.saves.question = nil
        await session.saveItem(id)
        XCTAssertEqual(session.saves.question, .first(.item(id)))
        await library.whileAsking {
            let waiting = try? await Self.notices(b.vault)
            XCTAssertEqual(waiting?.count, 0, "Permission comes before the notice")
        }
        await library.whileAdding {
            let waiting = try? await Self.notices(b.vault)
            XCTAssertEqual(waiting?.map { $0.save?.count }, [1], "The notice waits for Photos")
        }
        await session.confirmFirstSave(.item(id))
        XCTAssertNil(session.saves.question)
        XCTAssertNotNil(session.saves.saved)
        XCTAssertNil(session.alert)
        await expect(asked: 1, added: 1)
        await library.whileAsking(nil)
        await library.whileAdding(nil)
        for phone in [b, a] { try await phone.sync() }
        let told = try await rows(a)
        XCTAssertEqual(told, 1)

        await session.saveItem(id)
        XCTAssertNil(session.saves.question)
        await expect(asked: 2, added: 2)
    }

    func testDeniedAccessAddsNothingAndOffersSettings() async throws {
        let (a, b) = try await friends()
        let id = try await send(photo(), from: a, to: b)
        let session = try await session(b, chat: a.id)
        await library.deny()
        await session.saveItem(id)
        XCTAssertEqual(session.saves.question, .settings)
        XCTAssertFalse(session.saves.busy)
        await expect(asked: 1, added: 0)
        let state = try await b.state()
        XCTAssertNil(state.history[id]?.saveNotice)
        let waiting = try await Self.notices(b.vault)
        XCTAssertEqual(waiting.count, 0)
    }

    func testFriendWithoutBuild7HasToUpdateFirst() async throws {
        let (a, b) = try await friends()
        let id = try await send(photo(), from: a, to: b)
        try await b.vault.transaction { $0 = try $0.without(["takesSaveNotices", "build7Peers"]) }
        let session = try await session(b, explained: false, chat: a.id)
        let name = try XCTUnwrap(session.friend(a.id)?.name)
        await session.saveItem(id)
        XCTAssertEqual(session.alert, "This can’t be saved, because \(name)’s version of Mirage can’t show save notices yet. "
                       + "Once they update, you can save new photos and videos they send as Save in chat.")
        XCTAssertNil(session.saves.question)
        await expect(asked: 0, added: 0)
    }

    func testItemFromBeforeAFriendUpdatedSaysWhyItCannotBeSaved() async throws {
        let (a, b) = try await friends()
        let id = try await send(photo(), from: a, to: b)
        try await b.vault.transaction { $0 = try $0.without(["takesSaveNotices"]) }
        let session = try await session(b, explained: false, chat: a.id)
        let name = try XCTUnwrap(session.friend(a.id)?.name)
        await session.saveItem(id)
        XCTAssertEqual(session.alert, "This is from before you and \(name) had both updated Mirage, so it can’t be saved.")
        XCTAssertNil(session.saves.question)
        await expect(asked: 0, added: 0)
    }

    func testDirectItemReceivedOnBuild6NamesTheFriend() async throws {
        let (a, b) = try await friends()
        let id = try await send(photo(), from: a, to: b)
        try await b.vault.transaction { state in
            state = try state.without(["takesSaveNotices", "build7Peers", "directMessage", "directGeneration"])
        }
        let session = try await session(b, explained: false, chat: a.id)
        let name = try XCTUnwrap(session.friend(a.id)?.name)
        await session.saveItem(id)
        XCTAssertEqual(session.alert, "This can’t be saved, because \(name)’s version of Mirage can’t show save notices yet. "
                       + "Once they update, you can save new photos and videos they send as Save in chat.")
        session.alert = nil
        try await b.vault.transaction { $0.build7Peers = [a.id] }
        await session.saveItem(id)
        XCTAssertEqual(session.alert, "This is from before you and \(name) had both updated Mirage, so it can’t be saved.")
        XCTAssertNil(session.saves.question)
        await expect(asked: 0, added: 0)
    }

    func testItemOpenedTooLateSaysWhyItCannotBeSaved() async throws {
        let (a, b) = try await friends()
        let id = try await send(photo(), from: a, to: b)
        try await b.vault.transaction { state in
            state.history[id]?.issuedAt -= 31 * 86_400_000
            state.markSeen(id, at: Date())
        }
        let session = try await session(b, explained: false, chat: a.id)
        await session.saveItem(id)
        XCTAssertEqual(session.alert, "This wasn’t opened within 30 days of being sent, so it can’t be saved.")
        XCTAssertNil(session.saves.question)
        await expect(asked: 0, added: 0)
    }

    func testMarkedItemIsSavedBeforeTheFriendsVersionIsKnownAndToldAfter() async throws {
        let (a, b) = try await friends(firstIsOlder: true)
        let id = try await send(photo(), from: a, to: b)
        let session = try await session(b, chat: a.id)
        let before = await mail.sends(to: a.id).count
        await session.saveItem(id)
        XCTAssertNil(session.alert)
        XCTAssertNotNil(session.saves.saved)
        await expect(asked: 1, added: 1)
        for phone in [b, a, b] { try await phone.sync() }
        let state = try await b.state()
        XCTAssertNotEqual(state.build7Peers?.contains(a.id), true)
        var waiting = try await Self.notices(b.vault)
        XCTAssertEqual(waiting.count, 1)
        XCTAssertNil(waiting.first?.packet)
        let after = await mail.sends(to: a.id).count
        XCTAssertEqual(after, before, "Held until A's version is known")
        var told = try await rows(a)
        XCTAssertEqual(told, 0)

        await mail.upgrade(a.id)
        for phone in [b, b, a, b] { try await phone.sync() }
        told = try await rows(a)
        XCTAssertEqual(told, 1)
        waiting = try await Self.notices(b.vault)
        XCTAssertTrue(waiting.isEmpty, "A's phone confirmed it")
    }

    func testViewOnceAndReplayableSnapsAreNeverSaved() async throws {
        let (a, b) = try await friends()
        for retention in [Retention.once, .replay] {
            let message = try await a.exchange.send(photo(), to: b.id, seconds: nil, retention: retention, expectedPolicy: .initial)
            for phone in [a, b] { try await phone.sync() }
            for phone in [a, b] {
                let id = try await item(message, on: phone)
                let session = try await session(phone, chat: phone.id == a.id ? b.id : a.id)
                await session.saveItem(id)
                XCTAssertEqual(session.alert, "This can’t be saved any more.")
                guard phone.id == b.id else { continue }
                _ = try await session.viewer.open(id, now: Date())
                XCTAssertTrue(session.viewer.isPresenting)
                XCTAssertNil(session.viewer.savedItem)
                session.viewer.dismiss()
                guard retention == .replay else { continue }
                _ = try session.viewer.replay(id)
                XCTAssertTrue(session.viewer.isPresenting)
                XCTAssertNil(session.viewer.savedItem)
                await session.saveItem(id)
                session.viewer.dismiss()
            }
        }
        await expect(asked: 0, added: 0)
    }

    func testOpenedSavedPhotoOffersToBeSavedOnBothPhones() async throws {
        let (a, b) = try await friends()
        let received = try await send(photo(), from: a, to: b)
        let sent = try await unwrap(a.state().history.values.first).id
        for (phone, peer, id) in [(a, b, sent), (b, a, received)] {
            let session = try await session(phone, chat: peer.id)
            XCTAssertNil(session.viewer.savedItem)
            _ = try await session.viewer.open(id, now: Date())
            XCTAssertEqual(session.viewer.savedItem, id)
            await session.saveItem(id)
            XCTAssertNil(session.alert)
            // Nobody else needs to know about your own.
            let waiting = try await Self.notices(phone.vault)
            XCTAssertEqual(waiting.count, phone.id == b.id ? 1 : 0)
        }
        await expect(asked: 2, added: 2)
    }

    private func unwrap<T>(_ value: T?) throws -> T { try XCTUnwrap(value) }

    // A view-once snap behind the question would be spent without being seen.
    func testNoSnapFollowsBehindAQuestion() async throws {
        let (a, b) = try await friends()
        let saved = try await send(photo(), from: a, to: b)
        let once = try await send(photo(0.2), .once, from: a, to: b)
        let session = try await session(b, explained: false)
        session.page = .chats
        session.viewer.tapDelay = .zero
        session.openSnaps(in: .direct(a.id))
        try await wait("the saved photo") { session.viewer.savedItem == saved }
        await session.saveItem(saved)
        XCTAssertNotNil(session.saves.question)
        session.viewer.didDisplay()
        session.viewer.tap()
        try await wait("the end") { !session.showsSnaps }
        let state = try await b.state()
        XCTAssertEqual(state.history[once]?.isUnread, true)
    }

    // MARK: Interruptions

    func testTheQuestionFromIOSDoesNotStopTheSave() async throws {
        let (a, b) = try await friends()
        let id = try await send(photo(), from: a, to: b)
        let session = try await session(b, chat: a.id)
        await library.whileAsking {
            await MainActor.run { session.setActive(false) }
            try? await Task.sleep(for: .milliseconds(20))
            // The answer can come first.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(100))
                session.setActive(true)
            }
        }
        await session.saveItem(id)
        XCTAssertNil(session.alert)
        await expect(asked: 1, added: 1)

        // Leaving Mirage at that point ends it, before anything started.
        await library.whileAsking { await MainActor.run { session.leave() } }
        await session.saveItem(id)
        XCTAssertNil(session.alert)
        XCTAssertFalse(session.saves.busy)
        await expect(asked: 2, added: 1)
    }

    // iOS may answer much later, or never.
    func testLeavingLetsGoOfAQuestionAndItsLateAnswerChangesNothing() async throws {
        let (a, b) = try await friends()
        let id = try await send(photo(), from: a, to: b)
        let session = try await session(b)
        typealias Answer = CheckedContinuation<Void, Never>
        func ask() async -> Shared<Answer?> {
            let answer = Shared<Answer?>(nil)
            await library.whileAsking { await withCheckedContinuation { answer.value = $0 } }
            return answer
        }
        for copying in [false, true] {
            let first = await ask()
            let old = Task { await session.saveItem(id) }
            try await wait("the question") { first.value != nil }
            XCTAssertTrue(session.saves.covers)
            session.leave()
            XCTAssertFalse(session.saves.covers, "The screen takes touches again")
            XCTAssertFalse(session.saves.busy)

            session.setActive(true)
            await session.refresh()
            let second = await ask()
            if copying {
                await library.whileAsking(nil)
                _ = try await reviewVideo(session)
            }
            let caption = session.captionDraft.caption
            let new = Task {
                if copying { await session.saveReview(caption: caption) } else { await session.saveItem(id) }
            }
            try await wait("the newer save") { copying ? (session.saves.progress ?? 0) > 0.2 : second.value != nil }
            first.value?.resume()
            await old.value
            XCTAssertTrue(session.saves.covers)
            XCTAssertTrue(session.saves.busy)
            XCTAssertNil(session.saves.question)
            XCTAssertNil(session.alert)
            // It still knows whether it was copying.
            if copying { session.leave() } else { second.value?.resume() }
            await new.value
            XCTAssertEqual(session.saves.saved == nil, copying)
            XCTAssertEqual(session.alert, copying ? "Saving stopped because you left Mirage. Nothing was saved." : nil)
            XCTAssertFalse(session.saves.covers)
            XCTAssertFalse(session.saves.busy)
            if let saved = session.saves.saved { session.saves.showedSaved(saved) }
        }
        await expect(asked: 4, added: 1)
    }

    func testACrashAfterPhotosSavedStillTellsTheSender() async throws {
        let (a, b) = try await friends()
        let id = try await send(photo(), from: a, to: b)
        let session = try await session(b, chat: a.id)
        await library.whileAdding {
            // As the next launch finds it, if Mirage ends here.
            guard let relaunched = try? Vault(namespace: b.namespace), let waiting = try? await Self.notices(relaunched)
            else { return XCTFail("No vault") }
            XCTAssertEqual(waiting.count, 1)
            XCTAssertNil(waiting.first?.save, "It can be sent")
        }
        await session.saveItem(id)
        for phone in [b, a] { try await phone.sync() }
        let told = try await rows(a)
        XCTAssertEqual(told, 1)
    }

    func testWhatPhotosDidIsStoredOnceTheVaultCanBe() async throws {
        let (a, b) = try await friends()
        let id = try await send(photo(), from: a, to: b), locked = Shared(false)
        let vault = try Vault(namespace: b.namespace, writeFile: { data, url, options in
            if locked.value { throw CocoaError(.fileWriteNoPermission) }
            try data.write(to: url, options: options)
        })
        let session = try await session(b, vault: vault, chat: a.id)
        await library.whileAdding { locked.value = true }
        for fails in [true, false] {
            await library.fail(fails ? CocoaError(.fileReadNoPermission) : nil)
            await session.saveItem(id)
            XCTAssertEqual(session.saves.saved == nil, fails)
            var waiting = try await Self.notices(vault)
            XCTAssertEqual(waiting.map { $0.save?.count }, [1], "Nobody is told yet")
            await session.refresh()
            waiting = try await Self.notices(vault)
            XCTAssertEqual(waiting.map { $0.save?.count }, [1])
            locked.value = false
            await session.refresh()
            waiting = try await Self.notices(vault)
            XCTAssertEqual(waiting.count, fails ? 0 : 1)
            XCTAssertNil(waiting.first?.save)
            session.alert = nil
        }
        let state = try await b.state()
        XCTAssertNotNil(state.history[id]?.saveNotice)
    }

    // MARK: In review

    /// A captioned clip in review, long enough to be interrupted.
    private func reviewVideo(_ session: Session) async throws -> VideoDraft {
        let clip = try await TestClip.record(session.pairing.vault.videoFiles, frames: 60)
        session.finishCapture(clip, generation: session.camera.generation)
        XCTAssertNotNil(session.videoReview)
        session.captionDraft.type("Hello")
        return clip
    }

    func testReviewedPhotoIsSavedAsItWouldBeSentAndCanStillBeSent() async throws {
        let (a, b) = try await friends()
        let session = try await session(a)
        let photo = try photo(), draft = Draft(photo: photo, image: try PhotoCodec.render(photo))
        session.draft = draft
        XCTAssertTrue(session.canSaveReview)
        session.captionDraft.type("Hello")
        session.captionDraft.start()
        XCTAssertFalse(session.canSaveReview, "Text is being typed")
        await session.saveReview(caption: session.captionDraft.caption)
        await expect(asked: 0, added: 0)
        session.captionDraft.finish()
        let caption = try XCTUnwrap(session.captionDraft.caption)
        await session.saveReview(caption: caption)
        XCTAssertNotNil(session.saves.saved)
        await expect(asked: 1, added: 1)
        let saved = try await unwrap(library.photos.first)
        XCTAssertEqual(saved, try PhotoCodec.copy(PhotoCodec.adding(caption, to: photo)))
        XCTAssertEqual(session.draft?.photo, photo)
        XCTAssertEqual(session.captionDraft.caption, caption)
        XCTAssertTrue(session.canSaveReview)
        let state = try await a.state()
        XCTAssertTrue(state.pendingEvents?.isEmpty != false)
        XCTAssertTrue(state.history.isEmpty)
        await session.sendPhoto(to: b.id, seconds: nil, retention: .once, expectedPolicy: nil)
        XCTAssertNil(session.draft)
        XCTAssertNil(session.alert)
    }

    func testReviewedVideoIsSavedAsItWouldBeSentAndStays() async throws {
        let (_, b) = try await friends()
        let session = try await session(b)
        let clip = try await reviewVideo(session)
        session.videoReview?.toggleMute()
        await session.saveReview(caption: session.captionDraft.caption)
        XCTAssertNil(session.alert)
        XCTAssertNil(session.saves.progress)
        await expect(asked: 1, added: 1)
        let copy = try await unwrap(library.videos.first)
        XCTAssertNotEqual(try Data(contentsOf: copy), try Data(contentsOf: clip.url))
        XCTAssertTrue(session.videoReview?.draft === clip)
        XCTAssertNotNil(session.captionDraft.caption)
        XCTAssertTrue(session.canSaveReview)
        let scratch = try FileManager.default.contentsOfDirectory(atPath: b.vault.videoFiles.scratch.path)
        XCTAssertEqual(scratch, [clip.url.lastPathComponent])
        let state = try await b.state()
        XCTAssertTrue(state.pendingEvents?.isEmpty != false)
        session.discardReview()
    }

    func testAnInterruptedCopySavesNothingAndLeavesNoFiles() async throws {
        let (_, b) = try await friends()
        let session = try await session(b)
        let endings: [(String, String?, () -> Void)] = [
            ("cancel", nil, { session.saves.stop(.user) }),
            ("call", "Saving stopped for a call. Nothing was saved.", {
                NotificationCenter.default.post(name: CallMonitor.began, object: nil)
            }),
            ("discard", "Saving stopped because the review closed. Nothing was saved.", { session.discardReview() }),
            ("leave", "Saving stopped because you left Mirage. Nothing was saved.", { session.leave() })
        ]
        for (name, message, end) in endings {
            session.setActive(true)
            await session.refresh()
            session.alert = nil
            let clip = try await reviewVideo(session)
            let caption = try XCTUnwrap(session.captionDraft.caption)
            let save = Task { await session.saveReview(caption: caption) }
            try await wait(name) { (session.saves.progress ?? 0) > 0.2 }
            XCTAssertTrue(session.saves.covers)
            end()
            await save.value
            XCTAssertFalse(session.saves.busy, name)
            XCTAssertFalse(session.saves.covers, name)
            XCTAssertNil(session.saves.saved, name)
            XCTAssertEqual(session.alert, message, name)
            let kept = session.videoReview != nil
            XCTAssertEqual(kept, !["discard", "leave"].contains(name), name)
            let scratch = try FileManager.default.contentsOfDirectory(atPath: b.vault.videoFiles.scratch.path)
            XCTAssertEqual(scratch, kept ? [clip.url.lastPathComponent] : [], name)
            session.discardReview()
        }
        let attempts = await library.attempts
        XCTAssertEqual(attempts, 0)
    }

    // MARK: Videos in a chat

    /// B holds a video that A sent as Save in chat. Their relay takes videos and photos.
    private func sendVideo(_ caption: SnapCaption?, playback: VideoPlayback = .once,
                           frames: Int = 60) async throws -> (GroupPhone, GroupPhone, sent: UUID, received: UUID) {
        let mailbox = VideoMailbox()
        let (first, second, _, _) = try await mailbox.groups.phones(namespaces)
        let phones = try [first, second].map { phone in
            GroupPhone(namespace: phone.namespace, card: phone.card, vault: phone.vault,
                       relay: try Relay(base: phone.relay.base) { try await mailbox.respond($0) })
        }
        let (a, b) = (phones[0], phones[1])
        for phone in phones { try await drain(phone) }
        let files = try a.vault.videoFiles, clip = try await TestClip.record(files, frames: frames)
        var metadata = clip.metadata
        metadata.caption = caption
        let preflight = try await a.exchange.preflightVideo(to: .direct(b.id), audience: nil, needs: metadata.capability)
        let sealed = try files.sealRecording(file: clip.url, id: UUID())
        _ = try await a.exchange.sendVideo(sealed, draft: metadata, reviewed: preflight, playback: playback,
                                           retention: .saved, expectedPolicy: .initial)
        for phone in [a, b, a] { try await drain(phone) }
        clip.discard()
        func video(_ phone: GroupPhone) async throws -> UUID {
            try await unwrap(phone.state().history.values.first { $0.savedKind == .video }).id
        }
        return (a, b, try await video(a), try await video(b))
    }

    private func drain(_ phone: GroupPhone) async throws {
        for _ in 0..<8 where try await !phone.exchange.sync(now: Date()) { return }
        XCTFail("Sync goes on")
    }

    func testChatVideoIsSavedWithItsTextOnBothPhonesAndStaysUnopened() async throws {
        for caption in [SnapCaption(text: "Hello", y: 0.3), nil] {
            let (a, b, sent, received) = try await sendVideo(caption, frames: 15)
            for (phone, peer, id) in [(a, b, sent), (b, a, received)] {
                let before = try await unwrap(phone.state().history[id])
                let session = try await session(phone, chat: peer.id)
                await session.saveItem(id)
                XCTAssertNil(session.alert)
                XCTAssertNotNil(session.saves.saved)
                let copy = try await ClipFrame(try unwrap(await library.videos.last))
                XCTAssertEqual(copy.size, CGSize(width: 1080, height: 1920))
                let place = CaptionLayout(try XCTUnwrap(SnapCaption(text: "Hello", y: 0.3)), picture: copy.size).band.midY / 1920
                // The clip is one color down to its middle.
                let shade = copy.color(0.1, place)[1] / copy.color(0.1, 0.1)[1]
                XCTAssertEqual(shade, caption == nil ? 1 : 0.4, accuracy: 0.05)
                let waiting = try await Self.notices(phone.vault)
                XCTAssertEqual(waiting.map { $0.save?.count }, phone.id == b.id ? [nil] : [])
                let after = try await unwrap(phone.state().history[id])
                XCTAssertEqual(after.isUnread, before.isUnread)
                XCTAssertEqual(after.seenAt, before.seenAt)
                XCTAssertEqual(after.deadline, before.deadline)
                if phone.id == b.id {
                    XCTAssertTrue(after.isUnread)
                    XCTAssertNil(after.deadline)
                }
                session.leave()
            }
            try await tearDown()
        }
    }

    func testSavingAPhotoLeavesItUnopened() async throws {
        let (a, b) = try await friends()
        let id = try await send(photo(), from: a, to: b)
        // Chats, as opening the chat could show the photo.
        let session = try await session(b)
        await session.saveItem(id)
        await expect(asked: 1, added: 1)
        let item = try await unwrap(b.state().history[id])
        XCTAssertTrue(item.isUnread)
        XCTAssertNil(item.seenAt)
        XCTAssertNil(item.deadline)
    }

    func testACopyEndsWhenItsItemExpires() async throws {
        let (a, b, _, id) = try await sendVideo(SnapCaption(text: "Hello", y: 0.3))
        let opened = Date()
        try await b.vault.transaction { $0.markSeen(id, at: opened) }
        let deadline = try await unwrap(b.state().history[id]?.deadline)
        var now = deadline - 60
        let session = try await session(b, chat: a.id, wall: { now })
        let save = Task { await session.saveItem(id) }
        try await wait("a start") { (session.saves.progress ?? 0) > 0.2 }
        now = deadline
        var last = 0.0
        while session.saves.busy {
            last = max(last, session.saves.progress ?? 0)
            try await Task.sleep(for: .milliseconds(1))
        }
        await save.value
        XCTAssertLessThan(last, 0.9, "It went on to the end")
        XCTAssertEqual(session.alert, "This can’t be saved any more.")
        let attempts = await library.attempts
        XCTAssertEqual(attempts, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: b.vault.videoFiles.scratch.path), [])
    }

    // MARK: Snaps behind a save

    /// The save's own questions and copy come first, whatever is tapped or ends behind them.
    private func openFromChats(_ session: Session, _ peer: UUID, showing id: UUID) async throws {
        session.page = .chats
        session.viewer.tapDelay = .zero
        session.openSnaps(in: .direct(peer))
        try await wait("the saved one") { session.viewer.savedItem == id && !session.viewer.isWaitingForFrame }
        session.viewer.didDisplay()
    }

    private func mount(_ session: Session) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: SnapView().environment(session))
        window.isHidden = false
        return window
    }

    func testATapUntilIOSAnswersOpensNothing() async throws {
        let (a, b) = try await friends()
        let saved = try await send(photo(), from: a, to: b)
        let once = try await send(photo(0.2), .once, from: a, to: b)
        let session = try await session(b, explained: false)
        try await openFromChats(session, a.id, showing: saved)
        await session.saveItem(saved)
        await library.whileAsking {
            await MainActor.run {
                XCTAssertTrue(session.saves.covers)
                session.viewer.tap()
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
        await session.confirmFirstSave(.item(saved))
        XCTAssertFalse(session.showsSnaps)
        XCTAssertFalse(session.saves.covers)
        await expect(asked: 1, added: 1)
        let state = try await b.state()
        XCTAssertEqual(state.history[once]?.isUnread, true)
    }

    func testAVideoThatEndsUntilIOSAnswersOpensNothing() async throws {
        let (a, b, _, saved) = try await sendVideo(nil, frames: 90)
        let once = try await send(photo(0.2), .once, from: a, to: b)
        let session = try await session(b, explained: false)
        let window = try mount(session)
        defer { window.isHidden = true }
        try await openFromChats(session, a.id, showing: saved)
        await session.saveItem(saved)
        XCTAssertNotNil(session.saves.question)
        await library.whileAsking {
            let playing = await session.viewer.savedItem
            XCTAssertEqual(playing, saved)
            for _ in 0..<1_000 where await session.viewer.savedItem == saved { try? await Task.sleep(for: .milliseconds(10)) }
            try? await Task.sleep(for: .milliseconds(300))
        }
        await session.confirmFirstSave(.item(saved))
        XCTAssertFalse(session.showsSnaps)
        await expect(asked: 1, added: 1)
        let state = try await b.state()
        XCTAssertEqual(state.history[once]?.isUnread, true)
    }

    func testATapBeforeAVideoShowsItsProgressOpensNothing() async throws {
        let (a, b, _, saved) = try await sendVideo(nil, frames: 90)
        let once = try await send(photo(0.2), .once, from: a, to: b)
        let session = try await session(b)
        let window = try mount(session)
        defer { window.isHidden = true }
        try await openFromChats(session, a.id, showing: saved)
        await library.whileAsking { await MainActor.run { session.viewer.tap() } }
        let save = Task { await session.saveItem(saved) }
        try await wait("the save") { session.saves.busy }
        while session.saves.progress == nil, session.saves.busy {
            XCTAssertTrue(session.saves.covers, "No gap for a tap")
            await Task.yield()
        }
        await save.value
        XCTAssertFalse(session.showsSnaps)
        await expect(asked: 1, added: 1)
        let state = try await b.state()
        XCTAssertEqual(state.history[once]?.isUnread, true)
    }

    // MARK: Keeping the shot

    func testDeniedAccessWarnsThatSettingsDiscardsTheReview() async throws {
        let (_, b) = try await friends()
        let session = try await session(b)
        await library.deny()
        let photo = try photo()
        session.draft = Draft(photo: photo, image: try PhotoCodec.render(photo))
        await session.saveReview(caption: nil)
        XCTAssertEqual(session.saves.question, .settingsInReview(.photo))
        XCTAssertEqual(session.saves.question?.title, "Mirage can’t save to your camera roll")
        XCTAssertEqual(session.saves.question?.message.hasSuffix(
            "Opening Settings discards this photo. To keep it, send it as Save in chat first."), true)
        XCTAssertNotNil(session.draft)
        session.saves.question = nil
        session.discardReview()
        _ = try await reviewVideo(session)
        await session.saveReview(caption: nil)
        XCTAssertEqual(session.saves.question?.message.hasSuffix(
            "Opening Settings discards this video. To keep it, send it as Save in chat first."), true)
        await expect(asked: 2, added: 0)
    }

    func testAReviewIsNotSentWhileItsSaveIsInFront() async throws {
        let (a, b) = try await friends()
        let session = try await session(a)
        let photo = try photo()
        session.draft = Draft(photo: photo, image: try PhotoCodec.render(photo))
        await library.whileAsking {
            await session.sendPhoto(to: b.id, seconds: nil, retention: .once, expectedPolicy: nil)
        }
        await session.saveReview(caption: nil)
        XCTAssertNotNil(session.draft)
        await expect(asked: 1, added: 1)
        session.discardReview()
        let clip = try await reviewVideo(session)
        await library.whileAsking {
            await session.sendVideo(playback: .once, retention: .once, to: .direct(b.id), audience: nil, policy: nil)
        }
        await session.saveReview(caption: session.captionDraft.caption)
        XCTAssertTrue(session.videoReview?.draft === clip)
        XCTAssertNil(session.alert)
        await expect(asked: 2, added: 2)
        let state = try await a.state()
        XCTAssertTrue(state.history.isEmpty)
    }

    func testAReviewThatClosesDuringItsSaveSaysSo() async throws {
        let (a, b) = try await friends()
        let session = try await session(a)
        for reason in [nil, "Something else changed."] {
            session.capture(for: b.id)
            await session.refresh()
            _ = try await reviewVideo(session)
            session.alert = nil
            let save = Task { await session.saveReview(caption: session.captionDraft.caption) }
            try await wait("a start") { (session.saves.progress ?? 0) > 0.2 }
            session.path = []
            session.alert = reason
            await save.value
            let stopped = "Saving stopped because the review closed. Nothing was saved."
            XCTAssertEqual(session.alert, reason.map { $0 + " " + stopped } ?? stopped)
        }
        let attempts = await library.attempts
        XCTAssertEqual(attempts, 0)
    }

    // The app can be active again before the answer arrives.
    func testAGroupsReviewIsSavedRightAfterAccessIsAllowed() async throws {
        let all = try await mail.groups.phones(namespaces)
        let (a, b, c) = try (connected(all.0), connected(all.1), connected(all.2))
        let id = try await a.service.create(title: "Club", peers: [b.id, c.id])
        for phone in [b, c] { try await phone.service.refresh() }
        try await b.verify(c, in: id)
        try await c.verify(b, in: id)
        for phone in [b, c, b, a] { try await phone.sync() }
        let session = try await session(a)
        session.page = .chats
        session.path = [.conversation(.group(id))]
        await session.refresh()
        session.capture(for: .group(id))
        await session.refresh()
        let photo = try photo()
        session.draft = Draft(photo: photo, image: try PhotoCodec.render(photo))
        XCTAssertTrue(session.canSaveReview)
        await library.whileAsking {
            await MainActor.run {
                session.setActive(false)
                session.setActive(true)
            }
        }
        await session.saveReview(caption: nil)
        XCTAssertNil(session.alert)
        await expect(asked: 1, added: 1)
        XCTAssertNotNil(session.draft)
    }

    private func connected(_ phone: GroupPhone) throws -> GroupPhone {
        GroupPhone(namespace: phone.namespace, card: phone.card, vault: phone.vault,
                   relay: try Relay(base: phone.relay.base) { [mail] in try await mail.respond($0) })
    }

    func testOnlyAVideoKeepsTheScreenAwakeAndAPhotoLeavesARecordingAlone() async throws {
        let (_, b) = try await friends()
        let session = try await session(b), app = UIApplication.shared
        defer { app.isIdleTimerDisabled = false }
        let photo = try photo()
        session.draft = Draft(photo: photo, image: try PhotoCodec.render(photo))
        await library.whileAdding {
            await MainActor.run {
                XCTAssertFalse(app.isIdleTimerDisabled)
                app.isIdleTimerDisabled = true // A recording began.
            }
        }
        await session.saveReview(caption: nil)
        XCTAssertTrue(app.isIdleTimerDisabled)
        app.isIdleTimerDisabled = false
        session.discardReview()
        _ = try await reviewVideo(session)
        await library.whileAdding { await MainActor.run { XCTAssertTrue(app.isIdleTimerDisabled) } }
        await session.saveReview(caption: nil)
        XCTAssertFalse(app.isIdleTimerDisabled)
        await expect(asked: 2, added: 2)
    }

    // Control Center, Siri or a system alert. The app still runs, in front.
    func testBecomingInactiveDoesNotStopACopy() async throws {
        let (a, b, _, id) = try await sendVideo(SnapCaption(text: "Hello", y: 0.3))
        let session = try await session(b)
        for inReview in [true, false] {
            session.alert = nil
            if inReview { _ = try await reviewVideo(session) }
            let caption = session.captionDraft.caption
            let save = Task {
                if inReview { await session.saveReview(caption: caption) } else { await session.saveItem(id) }
            }
            try await wait("a start") { (session.saves.progress ?? 0) > 0.2 }
            session.setActive(false)
            await save.value
            XCTAssertEqual(session.alert, "Saved to camera roll.")
            XCTAssertEqual(session.videoReview != nil, inReview)
            session.setActive(true)
            await session.refresh()
            session.discardReview()
        }
        await expect(asked: 2, added: 2)
        for phone in [b, a] { try await drain(phone) }
        let told = try await rows(a)
        XCTAssertEqual(told, 1)
    }

    func testAFullPhoneIsNamedAsTheReason() async throws {
        let (_, b) = try await friends()
        let session = try await session(b)
        _ = try await reviewVideo(session)
        await library.fail(PHPhotosError(.notEnoughSpace))
        await session.saveReview(caption: nil)
        XCTAssertEqual(session.alert, "There isn’t enough free space on this iPhone to save this.")
    }

    func testTheCardCanBeCancelledUntilPhotosHasTheCopy() async throws {
        let (_, b) = try await friends()
        let session = try await session(b, explained: false)
        _ = try await reviewVideo(session)
        let caption = try XCTUnwrap(session.captionDraft.caption)
        await session.saveReview(caption: caption)
        session.saves.cancel()
        XCTAssertNil(session.saves.question)
        await session.saveReview(caption: caption)
        await library.whileAsking {
            // The answer to this one has been given.
            await session.saves.cancel()
            let covered = await session.saves.covers
            XCTAssertTrue(covered)
        }
        let save = Task { await session.confirmFirstSave(.review(caption)) }
        try await wait("a start") { (session.saves.progress ?? 0) > 0.2 }
        session.saves.cancel()
        await save.value
        XCTAssertNil(session.alert)
        await expect(asked: 1, added: 0)
        await library.whileAsking(nil)
        await library.whileAdding {
            await session.saves.cancel()
        }
        await session.saveReview(caption: caption)
        XCTAssertNotNil(session.saves.saved)
        await expect(asked: 2, added: 1)
    }
}

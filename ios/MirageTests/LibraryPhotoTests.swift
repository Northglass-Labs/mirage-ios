import CryptoKit
import ImageIO
import Synchronization
import UniformTypeIdentifiers
import XCTest
@testable import Mirage

@MainActor
final class LibraryPhotoTests: XCTestCase {
    private var namespace = UUID()
    private var session: Session!
    private let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)

    override func setUp() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        session?.leave()
        session = nil
        try? FileManager.default.removeItem(at: folder)
        DeviceKey(account: namespace.uuidString).rollbackCreation()
        try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: namespace.uuidString))
    }

    // MARK: Import

    func testFormatsKeepTheWholeUprightImage() throws {
        let halves = try halves(width: 300, height: 200)
        for type in [UTType.heic, .png, .jpeg] {
            let image = try imported(write([halves], as: type))
            XCTAssertEqual([image.width, image.height], [300, 200], type.identifier)
            XCTAssertGreaterThan(try pixel(image, x: 0.25, y: 0.5)[0], 220, type.identifier)
            XCTAssertGreaterThan(try pixel(image, x: 0.75, y: 0.5)[2], 220, type.identifier)
        }
        // Orientation 6 turns the red left half to the top.
        let turned = try imported(write([halves], as: .jpeg, [kCGImagePropertyOrientation: 6]))
        XCTAssertEqual([turned.width, turned.height], [200, 300])
        XCTAssertGreaterThan(try pixel(turned, x: 0.5, y: 0.25)[0], 220)
        XCTAssertGreaterThan(try pixel(turned, x: 0.5, y: 0.75)[2], 220)
    }

    func testTransparencyBecomesWhite() throws {
        let context = try canvas(width: 100, height: 100, alpha: true)
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 50, height: 100))
        let image = try imported(write([XCTUnwrap(context.makeImage())], as: .png))
        XCTAssertGreaterThan(try pixel(image, x: 0.25, y: 0.5)[0], 220)
        for value in try pixel(image, x: 0.75, y: 0.5).prefix(3) { XCTAssertGreaterThan(value, 245) }
    }

    func testLargeOriginalIsReducedNotRefused() throws {
        let image = try imported(write([halves(width: 8_064, height: 6_048)], as: .jpeg, [kCGImagePropertyOrientation: 8]))
        XCTAssertEqual(image.height, 2_048)
        XCTAssertEqual(Double(image.width), 1_536, accuracy: 1)
    }

    func testNoisyImageLosesQualityThenSize() throws {
        let noise = try noise(edge: 2_048)
        let first = try write([noise], as: .jpeg, [kCGImageDestinationLossyCompressionQuality: 0.85])
        XCTAssertGreaterThan(try Data(contentsOf: first).count, PhotoCodec.maximumJPEGBytes)
        let photo = try PhotoCodec.importImage(at: write([noise], as: .png))
        XCTAssertLessThanOrEqual(try jpeg(photo).count, PhotoCodec.maximumJPEGBytes)
        XCTAssertEqual(try PhotoCodec.render(photo).width, 2_048)

        let small = try PhotoCodec.seal(noise, limit: 300_000)
        XCTAssertLessThanOrEqual(try jpeg(small).count, 300_000)
        let edge = try PhotoCodec.render(small).width
        XCTAssertTrue([1_536, 1_152, 864, 648].contains(edge), "\(edge)")
    }

    func testMetadataIsRemovedAndAnimationsSendTheFirstFrame() throws {
        let source = try write([halves(width: 300, height: 200)], as: .jpeg, [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 1, kCGImagePropertyGPSLatitudeRef: "N"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "Synthetic camera"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:01:02 03:04:05"]
        ])
        func properties(_ data: Data) throws -> [String: Any] {
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        }
        let hidden = [kCGImagePropertyGPSDictionary, kCGImagePropertyTIFFDictionary, kCGImagePropertyExifDictionary].map { $0 as String }
        XCTAssertTrue(try Set(hidden).isSubset(of: properties(Data(contentsOf: source)).keys))
        let sent = try jpeg(PhotoCodec.importImage(at: source))
        XCTAssertTrue(try Set(hidden).isDisjoint(with: properties(sent).keys))
        for text in ["Synthetic camera", "2026:01:02"] { XCTAssertNil(sent.range(of: Data(text.utf8))) }

        let frames = try [CGColor(red: 1, green: 0, blue: 0, alpha: 1), CGColor(red: 0, green: 0, blue: 1, alpha: 1)].map {
            let context = try canvas(width: 40, height: 40)
            context.setFillColor($0)
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
            return try XCTUnwrap(context.makeImage())
        }
        let still = try imported(write(frames, as: .gif))
        XCTAssertGreaterThan(try pixel(still, x: 0.5, y: 0.5)[0], 220)
    }

    func testUnreadableFileIsRefused() throws {
        let file = folder.appending(path: "broken.jpg")
        try Data("not an image".utf8).write(to: file)
        XCTAssertThrowsError(try PhotoCodec.importImage(at: file))
        XCTAssertThrowsError(try PhotoCodec.importImage(at: folder.appending(path: "missing.jpg")))
    }

    // A copy made by the system starts with what its source has. Here that shows in the date, because the
    // simulator doesn't report protection.
    func testPickerCopyIsAFileOfItsOwnThatWasProtectedWhileEmpty() throws {
        let scratch = try Vault(namespace: namespace).videoFiles.scratch, files = FileManager.default
        let source = try write([halves(width: 300, height: 200)], as: .jpeg)
        let old = Date(timeIntervalSince1970: 1_000_000_000)
        try files.setAttributes([.modificationDate: old], ofItemAtPath: source.path)
        let file = try LibraryFile(copying: source, to: scratch)
        XCTAssertEqual(try Data(contentsOf: file.url), try Data(contentsOf: source))
        let attributes = try files.attributesOfItem(atPath: file.url.path)
        XCTAssertGreaterThan(try XCTUnwrap(attributes[.modificationDate] as? Date), old)
        XCTAssertEqual(try file.url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        #if !targetEnvironment(simulator)
        XCTAssertEqual(attributes[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication)
        #endif
        XCTAssertThrowsError(try LibraryFile(copying: folder.appending(path: "missing.heic"), to: scratch))
        XCTAssertEqual(try contents(scratch), [file.url.lastPathComponent])
    }

    func testPickerCopyStaysInScratchOnlyWhileItIsOwned() async throws {
        let vault = try Vault(namespace: namespace)
        let source = try write([halves(width: 300, height: 200)], as: .jpeg)
        let scratch = try vault.videoFiles.scratch
        let load = LibraryFile.loader(in: vault) {
            try await withCheckedThrowingContinuation { done in
                _ = NSItemProvider(contentsOf: source)!.loadTransferable(type: LibraryFile.self) { done.resume(with: $0) }
            }
        }
        var file: LibraryFile? = try await load()
        let url = try XCTUnwrap(file?.url)
        XCTAssertEqual(url.deletingLastPathComponent().path, scratch.path)
        XCTAssertNoThrow(try PhotoCodec.importImage(at: url))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "The original is not ours to move")
        file = nil
        XCTAssertEqual(try contents(scratch), [])

        // A crash leaves the copy for the next launch.
        try Data([1]).write(to: scratch.appending(path: UUID().uuidString + ".heic"))
        _ = try Vault(namespace: namespace)
        XCTAssertEqual(try contents(scratch), [])
    }

    // MARK: Tray

    func testPhotosLoadOneAtATimeInOrderAndNameAFailure() async throws {
        let peer = try await openChat()
        let running = Mutex((now: 0, most: 0))
        let good = try loads(3)
        let offline: LibraryTray.Load = { throw URLError(.notConnectedToInternet) }
        try choose([good[0], offline, good[1], good[2]].map { load -> LibraryTray.Load in
            {
                running.withLock { $0.now += 1; $0.most = max($0.most, $0.now) }
                defer { running.withLock { $0.now -= 1 } }
                try await Task.sleep(for: .milliseconds(5))
                return try await load()
            }
        }, to: peer)
        XCTAssertFalse(session.library.canSend, "Nothing is sent while photos load")
        try await loaded()
        XCTAssertEqual(running.withLock { $0.most }, 1)
        XCTAssertEqual(try scratch, [])
        XCTAssertEqual(session.library.items.map(\.number), [1, 2, 3, 4])
        XCTAssertEqual(session.library.items.compactMap(\.problem), ["Photo 2 couldn’t be loaded"])

        await send(to: peer)
        let sent = try await history()
        XCTAssertEqual(sent.map(\.content), Array(repeating: .photo(retention: .saved, seconds: nil), count: 3))
        XCTAssertEqual(session.library.items.map(\.number), [2], "The one that wasn’t sent keeps its name")
        XCTAssertFalse(session.library.canSend)
        session.library.remove(session.library.items[0].id)
        XCTAssertTrue(session.library.items.isEmpty)
    }

    func testRemovingALoadingPhotoCancelsItWithoutBlockingTheRest() async throws {
        let peer = try await openChat()
        let cancelled = Mutex(false)
        let good = try loads(2)
        let stuck: LibraryTray.Load = {
            do { try await Task.sleep(for: .seconds(60)) } catch { cancelled.withLock { $0 = true }; throw error }
            throw CancellationError()
        }
        try choose([stuck] + good, to: peer)
        try await Task.sleep(for: .milliseconds(20))
        session.library.remove(session.library.items[0].id)
        try await loaded()
        try await wait("cancelled") { cancelled.withLock { $0 } }
        XCTAssertEqual(session.library.items.map(\.number), [1, 2])
        XCTAssertTrue(session.library.canSend)
        XCTAssertEqual(try scratch, [])
    }

    func testTrayHoldsTen() async throws {
        let peer = try await openChat()
        try choose(Array(repeating: { throw URLError(.timedOut) }, count: 12), to: peer)
        XCTAssertEqual(session.library.items.count, LibraryTray.limit)
        XCTAssertTrue(session.library.isFull)
    }

    // MARK: Pasting

    func testPastedPhotosWaitInTheTrayUntilTheyAreSent() async throws {
        let peer = try await openChat()
        let file = try write([halves(width: 60, height: 40)], as: .png)
        let photo = try XCTUnwrap(NSItemProvider(contentsOf: file)), words = NSItemProvider(object: "Hello" as NSString)
        XCTAssertEqual(MessageField.TextView.photos(in: [words, photo]), [photo])
        XCTAssertEqual(MessageField.TextView.photos(in: [words]), [], "Text is pasted as text")

        session.pastePhotos([photo, photo], to: .direct(peer))
        XCTAssertFalse(session.library.picking, "No picker opens")
        try await loaded()
        XCTAssertEqual(session.library.items.compactMap(\.problem), [])
        XCTAssertEqual(session.library.ready.count, 2)
        XCTAssertEqual(try scratch, [])
        var sent = try await history().count
        XCTAssertEqual(sent, 0, "Nothing goes out before a tap on Send")
        await send(to: peer)
        sent = try await history().count
        XCTAssertEqual(sent, 2)
    }

    func testPastingMoreThanFitsSaysSo() async throws {
        let peer = try await openChat()
        let photo = try XCTUnwrap(NSItemProvider(contentsOf: write([halves(width: 60, height: 40)], as: .png)))
        session.pastePhotos(Array(repeating: photo, count: LibraryTray.limit + 1), to: .direct(peer))
        XCTAssertEqual(session.library.items.count, LibraryTray.limit)
        XCTAssertEqual(session.alert, "You can send 10 photos at a time. The rest weren’t added.")
        session.alert = nil
        session.pastePhotos([photo], to: .direct(peer))
        XCTAssertEqual(session.alert, "You can send 10 photos at a time.")
        try await loaded()
        session.leave()
        try await wait("the copies to go") { try scratch.isEmpty }
    }

    // MARK: Sending

    func testPhotosThenTextQueueInOrderWithTheChatTimer() async throws {
        let peer = try await openChat()
        _ = try await session.exchange.setDuration(.oneHour, for: peer)
        await session.refresh()
        let policy = session.policy(for: peer)
        XCTAssertEqual(policy.duration, .oneHour)
        session.typingPause = .zero
        session.message(for: peer).wrappedValue = "Lake day"
        func typed() async throws -> [String: String]? { try await session.pairing.vault.inspect { state, _ in state.typedText } }
        try await wait("the text to be stored") { try await typed() != nil }
        try choose(loads(3), to: peer)
        try await loaded()
        let digests = session.library.items.compactMap { item -> Data? in
            if case .ready(let photo, _) = item.state { return photo.digest }
            return nil
        }
        let before = try await history()
        XCTAssertFalse(before.contains { $0.content != .setting }, "Choosing sends nothing")

        // A double tap.
        let taps = (0..<2).map { _ in Task { await send("Lake day", to: peer) } }
        for tap in taps { await tap.value }
        let sent = try await history().filter { $0.content != .setting }
        XCTAssertEqual(sent.map(\.content), Array(repeating: .photo(retention: .saved, seconds: nil), count: 3) + [.text("Lake day")])
        XCTAssertTrue(sent.allSatisfy { $0.outgoing && $0.policy == policy })
        let state = try await session.pairing.vault.inspect { state, _ in state }
        XCTAssertEqual(sent.prefix(3).map { item in state.inbox.first { $0.id == item.id }?.snap.digest }, digests)
        XCTAssertTrue(session.library.items.isEmpty)
        XCTAssertEqual(session.message(for: peer).wrappedValue, "")
        XCTAssertNil(session.alert)
        try await wait("the text to be forgotten") { try await typed() == nil }
    }

    func testTimerChangeQueuesNothingAndKeepsTheTray() async throws {
        let peer = try await openChat()
        session.message(for: peer).wrappedValue = "Lake day"
        try choose(loads(2), to: peer)
        try await loaded()
        let displayed = session.policy(for: peer)
        _ = try await session.exchange.setDuration(.fiveMinutes, for: peer)
        await session.sendLibrary(session.library, then: "Lake day", to: .direct(peer), policy: displayed, audience: nil)
        let queued = try await history().filter { $0.content != .setting }
        XCTAssertEqual(queued, [])
        XCTAssertEqual(session.library.items.count, 2)
        XCTAssertEqual(session.message(for: peer).wrappedValue, "Lake day")
        XCTAssertNotNil(session.alert)
        await send("Lake day", to: peer)
        let retried = try await history().filter { $0.content != .setting }
        XCTAssertEqual(retried.map(\.policy?.duration), Array(repeating: .fiveMinutes, count: 3))
    }

    func testGroupChangeNeedsApprovalBeforePhotosSend() async throws {
        let (id, roster) = try await openGroup()
        let thread = ConversationID.group(id)
        try choose(loads(2), to: thread)
        try await loaded()
        let before = try await history().count
        try await session.pairing.vault.transaction { state in
            let me = try state.enrolled().card.id
            let departing = roster.members.last { $0.id != me }!
            state.groups[id]?.reconcile(GroupAudience(id: id, revision: roster.revision + 1,
                                                      members: roster.members.filter { $0 != departing }, policy: roster.policy))
        }
        await session.sendLibrary(session.library, then: "", to: thread, policy: roster.policy, audience: roster)
        await session.refresh()
        let current = try XCTUnwrap(session.destination(for: id))
        await session.sendLibrary(session.library, then: "", to: thread, policy: current.roster.policy, audience: current.roster)
        let blocked = try await history().count
        XCTAssertEqual(blocked, before)
        XCTAssertEqual(session.library.items.count, 2)
        // Text typed now is part of the same review.
        session.message(for: thread).wrappedValue = "Hello"
        let review = try XCTUnwrap(session.messageReview(for: id))
        XCTAssertNotNil(current.change(since: review))

        session.approveMessage(current)
        await session.sendLibrary(session.library, then: "Hello", to: thread, policy: current.roster.policy, audience: current.roster)
        let sent = try await history().suffix(3)
        XCTAssertEqual(sent.map(\.content), [.photo(retention: .saved, seconds: nil), .photo(retention: .saved, seconds: nil), .text("Hello")])
        XCTAssertTrue(sent.allSatisfy { $0.group?.revision == roster.revision + 1 && $0.policy == current.roster.policy })
        XCTAssertTrue(session.library.items.isEmpty)
        XCTAssertEqual(session.message(for: thread).wrappedValue, "")
    }

    func testFailureKeepsTheRestAndNeverResends() async throws {
        let attempts = Mutex<Int?>(nil)
        // Each photo is one commit.
        let peer = try await openChat {
            let attempt = attempts.withLock { value in
                if let count = value { value = count + 1 }
                return value
            }
            if attempt == 2 { throw CocoaError(.fileWriteOutOfSpace) }
        }
        session.message(for: peer).wrappedValue = "Lake day"
        try choose(loads(3), to: peer)
        try await loaded()
        let ids = session.library.items.map(\.id)
        attempts.withLock { $0 = 0 }
        await send("Lake day", to: peer)
        attempts.withLock { $0 = nil }
        XCTAssertNotNil(session.alert)
        XCTAssertEqual(session.library.items.map(\.id), Array(ids.dropFirst()))
        let partial = try await history()
        XCTAssertEqual(partial.map(\.content), [.photo(retention: .saved, seconds: nil)])
        XCTAssertEqual(session.message(for: peer).wrappedValue, "Lake day")
        await send("Lake day", to: peer)
        let all = try await history()
        XCTAssertEqual(all.map(\.content), Array(repeating: .photo(retention: .saved, seconds: nil), count: 3) + [.text("Lake day")])
        XCTAssertEqual(all.first?.id, partial.first?.id)
    }

    // The phone locks after Send. The vault then refuses the next photo, and the tray is already gone.
    func testAPhotoRefusedAfterALockIsReportedOnReturn() async throws {
        for text in ["", "Lake day"] {
            let lock = LockDuringWrite(), refused = text.isEmpty ? 2 : 3
            let peer = try await openChat(beforeCommit: lock.beforeCommit)
            session.message(for: peer).wrappedValue = text
            try choose(loads(2), to: peer)
            try await loaded()
            lock.refuse(refused) { [session] in
                session?.setActive(false)
                session?.leave()
            }
            await send(text, to: peer)
            let queued = try await history().count
            XCTAssertEqual(queued, refused - 1)
            checkReportedOnReturn(text.isEmpty ?
                "Couldn’t queue every photo. Check verification and storage, then try again." :
                "Couldn’t queue this message. Check verification and storage, then try again.")
            try await tearDown()
            namespace = UUID()
            try await setUp()
        }
    }

    func testAReviewedPhotoRefusedAfterALockIsReportedOnReturn() async throws {
        enum Case: CaseIterable { case lock, lockAndReturn, controlCenter, lockWhileDrawing, lockAfterDrawing }
        let message = "Couldn’t queue the photo. Check verification and storage, then try again."
        for test in Case.allCases {
            let lock = LockDuringWrite(), peer = try await openChat(beforeCommit: lock.beforeCommit)
            try await review(for: .direct(peer))
            let send: @MainActor @Sendable () async -> Void = { [session] in
                await session?.sendPhoto(to: peer, seconds: nil, retention: .replay, expectedPolicy: nil)
            }
            if test == .lockWhileDrawing || test == .lockAfterDrawing {
                try await interruptDrawing(by: test == .lockWhileDrawing ? .lock : .slowLock, send)
            } else {
                lock.refuse(1) { [session] in
                    session?.setActive(false)
                    if test != .controlCenter { session?.leave() }
                    if test == .lockAndReturn { session?.setActive(true) }
                }
                await send()
            }
            XCTAssertEqual(session.draft != nil, test == .controlCenter, "\(test)")
            if test == .lockAndReturn { XCTAssertEqual(session.alert, message) }
            else { checkReportedOnReturn(message) }
            let queued = try await history()
            XCTAssertEqual(queued, [], "\(test)")
            try await tearDown()
            namespace = UUID()
            try await setUp()
        }
    }

    func testAReviewedGroupPhotoThatALockStopsIsReportedOnReturn() async throws {
        for lock in [Interruption.lock, .slowLock] {
            let (id, roster) = try await openGroup()
            let before = try await history().count
            let photo = try await review(for: .group(id))
            try await interruptDrawing(by: lock) { [session] in
                _ = await session?.sendGroup(.photo(photo, seconds: nil, retention: .replay), expected: roster)
            }
            checkReportedOnReturn("Couldn’t queue this send. Check verification and storage, then try again.")
            let queued = try await history().count
            XCTAssertEqual(queued, before)
            try await tearDown()
            namespace = UUID()
            try await setUp()
        }
    }

    // The photo is still in review, and Send works on return.
    func testControlCenterWhileTheTextIsDrawnSaysNothing() async throws {
        for inGroup in [false, true] {
            let send: @MainActor @Sendable () async -> Void
            if inGroup {
                let (id, roster) = try await openGroup()
                let photo = try await review(for: .group(id))
                send = { [session] in
                    _ = await session?.sendGroup(.photo(photo, seconds: nil, retention: .replay), expected: roster)
                }
            } else {
                let peer = try await openChat()
                try await review(for: .direct(peer))
                send = { [session] in
                    await session?.sendPhoto(to: peer, seconds: nil, retention: .replay, expectedPolicy: nil)
                }
            }
            let before = try await history().count
            try await interruptDrawing(by: .controlCenter, send)
            XCTAssertNil(session.alert, "\(inGroup)")
            session.setActive(true)
            XCTAssertNil(session.alert, "\(inGroup)")
            XCTAssertNotNil(session.draft, "\(inGroup)")
            XCTAssertNotNil(session.captionDraft.caption, "\(inGroup)")
            var queued = try await history().count
            XCTAssertEqual(queued, before, "\(inGroup)")

            await session.refresh()
            await send()
            XCTAssertNil(session.draft, "\(inGroup)")
            XCTAssertNil(session.alert, "\(inGroup)")
            queued = try await history().count
            XCTAssertEqual(queued, before + 1, "\(inGroup)")
            session.setActive(false)
            session.leave()
            session.setActive(true)
            XCTAssertNil(session.alert, "It was sent after all, \(inGroup)")
            try await tearDown()
            namespace = UUID()
            try await setUp()
        }
    }

    @discardableResult
    private func review(for thread: ConversationID) async throws -> SealedPhoto {
        await show(.capture(thread))
        if case .group(let id) = thread { session.photoReview = session.destination(for: id) }
        let photo = try PhotoCodec.importImage(at: write([halves(width: 60, height: 40)], as: .jpeg))
        session.draft = Draft(photo: photo, image: try PhotoCodec.render(photo))
        return photo
    }

    private enum Interruption { case lock, slowLock, controlCenter }

    /// Starts to send a photo with text and interrupts while the text is drawn. The app is inactive for
    /// a moment before a lock, and in a slow one the text is done by then.
    private func interruptDrawing(by interruption: Interruption, _ send: @escaping @MainActor () async -> Void) async throws {
        session.captionDraft.type("Lake day")
        session.captionDraft.finish()
        let sending = Task { await send() }
        // Queued before the drawing starts, so it runs first however busy the Mac is.
        let interrupting = Task {
            session.setActive(false)
            if interruption == .lock { session.leave() }
        }
        await interrupting.value
        await sending.value
        if interruption == .slowLock { session.leave() }
        XCTAssertEqual(session.draft == nil, interruption != .controlCenter)
    }

    private func checkReportedOnReturn(_ message: String, line: UInt = #line) {
        XCTAssertFalse(session.active, line: line)
        XCTAssertNil(session.alert, "Nothing shows over the privacy cover", line: line)
        session.setActive(true)
        XCTAssertEqual(session.alert, message, line: line)
        session.alert = nil
        session.setActive(false)
        session.setActive(true)
        XCTAssertNil(session.alert, "Once is enough", line: line)
    }

    // MARK: Losing the conversation

    func testInactiveKeepsPhotosUntilTheAppIsLeft() async throws {
        let peer = try await openChat()
        try choose(loads(2), to: peer)
        try await loaded()
        session.openLibrary(for: .direct(peer))
        session.setActive(false)
        XCTAssertEqual(session.libraryItems(for: .direct(peer)).count, 2, "The chat stays as it is under the cover")
        XCTAssertTrue(session.library.picking, "Control Center doesn’t close the picker")
        await session.refresh()
        session.setActive(true)
        await session.refresh()
        XCTAssertEqual(session.libraryItems(for: .direct(peer)).count, 2)
        session.leave()
        XCTAssertEqual(session.libraryItems(for: .direct(peer)).count, 0)
        XCTAssertTrue(session.library.items.isEmpty)
        XCTAssertFalse(session.library.picking)
    }

    func testInactiveKeepsAGroupsPhotos() async throws {
        let (id, _) = try await openGroup()
        try choose(loads(1), to: .group(id))
        try await loaded()
        session.setActive(false)
        await session.refresh()
        session.active = true
        session.viewer.setActive(true)
        await session.refresh()
        XCTAssertEqual(session.libraryItems(for: .group(id)).count, 1)
    }

    func testLeavingClearsPhotosAndTheirFiles() async throws {
        let peer = try await openChat()
        let thread = ConversationID.direct(peer)
        let ways: [(String, () async throws -> Void)] = [
            ("lock", { self.session.setActive(false); self.session.leave() }),
            ("back", { self.session.path = [] }),
            ("verify", { self.session.path.append(.profile(peer)) }),
            ("access", {
                try await self.session.pairing.vault.transaction { $0.suspend(peer) }
                await self.session.refresh()
            })
        ]
        for (name, leave) in ways {
            session.active = true
            session.viewer.setActive(true)
            session.path = [.conversation(thread)]
            await session.refresh()
            let slow = Mutex(false)
            let load = try XCTUnwrap(loads(1).first)
            // The second copy arrives only after the person has left, as a system download can.
            try choose([load, {
                let file = try await load()
                while !slow.withLock({ $0 }) { await Task.yield() }
                return file
            }], to: thread)
            try await wait("the clear copy") {
                if case .ready = self.session.library.items[0].state { return try self.scratch.count == 1 }
                return false
            }
            try await leave()
            XCTAssertTrue(session.library.items.isEmpty, name)
            slow.withLock { $0 = true }
            try await wait("no clear copy after \(name)") { try self.scratch.isEmpty }
            XCTAssertTrue(session.library.items.isEmpty, name)
        }
        let sent = try await history()
        XCTAssertEqual(sent, [])
    }

    func testTheCameraReplyKeepsPhotosLikeTypedText() async throws {
        let peer = try await openChat()
        try choose(loads(1), to: peer)
        try await loaded()
        session.capture(for: peer)
        await session.refresh()
        session.path = [.conversation(peer)]
        await session.refresh()
        XCTAssertEqual(session.libraryItems(for: .direct(peer)).count, 1)
    }

    // MARK: Helpers

    private var scratch: [String] { get throws { try contents(session.pairing.vault.videoFiles.scratch) } }
    private func contents(_ url: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: url.path) }

    private func openChat(beforeCommit: (@Sendable () throws -> Void)? = nil) async throws -> UUID {
        session = try await SyntheticScenario.capture.session(namespace: namespace)
        if let beforeCommit {
            let relay = try Relay(base: URL(string: "https://fixture.invalid")!) { _ in throw URLError(.notConnectedToInternet) }
            session = Session(vault: try Vault(namespace: namespace, beforeCommit: beforeCommit), relay: relay, camera: Camera())
        }
        session.active = true // Without the regular sync.
        session.typingPause = .seconds(60) // The writes are counted.
        await session.refresh()
        let peer = try XCTUnwrap(session.inbox.friends.first?.id)
        await show(.conversation(peer))
        XCTAssertTrue(session.isViewing(peer))
        return peer
    }

    /// A new path starts a refresh, which writes the vault. That is over once this one is.
    private func show(_ screen: Screen) async {
        session.path = [screen]
        await Task.yield()
        await session.refresh()
    }

    private func openGroup() async throws -> (UUID, GroupAudience) {
        session = try await SyntheticScenario.groupCreator.session(namespace: namespace)
        session.active = true
        await session.refresh()
        _ = try await session.groups.refreshGroups()
        let id = try XCTUnwrap(session.inbox.groups.first?.id)
        session.path = [.conversation(.group(id))]
        await session.refresh()
        let target = try XCTUnwrap(session.destination(for: id))
        XCTAssertTrue(target.canSend)
        return (id, target.roster)
    }

    private func choose(_ loads: [LibraryTray.Load], to peer: UUID) throws { try choose(loads, to: .direct(peer)) }
    private func choose(_ loads: [LibraryTray.Load], to thread: ConversationID) throws {
        session.openLibrary(for: thread)
        XCTAssertTrue(session.library.picking)
        session.library.picking = false
        session.addLibrary(loads, to: thread)
    }

    private func loads(_ count: Int) throws -> [LibraryTray.Load] {
        let source = try write([halves(width: 60, height: 40)], as: .jpeg)
        let scratch = try session.pairing.vault.videoFiles.scratch
        return Array(repeating: { try LibraryFile(copying: source, to: scratch) }, count: count)
    }

    private func send(_ text: String = "", to peer: UUID) async {
        await session.sendLibrary(session.library, then: text, to: .direct(peer), policy: session.policy(for: peer), audience: nil)
    }

    private func history() async throws -> [ChatItem] {
        try await session.pairing.vault.inspect { state, _ in state.history.values.sorted { $0.issuedAt < $1.issuedAt } }
    }

    private func loaded() async throws { try await wait("photos") { !self.session.library.isLoading } }

    private func wait(_ reason: String, until done: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while try await !done() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out: \(reason)")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func imported(_ file: URL) throws -> CGImage { try PhotoCodec.render(PhotoCodec.importImage(at: file)) }

    private func jpeg(_ photo: SealedPhoto) throws -> Data {
        try AES.GCM.open(AES.GCM.SealedBox(combined: photo.ciphertext), using: SymmetricKey(data: photo.key))
    }

    private func write(_ images: [CGImage], as type: UTType, _ properties: [CFString: Any] = [:]) throws -> URL {
        let url = folder.appending(path: UUID().uuidString).appendingPathExtension(for: type)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, images.count, nil))
        for image in images { CGImageDestinationAddImage(destination, image, properties as CFDictionary) }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private func canvas(width: Int, height: Int, alpha: Bool = false) throws -> CGContext {
        let info: CGImageAlphaInfo = alpha ? .premultipliedLast : .noneSkipLast
        return try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info.rawValue))
    }

    /// Red on the left and blue on the right.
    private func halves(width: Int, height: Int) throws -> CGImage {
        let context = try canvas(width: width, height: height)
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func noise(edge: Int) throws -> CGImage {
        let context = try canvas(width: edge, height: edge)
        let bytes = try XCTUnwrap(context.data)
        arc4random_buf(bytes, context.bytesPerRow * edge)
        // Full contrast in every channel is the hardest to compress.
        let values = bytes.assumingMemoryBound(to: UInt8.self)
        for index in 0..<context.bytesPerRow * edge { values[index] = values[index] & 1 == 0 ? 0 : 255 }
        return try XCTUnwrap(context.makeImage())
    }

    private func pixel(_ image: CGImage, x: Double, y: Double) throws -> [UInt8] {
        let crop = try XCTUnwrap(image.cropping(to: CGRect(x: Int(Double(image.width) * x), y: Int(Double(image.height) * y),
                                                          width: 1, height: 1)))
        let context = try canvas(width: 1, height: 1)
        context.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return (0..<4).map { bytes[$0] }
    }
}

/// Does something to the app during one of the vault's writes, then refuses that write.
private final class LockDuringWrite: Sendable {
    private let next = Mutex<(writes: Int, action: @MainActor @Sendable () -> Void)?>(nil)

    /// Counts from the next write.
    func refuse(_ write: Int, after action: @escaping @MainActor @Sendable () -> Void) {
        next.withLock { $0 = (write, action) }
    }

    @Sendable func beforeCommit() throws {
        let action = next.withLock { value -> (@MainActor @Sendable () -> Void)? in
            value?.writes -= 1
            guard value?.writes == 0 else { return nil }
            defer { value = nil }
            return value?.action
        }
        if let action {
            DispatchQueue.main.sync { MainActor.assumeIsolated(action) }
            throw CocoaError(.fileWriteNoPermission)
        }
    }
}

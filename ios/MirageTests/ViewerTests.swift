import SwiftUI
import Synchronization
import UIKit
import XCTest
@testable import Mirage

extension Vault {
    func waitForOpenReceipt(_ id: UUID, file: StaticString = #filePath, line: UInt = #line) async throws {
        let end = ContinuousClock.now + .seconds(3)
        repeat {
            if try inspect({ state, _ in state.history[id]?.openNotified == true }) { return }
            try await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < end
        XCTFail("Visible snap did not queue an open receipt", file: file, line: line)
    }
}

@MainActor
final class ViewerTests: XCTestCase {
    private let namespace = UUID()
    private let recipient = UUID()
    private let sender = UUID()
    private var wall = Date(timeIntervalSince1970: 1000)
    private var instant = ContinuousClock.now

    override func tearDown() async throws {
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: "Mirage.Store",
                       kSecAttrAccount: namespace.uuidString] as CFDictionary)
        try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: namespace.uuidString))
    }

    private func viewer(_ vault: Vault) -> Viewer {
        Viewer(vault: vault, wall: { self.wall }, monotonic: { self.instant })
    }

    private func session(_ vault: Vault) throws -> Session {
        let relay = try Relay(base: URL(string: "https://fixture.invalid")!) { _ in
            throw Relay.Failure.invalidEndpoint
        }
        let session = Session(vault: vault, relay: relay, camera: Camera(), wall: { self.wall })
        session.path = [.conversation(sender)]
        session.active = true
        return session
    }

    private func seed(_ vault: Vault, _ retention: Retention, seconds: Int? = nil,
                      width: CGFloat = 6, outgoing: Bool = false, openToken: UUID? = nil,
                      color: UIColor = .black) async throws -> UUID {
        let source = UIGraphicsImageRenderer(size: CGSize(width: width, height: 6))
            .jpegData(withCompressionQuality: 1) {
                color.setFill()
                $0.fill(CGRect(x: 0, y: 0, width: width, height: 6))
            }
        let photo = try PhotoCodec.prepare(source)
        let me = recipient, peer = sender
        let snap = try Snap(senderID: outgoing ? me : peer, recipientID: outgoing ? peer : me, issuedAt: 1_000_000,
                            digest: photo.digest, key: photo.key, seconds: seconds, retention: retention,
                            openToken: openToken)
        let id = UUID()
        try await vault.transaction(staging: photo.ciphertext, id: id) { state in
            state.account = Account(card: Card(id: me, identityKey: Data()), credential: Data(), pending: [])
            if state.contacts[peer] == nil {
                state.contacts[peer] = Contact(card: Card(id: peer, identityKey: Data()),
                                               isFriend: true, localVerified: true, remoteVerified: true)
            }
            state.recordPhoto(StoredPhoto(snap: snap, assetID: id), outgoing: outgoing)
        }
        return id
    }

    func testPhotoReceiptWaitsForFirstDisplayAndIgnoresReplayAndCancellation() async throws {
        let vault = try Vault(namespace: namespace)
        let replay = try await seed(vault, .replay, openToken: UUID())
        let cancelled = try await seed(vault, .replay, openToken: UUID())
        let timed = try await seed(vault, .replay, seconds: 1, openToken: UUID())
        let unlimited = try await seed(vault, .saved, openToken: UUID())
        let session = try session(vault)
        await session.refresh()
        let viewer = session.viewer
        _ = try await viewer.open(replay, now: wall)
        viewer.dismiss()
        _ = try viewer.replay()
        viewer.didDisplay()
        viewer.dismiss()
        _ = try await viewer.open(cancelled, now: wall)
        session.setActive(false)
        viewer.didDisplay()
        let resumed = try self.session(vault)
        await resumed.refresh()
        let active = resumed.viewer
        _ = try await active.open(timed, now: wall)
        let before = try await vault.inspect { state, _ in state }
        XCTAssertEqual(before.inbox.map(\.id), [unlimited])
        XCTAssertEqual(before.history[timed]?.seenAt, wall)
        XCTAssertFalse(before.history.values.contains { $0.openNotified == true })
        active.didDisplay()
        active.didDisplay()
        try await vault.waitForOpenReceipt(timed)
        active.dismiss()
        _ = try await active.open(unlimited, now: wall)
        active.didDisplay()
        try await vault.waitForOpenReceipt(unlimited)
        let notified = try await vault.inspect { state, _ in state.history.values.filter { $0.openNotified == true } }
        XCTAssertEqual(Set(notified.map(\.id)), [timed, unlimited])
    }

    func testInlinePhotoReceiptRequiresUncoveredVisibleDecodedImage() async throws {
        let vault = try Vault(namespace: namespace)
        let id = try await seed(vault, .saved, openToken: UUID())
        let hidden = try await seed(vault, .saved, openToken: UUID())
        let session = try session(vault)
        await session.refresh()
        _ = try await session.viewer.preview(id, peer: sender)
        await session.markSeen(id)
        await session.markSeen(hidden)
        let item = try XCTUnwrap(session.thread(for: sender).first { $0.id == id })
        let offscreen = try XCTUnwrap(session.thread(for: sender).first { $0.id == hidden })
        XCTAssertTrue(session.canReveal(item))
        XCTAssertTrue(session.canReveal(offscreen))
        let controls = ThreadControls()
        controls.recipients = true
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let rows = ScrollView {
            VStack {
                MessageRow(item: item)
                Color.clear.frame(height: 500)
                MessageRow(item: offscreen)
            }
        }.frame(height: 320).environment(session).environment(controls)
        window.rootViewController = UIHostingController(rootView: rows)
        window.isHidden = false
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(200))
        let covered = try await vault.inspect { state, _ in state.history[id] }
        XCTAssertNotEqual(covered?.openNotified, true)
        controls.recipients = false
        try await vault.waitForOpenReceipt(id)
        let prefetched = try await vault.inspect { state, _ in state.history[hidden] }
        XCTAssertNotEqual(prefetched?.openNotified, true)
    }

    func testTextTimerIgnoresBubblePadding() async throws {
        let vault = try Vault(namespace: namespace)
        let me = recipient, peer = sender, first = UUID(), next = UUID()
        try await vault.transaction { state in
            state.account = Account(card: Card(id: me, identityKey: Data()), credential: Data(), pending: [])
            state.contacts[peer] = Contact(card: Card(id: peer, identityKey: Data()),
                                           isFriend: true, localVerified: true, remoteVerified: true)
            state.record(.text("Visible"), id: first, peer: peer, issuedAt: 999_000, outgoing: false, policy: .initial)
            let longText = String(repeating: "line\n", count: 800)
            state.record(.text(longText), id: next, peer: peer, issuedAt: 999_001, outgoing: false, policy: .initial)
        }
        let session = try session(vault)
        await session.refresh()
        let items = session.thread(for: peer)
        let upper = try XCTUnwrap(items.first { $0.id == first })
        let lower = try XCTUnwrap(items.first { $0.id == next })
        let controls = ThreadControls()
        func viewport(showing points: CGFloat) -> some View {
            ScrollView {
                VStack(spacing: 0) {
                    MessageRow(item: upper).frame(height: 140 - points)
                    MessageRow(item: lower)
                }
            }
            .frame(width: 280, height: 140)
            .environment(session).environment(controls)
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: viewport(showing: 5))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }

        func waitUntilRead(_ id: UUID) async throws {
            let timeout = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < timeout {
                if session.thread(for: peer).contains(where: { $0.id == id && !$0.isUnread }) { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("The visible text never started its timer")
        }
        try await waitUntilRead(first)
        let before = try await vault.transaction { $0.history[next]?.seenAt }
        XCTAssertNil(before, "Only five points of the next bubble’s padding were visible")

        wall += 10
        host.rootView = viewport(showing: 36)
        try await waitUntilRead(next)
        let after = try await vault.transaction { $0.history[next]?.seenAt }
        XCTAssertEqual(after, wall)
    }

    func testInlineEligibility() async throws {
        let vault = try Vault(namespace: namespace)
        let savedInfinity = try await seed(vault, .saved, width: 1024)
        let timed = try await seed(vault, .saved, seconds: 10)
        let limited = try await seed(vault, .replay)
        let sent = try await seed(vault, .saved, outgoing: true)
        let session = try session(vault)
        await session.refresh()
        let viewer = session.viewer
        var allowedPreviews: [UUID] = []
        for id in [savedInfinity, timed, limited] {
            if let image = try? await viewer.preview(id, peer: sender) {
                allowedPreviews.append(id)
                XCTAssertLessThanOrEqual(image.width, 768)
            }
        }
        XCTAssertEqual(allowedPreviews, [savedInfinity])
        _ = try await viewer.preview(sent, peer: sender)
        let wrongPeer = try? await viewer.preview(savedInfinity, peer: UUID())
        XCTAssertNil(wrongPeer)
        XCTAssertNil(viewer.image)
        for id in [timed, limited] { await session.markSeen(id) }
        let afterLoads = try await vault.transaction { $0 }
        XCTAssertEqual(afterLoads.inbox.filter { $0.snap.retention != .saved }.map(\.id), [limited])
        XCTAssertTrue(afterLoads.history.values.allSatisfy { $0.seenAt == nil })
        await session.markSeen(savedInfinity)
        XCTAssertEqual(session.thread(for: sender).first { $0.id == savedInfinity }?.seenAt, wall)
        _ = try await viewer.open(timed, now: wall)
        let opened = try await vault.transaction { $0.history[timed] }
        XCTAssertEqual(opened?.seenAt, wall)
    }

    func testFailedFirstReadHidesTextAndPhotoUntilCommittedEvenAfterRestart() async throws {
        let failures = Mutex<Int?>(nil)
        let vault = try Vault(namespace: namespace, beforeCommit: {
            try failures.withLock { count in
                if let attempts = count {
                    count = attempts + 1
                    throw CocoaError(.fileWriteOutOfSpace)
                }
            }
        })
        let photo = try await seed(vault, .saved)
        let text = UUID(), peer = sender
        try await vault.transaction { state in
            state.record(.text("Private"), id: text, peer: peer, issuedAt: 999_000, outgoing: false, policy: .initial)
        }
        let app = try session(vault)
        await app.refresh()
        let items = app.thread(for: peer)
        XCTAssertEqual(items.map(\.id), [text, photo])
        _ = try await app.viewer.preview(photo, peer: peer)
        XCTAssertFalse(items.contains(where: app.canReveal))
        failures.withLock { $0 = 0 }
        let controls = ThreadControls()
        let rows = ScrollView {
            VStack {
                ForEach(items) { MessageRow(item: $0) }
            }
        }.environment(app).environment(controls)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: rows)
        window.isHidden = false
        defer { window.isHidden = true }
        let timeout = ContinuousClock.now + .seconds(2)
        while failures.withLock({ $0 ?? 0 }) < 2 && ContinuousClock.now < timeout {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(failures.withLock { $0 }, 2, "Each visible row must stop after a failed write")
        XCTAssertFalse(app.thread(for: peer).contains(where: app.canReveal))
        let persisted = try await vault.inspect { state, _ in state.history }
        XCTAssertTrue(persisted.values.allSatisfy(\.isUnread))
        window.isHidden = true
        app.setActive(false)
        wall += 90_000
        let restarted = try session(Vault(namespace: namespace))
        await restarted.refresh()
        XCTAssertFalse(restarted.thread(for: peer).contains(where: restarted.canReveal))
        for id in [text, photo] { await restarted.markSeen(id) }
        let shown = restarted.thread(for: peer)
        XCTAssertEqual(shown.map(\.id), [text, photo])
        XCTAssertTrue(shown.allSatisfy(restarted.canReveal))
        XCTAssertEqual(shown.map(\.deadline), [wall + 86_400, wall + 86_400])
        try await restarted.deleteItem(text)
        XCTAssertFalse(restarted.canReveal(try XCTUnwrap(shown.first)))
        XCTAssertTrue(restarted.canReveal(try XCTUnwrap(shown.last)))
        restarted.leave()
        XCTAssertFalse(shown.contains(where: restarted.canReveal))
        wall += 86_400
        let expired = try session(Vault(namespace: namespace))
        await expired.refresh()
        XCTAssertTrue(expired.thread(for: peer).isEmpty)
    }

    func testPreviewRevocation() async throws {
        let vault = try Vault(namespace: namespace)
        let id = try await seed(vault, .saved)
        let session = try session(vault)
        await session.refresh()
        let viewer = session.viewer
        func assertRevoked(during action: () async throws -> Void) async throws {
            let (decoded, ready) = AsyncStream<Void>.makeStream()
            let (waiting, resume) = AsyncStream<Void>.makeStream()
            defer { resume.finish() }
            let loading = Task {
                defer { ready.finish() }
                return try? await viewer.preview(id, peer: sender) { sealed in
                    let image = try await PhotoCodec.preview(sealed)
                    ready.yield()
                    for await _ in waiting { break }
                    return image
                }
            }
            var iterator = decoded.makeAsyncIterator()
            let started: Void? = await iterator.next()
            XCTAssertNotNil(started)
            try await action()
            resume.finish()
            let stale = await loading.value
            XCTAssertNil(stale)
        }
        try await assertRevoked { session.leave() }
        XCTAssertTrue(session.thread(for: sender).isEmpty)
        session.active = true
        viewer.setActive(true)
        XCTAssertTrue(session.thread(for: sender).isEmpty)
        await session.refresh()
        _ = try await viewer.preview(id, peer: sender)
        try await assertRevoked { try await session.deleteItem(id) }
        XCTAssertTrue(session.thread(for: sender).isEmpty)
        let file = try? await vault.read(id)
        XCTAssertNil(file)
    }

    /// How many pixels are red between two heights. It draws the content, not its window: another test can leave
    /// the app's privacy cover on every window.
    private func red(in view: UIView, from top: CGFloat, to bottom: CGFloat) throws -> Int {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: view.bounds.width.rounded(), height: bottom - top)
        let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            view.drawHierarchy(in: view.bounds.offsetBy(dx: 0, dy: -top), afterScreenUpdates: true)
        }
        let picture = try XCTUnwrap(image.cgImage), width = picture.width, height = picture.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return stride(from: 0, to: bytes.count, by: 4).count { bytes[$0] > 200 && bytes[$0 + 1] < 60 && bytes[$0 + 2] < 60 }
    }

    func testDeletingAMessageLeavesTheOtherThumbnailsAlone() async throws {
        let vault = try Vault(namespace: namespace)
        let kept = try await seed(vault, .saved, outgoing: true, color: .red)
        let deleted = try await seed(vault, .saved, outgoing: true)
        let session = try session(vault)
        await session.refresh()
        let item = try XCTUnwrap(session.thread(for: sender).first { $0.id == kept })
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let rows = VStack(spacing: 0) {
            MessageRow(item: item).frame(height: 300)
            Quote(original: item, name: "You").frame(height: 100)
        }
        let content = UIHostingController(rootView: rows.frame(maxHeight: .infinity, alignment: .top)
            .ignoresSafeArea().environment(session).environment(ThreadControls()))
        window.rootViewController = content
        window.isHidden = false
        defer { window.isHidden = true }
        let loaded = ContinuousClock.now + .seconds(5)
        while try red(in: content.view, from: 0, to: 300) == 0 || red(in: content.view, from: 300, to: 400) == 0, .now < loaded {
            try await Task.sleep(for: .milliseconds(20))
        }
        let row = try red(in: content.view, from: 0, to: 300), quote = try red(in: content.view, from: 300, to: 400)
        XCTAssertGreaterThan(row, 10_000)
        XCTAssertGreaterThan(quote, 1_000)
        // Whoever reads it again can't open it.
        let folder = URL.applicationSupportDirectory.appending(path: namespace.uuidString)
        let files = try XCTUnwrap(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }
        try Data([1]).write(to: XCTUnwrap(files.first { $0.lastPathComponent.contains(kept.uuidString) }))
        let again = try? await session.viewer.preview(kept, peer: sender)
        XCTAssertNil(again)
        try await session.deleteItem(deleted)
        XCTAssertEqual(session.thread(for: sender).map(\.id), [kept])
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertGreaterThan(try red(in: content.view, from: 0, to: 300), row * 9 / 10, "The photo in its row loaded again")
        XCTAssertGreaterThan(try red(in: content.view, from: 300, to: 400), quote * 9 / 10, "The photo in the quote loaded again")
    }

    func testAThumbnailGoesOnLoadingWhileAnotherMessageIsDeleted() async throws {
        let vault = try Vault(namespace: namespace)
        let kept = try await seed(vault, .saved, outgoing: true)
        let deleted = try await seed(vault, .saved, outgoing: true)
        let session = try session(vault)
        await session.refresh()
        let image = try? await session.viewer.preview(kept, peer: sender) { sealed in
            try await session.deleteItem(deleted)
            return try await PhotoCodec.preview(sealed)
        }
        XCTAssertNotNil(image)
        XCTAssertEqual(session.thread(for: sender).map(\.id), [kept])
    }

    func testExpiryWhileOpen() async throws {
        let vault = try Vault(namespace: namespace)
        let id = try await seed(vault, .saved)
        let session = try session(vault)
        await session.refresh()
        let viewer = session.viewer
        _ = try await viewer.open(id, now: wall)
        XCTAssertEqual(session.thread(for: sender).first?.deadline, wall + 86_400)
        viewer.didDisplay()
        wall += 86_399
        XCTAssertNotNil(viewer.image)
        XCTAssertEqual(session.thread(for: sender).map(\.id), [id])
        wall += 1
        XCTAssertNil(viewer.image)
        XCTAssertTrue(session.thread(for: sender).isEmpty)
        let expired = try? await viewer.preview(id, peer: sender)
        XCTAssertNil(expired)
        try await viewer.sweep()
        let state = try await vault.transaction { $0 }
        XCTAssertTrue(state.history.isEmpty)
        XCTAssertTrue(state.inbox.isEmpty)
        XCTAssertTrue(state.attachmentIDs.isEmpty)
    }

    func testIdentityReplacementInvalidatesPreviouslyVerifiedContent() async throws {
        let vault = try Vault(namespace: namespace)
        let saved = try await seed(vault, .saved)
        let session = try session(vault)
        await session.refresh()
        _ = try await session.viewer.open(saved, now: wall)
        let peer = sender
        try await vault.transaction { state in
            state.contacts[peer] = Contact(card: Card(id: peer, identityKey: Data([1])),
                                           isFriend: true, localVerified: true, remoteVerified: true)
        }
        XCTAssertTrue(session.thread(for: peer).isEmpty)
        XCTAssertNil(session.viewer.image)
        let preview = try? await session.viewer.preview(saved, peer: peer)
        XCTAssertNil(preview)
    }

    func testLeavingDuringRefreshCannotRestoreContent() async throws {
        let vault = try Vault(namespace: namespace)
        let id = try await seed(vault, .saved)
        let session = try session(vault)
        let leave = Task { session.path = [] }
        await session.refresh()
        await leave.value
        XCTAssertTrue(session.thread(for: sender).isEmpty)
        let inactiveImage = try? await session.viewer.open(id, now: wall)
        XCTAssertNil(inactiveImage)
        let unseen = try await vault.transaction { $0.history[id]?.isUnread }
        XCTAssertEqual(unseen, true)
    }

    /// A chat with one text. What changes in it while it is open, and what Chats has to say afterwards.
    private func openChat(_ vault: Vault, outgoing: Bool) async throws -> (session: Session, change: () async throws -> Void) {
        let me = recipient, peer = sender, id = UUID(), now = wall
        try await vault.transaction { state in
            state.account = Account(card: Card(id: me, identityKey: Data()), credential: Data(), pending: [])
            state.contacts[peer] = Contact(card: Card(id: peer, identityKey: Data()), isFriend: true, localVerified: true, remoteVerified: true)
            state.history = [:]
            state.record(.text("Private"), id: id, peer: peer, issuedAt: 1_000_000, outgoing: outgoing, policy: .initial, message: UUID())
            if outgoing { state.history[id]?.status = .sent }
        }
        let session = try session(vault)
        await session.refresh()
        XCTAssertEqual(session.inbox.activity[peer]?.compactLabel, outgoing ? "Sent" : "New message")
        return (session, {
            try await vault.transaction { state in
                if outgoing { state.history[id]?.marks = [peer: ItemTimes(delivered: 1_000_001, seen: 1_000_002)] }
                else { state.markSeen(id, at: now) }
            }
        })
    }

    /// Nothing here syncs, polls or refreshes by itself.
    private func expectInChats(_ label: String, _ session: Session, _ message: String, line: UInt = #line) async throws {
        let end = ContinuousClock.now + .seconds(2)
        while session.inbox.activity[sender]?.compactLabel != label, .now < end { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(session.inbox.activity[sender]?.compactLabel, label, message, line: line)
        XCTAssertEqual(session.inbox.activity[sender]?.unread, 0, message, line: line)
        XCTAssertTrue(session.thread(for: sender).isEmpty, "Nothing of the chat may stay", line: line)
    }

    func testChatsIsNeverOlderThanTheChatThatWasLeft() async throws {
        for (outgoing, label) in [(false, "Received"), (true, "Opened")] {
            let vault = try Vault(namespace: namespace)
            var (session, change) = try await openChat(vault, outgoing: outgoing)
            try await change()
            let leave = Task { [session] in session.path = [] }
            await session.refresh()
            await leave.value
            try await expectInChats(label, session, "The chat was left while a refresh was running")

            (session, change) = try await openChat(vault, outgoing: outgoing)
            try await change()
            session.path = []
            try await expectInChats(label, session, "Nothing had refreshed")

            (session, change) = try await openChat(vault, outgoing: outgoing)
            try await change()
            session.path = []
            let next = Task { [session] in session.path = [.settings] }
            await next.value
            try await expectInChats(label, session, "The next page was opened before the refresh had finished")
        }
    }

    func testVisibleOnlyAndActiveThread() async throws {
        let vault = try Vault(namespace: namespace)
        let peer = sender, visible = UUID(), offscreen = UUID()
        let saved = try await seed(vault, .saved)
        let short = ChatPolicy(duration: .fiveMinutes, revision: 1, author: peer)
        try await vault.transaction { state in
            state.record(.text("Older"), id: offscreen, peer: peer, issuedAt: 998_000, outgoing: false, policy: short)
            state.record(.text("Visible"), id: visible, peer: peer, issuedAt: 1_001_000, outgoing: false, policy: short)
        }
        let session = try session(vault)
        await session.refresh()
        let activity = session.inbox.activity[peer]
        XCTAssertEqual(activity?.label, "New message")
        XCTAssertEqual(activity?.kind, .newMessage)
        XCTAssertEqual(activity?.unread, 4)
        XCTAssertEqual(activity?.sent, wall + 1)
        XCTAssertEqual(session.policy(for: peer), short)
        let setting = try XCTUnwrap(session.thread(for: peer).first { $0.content == .setting })
        XCTAssertEqual(session.thread(for: peer).map(\.id), [setting.id, offscreen, saved, visible])
        XCTAssertTrue(session.thread(for: UUID()).isEmpty)
        await session.markSeen(visible)
        wall += 299
        await session.markSeen(visible)
        XCTAssertEqual(session.thread(for: peer).last?.deadline, wall + 1)
        wall += 1
        XCTAssertEqual(session.thread(for: peer).map(\.id), [setting.id, offscreen, saved])
        await session.refresh()
        XCTAssertEqual(session.inbox.activity[peer]?.unread, 3)
        XCTAssertEqual(session.inbox.activity[peer]?.kind, .newSnap)
        session.path = []
        XCTAssertTrue(session.thread(for: peer).isEmpty)
        let stale = try? await session.viewer.preview(saved, peer: peer)
        XCTAssertNil(stale)
        await session.markSeen(offscreen)
        let unread = try await vault.transaction { $0.history[offscreen]?.isUnread }
        XCTAssertEqual(unread, true)
        session.path = [.conversation(peer)]
        await session.refresh()
        _ = try await session.viewer.open(saved, now: wall)
        try await vault.transaction { $0.suspend(peer) }
        XCTAssertTrue(session.thread(for: peer).isEmpty)
        XCTAssertNil(session.viewer.image)
        await session.refresh()
        XCTAssertNil(session.inbox.activity[peer])
        XCTAssertEqual(Set(session.inbox.blockedCopies[peer, default: []].map(\.id)), [saved, offscreen])
        try await session.deleteItem(offscreen)
        let remaining = try await vault.transaction { Set($0.history.keys) }
        XCTAssertEqual(remaining, [setting.id, saved])
    }

    func testRetentionMatrix() async throws {
        let vault = try Vault(namespace: namespace)
        let viewer = viewer(vault)
        for retention in Retention.allCases {
            for seconds in (1...10).map(Optional.some) + [nil] {
                let id = try await seed(vault, retention, seconds: seconds)
                _ = try await viewer.open(id, now: wall)
                if retention != .saved {
                    let persistedTemporaryKey = try await vault.transaction { state in
                        state.inbox.first { $0.id == id }?.snap.key
                    }
                    XCTAssertNil(persistedTemporaryKey)
                    let file = try? await vault.read(id)
                    XCTAssertNil(file)
                }
                instant += .seconds(30)
                try await viewer.sweep()
                XCTAssertNotNil(viewer.image)
                viewer.didDisplay()
                instant += .seconds((seconds ?? 100) - 1)
                viewer.didDisplay()
                try await viewer.sweep()
                XCTAssertNotNil(viewer.image)
                instant += .seconds(1)
                try await viewer.sweep()
                XCTAssertEqual(viewer.image == nil, seconds != nil)
                viewer.dismiss()
                var permittedReplays = 0
                for _ in 0..<2 {
                    if (try? viewer.replay()) != nil {
                        permittedReplays += 1
                        viewer.didDisplay()
                        instant += .seconds(seconds ?? 100)
                        try await viewer.sweep()
                        XCTAssertEqual(viewer.image == nil, seconds != nil)
                        viewer.dismiss()
                    }
                }
                XCTAssertEqual(permittedReplays, retention == .replay ? 1 : 0)
                viewer.leaveConversation()
                let restarted = self.viewer(try Vault(namespace: namespace))
                let canReopenAfterRestart = (try? await restarted.open(id, now: wall)) != nil
                XCTAssertEqual(canReopenAfterRestart, retention == .saved)
                restarted.dismiss()
            }
        }
    }

    func testOtherOpensPreserveReplayAndItsOwnTimer() async throws {
        let vault = try Vault(namespace: namespace)
        let viewer = viewer(vault)
        let first = try await seed(vault, .replay, seconds: 1)
        _ = try await viewer.open(first, now: wall)
        viewer.dismiss()
        for retention in Retention.allCases {
            let other = try await seed(vault, retention, seconds: 10)
            _ = try await viewer.open(other, now: wall)
            viewer.dismiss()
            XCTAssertTrue(viewer.replayIDs.contains(first), "\(retention)")
        }
        _ = try viewer.replay(first)
        viewer.didDisplay()
        instant += .seconds(1)
        try await viewer.sweep()
        XCTAssertNil(viewer.image)
    }

    func testEveryReplayIsHeldAndWorksOnce() async throws {
        let vault = try Vault(namespace: namespace)
        let viewer = viewer(vault)
        let first = try await seed(vault, .replay)
        let second = try await seed(vault, .replay)
        for id in [first, second] {
            _ = try await viewer.open(id, now: wall)
            viewer.dismiss()
        }
        XCTAssertEqual(viewer.replayIDs, [first, second])
        for (id, others) in [(first, [second]), (second, [])] {
            _ = try viewer.replay(id)
            viewer.dismiss()
            XCTAssertEqual(viewer.replayIDs, Set(others))
            XCTAssertThrowsError(try viewer.replay(id))
        }
    }

    /// What a property list holds, with another word.
    private func rewriting(_ value: Any, _ word: String, as other: String) -> Any {
        switch value {
        case let text as String: text == word ? other : text
        case let list as [Any]: list.map { rewriting($0, word, as: other) }
        case let fields as [String: Any]: fields.mapValues { rewriting($0, word, as: other) }
        default: value
        }
    }

    func testAViewOnceSnapStillUnopenedFromBuild14CanBeReplayedOnce() async throws {
        let id = try await seed(Vault(namespace: namespace), .replay)
        let stored = try StoredVault(namespace)
        try stored.database.write { access in
            for (table, filter) in [("fields", "WHERE key = 'inbox'"), ("history", "")] {
                let rows = try access.rows("SELECT key, value FROM \(table) \(filter)")
                XCTAssertEqual(rows.count, 1, table)
                for row in rows {
                    guard case .blob(let value) = row[1] else { return XCTFail(table) }
                    let content = try PropertyListSerialization.propertyList(from: value, format: nil)
                    let old = try PropertyListSerialization.data(fromPropertyList: rewriting(content, "replay", as: "once"),
                                                                 format: .binary, options: 0)
                    XCTAssertNotNil(old.range(of: Data("once".utf8)), table)
                    try access.run("UPDATE \(table) SET value = ? WHERE key = ?", [.blob(old), row[0]])
                }
            }
        }
        let viewer = viewer(try Vault(namespace: namespace))
        _ = try await viewer.open(id, now: wall)
        viewer.dismiss()
        _ = try viewer.replay(id)
        viewer.dismiss()
        XCTAssertThrowsError(try viewer.replay(id))
        let again = try? await viewer.open(id, now: wall)
        XCTAssertNil(again)
    }

    private func comesBack(_ session: Session) async {
        session.active = true // Without a sync.
        session.viewer.setActive(true)
        await session.refresh()
    }

    // Control Center or a banner is not leaving.
    func testAnUnusedReplayOutlastsAGlanceAwayAndEndsWithTheApp() async throws {
        let vault = try Vault(namespace: namespace)
        let first = try await seed(vault, .replay), second = try await seed(vault, .replay)
        let session = try session(vault), viewer = session.viewer
        await session.refresh()
        _ = try await viewer.open(first, now: wall)
        viewer.dismiss()
        _ = try await viewer.open(second, now: wall)
        session.setActive(false)
        XCTAssertNil(viewer.image)
        XCTAssertThrowsError(try viewer.replay(first), "Nothing opens without the focus")
        await comesBack(session)
        XCTAssertEqual(viewer.replayIDs, [first, second])
        _ = try viewer.replay(first)
        viewer.dismiss()
        XCTAssertThrowsError(try viewer.replay(first))
        // iOS takes the focus first. Then the app is gone or the phone locks.
        session.setActive(false)
        session.leave()
        await comesBack(session)
        XCTAssertEqual(viewer.replayIDs, [])
        XCTAssertThrowsError(try viewer.replay(second))
    }

    /// The vault asks for the focus right before it commits, so it can go after that. The snap is spent then, and nobody
    /// has seen it.
    func testASnapThatIsSpentAsTheFocusGoesCanStillBeReplayed() async throws {
        let late = Mutex<(@MainActor @Sendable () -> Void)?>(nil)
        let vault = try Vault(namespace: namespace, beforeCommit: {
            guard let change = late.withLock({ change in
                defer { change = nil }
                return change
            }) else { return }
            DispatchQueue.main.sync { MainActor.assumeIsolated(change) }
        })
        let session = try session(vault), viewer = session.viewer
        for fromChats in [false, true] {
            for leaves in [false, true] {
                let id = try await seed(vault, .replay), name = "From Chats: \(fromChats), leaves: \(leaves)"
                session.path = fromChats ? [] : [.conversation(sender)]
                session.page = .chats
                await session.refresh()
                late.withLock {
                    $0 = {
                        session.setActive(false)
                        if leaves { session.leave() }
                    }
                }
                if fromChats { session.openSnaps(in: .direct(sender)) } else { session.openSnap(id, in: .direct(sender)) }
                for _ in 0..<300 where session.active || viewer.isOpening { try await Task.sleep(for: .milliseconds(10)) }
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertFalse(viewer.isPresenting, name)
                let isSpent = try await vault.inspect { state, _ in state.inbox.isEmpty }
                XCTAssertTrue(isSpent, name)
                await comesBack(session)
                XCTAssertNil(session.alert, name)
                if fromChats {
                    session.path = [.conversation(sender)]
                    await session.refresh()
                }
                XCTAssertEqual(viewer.replayIDs, leaves ? [] : [id], name)
                if !leaves { _ = try viewer.replay(id) }
                viewer.dismiss()
                XCTAssertThrowsError(try viewer.replay(id), name)
            }
        }
    }

    func testARowSaysOnlyWhatALimitedSnapIsAndOffersItsReplayUntilTheChatIsLeft() async throws {
        Spoken.start()
        let vault = try Vault(namespace: namespace)
        let id = try await seed(vault, .replay, seconds: 5)
        let session = try session(vault)
        await session.refresh()
        func row(_ content: ChatItem.Content) throws -> CGFloat {
            let item = ChatItem(id: UUID(), peer: sender, issuedAt: 1_000_000, content: content, policy: nil, temporaryExpiry: nil)
            let view = MessageRow(item: item).environment(session).environment(ThreadControls()).dynamicTypeSize(.large).fixedSize()
            return try XCTUnwrap(ImageRenderer(content: view).uiImage).size.width
        }
        // The saved one has the same words and then its bookmark.
        XCTAssertLessThan(try row(.photo(retention: .replay, seconds: 5)) + 12, try row(.photo(retention: .saved, seconds: 5)))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        func says(_ item: ChatItem) async throws -> [Spoken.Element] {
            window.rootViewController = UIHostingController(rootView: MessageRow(item: item)
                .environment(session).environment(ThreadControls()))
            window.isHidden = false
            try await Task.sleep(for: .milliseconds(200))
            // Its time is the other element.
            return Spoken.elements(in: window).dropLast()
        }
        func snap() throws -> ChatItem { try XCTUnwrap(session.thread(for: sender).first { $0.id == id }) }
        let video = ChatItem(id: UUID(), peer: sender, issuedAt: 1_000_000,
                             content: .video(retention: .replay, playback: .once, durationMS: 1_000), policy: nil, temporaryExpiry: nil)
        var words = try await says(video)
        XCTAssertEqual(words.map(\.label), ["Open video"])
        words = try await says(snap())
        XCTAssertEqual(words, [.init(label: "Open photo", value: "5 seconds")])
        _ = try await session.viewer.open(id, now: wall)
        session.viewer.dismiss()
        await session.refresh()
        words = try await says(snap())
        XCTAssertEqual(words.map(\.label), ["Replay"])
        session.path = []
        session.path = [.conversation(sender)]
        await session.refresh()
        words = try await says(snap())
        XCTAssertEqual(words.map(\.label), ["Opened"])
    }

    func testSpentPhotoIsUnavailableAfterReopeningVault() async throws {
        let vault = try Vault(namespace: namespace)
        let first = try await seed(vault, .replay)
        _ = try await viewer(vault).open(first, now: wall)
        do {
            _ = try await viewer(Vault(namespace: namespace)).open(first, now: wall)
            XCTFail("Reopened a spent photo")
        } catch Viewer.Failure.unavailable {}
    }

    func testDoubleTap() async throws {
        let vault = try Vault(namespace: namespace)
        let viewer = viewer(vault)
        let id = try await seed(vault, .replay)
        let taps = (0..<2).map { _ in Task { (try? await viewer.open(id, now: wall)) != nil } }
        var simultaneousSuccesses = 0
        for tap in taps where await tap.value { simultaneousSuccesses += 1 }
        XCTAssertEqual(simultaneousSuccesses, 1)
        viewer.dismiss()
        XCTAssertNoThrow(try viewer.replay())
    }

    func testExpiryAndIndependentDeletion() async throws {
        let vault = try Vault(namespace: namespace)
        let viewer = viewer(vault)
        let first = try await seed(vault, .replay)
        let second = try await seed(vault, .replay)
        let saved = try await seed(vault, .saved)
        let other = try await seed(vault, .saved)
        try await viewer.deleteSaved(saved)
        _ = try await viewer.open(first, now: wall)
        viewer.didDisplay()
        let spent = try await vault.transaction { $0.receipts.count }
        XCTAssertEqual(spent, 2)
        wall += 86_400
        try await viewer.sweep()
        XCTAssertNotNil(viewer.image)
        viewer.dismiss()
        XCTAssertThrowsError(try viewer.replay())
        let remaining = try await vault.transaction { $0.inbox.map(\.id) }
        XCTAssertEqual(remaining, [other])
        let expired = try? await viewer.open(second, now: wall)
        XCTAssertNil(expired)
        _ = try await viewer.open(other, now: wall)
    }

    func testFailedCommitAndTrustChange() async throws {
        let vault = try Vault(namespace: namespace)
        let id = try await seed(vault, .replay)
        let failing = viewer(try Vault(namespace: namespace, beforeCommit: {
            throw CocoaError(.fileWriteOutOfSpace)
        }))
        let uncommitted = try? await failing.open(id, now: wall)
        XCTAssertNil(uncommitted)
        XCTAssertNil(failing.image)
        let peer = sender
        try await vault.transaction { $0.contacts[peer]?.changed = true }
        let viewer = viewer(vault)
        let untrusted = try? await viewer.open(id, now: wall)
        XCTAssertNil(untrusted)
        try await vault.transaction { $0.contacts[peer]?.changed = false }
        _ = try await viewer.open(id, now: wall)
    }

    func testEligibilityWithoutSweep() async throws {
        let vault = try Vault(namespace: namespace)
        let viewer = viewer(vault)
        let first = try await seed(vault, .replay)
        let second = try await seed(vault, .replay)
        _ = try await viewer.open(first, now: wall)
        viewer.dismiss()
        wall += 86_400
        XCTAssertThrowsError(try viewer.replay())
        let expired = try? await viewer.open(second, now: wall)
        XCTAssertNil(expired)
    }

    func testDeleteDuringOpenOnlyCancelsMatchingPhoto() async throws {
        let vault = try Vault(namespace: namespace)
        let viewer = viewer(vault)
        for matching in [false, true] {
            let saved = try await seed(vault, .saved)
            let opening = matching ? saved : try await seed(vault, .replay)
            let deletion = Task {
                XCTAssertTrue(viewer.isOpening)
                try await viewer.deleteSaved(saved)
            }
            let image = try? await viewer.open(opening, now: wall)
            try await deletion.value
            XCTAssertEqual(image == nil, matching)
            XCTAssertEqual(viewer.image == nil, matching)
            let remaining = try await vault.transaction { $0.inbox.count }
            XCTAssertEqual(remaining, 0)
            viewer.dismiss()
        }
    }

    func testInterruption() async throws {
        let vault = try Vault(namespace: namespace)
        let viewer = viewer(vault)
        for name in [UIApplication.willResignActiveNotification, UIApplication.protectedDataWillBecomeUnavailableNotification] {
            let id = try await seed(vault, .saved)
            let interruption = Task {
                XCTAssertTrue(viewer.isOpening)
                NotificationCenter.default.post(name: name, object: nil)
                viewer.setActive(true)
            }
            let stale = try? await viewer.open(id, now: wall)
            await interruption.value
            XCTAssertNil(stale)
            XCTAssertNil(viewer.image)
            let temporary = try await seed(vault, .replay)
            _ = try await viewer.open(temporary, now: wall)
            NotificationCenter.default.post(name: name, object: nil)
            XCTAssertNil(viewer.image)
            viewer.setActive(true)
            // Losing the focus is not leaving. Locking the phone is.
            XCTAssertEqual(viewer.replayIDs, name == UIApplication.willResignActiveNotification ? [temporary] : [], name.rawValue)
            if viewer.replayID != nil { _ = try viewer.replay() }
            viewer.dismiss()
        }
        let id = try await seed(vault, .replay)
        _ = try await viewer.open(id, now: wall)
        viewer.dismiss()
        XCTAssertEqual(viewer.replayID, id)
        viewer.leaveConversation()
        let canReplayAfterLeaving = (try? viewer.replay()) != nil
        XCTAssertFalse(canReplayAfterLeaving)
    }
}

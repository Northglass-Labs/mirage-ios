import SwiftUI
import XCTest
@testable import Mirage

/// An open picture, snap or story that is dragged down closes, as with its button.
@MainActor
final class DragToCloseTests: XCTestCase {
    private let namespace = UUID()
    private let me = UUID(), friend = UUID()
    private var window: UIWindow?
    private var hadReduceMotion: Bool?
    private var chat: ConversationID { .direct(friend) }

    override func tearDown() async throws {
        if let hadReduceMotion { try setReduceMotion(hadReduceMotion) }
        window?.isHidden = true
        window = nil
        DeviceKey(account: namespace.uuidString).rollbackCreation()
        try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: namespace.uuidString))
    }

    // MARK: Decisions

    private func down(_ height: CGFloat, across width: CGFloat = 0) -> CGSize { CGSize(width: width, height: height) }

    func testItBeginsOnceItIsClearlyDownward() {
        XCTAssertTrue(DragToClose.begins(down(30, across: 4)))
        XCTAssertTrue(DragToClose.begins(down(30, across: -15)))
        XCTAssertFalse(DragToClose.begins(down(30, across: 30)))
        XCTAssertFalse(DragToClose.begins(down(30, across: -16)))
        XCTAssertFalse(DragToClose.begins(down(12)))
        XCTAssertFalse(DragToClose.begins(down(-40)))
    }

    func testItClosesPastADistanceOrWithEnoughSpeed() {
        XCTAssertTrue(DragToClose.closes(translation: down(121), predictedEnd: down(121)))
        XCTAssertFalse(DragToClose.closes(translation: down(119), predictedEnd: down(119)))
        XCTAssertTrue(DragToClose.closes(translation: down(60), predictedEnd: down(450)))
        XCTAssertFalse(DragToClose.closes(translation: down(60), predictedEnd: down(390)))
    }

    func testItShrinksAndLetsTheScreenBehindShowThrough() {
        for (height, scale, backdrop) in [(0, 1, 1), (200, 0.925, 0.7), (400, 0.85, 0.4), (600, 0.85, 0.4), (-50, 1, 1)] as [(CGFloat, CGFloat, Double)] {
            XCTAssertEqual(DragToClose.scale(down(height)), scale, accuracy: 0.0001, "\(height)")
            XCTAssertEqual(DragToClose.backdrop(down(height)), backdrop, accuracy: 0.0001, "\(height)")
        }
    }

    // MARK: Stage

    private func wait(_ reason: String, within limit: Duration = .seconds(10), file: StaticString = #filePath, line: UInt = #line,
                      until done: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + limit
        while try await !done() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out: \(reason)", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// A red photo, half as high again as it is wide. Yours if it is saved, otherwise a snap from your friend.
    private func photo(in vault: Vault, _ retention: Retention, seconds: Int? = nil, at time: Int64 = 1_000_000) async throws -> UUID {
        let size = CGSize(width: 600, height: 900), id = UUID()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let photo = try PhotoCodec.prepare(UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 1) {
            UIColor.red.setFill()
            $0.fill(CGRect(origin: .zero, size: size))
        })
        let me = me, friend = friend, mine = retention == .saved
        let snap = try Snap(senderID: mine ? me : friend, recipientID: mine ? friend : me, issuedAt: time, digest: photo.digest,
                            key: photo.key, seconds: seconds, retention: retention, openToken: mine ? nil : UUID())
        try await vault.transaction(staging: photo.ciphertext, id: id) { state in
            if state.account == nil {
                state.account = Account(card: Card(id: me, identityKey: Data()), credential: Data(), pending: [])
                state.username = Username(name: "Morgan", at: 2)
                state.contacts[friend] = Contact(card: Card(id: friend, identityKey: Data()), isFriend: true,
                                                 localVerified: true, remoteVerified: true)
            }
            state.recordPhoto(StoredPhoto(snap: snap, assetID: id), outgoing: mine)
            if mine { state.history[id]?.status = .sent }
        }
        return id
    }

    private func session(_ vault: Vault, inChat: Bool = true) async throws -> Session {
        let relay = try Relay(base: URL(string: "https://fixture.invalid")!) { _ in throw Relay.Failure.invalidEndpoint }
        let camera = Camera()
        camera.synthetic = .saved
        let session = Session(vault: vault, relay: relay, camera: camera, wall: { Date(timeIntervalSince1970: 1_000) })
        session.page = .chats
        session.path = inChat ? [.conversation(chat)] : []
        session.active = true // Without a sync.
        session.viewer.tapDelay = .zero
        await session.refresh()
        return session
    }

    private func show(_ session: Session, reduceMotion: Bool = false) throws -> UIView {
        try show(RootView(session: session).environment(session).environment(\._accessibilityReduceMotion, reduceMotion))
    }

    private func show(_ page: some View) throws -> UIView {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene), content = UIHostingController(rootView: page)
        window.rootViewController = content
        window.isHidden = false
        self.window = window
        return content.view
    }

    /// The colors on the screen, one row after another.
    private func pixels(of view: UIView) throws -> (bytes: [UInt8], width: Int) {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: view.bounds.size, format: format).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        return pixels(of: try XCTUnwrap(image.cgImage), size: view.bounds.size)
    }

    private func pixels(of picture: CGImage, size: CGSize) -> (bytes: [UInt8], width: Int) {
        let width = Int(size.width), height = Int(size.height)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let context = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        context?.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
        return (bytes, width)
    }

    /// Where the photo is on the screen. Nil without any of it.
    private func red(in view: UIView) throws -> CGRect? {
        box(in: try pixels(of: view)) { $0 > 200 && $1 < 60 && $2 < 60 }
    }

    /// The bright half of the sun in the synthetic video, which stands still.
    private func sun(in picture: (bytes: [UInt8], width: Int)) -> CGRect? {
        box(in: picture) { $0 > 200 && $1 > 200 && $2 > 200 }
    }

    private func box(in picture: (bytes: [UInt8], width: Int), of color: (UInt8, UInt8, UInt8) -> Bool) -> CGRect? {
        let (bytes, width) = picture
        var found = CGRect.null
        for index in stride(from: 0, to: bytes.count, by: 4) where color(bytes[index], bytes[index + 1], bytes[index + 2]) {
            found = found.union(CGRect(x: index / 4 % width, y: index / 4 / width, width: 1, height: 1))
        }
        return found.isNull ? nil : found
    }

    private func assertEqual(_ found: CGRect?, _ expected: CGRect, within room: CGFloat = 2, _ message: String = "",
                             file: StaticString = #filePath, line: UInt = #line) {
        guard let found else { return XCTFail("Nothing there. \(message)", file: file, line: line) }
        for (value, wanted) in [(found.minX, expected.minX), (found.minY, expected.minY),
                                (found.maxX, expected.maxX), (found.maxY, expected.maxY)] {
            XCTAssertEqual(value, wanted, accuracy: room, "\(found) for \(expected). \(message)", file: file, line: line)
        }
    }

    /// What can be seen of the open photo in its place, or where a finger has it.
    private func place(in view: UIView, at offset: CGSize = .zero) -> CGRect {
        let room = view.bounds.inset(by: view.safeAreaInsets)
        let place = SnapZoom.rect(for: CGSize(width: 600, height: 900), in: room, fill: false)
        let scale = DragToClose.scale(offset), size = CGSize(width: place.width * scale, height: place.height * scale)
        return CGRect(x: place.midX + offset.width - size.width / 2, y: place.midY + offset.height - size.height / 2,
                      width: size.width, height: size.height).intersection(view.bounds)
    }

    /// Something went with a finger that went straight this way. It sets off in the first step past 12 points,
    /// or in the one after it if iOS puts two steps together.
    private func assertFollows(_ offset: CGSize, _ way: CGSize, _ message: String = "",
                               file: StaticString = #filePath, line: UInt = #line) {
        let missed = way.height - offset.height
        XCTAssertTrue((12...12 + way.height / 6).contains(missed), "\(offset) for \(way). \(message)", file: file, line: line)
        XCTAssertEqual(offset.width, way.width * offset.height / way.height, accuracy: 1, message, file: file, line: line)
    }

    /// A finger on the middle of the screen goes this way. It rests there before it leaves, so it has no speed.
    private func drag(_ way: CGSize, in view: UIView, held: () async throws -> Void = {}) async throws {
        let start = CGPoint(x: view.bounds.midX, y: 280)
        try await Touches.drag([(start, CGPoint(x: start.x + way.width, y: start.y + way.height))], in: XCTUnwrap(window)) {
            try await Task.sleep(for: .milliseconds(150))
            try await held()
        }
    }

    private func open(_ id: UUID, in session: Session, _ view: UIView) async throws {
        session.openSnap(id, in: chat)
        try await wait("the photo") { session.viewer.isPresenting }
        try await wait("the photo in its place") { try red(in: view).map { abs($0.height - place(in: view).height) < 2 } ?? false }
    }

    /// With a tap on its thumbnail, so that it can go back there.
    private func lift(_ id: UUID, in session: Session, _ view: UIView) async throws {
        try await wait("the thumbnail") { try session.zoom.spot(of: id) != nil && red(in: view) != nil }
        let row = try XCTUnwrap(session.zoom.spot(of: id)).frame
        try await Touches.tap(CGPoint(x: row.midX, y: row.midY), in: XCTUnwrap(window))
        try await wait("its place") { session.viewer.isPresenting && session.zoom.hasLanded }
        XCTAssertEqual(session.zoom.lifted, id)
    }

    // MARK: Pictures and snaps

    func testAShortDragSpringsBack() async throws {
        let vault = try Vault(namespace: namespace)
        let saved = try await photo(in: vault, .saved), snap = try await photo(in: vault, .replay, at: 1_001_000)
        let session = try await session(vault), view = try show(session)
        for (name, id) in [("from a thumbnail", saved), ("a snap", snap)] {
            if id == saved { try await lift(id, in: session, view) } else { try await open(id, in: session, view) }
            let way = down(100, across: 20)
            try await drag(way, in: view) {
                assertFollows(session.zoom.drag, way, name)
                assertEqual(try red(in: view), place(in: view, at: session.zoom.drag), name)
            }
            try await wait("its place again, \(name)") { try red(in: view).map { abs($0.minY - place(in: view).minY) < 1 } ?? false }
            assertEqual(try red(in: view), place(in: view), name)
            XCTAssertEqual(session.viewer.shownID, id, name)
            // A tap still closes it.
            try await Touches.tap(CGPoint(x: view.bounds.midX, y: 280), in: XCTUnwrap(window))
            XCTAssertFalse(session.showsSnaps, name)
            try await wait("the chat after \(name)") { !session.coversChat }
        }
        session.leave()
    }

    /// SwiftUI doesn't say how far a finger may go in a tap. A drag that has begun must never be one as well:
    /// from Chats it would open, and so spend, the next snap.
    func testADragThatHasBegunIsNoTap() async throws {
        let vault = try Vault(namespace: namespace)
        var snaps: [UUID] = []
        for index in 0..<3 { snaps.append(try await photo(in: vault, .replay, at: 1_000_000 + Int64(index) * 1_000)) }
        for (inChat, first, second) in [(true, snaps[0], snaps[1]), (false, snaps[1], snaps[2])] {
            let place = inChat ? "in the chat" : "from Chats"
            let session = try await session(vault, inChat: inChat), view = try show(session)
            if inChat { try await open(first, in: session, view) } else {
                session.openSnaps(in: chat)
                try await wait("the first snap") { session.viewer.shownID == first && session.viewer.isPresenting }
                try await wait("its picture") { try red(in: view) != nil }
            }
            // Quick as a tap, slow, and back to where the finger came down.
            func steps(_ count: Int, to end: CGFloat) -> [CGFloat] { (0...count).map { end * CGFloat($0) / CGFloat(count) } }
            let quick = [20, 30, 45].map { steps(3, to: $0) }, slow = [20, 30, 45].map { steps(12, to: $0) }
            for heights in quick + slow + [[0, 15, 30, 45, 30, 15, 0]] {
                let name = "\(heights.map { Int($0) }), \(place)"
                var begun = false
                try await Touches.drag(along: heights.map { CGPoint(x: view.bounds.midX, y: 280 + $0) }, in: XCTUnwrap(window)) { _ in
                    begun = begun || session.zoom.isDragged
                }
                try await Task.sleep(for: .milliseconds(500))
                // A quick one ends before that can be seen.
                if heights.count > 4 { XCTAssertTrue(begun, name) }
                XCTAssertEqual(session.viewer.shownID, first, name)
                XCTAssertTrue(session.viewer.isPresenting, name)
                XCTAssertEqual(session.viewer.thread(for: chat).first { $0.id == second }?.isUnopenedSnap, true, name)
                try await wait("its place again, \(name)") { try red(in: view).map { abs($0.minY - self.place(in: view).minY) < 1 } ?? false }
                assertEqual(try red(in: view), self.place(in: view), name)
            }
            // A tap does what it did, also if the finger slips a little.
            try await Touches.drag(along: [0, 4, 8].map { CGPoint(x: view.bounds.midX, y: 280 + $0) }, in: XCTUnwrap(window))
            if inChat { try await wait("the chat") { !session.showsSnaps } } else {
                try await wait("the second snap") { session.viewer.shownID == second && session.viewer.isPresenting }
            }
            session.leave()
            window?.isHidden = true
        }
    }

    /// A thumb goes in an arc, so the drag can begin when the finger is already far from where it came down.
    func testADragThatStartsSidewaysSetsOffFromItsPlace() async throws {
        let vault = try Vault(namespace: namespace), id = try await photo(in: vault, .replay)
        let session = try await session(vault), view = try show(session)
        try await open(id, in: session, view)
        let start = CGPoint(x: view.bounds.midX, y: 280)
        // It begins at twice as far down as sideways: at 82 points, after 78.
        let way = stride(from: 0, through: 40, by: 5).map { down(0, across: $0) }
            + stride(from: 6, through: 78, by: 6).map { down($0, across: 40) } + [82, 92, 102, 112].map { down($0, across: 40) }
        try await Touches.drag(along: way.map { CGPoint(x: start.x + $0.width, y: start.y + $0.height) }, in: XCTUnwrap(window)) { point in
            let height = point.y - start.y
            guard [78, 82, 112].contains(height) else { return }
            try await Task.sleep(for: .milliseconds(100))
            assertEqual(try red(in: view), place(in: view, at: down(max(0, height - 82))), "\(height) points down")
        }
        try await wait("its place again") { session.zoom.drag == .zero }
        XCTAssertEqual(session.viewer.shownID, id)
        session.leave()
    }

    func testAPictureFliesFromTheFingerToItsThumbnail() async throws {
        let vault = try Vault(namespace: namespace), id = try await photo(in: vault, .saved)
        let session = try await session(vault), view = try show(session)
        try await lift(id, in: session, view)
        // It stays at the beginning of its way.
        session.zoom.flight = 60
        let way = down(200, across: -30)
        var held = CGSize.zero
        try await drag(way, in: view) { held = session.zoom.drag }
        assertFollows(held, way)
        try await wait("the way back") { session.zoom.leaving != nil }
        XCTAssertFalse(session.showsSnaps)
        XCTAssertEqual(session.zoom.leaving?.thumbnail, session.zoom.spot(of: id))
        assertEqual(try red(in: view), place(in: view, at: held), "No jump when the finger lifts")
        session.zoom.drop()
        // The next one opens in its place.
        session.zoom.flight = 0.05
        try await lift(id, in: session, view)
        try await wait("its place") { try red(in: view).map { abs($0.height - place(in: view).height) < 2 } ?? false }
        assertEqual(try red(in: view), place(in: view))
        try await drag(way, in: view)
        try await wait("the thumbnail again") { try !session.coversChat && red(in: view).map { abs($0.width - 168) < 3 } ?? false }
        session.leave()
    }

    /// The same receipt and the same replay as after a tap, and nothing of it stays.
    func testADragClosesASnapAsATapDoes() async throws {
        let vault = try Vault(namespace: namespace)
        let tapped = try await photo(in: vault, .replay), dragged = try await photo(in: vault, .replay, at: 1_001_000)
        let session = try await session(vault), view = try show(session)
        try await open(tapped, in: session, view)
        try await Touches.tap(CGPoint(x: view.bounds.midX, y: 280), in: XCTUnwrap(window))
        XCTAssertFalse(session.showsSnaps)
        XCTAssertNil(session.zoom.leaving)
        XCTAssertEqual(session.viewer.replayIDs, [tapped])
        try await open(dragged, in: session, view)
        session.zoom.flight = 60
        var held = CGSize.zero
        try await drag(down(160), in: view) { held = session.zoom.drag }
        try await wait("Chat") { !session.showsSnaps }
        XCTAssertEqual(session.viewer.replayIDs, [tapped, dragged])
        // It shrinks and fades where it was let go.
        let copy = try XCTUnwrap(session.zoom.leaving)
        XCTAssertNil(copy.thumbnail)
        assertFollows(copy.drag, down(160))
        XCTAssertEqual(copy.drag, held)
        try await vault.waitForOpenReceipt(tapped)
        try await vault.waitForOpenReceipt(dragged)
        // Nothing of it stays when the app is left.
        session.setActive(false)
        XCTAssertNil(session.zoom.leaving)
        try await wait("a screen without it", within: .seconds(1)) { try red(in: view) == nil }
        session.leave()
    }

    func testAFadingSnapIsGoneAMomentLater() async throws {
        let vault = try Vault(namespace: namespace)
        for inChat in [true, false] {
            let id = try await photo(in: vault, .replay), session = try await session(vault, inChat: inChat), view = try show(session)
            if inChat { try await open(id, in: session, view) } else {
                session.openSnaps(in: chat)
                try await wait("the snap") { session.viewer.isPresenting }
                try await wait("the photo") { try red(in: view) != nil }
            }
            try await drag(down(160), in: view)
            try await wait("the snap on its way") { session.zoom.leaving != nil }
            XCTAssertFalse(session.showsSnaps)
            try await wait("the end") { session.zoom.leaving == nil }
            XCTAssertFalse(session.coversChat)
            try await wait("a screen without it", within: .seconds(1)) { try red(in: view) == nil }
            XCTAssertNil(session.alert)
            session.leave()
            window?.isHidden = true
        }
    }

    func testTheTimeOfASnapRunsUnderTheFinger() async throws {
        let vault = try Vault(namespace: namespace), id = try await photo(in: vault, .replay, seconds: 1)
        let session = try await session(vault), view = try show(session)
        session.openSnap(id, in: chat)
        try await wait("the snap") { session.viewer.isPresenting }
        try await drag(down(60), in: view) {
            XCTAssertTrue(session.viewer.isPresenting)
            try await wait("the end of its time") { !session.viewer.isPresenting }
            // While the finger is still down. iOS 18 draws that with one of the next frames.
            try await wait("a screen without it", within: .seconds(1)) { try red(in: view) == nil }
            XCTAssertNil(session.zoom.leaving)
        }
        XCTAssertEqual(session.zoom.drag, .zero)
        XCTAssertFalse(session.coversChat)
        session.leave()
    }

    /// The finger dragged the one before. What takes its place must not go with it.
    func testTheNextSnapIsNotDraggedAlong() async throws {
        let vault = try Vault(namespace: namespace)
        let first = try await photo(in: vault, .replay, seconds: 1), second = try await photo(in: vault, .replay, at: 1_001_000)
        let session = try await session(vault, inChat: false), view = try show(session)
        session.openSnaps(in: chat)
        try await wait("the first snap") { session.viewer.shownID == first }
        try await drag(down(200), in: view) {
            try await wait("the second snap") { session.viewer.shownID == second }
            try await wait("its picture") { try red(in: view) != nil }
            assertEqual(try red(in: view), place(in: view))
        }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(session.viewer.shownID, second)
        assertEqual(try red(in: view), place(in: view))
        // Another finger closes it, and with it the sequence.
        try await drag(down(200), in: view)
        try await wait("Chats") { !session.showsSnaps }
        session.leave()
    }

    func testAQuickFlickClosesBeforeTheDistance() async throws {
        let vault = try Vault(namespace: namespace), id = try await photo(in: vault, .replay)
        let session = try await session(vault), view = try show(session)
        try await open(id, in: session, view)
        let start = CGPoint(x: view.bounds.midX, y: 280)
        try await Touches.drag([(start, CGPoint(x: start.x, y: start.y + 100))], steps: 2, in: XCTUnwrap(window))
        try await wait("the chat") { !session.showsSnaps }
        session.leave()
    }

    func testOtherDragsDoNothing() async throws {
        let vault = try Vault(namespace: namespace), id = try await photo(in: vault, .replay)
        let session = try await session(vault), view = try show(session)
        try await open(id, in: session, view)
        for way in [down(0, across: 150), down(-200), down(100, across: 110)] {
            try await drag(way, in: view) { assertEqual(try red(in: view), place(in: view), "\(way)") }
            XCTAssertEqual(session.viewer.shownID, id, "\(way)")
        }
        session.leave()
    }

    func testWithReduceMotionNothingFollowsTheFinger() async throws {
        let vault = try Vault(namespace: namespace)
        let saved = try await photo(in: vault, .saved), snap = try await photo(in: vault, .replay, at: 1_001_000)
        let session = try await session(vault), view = try show(session, reduceMotion: true)
        for (name, id) in [("from a thumbnail", saved), ("a snap", snap)] {
            if id == saved { try await lift(id, in: session, view) } else { try await open(id, in: session, view) }
            session.zoom.flight = 60
            try await drag(down(160), in: view) {
                XCTAssertEqual(session.zoom.drag, .zero, name)
                assertEqual(try red(in: view), place(in: view), name)
            }
            try await wait("the end, \(name)") { !session.showsSnaps }
            // It fades in its place.
            XCTAssertEqual(session.zoom.leaving?.drag, .zero, name)
            session.zoom.drop()
        }
        session.leave()
    }

    func testAVideoFollowsTheFingerAndFades() async throws {
        let session = try await SyntheticScenario.savedVideo.session(namespace: namespace)
        session.active = true
        await session.refresh()
        let view = try show(session), peer = try XCTUnwrap(session.inbox.friends.first).id
        let id = try XCTUnwrap(session.thread(for: peer).first { $0.showsFrame }).id
        try await wait("the thumbnail") { session.zoom.spot(of: id) != nil }
        _ = try pixels(of: view)
        let row = session.zoom.spot(of: id)
        // Not from its thumbnail, as a snap.
        session.openSnap(id, in: .direct(peer))
        try await wait("the video") { session.viewer.isPresenting && !session.viewer.isWaitingForFrame }
        session.zoom.flight = 60
        /// Below the buttons, which are bright as well.
        func sunOnScreen() throws -> CGRect? {
            let (bytes, width) = try pixels(of: view), top = 200
            return sun(in: (Array(bytes[(top * width * 4)...]), width))?.offsetBy(dx: 0, dy: CGFloat(top))
        }
        let rest = try XCTUnwrap(sunOnScreen()), middle = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        var moved = CGRect.null
        try await drag(down(160), in: view) {
            let offset = session.zoom.drag, scale = DragToClose.scale(offset)
            assertFollows(offset, down(160))
            moved = rest.applying(CGAffineTransform(translationX: middle.x + offset.width, y: middle.y + offset.height)
                .scaledBy(x: scale, y: scale).translatedBy(x: -middle.x, y: -middle.y))
            XCTAssertGreaterThan(moved.minY - rest.minY, 100)
            assertEqual(try sunOnScreen(), moved, within: 3, "Under the finger")
        }
        try await wait("the chat") { !session.showsSnaps }
        let copy = try XCTUnwrap(session.zoom.leaving)
        XCTAssertTrue(copy.isVideo)
        XCTAssertNil(copy.thumbnail)
        XCTAssertEqual(CGFloat(copy.image.width) / CGFloat(copy.image.height), view.bounds.width / view.bounds.height, accuracy: 0.01)
        // The frame that was playing, not an empty one.
        assertEqual(sun(in: pixels(of: copy.image, size: view.bounds.size)), rest, within: 3, "In the copy")
        assertEqual(try sunOnScreen(), moved, within: 3, "No jump when the finger lifts")
        _ = try pixels(of: view)
        XCTAssertEqual(session.zoom.spot(of: id), row, "The chat stays where it is")
        session.leave()
    }

    // MARK: Stories

    /// As in Settings. The system's zoom has to know it too, not only SwiftUI: on iOS 18 it follows no finger then.
    private func setReduceMotion(_ isOn: Bool) throws {
        hadReduceMotion = hadReduceMotion ?? UIAccessibility.isReduceMotionEnabled
        guard UIAccessibility.isReduceMotionEnabled != isOn else { return }
        let set = try XCTUnwrap(dlsym(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW), "_AXSSetReduceMotionEnabled"))
        unsafeBitCast(set, to: (@convention(c) (Int32) -> Void).self)(isOn ? 1 : 0)
        XCTAssertEqual(UIAccessibility.isReduceMotionEnabled, isOn)
    }

    /// Three stories of a friend, opened from the tile. The first was seen before.
    private func openedStory(reduceMotion: Bool = false) async throws -> (session: Session, view: UIView) {
        try setReduceMotion(reduceMotion)
        let session = try await SyntheticScenario.stories.session(namespace: namespace)
        session.active = true
        await session.refresh()
        session.page = .stories
        session.stories.photoTime = .seconds(60)
        let view = try show(StoriesView().environment(session))
        try await Task.sleep(for: .milliseconds(300))
        try await openStory(in: session)
        return (session, view)
    }

    private func openStory(in session: Session) async throws {
        session.openStory(of: try XCTUnwrap(session.shelf.friends.first).author, from: .stories)
        try await wait("the story") { session.stories.isOnScreen && session.stories.visible }
        // The zoom takes no finger until it has ended.
        try await Task.sleep(for: .milliseconds(900))
    }

    /// The system follows a finger only at the pace of one.
    private func dragStory(_ way: CGSize, from start: CGPoint? = nil, in view: UIView, held: () async throws -> Void = {}) async throws {
        let start = start ?? CGPoint(x: view.bounds.midX, y: 250)
        try await Touches.drag([(start, CGPoint(x: start.x + way.width, y: start.y + way.height))], steps: 40, in: XCTUnwrap(window), held: held)
    }

    /// Every change of whether the story is open.
    @MainActor private final class Changes {
        private(set) var values: [Bool] = []
        init(_ player: StoryPlayer) { follow(player) }
        private func follow(_ player: StoryPlayer) {
            withObservationTracking { _ = player.isOpen } onChange: { [weak self] in
                Task { @MainActor in
                    self?.values.append(player.isOpen)
                    self?.follow(player)
                }
            }
        }
    }

    private func assertClosedOnce(_ session: Session, _ changes: Changes, _ name: String, line: UInt = #line) async throws {
        try await wait("the page after \(name)", line: line) { !session.stories.isOnScreen && session.stories.reel == nil }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(changes.values, [false], name, line: line)
    }

    func testAStoryIsDraggedAwayAndClosesOnce() async throws {
        let (session, view) = try await openedStory(), player = session.stories
        // A short drag springs back, and the story goes on.
        let shown = player.item?.id
        try await dragStory(down(60), in: view) { try await Task.sleep(for: .milliseconds(200)) }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(player.isOpen)
        XCTAssertTrue(player.isOnScreen)
        XCTAssertFalse(player.isPaused)
        XCTAssertEqual(player.item?.id, shown)

        var changes = Changes(player)
        try await dragStory(down(350), in: view)
        try await assertClosedOnce(session, changes, "a drag")
        // It ends by itself under the finger.
        try await openStory(in: session)
        changes = Changes(player)
        try await dragStory(down(200), in: view) {
            player.close()
            try await Task.sleep(for: .milliseconds(200))
        }
        try await assertClosedOnce(session, changes, "its end during a drag")
        // And with the X.
        try await openStory(in: session)
        changes = Changes(player)
        try await Touches.tap(CGPoint(x: view.bounds.maxX - 42, y: view.safeAreaInsets.top + 47), in: XCTUnwrap(window))
        try await assertClosedOnce(session, changes, "the X")
        session.leave()
    }

    /// With and without movement.
    func testTapsAndTheHoldOfAStoryStay() async throws {
        for reduceMotion in [false, true] {
            let (session, view) = try await openedStory(reduceMotion: reduceMotion), player = session.stories, first = player.index
            try await Touches.tap(CGPoint(x: view.bounds.maxX - 80, y: 400), in: XCTUnwrap(window))
            try await wait("the next story") { player.index == first + 1 }
            try await Touches.tap(CGPoint(x: 40, y: 400), in: XCTUnwrap(window))
            try await wait("the one before") { player.index == first && player.visible }
            // A finger that rests, then leaves.
            let place = CGPoint(x: view.bounds.midX, y: 400)
            try await Touches.drag([(place, place)], steps: 30, in: XCTUnwrap(window)) { XCTAssertTrue(player.isPaused) }
            try await wait("the story going on") { !player.isPaused }
            XCTAssertEqual(player.index, first)
            // One that goes down and comes back.
            for heights in [[0, 6, 13, 20], [0, 15, 30, 45, 30, 15, 0]] as [[CGFloat]] {
                try await Touches.drag(along: heights.map { CGPoint(x: view.bounds.maxX - 80, y: 400 + $0) }, in: XCTUnwrap(window))
                try await Task.sleep(for: .milliseconds(600))
                XCTAssertEqual(player.index, first, "\(heights), reduced motion \(reduceMotion)")
                XCTAssertTrue(player.isOpen)
            }
            session.leave()
            window?.isHidden = true
        }
    }

    private func firstResponder(in view: UIView) -> (UIView & UITextInput)? {
        if view.isFirstResponder { return view as? UIView & UITextInput }
        return view.subviews.lazy.compactMap { self.firstResponder(in: $0) }.first
    }

    /// The drag is for the picture. With movement the system draws that line, without it Mirage has to.
    func testTheButtonsAndTheFieldOfAStoryKeepTheirTouches() async throws {
        var cursors: [Bool: Int] = [:]
        for reduceMotion in [false, true] {
            let (session, view) = try await openedStory(reduceMotion: reduceMotion), player = session.stories
            let window = try XCTUnwrap(window), name = "reduced motion \(reduceMotion)"
            func press(_ place: CGPoint, slip: CGSize) async throws {
                try await Touches.drag(along: [0, 0.5, 1].map { CGPoint(x: place.x + slip.width * $0, y: place.y + slip.height * $0) }, in: window)
            }
            let bottom = view.bounds.maxY - view.safeAreaInsets.bottom - 36
            let heart = CGPoint(x: view.bounds.maxX - 42, y: bottom)
            // The system's zoom takes a press that slips downward, wherever it is.
            let slips = [.zero, down(0, across: -15)] + (reduceMotion ? [down(15)] : [])
            for slip in slips {
                let before = player.item?.hearted
                try await press(heart, slip: slip)
                try await wait("the heart, slip \(slip), \(name)") { player.item?.hearted == !(before ?? true) }
            }

            // The field: the cursor goes with the finger, and the story stays.
            try await Touches.tap(CGPoint(x: 120, y: bottom), in: window)
            try await wait("the field, \(name)") { firstResponder(in: window) != nil }
            let field = try XCTUnwrap(firstResponder(in: window))
            let text = "The water looks perfect"
            field.insertText(text)
            // With a finger that goes at once, iOS 18 now and then leaves the cursor where it is, in any text field.
            // A drag of Mirage's that takes the finger would do so every time.
            for _ in 0..<5 where cursors[reduceMotion] ?? text.count == text.count {
                try await Task.sleep(for: .milliseconds(600))
                let end = try XCTUnwrap(field.selectedTextRange?.start), caret = field.convert(field.caretRect(for: end), to: window)
                try await Touches.drag([(CGPoint(x: caret.midX, y: caret.midY), CGPoint(x: caret.midX - 80, y: caret.midY))], steps: 30, in: window) {
                    try await Task.sleep(for: .milliseconds(200))
                }
                try await Task.sleep(for: .milliseconds(300))
                let range = try XCTUnwrap(field.selectedTextRange)
                cursors[reduceMotion] = field.offset(from: field.beginningOfDocument, to: range.start)
            }
            XCTAssertLessThan(cursors[reduceMotion] ?? .max, text.count, name)
            XCTAssertTrue(field.isFirstResponder, name)
            XCTAssertTrue(player.isOpen, name)
            _ = field.resignFirstResponder()
            try await Task.sleep(for: .milliseconds(600))

            for slip in slips {
                if !player.isOpen { try await openStory(in: session) }
                try await press(CGPoint(x: view.bounds.maxX - 42, y: view.safeAreaInsets.top + 47), slip: slip)
                try await wait("the page, slip \(slip), \(name)") { !player.isOpen && !player.isOnScreen }
            }
            session.leave()
            window.isHidden = true
        }
        XCTAssertEqual(cursors[true], cursors[false], "Where the cursor went")
    }

    func testWithReduceMotionAStoryDoesNotMoveAndCloses() async throws {
        let (session, view) = try await openedStory(reduceMotion: true), player = session.stories
        let window = try XCTUnwrap(window), changes = Changes(player)
        /// The page behind is light, and the story reaches every edge of the screen.
        func edges() throws -> [[UInt8]] {
            let (bytes, width) = try pixels(of: window)
            return [(3, 300), (width - 4, 300), (width / 2, 3)].map { x, y in Array(bytes[(y * width + x) * 4..<(y * width + x) * 4 + 3]) }
        }
        let before = try edges()
        try await dragStory(down(60), in: view) { XCTAssertEqual(try edges(), before) }
        XCTAssertTrue(player.isOpen)
        try await dragStory(down(200), in: view) {
            XCTAssertEqual(try edges(), before)
            XCTAssertTrue(player.isOpen)
        }
        try await assertClosedOnce(session, changes, "a drag")
        // What says whose story it is lies over the picture, and is part of it for a finger.
        let top = view.safeAreaInsets.top
        for (part, start) in [("name", CGPoint(x: 100, y: top + 40)), ("initials", CGPoint(x: 34, y: top + 47)),
                              ("progress", CGPoint(x: view.bounds.midX / 2, y: top + 9))] {
            try await openStory(in: session)
            let changes = Changes(player)
            try await dragStory(down(200), from: start, in: view)
            try await assertClosedOnce(session, changes, "a drag from the \(part)")
        }
        session.leave()
    }
}

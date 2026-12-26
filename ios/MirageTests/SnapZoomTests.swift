import SwiftUI
import XCTest
@testable import Mirage

/// A picture that grows out of its thumbnail in a chat, and goes back into it.
@MainActor
final class SnapZoomTests: XCTestCase {
    private let namespace = UUID()
    private let me = UUID(), friend = UUID()
    private var wall = Date(timeIntervalSince1970: 1_000)
    private var window: UIWindow?
    private var cover: PrivacyCover?
    private var chat: ConversationID { .direct(friend) }
    private let shape = Corners(topLeading: 20, bottomLeading: 6, bottomTrailing: 20, topTrailing: 20)
    /// A list between a bar and a message field.
    private let list = CGRect(x: 0, y: 120, width: 402, height: 640)
    private var first: SnapZoom.Spot { spot(300) }
    private var second: SnapZoom.Spot { spot(240) }

    private func spot(_ top: CGFloat) -> SnapZoom.Spot {
        SnapZoom.Spot(frame: CGRect(x: 16, y: top, width: 168, height: 218), list: list)
    }

    override func tearDown() async throws {
        cover?.reveal()
        cover = nil
        window?.isHidden = true
        window = nil
        DeviceKey(account: namespace.uuidString).rollbackCreation()
        try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: namespace.uuidString))
    }

    private func wait(_ reason: String, within limit: Duration = .seconds(10), file: StaticString = #filePath, line: UInt = #line,
                      until done: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + limit
        while try !done() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out: \(reason)", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: Stage

    /// A red photo, half as high again as it is wide. Yours if it is saved, otherwise a snap from your friend.
    private func photo(in vault: Vault, _ retention: Retention = .saved, at time: Int64 = 1_000_000) async throws -> UUID {
        let size = CGSize(width: 600, height: 900), id = UUID()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let photo = try PhotoCodec.prepare(UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 1) {
            UIColor.red.setFill()
            $0.fill(CGRect(origin: .zero, size: size))
        })
        let me = me, friend = friend, mine = retention == .saved
        let snap = try Snap(senderID: mine ? me : friend, recipientID: mine ? friend : me, issuedAt: time, digest: photo.digest,
                            key: photo.key, seconds: nil, retention: retention)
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

    private func session(_ vault: Vault) async throws -> Session {
        let relay = try Relay(base: URL(string: "https://fixture.invalid")!) { _ in throw Relay.Failure.invalidEndpoint }
        let camera = Camera()
        camera.synthetic = .saved
        let session = Session(vault: vault, relay: relay, camera: camera, wall: { self.wall })
        session.page = .chats
        session.path = [.conversation(chat)]
        session.active = true // Without a sync.
        session.viewer.tapDelay = .zero
        await session.refresh()
        return session
    }

    /// As the row does it.
    private func open(_ id: UUID, in session: Session, line: UInt = #line) async throws {
        session.zoom.place(id, at: first)
        session.zoom.lift(id, from: first, shape: shape)
        session.openSnap(id, in: chat)
        try await wait("the photo", line: line) { session.viewer.isPresenting }
        XCTAssertEqual(session.zoom.lifted, id, line: line)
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

    private func pixels(of view: UIView, in area: CGRect) throws -> [UInt8] {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: area.size, format: format).image { _ in
            view.drawHierarchy(in: view.bounds.offsetBy(dx: -area.minX, dy: -area.minY), afterScreenUpdates: true)
        }
        let picture = try XCTUnwrap(image.cgImage), width = picture.width, height = picture.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let context = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        context?.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
        return bytes
    }

    /// Where the photo is on the screen. Nil without any of it.
    private func red(in view: UIView) throws -> CGRect? {
        let area = CGRect(x: 0, y: 0, width: view.bounds.width.rounded(), height: view.bounds.height.rounded())
        let bytes = try pixels(of: view, in: area), width = Int(area.width)
        var found: (left: Int, top: Int, right: Int, bottom: Int)?
        for index in stride(from: 0, to: bytes.count, by: 4) where bytes[index] > 200 && bytes[index + 1] < 60 && bytes[index + 2] < 60 {
            let x = index / 4 % width, y = index / 4 / width
            found = found.map { (min($0.left, x), $0.top, max($0.right, x), y) } ?? (x, y, x, y)
        }
        return found.map { CGRect(x: $0.left, y: $0.top, width: $0.right - $0.left + 1, height: $0.bottom - $0.top + 1) }
    }

    private func assertEqual(_ found: CGRect?, _ expected: CGRect, within room: CGFloat = 0.001, _ message: String = "",
                             file: StaticString = #filePath, line: UInt = #line) {
        guard let found else { return XCTFail("Nothing there. \(message)", file: file, line: line) }
        for (value, wanted) in [(found.minX, expected.minX), (found.minY, expected.minY),
                                (found.maxX, expected.maxX), (found.maxY, expected.maxY)] {
            XCTAssertEqual(value, wanted, accuracy: room, "\(found) for \(expected). \(message)", file: file, line: line)
        }
    }

    // MARK: Geometry

    func testAPictureIsFittedOrFillsItsPlace() {
        let screen = CGRect(x: 0, y: 60, width: 400, height: 700)
        assertEqual(SnapZoom.rect(for: CGSize(width: 600, height: 900), in: screen, fill: false),
                    CGRect(x: 0, y: 110, width: 400, height: 600))
        assertEqual(SnapZoom.rect(for: CGSize(width: 300, height: 900), in: screen, fill: false),
                    CGRect(x: 83.333, y: 60, width: 233.333, height: 700))
        assertEqual(SnapZoom.rect(for: CGSize(width: 900, height: 600), in: screen, fill: true),
                    CGRect(x: -325, y: 60, width: 1050, height: 700))
        let thumbnail = CGRect(x: 16, y: 300, width: 168, height: 218)
        assertEqual(SnapZoom.rect(for: CGSize(width: 600, height: 900), in: thumbnail, fill: true),
                    CGRect(x: 16, y: 283, width: 168, height: 252))
        XCTAssertEqual(SnapZoom.rect(for: .zero, in: screen, fill: true), .zero, "Nothing to divide by")
    }

    func testAPictureGoesFromItsThumbnailToItsPlace() {
        let thumbnail = CGRect(x: 16, y: 300, width: 168, height: 218), place = CGRect(x: 0, y: 110, width: 400, height: 600)
        assertEqual(SnapZoom.frame(from: thumbnail, to: place, progress: 0), thumbnail)
        assertEqual(SnapZoom.frame(from: thumbnail, to: place, progress: 0.5), CGRect(x: 8, y: 205, width: 284, height: 409))
        assertEqual(SnapZoom.frame(from: thumbnail, to: place, progress: 1), place)
    }

    /// A player draws nothing outside its surface, so that has to be as large as the whole picture. A portrait
    /// video hangs over the screen at the sides, and its thumbnail shows what is there.
    func testAPictureFillsItsThumbnailAndThenItsPlace() async throws {
        let upright = CGSize(width: 1080, height: 1920), wide = CGSize(width: 1920, height: 1080)
        for (picture, isVideo) in [(upright, true), (wide, true), (upright, false), (wide, false)] {
            for progress in [0.0, 0.5, 1] {
                let view = try show(Color(red: 1, green: 0, blue: 0).modifier(
                    Zoomed(progress: progress, thumbnail: first, shape: shape, picture: picture, isVideo: isVideo)).ignoresSafeArea())
                let screen = view.bounds
                let place = isVideo && picture == upright ? screen : SnapZoom.rect(for: picture, in: screen, fill: false)
                assertEqual(try red(in: view), SnapZoom.frame(from: first.frame, to: place, progress: progress), within: 1.5,
                            "\(picture), video \(isVideo), at \(progress)")
                window?.isHidden = true
            }
        }
    }

    /// The bar hides its upper half, or the message field its lower one.
    func testAHalfHiddenPictureIsUncoveredOnItsWay() async throws {
        for (name, top) in [("the bar", list.minY - 109), ("the message field", list.maxY - 109)] {
            let half = spot(top), seen = half.frame.intersection(list)
            XCTAssertEqual(seen.height, 109, name)
            for (picture, isVideo) in [(CGSize(width: 600, height: 900), false), (CGSize(width: 1080, height: 1920), true)] {
                for progress in [0.0, 0.5, 1] {
                    let view = try show(Color(red: 1, green: 0, blue: 0).modifier(
                        Zoomed(progress: progress, thumbnail: half, shape: shape, picture: picture, isVideo: isVideo)).ignoresSafeArea())
                    let place = isVideo ? view.bounds : SnapZoom.rect(for: picture, in: view.bounds, fill: false)
                    assertEqual(try red(in: view), SnapZoom.frame(from: seen, to: place, progress: progress), within: 1.5,
                                "Behind \(name), video \(isVideo), at \(progress)")
                    window?.isHidden = true
                }
            }
        }
    }

    // MARK: Out and back

    func testAnOpeningThatFailsBringsTheThumbnailBack() async throws {
        let vault = try Vault(namespace: namespace), id = try await photo(in: vault), session = try await session(vault)
        let folder = URL.applicationSupportDirectory.appending(path: namespace.uuidString)
        let files = try XCTUnwrap(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }
        try Data([1]).write(to: XCTUnwrap(files.first { $0.lastPathComponent.contains(id.uuidString) }))
        session.zoom.place(id, at: first)
        session.zoom.lift(id, from: first, shape: shape)
        XCTAssertEqual(session.zoom.lifted, id)
        session.openSnap(id, in: chat)
        try await wait("the alert") { session.alert != nil }
        XCTAssertNil(session.zoom.lifted)
        XCTAssertNil(session.zoom.leaving)
        // It is gone from the chat before anything opens.
        let gone = UUID()
        session.zoom.lift(gone, from: first, shape: shape)
        session.openSnap(gone, in: chat)
        try await wait("the thumbnail") { session.zoom.lifted == nil }
    }

    func testClosingSendsThePictureToWhereItsRowIsNow() async throws {
        let vault = try Vault(namespace: namespace), id = try await photo(in: vault), session = try await session(vault)
        for (name, close) in [("a tap", { session.viewer.tap() }), ("the X", { session.closeSnap() })] as [(String, () -> Void)] {
            try await open(id, in: session)
            let image = try XCTUnwrap(session.viewer.image)
            session.zoom.place(id, at: second)
            close()
            XCTAssertFalse(session.showsSnaps, "The viewer closes in the same call. \(name)")
            let copy = try XCTUnwrap(session.zoom.leaving, name)
            XCTAssertEqual(copy.id, id)
            XCTAssertTrue(copy.image === image)
            XCTAssertFalse(copy.isVideo)
            XCTAssertEqual(copy.shape, shape)
            XCTAssertEqual(copy.thumbnail, second, name)
            XCTAssertEqual(session.zoom.lifted, id, "Its thumbnail stays empty until then")
            session.zoom.place(id, at: first)
            XCTAssertEqual(session.zoom.leaving?.thumbnail, first, "The chat can move meanwhile")
            try await wait("the thumbnail after \(name)") { session.zoom.leaving == nil }
            XCTAssertNil(session.zoom.lifted)
        }
    }

    func testAPictureWithoutItsRowOnTheScreenIsGoneAtOnce() async throws {
        let vault = try Vault(namespace: namespace), id = try await photo(in: vault), session = try await session(vault)
        session.zoom.flight = 60
        try await open(id, in: session)
        session.zoom.place(id, at: nil)
        session.closeSnap()
        XCTAssertFalse(session.showsSnaps)
        XCTAssertNil(session.zoom.leaving)
        XCTAssertNil(session.zoom.lifted)
        // Or it leaves the screen a moment later.
        try await open(id, in: session)
        session.closeSnap()
        XCTAssertNotNil(session.zoom.leaving)
        session.zoom.place(id, at: nil)
        XCTAssertNil(session.zoom.leaving)
        XCTAssertNil(session.zoom.lifted)
    }

    func testOnlySomeoneWhoClosesItSendsItBack() async throws {
        let vault = try Vault(namespace: namespace), id = try await photo(in: vault), session = try await session(vault)
        try await open(id, in: session)
        let image = try XCTUnwrap(session.viewer.image), zoom = SnapZoom()
        for (ending, returns) in [(.finished, true), (.closed, true), (.failed, false), (.interrupted, false),
                                  (.removed, false)] as [(Viewer.Ending, Bool)] {
            zoom.place(id, at: first)
            zoom.lift(id, from: first, shape: shape)
            zoom.closed(by: ending, image: image)
            XCTAssertEqual(zoom.leaving != nil, returns, "\(ending)")
            XCTAssertEqual(zoom.lifted != nil, returns, "\(ending)")
            zoom.drop()
            XCTAssertNil(zoom.leaving)
            XCTAssertNil(zoom.lifted)
            zoom.lift(id, from: first, shape: shape)
            zoom.closed(by: ending, image: nil)
            XCTAssertNil(zoom.leaving, "Without the right to show it. \(ending)")
            XCTAssertNil(zoom.lifted)
        }
        zoom.closed(by: .closed, image: image)
        XCTAssertNil(zoom.leaving, "It had no thumbnail")
    }

    func testWhateverTakesThePictureAwayTakesItAtOnce() async throws {
        // The app around the tests covers its windows as well, and would take the taps of the tests that follow.
        defer { NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil) }
        let vault = try Vault(namespace: namespace)
        let ways: [(String, (Session, UUID) async throws -> Void)] = [
            ("the viewer left the chat", { session, _ in session.viewer.leaveConversation() }),
            ("another screen", { session, _ in session.path = [] }),
            ("inactive", { session, _ in session.setActive(false) }),
            ("locking", { session, _ in session.leave() }),
            ("resigning", { _, _ in NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil) }),
            ("deletion", { session, id in try await session.deleteItem(id) }),
            ("expiry", { [self] session, _ in
                wall += 86_400
                try await session.viewer.sweep()
            }),
            ("the X after its time", { [self] session, _ in
                wall += 86_400
                session.closeSnap()
            })
        ]
        for (name, act) in ways {
            for returning in [false, true] where !returning || !name.hasPrefix("the X") {
                wall = Date(timeIntervalSince1970: 1_000)
                let id = try await photo(in: vault), session = try await session(vault)
                session.zoom.flight = 60
                try await open(id, in: session)
                if returning {
                    session.closeSnap()
                    XCTAssertNotNil(session.zoom.leaving, name)
                }
                try await act(session, id)
                XCTAssertFalse(session.viewer.isPresenting, name)
                XCTAssertNil(session.zoom.leaving, "\(name), \(returning ? "on its way back" : "open")")
                XCTAssertNil(session.zoom.lifted, "\(name), \(returning ? "on its way back" : "open")")
                session.leave()
            }
        }
    }

    func testAnotherThumbnailDoesNotWaitForTheLast() async throws {
        let vault = try Vault(namespace: namespace)
        let id = try await photo(in: vault), next = try await photo(in: vault), session = try await session(vault)
        session.zoom.flight = 0.05
        try await open(id, in: session)
        session.closeSnap()
        XCTAssertNotNil(session.zoom.leaving)
        try await open(next, in: session)
        XCTAssertNil(session.zoom.leaving)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(session.zoom.lifted, next, "The end of the first one's way doesn't touch it")
    }

    func testWhateverOpensNextTakesTheReturningPictureAway() async throws {
        let vault = try Vault(namespace: namespace), id = try await photo(in: vault)
        let other = try await photo(in: vault, .replay), again = try await photo(in: vault, .replay), session = try await session(vault)
        session.zoom.flight = 60
        session.openSnap(again, in: chat)
        try await wait("the snap") { session.viewer.isPresenting }
        session.closeSnap()
        let ways: [(String, UUID, () -> Void)] = [
            ("a snap without a thumbnail", other, { [chat] in session.openSnap(other, in: chat) }),
            ("a replay", again, { session.replay(again, video: false) })
        ]
        for (name, next, act) in ways {
            try await open(id, in: session)
            session.closeSnap()
            XCTAssertNotNil(session.zoom.leaving, name)
            act()
            XCTAssertNil(session.zoom.leaving, name)
            XCTAssertNil(session.zoom.lifted, name)
            try await wait(name) { session.viewer.isPresenting }
            XCTAssertEqual(session.viewer.shownID, next, name)
            XCTAssertNil(session.zoom.leaving, name)
            session.closeSnap()
            XCTAssertNil(session.zoom.leaving, "It had no thumbnail. \(name)")
        }
        XCTAssertNil(session.alert)
    }

    // MARK: On the screen

    /// A chat with a photo, and below that a snap that can be opened once.
    private func chatWithSnap(in vault: Vault) async throws -> (session: Session, view: UIView) {
        let session = try await session(vault), view = try show(session)
        // Both ways stay at their beginning.
        session.zoom.growth = 60
        session.zoom.flight = 60
        session.viewer.tapDelay = .seconds(60)
        return (session, view)
    }

    private func camera(in view: UIView) -> CGPoint {
        CGPoint(x: 39, y: view.bounds.maxY - view.safeAreaInsets.bottom - 31)
    }

    /// The row between a thumbnail and the message field.
    private func snapRow(below thumbnail: CGRect, in view: UIView) throws -> CGPoint {
        let area = CGRect(x: 0, y: thumbnail.maxY.rounded(.up) + 2, width: 200, height: camera(in: view).y - 26 - thumbnail.maxY.rounded(.up))
        let bytes = try pixels(of: view, in: area)
        let drawn = stride(from: 0, to: bytes.count, by: 4).filter { index in (0..<3).contains { abs(Int(bytes[index + $0]) - Int(bytes[$0])) > 60 } }
        let lines = drawn.map { $0 / 4 / 200 }
        let first = try XCTUnwrap(lines.min()), last = try XCTUnwrap(lines.max())
        return CGPoint(x: 60, y: area.minY + CGFloat(first + last) / 2)
    }

    /// Texts above and below a photo, so that it can be moved behind either edge of the list.
    private func addTexts(around id: UUID, in vault: Vault) async throws {
        try await vault.transaction { [friend] state in
            for index in -14...11 where index != 0 {
                let text = UUID()
                state.record(.text("Trail marker \(index)"), id: text, peer: friend, issuedAt: 1_000_000 + Int64(index), outgoing: true,
                             policy: .initial)
                state.history[text]?.status = .sent
            }
        }
    }

    /// Scrolls until the middle of the photo is at this height.
    private func scroll(_ id: UUID, to height: CGFloat, in view: UIView, _ session: Session) async throws {
        func list(in view: UIView) -> UIScrollView? {
            if let found = view as? UIScrollView, !(view is UITextView) { return found }
            return view.subviews.lazy.compactMap { list(in: $0) }.first
        }
        let list = try XCTUnwrap(list(in: view))
        var last: CGRect?
        try await wait("the photo at \(height)") {
            guard let row = session.zoom.spot(of: id)?.frame, row != last else { return false }
            last = row
            list.contentOffset.y += row.midY - height
            return abs(row.midY - height) < 0.5
        }
    }

    /// Where two pictures of the whole screen differ in this area, except in this place.
    private func changes(from before: [UInt8], to after: [UInt8], in area: CGRect, except place: CGRect) -> CGRect {
        let width = Int(area.width.rounded())
        var changed = CGRect.null
        for index in stride(from: 0, to: before.count, by: 4) {
            let point = CGPoint(x: index / 4 % width, y: index / 4 / width)
            if area.contains(point), !place.contains(point), (0..<3).contains(where: { abs(Int(before[index + $0]) - Int(after[index + $0])) > 12 }) {
                changed = changed.union(CGRect(origin: point, size: CGSize(width: 1, height: 1)))
            }
        }
        return changed
    }

    private func bar(in view: UIView) -> UINavigationBar? {
        view as? UINavigationBar ?? view.subviews.lazy.compactMap { self.bar(in: $0) }.first
    }

    private func screen(_ view: UIView) throws -> [UInt8] {
        try pixels(of: view, in: CGRect(x: 0, y: 0, width: view.bounds.width.rounded(), height: view.bounds.height.rounded()))
    }

    /// The screen once nothing on it moves by itself. With messages behind the bar, the system gives the glass of its
    /// buttons a stronger shadow, and fades that in for most of a second after the chat has appeared.
    private func stillScreen(_ view: UIView) async throws -> [UInt8] {
        var picture = try screen(view), since = ContinuousClock.now
        try await wait("a screen that stands still") {
            let next = try screen(view)
            if next != picture { (picture, since) = (next, .now) }
            // The shadow starts late, and the screen is still before that too, but never for this long.
            return ContinuousClock.now - since > .milliseconds(500)
        }
        return picture
    }

    /// Nothing may appear over the bar or the message field when a photo leaves, nor vanish there when it is back.
    func testAThumbnailBehindAnEdgeOfTheListLeavesAndReturnsAsItIsSeen() async throws {
        let vault = try Vault(namespace: namespace), id = try await photo(in: vault)
        try await addTexts(around: id, in: vault)
        for (name, edge) in [("the bar", \CGRect.minY), ("the message field", \CGRect.maxY)] {
            let (session, view) = try await chatWithSnap(in: vault)
            try await wait("the thumbnail") { try session.zoom.spot(of: id) != nil && red(in: view) != nil }
            let list = try XCTUnwrap(session.zoom.spot(of: id)).list, bar = try XCTUnwrap(bar(in: view))
            XCTAssertEqual(list.minY, bar.convert(bar.bounds, to: view).maxY, accuracy: 1, "Below the bar")
            XCTAssertEqual(list.maxY, camera(in: view).y - 31, accuracy: 1, "Above the message field")
            try await scroll(id, to: list[keyPath: edge], in: view, session)
            let spot = try XCTUnwrap(session.zoom.spot(of: id)), seen = spot.frame.intersection(spot.list)
            XCTAssertEqual(seen.height, 109, accuracy: 1, name)
            // The other edge is left out: the system's glass follows what the list moves under it, a little later. So is
            // the bar before iOS 26. What is behind it shines through, and that light goes and comes with the photo.
            let hasSolidBar = if #available(iOS 26, *) { true } else { false }
            let top = edge == \.minY && hasSolidBar ? 0 : list.minY, bottom = edge == \.minY ? list.maxY : view.bounds.height
            let area = CGRect(x: 0, y: top, width: view.bounds.width, height: bottom - top)
            let before = try await stillScreen(view)
            try await Touches.tap(CGPoint(x: seen.midX, y: seen.midY), in: XCTUnwrap(window))
            try await wait("the photo") { session.viewer.isPresenting }
            // iOS 18 draws it with one of the next frames.
            try await Task.sleep(for: .milliseconds(100))
            let place = seen.insetBy(dx: -6, dy: -6).intersection(list)
            var changed = try changes(from: before, to: screen(view), in: area, except: place)
            XCTAssertTrue(changed.isNull, "Lifted from behind \(name), it changed \(changed)")
            let lifted = try XCTUnwrap(red(in: view), name)
            XCTAssertTrue(place.integral.contains(lifted), "Lifted from behind \(name), it is at \(lifted)")

            // The list moves while the photo is open.
            try await scroll(id, to: list[keyPath: edge] + (edge == \.minY ? -30 : 30), in: view, session)
            let moved = try XCTUnwrap(session.zoom.spot(of: id)), left = moved.frame.intersection(list)
            XCTAssertEqual(left.height, 79, accuracy: 1, name)
            session.closeSnap()
            // It is there at once, and stays.
            session.zoom.flight = 0.01
            let landed = try await stillScreen(view)
            XCTAssertNotNil(session.zoom.leaving)
            assertEqual(try red(in: view), left, within: 1.5, "Back behind \(name)")
            session.zoom.drop()
            // Its border comes back with it, and half of that is outside it.
            changed = try await changes(from: landed, to: stillScreen(view), in: area, except: left.insetBy(dx: -1, dy: -1).intersection(list))
            XCTAssertTrue(changed.isNull, "Landed behind \(name), it changed \(changed)")
            session.leave()
            window?.isHidden = true
        }
    }

    private func hasKeyboard(_ view: UIView) -> Bool { view.isFirstResponder || view.subviews.contains { hasKeyboard($0) } }

    /// The second tap of a double tap comes while the picture still covers what is below.
    func testNothingUnderTheReturningPictureTakesATouch() async throws {
        let vault = try Vault(namespace: namespace)
        let id = try await photo(in: vault), snap = try await photo(in: vault, .replay, at: 1_001_000)
        let places: [(String, (CGRect, UIView) throws -> CGPoint, (Session, UIView) -> Bool)] = [
            ("the message field", { [self] in CGPoint(x: 200, y: camera(in: $1).y) }, { [self] in hasKeyboard($1) }),
            ("the camera", { [self] in camera(in: $1) }, { session, _ in session.path.count > 1 }),
            ("Back", { CGPoint(x: 30, y: $1.safeAreaInsets.top + 22) }, { session, _ in session.path.isEmpty }),
            ("an unopened snap", { [self] in try snapRow(below: $0, in: $1) }, { session, _ in session.viewer.shownID != nil || session.viewer.isOpening })
        ]
        for (name, place, acted) in places {
            let (session, view) = try await chatWithSnap(in: vault)
            try await wait("the thumbnail") { try session.zoom.spot(of: id) != nil && red(in: view) != nil }
            let spot = try XCTUnwrap(session.zoom.spot(of: id)), point = try place(spot.frame, view)
            session.zoom.lift(id, from: spot, shape: shape)
            session.openSnap(id, in: chat)
            try await wait("the photo") { session.viewer.isPresenting }
            session.closeSnap()
            // A finger is slower than the next frame.
            XCTAssertNotNil(try red(in: view), name)
            try await Touches.tap(point, in: XCTUnwrap(window))
            XCTAssertNotNil(session.zoom.leaving, name)
            XCTAssertFalse(acted(session, view), "Touched through the picture: \(name)")
            XCTAssertEqual(session.path, [.conversation(chat)], name)
            XCTAssertEqual(session.thread(for: chat).first { $0.id == snap }?.isUnopenedSnap, true, name)
            guard !acted(session, view) else { continue }
            // It has arrived.
            session.zoom.drop()
            _ = try red(in: view)
            try await Touches.tap(point, in: XCTUnwrap(window))
            try await wait(name) { acted(session, view) }
            XCTAssertLessThan(session.path.count, 3, "Only the second tap")
            session.leave()
            window?.isHidden = true
        }
    }

    /// A save from a message's menu shows nothing until iOS has answered. Someone may try to leave the chat meanwhile.
    func testBackStillWorksAfterATouchDuringASave() async throws {
        let vault = try Vault(namespace: namespace), id = try await photo(in: vault), session = try await session(vault)
        let library = FakeLibrary(), hasAnswered = Shared(false)
        session.saves.library = library
        await library.whileAsking { while !hasAnswered.value { try? await Task.sleep(for: .milliseconds(5)) } }
        try await vault.transaction { $0.cameraRollExplained = true }
        let view = try show(session), back = CGPoint(x: 30, y: view.safeAreaInsets.top + 22)
        try await wait("the thumbnail") { try session.zoom.spot(of: id) != nil && red(in: view) != nil }
        let saving = Task { await session.saveItem(id) }
        try await wait("the save") { session.saves.waiting }
        XCTAssertFalse(session.saves.showsCard)
        // A finger is slower than the next frame.
        XCTAssertNotNil(try red(in: view))
        try await Touches.tap(back, in: XCTUnwrap(window))
        XCTAssertTrue(session.saves.waiting)
        XCTAssertEqual(session.path, [.conversation(chat)], "Nothing behind a save takes a touch")
        hasAnswered.value = true
        await saving.value
        XCTAssertNil(session.alert)
        XCTAssertFalse(session.saves.covers)
        _ = try red(in: view)
        try await Touches.tap(back, in: XCTUnwrap(window))
        try await wait("Back") { session.path.isEmpty }
        session.leave()
    }

    func testTheEdgeSwipeGoesBackOnlyOnceThePictureHasReturned() async throws {
        let vault = try Vault(namespace: namespace), id = try await photo(in: vault), (session, view) = try await chatWithSnap(in: vault)
        try await wait("the thumbnail") { try session.zoom.spot(of: id) != nil && red(in: view) != nil }
        let swipe = [(from: CGPoint(x: 2, y: view.bounds.midY), to: CGPoint(x: view.bounds.maxX - 20, y: view.bounds.midY))]
        session.zoom.lift(id, from: try XCTUnwrap(session.zoom.spot(of: id)), shape: shape)
        session.openSnap(id, in: chat)
        try await wait("the photo") { session.viewer.isPresenting }
        session.closeSnap()
        XCTAssertNotNil(try red(in: view))
        try await Touches.drag(swipe, fromEdge: true, in: XCTUnwrap(window))
        // As long as the chat would take to leave.
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNotNil(session.zoom.leaving)
        XCTAssertEqual(session.path, [.conversation(chat)])
        session.zoom.drop()
        try await wait("the thumbnail again") { try red(in: view).map { $0.width < 200 } ?? false }
        try await Touches.drag(swipe, fromEdge: true, in: XCTUnwrap(window))
        try await wait("the way back") { session.path.isEmpty }
        session.leave()
    }

    func testTheChatKeepsItsLookAndTakesNoTouchWhileAPictureGrows() async throws {
        let vault = try Vault(namespace: namespace)
        let id = try await photo(in: vault), snap = try await photo(in: vault, .replay, at: 1_001_000)
        let (session, view) = try await chatWithSnap(in: vault)
        try await wait("the thumbnail") { try session.zoom.spot(of: id) != nil && red(in: view) != nil }
        let row = try XCTUnwrap(session.zoom.spot(of: id)).frame, below = try snapRow(below: row, in: view)
        let before = try screen(view)
        try await Touches.tap(CGPoint(x: row.midX, y: row.midY), in: XCTUnwrap(window))
        try await wait("the photo") { session.viewer.isPresenting }
        let changed = try changes(from: before, to: screen(view), in: view.bounds, except: row.insetBy(dx: -6, dy: -6))
        XCTAssertTrue(changed.isNull, "The chat changed in \(changed)")
        for point in [camera(in: view), CGPoint(x: 200, y: camera(in: view).y), below, CGPoint(x: 30, y: view.safeAreaInsets.top + 22)] {
            try await Touches.tap(point, in: XCTUnwrap(window))
            XCTAssertTrue(session.isGrowing)
            XCTAssertEqual(session.viewer.shownID, id)
            XCTAssertEqual(session.path, [.conversation(chat)], "\(point)")
            XCTAssertFalse(hasKeyboard(view), "\(point)")
        }
        XCTAssertEqual(session.thread(for: chat).first { $0.id == snap }?.isUnopenedSnap, true)
        session.leave()
    }

    /// The time and the shade behind it are still there in the first frame out, and not yet in the first one back.
    func testTheMarksOfAThumbnailFadeInsteadOfVanishing() async throws {
        let vault = try Vault(namespace: namespace), id = try await photo(in: vault), (session, view) = try await chatWithSnap(in: vault)
        try await wait("the thumbnail") { try session.zoom.spot(of: id) != nil && red(in: view) != nil }
        let row = try XCTUnwrap(session.zoom.spot(of: id)).frame
        /// How red the photo's lower edge is.
        func edge() throws -> Int { Int(try pixels(of: view, in: CGRect(x: (row.minX + 40).rounded(), y: (row.maxY - 5).rounded(), width: 1, height: 1))[0]) }
        let marked = try edge()
        XCTAssertLessThan(marked, 160)
        try await Touches.tap(CGPoint(x: row.midX, y: row.midY), in: XCTUnwrap(window))
        var first: Int?
        try await wait("the photo") {
            guard session.viewer.isPresenting else { return false }
            first = try edge()
            return true
        }
        XCTAssertEqual(try XCTUnwrap(first), marked, accuracy: 40, "In the first frame out")
        try await wait("the photo without its marks") { try edge() > 240 }
        XCTAssertTrue(session.isGrowing)
        session.closeSnap()
        session.zoom.drop()
        XCTAssertGreaterThan(try edge(), 200, "In the first frame back")
        try await wait("the marks") { try abs(edge() - marked) < 4 }
        session.leave()
    }

    func testATapGrowsAThumbnailAndClosingPutsItBack() async throws {
        let vault = try Vault(namespace: namespace), id = try await photo(in: vault), session = try await session(vault)
        let view = try show(session)
        try await wait("the thumbnail") { try session.zoom.spot(of: id) != nil && red(in: view) != nil }
        let row = try XCTUnwrap(session.zoom.spot(of: id)).frame, thumbnail = try XCTUnwrap(red(in: view))
        XCTAssertEqual(row.size, CGSize(width: 168, height: 218))
        // Its lower edge is darker, behind the time.
        assertEqual(CGRect(x: thumbnail.minX, y: thumbnail.minY, width: thumbnail.width, height: row.height), row, within: 2)
        try await Touches.tap(CGPoint(x: row.midX, y: row.midY), in: XCTUnwrap(window))
        try await wait("the photo") { session.viewer.isPresenting }
        XCTAssertEqual(session.zoom.lifted, id)
        try await wait("its place") { session.zoom.hasLanded }
        let room = view.bounds.inset(by: view.safeAreaInsets)
        let place = SnapZoom.rect(for: CGSize(width: 600, height: 900), in: room, fill: false)
        try await wait("the whole photo") { try red(in: view).map { abs($0.height - place.height) < 3 } ?? false }
        assertEqual(try red(in: view), place, within: 2)
        session.closeSnap()
        XCTAssertFalse(session.showsSnaps)
        XCTAssertEqual(session.zoom.leaving?.thumbnail, session.zoom.spot(of: id))
        try await wait("the thumbnail again") { try session.zoom.leaving == nil && red(in: view) == thumbnail }
    }

    /// The cover goes over the window at once, but iOS can take its picture of the app after that.
    func testNothingOfThePictureIsLeftUnderThePrivacyCover() async throws {
        let vault = try Vault(namespace: namespace)
        var ids: [UUID] = []
        for returning in [false, true] {
            let name = returning ? "On its way back" : "On its way out"
            let id = try await photo(in: vault), session = try await session(vault), view = try show(session)
            ids.append(id)
            session.zoom.flight = 60
            var rows = CGRect.null
            try await wait("the thumbnails") {
                let spots = ids.compactMap { session.zoom.spot(of: $0)?.frame }
                rows = spots.reduce(.null) { $0.union($1) }
                guard spots.count == ids.count, let red = try red(in: view) else { return false }
                return spots.allSatisfy { red.contains(CGPoint(x: $0.midX, y: $0.midY)) }
            }
            let spot = try XCTUnwrap(session.zoom.spot(of: id))
            session.zoom.lift(id, from: spot, shape: shape)
            session.openSnap(id, in: chat)
            try await wait("the photo") { session.viewer.isPresenting }
            if returning {
                session.closeSnap()
                XCTAssertNotNil(session.zoom.leaving)
            }
            XCTAssertNotNil(try red(in: view))
            let cover = PrivacyCover()
            self.cover = cover
            cover.session = session
            cover.cover()
            XCTAssertNil(try red(in: XCTUnwrap(window)), "It can be seen at once. \(name)")
            XCTAssertNil(session.zoom.leaving, name)
            XCTAssertFalse(session.showsSnaps, name)
            // The chat stays as it was, with its thumbnails. iOS 18 draws that with one of the next frames.
            try await Task.sleep(for: .milliseconds(100))
            try await wait("only the thumbnails, \(name)", within: .seconds(1)) { try red(in: view).map { rows.insetBy(dx: -2, dy: -2).contains($0) } ?? false }
            // It goes as well once the app is left.
            cover.leave()
            try await wait("nothing under the cover, \(name)", within: .seconds(1)) { try red(in: view) == nil }
            cover.reveal()
            window?.isHidden = true
        }
    }

    /// A chat with a video, opened with a tap on its thumbnail.
    private func openedVideo(reduceMotion: Bool = false) async throws -> Session {
        let session = try await SyntheticScenario.savedVideo.session(namespace: namespace)
        session.active = true
        session.viewer.tapDelay = .zero
        await session.refresh()
        let view = try show(session, reduceMotion: reduceMotion), peer = try XCTUnwrap(session.inbox.friends.first).id
        let id = try XCTUnwrap(session.thread(for: peer).first { $0.showsFrame }).id
        try await wait("the first frame in the chat") {
            guard let row = session.zoom.spot(of: id)?.frame else { return false }
            // The waiting row has only a flat color and the system's spinner.
            let bytes = try pixels(of: view, in: row.insetBy(dx: 20, dy: 40).integral)
            return Set(stride(from: 0, to: bytes.count, by: 4).map { Array(bytes[$0..<$0 + 3]) }).count > 200
        }
        let row = try XCTUnwrap(session.zoom.spot(of: id)).frame
        try await Touches.tap(CGPoint(x: row.midX, y: row.midY), in: XCTUnwrap(window))
        try await wait("the video") { session.viewer.isPresenting }
        XCTAssertEqual(session.zoom.lifted, id)
        return session
    }

    /// The player reports its first frame only on a surface that can be seen.
    func testAVideoGrowsAsItsFirstFrameAndPlaysInPlace() async throws {
        let session = try await openedVideo()
        let still = try XCTUnwrap(session.zoom.still)
        XCTAssertGreaterThan(still.height, still.width)
        // Only the zoom moves it. A layer that animates its own size as well shows the video too large meanwhile.
        var animated = Set<String>()
        try await wait("the player's first frame, in its place") {
            animated.formUnion(session.viewer.video?.layer.animationKeys() ?? [])
            return !session.viewer.isWaitingForFrame && session.zoom.hasLanded
        }
        XCTAssertEqual(animated, [])
        XCTAssertTrue(session.viewer.isPresenting)
        session.closeSnap()
        XCTAssertFalse(session.showsSnaps)
        let copy = try XCTUnwrap(session.zoom.leaving)
        XCTAssertTrue(copy.isVideo)
        XCTAssertTrue(copy.image === still)
        try await wait("the thumbnail") { session.zoom.leaving == nil }
        XCTAssertNil(session.zoom.still)
        session.leave()
    }

    /// The surface can't fade, so the still does that alone.
    func testWithReduceMotionAVideoPlaysOnceItsFirstFrameHasFadedIn() async throws {
        let session = try await openedVideo(reduceMotion: true)
        var early = false
        try await wait("the player's first frame") {
            if !session.zoom.hasLanded { early = early || session.viewer.video?.layer.player != nil }
            return !session.viewer.isWaitingForFrame
        }
        XCTAssertFalse(early, "It would cover the chat at once")
        XCTAssertTrue(session.zoom.hasLanded)
        session.leave()
    }
}

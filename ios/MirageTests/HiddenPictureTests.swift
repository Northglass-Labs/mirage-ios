import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import Mirage

/// A picture that fills its frame hangs over it on two sides. That part isn't drawn, and must not take the
/// taps of what lies beside it.
@MainActor
final class HiddenPictureTests: XCTestCase {
    private let namespace = UUID()
    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        DeviceKey(account: namespace.uuidString).rollbackCreation()
        try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: namespace.uuidString))
    }

    private func wait(_ reason: String, seconds: Int = 5, file: StaticString = #filePath, line: UInt = #line,
                      until done: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while try !done() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out: \(reason)", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// The colors on the screen in this area, each of them once. An empty area has only one.
    private func colors(in area: CGRect, of window: UIWindow) throws -> Set<[UInt8]> {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: area.size, format: format).image { _ in
            window.drawHierarchy(in: window.bounds.offsetBy(dx: -area.minX, dy: -area.minY), afterScreenUpdates: true)
        }
        let picture = try XCTUnwrap(image.cgImage), count = picture.width * picture.height
        var bytes = [UInt8](repeating: 0, count: count * 4)
        let context = CGContext(data: &bytes, width: picture.width, height: picture.height, bitsPerComponent: 8,
                                bytesPerRow: picture.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        context?.draw(picture, in: CGRect(x: 0, y: 0, width: picture.width, height: picture.height))
        return Set((0..<count).map { Array(bytes[$0 * 4..<$0 * 4 + 3]) })
    }

    private func show(_ view: some View) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        self.window = window
        return window
    }

    /// From the top left corner, so that the tests know where everything is.
    private func corner(_ view: some View) -> some View {
        view.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).ignoresSafeArea()
    }

    private func session(_ scenario: SyntheticScenario) async throws -> Session {
        let session = try await scenario.session(namespace: namespace)
        session.active = true
        await session.refresh()
        return session
    }

    private final class Taps { var upper = 0, lower = 0 }

    func testAStorysPictureTakesTapsOnlyWhereItIsDrawn() async throws {
        let session = try await session(.stories), taps = Taps()
        let cover = try XCTUnwrap(session.shelf.friends.first).cover
        let picture = try PhotoCodec.preview(from: cover.preview)
        XCTAssertGreaterThan(CGFloat(picture.height) / CGFloat(picture.width), 1.6, "Taller than the tile")
        let window = try show(corner(VStack(spacing: 20) {
            Button { taps.upper += 1 } label: { Color.blue.frame(width: 171, height: 100) }
            Button { taps.lower += 1 } label: { StoryPicture(item: cover).frame(width: 171, height: 232) }
        }.buttonStyle(.plain)))
        // It is drawn from 120 to 352.
        try await wait("the picture") { try colors(in: CGRect(x: 85, y: 125, width: 1, height: 220), of: window).count > 1 }
        for y in [40.0, 80, 97] { try await Touches.tap(CGPoint(x: 85, y: y), in: window) }
        XCTAssertEqual([taps.upper, taps.lower], [3, 0])
        // Any button also takes what comes within some 10 points of it.
        for y in [372.0, 400, 415] { try await Touches.tap(CGPoint(x: 85, y: y), in: window) }
        XCTAssertEqual([taps.upper, taps.lower], [3, 0], "Below both, where the picture hangs over")
        for y in [123.0, 236, 349] { try await Touches.tap(CGPoint(x: 85, y: y), in: window) }
        XCTAssertEqual([taps.upper, taps.lower], [3, 3])
    }

    /// The card above the first friend's tile, as the page shows them.
    func testMyStoryNeverOpensAFriendsStory() async throws {
        let session = try await session(.stories)
        let me = try XCTUnwrap(session.shelf.mine).author
        XCTAssertFalse(session.shelf.friends.isEmpty)
        session.page = .stories
        let window = try show(StoriesView().environment(session))
        // The card has 8 points above it, and 12 around its picture of 62 by 88.
        let top = window.safeAreaInsets.top + 8 + 12
        try await wait("the picture") { try colors(in: CGRect(x: 59, y: top + 5, width: 1, height: 78), of: window).count > 1 }
        for (x, name) in [(59.0, "the picture"), (130, "the counts")] {
            for y in [5.0, 44, 60, 83] {
                try await Touches.tap(CGPoint(x: x, y: top + y), in: window)
                try await wait("a story from \(name) at \(y)") { session.stories.isOpen && session.stories.isOnScreen }
                XCTAssertEqual(session.storyOrigin?.author, me, "\(name) at \(y)")
                session.stories.close()
                // It closes back into the card, and is cleared after that.
                try await wait("the card again") { session.stories.reel == nil }
                session.storyOrigin = nil
            }
        }
        // Add is 44 points high, in the middle.
        for y in [26.0, 44, 62] {
            try await Touches.tap(CGPoint(x: window.bounds.width - 70, y: top + y), in: window)
            try await wait("something from Add at \(y)") { session.page != .stories || session.stories.isOpen }
            XCTAssertNil(session.storyOrigin, "Add at \(y)")
            XCTAssertEqual(session.page, .camera, "Add at \(y)")
            session.page = .stories
        }
    }

    func testAWidePhotoLeavesItsNeighboursRemoveButtonAlone() async throws {
        let vault = try Vault(namespace: namespace), tray = LibraryTray()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        for size in [CGSize(width: 600, height: 600), CGSize(width: 1_800, height: 600)] {
            let file = URL.temporaryDirectory.appending(path: UUID().uuidString + ".jpg")
            try UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.8) { context in
                UIColor.systemTeal.setFill()
                context.fill(CGRect(origin: .zero, size: size))
            }.write(to: file)
            let scratch = try vault.videoFiles.scratch
            tray.add([{ try LibraryFile(copying: file, to: scratch) }])
        }
        try await wait("both photos") { !tray.isLoading }
        XCTAssertEqual(tray.ready.count, 2)
        let second = try XCTUnwrap(tray.items.last).id
        struct Holder: View {
            let tray: LibraryTray
            var body: some View { LibraryTrayView(tray: tray, items: tray.items).frame(width: 390) }
        }
        // iOS 27 keeps a touch on the topmost points of the screen for itself, and the tray is never there.
        let top = 100.0, window = try show(corner(Holder(tray: tray).padding(.top, top)))
        // The first is 84 points wide, and its button lies in the corner at the top right. The second begins at 92.
        try await wait("both on the screen") {
            let spots = [CGPoint(x: 42, y: top + 60), CGPoint(x: 134, y: top + 60), CGPoint(x: 42, y: top + 200)]
            let found = try spots.map { try colors(in: CGRect(origin: $0, size: CGSize(width: 1, height: 1)), of: window) }
            return found[0] == found[1] && found[0] != found[2]
        }
        try await Touches.tap(CGPoint(x: 72, y: top + 14), in: window)
        try await wait("a removed photo") { tray.items.count < 2 }
        XCTAssertEqual(tray.items.map(\.id), [second])
    }

    func testAQuotedPictureLeavesTheMessageAboveAlone() async throws {
        let session = try await session(.receipts), taps = Taps()
        let photo = try await session.pairing.vault.inspect { state, _ in
            state.history.values.first { $0.outgoing && $0.content == .photo(retention: .saved, seconds: nil) }
        }
        let original = try XCTUnwrap(photo)
        let window = try show(corner(VStack(alignment: .leading, spacing: 0) {
            Color.blue.frame(width: 300, height: 60).onTapGesture { taps.upper += 1 }
            Quote(original: original, name: "River").frame(width: 300).onTapGesture { taps.lower += 1 }
        }).environment(session))
        // The photo begins 5 points below the edge of the quote, above the first line of text.
        try await wait("the photo") { try colors(in: CGRect(x: 60, y: 66, width: 80, height: 1), of: window).count > 1 }
        // It is half as high again as it is wide, so 5 points of it hang over the quote.
        for x in stride(from: 60.0, through: 140, by: 16) { try await Touches.tap(CGPoint(x: x, y: 57), in: window) }
        try await wait("six taps") { taps.upper + taps.lower == 6 }
        XCTAssertEqual([taps.upper, taps.lower], [6, 0])
    }
}

import CoreText
import CryptoKit
import ImageIO
import SwiftUI
import PencilKit
import XCTest
@testable import Mirage

@MainActor
final class SnapCaptionTests: XCTestCase {
    private var namespace = UUID()
    private var window: UIWindow?
    private var session: Session?

    override func tearDown() async throws {
        session?.leave()
        window?.isHidden = true
        window = nil
        session = nil
        DeviceKey(account: namespace.uuidString).rollbackCreation()
        try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: namespace.uuidString))
    }

    private let samples = [
        "For now just simple text like this",
        "We finally made it to the lake, and the water is warmer than anyone said it would be this late in the year",
        "وصلنا أخيرا إلى البحيرة والماء أدفأ مما قال الجميع في هذا الوقت المتأخر من السنة",
        String(repeating: "👩‍👩‍👧‍👦🇨🇦👍🏽🌙", count: 15),
        String(repeating: "W", count: 200)
    ]
    private let portrait = CGSize(width: 393, height: 852)
    private let landscape = CGSize(width: 1280, height: 720)

    private func caption(_ text: String, y: Double = 0.5) throws -> SnapCaption {
        try XCTUnwrap(SnapCaption(text: text, y: y))
    }

    private func ranges(_ layout: CaptionLayout) -> [NSRange] {
        layout.lines.map { NSRange(location: CTLineGetStringRange($0).location, length: CTLineGetStringRange($0).length) }
    }

    // MARK: Value

    func testCaptionIsTrimmedOneLineAndBounded() throws {
        XCTAssertEqual(try caption(" \n Hello\r\nthere \t").text, "Hello there")
        for blank in ["", "  ", "\n\n", "\t \u{2028}", "\u{200B}", " \u{200B}\u{2060} \u{FEFF}", "\u{200D}\u{FE0F}", "\u{3164}", "\u{2800}",
                      "\u{202E}"] { XCTAssertNil(SnapCaption(text: blank, y: 0.5)) }
        XCTAssertEqual(try caption(String(repeating: "👩‍👩‍👧‍👦", count: 200)).text.count, 200)
        for text in ["❤️", "👩‍👩‍👧‍👦", "می‌خواهم", "."] { XCTAssertEqual(try caption(text).text, text) }
        XCTAssertNil(SnapCaption(text: String(repeating: "a", count: 201), y: 0.5))
        // One character can carry any number of accents.
        XCTAssertNil(SnapCaption(text: "e" + String(repeating: "\u{301}", count: 10_000), y: 0.5))
        for y in [0, 0.25, 1] { XCTAssertEqual(try caption("Hi", y: y).y, y) }
        for y in [-0.01, 1.01, .nan, .infinity, -.infinity] { XCTAssertNil(SnapCaption(text: "Hi", y: y)) }
    }

    func testReceivedAndStoredTextIsBoundedAlikeOnEveryVersionOfIOS() throws {
        let made = try caption("Hi 🌙", y: 0.3)
        XCTAssertEqual(try JSONDecoder().decode(SnapCaption.self, from: JSONEncoder().encode(made)), made)
        func decode(_ fields: [String: Any]) throws -> SnapCaption {
            try JSONDecoder().decode(SnapCaption.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        XCTAssertEqual(try decode(["text": "Hi 🌙", "y": 0.3]), made)
        let invalid: [[String: Any]] = [
            ["text": "Hi"], ["y": 0.5], ["text": "", "y": 0.5], ["text": " \n", "y": 0.5],
            ["text": String(repeating: "a", count: 8_193), "y": 0.5], ["text": "Hi", "y": 1.1], ["text": "Hi", "y": -0.1],
            ["text": "Hi", "y": "0.5"]
        ]
        for fields in invalid { XCTAssertThrowsError(try decode(fields), "\(fields)") }
        XCTAssertEqual(try decode(["text": " a\nb ", "y": 0.5]).text, "a b")
        // Another version may count fewer characters, or see something this one doesn't.
        XCTAssertEqual(try decode(["text": String(repeating: "a", count: 230), "y": 0.5]).text.count, 230)
        XCTAssertNoThrow(try decode(["text": "\u{2800}", "y": 0.5]))
        // Stored state can hold what JSON cannot.
        struct Stored: Encodable { let text = "Hi"; let y: Double }
        func load(_ y: Double) throws -> SnapCaption {
            try PropertyListDecoder().decode(SnapCaption.self, from: PropertyListEncoder().encode(Stored(y: y)))
        }
        XCTAssertEqual(try load(0.5), SnapCaption(text: "Hi", y: 0.5))
        for y in [Double.infinity, -.infinity, .nan] { XCTAssertThrowsError(try load(y), "\(y)") }
    }

    // MARK: Layout

    func testTextIsSizedByThePicture() throws {
        let tall = CaptionLayout(try caption("Hi"), picture: portrait)
        XCTAssertEqual(tall.fontSize, 852 * 0.023, accuracy: 0.001)
        let wide = CaptionLayout(try caption("Hi"), picture: landscape)
        XCTAssertEqual(wide.fontSize, 720 * 0.045, accuracy: 0.001)
        for (picture, width) in [(portrait, 852 * 0.33), (landscape, 1280 * 0.7)] {
            for text in samples {
                let layout = CaptionLayout(try caption(text), picture: picture)
                XCTAssertFalse(layout.lines.isEmpty)
                for line in layout.lines {
                    let units = CTLineGetTypographicBounds(line, nil, nil, nil)
                    XCTAssertLessThanOrEqual(units * layout.fontSize / CaptionLayout.referenceSize, width + 0.01, text)
                }
            }
        }
        // The controls of a review are 54 points wide.
        XCTAssertLessThan(portrait.width / 2 + 852 * 0.33 / 2, portrait.width - 54)
    }

    func testBandSpansThePictureAndStaysInside() throws {
        for picture in [portrait, landscape] {
            for text in samples + [String(repeating: "\u{FDFD}", count: 200)] {
                for y in [0, 0.5, 1] {
                    let band = CaptionLayout(try caption(text, y: y), picture: picture).band
                    XCTAssertEqual(band.minX, 0)
                    XCTAssertEqual(band.width, picture.width)
                    XCTAssertGreaterThanOrEqual(band.minY, -0.001)
                    XCTAssertLessThanOrEqual(band.maxY, picture.height + 0.001)
                    if y == 0 { XCTAssertEqual(band.minY, 0, accuracy: 0.001) }
                    if y == 0.5 { XCTAssertEqual(band.midY, picture.height / 2, accuracy: 0.001) }
                    if y == 1 { XCTAssertEqual(band.maxY, picture.height, accuracy: 0.001) }
                }
            }
        }
        let one = CaptionLayout(try caption("Hi"), picture: portrait).band.height
        XCTAssertGreaterThan(CaptionLayout(try caption(samples[1]), picture: portrait).band.height, one * 1.5)
    }

    func testLinesBreakAlikeOnAScreenAndInFullSize() throws {
        for text in samples {
            let caption = try caption(text, y: 0.4)
            let small = CaptionLayout(caption, picture: CGSize(width: 852 * 9 / 16, height: 852))
            let large = CaptionLayout(caption, picture: CGSize(width: 2160, height: 3840))
            XCTAssertEqual(ranges(small), ranges(large), text)
            XCTAssertEqual(small.band.minY / 852, large.band.minY / 3840, accuracy: 0.0001)
            XCTAssertEqual(small.band.height / 852, large.band.height / 3840, accuracy: 0.0001)
            // Nothing but spaces is left out.
            let covered = ranges(small).map { (text as NSString).substring(with: $0) }.joined()
            XCTAssertEqual(covered.filter { $0 != " " }, text.filter { $0 != " " })
            for range in ranges(small) {
                XCTAssertEqual((text as NSString).rangeOfComposedCharacterSequences(for: range), range, text)
            }
        }
        XCTAssertGreaterThan(ranges(CaptionLayout(try caption(samples[4]), picture: portrait)).count, 5)
    }

    func testPictureFillsOrFitsLikeTheVideoLayer() {
        let screen = CGSize(width: 393, height: 852)
        let tall = VideoFraming.frame(for: CGSize(width: 2160, height: 3840), in: screen)
        XCTAssertEqual(tall.height, 852, accuracy: 0.001)
        XCTAssertEqual(tall.width, 479.25, accuracy: 0.001)
        XCTAssertEqual(tall.midX, 196.5, accuracy: 0.001)
        let wide = VideoFraming.frame(for: CGSize(width: 3840, height: 2160), in: screen)
        XCTAssertEqual(wide.width, 393, accuracy: 0.001)
        XCTAssertEqual(wide.height, 393 * 9 / 16, accuracy: 0.001)
        XCTAssertEqual(wide.midY, 426, accuracy: 0.001)
        XCTAssertEqual(VideoFraming.frame(for: .zero, in: screen), .zero)
    }

    // MARK: Photo

    private func whitePhoto(_ width: Int, _ height: Int) throws -> SealedPhoto {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try PhotoCodec.seal(XCTUnwrap(context.makeImage()))
    }

    /// Red, green and blue of every pixel, from the top left.
    private func pixels(_ image: CGImage) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                                                  bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                                  space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return bytes
    }

    func testTextIsDrawnIntoThePhoto() throws {
        let photo = try whitePhoto(944, 2048)
        let caption = try caption("L", y: 0.25)
        let sent = try PhotoCodec.adding(SnapMarks(caption: caption), to: photo)
        XCTAssertNotEqual(sent.key, photo.key)
        let image = try PhotoCodec.render(sent)
        XCTAssertEqual([image.width, image.height], [944, 2048])
        let bytes = try pixels(image)
        func red(_ x: Int, _ y: Int) -> Int { Int(bytes[(y * 944 + x) * 4]) }
        let band = CaptionLayout(caption, picture: CGSize(width: 944, height: 2048)).band
        XCTAssertEqual(band.midY, 512, accuracy: 0.001)
        for x in [2, 200, 941] {
            XCTAssertEqual(red(x, 512), 102, accuracy: 6, "60% black over white")
            XCTAssertGreaterThan(red(x, Int(band.minY) - 10), 245)
            XCTAssertGreaterThan(red(x, Int(band.maxY) + 10), 245)
        }
        // The foot of an L is at the bottom, right of its stem.
        let white = (Int(band.minY) + 4..<Int(band.maxY) - 4).flatMap { y in
            (400..<544).filter { red($0, y) > 230 }.map { (x: $0, y: y) }
        }
        let bottom = try XCTUnwrap(white.map(\.y).max()), top = try XCTUnwrap(white.map(\.y).min())
        XCTAssertGreaterThan(white.filter { $0.y > bottom - 3 }.count, 2 * white.filter { $0.y < top + 3 }.count)
        XCTAssertEqual(Double(white.map(\.x).min()! + white.map(\.x).max()!) / 2, 472, accuracy: 4)
    }

    func testPhotoWithTextStaysSmallAndClean() throws {
        let photo = try PhotoCodec.prepare(SyntheticScenario.jpeg(), framing: CGSize(width: 393, height: 852))
        let sent = try PhotoCodec.adding(SnapMarks(caption: caption(samples[3])), to: photo)
        XCTAssertLessThanOrEqual(sent.ciphertext.count, PhotoCodec.maximumCiphertextBytes)
        let jpeg = try AES.GCM.open(AES.GCM.SealedBox(combined: sent.ciphertext), using: SymmetricKey(data: sent.key))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let fields = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        for key in [kCGImagePropertyExifDictionary, kCGImagePropertyGPSDictionary, kCGImagePropertyTIFFDictionary,
                    kCGImagePropertyIPTCDictionary, kCGImagePropertyOrientation] {
            XCTAssertNil(fields[key as String], key as String)
        }
    }

    // MARK: Typing and moving

    func testTypingFinishingAndClearing() {
        var draft = CaptionDraft()
        XCTAssertNil(draft.caption)
        XCTAssertEqual(draft.y, 0.5)
        draft.start()
        XCTAssertTrue(draft.typing)
        draft.type("Hello ")
        XCTAssertEqual(draft.text, "Hello ", "A space can be typed before the next word")
        draft.type("Hello\nthere ")
        draft.finish()
        XCTAssertFalse(draft.typing)
        XCTAssertEqual(draft.caption, SnapCaption(text: "Hello there", y: 0.5))
        XCTAssertEqual(draft.text, "Hello there")
        draft.move(by: 100, in: portrait)
        draft.start()
        XCTAssertEqual(draft.text, "Hello there")
        draft.type("  ")
        draft.finish()
        XCTAssertEqual(draft, CaptionDraft(), "Cleared text leaves nothing, not even its place")
        draft.type(String(repeating: "a", count: 300))
        XCTAssertEqual(draft.text.count, 200)
        draft.type("e" + String(repeating: "\u{301}", count: 10_000))
        XCTAssertLessThanOrEqual(draft.text.utf8.count, SnapCaption.maximumBytes)
    }

    func testInsertedTextIsFlattenedAndCutToWhatFits() {
        func fit(_ insert: String, _ text: String, _ range: NSRange) -> String {
            SnapCaption.fitting(insert, into: text, replacing: range)
        }
        XCTAssertEqual(fit("a\r\nb\nc", "", NSRange()), "a b c")
        let full = String(repeating: "x", count: 198)
        XCTAssertEqual(fit("12345", full, NSRange(location: 3, length: 0)), "12", "What was there stays")
        XCTAssertEqual(fit("12345", full, NSRange(location: 3, length: 3)), "12345")
        XCTAssertEqual(fit("", full, NSRange(location: 3, length: 3)), "")
        XCTAssertEqual(fit("👍🏽👍🏽👍🏽", full, NSRange(location: 198, length: 0)), "👍🏽👍🏽")
    }

    func testMovingIsVerticalAndStopsAtTheEdges() throws {
        var draft = CaptionDraft()
        draft.move(by: 50, in: portrait)
        XCTAssertEqual(draft, CaptionDraft(), "There is nothing to move")
        draft.type("Hi")
        draft.move(by: 85.2, in: portrait)
        XCTAssertEqual(draft.y, 0.6, accuracy: 0.0001)
        draft.move(by: 9_000, in: portrait)
        let half = CaptionLayout(try XCTUnwrap(draft.caption), picture: portrait).band.height / 2
        XCTAssertEqual(draft.y, 1 - half / 852, accuracy: 0.0001)
        draft.move(by: -10, in: portrait)
        XCTAssertEqual(draft.y, 1 - (half + 10) / 852, accuracy: 0.0001, "It leaves the edge at once")
        draft.move(by: -9_000, in: portrait)
        XCTAssertEqual(draft.y, half / 852, accuracy: 0.0001)
        draft.move(by: 10, in: .zero)
        XCTAssertEqual(draft.y, half / 852, accuracy: 0.0001)
    }

    func testOnlyAVerticalDragMovesText() {
        let surface = CaptionSurface.Surface()
        XCTAssertFalse(surface.moves(CGPoint(x: 0, y: 10)), "There is nothing to move")
        surface.hasText = true
        XCTAssertTrue(surface.moves(CGPoint(x: 0, y: 10)))
        XCTAssertTrue(surface.moves(CGPoint(x: 3, y: -10)))
        XCTAssertFalse(surface.moves(CGPoint(x: 10, y: 0)))
        XCTAssertFalse(surface.moves(CGPoint(x: -10, y: 9)))
    }

    func testBandStaysAboveTheKeyboardAndOtherwiseInItsPlace() {
        XCTAssertEqual(CaptionPlacement.top(center: 300, height: 40, bottom: 516), 280)
        XCTAssertEqual(CaptionPlacement.top(center: 800, height: 40, bottom: 516), 476)
        XCTAssertEqual(CaptionPlacement.top(center: 800, height: 40, bottom: 852), 780)
        XCTAssertEqual(CaptionPlacement.top(center: 5, height: 40, bottom: 516), 0)
    }

    // MARK: In review

    private func review(_ scenario: SyntheticScenario = .capture) async throws -> (Session, Draft) {
        let session = try await scenario.session(namespace: namespace)
        self.session = session
        session.active = true
        await session.refresh()
        let photo = try await Draft.prepare(SyntheticScenario.jpeg(), framing: portrait)
        session.draft = photo
        return (session, photo)
    }

    private func find<T: UIView>(_ type: T.Type, in view: UIView? = nil) -> T? {
        guard let view = view ?? window else { return nil }
        if let match = view as? T { return match }
        for child in view.subviews { if let match = find(type, in: child) { return match } }
        return nil
    }

    private func wait(_ reason: String, file: StaticString = #filePath, line: UInt = #line,
                      until done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !done() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out: \(reason)", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func show(_ session: Session) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: HomeView().environment(session))
        window.makeKeyAndVisible()
        self.window = window
        return window
    }

    func testTappingThePictureTypesAndTappingAControlDoesNot() async throws {
        let (session, _) = try await review()
        let window = try show(session)
        try await wait("the picture") { find(CaptionSurface.Surface.self)?.bounds.height == window.bounds.height }
        try await Task.sleep(for: .milliseconds(300))
        let size = window.bounds.size, inset = window.safeAreaInsets
        func surface(_ x: CGFloat, _ y: CGFloat) -> Bool {
            window.hitTest(CGPoint(x: x, y: y), with: nil) is CaptionSurface.Surface
        }
        XCTAssertTrue(surface(size.width / 2, size.height / 2))
        XCTAssertTrue(surface(40, size.height / 2))
        XCTAssertFalse(surface(30, inset.top + 24), "Discard")
        XCTAssertFalse(surface(30, inset.top + 82), "Save to camera roll")
        XCTAssertFalse(surface(30, inset.top + 140), "Draw")
        XCTAssertFalse(surface(size.width - 30, inset.top + 24), "Timer")
        XCTAssertTrue(surface(size.width - 30, inset.top + 74), "Nothing else is chosen beside the picture")
        XCTAssertFalse(surface(size.width - 44, size.height - inset.bottom - 38), "Send")
        XCTAssertTrue(surface(60, size.height - inset.bottom - 38), "Send To asks who gets it")

        find(CaptionSurface.Surface.self)?.tap?()
        XCTAssertTrue(session.captionDraft.typing)
        try await wait("the field") { find(CaptionField.Field.self)?.isFirstResponder == true }
        XCTAssertFalse(surface(size.width / 2, size.height / 2), "A tap outside the field finishes")
        let field = try XCTUnwrap(find(CaptionField.Field.self))
        field.insertText("Hello")
        XCTAssertEqual(session.captionDraft.text, "Hello")
        XCTAssertEqual(field.delegate?.textView?(field, shouldChangeTextIn: NSRange(location: 5, length: 0),
                                                 replacementText: "\n"), false)
        XCTAssertFalse(session.captionDraft.typing, "Return finishes")
        XCTAssertEqual(session.captionDraft.caption, SnapCaption(text: "Hello", y: 0.5))
        try await wait("the text in its place") {
            find(CaptionField.Field.self) == nil && find(CaptionSurface.Surface.self)?.hasText == true
        }
        find(CaptionSurface.Surface.self)?.move?(50)
        XCTAssertEqual(session.captionDraft.y, 0.5 + 50 / size.height, accuracy: 0.0001)
    }

    func testThePenDrawsAndDoneKeepsTheLines() async throws {
        let (session, _) = try await review()
        session.captionDraft.type("Hello")
        session.captionDraft.finish()
        let window = try show(session)
        try await wait("the picture") { find(CaptionSurface.Surface.self)?.bounds.height == window.bounds.height }
        XCTAssertTrue(session.canSaveReview)
        session.drawingDraft.start()
        XCTAssertFalse(session.canSaveReview)
        try await wait("the canvas") { find(DrawingCanvas.Canvas.self)?.bounds.height == window.bounds.height }
        XCTAssertNil(find(CaptionSurface.Surface.self), "A touch draws and doesn't type")
        let canvas = try XCTUnwrap(find(DrawingCanvas.Canvas.self)), size = window.bounds.size
        XCTAssertTrue(window.hitTest(CGPoint(x: size.width / 2, y: size.height / 2), with: nil)?.isDescendant(of: canvas) == true)
        func line(_ y: CGFloat) -> PKStroke {
            PKStroke(ink: PKInk(.monoline, color: .white), path: PKStrokePath(controlPoints: [40, 120, 200].map {
                PKStrokePoint(location: CGPoint(x: $0, y: y), timeOffset: 0, size: CGSize(width: 7, height: 7), opacity: 1, force: 1,
                              azimuth: 0, altitude: 1)
            }, creationDate: .now))
        }
        canvas.drawing = PKDrawing(strokes: [line(200)])
        canvas.delegate?.canvasViewDrawingDidChange?(canvas)
        XCTAssertEqual(session.drawingDraft.drawing?.strokes.count, 1)
        XCTAssertEqual(session.drawingDraft.drawing?.strokes[0].points[0].y ?? 0, 200 / size.height, accuracy: 0.001)
        canvas.drawing = PKDrawing(strokes: [line(200), line(400)])
        canvas.delegate?.canvasViewDrawingDidChange?(canvas)
        XCTAssertEqual(session.drawingDraft.drawing?.strokes.count, 2)
        session.drawingDraft.undo(on: CGRect(origin: .zero, size: size), limit: nil)
        try await wait("the canvas to follow") { canvas.drawing.strokes.count == 1 }

        session.drawingDraft.finish()
        try await wait("the picture again") { find(DrawingCanvas.Canvas.self) == nil && find(CaptionSurface.Surface.self) != nil }
        XCTAssertEqual(session.reviewMarks.drawing?.strokes.count, 1)
        XCTAssertNotNil(session.reviewMarks.caption)
        session.discardReview()
        XCTAssertNil(session.drawingDraft.drawing)
        XCTAssertTrue(session.drawingDraft.ink.strokes.isEmpty)
    }

    // A line across the screen must not go back to the chat.
    func testSwipingBackWaitsWhileDrawing() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene), page = UIViewController(), canvas = DrawingCanvas.Canvas()
        let navigation = UINavigationController(rootViewController: UIViewController())
        navigation.pushViewController(page, animated: false)
        window.rootViewController = navigation
        window.isHidden = false
        self.window = window
        window.layoutIfNeeded()
        let swipe = try XCTUnwrap(navigation.interactivePopGestureRecognizer)
        XCTAssertTrue(swipe.isEnabled)
        page.view.addSubview(canvas)
        XCTAssertFalse(swipe.isEnabled)
        canvas.removeFromSuperview()
        XCTAssertTrue(swipe.isEnabled)
    }

    // Text dropped at the bottom has to come back.
    func testTextBehindTheFooterCanStillBeMoved() async throws {
        let (session, _) = try await review()
        // My Story is named beside Send.
        session.postsStory = true
        session.captionDraft.type("Hello")
        let window = try show(session)
        try await wait("the picture") { find(CaptionSurface.Surface.self)?.bounds.height == window.bounds.height }
        try await Task.sleep(for: .milliseconds(300))
        let size = window.bounds.size, row = size.height - window.safeAreaInsets.bottom - 38
        session.captionDraft.move(by: row - size.height / 2, in: size)
        try await Task.sleep(for: .milliseconds(100))
        func surface(_ x: CGFloat) -> Bool { window.hitTest(CGPoint(x: x, y: row), with: nil) is CaptionSurface.Surface }
        XCTAssertTrue(surface(size.width - 110), "Between the recipient and Send")
        XCTAssertFalse(surface(60), "Recipient")
        XCTAssertFalse(surface(size.width - 44), "Send")
        let view = try XCTUnwrap(find(CaptionSurface.Surface.self))
        XCTAssertTrue(view.moves(CGPoint(x: 1, y: -12)), "A drag from anywhere on the picture brings it back")
        view.move?(-200)
        XCTAssertEqual(session.captionDraft.y, (row - 200) / size.height, accuracy: 0.001)
    }

    func testLargestTextNeitherLeavesTheScreenNorBreaksWords() throws {
        func size(_ view: some View, in width: CGFloat) -> CGSize {
            UIHostingController(rootView: view.dynamicTypeSize(.accessibility5)).sizeThatFits(in: CGSize(width: width, height: 10_000))
        }
        for screen in [375.0, 402, 440] {
            // Each is offered only the width of its 48-point button, and ends 56 points from the edge of the screen.
            for text in ["Play once", "Loop"] {
                XCTAssertLessThanOrEqual(size(ChoiceHint(text: text, screen: screen), in: 48).width, screen - 56, "\(text), \(screen)")
            }
            // The footer's margins, the send button and the space beside it.
            func label(_ text: String) -> CGFloat {
                size(RecipientLabel(text: text, chosen: false, isGroup: false, choosable: true), in: screen - 32 - 56 - 24).height
            }
            for text in ["Choose friend", "Choose recipient"] { XCTAssertEqual(label(text), label("A\nB"), "\(text), \(screen)") }
        }
    }

    // At the largest text size the footer scrolls. What is out of view isn't in front of the picture.
    func testControlsScrolledOutOfViewLeaveThePictureFree() async throws {
        let session = try await SyntheticScenario.groupLong.session(namespace: namespace)
        self.session = session
        session.active = true
        await session.refresh()
        _ = try await session.groups.refreshGroups()
        let thread = ConversationID.group(try XCTUnwrap(session.inbox.groups.first).id)
        session.path = [.conversation(thread)]
        await session.refresh()
        session.capture(for: thread)
        await session.refresh()
        session.draft = try await Draft.prepare(SyntheticScenario.jpeg(), framing: portrait)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        // Too short for the footer, which only scrolls when it doesn't fit.
        window.frame = CGRect(x: 0, y: 0, width: 375, height: 360)
        window.rootViewController = UIHostingController(rootView: CaptureView(thread: thread).environment(session)
            .dynamicTypeSize(.accessibility5))
        window.isHidden = false
        self.window = window
        try await wait("the footer") { find(UIScrollView.self) != nil && find(CaptionSurface.Surface.self)?.controls.isEmpty == false }
        try await Task.sleep(for: .milliseconds(300))
        let scroll = try XCTUnwrap(find(UIScrollView.self)), surface = try XCTUnwrap(find(CaptionSurface.Surface.self))
        XCTAssertGreaterThan(scroll.contentSize.height, scroll.bounds.height + 60)
        let view = scroll.convert(scroll.bounds, to: surface).insetBy(dx: 0, dy: -1)
        let above = surface.controls.filter { $0.maxY <= view.minY }.count
        XCTAssertGreaterThan(above, 0, "Discard, Save and the choices stay above")
        for bottom in [false, true] {
            if bottom {
                scroll.contentOffset.y = scroll.contentSize.height - scroll.bounds.height
                try await Task.sleep(for: .milliseconds(300))
            }
            let rest = surface.controls.filter { $0.maxY > view.minY }
            XCTAssertEqual(surface.controls.count - rest.count, above, "\(bottom)")
            XCTAssertFalse(rest.isEmpty)
            for control in rest { XCTAssertTrue(view.contains(control), "\(control) is outside \(view), \(bottom)") }
        }
    }

    // As after Control Center.
    func testReviewThatOpensWhileTypingShowsTheText() async throws {
        let (session, _) = try await review()
        session.captionDraft.start()
        session.captionDraft.type("Half a wo")
        let window = try show(session)
        try await wait("the field") { find(CaptionField.Field.self) != nil }
        try await Task.sleep(for: .milliseconds(200))
        let field = try XCTUnwrap(find(CaptionField.Field.self))
        XCTAssertEqual(field.text, "Half a wo")
        XCTAssertEqual(field.font?.pointSize ?? 0, window.bounds.height * 0.023, accuracy: 0.01)
        XCTAssertGreaterThan(field.bounds.height, 15)
    }

    func testTextBelongsToOneReview() async throws {
        let (session, photo) = try await review()
        session.captionDraft.type("Only this one")
        session.discardReview()
        XCTAssertEqual(session.captionDraft, CaptionDraft())
        session.draft = photo
        XCTAssertNil(session.captionDraft.caption)
        session.captionDraft.type("Only this one")
        session.path = [.add]
        XCTAssertEqual(session.captionDraft, CaptionDraft())
    }

    private func isDark(_ photo: StoredPhoto, in session: Session) async throws -> Bool {
        let bytes = try await session.pairing.vault.read(photo.id)
        let sealed = SealedPhoto(ciphertext: bytes, digest: photo.snap.digest, key: photo.snap.key)
        let image = try PhotoCodec.render(sealed)
        let pixels = try pixels(image)
        // Left of the text, in the middle of the picture.
        return pixels[(image.height / 2 * image.width + 4) * 4 + 2] < 110
    }

    func testSentPhotoHasItsTextAndAClearedOneIsTheOriginal() async throws {
        for text in ["Hello", nil] {
            let (session, _) = try await review()
            let white = try whitePhoto(944, 2048)
            session.draft = Draft(photo: white, image: try PhotoCodec.render(white))
            session.captionDraft.start()
            session.captionDraft.type("Hello")
            if text == nil { session.captionDraft.type("") }
            session.captionDraft.finish()
            let peer = try XCTUnwrap(session.inbox.friends.first)
            await session.sendPhoto(to: peer.id, seconds: nil, retention: .saved, expectedPolicy: peer.policy)
            XCTAssertNil(session.review)
            XCTAssertNil(session.alert)
            let (photos, items) = try await session.pairing.vault.inspect { state, _ in (state.inbox, Array(state.history.values)) }
            let stored = try XCTUnwrap(photos.first)
            let dark = try await isDark(stored, in: session)
            XCTAssertEqual(dark, text != nil)
            XCTAssertEqual(stored.snap.digest == white.digest, text == nil)
            XCTAssertEqual(items.map(\.content), [.photo(retention: .saved, seconds: nil)])
            XCTAssertFalse(String(describing: items).contains("Hello"))
            try await tearDown()
            namespace = UUID()
        }
    }

    func testGroupPhotoHasItsText() async throws {
        let (session, _) = try await review(.groupLake)
        let group = try XCTUnwrap(session.inbox.groups.first).id
        _ = try await session.groups.refreshGroups()
        let white = try whitePhoto(944, 2048)
        session.draft = Draft(photo: white, image: try PhotoCodec.render(white))
        await session.refresh()
        let target = try XCTUnwrap(session.destination(for: group))
        session.photoReview = target
        session.captionDraft.type("Hello")
        let sent = await session.sendGroup(.photo(white, seconds: nil, retention: .saved), expected: target.roster)
        XCTAssertTrue(sent)
        XCTAssertNil(session.review)
        let photos = try await session.pairing.vault.inspect { state, _ in state.inbox }
        let dark = try await isDark(XCTUnwrap(photos.first), in: session)
        XCTAssertTrue(dark)
    }

    func testLeavingWhileTheTextIsDrawnSendsNothing() async throws {
        let (session, _) = try await review()
        session.captionDraft.type("Hello")
        let peer = try XCTUnwrap(session.inbox.friends.first)
        let sending = Task { await session.sendPhoto(to: peer.id, seconds: nil, retention: .saved, expectedPolicy: peer.policy) }
        await Task.yield()
        session.leave()
        await sending.value
        XCTAssertNil(session.review)
        let history = try await session.pairing.vault.inspect { state, _ in state.history.count }
        XCTAssertEqual(history, 0)
    }
}

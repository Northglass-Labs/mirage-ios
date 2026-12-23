import XCTest

@MainActor
final class CameraFramingTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    func testHomeFraming() throws {
        let app = launch()
        let shutter = app.buttons["Take photo"]
        for label in ["Chats", "Camera", "Stories"] {
            let tab = app.buttons[label]
            XCTAssertTrue(tab.isHittable)
            XCTAssertGreaterThanOrEqual(tab.frame.height, 44)
            XCTAssertGreaterThan(tab.frame.minY, shutter.frame.maxY)
        }
        try checkFraming(app, from: "Home")
    }

    func testReplyFraming() throws {
        let app = launch()
        app.buttons["Chats"].tap()
        app.buttons["River"].tap()
        app.buttons["Camera"].tap()
        XCTAssertTrue(app.staticTexts["To River"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Stories"].exists)
        try checkFraming(app, from: "Reply")
    }

    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-mirage-ui", "capture"]
        app.launch()
        XCTAssertTrue(app.buttons["Take photo"].wait(for: \.isHittable, toEqual: true, timeout: 8))
        return app
    }

    private func checkFraming(_ app: XCUIApplication, from page: String) throws {
        for lens in ["Back", "Front"] {
            let flip = app.buttons["Flip camera"]
            if lens == "Front" { flip.tap() }
            XCTAssertEqual(flip.value as? String, lens)
            let shutter = app.buttons["Take photo"]
            XCTAssertTrue(shutter.wait(for: \.isEnabled, toEqual: true, timeout: 5))
            let live = try sun(in: app, name: "\(page)\(lens)Live")
            shutter.tap()
            let preview = app.images["Snap preview"]
            XCTAssertTrue(preview.waitForExistence(timeout: 5))
            XCTAssertEqual(preview.frame, app.frame)
            let review = try sun(in: app, name: "\(page)\(lens)Review")
            XCTAssertEqual(live.minX, review.minX, accuracy: 1)
            XCTAssertEqual(live.maxX, review.maxX, accuracy: 1)
            XCTAssertEqual(live.minY, review.minY, accuracy: 1)
            app.buttons["Discard photo"].tap()
        }
    }

    // The synthetic camera has a bright sun. Compare its position and scale in
    // screen points, tolerating JPEG noise and excluding the controls.
    private func sun(in app: XCUIApplication, name: String) throws -> CGRect {
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let frame = app.frame
        let width = Int(frame.width), height = Int(frame.height)
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                             bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(try XCTUnwrap(shot.image.cgImage), in: frame)
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        var bounds = CGRect.null
        for y in (height * 2 / 5)..<(height * 5 / 8) {
            for x in (width / 5)..<(width * 4 / 5) where pixels[y * width + x] > 185 {
                bounds = bounds.union(CGRect(x: x, y: y, width: 1, height: 1))
            }
        }
        XCTAssertGreaterThan(bounds.width, frame.width / 5, "Missing sun in \(name)")
        return bounds
    }
}

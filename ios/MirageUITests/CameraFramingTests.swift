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

    func testPortraitVideoFillsTheScreen() throws {
        for (scenario, light) in [("videoLight", true), ("capture", false)] {
            let app = launch(scenario)
            let review = try record(app, name: "Portrait\(light ? "Light" : "Dark")Review")
            try checkControls(app, side: 2)
            if light {
                try checkBacking(app, review)
                // A fitted picture would leave this corner black.
                XCTAssertGreaterThan(review.brightness(x: 14, y: app.frame.height - 14), 90)
            }
            let received = try openSaved(app, name: "Portrait\(light ? "Light" : "Dark")Received")
            if light {
                XCTAssertGreaterThan(received.brightness(x: 14, y: app.frame.height - 14), 200)
            }
        }
    }

    func testLandscapeVideoStaysFitted() throws {
        for (scenario, light) in [("videoLandscapeLight", true), ("videoLandscape", false)] {
            let app = launch(scenario)
            let review = try record(app, name: "Landscape\(light ? "Light" : "Dark")Review")
            try checkControls(app, side: 2)
            let received = try openSaved(app, name: "Landscape\(light ? "Light" : "Dark")Received")
            guard light else { continue }
            let middle = app.frame.midY, edge = app.frame.width * 9 / 32
            for picture in [review, received] {
                for x in [4, app.frame.width - 4] {
                    XCTAssertGreaterThan(picture.brightness(x: x, y: middle), 200)
                    XCTAssertGreaterThan(picture.brightness(x: x, y: middle - edge + 4), 200)
                    XCTAssertLessThan(picture.brightness(x: x, y: middle - edge - 4), 20)
                    XCTAssertLessThan(picture.brightness(x: x, y: middle + edge + 4), 20)
                }
            }
        }
    }

    func testReviewControlsFitWithLargestText() throws {
        for (scenario, name) in [("videoLight", "Direct"), ("groupLong", "Group")] {
            let app = launch(scenario, largest: true)
            if name == "Group" {
                app.buttons["Chats"].tap()
                app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'The long weekend'")).firstMatch.tap()
                XCTAssertTrue(app.buttons["Chat timer"].waitForExistence(timeout: 5))
                app.buttons["Camera"].tap()
                XCTAssertTrue(app.buttons["Take photo"].wait(for: \.isEnabled, toEqual: true, timeout: 8))
            }
            _ = try record(app, name: "LargestText\(name)Review")
            // Every control the group can hold.
            app.buttons["Loop"].tap()
            XCTAssertTrue(app.buttons["Replay preview"].waitForExistence(timeout: 5))
            // A long group title scrolls below the side controls.
            let send = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Send'")).firstMatch
            if !send.isHittable { app.scrollViews.containing(.button, identifier: send.label).firstMatch.swipeUp() }
            _ = capture("LargestText\(name)Saved")
            try checkControls(app, side: 3)
        }
    }

    func testSpeakerButtonStaysLegibleOnLightVideo() throws {
        var app = launch("videoLight")
        _ = try record(app, name: "SoundLightReview")
        app.buttons["Mute video"].tap()
        XCTAssertTrue(app.buttons["Unmute video"].waitForExistence(timeout: 3))
        try checkControls(app, side: 2)
        try checkBacking(app, picture(app, name: "MutedLightReview"))

        app = launch("videoLightDenied")
        app.buttons["Take photo"].press(forDuration: 0.85)
        XCTAssertTrue(app.buttons["Record Without Sound"].waitForExistence(timeout: 5))
        app.buttons["Record Without Sound"].tap()
        XCTAssertTrue(app.buttons["Video Without Sound"].waitForExistence(timeout: 4))
        let silent = try record(app, name: "SilentLightReview")
        let speaker = app.buttons["No audio"]
        XCTAssertFalse(speaker.isEnabled)
        try checkControls(app, side: 2)
        try checkBacking(app, silent)
        // A disabled button is dimmed. Compare the icon itself with what is just beside it.
        let frame = speaker.frame
        let icon = stride(from: frame.midX - 12, through: frame.midX + 12, by: 1).flatMap { x in
            stride(from: frame.midY - 10, through: frame.midY + 10, by: 1).map { silent.brightness(x: x, y: $0) }
        }.max()!
        let beside = silent.brightness(x: frame.minX + 8, y: frame.midY)
        XCTAssertGreaterThanOrEqual(contrast(icon, beside), 3, "No audio \(icon) on \(beside)")
    }

    func testPhotoReviewControlsShareTheBacking() throws {
        let app = launch()
        app.buttons["Take photo"].tap()
        XCTAssertTrue(app.images["Snap preview"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Timer"].isHittable)
        try checkControls(app, side: 1)
        _ = capture("PhotoReview")
    }

    private struct Picture {
        let pixels: [UInt8]
        let width: Int
        func brightness(x: CGFloat, y: CGFloat) -> UInt8 { pixels[Int(y) * width + Int(x)] }
    }

    private func capture(_ name: String) -> XCUIScreenshot {
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        return shot
    }

    /// One gray value for each screen point.
    private func picture(_ app: XCUIApplication, name: String) throws -> Picture {
        let shot = capture(name)
        let width = Int(app.frame.width), height = Int(app.frame.height)
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                             bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(try XCTUnwrap(shot.image.cgImage), in: app.frame)
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return Picture(pixels: Array(UnsafeBufferPointer(start: pixels, count: width * height)), width: width)
    }

    private func record(_ app: XCUIApplication, name: String) throws -> Picture {
        app.buttons["Take photo"].press(forDuration: 0.85)
        XCTAssertTrue(app.buttons["Discard video"].waitForExistence(timeout: 12))
        // Let the first frame arrive.
        Thread.sleep(forTimeInterval: 1)
        return try picture(app, name: name)
    }

    private func openSaved(_ app: XCUIApplication, name: String) throws -> Picture {
        app.buttons["Send To"].tap()
        app.buttons["River"].tap()
        let send = app.buttons["Send into chat with River"]
        XCTAssertTrue(send.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        send.tap()
        let saved = app.buttons["Open saved video"]
        XCTAssertTrue(saved.waitForExistence(timeout: 8))
        saved.tap()
        let close = app.buttons["Close"]
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 1)
        XCTAssertTrue(try safeArea(app).contains(close.frame))
        return try picture(app, name: name)
    }

    private func safeArea(_ app: XCUIApplication) throws -> CGRect {
        // iPhone 17 and iPhone 16e.
        let insets: [CGFloat: (top: CGFloat, bottom: CGFloat)] = [874: (62, 34), 844: (47, 34)]
        let inset = try XCTUnwrap(insets[app.frame.height], "Add this phone's safe area")
        return CGRect(x: 0, y: inset.top, width: app.frame.width,
                      height: app.frame.height - inset.top - inset.bottom)
    }

    private func sideControls(_ app: XCUIApplication) -> [XCUIElement] {
        ["Timer", "Loop", "Play once",
         "Mute video", "Unmute video", "No audio", "Replay preview"]
            .map { app.buttons[$0] }.filter(\.exists)
    }

    /// `count` is how many of the side controls the review has at least.
    private func checkControls(_ app: XCUIApplication, side count: Int) throws {
        let safe = try safeArea(app)
        let discard = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Discard '")).firstMatch
        let send = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Send'")).firstMatch
        let side = sideControls(app)
        XCTAssertGreaterThanOrEqual(side.count, count)
        if discard.label == "Discard video" {
            let speakers = side.filter { ["Mute video", "Unmute video", "No audio"].contains($0.label) }
            XCTAssertEqual(speakers.count, 1, "One speaker button")
        }
        for control in [discard, send] + side {
            XCTAssertTrue(control.isHittable, control.label)
            XCTAssertTrue(safe.contains(control.frame), "\(control.label) \(control.frame) leaves \(safe)")
            XCTAssertGreaterThanOrEqual(control.frame.height, 44)
        }
        for control in side { XCTAssertFalse(control.frame.intersects(send.frame), control.label) }
    }

    /// Two grays from a screenshot, the lighter first, as WCAG measures them.
    private func contrast(_ light: UInt8, _ dark: UInt8) -> Double {
        func luminance(_ gray: UInt8) -> Double {
            let value = Double(gray) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return (luminance(light) + 0.05) / (luminance(dark) + 0.05)
    }

    /// Over a white picture, white icons must still stand out from their backing.
    private func checkBacking(_ app: XCUIApplication, _ picture: Picture) throws {
        for control in sideControls(app) {
            let frame = control.frame
            let backing = picture.brightness(x: frame.minX + 1, y: frame.midY)
            XCTAssertGreaterThanOrEqual(contrast(255, backing), 3, "\(control.label) on \(backing)")
        }
        let frame = app.buttons["Discard video"].frame
        let backing = picture.brightness(x: frame.minX + 5, y: frame.midY)
        XCTAssertGreaterThanOrEqual(contrast(255, backing), 3, "Discard video on \(backing)")
    }

    private func launch(_ scenario: String = "capture", largest: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-mirage-ui", scenario]
        if largest {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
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

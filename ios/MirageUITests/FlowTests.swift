import XCTest

@MainActor
final class FlowTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private func snapshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func conversation(_ fixture: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-mirage-ui", fixture]
        app.launch()
        XCTAssertTrue(app.buttons["Chats"].waitForExistence(timeout: 6))
        app.buttons["Chats"].tap()
        app.buttons["River"].tap()
        XCTAssertTrue(app.buttons["Chat timer"].waitForExistence(timeout: 4))
        return app
    }

    func testComposeAndChangeTimer() {
        let app = conversation("capture")
        let timer = app.buttons["Chat timer"]
        XCTAssertEqual(timer.value as? String, "24 hours")
        let field = app.descendants(matching: .any)["Message"]
        let send = app.buttons["Send message"]
        XCTAssertFalse(send.isEnabled)
        field.tap()
        field.typeText("  \n")
        XCTAssertFalse(send.isEnabled)
        field.typeText("\u{8}\u{8}\u{8}Hello River")
        send.doubleTap()
        XCTAssertTrue(app.staticTexts["Hello River"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts.matching(identifier: "Hello River").count, 1)
        XCTAssertFalse(send.isEnabled)
        field.typeText("Meet at the lake?\nAround six")
        send.tap()
        let second = app.staticTexts["Meet at the lake?\nAround six"]
        XCTAssertTrue(second.wait(for: \.isHittable, toEqual: true, timeout: 4))
        XCTAssertLessThan(second.frame.maxY, field.frame.minY)
        timer.tap()
        for choice in ["5 minutes", "1 hour", "24 hours", "7 days", "14 days", "30 days", "No deletion"] {
            XCTAssertTrue(app.buttons[choice].exists)
        }
        XCTAssertTrue(app.buttons["24 hours"].isSelected)
        snapshot("ChatTimer")
        app.buttons["7 days"].tap()
        XCTAssertTrue(timer.wait(for: \.isHittable, toEqual: true, timeout: 4))
        XCTAssertEqual(timer.value as? String, "7 days")
        XCTAssertTrue(app.staticTexts["You set the chat timer to 7 days"].exists)
        XCTAssertTrue(app.staticTexts["24 hours"].exists)
        second.press(forDuration: 0.7)
        app.buttons["Delete from this iPhone"].tap()
        XCTAssertTrue(second.waitForNonExistence(timeout: 4))
        XCTAssertTrue(app.staticTexts["Hello River"].exists)
        app.buttons["Verified"].tap()
        XCTAssertTrue(app.buttons["Compare safety number"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.staticTexts["Hello River"].exists)
    }

    func testMixedThreadAndReply() {
        let app = conversation("mixed")
        let photo = app.images["Saved photo"]
        XCTAssertTrue(photo.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(app.images.matching(identifier: "Saved photo").count, 1)
        XCTAssertFalse(app.images["Opened snap"].exists)
        let last = app.staticTexts["Save me a spot!"]
        XCTAssertTrue(last.isHittable)
        let timed = app.buttons["Open saved photo"]
        XCTAssertEqual(timed.value as? String, "3 seconds")
        snapshot("Conversation")
        timed.tap()
        let opened = app.images["Opened snap"]
        XCTAssertTrue(opened.waitForExistence(timeout: 4))
        XCTAssertTrue(opened.waitForNonExistence(timeout: 5))
        timed.tap()
        XCTAssertTrue(opened.waitForExistence(timeout: 4))
        app.buttons["Close"].tap()
        photo.tap()
        XCTAssertTrue(opened.waitForExistence(timeout: 4))
        app.buttons["Close"].tap()
        app.descendants(matching: .any)["Message"].tap()
        XCTAssertTrue(last.wait(for: \.isHittable, toEqual: true, timeout: 4))
        app.buttons["Camera"].tap()
        XCTAssertTrue(app.staticTexts["To River"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        app.buttons["Take photo"].tap()
        XCTAssertEqual(app.buttons["Send"].value as? String, "River, View once")
        app.buttons["Send"].tap()
        XCTAssertTrue(app.staticTexts["Sent"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["View once"].exists)
        XCTAssertFalse(app.staticTexts["10 s"].exists)
        snapshot("PhotoSent")
        XCTAssertFalse(app.buttons["Open view once"].exists)
        timed.press(forDuration: 0.7)
        app.buttons["Delete from this iPhone"].tap()
        XCTAssertTrue(timed.waitForNonExistence(timeout: 4))
        XCTAssertFalse(app.images["Opened snap"].exists)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertFalse((app.buttons["Chats"].value as? String ?? "").contains("unread"))
    }

    func testInterruption() {
        let app = conversation("replays")
        let snaps = app.buttons.matching(identifier: "Open replayable snap")
        XCTAssertEqual(snaps.count, 2)
        XCTAssertFalse(app.images["Saved photo"].exists)
        snaps.firstMatch.tap()
        app.buttons["Close"].tap()
        XCTAssertEqual(snaps.count, 1)
        XCTAssertTrue(app.buttons["Replay"].exists)
        snaps.firstMatch.tap()
        XCTAssertTrue(app.buttons["Give up replay and open"].exists)
        app.buttons["Cancel"].tap()
        app.buttons["Replay"].tap()
        XCTAssertTrue(app.images["Opened snap"].waitForExistence(timeout: 4))
        app.buttons["Close"].tap()
        XCTAssertFalse(app.buttons["Replay"].exists)
        snaps.firstMatch.tap()
        app.buttons["Close"].tap()
        XCTAssertTrue(app.buttons["Replay"].exists)
        let field = app.descendants(matching: .any)["Message"]
        field.tap()
        field.typeText("Unsent")
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.buttons["Chat timer"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertFalse(app.images["Opened snap"].exists)
        XCTAssertFalse(app.buttons["Replay"].exists)
        XCTAssertEqual(snaps.count, 0)
        XCTAssertFalse(app.buttons["Send message"].isEnabled)
        XCTAssertEqual(app.staticTexts.matching(identifier: "Opened").count, 2)
    }

    func testReadingOlderHistory() {
        let app = conversation("history")
        let last = app.staticTexts["Almost there"]
        XCTAssertTrue(last.wait(for: \.isHittable, toEqual: true, timeout: 4))
        let incoming = ["Any plans for tomorrow?"] + stride(from: 2, through: 16, by: 2).map { "Trail marker \($0)" }
        let scroll = app.scrollViews.firstMatch.frame
        let top = max(scroll.minY, app.navigationBars.firstMatch.frame.maxY)
        let viewport = CGRect(x: scroll.minX, y: top, width: scroll.width, height: scroll.maxY - top)
        let accessible = app.staticTexts.matching(NSPredicate(format: "label IN %@", incoming)).allElementsBoundByIndex
        let visible = accessible.filter { $0.frame.insetBy(dx: 0, dy: 10).intersects(viewport) }
        XCTAssertEqual(accessible.count, visible.count, "Prefetch must not expose unread text to VoiceOver")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertEqual(app.buttons["Chats"].value as? String, "\(incoming.count - visible.count) unread")
        app.buttons["River"].tap()
        XCTAssertTrue(last.wait(for: \.isHittable, toEqual: true, timeout: 4))
        app.swipeDown()
        app.swipeDown()
        let first = app.staticTexts["Any plans for tomorrow?"]
        XCTAssertTrue(first.isHittable)
        XCTAssertFalse(last.isHittable)
        app.buttons["Chat timer"].tap()
        app.buttons["1 hour"].tap()
        XCTAssertTrue(first.wait(for: \.isHittable, toEqual: true, timeout: 4))
        XCTAssertFalse(last.isHittable)
        app.swipeUp()
        app.swipeUp()
        XCTAssertTrue(app.staticTexts["You set the chat timer to 1 hour"].isHittable)
        let field = app.descendants(matching: .any)["Message"]
        field.tap()
        field.typeText("See you soon")
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.staticTexts["See you soon"].wait(for: \.isHittable, toEqual: true, timeout: 4))
    }

    func testPagesAndDeniedCamera() {
        let app = XCUIApplication()
        app.launchArguments = ["-mirage-ui", "denied"]
        app.launch()
        XCTAssertTrue(app.buttons["Open Settings"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.buttons["Camera"].isSelected)
        app.swipeRight()
        XCTAssertTrue(app.buttons["Add a friend"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["Chats"].isSelected)
        app.buttons["Add a friend"].tap()
        app.buttons["Add in person"].tap()
        XCTAssertTrue(app.buttons["Copy my card"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["Stories"].exists)
        app.navigationBars.buttons.firstMatch.tap()
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons["Chats"].isSelected)
        app.swipeLeft()
        XCTAssertTrue(app.buttons["Open Settings"].waitForExistence(timeout: 4))
        app.swipeLeft()
        XCTAssertTrue(app.staticTexts["Private stories are coming"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["Stories"].isSelected)
        snapshot("Stories")
        app.swipeRight()
        XCTAssertTrue(app.buttons["Open Settings"].waitForExistence(timeout: 4))
        app.buttons["Stories"].tap()
        XCTAssertTrue(app.staticTexts["Private stories are coming"].waitForExistence(timeout: 4))
        app.buttons["Chats"].tap()
        XCTAssertTrue(app.buttons["Add a friend"].waitForExistence(timeout: 4))
        app.buttons["Camera"].tap()
        XCTAssertTrue(app.buttons["Open Settings"].waitForExistence(timeout: 4))
    }

    func testListPrivacyAndRecency() {
        let app = XCUIApplication()
        app.launchArguments = ["-mirage-ui", "chats"]
        app.launch()
        XCTAssertTrue(app.buttons["Take photo"].waitForExistence(timeout: 6))
        XCTAssertEqual(app.buttons["Camera"].value as? String, "Ready")
        XCTAssertEqual(app.buttons["Chats"].value as? String, "3 unread")
        app.swipeRight()
        XCTAssertTrue(app.buttons["Add a friend"].waitForExistence(timeout: 4))
        XCTAssertEqual(app.buttons["Camera"].value as? String, "Off")
        XCTAssertFalse(app.images["Saved photo"].exists)
        XCTAssertFalse(app.staticTexts["Private test message"].exists)
        let newest = app.buttons["Maya Chen"]
        let previous = app.buttons["River"]
        XCTAssertLessThan(newest.frame.minY, previous.frame.minY)
        XCTAssertLessThan(previous.frame.minY, app.buttons["Alex Morgan"].frame.minY)
        XCTAssertTrue((newest.value as? String)?.contains("New message, 2 unread") == true)
        XCTAssertTrue((previous.value as? String)?.contains("New snap, 1 unread") == true)
        XCTAssertTrue((app.buttons["Alex Morgan"].value as? String)?.contains("Photo sent") == true)
        XCTAssertEqual(app.buttons["Leo Park"].value as? String, "Waiting for verification")
        snapshot("Chats")
        XCTAssertTrue((app.buttons["Nia Brooks"].value as? String)?.contains("Video opened") == true)
        XCTAssertTrue((app.buttons["Oliver Reed"].value as? String)?.contains("Photo opened") == true)
        XCTAssertTrue((app.buttons["Zoe Kim"].value as? String)?.contains("Video sent") == true)
        XCTAssertFalse(app.buttons["Send photo to Leo Park"].exists)
        app.buttons["Send photo to Maya Chen"].tap()
        XCTAssertTrue(app.staticTexts["To Maya Chen"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["Stories"].exists)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["Chats"].isSelected)
        app.swipeLeft()
        XCTAssertTrue(app.buttons["Take photo"].wait(for: \.isEnabled, toEqual: true, timeout: 4))
        app.buttons["Stories"].tap()
        XCTAssertTrue(app.buttons["Stories"].wait(for: \.isSelected, toEqual: true, timeout: 4))
        XCTAssertEqual(app.buttons["Camera"].value as? String, "Off")
    }

    func testOpenedReceiptsInThreadAndSavedPhotoMetadata() {
        let app = XCUIApplication()
        app.launchArguments = ["-mirage-ui", "chats"]
        app.launch()
        XCTAssertTrue(app.buttons["Chats"].waitForExistence(timeout: 6))
        app.buttons["Chats"].tap()
        app.buttons["Nia Brooks"].tap()
        XCTAssertTrue(app.staticTexts["Opened"].waitForExistence(timeout: 4))
        XCTAssertEqual(app.staticTexts["Opened"].value as? String, "Video")
        snapshot("VideoOpened")
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["Oliver Reed"].tap()
        XCTAssertTrue(app.images["Saved photo"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.staticTexts["Opened"].exists)
        snapshot("SavedPhotoOpened")
    }

    func testReplyRetakeCancelAndSend() {
        let app = XCUIApplication()
        app.launchArguments = ["-mirage-ui", "capture"]
        app.launch()
        XCTAssertTrue(app.buttons["Chats"].waitForExistence(timeout: 6))
        app.buttons["Chats"].tap()
        app.buttons["River"].tap()
        XCTAssertFalse(app.buttons["Stories"].exists)
        let field = app.descendants(matching: .any)["Message"]
        field.tap()
        field.typeText("One moment")
        app.buttons["Camera"].tap()
        XCTAssertFalse(app.buttons["Chats"].exists)
        app.buttons["Take photo"].tap()
        XCTAssertTrue(app.images["Snap preview"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["Send"].isEnabled)
        XCTAssertEqual(app.buttons["Send"].value as? String, "River, View once")
        app.buttons["Discard photo"].tap()
        XCTAssertTrue(app.buttons["Take photo"].waitForExistence(timeout: 4))
        app.buttons["Take photo"].tap()
        XCTAssertEqual(app.buttons["Send"].value as? String, "River, View once")
        app.buttons["Discard photo"].tap()
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.navigationBars["River"].waitForExistence(timeout: 4))
        XCTAssertEqual(field.value as? String, "One moment")
        XCTAssertFalse(app.staticTexts["Sent"].exists)
        app.buttons["Camera"].tap()
        app.buttons["Take photo"].tap()
        app.buttons["Send"].tap()
        XCTAssertTrue(app.staticTexts["Sent"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.navigationBars["River"].exists)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons["Chats"].isSelected)
    }

    func testSavedCopyAfterKeyChange() {
        let app = XCUIApplication()
        app.launchArguments = ["-mirage-ui", "blocked"]
        app.launch()
        XCTAssertTrue(app.buttons["Chats"].waitForExistence(timeout: 6))
        app.buttons["Chats"].tap()
        let river = app.buttons["River"]
        XCTAssertTrue(river.wait(for: \.isHittable, toEqual: true, timeout: 4))
        XCTAssertEqual(river.value as? String, "Identity changed")
        river.tap()
        XCTAssertTrue(app.navigationBars["Details"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["Open"].exists)
        XCTAssertFalse(app.buttons["Replay"].exists)
        XCTAssertFalse(app.staticTexts["Private test message"].exists)
        XCTAssertFalse(app.images["Saved photo"].exists)
        XCTAssertFalse(app.buttons["Send message"].exists)
        XCTAssertFalse(app.buttons["Chat timer"].exists)
        XCTAssertFalse(app.buttons["Chats"].exists)
        for count in [2, 1] {
            let copies = app.buttons.matching(identifier: "Delete")
            XCTAssertEqual(copies.count, count)
            copies.firstMatch.tap()
            app.buttons["Delete from this iPhone"].tap()
            XCTAssertTrue(copies.element(boundBy: count - 1).waitForNonExistence(timeout: 4))
        }
        XCTAssertFalse(app.buttons["Open"].exists)
        XCTAssertTrue(app.buttons["Compare safety number"].exists)
    }

    func testSavedArrivalInInbox() {
        let app = XCUIApplication()
        app.launchArguments = ["-mirage-ui", "received"]
        app.launch()
        XCTAssertTrue(app.buttons["Chats"].waitForExistence(timeout: 6))
        XCTAssertEqual(app.buttons["Chats"].value as? String, "1 unread")
        app.buttons["Chats"].tap()
        XCTAssertTrue((app.buttons["River"].value as? String)?.contains("New snap, 1 unread") == true)
        XCTAssertFalse(app.images["Opened snap"].exists)
        XCTAssertFalse(app.images["Snap preview"].exists)
    }

    func testFullScreenReviewAndDiscard() {
        let app = XCUIApplication()
        app.launchArguments = ["-mirage-ui", "capture"]
        app.launch()
        XCTAssertTrue(app.buttons["Take photo"].waitForExistence(timeout: 6))
        app.buttons["Take photo"].tap()
        let photo = app.images["Snap preview"]
        XCTAssertTrue(photo.waitForExistence(timeout: 5))
        XCTAssertEqual(photo.frame.width, app.frame.width, accuracy: 1)
        XCTAssertEqual(photo.frame.height, app.frame.height, accuracy: 1)
        let discard = app.buttons["Discard photo"]
        XCTAssertTrue(discard.isHittable)
        XCTAssertLessThan(discard.frame.midX, app.frame.width / 4)
        var bottom: CGFloat = 0
        for label in ["View once", "Allow one replay", "Save in chat", "Timer"] {
            let tool = app.buttons[label]
            XCTAssertTrue(tool.isHittable, label)
            XCTAssertGreaterThan(tool.frame.midX, app.frame.width * 0.8)
            XCTAssertGreaterThanOrEqual(tool.frame.minY, bottom)
            XCTAssertGreaterThanOrEqual(tool.frame.width, 44)
            XCTAssertLessThanOrEqual(tool.frame.width, 56)
            XCTAssertGreaterThanOrEqual(tool.frame.height, 44)
            bottom = tool.frame.maxY
        }
        app.buttons["Choose friend"].tap()
        XCTAssertTrue(app.buttons["Close recipients"].waitForExistence(timeout: 3))
        snapshot("FriendPicker")
        app.buttons["River"].tap()
        snapshot("FullScreenReview")
        app.buttons["Allow one replay"].tap()
        XCTAssertTrue(app.buttons["Allow one replay"].isSelected)
        XCTAssertFalse(app.buttons["View once"].isSelected)
        app.buttons["Save in chat"].tap()
        XCTAssertTrue(app.staticTexts["Chat timer · 24 hours"].exists)
        XCTAssertFalse(app.buttons["Timer"].exists)
        app.buttons["Allow one replay"].tap()
        XCTAssertEqual(app.buttons["Timer"].value as? String, "10 s")
        XCTAssertEqual(photo.frame.height, app.frame.height, accuracy: 1)
        XCTAssertTrue(app.buttons["Send"].isHittable)
        discard.tap()
        XCTAssertTrue(app.buttons["Take photo"].waitForExistence(timeout: 4))
        XCTAssertFalse(photo.exists)
    }

    func testGetStartedOpensCameraWithoutEnteringACode() {
        let app = XCUIApplication()
        app.launchArguments = ["-mirage-ui", "welcome"]
        app.launch()
        let start = app.buttons["Get started"]
        XCTAssertTrue(start.waitForExistence(timeout: 6))
        XCTAssertFalse(app.secureTextFields.firstMatch.exists)
        XCTAssertFalse(app.buttons["Paste"].exists)
        snapshot("Welcome")
        start.tap()
        XCTAssertTrue(app.buttons["Take photo"].waitForExistence(timeout: 6))
    }

    func testRetrySetupAfterTemporaryCapacityLimit() {
        let app = XCUIApplication()
        app.launchArguments = ["-mirage-ui", "setupRetry"]
        app.launch()
        let start = app.buttons["Get started"]
        XCTAssertTrue(start.waitForExistence(timeout: 6))
        start.tap()
        let retry = app.buttons["Retry setup"]
        XCTAssertTrue(retry.waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["Chats"].exists)
        retry.tap()
        XCTAssertTrue(app.buttons["Take photo"].waitForExistence(timeout: 6))
    }

    func testPrivateCaptureFlow() {
        let app = XCUIApplication()
        app.launchArguments = ["-mirage-ui", "denied"]
        app.launch()
        XCTAssertTrue(app.buttons["Open Settings"].waitForExistence(timeout: 6))
        app.buttons["Chats"].tap()
        app.buttons["River"].tap()
        XCTAssertTrue(app.buttons["Compare safety number"].isEnabled)
        snapshot("Verification")
        app.buttons["Compare safety number"].tap()
        XCTAssertTrue(app.buttons["All digits match"].waitForExistence(timeout: 4))
        app.buttons["All digits match"].tap()
        XCTAssertTrue(app.buttons["Resend verification"].waitForExistence(timeout: 4))

        app.launchArguments = ["-mirage-ui", "capture"]
        app.launch()
        XCTAssertTrue(app.buttons["Take photo"].waitForExistence(timeout: 6))
        app.buttons["Flip camera"].tap()
        XCTAssertEqual(app.buttons["Flip camera"].value as? String, "Front")
        snapshot("Camera")
        app.buttons["Take photo"].tap()
        XCTAssertTrue(app.images["Snap preview"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["Chats"].exists)
        XCTAssertFalse(app.buttons["Send"].isEnabled)
        XCTAssertTrue(app.buttons["View once"].isSelected)
        XCTAssertEqual(app.buttons["Timer"].value as? String, "10 s")
        app.swipeRight()
        XCTAssertTrue(app.images["Snap preview"].exists)
        app.buttons["Choose friend"].tap()
        app.buttons["River"].tap()
        app.buttons["Timer"].tap()
        app.buttons["3 s"].tap()
        app.buttons["Save in chat"].tap()
        XCTAssertTrue(app.buttons["Save in chat"].wait(for: \.isSelected, toEqual: true, timeout: 3))
        XCTAssertTrue(app.staticTexts["Chat timer · 24 hours"].exists)
        XCTAssertEqual(app.buttons["Send"].value as? String, "River, Save in chat, 24 hours")
        XCTAssertTrue(app.images["Snap preview"].waitForExistence(timeout: 4))
        snapshot("Review")
        app.buttons["Send"].tap()
        XCTAssertTrue(app.staticTexts["Sent"].waitForExistence(timeout: 6))
        let photo = app.images["Saved photo"]
        XCTAssertTrue(photo.waitForExistence(timeout: 4))
        XCTAssertFalse(app.staticTexts["Unlimited viewing time"].exists)
        photo.tap()
        XCTAssertTrue(app.images["Opened snap"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["Stories"].exists)
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(photo.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertFalse(app.images["Opened snap"].exists)
        photo.press(forDuration: 0.7)
        app.buttons["Delete from this iPhone"].tap()
        XCTAssertTrue(photo.waitForNonExistence(timeout: 4))
        app.buttons["Camera"].tap()
        app.buttons["Take photo"].tap()
        XCTAssertTrue(app.buttons["View once"].isSelected)
        XCTAssertTrue(app.images["Snap preview"].waitForExistence(timeout: 4))
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.buttons["Take photo"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertFalse(app.images["Snap preview"].exists)
    }
}

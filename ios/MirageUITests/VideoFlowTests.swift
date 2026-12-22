import XCTest

@MainActor
final class VideoFlowTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private func camera(_ scenario: String = "capture", large: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-mirage-ui", scenario]
        if large { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"] }
        app.launch()
        XCTAssertTrue(app.buttons["Take photo"].wait(for: \.isEnabled, toEqual: true, timeout: 8))
        return app
    }

    private func snapshot(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func record(_ app: XCUIApplication) {
        app.buttons["Take photo"].press(forDuration: 0.85)
        XCTAssertTrue(app.buttons["Discard video"].waitForExistence(timeout: 12))
    }

    func testHoldReleaseAndDiscard() {
        let app = camera()
        record(app)
        XCTAssertTrue(app.buttons["Discard video"].isHittable)
        XCTAssertFalse(app.buttons["Send"].isEnabled)
        XCTAssertTrue(app.buttons["View once"].isSelected)
        XCTAssertTrue(app.buttons["Loop"].exists)
        XCTAssertFalse(app.buttons["Timer"].exists)
        snapshot("Video4K")
        app.buttons["Discard video"].tap()
        XCTAssertTrue(app.buttons["Take photo"].waitForExistence(timeout: 4))
        app.buttons["Take photo"].tap()
        XCTAssertTrue(app.images["Snap preview"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["Discard video"].exists)
        snapshot("PhotoAfterVideo")
    }

    func testShutterOnlyWithFlashAndSettings() {
        let app = camera()
        XCTAssertFalse(app.buttons["Start recording"].exists)
        XCTAssertFalse(app.staticTexts["4K · 30 fps"].exists)
        let flash = app.buttons["Flash"]
        XCTAssertEqual(flash.value as? String, "Off")
        flash.tap()
        XCTAssertEqual(flash.value as? String, "On")
        snapshot("CameraControls")
        app.buttons["Flip camera"].tap()
        XCTAssertFalse(flash.exists)
        app.buttons["Flip camera"].tap()
        XCTAssertEqual(flash.value as? String, "Off")
        app.buttons["Camera settings"].tap()
        XCTAssertTrue(app.buttons["4K · 30 fps"].waitForExistence(timeout: 4))
    }

    func testLinkArrivingDuringHoldWaitsForVideoDiscard() {
        let app = camera("friendVideo")
        record(app)
        XCTAssertFalse(app.buttons["Add"].exists)
        app.buttons["Discard video"].tap()
        XCTAssertTrue(app.textFields["Your first name"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Add"].isEnabled)
        XCTAssertFalse(app.staticTexts["Waiting for approval"].exists)
    }

    func testConnectedFriendCanReceiveVideoReplyWithoutComparison() {
        let app = camera("groupLinked")
        app.buttons["Chats"].tap()
        app.buttons["River"].tap()
        XCTAssertTrue(app.buttons["Connected"].waitForExistence(timeout: 4))
        app.buttons["Camera"].tap()
        record(app)
        let send = app.buttons["Send"]
        XCTAssertTrue(send.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        send.tap()
        XCTAssertTrue(app.staticTexts["Sent"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["Connected"].exists)
        XCTAssertFalse(app.buttons["Verified"].exists)
    }

    func testPersistBothFormatsAndUnsupportedLens() {
        let app = camera("videoLens")
        let quality = app.buttons["Camera settings"]
        XCTAssertEqual(quality.value as? String, "4K · 30 fps")
        quality.tap()
        let hd = app.buttons["1080p · 60 fps"]
        let uhd = app.buttons["4K · 30 fps"]
        XCTAssertTrue(uhd.isSelected)
        XCTAssertTrue((hd.value as? String)?.contains("87 MiB") == true)
        XCTAssertTrue((uhd.value as? String)?.contains("201 MiB") == true)
        snapshot("VideoQuality")
        hd.tap()
        record(app)
        snapshot("Video1080")
        app.buttons["Discard video"].tap()
        XCTAssertTrue(quality.waitForExistence(timeout: 4))
        XCTAssertEqual(quality.value as? String, "1080p · 60 fps")
        quality.tap()
        uhd.tap()
        app.buttons["Flip camera"].tap()
        XCTAssertTrue(app.staticTexts["4K · 30 fps is unavailable on this camera."].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["Start recording"].exists)
        quality.tap()
        XCTAssertFalse(uhd.exists)
        XCTAssertTrue(hd.isEnabled)
        snapshot("VideoUnsupportedLens")
        app.buttons["Done"].tap()
        app.buttons["Flip camera"].tap()
        XCTAssertEqual(quality.value as? String, "4K · 30 fps")
    }

    func testPhotosRemainAvailableAndHDIsTheDefaultOnAnHDOnlyLens() {
        let app = camera("videoPhotoOnly")
        XCTAssertFalse(app.buttons["Start recording"].exists)
        app.buttons["Take photo"].tap()
        XCTAssertTrue(app.images["Snap preview"].waitForExistence(timeout: 5))
        app.buttons["Discard photo"].tap()
        app.buttons["Flip camera"].tap()
        XCTAssertEqual(app.buttons["Camera settings"].value as? String, "1080p · 60 fps")
        record(app)
        XCTAssertTrue(app.buttons["Mute video"].exists)
    }

    func testHoldAfterMicrophoneDenialAndSilentRecording() {
        let app = camera("videoDenied", large: true)
        app.buttons["Take photo"].press(forDuration: 0.85)
        XCTAssertTrue(app.buttons["Open Settings"].waitForExistence(timeout: 5))
        app.buttons["Record without sound"].tap()
        XCTAssertTrue(app.buttons["Video without sound"].waitForExistence(timeout: 4))
        snapshot("SilentCamera")
        record(app)
        XCTAssertFalse(app.buttons["No audio"].isEnabled)
        XCTAssertTrue(app.buttons["Choose friend"].isHittable)
        snapshot("VideoLargeReview")
    }

    func testAuthorizedMicrophoneFailureHonorsSilentRetry() {
        let app = camera("videoMicrophoneFailure")
        app.buttons["Take photo"].press(forDuration: 0.85)
        XCTAssertTrue(app.buttons["Record without sound"].waitForExistence(timeout: 5))
        app.buttons["Record without sound"].tap()
        XCTAssertTrue(app.buttons["Video without sound"].waitForExistence(timeout: 4))
        record(app)
        XCTAssertTrue(app.buttons["No audio"].exists)
        XCTAssertFalse(app.buttons["Mute video"].exists)
    }

    func testSendTimeLossOfSupportRequiresNewCheck() {
        let app = camera("videoSupportChanged")
        record(app)
        app.buttons["Choose friend"].tap()
        app.buttons["River"].tap()
        let send = app.buttons["Send"]
        XCTAssertTrue(send.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        send.tap()
        let prompt = app.staticTexts["Ask River to update and open Mirage."]
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        XCTAssertFalse(app.alerts.firstMatch.exists)
        XCTAssertFalse(send.isEnabled)
        XCTAssertTrue(app.buttons["Discard video"].isHittable)
        XCTAssertTrue(prompt.exists)
        app.buttons["Check again"].tap()
        XCTAssertTrue(send.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        XCTAssertFalse(prompt.exists)
        send.tap()
        XCTAssertTrue(app.staticTexts["Sent"].waitForExistence(timeout: 6))
    }

    func testMinuteClipOpensExactlyOneReviewOnRelease() {
        let app = camera("videoLimit")
        app.buttons["Take photo"].press(forDuration: 0.85)
        XCTAssertTrue(app.buttons["Discard video"].waitForExistence(timeout: 240))
        XCTAssertEqual(app.buttons["Loop"].value as? String, "60 seconds")
        XCTAssertEqual(app.buttons.matching(identifier: "Discard video").count, 1)
        app.buttons["Discard video"].tap()
        XCTAssertTrue(app.buttons["Take photo"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.images["Snap preview"].exists)
        XCTAssertFalse(app.buttons["Discard video"].exists)
    }

    func testSlideUpDuringHoldReleasesOneClip() {
        let app = camera()
        let start = app.buttons["Take photo"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.7, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -240)),
                    withVelocity: .slow, thenHoldForDuration: 0.3)
        XCTAssertTrue(app.buttons["Discard video"].waitForExistence(timeout: 12))
        XCTAssertFalse(app.images["Snap preview"].exists)
        app.buttons["Discard video"].tap()
        XCTAssertTrue(app.buttons["Take photo"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Recording time"].exists)
    }

    func testBackgroundCancelsFinishingAndDiscardsReview() {
        let app = camera("videoLimit")
        app.buttons["Take photo"].press(forDuration: 0.85)
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.buttons["Take photo"].waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["Discard video"].exists)
        app.launchArguments = ["-mirage-ui", "capture"]
        app.launch()
        snapshot("VideoInterrupted")
        record(app)
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.buttons["Take photo"].waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["Discard video"].exists)
    }

    func testMuteRemovesAudio() {
        let app = camera()
        record(app)
        app.buttons["Mute video"].tap()
        XCTAssertTrue(app.buttons["Unmute video"].exists)
        app.buttons["Loop"].tap()
        XCTAssertTrue(app.buttons["Play once"].exists)
        app.buttons["Play once"].tap()
        XCTAssertTrue(app.buttons["Loop"].exists)
        app.buttons["Save in chat"].tap()
        app.buttons["Choose friend"].tap()
        app.buttons["River"].tap()
        XCTAssertTrue(app.staticTexts["Chat timer · 24 hours"].exists)
        let send = app.buttons["Send"]
        XCTAssertTrue(send.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        XCTAssertTrue((send.value as? String)?.contains("Muted") == true)
        send.tap()
        let saved = app.buttons["Open saved video"]
        XCTAssertTrue(saved.waitForExistence(timeout: 8))
        XCTAssertTrue((saved.value as? String)?.contains("Loop") == true)
        saved.tap()
        XCTAssertTrue(app.buttons["Close"].waitForExistence(timeout: 5))
        app.buttons["Close"].tap()
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        app.buttons["Chat timer"].tap()
        app.buttons["5 minutes"].tap()
        XCTAssertTrue(app.staticTexts["You set the chat timer to 5 minutes"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Saved · 24 hours"].exists, "Saved video keeps its original chat lifetime.")
    }

    func testPhotoAndVideoArrowsWithOpenedSnap() {
        let app = camera("replays")
        app.buttons["Chats"].tap()
        app.buttons["River"].tap()
        app.buttons.matching(identifier: "Open replayable snap").firstMatch.tap()
        app.buttons["Close"].tap()
        app.buttons["Replay"].tap()
        app.buttons["Close"].tap()
        XCTAssertTrue(app.staticTexts["Opened"].waitForExistence(timeout: 5))
        app.buttons["Camera"].tap()
        app.buttons["Take photo"].tap()
        app.buttons["Send"].tap()
        XCTAssertTrue(app.staticTexts["Sent"].waitForExistence(timeout: 5))
        app.buttons["Camera"].tap()
        record(app)
        app.buttons["Send"].tap()
        let sent = app.staticTexts.matching(identifier: "Sent")
        XCTAssertTrue(sent.element(boundBy: 1).waitForExistence(timeout: 8))
        XCTAssertEqual(sent.element(boundBy: 0).value as? String, "Photo")
        XCTAssertEqual(sent.element(boundBy: 1).value as? String, "Video")
        XCTAssertFalse(app.staticTexts["View once"].exists)
        XCTAssertFalse(app.staticTexts["10 s"].exists)
        snapshot("MediaArrows")
    }

    func testChangedAudienceBlocksVideoSend() {
        let app = camera("groupChanging")
        app.buttons["Chats"].tap()
        app.buttons["Lake trip"].tap()
        app.buttons["Camera"].tap()
        record(app)
        app.buttons["Allow one replay"].tap()
        app.buttons["2 recipients"].tap()
        XCTAssertTrue(app.staticTexts["Group members changed"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.buttons["Confirm changes"].isHittable)
        snapshot("VideoRecipients")
        app.navigationBars["Recipients"].buttons["Cancel"].tap()
        let send = app.buttons["Send to Lake trip"]
        XCTAssertFalse(send.isEnabled)
        snapshot("VideoGroupChanged")
        app.buttons["1 recipient"].tap()
        app.buttons["Confirm changes"].tap()
        XCTAssertTrue(send.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        snapshot("VideoGroupReviewed")
        send.tap()
        XCTAssertTrue(app.staticTexts["Sent to 1 of 1"].waitForExistence(timeout: 8))
    }

    func testMissingCapabilityDisablesSend() {
        let app = camera("videoLegacy")
        record(app)
        app.buttons["Choose friend"].tap()
        app.buttons["River"].tap()
        XCTAssertTrue(app.staticTexts["Ask River to update and open Mirage."].waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["Send"].isEnabled)
        XCTAssertTrue(app.buttons["Check again"].isHittable)
        snapshot("VideoUpdate")
        XCTAssertTrue(app.buttons["Discard video"].isHittable)
    }

    func testUploadRetryStaysInConversation() {
        let app = camera("videoRetry")
        record(app)
        app.buttons["Choose friend"].tap()
        app.buttons["River"].tap()
        let send = app.buttons["Send"]
        XCTAssertTrue(send.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        send.tap()
        let paused = app.staticTexts["Upload paused. Mirage will retry automatically."]
        XCTAssertTrue(paused.waitForExistence(timeout: 8))
        snapshot("VideoUploadPaused")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons["Chats"].waitForExistence(timeout: 4))
        XCTAssertFalse(paused.exists)
        XCTAssertFalse(app.staticTexts["Video"].exists)
    }
}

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

    /// A press blocks the test, so a timer looks at the screen while the finger is down.
    private func hold(_ app: XCUIApplication, for seconds: TimeInterval, look: @escaping @MainActor () -> Void) {
        let timer = Timer(timeInterval: 0.25, repeats: true) { _ in MainActor.assumeIsolated(look) }
        RunLoop.main.add(timer, forMode: .common)
        defer { timer.invalidate() }
        app.buttons["Take photo"].press(forDuration: seconds)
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

    func testShutterOnlyWithFlash() {
        let app = camera()
        XCTAssertFalse(app.buttons["Start recording"].exists)
        XCTAssertFalse(app.buttons["Camera settings"].exists)
        let flash = app.buttons["Flash"]
        XCTAssertEqual(flash.value as? String, "Off")
        flash.tap()
        XCTAssertEqual(flash.value as? String, "On")
        snapshot("CameraControls")
        app.buttons["Flip camera"].tap()
        XCTAssertFalse(flash.exists)
        app.buttons["Flip camera"].tap()
        XCTAssertEqual(flash.value as? String, "Off")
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

    func testBothLensesRecord() {
        let app = camera("videoLens")
        record(app)
        app.buttons["Discard video"].tap()
        XCTAssertTrue(app.buttons["Flip camera"].waitForExistence(timeout: 4))
        app.buttons["Flip camera"].tap()
        XCTAssertEqual(app.buttons["Flip camera"].value as? String, "Front")
        record(app)
        snapshot("Video1080")
    }

    func testPhotosRemainAvailableOnALensWithoutVideo() {
        let app = camera("videoPhotoOnly")
        XCTAssertFalse(app.buttons["Start recording"].exists)
        app.buttons["Take photo"].tap()
        XCTAssertTrue(app.images["Snap preview"].waitForExistence(timeout: 5))
        app.buttons["Discard photo"].tap()
        XCTAssertTrue(app.buttons["Take photo"].wait(for: \.isEnabled, toEqual: true, timeout: 4))
        app.buttons["Take photo"].press(forDuration: 0.85)
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 4))
        XCTAssertTrue(alert.staticTexts["This camera can’t record video. Switch cameras or take a photo."].exists)
        alert.buttons.firstMatch.tap()
        app.buttons["Flip camera"].tap()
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

    func testRecordingPassesAMinuteThenCountsDownIntoReview() throws {
        let app = camera("videoLimit")
        let countdown = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Recording ends in'")).firstMatch
        let discard = app.buttons["Discard video"]
        var seen: [String] = []
        var openedWhileHeld = false
        // The finger cannot lift before this, because the press starts later.
        let lift = ContinuousClock.now + .seconds(75)
        hold(app, for: 75) {
            if openedWhileHeld { return }
            if countdown.exists {
                if seen.isEmpty { self.snapshot("RecordingCountdown") }
                seen.append(countdown.label)
            } else if !seen.isEmpty, discard.exists {
                openedWhileHeld = ContinuousClock.now < lift
            }
        }
        XCTAssertTrue(openedWhileHeld, "Recording stops by itself")
        XCTAssertEqual(seen.first, "Recording ends in 30 seconds")
        let values = seen.compactMap { Int($0.filter(\.isNumber)) }
        XCTAssertEqual(values.count, seen.count)
        XCTAssertEqual(values, values.sorted(by: >))
        XCTAssertLessThan(try XCTUnwrap(values.last), 10)
        XCTAssertTrue(discard.exists)
        XCTAssertEqual(app.buttons["Loop"].value as? String, "62 seconds")
        XCTAssertFalse(countdown.exists)
        XCTAssertFalse(app.images["Snap preview"].exists)
    }

    func testLongestClipOpensExactlyOneReviewOnRelease() {
        let app = camera("videoLimit")
        app.buttons["Take photo"].press(forDuration: 0.85)
        XCTAssertTrue(app.buttons["Discard video"].waitForExistence(timeout: 240))
        XCTAssertEqual(app.buttons["Loop"].value as? String, "62 seconds")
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

    /// Slides onto the padlock and lifts.
    private func lock(_ app: XCUIApplication) {
        let shutter = app.buttons["Take photo"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        shutter.press(forDuration: 0.7, thenDragTo: shutter.withOffset(CGVector(dx: -90, dy: -20)),
                      withVelocity: .slow, thenHoldForDuration: 0.2)
        XCTAssertTrue(app.images["Recording locked"].waitForExistence(timeout: 3))
    }

    private func drag(_ app: XCUIApplication, from start: CGVector, by offset: CGVector) {
        let point = app.coordinate(withNormalizedOffset: start)
        point.press(forDuration: 0.05, thenDragTo: point.withOffset(offset))
    }

    func testSlideLeftLocksUntilEndVideo() {
        let app = camera()
        lock(app)
        XCTAssertTrue(app.buttons["End video"].isHittable)
        XCTAssertFalse(app.buttons["Discard video"].waitForExistence(timeout: 2))
        snapshot("RecordingLocked")

        let time = app.otherElements["Recording time"]
        XCTAssertFalse((time.value as? String ?? "").contains("×"))
        drag(app, from: CGVector(dx: 0.5, dy: 0.6), by: CGVector(dx: 20, dy: -160))
        XCTAssertTrue((time.value as? String ?? "").contains("×"), "\(String(describing: time.value))")
        snapshot("RecordingLockedZoom")
        // A swipe must not leave the camera and lose the clip.
        for y in [0.08, 0.3, 0.6, 0.76] {
            for direction in [-1.0, 1] {
                drag(app, from: CGVector(dx: 0.5 - direction * 0.4, dy: y), by: CGVector(dx: direction * 300, dy: 0))
                XCTAssertTrue(app.images["Recording locked"].isHittable, "Swipe \(direction) at \(y)")
            }
        }
        app.buttons["End video"].tap()
        XCTAssertTrue(app.buttons["Discard video"].waitForExistence(timeout: 12))
        XCTAssertFalse(app.images["Recording locked"].exists)
        app.buttons["Discard video"].tap()
        XCTAssertTrue(app.buttons["Take photo"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.images["Snap preview"].exists)
    }

    func testLockedReplyCannotBeSwipedAway() {
        let app = camera()
        app.buttons["Chats"].tap()
        app.buttons["River"].tap()
        app.buttons["Camera"].tap()
        XCTAssertTrue(app.buttons["Take photo"].wait(for: \.isEnabled, toEqual: true, timeout: 8))
        lock(app)
        for start in [0.0, 0.1] {
            drag(app, from: CGVector(dx: start, dy: 0.5), by: CGVector(dx: 320, dy: 0))
            XCTAssertTrue(app.images["Recording locked"].isHittable)
        }
        app.buttons["End video"].tap()
        XCTAssertTrue(app.buttons["Discard video"].waitForExistence(timeout: 12))
        XCTAssertTrue(app.staticTexts["River"].exists)
    }

    func testControlCenterAndNotificationCenterKeepALockedRecordingForReview() {
        let app = camera()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        func swipe(x: Double, from start: Double, to end: Double) {
            springboard.coordinate(withNormalizedOffset: CGVector(dx: x, dy: start)).press(
                forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: x, dy: end)))
        }
        for (name, x) in [("ControlCenter", 0.95), ("NotificationCenter", 0.2)] {
            lock(app)
            swipe(x: x, from: 0, to: 0.9)
            XCTAssertFalse(app.buttons["Discard video"].waitForExistence(timeout: 2), name)
            snapshot("Recording\(name)")
            swipe(x: 0.5, from: 0.995, to: 0.2)
            XCTAssertTrue(app.buttons["Discard video"].waitForExistence(timeout: 8), name)
            XCTAssertTrue(app.buttons["Discard video"].isHittable)
            snapshot("RecordingKept")
            app.buttons["Discard video"].tap()
            XCTAssertTrue(app.buttons["Take photo"].wait(for: \.isEnabled, toEqual: true, timeout: 8))
        }
        // Going home discards it.
        lock(app)
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.buttons["Take photo"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["Discard video"].waitForExistence(timeout: 2))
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

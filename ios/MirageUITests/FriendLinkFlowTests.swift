import XCTest

@MainActor
final class FriendLinkFlowTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private func launch(_ scenario: String, large: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-mirage-ui", scenario]
        if large { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"] }
        app.launch()
        return app
    }

    private func snapshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testOpeningNeverAddsAutomatically() {
        let app = launch("friendOpen")
        let name = app.textFields["Your first name"]
        XCTAssertTrue(name.waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["Send"].exists)
        XCTAssertFalse(app.buttons["Add"].isEnabled)
        XCTAssertFalse(app.staticTexts["Waiting for approval"].exists)
        snapshot("FriendReview")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["Chats"].waitForExistence(timeout: 4))
        app.buttons["Chats"].tap()
        XCTAssertFalse(app.staticTexts["Waiting for approval"].exists)
        XCTAssertFalse(app.buttons["Send photo to River"].exists)

        app.terminate()
        app.launch()
        XCTAssertTrue(name.waitForExistence(timeout: 6))
        name.tap()
        name.typeText("  Fern  ")
        app.buttons["Add"].doubleTap()
        XCTAssertTrue(app.staticTexts["Waiting for approval"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Send"].exists)
        XCTAssertFalse(app.buttons["Add"].exists)
        app.buttons["Back to Chats"].tap()
        XCTAssertTrue(app.staticTexts["Waiting for approval"].waitForExistence(timeout: 4))
        XCTAssertEqual(app.staticTexts.matching(identifier: "Waiting for approval").count, 1)
        XCTAssertFalse(app.buttons["Send photo to River"].exists)
    }

    func testSecondLinkRequiresReviewAndKeepsEditedName() {
        let app = launch("friendReplacement")
        let name = app.textFields["Your first name"]
        XCTAssertTrue(name.waitForExistence(timeout: 6))
        name.tap()
        name.typeText("Fern")
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.buttons["Review new link"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["Add"].exists)
        app.buttons["Review new link"].tap()
        XCTAssertTrue(app.staticTexts["Account · EF3400"].waitForExistence(timeout: 4))
        XCTAssertEqual(name.value as? String, "Fern")
        app.buttons["Add"].tap()
        XCTAssertTrue(app.staticTexts["Waiting for approval"].waitForExistence(timeout: 5))
        app.buttons["Back to Chats"].tap()
        XCTAssertTrue(app.staticTexts["Account · EF3400"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.staticTexts["Account · AB1200"].exists)
    }

    func testInvalidSecondLinkCannotSendToFirstAccount() {
        let app = launch("friendInvalidReplacement")
        let name = app.textFields["Your first name"]
        XCTAssertTrue(name.waitForExistence(timeout: 6))
        name.tap()
        name.typeText("Fern")
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.staticTexts["Link unavailable"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["Add"].exists)
        app.buttons["Back to Chats"].tap()
        XCTAssertTrue(app.buttons["Add a friend"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.staticTexts["Waiting for approval"].exists)
    }

    func testNetworkFailureRetainsNameAndAllowsExplicitRetry() {
        let app = launch("friendRetry")
        let name = app.textFields["Your first name"]
        XCTAssertTrue(name.waitForExistence(timeout: 6))
        name.tap()
        name.typeText("Fern")
        app.buttons["Add"].tap()
        XCTAssertTrue(app.buttons["Try again"].waitForExistence(timeout: 4))
        XCTAssertEqual(name.value as? String, "Fern")
        XCTAssertFalse(app.staticTexts["Link unavailable"].exists)
        app.buttons["Try again"].tap()
        XCTAssertTrue(app.staticTexts["Waiting for approval"].waitForExistence(timeout: 5))
    }

    func testFreshLinkForConnectedAccountOffersExplicitRecovery() {
        let app = launch("friendReconnect")
        XCTAssertTrue(app.staticTexts["Connected"].waitForExistence(timeout: 6))
        XCTAssertFalse(app.staticTexts["Verified"].exists)
        XCTAssertFalse(app.staticTexts["Waiting for approval"].exists)
        app.buttons["Request again"].tap()
        let name = app.textFields["Your first name"]
        XCTAssertTrue(name.waitForExistence(timeout: 4))
        name.tap()
        name.typeText("Fern")
        app.buttons["Add"].tap()
        XCTAssertTrue(app.staticTexts["Waiting for approval"].waitForExistence(timeout: 5))
        app.buttons["Back to Chats"].tap()
        XCTAssertTrue(app.buttons["River"].waitForExistence(timeout: 4))
        XCTAssertEqual(app.buttons["River"].value as? String, "Connected")
    }

    func testApproveOneOfTwoEqualNamesThenCompareInDetails() {
        let app = launch("friendRequests")
        XCTAssertTrue(app.buttons["Chats"].waitForExistence(timeout: 6))
        app.buttons["Chats"].tap()
        XCTAssertTrue(app.staticTexts["Lake trip"].waitForExistence(timeout: 4))
        XCTAssertEqual(app.staticTexts.matching(identifier: "River").count, 2)
        XCTAssertFalse(app.buttons["Send"].exists)
        XCTAssertFalse(app.buttons["Send photo to Friend · AB1200"].exists)
        snapshot("FriendRequests")
        let approve = app.buttons.matching(identifier: "Approve").matching(
            NSPredicate(format: "value == %@", "River · AB1200")).firstMatch
        approve.doubleTap()
        let friend = app.buttons["Friend · AB1200"]
        XCTAssertTrue(friend.waitForExistence(timeout: 6))
        XCTAssertEqual(friend.value as? String, "Connected")
        XCTAssertEqual(app.buttons["Decline"].value as? String, "River · EF3400")
        app.buttons["Decline"].tap()
        XCTAssertTrue(app.buttons["Approve"].waitForNonExistence(timeout: 4))
        XCTAssertFalse(app.buttons["Friend · EF3400"].exists)
        XCTAssertTrue(app.buttons["Send photo to Friend · AB1200"].exists)
        friend.tap()
        XCTAssertTrue(app.buttons["Connected"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["Verified"].exists)
        app.buttons["Connected"].tap()
        XCTAssertTrue(app.buttons["Scan verification code"].waitForExistence(timeout: 4))
        snapshot("FriendDetails")
        app.buttons["Edit local name"].tap()
        let alias = app.alerts.textFields.firstMatch
        alias.tap()
        alias.typeText("River Lee")
        app.alerts.buttons["Save"].tap()
        XCTAssertTrue(app.staticTexts["River Lee"].waitForExistence(timeout: 4))
        app.buttons["Compare safety number"].tap()
        app.buttons["All digits match"].tap()
        XCTAssertTrue(app.staticTexts["Verified"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons["Verified"].waitForExistence(timeout: 4))
        XCTAssertEqual(app.buttons["Verified"].value as? String, "River Lee")
    }

    func testExpiredOrChangedLinkCannotBeAdded() {
        for fixture in ["friendExpired", "friendChanged", "friendSelf"] {
            let app = launch(fixture)
            let unavailable = app.staticTexts["Link unavailable"].waitForExistence(timeout: 6)
            if !unavailable { snapshot("FriendUnavailable") }
            XCTAssertTrue(unavailable, fixture)
            XCTAssertFalse(app.buttons["Add"].exists)
            app.buttons["Back to Chats"].tap()
            XCTAssertTrue(app.buttons["Add a friend"].waitForExistence(timeout: 5))
            XCTAssertFalse(app.buttons["Send photo to River"].exists)
            if fixture == "friendChanged" {
                XCTAssertEqual(app.buttons["River"].value as? String, "Identity changed")
            }
            app.terminate()
        }
    }

    func testFriendLinkCannotEnrollAnAccount() {
        let app = launch("friendUnenrolled")
        XCTAssertTrue(app.alerts["Mirage"].waitForExistence(timeout: 6))
        app.alerts.buttons["OK"].tap()
        XCTAssertTrue(app.buttons["Get started"].waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["Chats"].exists)
        XCTAssertFalse(app.buttons["Add"].exists)
    }

    func testWarmLinkOnAddFriendPreservesPrivateLabelOnCancel() {
        let app = launch("friendWhileAdding")
        XCTAssertTrue(app.buttons["Chats"].waitForExistence(timeout: 6))
        app.buttons["Chats"].tap()
        app.buttons["Add a friend"].tap()
        let label = app.textFields["Label for you (optional)"]
        label.tap()
        label.typeText("Book club")
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.textFields["Your first name"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Waiting for approval"].exists)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["Share a link"].waitForExistence(timeout: 4))
        XCTAssertEqual(label.value as? String, "Book club")
    }

    func testWarmLinkWaitsForViewerToClose() {
        let app = launch("friendViewer")
        XCTAssertTrue(app.buttons["Chats"].waitForExistence(timeout: 6))
        app.buttons["Chats"].tap()
        app.buttons["River"].tap()
        app.images["Saved photo"].tap()
        XCTAssertTrue(app.images["Opened snap"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Add"].exists)
        app.buttons["Close"].tap()
        XCTAssertTrue(app.textFields["Your first name"].waitForExistence(timeout: 4))
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.images["Saved photo"].waitForExistence(timeout: 4))
    }

    func testLinkWaitsForDraftAndAnUnlockedSession() {
        let app = launch("friendDraft")
        XCTAssertTrue(app.images["Snap preview"].waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["Add"].exists)
        app.buttons["Discard photo"].tap()
        XCTAssertTrue(app.textFields["Your first name"].waitForExistence(timeout: 4))
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.buttons["Add"].wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertFalse(app.staticTexts["Waiting for approval"].exists)
    }

    func testManageLinksAndPasteAtLargeType() {
        let app = launch("friendInvites", large: true)
        XCTAssertTrue(app.buttons["Chats"].waitForExistence(timeout: 6))
        app.buttons["Chats"].tap()
        app.buttons["Add a friend"].tap()
        XCTAssertTrue(app.buttons["Share a link"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["Paste link"].exists)
        XCTAssertTrue(app.buttons["Add in person"].exists)
        snapshot("FriendLinksLarge")
        app.swipeUp()
        let cancel = app.buttons["Cancel link"]
        XCTAssertTrue(cancel.isHittable)
        cancel.doubleTap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 4))
        app.swipeDown()
        app.buttons["Paste link"].tap()
        let link = app.textFields["Friend link"]
        link.tap()
        link.typeText("https://wrong.invalid/add#bad")
        app.buttons["Review link"].tap()
        XCTAssertTrue(app.staticTexts["Link unavailable"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["Add"].exists)
    }

    func testConnectedFriendInGroupAndPhotoPickers() {
        let app = launch("groupLinked")
        XCTAssertTrue(app.buttons["Chats"].waitForExistence(timeout: 6))
        app.buttons["Chats"].tap()
        let newGroup = app.buttons["New group"]
        XCTAssertTrue(newGroup.wait(for: \.isHittable, toEqual: true, timeout: 4))
        newGroup.tap()
        // Chats also has a River button, with activity in its accessibility value.
        XCTAssertTrue(app.textFields["Group name"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["River"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["River"].isEnabled)
        XCTAssertEqual(app.buttons["River"].value as? String, "Connected")
        XCTAssertEqual(app.buttons["Maya Chen"].value as? String, "Verified")
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["Moonrise"].tap()
        app.navigationBars.buttons["Moonrise"].tap()
        XCTAssertTrue(app.staticTexts["Connected"].waitForExistence(timeout: 4))
        app.navigationBars.buttons.firstMatch.tap()
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["Camera"].tap()
        app.buttons["Take photo"].tap()
        app.buttons["Choose recipient"].tap()
        XCTAssertTrue(app.buttons["River"].isEnabled)
    }
}

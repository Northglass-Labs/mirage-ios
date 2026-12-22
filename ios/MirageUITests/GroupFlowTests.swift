import XCTest

@MainActor
final class GroupFlowTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private func chats(_ scenario: String, large: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-mirage-ui", scenario]
        if large { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"] }
        app.launch()
        XCTAssertTrue(app.buttons["Chats"].waitForExistence(timeout: 6))
        app.buttons["Chats"].tap()
        XCTAssertTrue(app.buttons["Add a friend"].exists)
        let newGroup = app.buttons["New group"]
        XCTAssertTrue(newGroup.exists)
        XCTAssertEqual(newGroup.label, "New group")
        XCTAssertEqual(newGroup.frame.width, 44, accuracy: 1)
        XCTAssertEqual(newGroup.frame.height, 44, accuracy: 1)
        return app
    }

    private func snapshot(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func details(_ app: XCUIApplication) {
        app.buttons["Moonrise"].tap()
        let title = app.navigationBars.buttons["Moonrise"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        title.tap()
        XCTAssertTrue(app.navigationBars["Group details"].waitForExistence(timeout: 4))
    }

    func testCreateGroup() {
        let app = chats("groupCreator")
        let group = app.buttons["Moonrise"]
        XCTAssertTrue((group.value as? String)?.contains("New message, 1 unread") == true)
        XCTAssertEqual(app.buttons["Chats"].value as? String, "2 unread")
        XCTAssertLessThan(app.buttons["Maya Chen"].frame.minY, group.frame.minY)
        XCTAssertLessThan(group.frame.minY, app.buttons["River"].frame.minY)
        XCTAssertFalse(app.staticTexts["Private test message"].exists)
        XCTAssertFalse(app.images["Saved photo"].exists)
        snapshot("MixedChats")
        app.buttons["New group"].tap()
        let create = app.buttons["Create group"]
        XCTAssertFalse(create.isEnabled)
        XCTAssertFalse(app.buttons["Leo Park"].isEnabled)
        let title = app.textFields["Group name"]
        title.tap()
        title.typeText("Day hike\n")
        app.buttons["Maya Chen"].tap()
        XCTAssertFalse(create.isEnabled)
        app.buttons["River"].tap()
        XCTAssertTrue(create.isEnabled)
        app.buttons["Zoe Kim"].tap()
        XCTAssertFalse(app.buttons["Alex Morgan"].isEnabled)
        XCTAssertTrue(app.staticTexts["4 of 4 people"].exists)
        app.buttons["Zoe Kim"].tap()
        XCTAssertTrue(app.buttons["Zoe Kim"].wait(for: \.isSelected, toEqual: false, timeout: 3))
        XCTAssertTrue(app.buttons["Maya Chen"].isSelected)
        XCTAssertTrue(app.buttons["River"].isSelected)
        XCTAssertTrue(app.buttons["Alex Morgan"].isEnabled)
        let preview = app.staticTexts.matching(NSPredicate(format:
            "label BEGINSWITH 'You, Maya Chen' AND label ENDSWITH 'River' AND NOT label CONTAINS 'Zoe'"))
        XCTAssertEqual(preview.count, 1)
        snapshot("NewGroup")
        create.doubleTap()
        XCTAssertTrue(app.navigationBars.buttons["Day hike"].waitForExistence(timeout: 6))
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertEqual(app.buttons.matching(identifier: "Day hike").count, 1)
    }

    func testFirstGroupAtStandardCapacity() {
        let app = chats("chats")
        app.buttons["New group"].tap()
        let title = app.textFields["Group name"]
        title.tap()
        title.typeText("Lake trip\n")
        app.buttons["Maya Chen"].tap()
        app.buttons["River"].tap()
        XCTAssertTrue(app.staticTexts["3 of 16 people"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["River"].isSelected)
        snapshot("FirstGroup")
        app.buttons["Create group"].tap()
        let details = app.navigationBars.buttons["Lake trip"]
        XCTAssertTrue(details.waitForExistence(timeout: 5))
        details.tap()
        XCTAssertTrue(app.staticTexts["3 members"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Add members"].isEnabled)
        XCTAssertEqual(app.buttons.matching(identifier: "Remove member").count, 2)
        snapshot("FirstGroupMembers")
    }

    func testSameNameFriendsStayDistinctThroughCreationAndAddition() {
        let app = chats("groupNames")
        let first = "River · AB12001A", second = "River · AB12001B"
        app.buttons["New group"].tap()
        let title = app.textFields["Group name"]
        title.tap()
        title.typeText("Riverside\n")
        let rivers = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'River'"))
        XCTAssertEqual(Set(rivers.allElementsBoundByIndex.map(\.label)), [first, second])
        for name in [first, second] {
            XCTAssertEqual(app.buttons[name].value as? String, "Verified")
            XCTAssertFalse(app.buttons[name].isSelected)
        }
        app.buttons["Maya Chen"].tap()
        app.buttons[second].tap()
        XCTAssertTrue(app.buttons[second].wait(for: \.isSelected, toEqual: true, timeout: 3))
        XCTAssertFalse(app.buttons[first].isSelected)
        let preview = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'You,'")).firstMatch
        XCTAssertTrue(preview.label.contains(second))
        XCTAssertFalse(preview.label.contains(first))
        snapshot("DuplicatePicker")
        app.buttons["Create group"].tap()
        let details = app.navigationBars.buttons["Riverside"]
        XCTAssertTrue(details.waitForExistence(timeout: 5))
        details.tap()
        XCTAssertTrue(app.staticTexts[second].waitForExistence(timeout: 4))
        XCTAssertFalse(app.staticTexts[first].exists)
        app.buttons["Add members"].tap()
        XCTAssertTrue(app.buttons[first].exists)
        XCTAssertFalse(app.buttons[second].exists)
        XCTAssertTrue(preview.label.contains(second))
        XCTAssertFalse(preview.label.contains(first))
        app.buttons[first].tap()
        XCTAssertTrue(app.buttons[first].wait(for: \.isSelected, toEqual: true, timeout: 3))
        XCTAssertTrue(preview.label.contains(first))
        XCTAssertTrue(preview.label.contains(second))
        snapshot("DuplicateAddition")
        app.buttons["Add to group"].tap()
        XCTAssertTrue(app.staticTexts["4 members"].waitForExistence(timeout: 5))
        let removals = app.buttons.matching(identifier: "Remove member")
        for name in [first, second] {
            XCTAssertTrue(app.staticTexts[name].exists)
            XCTAssertEqual(removals.matching(NSPredicate(format: "value == %@", name)).count, 1)
        }
        snapshot("DuplicateRoster")
    }

    func testManageMembers() {
        let app = chats("groupCreator")
        details(app)
        XCTAssertFalse(app.buttons["Leave group"].exists)
        app.buttons["Add members"].tap()
        app.buttons["Zoe Kim"].tap()
        app.buttons["Add to group"].tap()
        XCTAssertTrue(app.staticTexts["4 members"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Add members"].isEnabled)
        snapshot("CreatorDetails")
        let remove = app.buttons.matching(identifier: "Remove member")
            .matching(NSPredicate(format: "value == %@", "Zoe Kim")).firstMatch
        remove.tap()
        XCTAssertTrue(app.buttons["Remove Zoe Kim"].exists)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(remove.exists)
        remove.tap()
        app.buttons["Remove Zoe Kim"].tap()
        XCTAssertTrue(remove.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["3 members"].exists)
        app.navigationBars.buttons.firstMatch.tap()
        let message = app.staticTexts["Private test message"]
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts.matching(identifier: "Zoe Kim is no longer in this group.").count, 1)
        XCTAssertLessThan(app.staticTexts["Maya Chen"].frame.minY, message.frame.minY)
        XCTAssertLessThan(message.frame.maxY, app.staticTexts["Zoe Kim is no longer in this group."].frame.minY)
        snapshot("GroupThread")
        app.navigationBars.buttons["Moonrise"].tap()
        app.buttons["Close group"].tap()
        app.buttons["Close for everyone"].tap()
        XCTAssertTrue(app.staticTexts["Archived group"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Remove member"].exists)
        XCTAssertFalse(app.buttons["Add members"].exists)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertFalse(app.buttons["Send message"].isEnabled)
        XCTAssertTrue(app.staticTexts["Private test message"].waitForExistence(timeout: 5))
    }

    func testGroupOnlyVerification() {
        let app = chats("groupMember")
        details(app)
        XCTAssertFalse(app.buttons["Remove member"].exists)
        XCTAssertFalse(app.buttons["Add members"].exists)
        XCTAssertFalse(app.buttons["Close group"].exists)
        XCTAssertTrue(app.buttons["Verify in group"].exists)
        XCTAssertTrue((app.buttons["Verify in group"].value as? String)?.hasPrefix("River · ") == true)
        snapshot("MemberDetails")
        app.buttons["Edit local name"].tap()
        let field = app.alerts.textFields.firstMatch
        field.tap()
        field.typeText(" Lee")
        app.alerts.buttons["Save"].tap()
        let verify = app.buttons["Verify in group"]
        XCTAssertTrue(app.staticTexts["River Lee"].waitForExistence(timeout: 4))
        XCTAssertEqual(verify.value as? String, "River Lee")
        verify.tap()
        XCTAssertTrue(app.buttons["Scan verification code"].exists)
        snapshot("GroupVerification")
        app.buttons["Compare safety number"].tap()
        app.buttons["All digits match"].tap()
        XCTAssertTrue(app.buttons["Resend verification"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Waiting for verification"].exists)
        app.navigationBars.buttons.firstMatch.tap()
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertFalse(app.buttons["River Lee"].exists)
        XCTAssertFalse(app.buttons["Send photo to River Lee"].exists)
        XCTAssertTrue(app.buttons["Send photo to River"].exists)
        details(app)
        app.buttons["Leave group"].tap()
        app.buttons["Leave Moonrise"].tap()
        XCTAssertTrue(app.staticTexts["Archived group"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Verify in group"].exists)
        XCTAssertFalse(app.buttons["Leave group"].exists)
    }

    func testPendingRemovalWhileUnverified() {
        let app = chats("groupOffline")
        details(app)
        XCTAssertTrue(app.buttons["Verify in group"].exists)
        let remove = app.buttons.matching(identifier: "Remove member")
            .matching(NSPredicate(format: "value == %@", "River")).firstMatch
        remove.tap()
        app.buttons["Remove River"].tap()
        XCTAssertTrue(app.staticTexts["Removing…"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Waiting for confirmation to remove River."].waitForExistence(timeout: 4))
        XCTAssertTrue(app.staticTexts["3 members"].exists)
        XCTAssertFalse(app.buttons["Close group"].isEnabled)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertFalse(app.staticTexts["River is no longer in this group."].exists)
        app.navigationBars.buttons["Moonrise"].tap()
        XCTAssertTrue(app.staticTexts["Removing…"].exists)
        snapshot("PendingRemoval")
    }

    func testLargeTypeAndDeniedCamera() {
        let app = chats("denied", large: true)
        XCTAssertTrue(app.buttons["New group"].isHittable)
        XCTAssertTrue(app.buttons["Add a friend"].isHittable)
        snapshot("LargeTypeChats")
        app.buttons["New group"].tap()
        XCTAssertFalse(app.buttons["Create group"].isEnabled)
        XCTAssertTrue(app.textFields["Group name"].isHittable)
        snapshot("LargeTypePicker")
    }

    private func lake(_ scenario: String = "groupLake") -> XCUIApplication {
        let app = chats(scenario)
        app.buttons["Lake trip"].tap()
        XCTAssertTrue(app.navigationBars.buttons["Lake trip"].waitForExistence(timeout: 4))
        return app
    }

    func testGroupCameraReply() {
        let app = lake()
        let field = app.descendants(matching: .any)["Message"]
        field.tap()
        field.typeText("Save me a spot")
        app.buttons["Camera"].tap()
        XCTAssertTrue(app.staticTexts["To Lake trip"].waitForExistence(timeout: 4))
        app.buttons["Take photo"].tap()
        XCTAssertTrue(app.images["Snap preview"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["Send to Lake trip"].exists)
        XCTAssertTrue(app.buttons["View once"].isSelected)
        XCTAssertEqual(app.buttons["Timer"].value as? String, "10 s")
        snapshot("CameraReply")
        app.buttons["2 recipients"].tap()
        XCTAssertTrue(app.staticTexts["Maya Chen"].exists)
        XCTAssertTrue(app.staticTexts["River"].exists)
        XCTAssertFalse(app.staticTexts["You"].exists)
        snapshot("Recipients")
        app.buttons["Done"].tap()
        app.buttons["Send to Lake trip"].tap()
        XCTAssertTrue(app.staticTexts["Sent to 2 of 2"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars.buttons["Lake trip"].exists)
        XCTAssertFalse(app.staticTexts["View once"].exists)
        XCTAssertEqual(field.value as? String, "Save me a spot")
        app.buttons["Send message"].doubleTap()
        XCTAssertTrue(app.staticTexts["Save me a spot"].waitForExistence(timeout: 4))
        XCTAssertEqual(app.staticTexts.matching(identifier: "Save me a spot").count, 1)
        XCTAssertFalse(app.buttons["Send message"].isEnabled)
        snapshot("GroupReplies")
    }

    func testGroupInCameraPicker() {
        let app = chats("groupLake")
        app.buttons["Camera"].tap()
        app.buttons["Take photo"].tap()
        app.buttons["Choose recipient"].tap()
        XCTAssertTrue(app.buttons["Maya Chen"].exists)
        XCTAssertFalse(app.buttons["Leo Park"].exists)
        snapshot("RecipientPicker")
        app.buttons["Lake trip"].tap()
        app.buttons["Save in chat"].tap()
        XCTAssertFalse(app.buttons["Timer"].exists)
        XCTAssertTrue(app.staticTexts["Chat timer · 24 hours"].exists)
        XCTAssertTrue(app.buttons["2 recipients"].exists)
        snapshot("SavedPhoto")
        app.buttons["Send to Lake trip"].tap()
        XCTAssertTrue(app.images["Saved photo"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.navigationBars.buttons["Lake trip"].exists)
        XCTAssertFalse(app.staticTexts["Unlimited viewing time"].exists)
    }

    func testAudienceChangedDuringReview() {
        let app = lake("groupChanging")
        let field = app.descendants(matching: .any)["Message"]
        field.tap()
        field.typeText("Still there?")
        app.buttons["Camera"].tap()
        app.buttons["Take photo"].tap()
        app.buttons["Allow one replay"].tap()
        app.buttons["2 recipients"].tap()
        XCTAssertTrue(app.staticTexts["Group members changed"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["Group members changed"].exists)
        XCTAssertTrue(app.staticTexts["Maya Chen"].exists)
        XCTAssertFalse(app.staticTexts["River"].exists)
        snapshot("NewRecipients")
        app.navigationBars["Recipients"].buttons["Cancel"].tap()
        XCTAssertFalse(app.buttons["Send to Lake trip"].isEnabled)
        XCTAssertTrue(app.images["Snap preview"].exists)
        XCTAssertTrue(app.buttons["Allow one replay"].isSelected)
        snapshot("ChangedReview")
        app.buttons["1 recipient"].tap()
        app.buttons["Confirm changes"].tap()
        XCTAssertFalse(app.staticTexts["Sent to 1 of 1"].exists)
        app.buttons["Send to Lake trip"].tap()
        XCTAssertTrue(app.staticTexts["Sent to 1 of 1"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["One replay"].exists)
        XCTAssertEqual(field.value as? String, "Still there?")
        XCTAssertFalse(app.buttons["Send message"].isEnabled)
        app.buttons["1 recipient"].tap()
        app.buttons["Confirm changes"].tap()
        XCTAssertTrue(app.buttons["Send message"].isEnabled)
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.staticTexts["Still there?"].waitForExistence(timeout: 4))
    }

    func testGroupTimerChangeWhileTyping() {
        let app = lake()
        let timer = app.buttons["Chat timer"]
        XCTAssertEqual(timer.value as? String, "24 hours")
        let field = app.descendants(matching: .any)["Message"]
        field.tap()
        field.typeText("Bring a jacket")
        timer.tap()
        for choice in ["5 minutes", "1 hour", "24 hours", "7 days", "14 days", "30 days", "No deletion"] {
            XCTAssertTrue(app.buttons[choice].isEnabled)
        }
        XCTAssertTrue(app.buttons["24 hours"].isSelected)
        snapshot("GroupTimer")
        app.buttons["7 days"].tap()
        XCTAssertTrue(app.staticTexts["Chat timer changed"].waitForExistence(timeout: 6))
        XCTAssertEqual(timer.value as? String, "7 days")
        XCTAssertEqual(field.value as? String, "Bring a jacket")
        XCTAssertFalse(app.buttons["Send message"].isEnabled)
        snapshot("ChangedTimer")
        app.buttons["2 recipients"].tap()
        XCTAssertTrue(app.staticTexts["Chat timer · 7 days"].exists)
        app.buttons["Confirm changes"].tap()
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.staticTexts["Sent to 2 of 2"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Bring a jacket"].exists)
        XCTAssertTrue(app.staticTexts["24 hours"].exists)
        for duration in ["5 minutes", "1 hour", "14 days", "30 days", "No deletion", "24 hours"] {
            timer.tap()
            let option = app.buttons[duration]
            XCTAssertFalse(option.isSelected)
            option.tap()
            let value = NSPredicate(format: "value == %@", duration)
            XCTAssertTrue(app.buttons.matching(identifier: "Chat timer").matching(value).firstMatch
                .waitForExistence(timeout: 5))
        }
    }

    func testGroupMediaAndInterruption() {
        let app = lake("groupMedia")
        let saved = app.images["Saved photo"]
        XCTAssertTrue(saved.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(app.staticTexts["Unlimited viewing time"].exists)
        let timed = app.buttons["Open saved photo"]
        XCTAssertEqual(timed.value as? String, "3 seconds")
        XCTAssertTrue(app.staticTexts["River"].exists)
        XCTAssertTrue(app.staticTexts["Maya Chen"].exists)
        snapshot("GroupMedia")
        app.buttons["Open replayable snap"].tap()
        app.buttons["Close"].tap()
        timed.tap()
        XCTAssertTrue(app.images["Opened snap"].waitForExistence(timeout: 4))
        app.buttons["Close"].tap()
        XCTAssertTrue(app.buttons["Replay"].exists)
        app.buttons["Replay"].tap()
        app.buttons["Close"].tap()
        XCTAssertFalse(app.buttons["Replay"].exists)
        XCTAssertTrue(timed.isEnabled)
        app.buttons["Camera"].tap()
        app.buttons["Take photo"].tap()
        XCTAssertTrue(app.images["Snap preview"].waitForExistence(timeout: 4))
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.buttons["Take photo"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.images["Snap preview"].exists)
        XCTAssertFalse(saved.exists)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
    }

    func testPartialFailureAndRetake() {
        let app = lake("groupFail")
        let field = app.descendants(matching: .any)["Message"]
        field.tap()
        field.typeText("Packing now")
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.staticTexts["Sent to 1 of 2 · 1 failed"].waitForExistence(timeout: 5))
        app.buttons["Camera"].tap()
        app.buttons["Take photo"].tap()
        app.buttons["Send to Lake trip"].tap()
        XCTAssertTrue(app.staticTexts["Take a new photo to try again."].waitForExistence(timeout: 5))
        XCTAssertFalse(app.images["Saved photo"].exists)
        snapshot("PartialFailure")
    }

    func testArchivedThread() {
        let app = chats("groupCreator")
        details(app)
        app.buttons["Close group"].tap()
        app.buttons["Close for everyone"].tap()
        XCTAssertTrue(app.staticTexts["Archived group"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Private test message"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Send message"].exists)
        XCTAssertFalse(app.buttons["Send message"].isEnabled)
        XCTAssertFalse(app.buttons["Camera"].isEnabled)
        XCTAssertFalse(app.buttons["Chat timer"].isEnabled)
    }

    func testLargeGroupReview() {
        let title = "The long weekend at the lake with friends and family"
        let app = chats("groupLong", large: true)
        app.buttons[title].tap()
        XCTAssertTrue(app.buttons["Chat timer"].waitForExistence(timeout: 4))
        snapshot("LargeThread")
        let name = app.navigationBars.buttons[title]
        XCTAssertGreaterThan(name.frame.minX, app.navigationBars.buttons.firstMatch.frame.maxX)
        XCTAssertLessThan(name.frame.maxX, app.frame.width)
        XCTAssertLessThan(app.buttons["Chat timer"].frame.minY - app.buttons["3 recipients"].frame.maxY, 24)
        app.buttons["Camera"].tap()
        app.buttons["Take photo"].tap()
        XCTAssertTrue(app.images["Snap preview"].waitForExistence(timeout: 4))
        snapshot("LargeReview")
        app.buttons["3 recipients"].tap()
        for name in ["River · AB12001A", "River · AB12001B", "Maya Chen"] {
            XCTAssertTrue(app.staticTexts[name].exists)
        }
        XCTAssertTrue(app.staticTexts[title].exists)
        snapshot("LargeRecipients")
    }
}

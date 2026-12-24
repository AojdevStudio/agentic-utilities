import XCTest

/// User journeys against the Debug-only fake boundaries in `UITestHarness`. Placeholder data only.
/// These prove view behavior. They do not prove a live Bitwarden connection.
@MainActor final class HushUITests: XCTestCase {
    private lazy var app = XCUIApplication()

    /// The longest wait for something that must appear. A shared CI runner can take ten seconds for one
    /// query, and a wait ends as soon as the element shows, so a passing run does not get slower.
    private let patience: TimeInterval = 20

    private func launch(_ scenario: String) {
        continueAfterFailure = false
        app.launchEnvironment["HUSH_UI_TEST_SCENARIO"] = scenario
        app.launch()
    }

    private func element(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func rows() -> XCUIElementQuery {
        app.descendants(matching: .any).matching(identifier: "secret-row")
    }

    /// The device prompt shows by itself, so the vault opens without a tap.
    private func unlock() {
        XCTAssertTrue(app.buttons["add-button"].waitForExistence(timeout: patience))
    }

    /// Connect, search, and open two secrets that share a key. Each opens its own masked detail.
    func testConnectSearchAndOpenSecretsThatShareAKey() {
        launch("fresh")
        let token = app.secureTextFields["token-field"]
        XCTAssertTrue(token.waitForExistence(timeout: patience))
        token.tap()
        token.typeText("placeholder-token")
        app.buttons["connect-button"].tap()
        XCTAssertTrue(app.buttons["add-button"].waitForExistence(timeout: patience))

        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText("example_token")
        XCTAssertEqual(element("list-status").label, "3 secrets")

        rows().element(boundBy: 0).tap()
        XCTAssertTrue(element("detail-value-masked").waitForExistence(timeout: patience))
        XCTAssertFalse(app.staticTexts["placeholder-one"].exists)
        XCTAssertFalse(app.staticTexts["placeholder-two"].exists)
        let firstID = element("detail-id").label

        element("reveal-button").tap()
        XCTAssertTrue(element("detail-value").waitForExistence(timeout: patience))
        let firstValue = element("detail-value").label

        if app.navigationBars.buttons.element(boundBy: 0).exists, !app.buttons["add-button"].isHittable {
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }
        rows().element(boundBy: 1).tap()
        XCTAssertTrue(element("detail-value-masked").waitForExistence(timeout: patience))
        XCTAssertNotEqual(element("detail-id").label, firstID)
        element("reveal-button").tap()
        XCTAssertTrue(element("detail-value").waitForExistence(timeout: patience))
        XCTAssertNotEqual(element("detail-value").label, firstValue)
    }

    /// In a regular width window the list and the detail sit side by side, tall or wide. The list is
    /// never hidden and never covers the detail. Portrait on an open iPhone Duo is the
    /// narrowest full-screen window with regular width. XCTest cannot rotate an open Duo (iOS 27.2), so
    /// there this checks only the pose the simulator is in. Run it once per pose.
    func testListAndDetailShareARegularWidthWindow() throws {
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        launch("saved")
        unlock()
        // Only the compact layout has this menu. It appears with the list, so check it first.
        if app.buttons["project-filter"].waitForExistence(timeout: 3) {
            throw XCTSkip("Compact width shows one column.")
        }
        let placeholder = app.staticTexts["No secret selected"]
        XCTAssertTrue(placeholder.waitForExistence(timeout: patience))
        let window = app.windows.firstMatch
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            let wasTall = window.frame.height > window.frame.width
            XCUIDevice.shared.orientation = orientation
            if wasTall != orientation.isPortrait {
                let turned = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    MainActor.assumeIsolated { (window.frame.height > window.frame.width) != wasTall }
                }, object: nil)
                _ = XCTWaiter().wait(for: [turned], timeout: 4)
            }
            let shape = window.frame.height > window.frame.width ? "tall" : "wide"
            let row = rows().element(boundBy: 0)
            XCTAssertTrue(row.waitForExistence(timeout: patience), "the list is hidden in a \(shape) window")
            attachScreenshot("columns-\(shape)")
            XCTAssertTrue(row.isHittable, "the list is off screen in a \(shape) window")
            // An overlaid list dims the detail, so its content takes no taps.
            XCTAssertTrue(placeholder.isHittable, "the detail is covered in a \(shape) window")
            XCTAssertGreaterThanOrEqual(placeholder.frame.minX, row.frame.maxX, "the list covers the detail in a \(shape) window")
        }
    }

    /// At a large text size the Value label stays whole. The actions sit beside it in a wide column and
    /// below it in a narrow one, and never cover it.
    func testValueLabelStaysWholeAtLargeText() {
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityM"]
        launch("saved")
        unlock()
        rows().element(boundBy: 0).tap()
        let reveal = element("reveal-button")
        XCTAssertTrue(reveal.waitForExistence(timeout: patience))
        let label = app.staticTexts["Value"].frame
        attachScreenshot("value-large-text")
        XCTAssertGreaterThan(label.width, label.height, "the label wraps inside the word")
        for action in [reveal, element("copy-button")] {
            XCTAssertTrue(action.isHittable)
            XCTAssertFalse(action.frame.intersects(label), "an action covers the label")
        }
    }

    /// A cancelled prompt leaves the Unlock button and does not come back by itself.
    func testCancelledPromptLeavesTheUnlockButton() {
        launch("cancelledUnlock")
        let button = app.buttons["unlock-button"]
        XCTAssertTrue(button.waitForExistence(timeout: patience))
        XCTAssertFalse(app.buttons["add-button"].waitForExistence(timeout: 2))
        button.tap()
        unlock()
    }

    /// Going to the background locks and clears the revealed value. The return needs a new device
    /// prompt. It is cancelled here, so the lock screen shows.
    func testBackgroundLocksAndClearsTheOpenSecret() {
        launch("cancelledReturn")
        unlock()
        rows().element(boundBy: 0).tap()
        XCTAssertTrue(element("reveal-button").waitForExistence(timeout: patience))
        element("reveal-button").tap()
        XCTAssertTrue(element("detail-value").waitForExistence(timeout: patience))

        XCUIDevice.shared.press(.home)
        app.activate()

        XCTAssertTrue(app.buttons["unlock-button"].waitForExistence(timeout: patience))
        XCTAssertFalse(app.buttons["add-button"].exists)
        XCTAssertFalse(element("detail-value").exists)
        XCTAssertFalse(element("detail-value-masked").exists)
    }

    /// Copy, leave for the Home Screen, and come back. The background lock must leave the copy, so
    /// the system Paste menu pastes it at once.
    func testCopiedValueSurvivesLeavingTheAppAndPastes() {
        launch("saved")
        unlock()
        rows().element(boundBy: 0).tap()
        XCTAssertTrue(element("reveal-button").waitForExistence(timeout: patience))
        element("reveal-button").tap()
        XCTAssertTrue(element("detail-value").waitForExistence(timeout: patience))
        let copied = element("detail-value").label
        element("copy-button").tap()
        XCTAssertTrue(element("copied-status").waitForExistence(timeout: patience))

        leaveForTheHomeScreen()
        app.activate()
        XCTAssertTrue(element("detail-value-masked").waitForExistence(timeout: patience), "the open secret did not come back masked")
        if !app.buttons["add-button"].exists { app.navigationBars.buttons.firstMatch.tap() }
        unlock()
        app.buttons["add-button"].tap()
        let key = app.textFields["draft-key"]
        XCTAssertTrue(key.waitForExistence(timeout: patience))
        key.tap()
        key.press(forDuration: 1.2)
        let paste = app.menuItems["Paste"]
        XCTAssertTrue(paste.waitForExistence(timeout: patience), "the pasteboard is empty after leaving Hush")
        paste.tap()
        XCTAssertEqual(key.value as? String, copied)
    }

    /// Leave in the middle of an add. The lock screen shows none of it, and the unlock brings all of it back.
    func testLeavingWhileAddingKeepsTheForm() {
        launch("cancelledReturn")
        unlock()
        app.buttons["add-button"].tap()
        chooseProject("Example Beta")
        let key = app.textFields["draft-key"]
        key.tap()
        key.typeText("HALF_TYPED")
        let value = app.secureTextFields["draft-value"]
        value.tap()
        value.typeText("placeholder-half")
        let masked = value.value as? String
        let note = element("draft-note")
        note.tap()
        note.typeText("half a note")

        leaveForTheHomeScreen()
        app.activate()

        XCTAssertTrue(app.buttons["unlock-button"].waitForExistence(timeout: patience))
        XCTAssertFalse(key.exists)
        XCTAssertFalse(value.exists)
        let typed = NSPredicate(format: "label CONTAINS 'HALF_TYPED' OR value CONTAINS 'HALF_TYPED'")
        XCTAssertEqual(app.descendants(matching: .any).matching(typed).count, 0, "the draft is reachable while locked")
        attachScreenshot("locked-mid-add")

        app.buttons["unlock-button"].tap()
        XCTAssertTrue(key.waitForExistence(timeout: patience), "the form did not come back")
        XCTAssertEqual(key.value as? String, "HALF_TYPED")
        XCTAssertEqual(value.value as? String, masked)
        XCTAssertEqual(note.value as? String, "half a note")
        XCTAssertTrue(app.buttons["draft-project"].label.contains("Example Beta"))
        attachScreenshot("form-is-back")

        app.buttons["draft-save"].tap()
        XCTAssertTrue(element("detail-value-masked").waitForExistence(timeout: patience))
        XCTAssertTrue(element("detail-key").label.contains("HALF_TYPED"))
    }

    /// Empty save marks the field and keeps the draft. A good save opens the new secret, masked.
    func testAddValidatesThenOpensTheNewSecret() {
        launch("saved")
        unlock()
        app.buttons["add-button"].tap()
        let save = app.buttons["draft-save"]
        XCTAssertTrue(save.waitForExistence(timeout: patience))
        save.tap()
        XCTAssertTrue(element("draft-error").waitForExistence(timeout: patience))

        chooseProject("Example Beta")
        let key = app.textFields["draft-key"]
        key.tap()
        key.typeText("NEW_PLACEHOLDER")
        save.tap()
        XCTAssertEqual(element("draft-error").label, "Enter a value.")
        XCTAssertEqual(app.textFields["draft-key"].value as? String, "NEW_PLACEHOLDER")

        let value = app.secureTextFields["draft-value"]
        value.tap()
        value.typeText("placeholder-new")
        save.tap()

        XCTAssertTrue(element("detail-value-masked").waitForExistence(timeout: patience))
        XCTAssertTrue(element("detail-key").label.contains("NEW_PLACEHOLDER"))
        XCTAssertFalse(app.staticTexts["placeholder-new"].exists)
    }

    /// A lost create reply is never retried. The user refreshes, sees the candidate, and marks it reviewed.
    func testLostCreateReplyNeedsReviewInsteadOfRetry() {
        launch("lostCreateReply")
        unlock()
        app.buttons["add-button"].tap()
        chooseProject("Example Alpha")
        let key = app.textFields["draft-key"]
        key.tap()
        key.typeText("LOST_PLACEHOLDER")
        let value = app.secureTextFields["draft-value"]
        value.tap()
        value.typeText("placeholder-lost")
        app.buttons["draft-save"].tap()

        XCTAssertTrue(element("pending-summary").waitForExistence(timeout: patience))
        XCTAssertFalse(app.buttons["add-button"].isEnabled)
        XCTAssertFalse(element("pending-acknowledge").exists)

        element("pending-refresh").tap()
        XCTAssertTrue(element("pending-acknowledge").waitForExistence(timeout: patience))
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "pending-candidate").count, 1)

        element("pending-acknowledge").tap()
        XCTAssertTrue(element("pending-summary").waitForNonExistence(timeout: patience))
        XCTAssertTrue(app.buttons["add-button"].isEnabled)
    }

    /// Settings shows the live vault region even when the connect default differs.
    func testSettingsShowsLiveRegionInsteadOfConnectDefault() {
        app.launchArguments = ["-connection.region", "eu"]
        launch("saved")
        unlock()
        app.buttons["settings-button"].tap()

        let region = element("settings-region")
        XCTAssertTrue(region.waitForExistence(timeout: patience))
        XCTAssertTrue(region.label.contains("United States"))
        XCTAssertFalse(region.label.contains("Europe"))
    }

    /// Settings shows the live vault region, opens the bundled notices, and Lock now returns to the lock screen.
    func testSettingsShowsRegionNoticesAndLocks() {
        launch("fresh")
        let token = app.secureTextFields["token-field"]
        XCTAssertTrue(token.waitForExistence(timeout: patience))
        token.tap()
        token.typeText("placeholder-token")
        app.buttons["connect-button"].tap()
        XCTAssertTrue(app.buttons["settings-button"].waitForExistence(timeout: patience))

        XCTAssertEqual(element("list-status").label, "4 secrets")
        attachScreenshot("catalog-count")
        app.buttons["settings-button"].tap()
        XCTAssertTrue(element("settings-region").waitForExistence(timeout: patience))
        XCTAssertTrue(element("settings-region").label.contains("United States"))

        XCTAssertEqual(element("settings-notices").label, "Third-party notices")
        attachScreenshot("settings-label")
        element("settings-notices").tap()
        let notices = app.textViews["notices-text"]
        XCTAssertTrue(notices.waitForExistence(timeout: patience))
        let firstPage = notices.value as? String ?? ""
        XCTAssertTrue(firstPage.hasPrefix("Hush third-party notices"))
        XCTAssertLessThanOrEqual(firstPage.count, 8_192)
        XCTAssertTrue(firstPage.contains("Apache License"))
        XCTAssertFalse(app.buttons["notices-previous"].isEnabled)
        attachScreenshot("notices-first-page")

        app.buttons["notices-next"].tap()
        let secondPage = notices.value as? String ?? ""
        XCTAssertFalse(secondPage.isEmpty)
        XCTAssertLessThanOrEqual(secondPage.count, 8_192)
        XCTAssertNotEqual(secondPage, firstPage)
        XCTAssertTrue(app.buttons["notices-previous"].isEnabled)
        app.buttons["notices-previous"].tap()
        XCTAssertEqual(notices.value as? String, firstPage)
        app.navigationBars["Third-party notices"].buttons.firstMatch.tap()
        XCTAssertTrue(element("settings-region").waitForExistence(timeout: patience))

        element("settings-lock").tap()
        XCTAssertTrue(app.buttons["unlock-button"].waitForExistence(timeout: patience))
    }

    private func leaveForTheHomeScreen() {
        XCUIDevice.shared.press(.home)
        let backgroundStates = [XCUIApplication.State.runningBackground, .runningBackgroundSuspended].map(\.rawValue)
        let inBackground = XCTNSPredicateExpectation(predicate: NSPredicate(format: "state IN %@", backgroundStates), object: app)
        XCTAssertEqual(XCTWaiter().wait(for: [inBackground], timeout: patience), .completed)
    }

    private func attachScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func chooseProject(_ name: String) {
        let picker = app.buttons["draft-project"]
        XCTAssertTrue(picker.waitForExistence(timeout: patience))
        picker.tap()
        let option = app.buttons[name]
        XCTAssertTrue(option.waitForExistence(timeout: patience))
        option.tap()
    }
}

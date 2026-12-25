import XCTest

/// User journeys against the Debug-only fake boundaries in `UITestHarness`. Placeholder data only.
/// These prove view behavior. They do not prove a live Bitwarden connection.
@MainActor final class HushUITests: XCTestCase {
    private lazy var app = XCUIApplication()

    /// The longest wait for something that must appear. A shared CI runner can stand still for most
    /// of a minute, and a wait ends as soon as the element shows, so a passing run does not get slower.
    private let patience: TimeInterval = 60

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
        XCTAssertTrue(element("open-bitwarden").exists)
        attachScreenshot("connect-steps")
        type("placeholder-token", into: token)
        app.buttons["connect-button"].tap()
        XCTAssertTrue(app.buttons["add-button"].waitForExistence(timeout: patience))

        let search = app.searchFields.firstMatch
        type("example_token", into: search)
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
        type("HALF_TYPED", into: key)
        let value = element("draft-value")
        type("placeholder-half", into: value)
        let note = element("draft-note")
        type("half a note", into: note)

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
        XCTAssertEqual(value.value as? String, "placeholder-half")
        XCTAssertEqual(note.value as? String, "half a note")
        XCTAssertTrue(app.buttons["draft-project"].label.contains("Example Beta"))
        attachScreenshot("form-is-back")

        app.buttons["draft-save"].tap()
        XCTAssertTrue(element("detail-value-masked").waitForExistence(timeout: patience))
        XCTAssertTrue(element("detail-key").label.contains("HALF_TYPED"))
    }

    /// Change a note without touching the value, replace a value from the list, then delete.
    func testEditAndDeleteASecret() {
        launch("saved")
        unlock()
        row("SAMPLE_URL").tap()
        XCTAssertTrue(app.buttons["edit-button"].waitForExistence(timeout: patience))
        tapWhenEnabled(app.buttons["edit-button"])
        let note = element("edit-note")
        XCTAssertTrue(note.waitForExistence(timeout: patience))
        XCTAssertFalse(app.buttons["edit-save"].isEnabled, "nothing changed yet")
        XCTAssertFalse(app.textViews["edit-value"].exists)
        type("edited note", into: note)
        attachScreenshot("edit-form")
        app.buttons["edit-save"].tap()
        XCTAssertTrue(element("detail-note").waitForExistence(timeout: patience))
        XCTAssertEqual(element("detail-note").label, "edited note")
        element("reveal-button").tap()
        XCTAssertEqual(element("detail-value").label, "placeholder-four")

        backToTheList()
        row("SAMPLE_URL").swipeLeft()
        app.buttons["Edit"].firstMatch.tap()
        XCTAssertTrue(app.buttons["edit-replace-value"].waitForExistence(timeout: patience))
        app.buttons["edit-replace-value"].tap()
        let value = app.textViews["edit-value"]
        XCTAssertTrue(value.waitForExistence(timeout: patience))
        type("--placeholder \"new\"--\nsecond line", into: value)
        attachScreenshot("edit-value")
        app.buttons["edit-save"].tap()
        XCTAssertTrue(element("detail-value-masked").waitForExistence(timeout: patience))
        element("reveal-button").tap()
        XCTAssertEqual(element("detail-value").label, "--placeholder \"new\"--\nsecond line", "the value changed on its way")

        let delete = app.buttons["delete-button"]
        if !delete.isHittable { app.swipeUp() }
        delete.tap()
        let question = app.alerts["Delete SAMPLE_URL?"]
        XCTAssertTrue(question.waitForExistence(timeout: patience))
        XCTAssertTrue(question.staticTexts.element(boundBy: 1).label.contains("Example Beta"))
        attachScreenshot("delete-question")
        question.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(delete.waitForExistence(timeout: patience))
        delete.tap()
        question.buttons["Delete"].firstMatch.tap()
        XCTAssertTrue(delete.waitForNonExistence(timeout: patience))
        XCTAssertTrue(app.buttons["add-button"].waitForExistence(timeout: patience))
        XCTAssertFalse(row("SAMPLE_URL").exists)
        XCTAssertEqual(element("list-status").label, "3 secrets")
    }

    /// The note changed elsewhere. Leave in the middle, come back, and save over the newer version.
    func testAnEditSurvivesLeavingAndANewerVersion() {
        launch("changedElsewhere")
        unlock()
        row("SAMPLE_URL").tap()
        tapWhenEnabled(app.buttons["edit-button"])
        let key = app.textFields["edit-key"]
        XCTAssertTrue(key.waitForExistence(timeout: patience))
        type("_MINE", into: key)
        let typed = key.value as? String

        leaveForTheHomeScreen()
        app.activate()
        XCTAssertTrue(key.waitForExistence(timeout: patience), "the edit did not come back")
        XCTAssertEqual(key.value as? String, typed)

        tapWhenEnabled(app.buttons["edit-save"])
        XCTAssertTrue(element("edit-notice").waitForExistence(timeout: patience))
        XCTAssertEqual(key.value as? String, typed)
        XCTAssertEqual(element("edit-note").value as? String, "note from someone else")
        attachScreenshot("newer-version")
        tapWhenEnabled(app.buttons["edit-save"])
        XCTAssertTrue(element("detail-note").waitForExistence(timeout: patience))
        XCTAssertTrue(element("detail-key").label.hasSuffix(typed ?? "missing"))
        XCTAssertEqual(element("detail-note").label, "note from someone else")
    }

    /// The reply of a rename is lost. The form waits, a check finds the save, and the list has the new name.
    func testALostReplyIsCheckedAndNotSentAgain() {
        launch("lostWriteReply")
        unlock()
        row("SAMPLE_URL").tap()
        tapWhenEnabled(app.buttons["edit-button"])
        let key = app.textFields["edit-key"]
        XCTAssertTrue(key.waitForExistence(timeout: patience))
        type("_NEW", into: key)
        app.buttons["edit-save"].tap()
        let check = app.buttons["edit-check"]
        XCTAssertTrue(check.waitForExistence(timeout: patience))
        XCTAssertFalse(key.isEnabled, "the form can drift from what was sent")
        XCTAssertFalse(app.buttons["edit-save"].isEnabled)
        attachScreenshot("unconfirmed-edit")
        check.tap()
        XCTAssertTrue(element("detail-key").waitForExistence(timeout: patience))
        XCTAssertTrue(check.waitForNonExistence(timeout: patience))
        backToTheList()
        XCTAssertTrue(rows().matching(NSPredicate(format: "label CONTAINS '_NEW'")).firstMatch.waitForExistence(timeout: patience))
    }

    /// A read-only token cannot change or delete. Hush says why, and nothing is lost.
    func testAReadOnlyTokenSaysWhy() {
        launch("readOnly")
        unlock()
        row("SAMPLE_URL").tap()
        tapWhenEnabled(app.buttons["edit-button"])
        let note = element("edit-note")
        XCTAssertTrue(note.waitForExistence(timeout: patience))
        type("mine", into: note)
        app.buttons["edit-save"].tap()
        XCTAssertTrue(element("failure-message").waitForExistence(timeout: patience))
        XCTAssertEqual(note.value as? String, "mine")
        attachScreenshot("read-only-edit")
        app.buttons["edit-cancel"].tap()
        throwAway()

        let delete = app.buttons["delete-button"]
        XCTAssertTrue(delete.waitForExistence(timeout: patience))
        if !delete.isHittable { app.swipeUp() }
        delete.tap()
        app.alerts["Delete SAMPLE_URL?"].buttons["Delete"].firstMatch.tap()
        let problem = app.alerts["SAMPLE_URL was not deleted"]
        XCTAssertTrue(problem.waitForExistence(timeout: patience))
        problem.buttons["OK"].firstMatch.tap()
        XCTAssertTrue(delete.exists)
    }

    /// The value box keeps line breaks, hides the text, and makes a value. Cancel asks first.
    func testTheValueBoxAndTheDiscardQuestion() {
        launch("saved")
        unlock()
        app.buttons["add-button"].tap()
        let value = element("draft-value")
        XCTAssertTrue(value.waitForExistence(timeout: patience))
        type("line-one\nline-two", into: value)
        XCTAssertEqual(value.value as? String, "line-one\nline-two")

        app.buttons["draft-value-hide"].tap()
        XCTAssertTrue(element("draft-value-hidden").waitForExistence(timeout: patience))
        XCTAssertEqual(element("draft-value-hidden").label, "Hidden, 17 characters on 2 lines")
        XCTAssertFalse(value.exists)
        app.buttons["draft-value-hide"].tap()
        XCTAssertTrue(value.waitForExistence(timeout: patience))

        app.buttons["draft-value-generate"].tap()
        let replace = app.buttons["generate-confirm"].firstMatch
        XCTAssertTrue(replace.waitForExistence(timeout: patience), "typed text went without a question")
        XCTAssertEqual(value.value as? String, "line-one\nline-two")
        replace.tap()
        XCTAssertTrue(app.steppers["draft-value-length"].waitForExistence(timeout: patience))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: patience), "it covers the length and the symbols")
        XCTAssertTrue(app.switches["draft-value-symbols"].firstMatch.isHittable)
        let made = value.value as? String ?? ""
        XCTAssertEqual(made.count, 32)
        app.buttons["draft-value-generate"].tap()
        XCTAssertNotEqual(value.value as? String, made)
        XCTAssertTrue(app.steppers["draft-value-length"].exists)
        type("x", into: value)
        XCTAssertFalse(app.steppers["draft-value-length"].exists, "a tap on Length would overwrite typed text")
        app.buttons["draft-value-generate"].tap()
        XCTAssertTrue(replace.waitForExistence(timeout: patience))
        replace.tap()
        XCTAssertTrue(app.steppers["draft-value-length"].waitForExistence(timeout: patience))
        attachScreenshot("generated-value")

        app.buttons["draft-cancel"].tap()
        XCTAssertTrue(app.buttons["discard-confirm"].firstMatch.waitForExistence(timeout: patience))
        attachScreenshot("discard-question")
        throwAway()
        XCTAssertTrue(value.waitForNonExistence(timeout: patience))
    }

    /// Bitwarden allows two secrets with one key. Hush says so and offers the first one.
    func testAddingAnExistingKeyOffersTheEdit() {
        launch("saved")
        unlock()
        app.buttons["add-button"].tap()
        chooseProject("Example Beta")
        let key = app.textFields["draft-key"]
        type("SAMPLE_URL", into: key)
        let value = element("draft-value")
        type("typed-value", into: value)
        XCTAssertTrue(element("draft-same-key").waitForExistence(timeout: patience))
        attachScreenshot("same-key")
        app.buttons["draft-edit-instead"].tap()

        let newValue = element("edit-value")
        XCTAssertTrue(newValue.waitForExistence(timeout: patience))
        XCTAssertEqual(newValue.value as? String, "typed-value")
        tapWhenEnabled(app.buttons["edit-save"])
        XCTAssertTrue(element("detail-key").waitForExistence(timeout: patience))
        XCTAssertTrue(element("detail-key").label.contains("SAMPLE_URL"))
    }

    /// Save turns the fields off. With the keyboard still up in the note field, that once froze the app.
    func testSavingFromTheNoteFieldKeepsTheAppAnswering() {
        launch("readOnly")
        unlock()
        row("SAMPLE_URL").tap()
        tapWhenEnabled(app.buttons["edit-button"])
        let note = element("edit-note")
        XCTAssertTrue(note.waitForExistence(timeout: patience))
        for round in 1...3 {
            type("a", into: note)
            app.buttons["edit-save"].tap()
            XCTAssertTrue(element("failure-message").waitForExistence(timeout: patience), "no answer to save \(round)")
            // Save comes back on when the answer to this round is in.
            let isBack = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: app.buttons["edit-save"])
            XCTAssertEqual(XCTWaiter().wait(for: [isBack], timeout: patience), .completed, "save \(round) did not end")
            XCTAssertEqual(note.value as? String, String(repeating: "a", count: round))
        }
    }

    func testAddingFromTheNoteFieldKeepsTheAppAnswering() {
        launch("saved")
        unlock()
        app.buttons["add-button"].tap()
        chooseProject("Example Beta")
        let key = app.textFields["draft-key"]
        type("WITH_NOTE", into: key)
        let value = element("draft-value")
        type("placeholder-note", into: value)
        let note = element("draft-note")
        type("typed last", into: note)
        app.buttons["draft-save"].tap()
        XCTAssertTrue(element("detail-note").waitForExistence(timeout: patience))
        XCTAssertEqual(element("detail-note").label, "typed last")
    }

    /// One tap in the list copies, and a pin moves a secret to the top.
    func testCopyAndPinFromTheList() {
        launch("saved")
        unlock()
        let copy = app.buttons["Copy value of SAMPLE_URL"]
        XCTAssertTrue(copy.waitForExistence(timeout: patience))
        copy.tap()
        XCTAssertTrue(app.buttons["Copied SAMPLE_URL"].waitForExistence(timeout: patience))
        XCTAssertFalse(element("detail-key").exists, "the copy opened the secret")

        row("SAMPLE_URL").press(forDuration: 1)
        let pin = app.buttons["Pin"].firstMatch
        XCTAssertTrue(pin.waitForExistence(timeout: patience))
        attachScreenshot("row-menu")
        pin.tap()
        XCTAssertTrue(app.staticTexts["Pinned"].waitForExistence(timeout: patience))
        XCTAssertTrue(rows().firstMatch.label.hasPrefix("SAMPLE_URL"))
        attachScreenshot("pinned-list")

        row("SAMPLE_URL").tap()
        XCTAssertTrue(element("detail-key").waitForExistence(timeout: patience))
        app.buttons["pin-button"].tap()
        backToTheList()
        XCTAssertTrue(app.staticTexts["Pinned"].waitForNonExistence(timeout: patience))
    }

    /// A project can be made while adding a secret, and renamed later.
    func testMakeAndRenameAProject() {
        launch("saved")
        unlock()
        app.buttons["add-button"].tap()
        let picker = app.buttons["draft-project"]
        XCTAssertTrue(picker.waitForExistence(timeout: patience))
        picker.tap()
        let new = app.buttons["New project"].firstMatch
        XCTAssertTrue(new.waitForExistence(timeout: patience))
        attachScreenshot("project-menu")
        new.tap()
        nameProject("New project", "Website")
        let chosen = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS 'Website'"), object: picker)
        XCTAssertEqual(XCTWaiter().wait(for: [chosen], timeout: patience), .completed)
        attachScreenshot("project-chosen")
        app.buttons["draft-cancel"].tap()
        XCTAssertTrue(picker.waitForNonExistence(timeout: patience))

        let filter = app.buttons["project-filter"]
        if filter.exists {
            filter.tap()
            app.buttons["Website"].firstMatch.tap()
            tapWhenEnabled(filter)
        } else {
            if !element("sidebar-project").exists { app.navigationBars.buttons.firstMatch.tap() }
            let project = app.descendants(matching: .any).matching(identifier: "sidebar-project")
                .matching(NSPredicate(format: "label CONTAINS 'Website'")).firstMatch
            XCTAssertTrue(project.waitForExistence(timeout: patience))
            project.press(forDuration: 1)
        }
        let rename = app.buttons["Rename Website"].firstMatch
        XCTAssertTrue(rename.waitForExistence(timeout: patience))
        rename.tap()
        nameProject("Rename project", " two")
        let renamed = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Website two'")).firstMatch
        XCTAssertTrue(renamed.waitForExistence(timeout: patience))
        XCTAssertFalse(app.alerts.firstMatch.exists, "a failure names the project too")
        attachScreenshot("project-renamed")
    }

    /// One alert follows another on the list: the name is taken, then the question for a name again.
    func testATakenProjectNameAsksAgain() {
        launch("saved")
        unlock()
        let filter = app.buttons["project-filter"]
        if filter.exists {
            filter.tap()
        } else if !app.buttons["new-project"].exists {
            app.navigationBars.buttons.firstMatch.tap()
        }
        let new = app.buttons["New project"].firstMatch
        XCTAssertTrue(new.waitForExistence(timeout: patience))
        new.tap()
        nameProject("New project", "Example Alpha")
        let taken = app.alerts["Example Alpha was not saved"]
        XCTAssertTrue(taken.waitForExistence(timeout: patience))
        attachScreenshot("project-name-taken")
        taken.buttons["Try again"].firstMatch.tap()
        let again = app.alerts["New project"]
        XCTAssertTrue(again.waitForExistence(timeout: patience))
        XCTAssertEqual(again.textFields.firstMatch.value as? String, "Example Alpha")
        again.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(again.waitForNonExistence(timeout: patience))
    }

    /// The answer to a delete arrives while another alert is on screen. It waits, and then it shows.
    func testAnAnswerWaitsForTheAlertBeforeIt() {
        launch("lateDelete")
        unlock()
        row("SAMPLE_URL").press(forDuration: 1)
        let delete = app.buttons["Delete"].firstMatch
        XCTAssertTrue(delete.waitForExistence(timeout: patience))
        delete.tap()
        let question = app.alerts["Delete SAMPLE_URL?"]
        let confirm = question.waitForExistence(timeout: 5) ? question.buttons["Delete"].firstMatch : app.buttons["delete-confirm"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: patience))
        confirm.tap()

        let filter = app.buttons["project-filter"]
        if filter.exists {
            filter.tap()
        } else if !app.buttons["new-project"].exists {
            app.navigationBars.buttons.firstMatch.tap()
        }
        let new = app.buttons["New project"].firstMatch
        XCTAssertTrue(new.waitForExistence(timeout: patience))
        new.tap()
        nameProject("New project", "Example Alpha")
        let taken = app.alerts["Example Alpha was not saved"]
        XCTAssertTrue(taken.waitForExistence(timeout: patience))
        let late = app.alerts.matching(NSPredicate(format: "label CONTAINS 'could not confirm'")).firstMatch
        // The fake vault answers 40 seconds after the delete. A slow machine needs 20 of them to get here.
        XCTAssertFalse(late.waitForExistence(timeout: 40), "it pushed the alert before it away")
        XCTAssertTrue(taken.exists)
        taken.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(late.waitForExistence(timeout: patience), "the answer to the delete was lost")
        attachScreenshot("late-delete-answer")
    }

    private func nameProject(_ title: String, _ text: String) {
        let alert = app.alerts[title]
        XCTAssertTrue(alert.waitForExistence(timeout: patience))
        alert.textFields.firstMatch.typeText(text)
        alert.buttons["Save"].firstMatch.tap()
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
        type("NEW_PLACEHOLDER", into: key)
        save.tap()
        XCTAssertEqual(element("draft-error").label, "Enter a value.")
        XCTAssertEqual(app.textFields["draft-key"].value as? String, "NEW_PLACEHOLDER")

        let value = element("draft-value")
        type("placeholder-new", into: value)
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
        type("LOST_PLACEHOLDER", into: key)
        let value = element("draft-value")
        type("placeholder-lost", into: value)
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

    /// Replace the token from Settings. The field and Connect are in sight, and Cancel brings the old vault back.
    func testReplacingTheTokenFromSettings() {
        launch("saved")
        unlock()
        app.buttons["settings-button"].tap()
        let replace = element("settings-replace-token")
        XCTAssertTrue(replace.waitForExistence(timeout: patience))
        replace.tap()
        XCTAssertTrue(app.navigationBars["Replace access token"].waitForExistence(timeout: patience))
        for part in [app.secureTextFields["token-field"], element("token-paste"), element("region-picker"), app.buttons["connect-button"]] {
            XCTAssertTrue(part.isHittable, "\(part) is out of sight")
        }
        attachScreenshot("replace-token")
        app.navigationBars.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["unlock-button"].waitForExistence(timeout: patience))
        app.buttons["unlock-button"].tap()
        unlock()
    }

    /// A search inside one project says so when it finds nothing there, and leads to the others.
    func testSearchLeavesTheProject() {
        launch("saved")
        unlock()
        let filter = app.buttons["project-filter"]
        if filter.exists {
            filter.tap()
            app.buttons["Example Alpha"].firstMatch.tap()
        } else {
            if !element("sidebar-project").exists { app.navigationBars.buttons.firstMatch.tap() }
            let project = app.descendants(matching: .any).matching(identifier: "sidebar-project")
                .matching(NSPredicate(format: "label CONTAINS 'Example Alpha'")).firstMatch
            XCTAssertTrue(project.waitForExistence(timeout: patience))
            project.tap()
            attachScreenshot("sidebar-chosen")
            // The list below has a button of that name too. The last one is on top.
            let hide = app.buttons.matching(NSPredicate(format: "label == 'Hide Sidebar'"))
            if hide.count > 0 { hide.element(boundBy: hide.count - 1).tap() }
            // A tap while the sidebar slides away is lost.
            XCTAssertTrue(app.buttons["Show Sidebar"].firstMatch.waitForExistence(timeout: patience))
        }
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: patience))
        type("sample_url", into: search)
        XCTAssertTrue(app.staticTexts["Nothing in Example Alpha"].waitForExistence(timeout: patience))
        attachScreenshot("search-one-project")
        element("search-all-projects").tap()
        XCTAssertTrue(rows().firstMatch.waitForExistence(timeout: patience))
        XCTAssertEqual(rows().count, 1)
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

    /// The sheet with the switch must change too, not only the screen behind it.
    func testDarkModeChangesTheOpenSettings() {
        launch("saved")
        unlock()
        app.buttons["settings-button"].tap()
        let version = element("settings-version")
        XCTAssertTrue(version.waitForExistence(timeout: patience))
        let dark = app.switches["settings-dark-mode"].firstMatch
        for isDark in [false, true, false] {
            // The switch itself sits at the end of its row.
            if (dark.value as? String == "1") != isDark {
                dark.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
            }
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate { [self] _, _ in
                MainActor.assumeIsolated {
                    let light = brightness(of: version)
                    return (dark.value as? String == "1") == isDark && (isDark ? light < 0.4 : light > 0.6)
                }
            }, object: nil)
            XCTAssertEqual(XCTWaiter().wait(for: [changed], timeout: patience), .completed, "dark: \(isDark)")
        }
    }

    /// The project that was tapped in the sidebar of an iPad. iOS fills it with the accent and writes in white.
    func testTheChosenProjectCanBeRead() throws {
        for mode in ["YES", "NO"] {
            app.launchArguments = ["-appearance.darkMode", mode]
            launch("saved")
            unlock()
            try XCTSkipIf(app.buttons["project-filter"].exists, "an iPhone has a menu instead")
            // On iOS 26 the first element with that name is the picture, which takes no tap.
            let project = app.staticTexts.matching(identifier: "sidebar-project").firstMatch
            // A wide iPad shows the sidebar already.
            if !project.exists { app.buttons["Show Sidebar"].firstMatch.tap() }
            XCTAssertTrue(project.waitForExistence(timeout: patience))
            project.tap()
            XCTAssertTrue(app.navigationBars.staticTexts["Example Alpha"].firstMatch.waitForExistence(timeout: patience))
            attachScreenshot("sidebar-chosen-\(mode == "YES" ? "dark" : "light")")
            let light = brightness(of: project)
            XCTAssertTrue(mode == "YES" ? light < 0.4 : light > 0.7, "dark: \(mode), \(light)")
            // The text stands out too: near white on the dark row, near black on the pale one.
            let text = brightness(of: project, lightest: mode == "YES")
            XCTAssertTrue(mode == "YES" ? text > 0.85 : text < 0.15, "dark: \(mode), text \(text)")
            app.terminate()
        }
    }

    /// From 0, black, to 1, white. The mean over the whole element, or its darkest or lightest point.
    /// Without a picture it is neither.
    private func brightness(of element: XCUIElement, lightest: Bool? = nil) -> CGFloat {
        guard element.exists, !element.frame.isEmpty else { return .nan }
        guard let image = element.screenshot().image.cgImage else { return .nan }
        let (width, height) = lightest == nil ? (1, 1) : (image.width, image.height)
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let context, let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return .nan }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var found: CGFloat?
        for point in 0 ..< width * height {
            let light = (CGFloat(bytes[point * 4]) + CGFloat(bytes[point * 4 + 1]) + CGFloat(bytes[point * 4 + 2])) / 765
            found = found.map { lightest == true ? max($0, light) : min($0, light) } ?? light
        }
        return found ?? .nan
    }

    /// Settings shows the live vault region, opens the bundled notices, and Lock now returns to the lock screen.
    func testSettingsShowsRegionNoticesAndLocks() {
        launch("fresh")
        let token = app.secureTextFields["token-field"]
        XCTAssertTrue(token.waitForExistence(timeout: patience))
        type("placeholder-token", into: token)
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

    private func throwAway() {
        let confirm = app.buttons["discard-confirm"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: patience))
        confirm.tap()
    }

    /// A row by the start of its label, which is the key.
    private func row(_ key: String) -> XCUIElement {
        rows().matching(NSPredicate(format: "label BEGINSWITH %@", key)).firstMatch
    }

    /// At least two tests type into each of these.
    private static let fieldsOfManyTests = ["token-field", "draft-key", "draft-value", "draft-note", "edit-key", "edit-note"]

    /// Taps that gave no focus, in the whole run.
    private static var lostTaps = 0

    /// Taps a field and types. A simulator that stands still for a while can lose a tap, so one in a whole run is
    /// repeated, and the log says so. A second one is a field that needs two taps, and that fails.
    /// So does the first one in a field that only one test types into.
    private func type(_ text: String, into field: XCUIElement) {
        field.tap()
        if !hasFocus(field) {
            Self.lostTaps += 1
            print("LOST TAP \(Self.lostTaps) on \(field)")
            XCTAssertEqual(Self.lostTaps, 1, "more than one tap gave no focus in this run")
            XCTAssertTrue(Self.fieldsOfManyTests.contains(field.identifier), "\(field) takes no focus")
            field.tap()
            XCTAssertTrue(hasFocus(field), "\(field) takes no focus")
        }
        field.typeText(text)
    }

    private func hasFocus(_ field: XCUIElement) -> Bool {
        let focused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field)
        return XCTWaiter().wait(for: [focused], timeout: patience) == .completed
    }

    private func tapWhenEnabled(_ button: XCUIElement) {
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: button)
        XCTAssertEqual(XCTWaiter().wait(for: [enabled], timeout: patience), .completed)
        button.tap()
    }

    /// One column pushes the secret, so the list is one step back. Two columns show both.
    private func backToTheList() {
        if !app.buttons["add-button"].exists { app.navigationBars.buttons.firstMatch.tap() }
        XCTAssertTrue(app.buttons["add-button"].waitForExistence(timeout: patience))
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

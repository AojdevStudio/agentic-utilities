import XCTest

/// Every screen through Apple's accessibility audit, in light and dark and at the largest text size.
/// Placeholder data only. One run lists all the problems it found, not only the first.
///
/// `isKnown` names what the audit reports and what is right on screen. Anything else fails.
@MainActor final class AccessibilityTests: XCTestCase {
    private lazy var app = XCUIApplication()
    private let patience: TimeInterval = 20

    func testScreensInLight() throws { try walk([]) }

    func testScreensInDark() throws { try walk(["-appearance.darkMode", "YES"]) }

    func testScreensAtTheLargestText() throws {
        try walk(["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
    }

    /// The order is the order of a first day with Hush. Each step ends on the screen that the next one starts from.
    private func walk(_ arguments: [String]) throws {
        continueAfterFailure = false
        launch("fresh", arguments)
        XCTAssertTrue(app.staticTexts["Hush"].waitForExistence(timeout: patience))
        try audit("connect")
        _ = reach(app.secureTextFields["token-field"])
        try audit("connect-token")

        app.terminate()
        launch("longText", arguments)
        XCTAssertTrue(app.buttons["add-button"].waitForExistence(timeout: patience))
        try audit("list")

        let long = app.descendants(matching: .any).matching(identifier: "secret-row")
            .matching(NSPredicate(format: "label BEGINSWITH 'AN_EXAMPLE_KEY'")).firstMatch
        XCTAssertTrue(long.waitForExistence(timeout: patience))
        long.tap()
        XCTAssertTrue(element("detail-key").waitForExistence(timeout: patience))
        _ = reach(element("detail-value-masked"))
        try audit("secret-hidden")
        reach(element("reveal-button")).tap()
        XCTAssertTrue(element("detail-value").waitForExistence(timeout: patience))
        try audit("secret-shown")

        reach(app.buttons["edit-button"], up: true).tap()
        XCTAssertTrue(element("edit-key").waitForExistence(timeout: patience))
        try audit("edit")
        app.buttons["edit-cancel"].tap()
        XCTAssertTrue(element("edit-key").waitForNonExistence(timeout: patience))

        if !app.buttons["add-button"].exists { app.navigationBars.buttons.firstMatch.tap() }
        XCTAssertTrue(app.buttons["add-button"].waitForExistence(timeout: patience))
        app.buttons["add-button"].tap()
        XCTAssertTrue(element("draft-key").waitForExistence(timeout: patience))
        try audit("add")
        app.buttons["draft-cancel"].tap()
        XCTAssertTrue(element("draft-key").waitForNonExistence(timeout: patience))

        app.buttons["settings-button"].tap()
        XCTAssertTrue(element("settings-region").waitForExistence(timeout: patience))
        try audit("settings")
        reach(element("settings-lock")).tap()
        XCTAssertTrue(app.buttons["unlock-button"].waitForExistence(timeout: patience))
        try audit("locked")
    }

    private func launch(_ scenario: String, _ arguments: [String]) {
        app.launchEnvironment["HUSH_UI_TEST_SCENARIO"] = scenario
        app.launchArguments = arguments
        app.launch()
    }

    private func audit(_ screen: String) throws {
        let picture = XCTAttachment(screenshot: app.screenshot())
        picture.name = screen
        picture.lifetime = .keepAlways
        add(picture)
        var problems: [String] = []
        try app.performAccessibilityAudit { [self] issue in
            let what = issue.element.map { "\($0.elementType.rawValue) id=\($0.identifier) label=\($0.label.prefix(50)) \($0.frame)" }
            let line = "\(screen): \(issue.compactDescription) | \(what ?? "no element")"
            if !isKnown(issue) { problems.append("AUDIT " + line) }
            return true
        }
        continueAfterFailure = true
        for problem in problems { XCTFail(problem) }
        continueAfterFailure = false
    }

    private func isKnown(_ issue: XCUIAccessibilityAuditIssue) -> Bool {
        // The walk at the largest size shows what grows. The audit also names the bar buttons of iOS here.
        if issue.auditType == .dynamicType { return true }
        guard let element = issue.element else {
            // The list behind a sheet, or text that belongs to no control. There is nothing to look up.
            return issue.auditType != .contrast
        }
        // The audit measures through the glass of the bars, and text that is off is pale on purpose.
        let isInBar = app.navigationBars.allElementsBoundByIndex.contains { $0.frame.contains(element.frame) }
            || element.identifier == "list-status"
        switch issue.auditType {
        case .contrast: return isInBar || !element.isEnabled || element.elementType == .searchField
        // One line that scrolls, or a title whose whole text is on the screen below it.
        case .textClipped: return isInBar || [.searchField, .textField].contains(element.elementType)
        case .sufficientElementDescription: return element.label.hasPrefix("AN_EXAMPLE_KEY")
        default: return false
        }
    }

    private func element(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    /// Scrolls until the element can be tapped. At the largest text most controls start below the fold.
    private func reach(_ target: XCUIElement, up: Bool = false) -> XCUIElement {
        for _ in 0 ..< 20 where !(target.exists && target.isHittable) {
            if up { app.swipeDown() } else { app.swipeUp() }
        }
        XCTAssertTrue(target.exists && target.isHittable, "\(target) cannot be reached")
        return target
    }
}

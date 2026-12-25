import XCTest

/// Every screen through Apple's accessibility audit, in light and dark and at the largest text size.
/// Placeholder data only. One run lists all the problems it found, not only the first.
///
/// `isKnown` names what the audit reports and what is right on screen. Anything else fails.
@MainActor final class AccessibilityTests: XCTestCase {
    private lazy var app = XCUIApplication()
    private let patience: TimeInterval = 20
    private var checks: XCUIAccessibilityAuditType = []

    /// What color and controls must hold in both modes.
    private static let looks: XCUIAccessibilityAuditType = [.contrast, .hitRegion, .sufficientElementDescription, .elementDetection, .trait]

    func testScreensInLight() throws { try walk([], for: Self.looks) }

    func testScreensInDark() throws { try walk(["-appearance.darkMode", "YES"], for: Self.looks) }

    /// At normal size the audit guesses which text will be cut off. Here it really is that large.
    func testScreensAtTheLargestText() throws {
        try walk(["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"], for: [.textClipped, .hitRegion])
    }

    /// The order is the order of a first day with Hush. Each step ends on the screen that the next one starts from.
    private func walk(_ arguments: [String], for checks: XCUIAccessibilityAuditType) throws {
        continueAfterFailure = false
        self.checks = checks
        // The region of an earlier run would still be chosen.
        launch("fresh", arguments + ["-connection.region", "us"])
        XCTAssertTrue(app.staticTexts["Hush"].waitForExistence(timeout: patience))
        try audit("connect")
        _ = reach(app.secureTextFields["token-field"])
        try audit("connect-token")
        let region = reach(element("region-picker"))
        let spoken = "\(region.label) \(region.value as? String ?? "")"
        XCTAssertTrue(spoken.contains("Region") && spoken.contains("United States"), "VoiceOver says only: \(spoken)")
        try audit("connect-region")

        app.terminate()
        launch("longText", arguments)
        XCTAssertTrue(app.buttons["add-button"].waitForExistence(timeout: patience))
        try audit("list")
        // By the menu: after a swipe from a test, iOS 26 does not show the Pin button.
        element("secret-row").press(forDuration: 1)
        XCTAssertTrue(app.buttons["Pin"].firstMatch.waitForExistence(timeout: patience))
        app.buttons["Pin"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Pinned"].waitForExistence(timeout: patience))
        try audit("list-pinned")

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
        XCTAssertTrue(app.buttons["edit-cancel"].waitForExistence(timeout: patience))
        try audit("edit")
        _ = reach(element("edit-key"))
        app.buttons["edit-cancel"].tap()
        XCTAssertTrue(app.buttons["edit-cancel"].waitForNonExistence(timeout: patience))

        if !app.buttons["add-button"].exists { app.navigationBars.buttons.firstMatch.tap() }
        XCTAssertTrue(app.buttons["add-button"].waitForExistence(timeout: patience))
        app.buttons["add-button"].tap()
        XCTAssertTrue(app.buttons["draft-cancel"].waitForExistence(timeout: patience))
        try audit("add")
        _ = reach(element("draft-value-generate"))
        try audit("add-value")
        app.buttons["draft-cancel"].tap()
        XCTAssertTrue(app.buttons["draft-cancel"].waitForNonExistence(timeout: patience))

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
        try app.performAccessibilityAudit(for: checks) { [self] issue in
            let what = issue.element.map { "\($0.elementType.rawValue) id=\($0.identifier) label=\($0.label.prefix(50)) \($0.frame)" }
            let line = "\(screen): \(issue.compactDescription) | \(what ?? "no element")"
            if !isKnown(issue, on: screen) { problems.append("AUDIT " + line) }
            return true
        }
        continueAfterFailure = true
        for problem in problems { XCTFail(problem) }
        continueAfterFailure = false
    }

    private func isKnown(_ issue: XCUIAccessibilityAuditIssue, on screen: String) -> Bool {
        guard let element = issue.element else { return isKnownWithoutElement(issue.auditType, on: screen) }
        let isInBar = app.navigationBars.allElementsBoundByIndex.contains { $0.frame.contains(element.frame) }
        switch issue.auditType {
        case .contrast:
            // The button behind Cmd-F cannot be seen, and iOS 26 measures it.
            if element.elementType == .button, element.label == "Search secrets" { return true }
            // The audit measures through the glass of the bars. Text that is off is pale on purpose.
            return isInBar || element.identifier == "list-status" || !element.isEnabled || element.elementType == .searchField
        case .textClipped:
            // A title in the bar is cut by design, the whole key is on the screen below it. A field is one
            // line that scrolls while you type.
            return isInBar && element.elementType == .staticText || [.searchField, .textField].contains(element.elementType)
        case .sufficientElementDescription: return element.label.hasPrefix("AN_EXAMPLE_KEY")
        default: return false
        }
    }

    /// The audit does not say what these are about, so each kind is known on named screens only.
    private func isKnownWithoutElement(_ type: XCUIAccessibilityAuditType, on screen: String) -> Bool {
        let isPad = min(app.frame.width, app.frame.height) > 600
        switch type {
        // On an iPad a form is a card. The audit reads the text around it, which iOS keeps from VoiceOver while the
        // card is up. The same form gives another number of findings with something else behind it.
        case .elementDetection: return isPad && ["edit", "add", "add-value", "settings"].contains(screen)
        // A long key that the title bar cuts, and lines that scroll under an edge. The number changes from run to run.
        case .textClipped: return isPad && ["connect-token", "connect-region", "secret-hidden", "secret-shown", "settings"].contains(screen)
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

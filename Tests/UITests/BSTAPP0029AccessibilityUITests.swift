import XCTest

@MainActor
final class BSTAPP0029AccessibilityUITests: XCTestCase {
    func testProductionRoutesRemainDiscoverableAtAccessibilityXXXL() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()

        let routes = [
            ("catalog", "Browse"), ("installed-apps", "Installed Apps"), ("accounts", "Apple Accounts"),
            ("identities", "Signing identities"), ("developer-portal", "Developer Portal"), ("device-setup", "Device Setup"),
            ("backups", "Backups & Transfer"), ("developer-tools", "Developer Tools"),
        ]
        openProductionRoot(in: app)
        for (id, title) in routes {
            let entry = reveal("scene-router-" + id, in: app, aboveOnboardingOptions: true)
            entry.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            let bar = app.navigationBars[title]
            XCTAssertTrue(bar.waitForExistence(timeout: 5), id)
            let state = app.descendants(matching: .any)["scene-router-" + id + "-unavailable"].firstMatch
            XCTAssertTrue(state.waitForExistence(timeout: 5), id)
            XCTAssertTrue(state.label.contains("Unavailable"), id)
            bar.buttons.firstMatch.tap()
        }
    }

    func testProductionAppearanceIsInspectableWhileScopedChangesRemainUnavailable() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()

        let settings = app.buttons["scene-router-settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 20))
        settings.tap()
        reveal("settings-appearance", in: app).tap()
        XCTAssertTrue(app.navigationBars["Appearance"].waitForExistence(timeout: 10))
        XCTAssertTrue(reveal("appearance-theme-hex", in: app).exists)
        XCTAssertFalse(app.buttons["appearance-save-tint"].isEnabled)
    }

    func testPortugueseLaunchKeepsStableRoutesAndTranslatedOwnerGuidance() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(pt-PT)", "-AppleLocale", "pt_PT"]
        app.launch()

        openProductionRoot(in: app)
        let browse = reveal("scene-router-catalog", in: app)
        XCTAssertEqual(browse.label, "Explorar")
        browse.tap()
        XCTAssertTrue(app.navigationBars["Explorar"].waitForExistence(timeout: 8))
        let unavailable = app.descendants(matching: .any)["scene-router-catalog-unavailable"].firstMatch
        XCTAssertTrue(unavailable.waitForExistence(timeout: 5))
        XCTAssertTrue(unavailable.label.contains("Indisponível"))
        XCTAssertTrue(unavailable.label.contains("serviço de catálogo"))
    }

    func testRTLDecisionAllowsKeyboardDismissalWithoutAnAnswer() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--bst-app-0029-decision", "--bst-app-0029-rtl",
                               "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        let open = app.buttons["fixture-open-decision"]
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(app.staticTexts["fixture-leading"].frame.midX, app.staticTexts["fixture-trailing"].frame.midX)
        open.tap()

        let heading = app.staticTexts["scene-decision-heading"]
        XCTAssertTrue(heading.waitForExistence(timeout: 8))
        XCTAssertEqual(heading.label, "A decision is required")
        XCTAssertTrue(reveal("scene-decision-dismiss", in: app).exists)
        XCTAssertTrue(app.buttons["scene-decision-choice-approve"].exists)
        if #available(iOS 17.0, *) {
            try app.performAccessibilityAudit(for: [.contrast, .sufficientElementDescription])
        }
        let dismissed = app.staticTexts["fixture-dismissed"]
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        if !dismissed.waitForExistence(timeout: 2) {
            app.typeKey("w", modifierFlags: .command)
        }
        XCTAssertTrue(dismissed.waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["fixture-answered"].exists)
        XCTAssertFalse(heading.exists)
        XCTAssertTrue(app.staticTexts["fixture-focus-returned"].waitForExistence(timeout: 5))
    }

    func testNativeSearchSubmitsExactTextAndClearsThroughTheCatalogOwner() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--bst-app-0029-catalog-search"]
        app.launch()
        XCTAssertTrue(app.staticTexts["No apps in this selection."].waitForExistence(timeout: 8))
        let search = app.searchFields.firstMatch
        if !search.isHittable { app.swipeDown() }
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("orchard")
        XCTAssertTrue(app.staticTexts["No apps match this search."].waitForExistence(timeout: 8))
        search.typeText("s")
        XCTAssertTrue(app.staticTexts["catalog-read-error"].waitForExistence(timeout: 8))
        search.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 8))
        XCTAssertTrue(app.staticTexts["No apps in this selection."].waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["catalog-read-error"].exists)
    }

    private func openProductionRoot(in app: XCUIApplication) {
        let status = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier IN %@", ["scene-router-recovery-blocked", "scene-router-unavailable"])).firstMatch
        if !status.waitForExistence(timeout: 3) {
            let close = app.buttons["onboarding.close"]
            XCTAssertTrue(close.waitForExistence(timeout: 12))
            close.tap()
        }
        XCTAssertTrue(status.waitForExistence(timeout: 12))
    }

    private func reveal(_ id: String, in app: XCUIApplication,
                        aboveOnboardingOptions: Bool = false) -> XCUIElement {
        let element = app.descendants(matching: .any)[id].firstMatch
        if !element.exists { _ = element.waitForExistence(timeout: 3) }
        let scroll = app.scrollViews.firstMatch
        let viewport = scroll.exists ? scroll.frame : app.frame
        for _ in 0..<10 {
            let frame = element.frame
            // The onboarding footer overlays part of the scroll view at accessibility sizes.
            let footer = app.buttons["onboarding.options"]
            let bottom = aboveOnboardingOptions && footer.exists
                ? min(viewport.maxY - 55, footer.frame.minY - 24)
                : viewport.maxY - 55
            if element.isHittable && frame.midY >= viewport.minY + 20 && frame.midY <= bottom {
                return element
            }
            let towardTop = !frame.isEmpty && frame.midY < viewport.minY + 20
            let start = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: towardTop ? 0.35 : 0.75))
            let end = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: towardTop ? 0.75 : 0.35))
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        XCTFail("Could not bring \(id) into the scroll viewport.")
        return element
    }
}

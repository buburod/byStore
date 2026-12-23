import XCTest

@MainActor
final class BSTAPP0009AccessibilityUITests: XCTestCase {
    func testAccessibleSetupDeferralCompletionAndReplayAcrossRelaunch() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        if !heading(app).waitForExistence(timeout: 8) {
            // A repeated qualification may reopen a store from an earlier execution.
            openOptions(in: app)
            tap("onboarding.reset", in: app)
            app.buttons["Reset completion"].tap()
            XCTAssertTrue(app.buttons["onboarding.resume"].waitForExistence(timeout: 5))
            app.terminate()
            app.launch()
        }

        assertHeading("Welcome to byStore", in: app)
        tap("onboarding.primary", in: app)
        assertHeading("Pair your device", in: app)
        XCTAssertFalse(app.buttons["onboarding.primary"].isEnabled)
        XCTAssertEqual(app.buttons["onboarding.later"].label, "Set Up Later")
        XCTAssertTrue(app.buttons["onboarding.later"].isHittable)
        tap("onboarding.later", in: app)
        assertHeading("Connect the VPN", in: app)
        tap("onboarding.back", in: app)
        assertHeading("Pair your device", in: app)
        tap("onboarding.later", in: app)
        tap("onboarding.later", in: app)
        assertHeading("Apple Account", in: app)
        XCUIDevice.shared.press(.home)
        app.activate()
        assertHeading("Apple Account", in: app)
        tap("onboarding.close", in: app)
        openOptions(in: app)
        tap("onboarding.resume", in: app)
        assertHeading("Apple Account", in: app)

        tap("onboarding.later", in: app)
        assertHeading("Setup incomplete", in: app)
        let finish = app.buttons["onboarding.primary"]
        XCTAssertEqual(finish.label, "Finish onboarding")
        XCTAssertTrue(finish.isHittable)
        finish.tap()
        XCTAssertTrue(unavailableStatus(app).waitForExistence(timeout: 8))
        app.terminate()
        app.launch()

        XCTAssertTrue(unavailableStatus(app).waitForExistence(timeout: 8))
        openOptions(in: app)
        XCTAssertFalse(app.buttons["onboarding.resume"].exists)
        tap("onboarding.replay", in: app)
        assertHeading("Welcome to byStore", in: app)
        for _ in 0..<4 { tap("onboarding.primary", in: app) }
        assertHeading("Setup incomplete", in: app)
        XCTAssertEqual(app.buttons["onboarding.primary"].label, "Done")
        XCTAssertEqual(app.staticTexts["onboarding.instructions"].label,
                       "You can review these steps anytime from Onboarding options.")
        tap("onboarding.primary", in: app)
        app.terminate()
        app.launch()
        XCTAssertTrue(unavailableStatus(app).waitForExistence(timeout: 8))
        XCTAssertFalse(heading(app).exists)

        openOptions(in: app)
        tap("onboarding.reset", in: app)
        let cancelReset = app.buttons["Cancel"]
        XCTAssertTrue(cancelReset.waitForExistence(timeout: 8))
        cancelReset.tap()
        XCTAssertFalse(app.buttons["onboarding.resume"].exists)
        tap("onboarding.reset", in: app)
        let confirmReset = app.buttons["Reset completion"]
        XCTAssertTrue(confirmReset.waitForExistence(timeout: 8))
        confirmReset.tap()
        XCTAssertTrue(app.buttons["onboarding.resume"].waitForExistence(timeout: 8))
        XCTAssertFalse(heading(app).exists)
        app.terminate()
        app.launch()
        assertHeading("Welcome to byStore", in: app)
    }

    private func heading(_ app: XCUIApplication) -> XCUIElement { app.staticTexts["onboarding.heading"] }

    private func unavailableStatus(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["scene-router-recovery-blocked"].firstMatch
    }

    private func assertHeading(_ text: String, in app: XCUIApplication) {
        XCTAssertTrue(heading(app).waitForExistence(timeout: 8))
        XCTAssertEqual(heading(app).label, text)
    }

    private func tap(_ id: String, in app: XCUIApplication) {
        let button = app.buttons[id]
        XCTAssertTrue(button.waitForExistence(timeout: 8), id)
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: button)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 8), .completed, id)
        XCTAssertTrue(button.isHittable, id)
        button.tap()
    }

    private func openOptions(in app: XCUIApplication) {
        if app.buttons["onboarding.replay"].exists { return }
        tap("onboarding.options", in: app)
        XCTAssertTrue(app.buttons["onboarding.replay"].waitForExistence(timeout: 8))
    }
}

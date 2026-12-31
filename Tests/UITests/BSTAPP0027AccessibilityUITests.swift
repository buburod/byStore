import XCTest

@MainActor
final class BSTAPP0027AccessibilityUITests: XCTestCase {
    func testSettingsKeepsCompatibilityAndOfflineLicensesReachableAtLargeTextSize() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()

        let settings = app.buttons["scene-router-settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 20))
        XCTAssertEqual(settings.label, "Settings")
        settings.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))

        reveal("settings-provider-editors", in: app).tap()
        let unavailable = app.staticTexts["Provider settings are unavailable."]
        XCTAssertTrue(unavailable.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Export registry to Files"].exists)
        XCTAssertFalse(app.buttons["Import registry from Files"].exists)
        XCTAssertFalse(app.staticTexts["provider-runtime-availability"].exists)
        app.navigationBars.buttons["BackButton"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))

        let compatibility = reveal("settings-compatibility-SET-037", in: app)
        XCTAssertTrue(compatibility.label.contains("Free-Account App ID Deletion"))
        XCTAssertFalse(app.switches["settings-compatibility-SET-037"].exists)
        reveal("settings-support", in: app).tap()
        XCTAssertTrue(app.navigationBars["Support"].waitForExistence(timeout: 5))
        reveal("support.notice.projectLicense", in: app).tap()
        XCTAssertTrue(app.navigationBars["byStore License"].exists)
        let license = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "GNU AFFERO GENERAL PUBLIC LICENSE")
        ).firstMatch
        XCTAssertTrue(license.waitForExistence(timeout: 5))
    }

    private func reveal(_ id: String, in app: XCUIApplication) -> XCUIElement {
        let item = app.descendants(matching: .any)[id].firstMatch
        for _ in 0..<12 where !item.isHittable { app.swipeUp() }
        XCTAssertTrue(item.isHittable, id)
        return item
    }
}

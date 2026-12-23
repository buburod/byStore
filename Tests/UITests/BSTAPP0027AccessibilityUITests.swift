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

        let editor = app.descendants(matching: .any)["settings-provider-editors-unavailable"].firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["settings-provider-editors"].exists)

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

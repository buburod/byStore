import XCTest

@MainActor
final class BSTAPP0028AccessibilityUITests: XCTestCase {
    func testDiagnosticsNavigationProvidesAccessibleUnavailableStatesAtLargestTextSize() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()

        let settings = app.buttons["scene-router-settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 20))
        settings.tap()
        reveal("settings-diagnostics", in: app).tap()
        XCTAssertTrue(app.navigationBars["Diagnostics"].waitForExistence(timeout: 5))

        let destinations = [
            ("health", "Health", "authorized diagnostics owner"),
            ("logs", "Logs", "authorized diagnostics owner"),
            ("resources", "Bundle Resources", "artifact owner"),
            ("storage", "Storage & Maintenance", "authorized protected root"),
        ]
        for (id, title, guidance) in destinations {
            reveal("diagnostics-\(id)", in: app).tap()
            let bar = app.navigationBars[title]
            XCTAssertTrue(bar.waitForExistence(timeout: 5))
            let unavailable = app.descendants(matching: .any)["diagnostics-\(id)-unavailable"].firstMatch
            XCTAssertTrue(unavailable.waitForExistence(timeout: 5))
            XCTAssertTrue(unavailable.label.contains("Unavailable"))
            XCTAssertTrue(unavailable.label.contains(guidance))
            XCTAssertFalse(app.buttons["Continue to Owner Review"].exists)
            bar.buttons.firstMatch.tap()
        }
    }

    private func reveal(_ id: String, in app: XCUIApplication) -> XCUIElement {
        let item = app.descendants(matching: .any)[id].firstMatch
        for _ in 0..<12 where !item.isHittable { app.swipeUp() }
        XCTAssertTrue(item.isHittable, id)
        return item
    }
}

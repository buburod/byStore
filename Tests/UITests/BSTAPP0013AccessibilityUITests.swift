import XCTest

@MainActor
final class BSTAPP0013AccessibilityUITests: XCTestCase {
    func testSupportReviewAndBundledLicenseAtAccessibilityTextSize() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()

        let support = app.buttons["scene-router-support"]
        XCTAssertTrue(support.waitForExistence(timeout: 20))
        support.tap()
        XCTAssertTrue(app.navigationBars["Support"].exists)

        let website = reveal("support.action.website", in: app)
        XCTAssertEqual(website.label, "SideStore Website")
        website.tap()
        let review = app.alerts["Continue to SideStore support?"]
        XCTAssertTrue(review.waitForExistence(timeout: 5))
        XCTAssertTrue(review.staticTexts["https://sidestore.io"].exists)
        review.buttons["Cancel"].tap()
        XCTAssertTrue(app.navigationBars["Support"].exists)

        reveal("support.action.email", in: app).tap()
        XCTAssertTrue(review.waitForExistence(timeout: 5))
        review.buttons["Compose Email"].tap()
        let status = app.staticTexts["support.status"]
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        XCTAssertTrue(status.label.contains("Mail is unavailable"))

        reveal("support.notice.projectLicense", in: app).tap()
        XCTAssertTrue(app.navigationBars["byStore License"].exists)
        let heading = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "GNU AFFERO GENERAL PUBLIC LICENSE")).firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: 5))
    }

    private func reveal(_ id: String, in app: XCUIApplication) -> XCUIElement {
        let item = app.buttons[id]
        for _ in 0..<12 where !item.isHittable { app.swipeUp() }
        XCTAssertTrue(item.isHittable, id)
        return item
    }
}

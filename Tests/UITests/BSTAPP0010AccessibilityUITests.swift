import XCTest

@MainActor
final class BSTAPP0010AccessibilityUITests: XCTestCase {
    func testColdInstallLinkAndMalformedLinkPreserveTheProductionScene() throws {
        guard #available(iOS 16.4, *) else { throw XCTSkip("This test uses the Simulator URL launch API.") }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]

        let valid = try XCTUnwrap(URL(string: "bystore://install?url=https%3A%2F%2Fdownloads.example.invalid%2Fsample.ipa"))
        app.open(valid)
        let status = app.otherElements["scene-router-status-sheet"]
        XCTAssertTrue(status.waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["The required application service is unavailable. No action was started."].exists)
        XCTAssertFalse(app.buttons["Download for Review"].exists)
        XCTAssertFalse(app.buttons["Submit Installation"].exists)
        app.buttons["Close"].tap()
        XCTAssertTrue(app.otherElements["scene-router-root"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["Installation status"].exists)

        let invalid = try XCTUnwrap(URL(string: "bystore://install?url=file%3A%2F%2F%2Fprivate%2Fsample.ipa"))
        app.open(invalid)
        XCTAssertTrue(status.waitForExistence(timeout: 12))
        XCTAssertTrue(app.staticTexts["The request could not be completed. The current view remains available."].exists)
        XCTAssertFalse(app.buttons["Download for Review"].exists)
        app.buttons["Close"].tap()
        XCTAssertTrue(app.otherElements["scene-router-root"].waitForExistence(timeout: 8))
    }
}

import XCTest

@MainActor
final class BSTAPP0016AccessibilityUITests: XCTestCase {
    func testAccountControlsExposeSecureAndDiscoverableAccessibilityContract() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--bst-app-0016-accessibility"]
        app.launch()

        let email = app.textFields["account.email"]
        XCTAssertTrue(email.waitForExistence(timeout: 10))
        XCTAssertEqual(email.label, "Apple Account email")
        XCTAssertFalse(email.label.contains("email-accessibility-sentinel"))

        let password = app.secureTextFields["account.password"]
        XCTAssertTrue(password.exists)
        XCTAssertEqual(password.label, "Password")
        let signIn = app.buttons["account.sign-in.submit"]
        XCTAssertEqual(signIn.label, "Continue with Apple Account")
        XCTAssertFalse(signIn.isEnabled)
        email.tap()
        email.typeText("account@example.invalid")
        XCTAssertFalse(signIn.isEnabled)
        password.tap()
        password.typeText("private-password-sentinel")
        XCTAssertFalse((password.value as? String ?? "").contains("private-password-sentinel"))
        XCTAssertFalse(password.label.contains("private-password-sentinel"))
        XCTAssertTrue(signIn.isEnabled)
        password.typeText("\n")
        XCTAssertFalse(app.keyboards.firstMatch.exists)

        let challengeAnswer = app.secureTextFields["account.challenge.answer"]
        scrollUntilHittable(challengeAnswer, in: app)
        XCTAssertEqual(challengeAnswer.label, "Verification code")
        let verify = app.buttons["account.challenge.submit"]
        XCTAssertEqual(verify.label, "Verify account")
        XCTAssertFalse(verify.isEnabled)
        let cancel = app.buttons["account.challenge.dismiss"]
        XCTAssertEqual(cancel.label, "Cancel verification")
        XCTAssertTrue(cancel.isEnabled)
        challengeAnswer.tap()
        challengeAnswer.typeText("challenge-private-sentinel")
        XCTAssertFalse((challengeAnswer.value as? String ?? "").contains("challenge-private-sentinel"))
        XCTAssertFalse(challengeAnswer.label.contains("challenge-private-sentinel"))
        XCTAssertFalse(verify.isEnabled)
        challengeAnswer.typeText("\n")
        XCTAssertFalse(app.keyboards.firstMatch.exists)

        let repairDismiss = app.buttons["account.repair.dismiss"]
        scrollUntilHittable(repairDismiss, in: app)
        XCTAssertEqual(repairDismiss.label, "Return to accounts")
        XCTAssertTrue(repairDismiss.isEnabled)

        let logoutSection = app.staticTexts["Sign out"]
        scrollUntilHittable(logoutSection, in: app)
        let logoutConfirm = app.buttons["account.logout.confirm"]
        XCTAssertEqual(logoutConfirm.label, "Confirm sign out")
        XCTAssertTrue(logoutConfirm.exists)
        XCTAssertFalse(logoutConfirm.isEnabled)

        let navigationTitle = app.navigationBars.staticTexts["Account controls"]
        XCTAssertTrue(navigationTitle.exists)
        XCTAssertFalse(navigationTitle.label.contains("private-password-sentinel"))
        XCTAssertFalse(navigationTitle.label.contains("challenge-private-sentinel"))
    }

    private func scrollUntilHittable(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<6 where !element.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(element.isHittable, "The control should be visible and operable: \(element.identifier)")
    }
}

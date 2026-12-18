import XCTest

/// Welcome, sign-in and password reset screens. Nothing here reaches the network: the reset
/// check uses an address the app rejects before calling Firebase.
final class AuthFlowUITests: WatchGuideUITestCase {
    func testWelcomeOpensSignInAndCreateAccountAndGoesBack() {
        let app = openWelcome()
        XCTAssertTrue(app.staticTexts["auth-wordmark"].exists)
        XCTAssertTrue(app.buttons["auth-create-account"].isHittable)
        XCTAssertTrue(app.buttons["auth-sign-in"].isHittable)
        XCTAssertTrue(app.buttons["auth-guest"].isHittable)
        capture("Welcome", app)

        app.buttons["auth-sign-in"].tap()
        XCTAssertTrue(title(in: app, is: "Sign in"))
        XCTAssertTrue(app.textFields["auth-email"].exists)
        XCTAssertTrue(app.secureTextFields["auth-password"].exists)
        XCTAssertFalse(app.buttons["auth-guest"].exists)
        capture("Sign in", app)

        // The footer link swaps screens instead of stacking them, so one Back reaches Welcome.
        app.buttons["auth-switch"].tap()
        XCTAssertTrue(title(in: app, is: "Create account"))
        back(app)
        XCTAssertTrue(app.buttons["auth-create-account"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["auth-title"].exists)
    }

    func testCreateAccountOffersAUsernameThatCantChangeLater() {
        let app = openWelcome()
        app.buttons["auth-create-account"].tap()
        XCTAssertTrue(title(in: app, is: "Create account"))
        let username = app.textFields["auth-username"]
        XCTAssertTrue(username.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["You can't change this later."].exists)
        XCTAssertTrue(app.buttons["auth-submit"].isEnabled, "The username is optional.")
        capture("Create account with username", app)

        username.tap()
        username.typeText("no way")
        let error = app.descendants(matching: .any).matching(identifier: "auth-username-error").firstMatch
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertEqual(error.label, "Use only letters, numbers and underscores.")
        XCTAssertFalse(app.buttons["auth-submit"].isEnabled)

        for _ in 0..<4 { username.typeText(XCUIKeyboardKey.delete.rawValue) }
        username.typeText("_ok")
        XCTAssertTrue(error.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["auth-submit"].isEnabled)
    }

    func testPasswordCanBeShownAndHidden() {
        let app = openWelcome()
        app.buttons["auth-sign-in"].tap()
        let hidden = app.secureTextFields["auth-password"]
        XCTAssertTrue(hidden.waitForExistence(timeout: 5))
        hidden.tap()
        hidden.typeText("abc 123")

        let toggle = app.buttons["auth-password-visibility"]
        XCTAssertEqual(toggle.label, "Show password")
        toggle.tap()
        let shown = app.textFields["auth-password"]
        XCTAssertTrue(shown.waitForExistence(timeout: 5))
        XCTAssertEqual(shown.value as? String, "abc 123")
        XCTAssertEqual(toggle.label, "Hide password")
    }

    func testGuestEntryOpensTheApp() {
        let app = openWelcome()
        app.buttons["auth-guest"].tap()
        XCTAssertTrue(app.tabBars.buttons["Discover"].waitForExistence(timeout: 8))
    }

    func testForgotPasswordSheetRejectsMalformedEmail() {
        let app = openWelcome()
        app.buttons["auth-sign-in"].tap()
        let email = app.textFields["auth-email"]
        XCTAssertTrue(email.waitForExistence(timeout: 5))
        email.tap()
        email.typeText("viewer")
        XCTAssertEqual(email.value as? String, "viewer")

        app.buttons["auth-forgot-password"].tap()
        let resetEmail = app.textFields["reset-email"]
        XCTAssertTrue(resetEmail.waitForExistence(timeout: 5))
        XCTAssertEqual(resetEmail.value as? String, "viewer", "The sheet starts with the typed address.")

        app.buttons["reset-send"].tap()
        let error = app.descendants(matching: .any).matching(identifier: "reset-error").firstMatch
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertEqual(error.label, "Enter a valid email address.")
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "reset-message").firstMatch.exists)
        XCTAssertTrue(app.buttons["reset-send"].isEnabled, "A rejected address starts no cooldown.")
        capture("Reset password with a malformed email", app)

        app.buttons["reset-close"].tap()
        XCTAssertTrue(resetEmail.waitForNonExistence(timeout: 5))
        XCTAssertTrue(title(in: app, is: "Sign in"))
    }

    // MARK: Helpers

    /// Starts as a guest, then leaves guest mode from the You tab, which shows Welcome.
    private func openWelcome() -> XCUIApplication {
        let app = launchGuest()
        app.tabBars.buttons["You"].tap()
        let signIn = app.buttons["you-sign-in"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 6))
        signIn.tap()
        XCTAssertTrue(app.buttons["auth-create-account"].waitForExistence(timeout: 6))
        return app
    }

    private func title(in app: XCUIApplication, is text: String) -> Bool {
        let title = app.staticTexts["auth-title"]
        return title.waitForExistence(timeout: 5) && title.label == text
    }
}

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

    func testCreateAccountAsksOnlyForEmailAndPasswordAndChecksThemFirst() {
        let app = openWelcome()
        app.buttons["auth-create-account"].tap()
        XCTAssertTrue(title(in: app, is: "Create account"))
        XCTAssertFalse(app.textFields["auth-username"].exists, "The username comes on the next screen.")

        let email = app.textFields["auth-email"]
        email.tap()
        email.typeText("viewer")
        let password = app.secureTextFields["auth-password"]
        focusNewPassword(password, in: app)
        password.typeText("short")
        let strength = app.descendants(matching: .any).matching(identifier: "auth-password-strength").firstMatch
        XCTAssertTrue(strength.waitForExistence(timeout: 5))
        XCTAssertEqual(strength.label, "Password strength: Too short")

        app.buttons["auth-submit"].tap()
        let emailError = app.descendants(matching: .any).matching(identifier: "auth-email-error").firstMatch
        XCTAssertTrue(emailError.waitForExistence(timeout: 5))
        XCTAssertEqual(emailError.label, "Enter an email like name@example.com.")
        let passwordError = app.descendants(matching: .any).matching(identifier: "auth-password-error").firstMatch
        XCTAssertTrue(passwordError.exists)
        XCTAssertEqual(passwordError.label, "Use at least 8 characters.")
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "auth-error").firstMatch.exists,
                       "Nothing was sent.")
        capture("Create account with errors", app)

        email.tap()
        email.typeText("@example.com")
        XCTAssertTrue(emailError.waitForNonExistence(timeout: 5))
        focusNewPassword(password, in: app)
        for _ in 0..<5 { password.typeText(XCUIKeyboardKey.delete.rawValue) }
        password.typeText("password")
        XCTAssertTrue(passwordError.waitForExistence(timeout: 5))
        XCTAssertEqual(passwordError.label, "That password is too common. Try something less guessable.")
        for _ in 0..<8 { password.typeText(XCUIKeyboardKey.delete.rawValue) }
        password.typeText("viewer-tv-nights")
        XCTAssertEqual(passwordError.label, "Don't use your email's name in your password.")
    }

    func testCreateAccountPasswordCanBeShownAndHidden() {
        let app = openWelcome()
        app.buttons["auth-create-account"].tap()
        let hidden = app.secureTextFields["auth-password"]
        XCTAssertTrue(hidden.waitForExistence(timeout: 5))
        focusNewPassword(hidden, in: app)
        hidden.typeText("Late night TV 1")
        let toggle = app.buttons["auth-password-visibility"]
        XCTAssertEqual(toggle.label, "Show password")
        toggle.tap()
        let shown = app.textFields["auth-password"]
        XCTAssertTrue(shown.waitForExistence(timeout: 5))
        XCTAssertEqual(shown.value as? String, "Late night TV 1", "Not trimmed")
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "auth-password-strength").firstMatch.label,
                       "Password strength: Strong")
        toggle.tap()
        XCTAssertTrue(app.secureTextFields["auth-password"].waitForExistence(timeout: 5))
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
        XCTAssertEqual(error.label, "Enter an email like name@example.com.")
        XCTAssertFalse(app.textFields["reset-code"].exists, "Nothing was sent.")
        XCTAssertFalse(app.buttons["reset-link"].exists, "The link is only offered when codes can't be sent.")
        XCTAssertTrue(app.buttons["reset-send"].isEnabled, "A rejected address starts no wait.")
        capture("Reset password with a malformed email", app)

        app.buttons["reset-close"].tap()
        XCTAssertTrue(resetEmail.waitForNonExistence(timeout: 5))
        XCTAssertTrue(title(in: app, is: "Sign in"))
    }

    // MARK: Helpers

    /// Starts as a guest, then leaves guest mode from the You tab, which opens Sign in; Back
    /// reaches Welcome.
    private func openWelcome() -> XCUIApplication {
        let app = launchGuest()
        app.tabBars.buttons["You"].tap()
        let signIn = app.buttons["you-sign-in"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 6))
        signIn.tap()
        XCTAssertTrue(title(in: app, is: "Sign in"))
        back(app)
        XCTAssertTrue(app.buttons["auth-create-account"].waitForExistence(timeout: 6))
        return app
    }

    /// Focuses a new-password field, closing the system's "Use Strong Password" sheet if it
    /// appears, since it takes the typing.
    private func focusNewPassword(_ field: XCUIElement, in app: XCUIApplication) {
        field.tap()
        let fill = app.buttons["Fill Strong Password"]
        guard fill.waitForExistence(timeout: 2) else { return }
        let close = app.buttons.matching(NSPredicate(format: "label IN %@", ["Close", "Dismiss", "close"])).firstMatch
        if close.exists {
            close.tap()
        } else {
            let frame = fill.frame
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: frame.maxX, dy: frame.minY - 300)).tap()
        }
        XCTAssertTrue(fill.waitForNonExistence(timeout: 5))
        if (field.value(forKey: "hasKeyboardFocus") as? Bool) != true { field.tap() }
    }

    private func title(in app: XCUIApplication, is text: String) -> Bool {
        let title = app.staticTexts["auth-title"]
        return title.waitForExistence(timeout: 5) && title.label == text
    }
}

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
        password.tap()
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
        password.tap()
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
        hidden.tap()
        hidden.typeText("Late night TV 1")
        let toggle = app.buttons["auth-password-visibility"]
        XCTAssertEqual(toggle.label, "Show password")
        toggle.tap()
        let shown = app.textFields["auth-password"]
        XCTAssertTrue(shown.waitForExistence(timeout: 5))
        XCTAssertEqual(shown.value as? String, "Late night TV 1", "Not trimmed")
        // Typing goes on where it was, both ways.
        app.typeText("2")
        XCTAssertEqual(shown.value as? String, "Late night TV 12")
        toggle.tap()
        XCTAssertTrue(hidden.waitForExistence(timeout: 5))
        app.typeText("3")
        toggle.tap()
        XCTAssertTrue(shown.waitForExistence(timeout: 5))
        XCTAssertEqual(shown.value as? String, "Late night TV 123", "Hiding it doesn't clear it.")
        // The cursor stays too.
        shown.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).tap()
        toggle.tap()
        XCTAssertTrue(hidden.waitForExistence(timeout: 5))
        app.typeText("A")
        toggle.tap()
        XCTAssertTrue(shown.waitForExistence(timeout: 5))
        XCTAssertEqual(shown.value as? String, "ALate night TV 123")
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "auth-password-strength").firstMatch.label,
                       "Password strength: Strong")
        toggle.tap()
        XCTAssertTrue(app.secureTextFields["auth-password"].waitForExistence(timeout: 5))
    }

    func testATapAnywhereInTheBoxStartsTyping() {
        let app = openWelcome()
        app.buttons["auth-create-account"].tap()
        let email = app.textFields["auth-email"], password = app.secureTextFields["auth-password"]
        XCTAssertTrue(email.waitForExistence(timeout: 5))
        // Above and below the text, but inside the 48 pt box around it.
        for (field, isAbove) in [(password, true), (email, false), (password, false), (email, true)] {
            field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: isAbove ? 0 : 1))
                .withOffset(CGVector(dx: 0, dy: isAbove ? -8 : 8)).tap()
            let typing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field)
            XCTAssertEqual(XCTWaiter.wait(for: [typing], timeout: 5), .completed, "\(field), above: \(isAbove)")
        }
    }

    func testTheStrongPasswordPanelOpensOnlyWhenAskedFor() {
        let app = openWelcome()
        app.buttons["auth-create-account"].tap()
        let email = app.textFields["auth-email"]
        XCTAssertTrue(email.waitForExistence(timeout: 5))
        email.tap()
        // A new one each time: iOS asks about updating a password it has saved from an earlier run.
        email.typeText("viewer\(Int(Date().timeIntervalSince1970))@example.com")
        let password = app.secureTextFields["auth-password"]
        password.tap()
        let fill = app.buttons["Fill Strong Password"]
        XCTAssertFalse(fill.waitForExistence(timeout: 3), "It would take the keyboard's place.")
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        capture("Create account, typing a password", app, wholeScreen: true)

        let submit = app.buttons["auth-submit"], suggest = app.buttons["auth-password-suggest"]
        let place = submit.frame
        password.typeText("a")
        let strength = app.descendants(matching: .any).matching(identifier: "auth-password-strength").firstMatch
        XCTAssertTrue(strength.waitForExistence(timeout: 5))
        XCTAssertFalse(suggest.exists)
        XCTAssertEqual(submit.frame, place, "The first letter moves nothing.")
        password.typeText(XCUIKeyboardKey.delete.rawValue)

        XCTAssertTrue(suggest.waitForExistence(timeout: 5))
        // Also when the text is set to show.
        app.buttons["auth-password-visibility"].tap()
        XCTAssertTrue(app.textFields["auth-password"].waitForExistence(timeout: 5))
        suggest.tap()
        XCTAssertTrue(fill.waitForExistence(timeout: 5))
        capture("Create account, strong password suggested", app, wholeScreen: true)

        // Closed, it gives the keyboard back, and the eye still works on what is typed then.
        closePasswordPanel(app)
        password.typeText("abc 123")
        tapPasswordEye(app)
        let shown = app.textFields["auth-password"]
        XCTAssertTrue(shown.waitForExistence(timeout: 5))
        email.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(shown.value as? String, "abc 123")
        tapPasswordEye(app)
        XCTAssertTrue(password.waitForExistence(timeout: 5))
        expectStaysHidden(password, in: app)
        password.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 7))
        XCTAssertTrue(suggest.waitForExistence(timeout: 5))
        suggest.tap()
        XCTAssertTrue(fill.waitForExistence(timeout: 5))
        fill.tap()
        XCTAssertTrue(strength.waitForExistence(timeout: 5))
        XCTAssertEqual(strength.label, "Password strength: Strong")
        capture("Create account, strong password filled", app, wholeScreen: true)

        // Shown to be copied, it stays so when another field is tapped.
        tapPasswordEye(app)
        XCTAssertTrue(shown.waitForExistence(timeout: 5))
        email.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(shown.exists)
        XCTAssertGreaterThan((shown.value as? String)?.count ?? 0, 8)
        capture("Create account, strong password shown", app)
        // iOS's cover over a password it filled in would take no typing.
        let filled = shown.value as? String
        shown.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        app.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertEqual((shown.value as? String)?.count, (filled?.count ?? 0) - 1)
        tapPasswordEye(app)
        expectStaysHidden(password, in: app)
    }

    func testAPastedPasswordStaysHidden() {
        let app = openWelcome()
        app.buttons["auth-create-account"].tap()
        let email = app.textFields["auth-email"], password = app.secureTextFields["auth-password"]
        XCTAssertTrue(app.buttons["auth-password-suggest"].waitForExistence(timeout: 5))
        app.buttons["auth-password-suggest"].tap()
        XCTAssertTrue(app.buttons["Fill Strong Password"].waitForExistence(timeout: 5))
        closePasswordPanel(app)
        // In place of iOS's own suggestion.
        paste("Late night TV 1", into: password, app: app)
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "auth-password-strength").firstMatch
            .waitForExistence(timeout: 5))
        email.tap()
        expectStaysHidden(password, in: app)

        tapPasswordEye(app)
        let shown = app.textFields["auth-password"]
        XCTAssertTrue(shown.waitForExistence(timeout: 5))
        XCTAssertEqual(shown.value as? String, "Late night TV 1")
        email.tap()
        tapPasswordEye(app)
        expectStaysHidden(password, in: app)
    }

    func testForgotPasswordDoesNotOfferToSaveWhatWasTyped() {
        let app = openWelcome()
        app.buttons["auth-sign-in"].tap()
        let email = app.textFields["auth-email"], password = app.secureTextFields["auth-password"]
        XCTAssertTrue(email.waitForExistence(timeout: 5))
        email.tap()
        email.typeText("viewer@example.com")
        password.tap()
        password.typeText("not this one")
        app.buttons["auth-forgot-password"].tap()
        XCTAssertTrue(app.textFields["reset-email"].waitForExistence(timeout: 5))
        expectNoSavePasswordPrompt(app)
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

    func testForgotPasswordPageRejectsMalformedEmail() {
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
        XCTAssertEqual(resetEmail.value as? String, "viewer", "The page starts with the typed address.")

        app.buttons["reset-send"].tap()
        let error = app.descendants(matching: .any).matching(identifier: "reset-error").firstMatch
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertEqual(error.label, "Enter an email like name@example.com.")
        XCTAssertFalse(app.textFields["reset-code"].exists, "Nothing was sent.")
        XCTAssertFalse(app.buttons["reset-link"].exists, "The link is only offered when codes can't be sent.")
        XCTAssertTrue(app.buttons["reset-send"].isEnabled, "A rejected address starts no wait.")
        capture("Reset password with a malformed email", app)

        back(app)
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

    /// Gives the keyboard back. A tap while the panel is still on its way up is lost.
    private func closePasswordPanel(_ app: XCUIApplication, line: UInt = #line) {
        let close = app.buttons["Close"], keyboard = app.keyboards.firstMatch
        for _ in 0..<3 where !keyboard.exists {
            if close.exists { close.tap() }
            _ = keyboard.waitForExistence(timeout: 3)
        }
        XCTAssertTrue(keyboard.exists, line: line)
    }

    private func title(in app: XCUIApplication, is text: String) -> Bool {
        let title = app.staticTexts["auth-title"]
        return title.waitForExistence(timeout: 5) && title.label == text
    }
}

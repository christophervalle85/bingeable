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

    /// `totally-fake.zz` stands for a domain that doesn't exist.
    func testAnEmailThatCannotArriveMakesNoAccount() {
        let app = launchSignedOut()
        app.buttons["auth-create-account"].tap()
        let email = app.textFields["auth-email"], password = app.secureTextFields["auth-password"]
        XCTAssertTrue(email.waitForExistence(timeout: 5))
        email.tap()
        email.typeText("rita@totally-fake.zz")
        let error = app.descendants(matching: .any).matching(identifier: "auth-email-error").firstMatch
        XCTAssertFalse(error.exists, "Nothing is said while typing.")
        password.tap()
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertEqual(error.label, "We can\u{2019}t find totally-fake.zz. Check your email for a typo.")
        password.typeText("Late night TV 1")
        app.buttons["auth-submit"].tap()
        let typing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: email)
        XCTAssertEqual(XCTWaiter.wait(for: [typing], timeout: 5), .completed, "The email is what has to change.")
        XCTAssertTrue(title(in: app, is: "Create account"))
        XCTAssertTrue(error.exists)
        capture("Create account, email domain not found", app)

        email.typeText("z")
        XCTAssertTrue(error.waitForNonExistence(timeout: 5), "Editing clears it.")
        email.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "totally-fake.zzz".count) + "example.com")
        XCTAssertEqual(email.value as? String, "rita@example.com")
        app.buttons["auth-submit"].tap()
        dismissSavePasswordPrompt(app)
        XCTAssertTrue(app.tabBars.buttons["You"].waitForExistence(timeout: 8), "The account was created.")
    }

    /// `taken@example.com` stands for an address that already has an account.
    func testAnEmailWithAnAccountIsNamedUnderTheField() {
        let app = launchSignedOut()
        app.buttons["auth-create-account"].tap()
        let email = app.textFields["auth-email"], password = app.secureTextFields["auth-password"]
        XCTAssertTrue(email.waitForExistence(timeout: 5))
        email.tap()
        email.typeText("taken@example.com")
        password.tap()
        password.typeText("Late night TV 1")
        app.buttons["auth-submit"].tap()
        let error = app.descendants(matching: .any).matching(identifier: "auth-email-error").firstMatch
        XCTAssertTrue(error.waitForExistence(timeout: 8))
        XCTAssertEqual(error.label, "An account already exists for that email.")
        XCTAssertFalse(app.staticTexts["auth-error"].exists, "Said once.")
        XCTAssertLessThan(error.frame.maxY, password.frame.minY, "Between the two fields")
        XCTAssertTrue(title(in: app, is: "Create account"))
        capture("Create account, email already in use", app)
        email.tap()
        email.typeText("m")
        XCTAssertTrue(error.waitForNonExistence(timeout: 5), "Editing clears it.")
    }

    func testATypoInTheEmailCanBeFixedWithOneTap() {
        let app = openWelcome()
        app.buttons["auth-create-account"].tap()
        let email = app.textFields["auth-email"], password = app.secureTextFields["auth-password"]
        XCTAssertTrue(email.waitForExistence(timeout: 5))
        email.tap()
        email.typeText("sam.rivera@gmial.com")
        password.tap()
        let hint = app.buttons["auth-email-suggestion"]
        XCTAssertTrue(hint.waitForExistence(timeout: 5))
        XCTAssertEqual(hint.label, "Did you mean sam.rivera@gmail.com?")
        XCTAssertEqual(email.value as? String, "sam.rivera@gmial.com", "The text never changes by itself.")
        capture("Create account, email typo", app)
        hint.tap()
        XCTAssertTrue(hint.waitForNonExistence(timeout: 5))
        XCTAssertEqual(email.value as? String, "sam.rivera@gmail.com")
        XCTAssertTrue(title(in: app, is: "Create account"))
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

    /// With a password saved for the address already, iOS asks about updating it. That belongs
    /// after "Create account", not while the suggestion is only being looked at.
    func testIOSAsksAboutASuggestedPasswordOnlyOnceTheFormIsSent() {
        let address = "viewer\(Int(Date().timeIntervalSince1970))@example.com"
        savePassword(for: address)

        let app = launchSignedOut()
        let email = app.textFields["auth-email"], password = app.secureTextFields["auth-password"]
        app.buttons["auth-create-account"].tap()
        XCTAssertTrue(email.waitForExistence(timeout: 5))
        email.tap()
        email.typeText(address)
        password.tap()
        app.buttons["auth-password-suggest"].tap()
        let fill = app.buttons["Fill Strong Password"]
        XCTAssertTrue(fill.waitForExistence(timeout: 5))
        fill.tap()
        XCTAssertTrue(app.descendants(matching: .any)["auth-password-strength"].waitForExistence(timeout: 5))
        tapPasswordEye(app)
        XCTAssertGreaterThan((app.textFields["auth-password"].value as? String)?.count ?? 0, 8)
        capture("Create account, strong password shown before sending", app, wholeScreen: true)

        app.buttons["auth-submit"].tap()
        XCTAssertTrue(app.staticTexts["Update Password?"].waitForExistence(timeout: 10))
        capture("Create account, iOS asks after sending", app, wholeScreen: true)
        dismissSavePasswordPrompt(app)
        XCTAssertTrue(app.tabBars.buttons["You"].waitForExistence(timeout: 8), "The account was created.")
    }

    func testShowingASuggestedPasswordInTheResetAsksNothing() {
        let address = "viewer\(Int(Date().timeIntervalSince1970))@example.com"
        savePassword(for: address)

        let app = launchSignedOut()
        app.buttons["auth-sign-in"].tap()
        let email = app.textFields["auth-email"]
        XCTAssertTrue(email.waitForExistence(timeout: 5))
        email.tap()
        email.typeText(address)
        let forgot = app.buttons["auth-forgot-password"]
        show(forgot, in: app)
        forgot.tap()
        XCTAssertTrue(app.buttons["reset-send"].waitForExistence(timeout: 5))
        app.buttons["reset-send"].tap()
        XCTAssertTrue(app.textFields["reset-code"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        app.typeText("12345678")
        XCTAssertTrue(app.secureTextFields["reset-new-password"].waitForExistence(timeout: 5))
        app.buttons["reset-new-password-suggest"].tap()
        let fill = app.buttons["Fill Strong Password"]
        XCTAssertTrue(fill.waitForExistence(timeout: 5))
        fill.tap()
        XCTAssertTrue(app.descendants(matching: .any)["auth-password-strength"].waitForExistence(timeout: 5))
        tapPasswordEye(app, field: "reset-new-password")
        XCTAssertGreaterThan((app.textFields["reset-new-password"].value as? String)?.count ?? 0, 8)
        capture("Reset step 3, strong password shown", app, wholeScreen: true)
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

    func testSignInSaysWhatIsMissing() {
        let app = openWelcome()
        app.buttons["auth-sign-in"].tap()
        let email = app.textFields["auth-email"], error = app.staticTexts["auth-error"]
        XCTAssertTrue(email.waitForExistence(timeout: 5))
        app.buttons["auth-submit"].tap()
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertEqual(error.label, "Enter a valid email address.")
        capture("Sign in without an email", app)
        email.tap()
        email.typeText("viewer@example.com")
        app.buttons["auth-submit"].tap()
        let missing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'Enter your password.'"), object: error)
        XCTAssertEqual(XCTWaiter.wait(for: [missing], timeout: 5), .completed)
        capture("Sign in without a password", app)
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

    /// Signs in and lets iOS keep the password.
    private func savePassword(for address: String) {
        let app = launchSignedOut()
        app.buttons["auth-sign-in"].tap()
        let email = app.textFields["auth-email"], password = app.secureTextFields["auth-password"]
        XCTAssertTrue(email.waitForExistence(timeout: 5))
        email.tap()
        email.typeText(address)
        password.tap()
        password.typeText("an older password")
        app.buttons["auth-submit"].tap()
        XCTAssertTrue(app.staticTexts["Save Password?"].waitForExistence(timeout: 10))
        let save = app.buttons["Save"]
        // A tap while the question still opens does nothing.
        for _ in 0..<3 where save.exists {
            save.tap()
            _ = save.waitForNonExistence(timeout: 2)
        }
        XCTAssertFalse(save.exists)
    }

    /// Any address and password are accepted, and no request leaves the device.
    private func launchSignedOut() -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["UI_TEST_USE_FIXTURE_REPOSITORY"] = "1"
        app.launchEnvironment["UI_TEST_PASSWORD_RESET"] = "shortResend"
        app.launch()
        let guest = app.buttons["you-sign-in"]
        if !app.buttons["auth-create-account"].waitForExistence(timeout: 5), app.tabBars.buttons["You"].exists {
            // A guest from an earlier test: this opens Sign in, with the welcome page behind it.
            app.tabBars.buttons["You"].tap()
            XCTAssertTrue(guest.waitForExistence(timeout: 6))
            guest.tap()
            back(app)
        }
        XCTAssertTrue(app.buttons["auth-create-account"].waitForExistence(timeout: 6))
        return app
    }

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

import UIKit
import XCTest

/// Password reset by emailed code, from Sign in and from Settings. A stand-in service and
/// sign-in answer everything, so nothing here reaches the network. The right code is 12345678.
final class PasswordResetUITests: WatchGuideUITestCase {
    private let password = "Late night TV 1"
    private var signInBackButton = CGRect.zero

    // MARK: Signed out

    func testCodeAndNewPasswordSignInFromTheSignInScreen() {
        let app = openReset()
        XCTAssertEqual(app.textFields["reset-email"].value as? String, "viewer@example.com")
        XCTAssertEqual(title(app).label, "Reset password")
        XCTAssertEqual(backButton(app).frame, signInBackButton, "It is a page like Sign in.")
        capture("Reset step 1", app)

        sendCode(app)
        XCTAssertTrue(app.textFields["reset-email"].waitForNonExistence(timeout: 5), "The first step has slid out.")
        XCTAssertEqual(title(app).label, "Check your email")
        XCTAssertEqual(backButton(app).frame.midX, signInBackButton.midX, accuracy: 1, "The page's own Back button is in the same place.")
        XCTAssertEqual(backButton(app).frame.midY, signInBackButton.midY, accuracy: 1)
        XCTAssertEqual(app.staticTexts["reset-subtitle"].label,
                       "If an account uses viewer@example.com, an 8\u{2011}digit code is on its way. It works for 10 minutes.")
        XCTAssertEqual(app.textFields["reset-code"].label, "8-digit code")
        XCTAssertGreaterThanOrEqual(app.buttons["reset-change-email"].frame.height, 43.99)
        XCTAssertGreaterThanOrEqual(app.buttons["reset-resend"].frame.height, 43.99)
        app.typeText("1234")
        XCTAssertEqual(app.textFields["reset-code"].value as? String, "1234")
        capture("Reset step 2", app)
        app.typeText("5678")

        XCTAssertTrue(app.secureTextFields["reset-new-password"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.textFields["reset-code"].waitForNonExistence(timeout: 5))
        XCTAssertEqual(title(app).label, "Choose a new password")
        XCTAssertEqual(app.textFields["reset-account-email"].value as? String, "viewer@example.com")
        enter(password, confirm: password, in: app)
        capture("Reset step 3", app)
        save(app, title: "Save and sign in")

        XCTAssertTrue(app.tabBars.buttons["You"].waitForExistence(timeout: 8), "The app opens signed in.")
        XCTAssertTrue(title(app).waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["auth-submit"].exists)
        capture("After the reset", app)
    }

    func testNothingIsLeftOfAFinishedReset() {
        let app = openReset()
        sendCode(app)
        app.typeText("12345678")
        XCTAssertTrue(app.secureTextFields["reset-new-password"].waitForExistence(timeout: 5))
        enter(password, confirm: password, in: app)
        app.typeText("\n") // The keyboard's Go.
        XCTAssertTrue(app.tabBars.buttons["You"].waitForExistence(timeout: 8))
        dismissSavePasswordPrompt(app)
        app.tabBars.buttons["You"].tap()
        let settings = app.buttons["you-settings"]
        XCTAssertTrue(settings.wait(for: \.isHittable, toEqual: true, timeout: 6))
        settings.tap()
        let signOut = app.buttons["settings-sign-out"]
        XCTAssertTrue(signOut.wait(for: \.isHittable, toEqual: true, timeout: 6))
        signOut.tap()
        let confirm = app.buttons["settings-confirm-sign-out"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        let signIn = app.buttons["auth-sign-in"]
        XCTAssertTrue(signIn.wait(for: \.isHittable, toEqual: true, timeout: 8))
        signIn.tap()
        XCTAssertTrue(app.textFields["auth-email"].waitForExistence(timeout: 5))
        XCTAssertFalse(title(app).waitForExistence(timeout: 2), "The last reset doesn't open again.")
    }

    func testLeavingTheCodeStepBringsTheSwipeBack() {
        let app = openReset()
        sendCode(app)
        let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
        middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 260, dy: 0)))
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertTrue(app.textFields["reset-code"].isHittable, "Nor does a swipe from the middle of the page.")
        app.buttons["reset-back"].tap()
        let email = app.textFields["reset-email"]
        XCTAssertTrue(email.wait(for: \.isHittable, toEqual: true, timeout: 5), "Back goes one step back.")
        XCTAssertEqual(email.value as? String, "viewer@example.com")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        capture("Reset step 1, back again", app)
        swipeToPreviousPage(app)
        XCTAssertTrue(app.buttons["auth-forgot-password"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        swipeToPreviousPage(app)
        XCTAssertTrue(app.staticTexts["auth-headline"].wait(for: \.isHittable, toEqual: true, timeout: 5))
    }

    func testWrongCodesCountDownThenEndTheReset() {
        let app = openReset()
        sendCode(app)
        app.typeText("11111111")
        expectError("That code isn\u{2019}t right. 4 tries left.", in: app)
        capture("Reset wrong code", app)
        // The field cleared and kept the keyboard, so the next code is typed straight in.
        for left in ["3 tries", "2 tries", "1 try"] {
            app.typeText("11111111")
            expectError("That code isn\u{2019}t right. \(left) left.", in: app)
        }
        app.typeText("11111111")
        expectError("Too many tries. Start again to get a new code.", in: app)
        XCTAssertFalse(app.textFields["reset-code"].exists)
        capture("Reset too many tries", app)
        app.buttons["reset-start-again"].tap()
        XCTAssertTrue(app.textFields["reset-code"].waitForExistence(timeout: 5), "A new code goes to the same address.")
        XCTAssertFalse(element("reset-error", in: app).exists)
    }

    func testExpiredCodeAndResendAfterTheCountdown() {
        let app = openReset(options: "shortResend")
        sendCode(app)
        let resend = app.buttons["reset-resend"]
        XCTAssertTrue(resend.exists)
        app.typeText("00000000")
        expectError("That code has expired. Send a new one.", in: app)
        XCTAssertTrue(resend.wait(for: \.isEnabled, toEqual: true, timeout: 8))
        XCTAssertEqual(resend.label, "Send again")
        capture("Reset expired code", app)
        resend.tap()
        let notice = element("reset-notice", in: app)
        XCTAssertTrue(notice.waitForExistence(timeout: 5))
        XCTAssertEqual(notice.label, "Use the code in the newest email.")
        XCTAssertFalse(resend.isEnabled)
        XCTAssertTrue(resend.label.hasPrefix("Send again in "), resend.label)
        XCTAssertFalse(element("reset-error", in: app).exists)
        capture("Reset resent code", app)
    }

    func testAFailedResendKeepsTheDigitsAndOffersTheLink() {
        let app = openReset(options: "shortResend,resendFails")
        sendCode(app)
        app.typeText("1234")
        let resend = app.buttons["reset-resend"]
        XCTAssertTrue(resend.wait(for: \.isEnabled, toEqual: true, timeout: 8))
        resend.tap()
        expectError("We can\u{2019}t send a new code right now. The last one may still work.", in: app)
        XCTAssertEqual(app.textFields["reset-code"].value as? String, "1234")
        XCTAssertTrue(app.buttons["reset-link"].exists)
        capture("Reset failed resend", app)
        typeCode("5678", in: app)
        XCTAssertTrue(app.secureTextFields["reset-new-password"].waitForExistence(timeout: 5))
    }

    func testPastingACodeWithASpaceSubmitsIt() {
        let app = openReset()
        sendCode(app)
        paste("1234 5678", into: app.textFields["reset-code"], app: app)
        XCTAssertTrue(app.secureTextFields["reset-new-password"].waitForExistence(timeout: 5))
    }

    func testASuggestedPasswordFillsBothFields() {
        let app = openReset()
        sendCode(app)
        app.typeText("12345678")
        XCTAssertTrue(app.secureTextFields["reset-new-password"].waitForExistence(timeout: 5))
        let fill = app.buttons["Fill Strong Password"]
        XCTAssertFalse(fill.waitForExistence(timeout: 3), "It would take the keyboard's place.")
        capture("Reset step 3, empty", app, wholeScreen: true)
        app.buttons["reset-new-password-suggest"].tap()
        XCTAssertTrue(fill.waitForExistence(timeout: 5))
        capture("Reset step 3, strong password suggested", app, wholeScreen: true)
        fill.tap()
        XCTAssertTrue(element("auth-password-strength", in: app).waitForExistence(timeout: 5))
        capture("Reset step 3, strong password filled", app, wholeScreen: true)
        dismissSavePasswordPrompt(app)
        // Nobody can repeat a password they never saw.
        save(app, title: "Save and sign in")
        XCTAssertTrue(app.tabBars.buttons["You"].waitForExistence(timeout: 8), "Both fields hold it.")
    }

    func testThePasswordPanelStaysClosedOnComingBackToAnEmptyField() {
        let app = openReset()
        sendCode(app)
        app.typeText("12345678")
        let password = app.secureTextFields["reset-new-password"]
        XCTAssertTrue(password.waitForExistence(timeout: 5))
        let fill = app.buttons["Fill Strong Password"]
        app.secureTextFields["reset-confirm-password"].tap()
        XCTAssertFalse(fill.waitForExistence(timeout: 3), "In the other field.")
        expectAboveTheKeyboard(app.buttons["reset-save"], in: app)
        capture("Reset confirming the password", app, wholeScreen: true)
        password.tap()
        XCTAssertFalse(fill.waitForExistence(timeout: 3), "From the other field.")
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        app.buttons["reset-back"].tap()
        let question = app.alerts["Stop resetting your password?"]
        XCTAssertTrue(question.waitForExistence(timeout: 5))
        question.buttons["Keep going"].tap()
        XCTAssertFalse(fill.waitForExistence(timeout: 3), "From the question.")

        // A password typed here stays hidden too, once shown and hidden again.
        password.tap()
        password.typeText("abc 123")
        let eye = app.buttons["reset-new-password-visibility"]
        eye.tap()
        XCTAssertTrue(app.textFields["reset-new-password"].waitForExistence(timeout: 5))
        app.secureTextFields["reset-confirm-password"].tap()
        // The page moves up for the button first.
        expectAboveTheKeyboard(app.buttons["reset-save"], in: app)
        eye.tap()
        expectStaysHidden(password, in: app)
    }

    func testTheConfirmationStaysInViewSideways() {
        let app = openReset()
        addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
        sendCode(app)
        app.typeText("12345678")
        XCTAssertTrue(app.secureTextFields["reset-new-password"].waitForExistence(timeout: 5))
        enter(password, confirm: "Late night TV 2", in: app)
        app.typeText("\n")
        let mismatch = element("reset-mismatch", in: app)
        XCTAssertTrue(mismatch.waitForExistence(timeout: 5))
        XCUIDevice.shared.orientation = .landscapeLeft
        let isTurned = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in app.frame.width > app.frame.height }, object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [isTurned], timeout: 5), .completed)
        expectAboveTheKeyboard(mismatch, in: app)
        XCTAssertGreaterThanOrEqual(app.secureTextFields["reset-confirm-password"].frame.minY,
                                    app.buttons["reset-back"].frame.maxY)
        capture("Reset mismatch sideways", app, wholeScreen: true)

        XCUIDevice.shared.orientation = .portrait
        let new = app.secureTextFields["reset-new-password"]
        new.tap()
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in app.frame.width > app.frame.height }, object: nil
        )], timeout: 5), .completed)
        expectAboveTheKeyboard(new, in: app)
        capture("Reset new password sideways", app, wholeScreen: true)
    }

    func testMismatchedPasswordsAreCaughtAndLeavingAsksFirst() {
        let app = openReset()
        sendCode(app)
        app.typeText("12345678")
        XCTAssertTrue(app.secureTextFields["reset-new-password"].waitForExistence(timeout: 5))
        enter(password, confirm: "Late night TV 2", in: app)
        app.typeText("\n")
        let mismatch = element("reset-mismatch", in: app)
        XCTAssertTrue(mismatch.waitForExistence(timeout: 5))
        expectAboveTheKeyboard(app.buttons["reset-save"], in: app)
        capture("Reset mismatch over the keyboard", app, wholeScreen: true)
        save(app, title: "Save and sign in")
        XCTAssertTrue(mismatch.exists)
        XCTAssertEqual(mismatch.label, "Those passwords don\u{2019}t match.")
        capture("Reset mismatched passwords", app)

        swipeToPreviousPage(app)
        XCTAssertTrue(mismatch.isHittable, "A swipe can't skip the question.")
        let back = app.buttons["reset-back"]
        XCTAssertEqual(back.label, "Back")
        back.tap()
        let question = app.alerts["Stop resetting your password?"]
        XCTAssertTrue(question.waitForExistence(timeout: 5))
        capture("Reset leaving question", app)
        question.buttons["Keep going"].tap()
        XCTAssertTrue(question.waitForNonExistence(timeout: 5))
        XCTAssertTrue(mismatch.exists)
        back.tap()
        XCTAssertTrue(question.waitForExistence(timeout: 5))
        question.buttons["Stop resetting"].tap()
        XCTAssertTrue(title(app).waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["auth-forgot-password"].isHittable)
    }

    func testAFailedSignInIsRetriedWithoutTyping() {
        let app = openReset(options: "signInFails")
        sendCode(app)
        app.typeText("12345678")
        XCTAssertTrue(app.secureTextFields["reset-new-password"].waitForExistence(timeout: 5))
        enter(password, confirm: password, in: app)
        save(app, title: "Save and sign in")
        expectError("Your password was changed. We couldn\u{2019}t sign you in.", in: app)
        XCTAssertFalse(app.secureTextFields["reset-new-password"].exists)
        capture("Reset sign-in failed", app)
        app.buttons["reset-try-again"].tap()
        XCTAssertTrue(app.tabBars.buttons["You"].waitForExistence(timeout: 8))
    }

    func testWhenCodesCantBeSentTheLinkIsOffered() {
        let app = openReset(options: "unavailable")
        app.buttons["reset-send"].tap()
        expectError("We can\u{2019}t send codes right now.", in: app)
        let link = app.buttons["reset-link"]
        XCTAssertTrue(link.exists)
        capture("Reset unavailable", app)
        link.tap()
        let message = element("reset-link-message", in: app)
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        XCTAssertEqual(message.label, "If an account exists for that email, a reset link is on its way.")
        capture("Reset link requested", app)
        back(app)
        XCTAssertTrue(app.buttons["auth-forgot-password"].wait(for: \.isHittable, toEqual: true, timeout: 5))
    }

    func testChangeEmailGoesBackAndASwipeOnlyLeavesTheEmailStep() {
        let app = openReset()
        sendCode(app)
        swipeToPreviousPage(app)
        XCTAssertTrue(app.textFields["reset-code"].isHittable, "A swipe doesn't throw away a requested code.")
        app.buttons["reset-change-email"].tap()
        let email = app.textFields["reset-email"]
        XCTAssertTrue(email.waitForExistence(timeout: 5))
        XCTAssertEqual(email.value as? String, "viewer@example.com")
        swipeToPreviousPage(app)
        XCTAssertTrue(title(app).waitForNonExistence(timeout: 5))
        XCTAssertEqual(app.textFields["auth-email"].value as? String, "viewer@example.com")
    }

    // MARK: Settings

    func testSettingsStartsAtTheCodeAndStaysSignedIn() {
        let app = openSettingsReset()
        XCTAssertTrue(app.textFields["reset-code"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.textFields["reset-email"].exists)
        XCTAssertFalse(app.buttons["reset-change-email"].exists)
        XCTAssertEqual(app.staticTexts["reset-subtitle"].label,
                       "We\u{2019}re sending an 8\u{2011}digit code to viewer@example.com. It works for 10 minutes.")
        typeCode("1234", in: app)
        capture("Settings reset code", app)
        typeCode("5678", in: app)
        XCTAssertTrue(app.secureTextFields["reset-new-password"].waitForExistence(timeout: 5))
        enter(password, confirm: password, in: app)
        save(app, title: "Save password")

        let notice = app.staticTexts["settings-password-changed"]
        XCTAssertTrue(notice.waitForExistence(timeout: 8))
        XCTAssertEqual(notice.label, "Password changed. You\u{2019}re still signed in.")
        XCTAssertLessThan(notice.frame.maxY, app.frame.height / 5, "Over the header, like every message.")
        XCTAssertTrue(app.buttons["settings-sign-out"].exists)
        capture("Settings after reset", app)
        let row = app.buttons["settings-reset-password"], place = row.frame
        XCTAssertTrue(notice.waitForNonExistence(timeout: 8), "It leaves by itself.")
        XCTAssertEqual(row.frame, place)
    }

    func testBackLeadsToSettings() {
        let app = openSettingsReset()
        XCTAssertTrue(app.textFields["reset-code"].waitForExistence(timeout: 5))
        app.buttons["reset-back"].tap()
        XCTAssertTrue(app.buttons["settings-reset-password"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertFalse(app.staticTexts["settings-password-changed"].exists)
        app.buttons["settings-done"].tap()
        XCTAssertTrue(app.buttons["settings-done"].waitForNonExistence(timeout: 5), "Settings can close again.")
    }

    // MARK: Large text

    func testStepsFitAtTheLargestTextSize() {
        let app = openReset(largeText: true)
        capture("Large text step 1", app)
        show(app.buttons["reset-send"], in: app)
        sendCode(app)
        let code = app.textFields["reset-code"]
        XCTAssertLessThanOrEqual(code.frame.maxX, app.frame.maxX)
        capture("Large text step 2", app)
        typeCode("11111111", in: app)
        let error = element("reset-error", in: app)
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        expectAboveTheKeyboard(code, in: app)
        let keyboardTop = app.keyboards.firstMatch.frame.minY
        XCTAssertTrue(error.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertLessThanOrEqual(error.frame.maxY, keyboardTop, "The keyboard doesn't cover the error.")
        XCTAssertGreaterThanOrEqual(error.frame.minY, app.buttons["reset-back"].frame.maxY)
        capture("Large text wrong code", app, wholeScreen: true)
        typeCode("12345678", in: app)
        XCTAssertTrue(app.secureTextFields["reset-new-password"].waitForExistence(timeout: 5))
        expectAboveTheKeyboard(app.secureTextFields["reset-new-password"], in: app)
        XCTAssertEqual(app.secureTextFields["reset-new-password"].frame.height,
                       app.secureTextFields["reset-confirm-password"].frame.height, accuracy: 1,
                       "The prompt doesn't make the field shorter.")
        capture("Large text step 3", app)
        app.swipeUp()
        capture("Large text step 3 scrolled", app)
        show(app.buttons["reset-save"], in: app)
        XCTAssertLessThanOrEqual(app.buttons["reset-save"].frame.maxX, app.frame.maxX)
    }

    // MARK: Helpers

    private func openReset(options: String = "", largeText: Bool = false) -> XCUIApplication {
        let app = launch(options: options, largeText: largeText)
        let signIn = app.buttons["auth-sign-in"]
        if signIn.waitForExistence(timeout: 5) {
            show(signIn, in: app)
            signIn.tap()
        } else {
            // A guest from an earlier run: leaving guest mode opens Sign in.
            app.tabBars.buttons["You"].tap()
            let guestSignIn = app.buttons["you-sign-in"]
            XCTAssertTrue(guestSignIn.waitForExistence(timeout: 6))
            show(guestSignIn, in: app)
            guestSignIn.tap()
        }
        let email = app.textFields["auth-email"]
        XCTAssertTrue(email.waitForExistence(timeout: 5))
        email.tap()
        email.typeText("viewer@example.com")
        signInBackButton = backButton(app).frame
        let forgot = app.buttons["auth-forgot-password"]
        show(forgot, in: app)
        forgot.tap()
        XCTAssertTrue(app.textFields["reset-email"].waitForExistence(timeout: 5))
        return app
    }

    private func openSettingsReset() -> XCUIApplication {
        let app = launch(options: "signedIn", largeText: false)
        XCTAssertTrue(app.tabBars.buttons["You"].waitForExistence(timeout: 8))
        app.tabBars.buttons["You"].tap()
        let settings = app.buttons["you-settings"]
        XCTAssertTrue(settings.wait(for: \.isHittable, toEqual: true, timeout: 6))
        settings.tap()
        let reset = app.buttons["settings-reset-password"]
        XCTAssertTrue(reset.wait(for: \.isHittable, toEqual: true, timeout: 6))
        reset.tap()
        return app
    }

    private func launch(options: String, largeText: Bool) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["UI_TEST_USE_FIXTURE_REPOSITORY"] = "1"
        app.launchEnvironment["UI_TEST_PASSWORD_RESET"] = options
        if largeText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", UIContentSizeCategory.accessibilityExtraExtraExtraLarge.rawValue]
        }
        app.launch()
        return app
    }

    private func sendCode(_ app: XCUIApplication) {
        app.buttons["reset-send"].tap()
        XCTAssertTrue(app.textFields["reset-code"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    }

    /// The page scrolls to it a moment after what made it necessary.
    private func expectAboveTheKeyboard(_ element: XCUIElement, in app: XCUIApplication, line: UInt = #line) {
        let keyboard = app.keyboards.firstMatch
        let isAbove = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in keyboard.exists && element.frame.maxY <= keyboard.frame.minY }, object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [isAbove], timeout: 5), .completed,
                       "\(element.frame) is behind the keyboard, \(keyboard.frame).", line: line)
    }

    /// Types into the field that already has focus.
    private func typeCode(_ code: String, in app: XCUIApplication) {
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        app.typeText(code)
    }

    private func enter(_ password: String, confirm: String, in app: XCUIApplication) {
        for (identifier, text) in [("reset-new-password", password), ("reset-confirm-password", confirm)] {
            let field = app.secureTextFields[identifier]
            field.tap()
            field.typeText(text)
        }
    }

    private func save(_ app: XCUIApplication, title: String) {
        let save = app.buttons["reset-save"]
        XCTAssertEqual(save.label, title)
        show(save, in: app)
        save.tap()
    }

    private func expectError(_ message: String, in app: XCUIApplication, line: UInt = #line) {
        let error = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'reset-error' AND label == %@", message)
        ).firstMatch
        XCTAssertTrue(error.waitForExistence(timeout: 5), message, line: line)
    }

    private func backButton(_ app: XCUIApplication) -> XCUIElement { app.navigationBars.buttons.firstMatch }

    private func title(_ app: XCUIApplication) -> XCUIElement { app.staticTexts["reset-title"] }

    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }
}

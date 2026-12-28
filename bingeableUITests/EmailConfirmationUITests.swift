import UIKit
import XCTest
import notify

/// Confirming and changing the account's email, from the card on Discover and from Settings. A
/// stand-in service and sign-in answer everything, so nothing here reaches the network. The right
/// code is 12345678.
final class EmailConfirmationUITests: WatchGuideUITestCase {
    private let password = "Late night TV 1"
    private let longAddress = "maximilian.alexandersson@post.example.com"

    // MARK: The card

    func testTheCardConfirmsTheEmail() {
        let app = launch()
        let card = element("confirm-email-card", in: app)
        XCTAssertTrue(card.waitForExistence(timeout: 8))
        XCTAssertEqual(app.staticTexts["confirm-email-address"].label, "viewer@example.com")
        XCTAssertLessThan(card.frame.maxY, app.staticTexts["The watch guide"].frame.minY)
        for button in ["confirm-email-send", "confirm-email-not-now", "confirm-email-fix"] {
            XCTAssertGreaterThanOrEqual(app.buttons[button].frame.height, 43.99, button)
        }
        capture("Card", app)

        app.buttons["confirm-email-send"].tap()
        XCTAssertTrue(app.textFields["email-code"].waitForExistence(timeout: 5))
        XCTAssertEqual(title(app).label, "Check your email")
        XCTAssertEqual(app.staticTexts["email-subtitle"].label,
                       "We\u{2019}re sending an 8\u{2011}digit code to viewer@example.com. It works for 10 minutes.")
        XCTAssertTrue(app.buttons["email-resend"].label.hasPrefix("Send again in "))
        XCTAssertFalse(app.tabBars.buttons["Library"].isHittable, "Nothing leads away from the page but Back.")
        typeCode("1234", in: app)
        bringBackKeyboard(app)
        capture("Code", app, wholeScreen: true)
        typeCode("5678", in: app)

        expectNotice("Email confirmed.", in: app)
        XCTAssertTrue(app.staticTexts["The watch guide"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertFalse(card.exists)
        XCTAssertTrue(app.tabBars.buttons["Library"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        capture("Discover after confirming", app)
    }

    func testNotNowPutsTheCardAway() {
        let app = launch()
        let card = element("confirm-email-card", in: app)
        XCTAssertTrue(card.waitForExistence(timeout: 8))
        app.buttons["confirm-email-not-now"].tap()
        expectNotice("You can confirm it later in Settings.", in: app)
        XCTAssertTrue(card.waitForNonExistence(timeout: 5))
        capture("Not now, message", app)
        XCTAssertTrue(app.staticTexts["app-notice"].waitForNonExistence(timeout: 7))
        app.tabBars.buttons["Library"].tap()
        app.tabBars.buttons["Discover"].tap()
        XCTAssertFalse(card.waitForExistence(timeout: 2))
        capture("Discover after Not now", app)
    }

    func testTheCardComesBackOnce() {
        for (options, isShown) in [("cardPutAway", false), ("cardIsBack", true), ("cardPutAwayTwice", false)] {
            let app = launch(options)
            XCTAssertTrue(app.staticTexts["The watch guide"].waitForExistence(timeout: 8))
            XCTAssertEqual(element("confirm-email-card", in: app).exists, isShown, options)
        }
    }

    func testTheCardIsOnlyForUnconfirmedAccounts() {
        for options in ["confirmed", "confirmedMeanwhile"] {
            let app = launch(options)
            XCTAssertTrue(app.staticTexts["The watch guide"].waitForExistence(timeout: 8))
            XCTAssertTrue(element("confirm-email-card", in: app).waitForNonExistence(timeout: 5), options)
        }
        let guest = launchGuest()
        XCTAssertTrue(guest.staticTexts["The watch guide"].waitForExistence(timeout: 8))
        XCTAssertFalse(element("confirm-email-card", in: guest).exists)
    }

    func testErrorsStayInTheCard() {
        let app = launch("dailyLimit,unavailable")
        let send = app.buttons["confirm-email-send"]
        XCTAssertTrue(send.waitForExistence(timeout: 8))
        send.tap()
        expect("confirm-email-error", "We can\u{2019}t send codes right now. Try again tomorrow.", in: app)
        capture("Card, the day's codes are used up", app)
        send.tap()
        expect("confirm-email-error", "We can\u{2019}t send codes right now. Try again later.", in: app)
        capture("Card, codes are off", app)
        send.tap()
        XCTAssertTrue(app.textFields["email-code"].waitForExistence(timeout: 5))
        app.buttons["email-back"].tap()
        XCTAssertTrue(send.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertFalse(element("confirm-email-error", in: app).exists)
    }

    func testTheCardWaitsWhileACodeIsSent() {
        let app = launch("slow")
        let send = app.buttons["confirm-email-send"]
        XCTAssertTrue(send.waitForExistence(timeout: 8))
        send.tap()
        XCTAssertTrue(send.wait(for: \.label, toEqual: "Sending", timeout: 3))
        XCTAssertFalse(app.buttons["confirm-email-not-now"].isEnabled)
        capture("Card, sending", app)
        // The page waits for whoever went elsewhere meanwhile.
        app.tabBars.buttons["Library"].tap()
        RunLoop.current.run(until: Date().addingTimeInterval(6))
        XCTAssertTrue(app.tabBars.buttons["Discover"].isHittable)
        app.tabBars.buttons["Discover"].tap()
        XCTAssertTrue(app.textFields["email-code"].waitForExistence(timeout: 5))
        typeCode("12345678", in: app)
        XCTAssertTrue(element("email-progress", in: app).waitForExistence(timeout: 3))
        capture("Code, checking", app)
        expectNotice("Email confirmed.", in: app)
    }

    func testAnEmailConfirmedElsewhereIsSaidOnTheCard() {
        let app = launch("confirmedElsewhere")
        let send = app.buttons["confirm-email-send"]
        XCTAssertTrue(send.waitForExistence(timeout: 8))
        send.tap()
        expectNotice("Email confirmed.", in: app)
        XCTAssertTrue(element("confirm-email-card", in: app).waitForNonExistence(timeout: 5))
        XCTAssertFalse(title(app).exists)
    }

    // MARK: What else comes up meanwhile

    func testTheGuestShowsQuestionWaitsForTheEmailPage() {
        // The question is due about eight seconds after the launch, the code comes after five.
        let app = launch("slow", storage: "earlier=12,account,accountSlow,details")
        let send = app.buttons["confirm-email-send"], question = app.staticTexts["guest-shows-question-title"]
        XCTAssertTrue(send.waitForExistence(timeout: 8))
        send.tap()
        XCTAssertTrue(app.textFields["email-code"].waitForExistence(timeout: 8))
        XCTAssertFalse(question.exists)
        typeCode("1234", in: app)
        XCTAssertFalse(question.waitForExistence(timeout: 10), "It would close the page.")
        XCTAssertEqual(app.textFields["email-code"].value as? String, "1234")
        typeCode("5678", in: app)
        expectNotice("Email confirmed.", in: app, timeout: 9)
        XCTAssertTrue(question.waitForExistence(timeout: 5))
        capture("Shows question after confirming", app)
    }

    func testACodeWaitsForTheGuestShowsQuestion() {
        for isAdding in [false, true] {
            let app = launch("slow", storage: "earlier=12,account,accountSlow,details")
            let send = app.buttons["confirm-email-send"], question = app.staticTexts["guest-shows-question-title"]
            let add = app.buttons["guest-shows-question-confirm"], code = app.textFields["email-code"]
            XCTAssertTrue(send.waitForExistence(timeout: 8))
            // Late enough for the question to come first.
            RunLoop.current.run(until: Date().addingTimeInterval(4))
            send.tap()
            XCTAssertTrue(send.wait(for: \.label, toEqual: "Sending", timeout: 3))
            XCTAssertTrue(question.waitForExistence(timeout: 8))
            XCTAssertFalse(code.exists)
            XCTAssertFalse(code.waitForExistence(timeout: 6), "It would be under the question.")
            XCTAssertTrue(question.exists)
            if isAdding {
                add.tap()
                XCTAssertTrue(app.tabBars.buttons["Library"].wait(for: \.isSelected, toEqual: true, timeout: 5))
                XCTAssertFalse(code.waitForExistence(timeout: 1.5))
                app.tabBars.buttons["Discover"].tap()
            } else {
                question.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(
                    forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.99))
                )
            }
            XCTAssertTrue(question.waitForNonExistence(timeout: 5))
            XCTAssertTrue(code.waitForExistence(timeout: 5))
            capture(isAdding ? "Code after adding shows" : "Code after closing the question", app)
            typeCode("12345678", in: app)
            expectNotice("Email confirmed.", in: app, timeout: 9)
        }
    }

    func testATappedAlertWaitsForTheEmailPage() {
        for isInSettings in [false, true] {
            let app = launch(storage: "account,details", alerts: "allowed,tappable")
            XCTAssertTrue(app.buttons["confirm-email-fix"].waitForExistence(timeout: 8))
            // The device has a key once its first list went out.
            RunLoop.current.run(until: Date().addingTimeInterval(4))
            if isInSettings {
                openSettings(app).tap()
            } else {
                app.buttons["confirm-email-fix"].tap()
            }
            XCTAssertTrue(title(app).waitForExistence(timeout: 5))
            notify_post("com.kovalle.bingeable.ui-test.alert-tapped.9900000")
            let show = app.navigationBars["Harbor Nine"]
            XCTAssertFalse(show.waitForExistence(timeout: 4))
            XCTAssertTrue(title(app).isHittable)
            back(app)
            XCTAssertTrue(show.waitForExistence(timeout: 8), isInSettings ? "Settings" : "Discover")
        }
    }

    func testAWrongEmailIsFixedFromTheCard() {
        let app = launch()
        let fix = app.buttons["confirm-email-fix"]
        XCTAssertTrue(fix.waitForExistence(timeout: 8))
        fix.tap()
        XCTAssertTrue(title(app).waitForExistence(timeout: 5))
        XCTAssertEqual(title(app).label, "Fix your email")
        let secret = app.secureTextFields["email-password"], email = app.textFields["email-new-address"]
        XCTAssertLessThan(secret.frame.maxY, email.frame.minY)
        app.buttons["email-send"].tap()
        expect("email-password-error", "Enter your password.", in: app)
        capture("Fix your email, no password", app)

        enter("wrong password", "omar@totally-fake.zz", in: app)
        app.buttons["email-send"].tap()
        expect("email-address-error", "We can\u{2019}t find totally-fake.zz. Check your email for a typo.", in: app)
        capture("Fix your email, no such domain", app)
        replaceEmail("omar@gmial.com", in: app)
        secret.tap()
        let suggestion = app.buttons["email-suggestion"]
        XCTAssertTrue(suggestion.waitForExistence(timeout: 5))
        XCTAssertEqual(suggestion.label, "Did you mean omar@gmail.com?")
        capture("Fix your email, suggestion", app)
        show(suggestion, in: app)
        suggestion.tap()
        XCTAssertEqual(email.value as? String, "omar@gmail.com")

        show(app.buttons["email-send"], in: app)
        app.buttons["email-send"].tap()
        expect("email-password-error", "That password isn\u{2019}t right.", in: app)
        capture("Fix your email, wrong password", app)
        secret.tap()
        secret.typeText(password)
        email.tap()
        capture("Fix your email", app)
        email.typeText("\n") // The keyboard's Send.
        XCTAssertTrue(app.textFields["email-code"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["email-subtitle"].label.contains("omar@gmail.com"))
        typeCode("12345678", in: app)
        expectNotice("Email confirmed.", in: app)
        XCTAssertFalse(element("confirm-email-card", in: app).exists)
        XCTAssertEqual(openSettings(app).label, "Signed in as omar@gmail.com")
    }

    func testRightAfterSigningInThePasswordIsNotAskedFor() {
        let app = launch("signedOut")
        let signIn = app.buttons["auth-sign-in"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 8))
        signIn.tap()
        let email = app.textFields["auth-email"]
        XCTAssertTrue(email.waitForExistence(timeout: 5))
        email.tap()
        email.typeText("omar.hadad@example.com")
        let secret = app.secureTextFields["auth-password"]
        secret.tap()
        secret.typeText(password + "\n")
        let fix = app.buttons["confirm-email-fix"]
        XCTAssertTrue(fix.waitForExistence(timeout: 8))
        dismissSavePasswordPrompt(app)
        fix.tap()
        XCTAssertTrue(app.textFields["email-new-address"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.secureTextFields["email-password"].exists)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        app.typeText("omar.haddad@example.com")
        bringBackKeyboard(app)
        capture("Fix your email, right after signing in", app)
        app.typeText("\n")
        XCTAssertTrue(app.textFields["email-code"].waitForExistence(timeout: 5))
        typeCode("12345678", in: app)
        expectNotice("Email confirmed.", in: app)
    }

    // MARK: The code

    func testWrongCodesCountDownThenANewOneIsNeeded() {
        let app = openCode()
        typeCode("11111111", in: app)
        expect("email-error", "That code isn\u{2019}t right. 4 tries left.", in: app)
        capture("Wrong code", app, wholeScreen: true)
        for left in ["3 tries", "2 tries", "1 try"] {
            typeCode("11111111", in: app)
            expect("email-error", "That code isn\u{2019}t right. \(left) left.", in: app)
        }
        typeCode("11111111", in: app)
        expect("email-error", "Too many tries. Send a new code.", in: app)
        XCTAssertFalse(app.textFields["email-code"].exists)
        capture("Too many tries", app)
        app.buttons["email-start-again"].tap()
        XCTAssertTrue(app.textFields["email-code"].waitForExistence(timeout: 5))
        XCTAssertFalse(element("email-error", in: app).exists)
    }

    func testAnExpiredCodeAndAnotherOne() {
        let app = openCode("shortResend")
        typeCode("00000000", in: app)
        expect("email-error", "That code has expired. Send a new one.", in: app)
        let resend = app.buttons["email-resend"]
        XCTAssertTrue(resend.wait(for: \.isEnabled, toEqual: true, timeout: 8))
        capture("Expired code", app)
        resend.tap()
        expect("email-notice", "Use the code in the newest email.", in: app)
        XCTAssertFalse(resend.isEnabled)
        capture("Another code", app)
    }

    func testACodeThatCannotBeCheckedKeepsItsDigits() {
        let app = openCode("shortResend,sendOffline,checkUnavailable", sends: 2)
        let resend = app.buttons["email-resend"]
        XCTAssertTrue(resend.exists)
        typeCode("12345678", in: app)
        expect("email-error", "We can\u{2019}t check codes right now. Try again in a moment.", in: app)
        XCTAssertEqual(app.textFields["email-code"].value as? String, "12345678")
        capture("Code can't be checked", app)
        app.buttons["email-try-again"].tap()
        expectNotice("Email confirmed.", in: app)
    }

    func testNoConnectionOnTheCodePage() {
        let app = openCode("checkOffline")
        typeCode("12345678", in: app)
        expect("email-error", "You\u{2019}re offline. Check your connection and try again.", in: app)
        XCTAssertEqual(app.textFields["email-code"].value as? String, "12345678")
        capture("Code page, no connection", app)
        app.buttons["email-try-again"].tap()
        expectNotice("Email confirmed.", in: app)
    }

    func testChangeEmailAndBack() {
        let app = openCode()
        app.buttons["email-change-address"].tap()
        XCTAssertTrue(app.textFields["email-new-address"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.textFields["email-code"].waitForNonExistence(timeout: 5))
        XCTAssertEqual(title(app).label, "Fix your email")
        app.buttons["email-back"].tap()
        XCTAssertTrue(app.buttons["confirm-email-send"].wait(for: \.isHittable, toEqual: true, timeout: 5))
    }

    // MARK: Settings

    func testSettingsConfirmsAnEmail() {
        let app = launch("cardPutAwayTwice")
        let row = openSettings(app)
        XCTAssertEqual(row.label, "Signed in as viewer@example.com")
        XCTAssertEqual(row.value as? String, "Not confirmed")
        capture("Settings, not confirmed", app)
        row.tap()
        XCTAssertTrue(title(app).waitForExistence(timeout: 5))
        XCTAssertEqual(title(app).label, "Confirm your email")
        XCTAssertEqual(element("email-account-address", in: app).label, "Email, viewer@example.com")
        capture("Confirm your email", app)

        app.buttons["email-fix"].tap()
        XCTAssertTrue(app.textFields["email-new-address"].waitForExistence(timeout: 5))
        app.buttons["email-back"].tap()
        XCTAssertTrue(app.buttons["email-fix"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        swipeToPreviousPage(app)
        XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 5), "The first page can be swiped away.")
        row.tap()

        XCTAssertTrue(app.buttons["email-send"].waitForExistence(timeout: 5))
        app.buttons["email-send"].tap()
        XCTAssertTrue(app.textFields["email-code"].waitForExistence(timeout: 5))
        typeCode("12345678", in: app)
        expect("settings-email-result", "Email confirmed.", in: app)
        XCTAssertNotEqual(row.value as? String, "Not confirmed")
        capture("Settings, confirmed", app)
        XCTAssertTrue(element("settings-email-result", in: app).waitForNonExistence(timeout: 10))
        app.buttons["settings-done"].tap()
        XCTAssertTrue(app.buttons["settings-done"].waitForNonExistence(timeout: 5))
    }

    func testSettingsFindsOutThatTheEmailIsConfirmed() {
        // Without the card, nothing asks before Settings opens.
        let app = launch("cardPutAwayTwice,confirmedMeanwhile")
        let row = openSettings(app)
        let isConfirmed = NSPredicate(format: "value != %@", "Not confirmed")
        wait(for: [XCTNSPredicateExpectation(predicate: isConfirmed, object: row)], timeout: 5)
        row.tap()
        XCTAssertTrue(title(app).waitForExistence(timeout: 5))
        XCTAssertEqual(title(app).label, "Change email")
    }

    func testAnAddressThatIsLongIsShownWhole() {
        var heights: [String: CGFloat] = [:]
        for address in ["viewer@example.com", "omar.hadad.home@post.example.com", longAddress] {
            let app = launch("address=\(address)")
            XCTAssertTrue(app.buttons["confirm-email-send"].waitForExistence(timeout: 8))
            XCTAssertEqual(app.staticTexts["confirm-email-address"].label, address)
            capture("Card, \(address)", app)
            app.buttons["confirm-email-send"].tap()
            XCTAssertTrue(app.textFields["email-code"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.staticTexts["email-subtitle"].label.contains(address))
            capture("Code, \(address)", app)
            app.buttons["email-back"].tap()
            let row = openSettings(app)
            XCTAssertEqual(row.label, "Signed in as \(address)")
            XCTAssertEqual(row.value as? String, "Not confirmed")
            heights[address] = row.frame.height
            capture("Settings, \(address)", app)
        }
        let confirmed = launch("confirmed,address=\(longAddress)")
        _ = openSettings(confirmed)
        capture("Settings, long and confirmed", confirmed)
        let short = heights["viewer@example.com"] ?? 0
        XCTAssertLessThan(short, 60, "One line")
        XCTAssertGreaterThan(heights["omar.hadad.home@post.example.com"] ?? 0, short + 15, "The note is under it.")
        XCTAssertGreaterThan(heights[longAddress] ?? 0, short + 35, "The address takes two lines.")
    }

    func testTheConfirmPageWhileSendingAndWithAnError() {
        let app = launch("cardPutAwayTwice,slow,dailyLimit")
        openSettings(app).tap()
        let send = app.buttons["email-send"]
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        send.tap()
        XCTAssertTrue(send.wait(for: \.label, toEqual: "Sending", timeout: 3))
        XCTAssertFalse(app.buttons["email-fix"].isEnabled)
        capture("Confirm page, sending", app)
        expect("email-error", "We can\u{2019}t send codes right now. Try again tomorrow.", in: app, timeout: 9)
        capture("Confirm page, error", app)
    }

    func testADomainThatTakesNoEmail() {
        let app = openChange()
        app.buttons["email-send"].tap()
        expect("email-password-error", "Enter your password.", in: app)
        expect("email-address-error", "Enter your new email.", in: app)
        capture("Change email, nothing entered", app)
        enter(password, "lena@takes-no-mail.zz", in: app)
        app.buttons["email-send"].tap()
        expect("email-address-error", "takes-no-mail.zz can\u{2019}t receive email. Check your email for a typo.", in: app)
        capture("Change email, domain takes no email", app)
    }

    func testWhatIsStoredNamesTheCodes() {
        let app = launch("cardPutAwayTwice")
        _ = openSettings(app)
        show(app.buttons["settings-stored-data"], in: app)
        app.buttons["settings-stored-data"].tap()
        for text in ["keep a record of the code for about a day", "stays for up to 30 days, even if you delete",
                     "copies of the code and the addresses involved",
                     "on the card that asks you to confirm your email, with your account ID", "After you ask for a password reset link"] {
            let line = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
            XCTAssertTrue(line.waitForExistence(timeout: 5), text)
        }
        capture("What Bingeable stores, top", app)
        app.swipeUp()
        capture("What Bingeable stores, further down", app)
    }

    func testSettingsChangesAConfirmedEmail() {
        let app = openChange()
        XCTAssertEqual(title(app).label, "Change email")
        enter(password, "lena@example.or", in: app)
        bringBackKeyboard(app)
        // Typing takes away the menu that a tap in the text brings up.
        app.typeText("g")
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        capture("Change email", app)
        app.buttons["email-send"].tap()
        XCTAssertTrue(app.textFields["email-code"].waitForExistence(timeout: 5))
        capture("Code to the new address", app)
        typeCode("12345678", in: app)
        expect("settings-email-result", "Email changed.", in: app)
        XCTAssertEqual(element("settings-account-email", in: app).label, "Signed in as lena@example.org")
        capture("Settings, changed", app)
    }

    func testAnAddressInUseIsOnlySaidAfterTheCode() {
        let app = openChange()
        enter(password, "taken@example.com", in: app)
        app.buttons["email-send"].tap()
        XCTAssertTrue(app.textFields["email-code"].waitForExistence(timeout: 5))
        typeCode("12345678", in: app)
        expect("email-address-error", "Another account already uses that email.", in: app)
        XCTAssertTrue(app.textFields["email-code"].waitForNonExistence(timeout: 5))
        XCTAssertEqual(title(app).label, "Change email")
        capture("Email in use", app)
        app.buttons["email-back"].firstMatch.exists ? app.buttons["email-back"].tap() : back(app)
        XCTAssertEqual(element("settings-account-email", in: app).label, "Signed in as viewer@example.com")
    }

    func testAChangeThatDoesNotWorkSaysSo() {
        let app = openChange("changeFails,changeUnclear")
        for ending in ["Change failed", "Change unclear"] {
            enter(password, "lena@example.org", in: app)
            app.buttons["email-send"].tap()
            XCTAssertTrue(app.textFields["email-code"].waitForExistence(timeout: 5))
            typeCode("12345678", in: app)
            expect("email-error", "We couldn\u{2019}t change your email. Send a new code to try again.", in: app)
            XCTAssertTrue(app.secureTextFields["email-password"].waitForExistence(timeout: 5))
            capture(ending, app)
        }
    }

    func testAChangeIsFinishedWithThePassword() {
        let app = openChange("signInFails")
        enter(password, "lena@example.org", in: app)
        app.buttons["email-send"].tap()
        XCTAssertTrue(app.textFields["email-code"].waitForExistence(timeout: 5))
        typeCode("12345678", in: app)
        let secret = app.secureTextFields["email-password"]
        XCTAssertTrue(secret.waitForExistence(timeout: 8))
        XCTAssertTrue(app.textFields["email-code"].waitForNonExistence(timeout: 5))
        XCTAssertEqual(title(app).label, "Enter your password")
        expect("email-error", "You\u{2019}re offline. Check your connection and try again.", in: app)
        capture("Password to finish", app)
        app.typeText("wrong password\n")
        expect("email-password-error", "That password isn\u{2019}t right.", in: app)
        capture("Password to finish, wrong", app)

        swipeToPreviousPage(app)
        XCTAssertTrue(secret.exists, "A swipe doesn't leave it.")
        app.buttons["email-back"].tap()
        let stay = app.alerts.buttons["Stay"]
        XCTAssertTrue(stay.waitForExistence(timeout: 5))
        capture("Leaving before it is finished", app)
        stay.tap()
        secret.tap()
        secret.typeText(password + "\n")
        expect("settings-email-result", "Email changed.", in: app)
        XCTAssertEqual(element("settings-account-email", in: app).label, "Signed in as lena@example.org")
    }

    func testLeavingAnUnfinishedChangeSignsOut() {
        let app = openPasswordToFinish("signInRefused")
        // Nobody has typed a password yet, so none is wrong.
        XCTAssertFalse(element("email-error", in: app).exists)
        XCTAssertFalse(element("email-password-error", in: app).exists)
        capture("Password to finish, plain", app)
        XCTAssertTrue(app.buttons["email-back"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        app.buttons["email-back"].tap()
        let leave = app.alerts.buttons["Sign out"]
        XCTAssertTrue(leave.waitForExistence(timeout: 5))
        leave.tap()
        XCTAssertTrue(app.buttons["auth-sign-in"].wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertFalse(app.buttons["settings-done"].exists)
    }

    func testSigningOutOfAnUnfinishedChangeWithoutAConnection() {
        // Nobody can say whether the old session still works, so only a real sign-out leaves it.
        let app = openPasswordToFinish("staysOffline,signOutFails")
        app.buttons["email-back"].tap()
        XCTAssertTrue(app.alerts.buttons["Sign out"].waitForExistence(timeout: 5))
        app.alerts.buttons["Sign out"].tap()
        let failure = app.alerts["Couldn't sign out"]
        XCTAssertTrue(failure.waitForExistence(timeout: 5))
        capture("Couldn't sign out", app)
        failure.buttons["OK"].tap()
        XCTAssertTrue(failure.waitForNonExistence(timeout: 5))
        XCTAssertEqual(title(app).label, "Enter your password")

        app.buttons["email-back"].tap()
        XCTAssertTrue(app.alerts.buttons["Sign out"].waitForExistence(timeout: 5))
        app.alerts.buttons["Sign out"].tap()
        XCTAssertTrue(app.buttons["auth-sign-in"].wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertFalse(app.buttons["settings-done"].exists)
        XCTAssertFalse(app.tabBars.buttons["Discover"].exists)
    }

    func testAChangeThatRunsCannotBeLeft() {
        let app = openChange("slow")
        enter(password, "lena@example.org", in: app)
        app.buttons["email-send"].tap()
        XCTAssertTrue(app.buttons["email-send"].wait(for: \.label, toEqual: "Sending", timeout: 3))
        capture("Change email, sending", app)
        XCTAssertTrue(app.textFields["email-code"].waitForExistence(timeout: 9))
        typeCode("12345678", in: app)
        let progress = element("email-progress", in: app)
        XCTAssertTrue(progress.waitForExistence(timeout: 3))
        XCTAssertTrue(progress.label.hasPrefix("Changing your email"), progress.label)
        XCTAssertFalse(app.buttons["email-back"].isEnabled)
        XCTAssertFalse(app.buttons["email-change-address"].isEnabled)
        capture("Email change running", app)
        expect("settings-email-result", "Email changed.", in: app, timeout: 9)
    }

    // MARK: Large text and landscape

    func testEverythingFitsAtTheLargestTextSize() {
        let app = launch("dailyLimit", largeText: true)
        let send = app.buttons["confirm-email-send"]
        XCTAssertTrue(app.staticTexts["confirm-email-address"].waitForExistence(timeout: 8))
        capture("Large text, card", app)
        show(send, in: app)
        send.tap()
        XCTAssertTrue(element("confirm-email-error", in: app).waitForExistence(timeout: 5))
        capture("Large text, card with an error", app)
        show(app.buttons["confirm-email-fix"], in: app)
        capture("Large text, card scrolled", app)
        for button in ["confirm-email-send", "confirm-email-not-now", "confirm-email-fix"] {
            XCTAssertLessThanOrEqual(app.buttons[button].frame.maxX, app.frame.maxX - 16, button)
        }
        app.buttons["confirm-email-fix"].tap()
        XCTAssertTrue(app.secureTextFields["email-password"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        capture("Large text, fix your email", app, wholeScreen: true)
        app.typeText("wrong password\n")
        app.typeText("omar@example.com")
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        capture("Large text, new email", app, wholeScreen: true)
        app.typeText("\n")
        XCTAssertTrue(element("email-password-error", in: app).waitForExistence(timeout: 5))
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        capture("Large text, wrong password", app, wholeScreen: true)
        app.typeText(password + "\n")
        app.typeText("\n")
        XCTAssertTrue(app.textFields["email-code"].waitForExistence(timeout: 8))
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        capture("Large text, code", app, wholeScreen: true)
        typeCode("11111111", in: app)
        let error = element("email-error", in: app)
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        capture("Large text, wrong code", app, wholeScreen: true)
        XCTAssertLessThanOrEqual(app.textFields["email-code"].frame.maxY, app.keyboards.firstMatch.frame.minY)
        XCTAssertLessThanOrEqual(error.frame.maxY, app.keyboards.firstMatch.frame.minY)
        typeCode("12345678", in: app)
        expectNotice("Email confirmed.", in: app)
    }

    func testSettingsAtTheLargestTextSize() {
        let app = launch(largeText: true)
        let row = openSettings(app)
        capture("Large text, Settings", app)
        XCTAssertLessThanOrEqual(row.frame.maxX, app.frame.maxX)
        show(row, in: app)
        row.tap()
        XCTAssertTrue(title(app).waitForExistence(timeout: 5))
        capture("Large text, confirm your email", app)
        app.swipeUp()
        let fix = app.buttons["email-fix"]
        XCTAssertTrue(fix.wait(for: \.isHittable, toEqual: true, timeout: 3))
        XCTAssertLessThanOrEqual(fix.frame.maxY, app.frame.maxY)
        capture("Large text, confirm your email scrolled", app)
    }

    func testFinishingAtTheLargestTextSize() {
        let app = openPasswordToFinish("signInRefused", largeText: true)
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        XCTAssertFalse(element("email-error", in: app).exists)
        capture("Large text, password to finish", app, wholeScreen: true)
        app.buttons["email-back"].tap()
        XCTAssertTrue(app.alerts.buttons["Stay"].waitForExistence(timeout: 5))
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        capture("Large text, leave question", app, wholeScreen: true)
        for button in ["Stay", "Sign out"] { XCTAssertTrue(app.alerts.buttons[button].isHittable, button) }
        app.alerts.buttons["Stay"].tap()
    }

    func testLandscape() {
        let app = launch()
        XCTAssertTrue(app.buttons["confirm-email-fix"].waitForExistence(timeout: 8))
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        capture("Landscape, card", app, wholeScreen: true)
        show(app.buttons["confirm-email-fix"], in: app)
        app.buttons["confirm-email-fix"].tap()
        XCTAssertTrue(app.secureTextFields["email-password"].waitForExistence(timeout: 5))
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        capture("Landscape, password", app, wholeScreen: true)
        app.typeText(password + "\n")
        app.typeText("omar@example.com")
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        let email = app.textFields["email-new-address"]
        expectAboveKeyboard(email, in: app)
        capture("Landscape, new email", app, wholeScreen: true)
        app.typeText("\n")
        XCTAssertTrue(app.textFields["email-code"].waitForExistence(timeout: 5))
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        expectAboveKeyboard(app.textFields["email-code"], in: app)
        capture("Landscape, code", app, wholeScreen: true)
        typeCode("12345678", in: app)
        XCTAssertTrue(app.staticTexts["app-notice"].waitForExistence(timeout: 5))
        capture("Landscape, confirmed", app, wholeScreen: true)
    }

    // MARK: Helpers

    /// `storage` and `alerts` are for `LibraryStorageUITestScript` and `SeasonAlertsUITestScript`.
    private func launch(
        _ options: String = "", largeText: Bool = false, storage: String? = nil, alerts: String? = nil
    ) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["UI_TEST_USE_FIXTURE_REPOSITORY"] = "1"
        app.launchEnvironment["UI_TEST_EMAIL_CONFIRMATION"] = options
        app.launchEnvironment["UI_TEST_STORAGE"] = storage
        app.launchEnvironment["UI_TEST_SEASON_ALERTS"] = alerts
        if largeText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", UIContentSizeCategory.accessibilityExtraExtraExtraLarge.rawValue]
        }
        app.launch()
        return app
    }

    private func openCode(_ options: String = "", sends: Int = 1) -> XCUIApplication {
        let app = launch(options)
        let send = app.buttons["confirm-email-send"]
        XCTAssertTrue(send.waitForExistence(timeout: 8))
        for tap in 1...sends {
            send.tap()
            if tap < sends { XCTAssertTrue(element("confirm-email-error", in: app).waitForExistence(timeout: 5)) }
        }
        XCTAssertTrue(app.textFields["email-code"].waitForExistence(timeout: 5))
        return app
    }

    /// Returns the row with the email.
    private func openSettings(_ app: XCUIApplication) -> XCUIElement {
        XCTAssertTrue(app.tabBars.buttons["You"].wait(for: \.isHittable, toEqual: true, timeout: 8))
        app.tabBars.buttons["You"].tap()
        let settings = app.buttons["you-settings"]
        XCTAssertTrue(settings.wait(for: \.isHittable, toEqual: true, timeout: 6))
        settings.tap()
        let row = app.buttons["settings-account-email"]
        XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 6))
        return row
    }

    /// A change that was made, and then couldn't sign in again.
    private func openPasswordToFinish(_ options: String, largeText: Bool = false) -> XCUIApplication {
        let app = openChange(options, largeText: largeText)
        let secret = app.secureTextFields["email-password"]
        XCTAssertTrue(secret.wait(for: \.isHittable, toEqual: true, timeout: 5))
        secret.tap()
        // The keyboard's buttons lead from one field to the next, also where the page has to scroll.
        app.typeText(password + "\n")
        app.typeText("lena@example.org\n")
        XCTAssertTrue(app.textFields["email-code"].waitForExistence(timeout: 8))
        typeCode("12345678", in: app)
        XCTAssertTrue(secret.waitForExistence(timeout: 8))
        XCTAssertTrue(app.textFields["email-code"].waitForNonExistence(timeout: 5))
        XCTAssertEqual(title(app).label, "Enter your password")
        return app
    }

    /// Opens changing a confirmed email.
    private func openChange(_ options: String = "", largeText: Bool = false) -> XCUIApplication {
        let app = launch(["confirmed", options].filter { !$0.isEmpty }.joined(separator: ","), largeText: largeText)
        let row = openSettings(app)
        XCTAssertNotEqual(row.value as? String, "Not confirmed")
        row.tap()
        XCTAssertTrue(app.textFields["email-new-address"].waitForExistence(timeout: 5))
        return app
    }

    private func enter(_ password: String, _ email: String, in app: XCUIApplication) {
        let secret = app.secureTextFields["email-password"]
        XCTAssertTrue(secret.wait(for: \.isHittable, toEqual: true, timeout: 5))
        secret.tap()
        secret.typeText(password)
        replaceEmail(email, in: app)
    }

    private func replaceEmail(_ text: String, in app: XCUIApplication) {
        let email = app.textFields["email-new-address"]
        email.tap()
        if let typed = email.value as? String, typed.contains("@"), typed != "name@example.com" {
            // At the end of the text, wherever the tap put the cursor.
            email.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.5)).tap()
            email.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: typed.count))
        }
        email.typeText(text)
    }

    /// Types into the field that already has focus.
    private func typeCode(_ code: String, in app: XCUIApplication) {
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        app.typeText(code)
    }

    private func expect(
        _ identifier: String, _ text: String, in app: XCUIApplication, timeout: TimeInterval = 5, line: UInt = #line
    ) {
        let message = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ AND label == %@", identifier, text)
        ).firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: timeout), text, line: line)
    }

    /// The simulator may slide the keyboard away while a test types and bring it back later. The page
    /// scrolls once it is there.
    private func expectAboveKeyboard(_ element: XCUIElement, in app: XCUIApplication, line: UInt = #line) {
        bringBackKeyboard(app)
        let isAbove = NSPredicate { _, _ in element.frame.maxY <= app.keyboards.firstMatch.frame.minY }
        let expectation = XCTNSPredicateExpectation(predicate: isAbove, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 4), .completed, line: line)
    }

    private func title(_ app: XCUIApplication) -> XCUIElement { app.staticTexts["email-title"] }

    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }
}

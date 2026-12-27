import UIKit
import XCTest

/// Deleting an account from Settings, "Deletion didn't finish" and Choose your username. Scripted
/// replies stand in for the server and sign-in, so nothing here reaches the network.
final class AccountDeletionUITests: WatchGuideUITestCase {
    private let progress = "Deleting your account\u{2026}"

    // MARK: Settings

    func testCloseLeavesTheAccountAlone() {
        let app = openSettings()
        let row = deleteRow(app)
        XCTAssertGreaterThan(row.frame.minY, app.buttons["settings-sign-out"].frame.maxY - 1, "Last in Account.")
        XCTAssertLessThan(row.frame.maxY, app.buttons["settings-stored-data"].frame.minY)
        XCTAssertGreaterThanOrEqual(row.frame.height, 43.99)
        capture("Settings with Delete account", app)
        row.tap()
        let question = app.staticTexts["delete-account-title"]
        XCTAssertTrue(question.waitForExistence(timeout: 5))
        XCTAssertEqual(question.label, "Delete your account?")
        XCTAssertFalse(app.alerts.firstMatch.exists)
        XCTAssertTrue(app.staticTexts[
            "This is permanent and happens right away. Your profile, photo, username and saved shows will be deleted."
        ].exists)
        let keep = app.buttons["delete-account-cancel"]
        XCTAssertEqual(keep.label, "Keep my account")
        XCTAssertEqual(app.buttons["delete-account-confirm"].label, "Delete account")
        XCTAssertTrue(keep.isHittable && app.buttons["delete-account-confirm"].isHittable)
        capture("Delete account question", app)
        app.buttons["delete-account-cancel"].tap()
        XCTAssertTrue(question.waitForNonExistence(timeout: 5))
        XCTAssertTrue(row.isHittable)

        // Swiping the sheet down keeps the account too.
        row.tap()
        XCTAssertTrue(keep.wait(for: \.isHittable, toEqual: true, timeout: 5))
        question.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.99)))
        XCTAssertTrue(question.waitForNonExistence(timeout: 5))
        XCTAssertFalse(element("account-deletion-progress", in: app).exists)
        XCTAssertFalse(element("settings-delete-note", in: app).exists)
        XCTAssertTrue(element("settings-account-email", in: app).exists)

        app.buttons["settings-done"].tap()
        XCTAssertTrue(app.buttons["you-sign-out"].wait(for: \.isHittable, toEqual: true, timeout: 5), "Still signed in.")
    }

    func testDeletingLandsOnTheWelcomeScreenThenAGuestYouTab() {
        let app = openSettings()
        delete(app)
        expectWelcome(app, notice: true)
        XCTAssertTrue(app.buttons["settings-done"].waitForNonExistence(timeout: 5))
        capture("Welcome after deleting", app)

        app.buttons["auth-guest"].tap()
        XCTAssertTrue(app.tabBars.buttons["You"].waitForExistence(timeout: 8))
        app.tabBars.buttons["You"].tap()
        let signIn = app.buttons["you-sign-in"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["you-sign-out"].exists)
        app.buttons["you-settings"].tap()
        XCTAssertTrue(app.buttons["settings-sign-in"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["settings-delete-account"].exists, "Guests have no account to delete.")
        app.buttons["settings-done"].tap()

        // Going on as a guest put the message away.
        XCTAssertTrue(signIn.wait(for: \.isHittable, toEqual: true, timeout: 5))
        signIn.tap()
        XCTAssertTrue(app.staticTexts["auth-title"].waitForExistence(timeout: 5))
        back(app)
        expectWelcome(app, notice: false)
    }

    func testTheMessageLeavesByItselfOrWhenDismissedAndNeverReturns() {
        var app = openSettings("holdNotice")
        delete(app)
        expectWelcome(app, notice: true)
        capture("Account deleted, welcome", app)

        // The app was closed before anyone could read it.
        app = launch("signedOut,keepSession,holdNotice")
        expectWelcome(app, notice: true)
        let notice = app.staticTexts["auth-account-deleted"], wordmark = app.staticTexts["auth-wordmark"]
        let place = wordmark.frame
        XCTAssertTrue(notice.frame.intersects(wordmark.frame), "It is over the header.")
        // Looking at Sign in doesn't put it away.
        app.buttons["auth-sign-in"].tap()
        XCTAssertTrue(app.staticTexts["auth-title"].waitForExistence(timeout: 5))
        XCTAssertTrue(notice.frame.intersects(app.navigationBars.buttons.firstMatch.frame), "It is over the header here too.")
        capture("Account deleted, Sign in", app)
        // Swiping back works with the message over the button.
        swipeToPreviousPage(app)
        expectWelcome(app, notice: true)
        let dismiss = app.buttons["auth-account-deleted-dismiss"]
        XCTAssertEqual(dismiss.label, "Dismiss")
        XCTAssertGreaterThanOrEqual(dismiss.frame.height, 43.99)
        XCTAssertGreaterThanOrEqual(dismiss.frame.width, 43.99)

        app = launch("signedOut,keepSession")
        expectWelcome(app, notice: true)
        XCTAssertTrue(notice.waitForNonExistence(timeout: 8), "It leaves by itself.")
        XCTAssertEqual(wordmark.frame, place, "It moved nothing.")

        app = launch("signedOut,keepSession")
        expectWelcome(app, notice: false)
    }

    func testTheMessageCanBeDismissed() {
        let app = openSettings("holdNotice")
        delete(app)
        expectWelcome(app, notice: true)
        app.buttons["auth-account-deleted-dismiss"].tap()
        XCTAssertTrue(app.staticTexts["auth-account-deleted"].waitForNonExistence(timeout: 5))
    }

    func testNothingInSettingsWorksWhileTheAccountIsBeingDeleted() {
        let app = openSettings("slow")
        delete(app)
        let status = element("account-deletion-progress", in: app)
        XCTAssertTrue(status.waitForExistence(timeout: 3))
        XCTAssertEqual(status.label, progress)
        capture("Settings while deleting", app)
        XCTAssertFalse(app.buttons["settings-delete-account"].exists)
        for id in ["settings-done", "settings-reset-password", "settings-sign-out", "settings-stored-data"] {
            XCTAssertFalse(app.buttons[id].isEnabled, id)
        }
        app.buttons["settings-stored-data"].tap()
        app.buttons["settings-done"].tap()
        // The swipe that closes Settings otherwise.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.62))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.62)))
        XCTAssertTrue(status.exists)
        XCTAssertTrue(app.staticTexts["settings-title"].isHittable)
        XCTAssertFalse(app.staticTexts["stored-data-heading"].exists)

        let slow = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "\(progress) This can take a minute or two.")).firstMatch
        XCTAssertTrue(slow.waitForExistence(timeout: 8))
        capture("Settings while deleting for longer", app)
        expectWelcome(app, notice: true, timeout: 25)
    }

    func testWhenNothingWasDeletedSettingsStaysOpenAndSaysSo() {
        let app = openSettings("offline,notDeployed,rateLimited")
        for message in [
            "You\u{2019}re offline. Your account wasn\u{2019}t deleted.",
            "Your account wasn\u{2019}t deleted. We can\u{2019}t delete accounts right now. Try again later.",
            "Your account wasn\u{2019}t deleted. Try again in 40 seconds."
        ] {
            delete(app)
            let note = element("settings-delete-note", in: app)
            XCTAssertTrue(note.wait(for: \.label, toEqual: message, timeout: 8), message)
            XCTAssertTrue(deleteRow(app).isEnabled)
            XCTAssertGreaterThanOrEqual(note.frame.minY, deleteRow(app).frame.maxY - 1, "Under the row.")
            capture("Not deleted: \(message.suffix(20))", app)
        }
        XCTAssertTrue(element("settings-account-email", in: app).exists)

        // The next attempt would succeed, so an earlier yes must not count for this question.
        deleteRow(app).tap()
        let keep = app.buttons["delete-account-cancel"]
        XCTAssertTrue(keep.wait(for: \.isHittable, toEqual: true, timeout: 5))
        keep.tap()
        XCTAssertTrue(keep.waitForNonExistence(timeout: 5))
        XCTAssertFalse(element("account-deletion-progress", in: app).waitForExistence(timeout: 2))
        XCTAssertTrue(deleteRow(app).isEnabled)

        app.buttons["settings-done"].tap()
        XCTAssertTrue(app.buttons["you-sign-out"].wait(for: \.isHittable, toEqual: true, timeout: 5))
    }

    // MARK: Unfinished

    func testAnUnfinishedDeletionIsAllThatShowsUntilItFinishes() {
        var app = openSettings("incomplete")
        delete(app)
        expectUnfinished(app)
        XCTAssertFalse(element("unfinished-deletion-error", in: app).exists)
        capture("Deletion didn't finish", app)

        app = launch("keepSession,unavailable,slow")
        expectUnfinished(app)
        let retry = app.buttons["unfinished-deletion-retry"]
        XCTAssertEqual(retry.label, "Try again")
        retry.tap()
        XCTAssertTrue(retry.wait(for: \.label, toEqual: progress, timeout: 3))
        XCTAssertFalse(retry.isEnabled)
        XCTAssertFalse(app.buttons["unfinished-deletion-sign-out"].isEnabled)
        let wait = app.staticTexts["unfinished-deletion-wait"]
        XCTAssertTrue(wait.waitForExistence(timeout: 8))
        XCTAssertEqual(wait.label, "This can take a minute or two.")
        capture("Trying again", app)
        let error = element("unfinished-deletion-error", in: app)
        XCTAssertTrue(error.waitForExistence(timeout: 20))
        // An earlier try may have run, so this doesn't claim that the account wasn't deleted.
        XCTAssertEqual(error.label, "We can\u{2019}t delete accounts right now. Try again later.")
        capture("Trying again failed", app)
        XCTAssertTrue(retry.isEnabled)
        retry.tap()
        XCTAssertTrue(error.waitForNonExistence(timeout: 3))
        expectWelcome(app, notice: true, timeout: 25)
    }

    func testSigningOutKeepsAnUnfinishedDeletion() {
        let app = openSettings("incomplete")
        delete(app)
        expectUnfinished(app)
        app.buttons["unfinished-deletion-sign-out"].tap()
        expectWelcome(app, notice: false)

        app.buttons["auth-sign-in"].tap()
        let email = app.textFields["auth-email"]
        XCTAssertTrue(email.waitForExistence(timeout: 5))
        email.tap()
        email.typeText("viewer@example.com")
        let password = app.secureTextFields["auth-password"]
        password.tap()
        password.typeText("Late night TV 1")
        let submit = app.buttons["auth-submit"]
        show(submit, in: app)
        submit.tap()
        // The system may offer to save the password, over the app.
        let notNow = app.buttons["Not Now"]
        if notNow.waitForExistence(timeout: 5) {
            // A tap while the question is still sliding in is lost.
            for _ in 0..<5 where notNow.exists {
                notNow.tap()
                _ = notNow.waitForNonExistence(timeout: 2)
            }
        }
        expectUnfinished(app)
    }

    func testAGivenUpDeletionIsMentionedOnceThenTheMessageLeavesByItself() {
        var app = launch("expired")
        let notice = app.staticTexts["incomplete-deletion"]
        XCTAssertTrue(notice.waitForExistence(timeout: 10))
        XCTAssertFalse(notice.waitForNonExistence(timeout: 4), "Long enough to read.")
        XCTAssertTrue(notice.waitForNonExistence(timeout: 10), "Nobody has to close it.")
        XCTAssertTrue(app.staticTexts["app-wordmark"].isHittable)

        app = launch("keepSession")
        XCTAssertTrue(app.tabBars.buttons["You"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["incomplete-deletion"].waitForExistence(timeout: 2))
    }

    func testTheGivenUpMessageCanBeClosedOrSwipedAway() {
        for isLarge in [false, true] {
            var app = launch("expired,holdNotice", largeText: isLarge)
            expectIncompleteNotice(app)
            XCTAssertTrue(app.tabBars.buttons["You"].isHittable)
            capture("Incomplete deletion notice\(isLarge ? ", large text" : "")", app)

            app = launch("keepSession,holdNotice", largeText: isLarge)
            expectIncompleteNotice(app, "Not seen for long enough yet.")
            let notice = app.staticTexts["incomplete-deletion"]
            if isLarge {
                app.buttons["incomplete-deletion-dismiss"].tap()
            } else {
                notice.swipeUp()
            }
            XCTAssertTrue(notice.waitForNonExistence(timeout: 5))
        }
    }

    func testAGivenUpDeletionIsMentionedOverChooseYourUsername() {
        let app = launch("expired,noUsername,holdNotice")
        expectIncompleteNotice(app, deleteAgain: "below")
        // No keyboard yet: it would cover the button that "below" points to.
        let link = app.buttons["choose-username-delete-account"]
        XCTAssertTrue(link.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        XCTAssertGreaterThan(link.frame.minY, app.staticTexts["incomplete-deletion"].frame.maxY)
        capture("Incomplete deletion notice, username", app)
        app.buttons["incomplete-deletion-dismiss"].tap()
        XCTAssertTrue(app.staticTexts["incomplete-deletion"].waitForNonExistence(timeout: 5))
    }

    // MARK: Choose your username

    func testAnAccountWithoutAUsernameCanBeDeleted() {
        let app = launch("noUsername,offline,slow")
        let link = app.buttons["choose-username-delete-account"]
        XCTAssertTrue(app.buttons["choose-username-sign-out"].waitForExistence(timeout: 8))
        closeKeyboard(app)
        XCTAssertTrue(link.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(link.label, "Delete account")
        XCTAssertGreaterThanOrEqual(link.frame.height, 43.99)
        capture("Choose your username", app)
        link.tap()
        let question = app.staticTexts["delete-account-title"]
        XCTAssertTrue(question.waitForExistence(timeout: 5))
        app.buttons["delete-account-cancel"].tap()
        XCTAssertTrue(question.waitForNonExistence(timeout: 5))
        capture("Choose your username without the keyboard", app)

        link.tap()
        confirm(app)
        let error = element("choose-username-delete-error", in: app)
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertEqual(error.label, "You\u{2019}re offline. Your account wasn\u{2019}t deleted.")
        capture("Choose your username, nothing deleted", app)

        show(link, in: app)
        link.tap()
        confirm(app)
        let status = element("account-deletion-progress", in: app)
        XCTAssertTrue(status.waitForExistence(timeout: 3))
        XCTAssertFalse(app.textFields["choose-username-field"].isEnabled)
        XCTAssertFalse(app.buttons["choose-username-sign-out"].isEnabled)
        capture("Choose your username while deleting", app)
        expectWelcome(app, notice: true, timeout: 25)
    }

    func testChoosingAUsername() {
        let app = launch("noUsername,usernames")
        let field = app.textFields["choose-username-field"]
        let status = app.staticTexts["choose-username-status"]
        let next = app.buttons["choose-username-continue"]
        let delete = app.buttons["choose-username-delete-account"]
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10), "It opens ready to type.")
        XCTAssertEqual(field.label, "Username")
        XCTAssertTrue(app.staticTexts["You can\u{2019}t change this later."].isHittable)
        XCTAssertEqual(app.textFields.count, 1, "The name comes on the next page.")
        XCTAssertTrue(app.buttons["choose-username-sign-out"].isHittable)
        XCTAssertLessThanOrEqual(next.frame.maxY, keyboard.frame.minY, "Continue stays above the keyboard.")
        XCTAssertFalse(next.isEnabled)
        XCTAssertTrue(delete.waitForNonExistence(timeout: 3), "It fades out as the keyboard comes.")
        capture("Choose your username 1 opens", app)

        field.typeText("sam")
        XCTAssertTrue(status.wait(for: \.label, toEqual: "That username is taken. Try another.", timeout: 5))
        XCTAssertFalse(next.isEnabled)
        capture("Choose your username 2 taken", app)

        field.typeText("_99")
        XCTAssertTrue(status.wait(for: \.label, toEqual: "Available", timeout: 5))
        XCTAssertTrue(next.isEnabled)
        XCTAssertLessThanOrEqual(next.frame.maxY, keyboard.frame.minY)
        capture("Choose your username 3 available", app)

        closeKeyboard(app)
        XCTAssertTrue(delete.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertGreaterThanOrEqual(delete.frame.minY, next.frame.maxY)
        capture("Choose your username 4 keyboard closed", app)

        next.tap()
        XCTAssertTrue(app.staticTexts["set-up-profile-title"].waitForExistence(timeout: 5))
        let name = app.textFields["edit-profile-name"]
        let create = app.buttons["set-up-profile-create"]
        XCTAssertEqual(name.label, "Display name")
        XCTAssertEqual(name.value as? String, "sam_99", "Filled in with the username.")
        XCTAssertTrue(app.buttons["edit-profile-choose-photo"].isHittable)
        XCTAssertTrue(element("edit-profile-bio", in: app).isHittable)
        XCTAssertFalse(app.keyboards.firstMatch.exists, "Nothing here has to be typed.")
        XCTAssertTrue(create.isEnabled)
        capture("Choose your username 5 set up profile", app)

        create.tap()
        XCTAssertTrue(app.tabBars.buttons["You"].waitForExistence(timeout: 8))
        app.tabBars.buttons["You"].tap()
        let identity = element("you-identity", in: app)
        XCTAssertTrue(identity.wait(for: \.label, toEqual: "@sam_99", timeout: 5), "The username, once.")
        capture("Choose your username 6 you tab", app)
        app.buttons["you-edit-avatar"].tap()
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        XCTAssertEqual(name.value as? String, "sam_99")
        XCTAssertFalse(app.buttons["edit-profile-save"].isEnabled, "The filled-in name isn't an edit.")
        capture("Choose your username 6 edit profile", app)
    }

    func testSettingUpAProfile() {
        let app = launch("noUsername,usernames")
        chooseUsername(app)
        let name = app.textFields["edit-profile-name"]
        let bio = element("edit-profile-bio", in: app)
        let create = app.buttons["set-up-profile-create"]
        app.buttons["edit-profile-name-clear"].tap()
        name.typeText("sam@home")
        XCTAssertTrue(element("edit-profile-name-error", in: app).waitForExistence(timeout: 3))
        XCTAssertFalse(create.isEnabled)
        capture("Choose your username 7 profile name error", app)
        app.staticTexts["set-up-profile-title"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "A tap on the title closes the keyboard.")
        app.buttons["edit-profile-name-clear"].tap()
        name.typeText("Sam Rivera")
        XCTAssertFalse(element("edit-profile-bio-count", in: app).exists)
        bio.tap()
        bio.typeText("Slow-burn thrillers and anything with a heist.")
        XCTAssertEqual(element("edit-profile-bio-count", in: app).label, "46 of 150 characters")
        bringBackKeyboard(app)
        expect(bio, endsAtLeast: 30, above: create)
        capture("Choose your username 7 profile typing", app)
        bio.typeText(" Mostly on Sundays, with tea and no spoilers, please. Ask me about Dark.")
        bringBackKeyboard(app)
        expect(bio, endsAtLeast: 30, above: create)
        capture("Choose your username 7 profile typing more lines", app)
        app.buttons["edit-profile-choose-photo"].coordinate(withNormalizedOffset: CGVector(dx: -0.6, dy: 0.5)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "A tap on the page closes the keyboard.")
        capture("Choose your username 7 profile filled in", app)
        create.tap()
        XCTAssertTrue(app.tabBars.buttons["You"].waitForExistence(timeout: 8))
        app.tabBars.buttons["You"].tap()
        XCTAssertTrue(element("you-identity", in: app).wait(for: \.label, toEqual: "Sam Rivera, @sam_99", timeout: 5))
        XCTAssertTrue(element("you-bio", in: app).exists)
    }

    func testSettingUpAProfileInLandscapeAndAtTheLargestTextSize() {
        var app = launch("noUsername,usernames")
        chooseUsername(app)
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(app.wait(for: \.frame.isLandscape, toEqual: true, timeout: 5))
        show(app.buttons["set-up-profile-create"], in: app)
        captureScreen("Choose your username 8 profile landscape")
        XCUIDevice.shared.orientation = .portrait

        app = launch("noUsername,usernames", largeText: true)
        chooseUsername(app)
        capture("Choose your username 8 profile large text", app)
        show(app.buttons["set-up-profile-create"], in: app)
        capture("Choose your username 8 profile large text end", app)
        app.buttons["set-up-profile-create"].tap()
        XCTAssertTrue(app.tabBars.buttons["You"].waitForExistence(timeout: 8))
    }

    func testSettingUpAProfileStartsFromWhatTheAccountHas() {
        let app = launch("noUsername,usernames,profile,photo")
        chooseUsername(app)
        XCTAssertEqual(app.textFields["edit-profile-name"].value as? String, "Sam Rivera")
        XCTAssertEqual(element("edit-profile-bio-count", in: app).label, "63 of 150 characters")
        XCTAssertTrue(app.buttons["edit-profile-choose-photo"].wait(for: \.label, toEqual: "Change photo", timeout: 5))
        XCTAssertTrue(app.buttons["edit-profile-remove-photo"].isHittable)
        capture("Choose your username 10 profile with photo", app)
        app.buttons["set-up-profile-create"].tap()
        XCTAssertTrue(app.tabBars.buttons["You"].waitForExistence(timeout: 8))
        app.tabBars.buttons["You"].tap()
        XCTAssertTrue(element("you-identity", in: app).wait(for: \.label, toEqual: "Sam Rivera, @sam_99", timeout: 5))
    }

    func testEditProfileWithAPhotoAndAtTheLargestTextSize() {
        for largeText in [false, true] {
            let app = launch("profile,photo", largeText: largeText)
            XCTAssertTrue(app.tabBars.buttons["You"].waitForExistence(timeout: 8))
            app.tabBars.buttons["You"].tap()
            let avatar = app.buttons["you-edit-avatar"]
            XCTAssertTrue(avatar.wait(for: \.isHittable, toEqual: true, timeout: 5))
            avatar.tap()
            let photo = app.buttons["edit-profile-choose-photo"]
            XCTAssertTrue(photo.wait(for: \.label, toEqual: "Change photo", timeout: 5))
            capture("Choose your username 9 edit filled\(largeText ? " large" : "")", app)
            app.swipeUp()
            XCTAssertTrue(element("edit-profile-bio", in: app).isHittable)
            capture("Choose your username 9 edit filled\(largeText ? " large" : "") end", app)
            app.swipeDown()
            let remove = app.buttons["edit-profile-remove-photo"]
            show(remove, in: app)
            remove.tap()
            XCTAssertTrue(photo.wait(for: \.label, toEqual: "Add photo", timeout: 5))
            XCTAssertTrue(app.buttons["edit-profile-save"].isEnabled)
            capture("Choose your username 9 edit save enabled\(largeText ? " large" : "")", app)
        }
    }

    func testGoingBackChangesTheUsername() {
        let app = launch("noUsername,usernames")
        chooseUsername(app)
        let name = app.textFields["edit-profile-name"]
        let bio = element("edit-profile-bio", in: app)
        let field = app.textFields["choose-username-field"]
        let status = app.staticTexts["choose-username-status"]
        bio.tap()
        bio.typeText("Anything with a heist.")
        let back = app.navigationBars.buttons.firstMatch
        XCTAssertTrue(back.isHittable)
        capture("Choose your username 11 back button", app)
        back.tap()

        XCTAssertTrue(field.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(field.value as? String, "sam_99", "Ready to edit.")
        XCTAssertTrue(status.wait(for: \.label, toEqual: "Available", timeout: 5))
        expectContinueAboveTheKeyboard(app)
        capture("Choose your username 11 went back", app)
        replaceUsername("sam_lee", app)
        app.buttons["choose-username-continue"].tap()
        XCTAssertTrue(name.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(name.value as? String, "sam_lee", "A name that was only filled in follows the username.")
        XCTAssertEqual(bio.value as? String, "Anything with a heist.")
        capture("Choose your username 11 new username", app)

        // A swipe from the edge goes back too.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.7))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.7)))
        XCTAssertTrue(field.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(status.wait(for: \.label, toEqual: "Available", timeout: 5))
        expectContinueAboveTheKeyboard(app)
        app.buttons["choose-username-continue"].tap()
        XCTAssertTrue(app.buttons["set-up-profile-create"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        app.buttons["set-up-profile-create"].tap()
        XCTAssertTrue(app.tabBars.buttons["You"].waitForExistence(timeout: 8))
        app.tabBars.buttons["You"].tap()
        XCTAssertTrue(element("you-identity", in: app).wait(for: \.label, toEqual: "@sam_lee", timeout: 5))
    }

    func testAUsernameSavedAfterAllReturnsToTheProfileAndSaysSo() {
        let app = launch("noUsername,usernames")
        let field = app.textFields["choose-username-field"]
        let status = app.staticTexts["choose-username-status"]
        let create = app.buttons["set-up-profile-create"]
        let message = element("set-up-profile-error", in: app)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        field.typeText("lost")
        XCTAssertTrue(status.wait(for: \.label, toEqual: "Available", timeout: 5))
        app.buttons["choose-username-continue"].tap()
        XCTAssertTrue(create.wait(for: \.isHittable, toEqual: true, timeout: 5))
        create.tap()
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        XCTAssertEqual(message.label, "You\u{2019}re offline. Creating your profile needs a connection.")
        capture("Choose your username 12 offline", app)
        let titleTop = app.staticTexts["set-up-profile-title"].frame.minY
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(field.wait(for: \.isHittable, toEqual: true, timeout: 5))

        // The account shows the name while another one is being typed.
        XCTAssertTrue(create.waitForExistence(timeout: 15))
        XCTAssertTrue(message.wait(for: \.label, toEqual: "Your username was already saved as @lost.", timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.navigationBars.buttons.firstMatch.exists, "It can't be changed any more.")
        XCTAssertEqual(
            app.staticTexts["set-up-profile-title"].frame.minY, titleTop, accuracy: 1,
            "The page stays put when Back goes away."
        )
        capture("Choose your username 12 already saved", app)
        create.tap()
        XCTAssertTrue(app.tabBars.buttons["You"].waitForExistence(timeout: 8))
        app.tabBars.buttons["You"].tap()
        XCTAssertTrue(element("you-identity", in: app).wait(for: \.label, toEqual: "@lost", timeout: 5))
    }

    func testClosingTheAppBeforeCreatingTheProfileAsksForTheUsernameAgain() {
        var app = launch("noUsername,usernames")
        chooseUsername(app)
        app.terminate()
        app = launch("keepSession,noUsername,usernames")
        XCTAssertTrue(app.textFields["choose-username-field"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["set-up-profile-title"].exists)
    }

    func testAUsernameThatCouldNotBeSavedSaysWhy() {
        let app = launch("noUsername,usernames")
        let field = app.textFields["choose-username-field"]
        let status = app.staticTexts["choose-username-status"]
        let next = app.buttons["choose-username-continue"]
        let create = app.buttons["set-up-profile-create"]
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        // Someone else took it after the check.
        field.typeText("late")
        XCTAssertTrue(status.wait(for: \.label, toEqual: "Available", timeout: 5))
        next.tap()
        XCTAssertTrue(create.wait(for: \.isHittable, toEqual: true, timeout: 5))
        create.tap()
        XCTAssertTrue(field.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(status.wait(for: \.label, toEqual: "That username is taken. Try another.", timeout: 5))
        XCTAssertFalse(next.isEnabled)
        expectContinueAboveTheKeyboard(app)
        capture("Choose your username just taken", app)

        // Refused, though it still looks free.
        replaceUsername("stuck", app)
        next.tap()
        XCTAssertTrue(create.wait(for: \.isHittable, toEqual: true, timeout: 5))
        create.tap()
        let error = element("set-up-profile-error", in: app)
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertEqual(error.label, "Your profile wasn\u{2019}t created. Try again.")
        XCTAssertTrue(create.isEnabled)
        XCTAssertTrue(app.navigationBars.buttons.firstMatch.isHittable)
        capture("Choose your username refused", app)
    }

    func testChooseYourUsernameInLandscapeAndAtTheLargestTextSize() {
        var app = launch("noUsername,usernames")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        let field = app.textFields["choose-username-field"]
        field.typeText("sam_99")
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(app.wait(for: \.frame.isLandscape, toEqual: true, timeout: 5))
        XCTAssertTrue(field.wait(for: \.isHittable, toEqual: true, timeout: 5))
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertLessThanOrEqual(field.frame.maxY, app.keyboards.firstMatch.frame.minY)
        captureScreen("Choose your username 6 landscape")
        closeKeyboard(app)
        for name in ["choose-username-continue", "choose-username-delete-account"] {
            show(app.buttons[name], in: app)
        }
        captureScreen("Choose your username 7 landscape end")
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(app.wait(for: \.frame.isLandscape, toEqual: false, timeout: 5))
        XCTAssertEqual(field.value as? String, "sam_99", "Rotating keeps what was typed.")
        XCTAssertEqual(app.staticTexts["choose-username-status"].label, "Available")

        app = launch("noUsername,usernames", largeText: true)
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10))
        app.textFields["choose-username-field"].typeText("sam")
        let status = app.staticTexts["choose-username-status"]
        XCTAssertTrue(status.wait(for: \.label, toEqual: "That username is taken. Try another.", timeout: 5))
        XCTAssertLessThan(status.frame.minY, keyboard.frame.minY, "The result shows while typing.")
        capture("Choose your username 8 large text", app)
        closeKeyboard(app)
        for name in ["choose-username-continue", "choose-username-delete-account"] {
            show(app.buttons[name], in: app)
        }
        capture("Choose your username 9 large text end", app)
    }

    // MARK: Largest text

    func testSettingsAndWelcomeAtTheLargestTextSize() {
        let app = openSettings("offline,slow", largeText: true)
        show(deleteRow(app), in: app)
        capture("Large text Settings", app)
        deleteRow(app).tap()
        let question = app.staticTexts["delete-account-title"]
        XCTAssertTrue(question.waitForExistence(timeout: 5))
        capture("Large text question", app)
        app.swipeUp()
        XCTAssertTrue(app.buttons["delete-account-cancel"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(app.frame.contains(app.buttons["delete-account-cancel"].frame))
        capture("Large text question, end", app)
        confirm(app)
        let note = element("settings-delete-note", in: app)
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        show(note, in: app)
        XCTAssertLessThanOrEqual(note.frame.maxX, app.frame.maxX)
        capture("Large text nothing deleted", app)

        show(deleteRow(app), in: app)
        deleteRow(app).tap()
        confirm(app)
        let status = element("account-deletion-progress", in: app)
        XCTAssertTrue(status.waitForExistence(timeout: 3))
        XCTAssertLessThanOrEqual(status.frame.maxX, app.frame.maxX)
        XCTAssertTrue(app.frame.intersects(status.frame), "The progress is where the row was.")
        RunLoop.current.run(until: Date().addingTimeInterval(6))
        capture("Large text while deleting", app)
        app.swipeUp()
        capture("Large text while deleting, scrolled", app)

        let notice = app.staticTexts["auth-account-deleted"]
        XCTAssertTrue(notice.waitForExistence(timeout: 25))
        XCTAssertTrue(app.buttons["settings-done"].waitForNonExistence(timeout: 5))
        XCTAssertLessThanOrEqual(notice.frame.maxX, app.buttons["auth-account-deleted-dismiss"].frame.minX + 1)
        capture("Large text welcome", app)
        show(app.buttons["auth-guest"], in: app)
        capture("Large text welcome, end", app)
    }

    func testWhatBingeableStoresCoversDeletingTheAccount() {
        for isLarge in [false, true] {
            let app = openSettings(largeText: isLarge)
            let row = app.buttons["settings-stored-data"]
            show(row, in: app)
            row.tap()
            let heading = app.staticTexts["If you delete your account"]
            XCTAssertTrue(heading.waitForExistence(timeout: 5))
            let kept = app.staticTexts.matching(
                NSPredicate(format: "label CONTAINS 'recently opened from Search stay on the device'")
            ).firstMatch
            XCTAssertTrue(kept.exists)
            XCTAssertTrue(kept.label.contains(
                "removed too. The last cached copies are cleared the next time you open the app."
            ))
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(
                format: "label CONTAINS 'servers keep the old account ID and the time it was deleted for about a day'"
            )).firstMatch.exists)
            if isLarge {
                // Far down the page at this size.
                let low = app.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.85))
                let high = app.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.25))
                for _ in 0..<20 where !heading.isHittable { low.press(forDuration: 0.05, thenDragTo: high) }
            }
            show(heading, in: app)
            capture("What Bingeable stores\(isLarge ? ", large text" : "")", app)
            if isLarge {
                app.swipeUp()
                capture("What Bingeable stores, large text, end", app)
            }
        }
    }

    func testUnfinishedAndUsernameAtTheLargestTextSize() {
        var app = openSettings("incomplete,unavailable", largeText: true)
        show(deleteRow(app), in: app)
        delete(app)
        XCTAssertTrue(app.staticTexts["unfinished-deletion-title"].waitForExistence(timeout: 8))
        capture("Large text unfinished", app)
        let retry = app.buttons["unfinished-deletion-retry"]
        show(retry, in: app)
        retry.tap()
        let error = element("unfinished-deletion-error", in: app)
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(error.frame.maxX, app.frame.maxX)
        show(app.buttons["unfinished-deletion-sign-out"], in: app)
        capture("Large text unfinished, end", app)

        app = launch("noUsername,offline", largeText: true)
        let link = app.buttons["choose-username-delete-account"]
        XCTAssertTrue(link.waitForExistence(timeout: 8))
        // The keyboard is open and covers the lower part, so these start above it.
        let low = app.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.55))
        let high = app.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.15))
        for _ in 0..<8 where !link.isHittable { low.press(forDuration: 0.05, thenDragTo: high) }
        XCTAssertTrue(link.isHittable)
        link.tap()
        confirm(app)
        XCTAssertTrue(element("choose-username-delete-error", in: app).waitForExistence(timeout: 5))
        for _ in 0..<2 { low.press(forDuration: 0.05, thenDragTo: high) }
        capture("Large text username, end", app)
    }

    // MARK: Helpers

    private func chooseUsername(_ app: XCUIApplication, line: UInt = #line) {
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), line: line)
        app.textFields["choose-username-field"].typeText("sam_99")
        let next = app.buttons["choose-username-continue"]
        XCTAssertTrue(next.wait(for: \.isEnabled, toEqual: true, timeout: 5), line: line)
        closeKeyboard(app)
        show(next, in: app)
        next.tap()
        XCTAssertTrue(app.staticTexts["set-up-profile-title"].waitForExistence(timeout: 5), line: line)
    }

    private func expectContinueAboveTheKeyboard(_ app: XCUIApplication, line: UInt = #line) {
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5), line: line)
        // It slides up first.
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertLessThanOrEqual(
            app.buttons["choose-username-continue"].frame.maxY, keyboard.frame.minY, line: line
        )
    }

    private func replaceUsername(_ name: String, _ app: XCUIApplication, line: UInt = #line) {
        let field = app.textFields["choose-username-field"]
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), line: line)
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        let typed = field.value as? String ?? ""
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: typed.count) + name)
        XCTAssertEqual(field.value as? String, name, line: line)
        let status = app.staticTexts["choose-username-status"]
        XCTAssertTrue(status.wait(for: \.label, toEqual: "Available", timeout: 5), line: line)
    }

    /// The whole screen. An app's own screenshot comes out cropped in landscape.
    private func captureScreen(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func closeKeyboard(_ app: XCUIApplication, line: UInt = #line) {
        bringBackKeyboard(app, line: line)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.45))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.95)))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), line: line)
    }

    /// `options` are those of the scripted deletion. Every launch but one with `keepSession`
    /// starts signed in, with nothing saved from earlier.
    private func launch(_ options: String, largeText: Bool = false) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["UI_TEST_USE_FIXTURE_REPOSITORY"] = "1"
        app.launchEnvironment["UI_TEST_ACCOUNT_DELETION"] = options
        if largeText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", UIContentSizeCategory.accessibilityExtraExtraExtraLarge.rawValue]
        }
        app.launch()
        return app
    }

    private func openSettings(_ options: String = "", largeText: Bool = false) -> XCUIApplication {
        let app = launch(options, largeText: largeText)
        XCTAssertTrue(app.tabBars.buttons["You"].waitForExistence(timeout: 8))
        app.tabBars.buttons["You"].tap()
        let settings = app.buttons["you-settings"]
        XCTAssertTrue(settings.wait(for: \.isHittable, toEqual: true, timeout: 6))
        settings.tap()
        XCTAssertTrue(app.buttons["settings-done"].wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertTrue(deleteRow(app).waitForExistence(timeout: 5))
        return app
    }

    private func deleteRow(_ app: XCUIApplication) -> XCUIElement { app.buttons["settings-delete-account"] }

    private func delete(_ app: XCUIApplication) {
        deleteRow(app).tap()
        confirm(app)
    }

    private func confirm(_ app: XCUIApplication) {
        let button = app.buttons["delete-account-confirm"]
        // A tap while the sheet is still sliding in is lost.
        if !button.wait(for: \.isHittable, toEqual: true, timeout: 3) { show(button, in: app) }
        button.tap()
    }

    private func expectWelcome(
        _ app: XCUIApplication, notice isShown: Bool, timeout: TimeInterval = 8, line: UInt = #line
    ) {
        XCTAssertTrue(app.buttons["auth-guest"].waitForExistence(timeout: timeout), line: line)
        XCTAssertFalse(app.tabBars.firstMatch.exists, line: line)
        let notice = app.staticTexts["auth-account-deleted"]
        XCTAssertEqual(notice.exists, isShown, line: line)
        if isShown { XCTAssertEqual(notice.label, "This account was deleted.", line: line) }
    }

    private func expectIncompleteNotice(
        _ app: XCUIApplication, _ message: String = "", deleteAgain: String = "in Settings", line: UInt = #line
    ) {
        let notice = app.staticTexts["incomplete-deletion"]
        XCTAssertTrue(notice.waitForExistence(timeout: 10), message, line: line)
        XCTAssertEqual(
            notice.label,
            "Your account wasn\u{2019}t fully deleted, and some of your data may be missing. You can delete it again \(deleteAgain).",
            line: line
        )
        XCTAssertTrue(app.buttons["incomplete-deletion-dismiss"].isHittable, line: line)
        XCTAssertFalse(app.staticTexts["unfinished-deletion-title"].exists, line: line)
    }

    private func expectUnfinished(_ app: XCUIApplication, line: UInt = #line) {
        let title = app.staticTexts["unfinished-deletion-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10), line: line)
        XCTAssertEqual(title.label, "Deletion didn\u{2019}t finish", line: line)
        XCTAssertTrue(app.staticTexts[
            "Some of your data may already be gone. Try again to finish deleting your account."
        ].exists, line: line)
        XCTAssertTrue(app.buttons["unfinished-deletion-retry"].wait(for: \.isHittable, toEqual: true, timeout: 5), line: line)
        XCTAssertTrue(app.buttons["unfinished-deletion-sign-out"].isHittable, line: line)
        XCTAssertFalse(app.tabBars.firstMatch.exists, line: line)
        XCTAssertFalse(app.buttons["settings-done"].exists, line: line)
        XCTAssertFalse(app.textFields["choose-username-field"].exists, line: line)
    }

    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }
}

private extension CGRect {
    var isLandscape: Bool { width > height }
}

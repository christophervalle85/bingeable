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
        let question = app.alerts["Delete your account?"]
        XCTAssertTrue(question.waitForExistence(timeout: 5))
        XCTAssertTrue(question.staticTexts[
            "This is permanent and happens right away. Your profile, photo, username and saved shows will be deleted."
        ].exists)
        XCTAssertEqual(question.buttons.count, 2)
        capture("Delete account question", app)
        question.buttons["Close"].tap()
        XCTAssertTrue(question.waitForNonExistence(timeout: 5))
        XCTAssertTrue(row.isHittable)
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
        XCTAssertFalse(app.buttons["settings-done"].exists)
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

    func testTheMessageStaysUntilDismissedAndNeverReturns() {
        var app = openSettings()
        delete(app)
        expectWelcome(app, notice: true)

        app = launch("signedOut,keepSession")
        expectWelcome(app, notice: true)
        // Looking at Sign in doesn't put it away.
        app.buttons["auth-sign-in"].tap()
        XCTAssertTrue(app.staticTexts["auth-title"].waitForExistence(timeout: 5))
        back(app)
        expectWelcome(app, notice: true)
        let dismiss = app.buttons["auth-account-deleted-dismiss"]
        XCTAssertEqual(dismiss.label, "Dismiss")
        XCTAssertGreaterThanOrEqual(dismiss.frame.height, 43.99)
        XCTAssertGreaterThanOrEqual(dismiss.frame.width, 43.99)
        dismiss.tap()
        XCTAssertTrue(app.staticTexts["auth-account-deleted"].waitForNonExistence(timeout: 5))

        app = launch("signedOut,keepSession")
        expectWelcome(app, notice: false)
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

    // MARK: Choose your username

    func testAnAccountWithoutAUsernameCanBeDeleted() {
        let app = launch("noUsername,offline,slow")
        let link = app.buttons["choose-username-delete-account"]
        XCTAssertTrue(link.waitForExistence(timeout: 8))
        XCTAssertEqual(link.label, "Delete account")
        show(link, in: app)
        XCTAssertGreaterThanOrEqual(link.frame.height, 43.99)
        capture("Choose your username", app)
        link.tap()
        let question = app.alerts["Delete your account?"]
        XCTAssertTrue(question.waitForExistence(timeout: 5))
        question.buttons["Close"].tap()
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

    // MARK: Largest text

    func testSettingsAndWelcomeAtTheLargestTextSize() {
        let app = openSettings("offline,slow", largeText: true)
        show(deleteRow(app), in: app)
        capture("Large text Settings", app)
        deleteRow(app).tap()
        let question = app.alerts["Delete your account?"]
        XCTAssertTrue(question.waitForExistence(timeout: 5))
        capture("Large text question", app)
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
                format: "label CONTAINS 'For a day or so the servers keep the old account ID and the time it was deleted'"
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
        let button = app.alerts["Delete your account?"].buttons["Delete anyway"]
        XCTAssertTrue(button.waitForExistence(timeout: 5))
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

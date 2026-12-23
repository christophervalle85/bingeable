import XCTest

/// What a person sees when the saved shows can't be opened. The app's files are never damaged:
/// `LibraryStorageUITestScript` makes a library of its own that won't open.
final class LibraryStorageUITests: WatchGuideUITestCase {
    // MARK: - A guest

    func testGuestGoesOnThenGetsEverythingBack() {
        launchAsGuest(storage: "earlier=4")
        var app = launch(storage: "keep,unreadable")
        expectTitle("Your saved shows couldn\u{2019}t be opened", in: app)
        XCTAssertFalse(app.tabBars.firstMatch.exists)
        XCTAssertFalse(app.staticTexts["storage-account-hint"].exists)
        capture("Guest, can't be opened", app)

        app.buttons["storage-retry"].tap()
        let error = app.staticTexts["storage-error"]
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertEqual(error.label, "Still couldn\u{2019}t open them. Nothing has changed.")
        capture("Guest, tried again", app)

        app.buttons["storage-continue"].tap()
        save([94605, 94997], in: app)
        openLibrary(app)
        XCTAssertTrue(app.staticTexts["library-earlier-shows"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["library-earlier-shows"].label.hasSuffix("Shows you save now are kept."))
        XCTAssertFalse(app.buttons["library-row-9900000"].exists)
        capture("Library without the earlier shows", app)

        app.buttons["library-see-choices"].tap()
        expectTitle("Your earlier shows still couldn\u{2019}t be opened", in: app)
        XCTAssertTrue(text("Nothing has been deleted. The 2 shows you\u{2019}ve saved since then are safe too.", in: app).exists)
        capture("Choices from the Library", app)
        app.buttons["storage-continue"].tap()
        XCTAssertTrue(app.buttons["library-see-choices"].wait(for: \.isHittable, toEqual: true, timeout: 5))

        // Not asked again at the next launch.
        app = launch(storage: "keep,unreadable")
        openLibrary(app)
        XCTAssertTrue(app.buttons["library-row-94605"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["library-earlier-shows"].exists)

        app = launch(storage: "keep")
        let notice = app.staticTexts["earlier-shows-back"]
        XCTAssertTrue(notice.waitForExistence(timeout: 8))
        XCTAssertEqual(notice.label, "Your earlier shows are back, along with the 2 you saved in the meantime.")
        capture("Earlier shows are back", app)
        app.buttons["earlier-shows-back-dismiss"].tap()
        XCTAssertTrue(notice.waitForNonExistence(timeout: 5))
        openLibrary(app)
        XCTAssertTrue(app.buttons["library-row-94605"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["library-earlier-shows"].exists)
        capture("Library with everything", app)
        for id in [94997, 9_900_001, 9_900_000, 9_900_003] { show(app.buttons["library-row-\(id)"], in: app) }
    }

    func testTryAgainOpensTheLibrary() {
        launchAsGuest(storage: "earlier=2")
        let app = launch(storage: "keep,unreadable=2")
        expectTitle("Your saved shows couldn\u{2019}t be opened", in: app)
        app.buttons["storage-retry"].tap()
        openLibrary(app)
        XCTAssertTrue(app.buttons["library-row-9900000"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["earlier-shows-back"].exists)
    }

    func testStartFreshAsksFirst() {
        launchAsGuest(storage: "earlier=4")
        let app = launch(storage: "keep,unreadable=2")
        app.buttons["storage-start-fresh"].tap()
        expectQuestion("Start with an empty library?", in: app)
        capture("Start fresh, asked first", app)
        app.buttons["storage-question-cancel"].tap()
        XCTAssertTrue(app.staticTexts["storage-question-title"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["storage-title"].exists)

        app.buttons["storage-start-fresh"].tap()
        answer("storage-question-confirm", in: app)
        openLibrary(app)
        XCTAssertTrue(app.staticTexts["Your library is empty"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["library-earlier-shows"].exists)
        capture("Library after starting fresh", app)
    }

    func testStartFreshFromTheLibraryKeepsNewerShows() {
        launchAsGuest(storage: "earlier=4,newer=2,unreadable")
        let app = launch(storage: "keep,unreadable=2")
        openLibrary(app)
        app.buttons["library-see-choices"].tap()
        XCTAssertTrue(text("Stops trying to open your earlier shows. You keep the 2 newer ones.", in: app).waitForExistence(timeout: 5))
        app.buttons["storage-start-fresh"].tap()
        expectQuestion("Stop trying to open your earlier shows?", in: app)
        capture("Start fresh with newer shows, asked first", app)
        answer("storage-question-confirm", in: app)
        XCTAssertTrue(app.staticTexts["library-earlier-shows"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["library-row-9900004"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["library-row-9900000"].exists)
    }

    func testStartFreshThatFailsSaysSo() {
        launchAsGuest(storage: "earlier=1")
        let app = launch(storage: "keep,unreadable,cantMove")
        app.buttons["storage-start-fresh"].tap()
        answer("storage-question-confirm", in: app)
        let error = app.staticTexts["storage-error"]
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertTrue(error.label.hasPrefix("Couldn\u{2019}t start fresh, so nothing has changed."))
        capture("Start fresh failed", app)
    }

    func testNewShowsThatCannotBeKeptAreAskedAbout() {
        launchAsGuest(storage: "earlier=1")
        let app = launch(storage: "keep,unreadable,cantKeep")
        app.buttons["storage-continue"].tap()
        expectQuestion("Shows you save won\u{2019}t be kept", in: app)
        capture("New shows can't be kept", app)
        answer("storage-question-cancel", in: app)
        XCTAssertTrue(app.staticTexts["storage-question-title"].waitForNonExistence(timeout: 5))
        app.buttons["storage-continue"].tap()
        answer("storage-question-confirm", in: app)
        openLibrary(app)
        let card = app.staticTexts["library-earlier-shows"]
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        XCTAssertTrue(card.label.hasSuffix("Shows you save now won\u{2019}t be kept."))
        capture("Library that isn't kept", app)
    }

    // MARK: - A full device

    func testFullDeviceOpensOnReturn() {
        launchAsGuest(storage: "earlier=2")
        // Fails at launch, when the app becomes active, and once by hand.
        let app = launch(storage: "keep,full=3")
        expectTitle("Your iPhone is too full to open your saved shows", in: app)
        XCTAssertFalse(app.buttons["storage-start-fresh"].exists)
        capture("Full, guest", app)
        app.buttons["storage-retry"].tap()
        XCTAssertTrue(app.staticTexts["storage-error"].waitForExistence(timeout: 5))
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5) || app.wait(for: .runningBackgroundSuspended, timeout: 5))
        app.activate()
        openLibrary(app)
        XCTAssertTrue(app.buttons["library-row-9900000"].waitForExistence(timeout: 5))
    }

    func testFullDeviceLetsAGuestLookAround() {
        launchAsGuest(storage: "earlier=2")
        let app = launch(storage: "keep,full")
        app.buttons["storage-continue"].tap()
        openLibrary(app)
        let card = app.staticTexts["library-earlier-shows"]
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        XCTAssertTrue(card.label.hasSuffix("Shows you save now won\u{2019}t be kept."))
        app.buttons["library-see-choices"].tap()
        expectTitle("Your iPhone is too full to open your saved shows", in: app)
        XCTAssertFalse(app.buttons["storage-start-fresh"].exists)
        capture("Full, choices from the Library", app)
    }

    // MARK: - An account

    func testAccountLoadsItsShows() {
        let app = launch(storage: "unreadable,account", account: "profile")
        expectTitle("Your saved shows couldn\u{2019}t be opened", in: app)
        XCTAssertEqual(app.buttons["storage-continue"].label, "Load from my account")
        XCTAssertFalse(app.buttons["storage-start-fresh"].exists)
        capture("Signed in, can't be opened", app)
        app.buttons["storage-continue"].tap()
        openLibrary(app)
        for index in 0..<3 {
            XCTAssertTrue(app.buttons["library-row-\(9_900_000 + index)"].waitForExistence(timeout: 8))
        }
        XCTAssertFalse(app.staticTexts["library-earlier-shows"].exists)
        capture("Account's shows loaded", app)
    }

    func testAccountThatCannotBeReachedLoadsLaterByItself() {
        let app = launch(storage: "unreadable,account,accountDown", account: "profile")
        app.buttons["storage-continue"].tap()
        openLibrary(app)
        let loading = element("library-account-loading", in: app)
        XCTAssertTrue(loading.waitForExistence(timeout: 5))
        capture("Getting your library", app)
        let unavailable = element("library-account-unavailable", in: app)
        XCTAssertTrue(unavailable.waitForExistence(timeout: 14))
        XCTAssertFalse(app.staticTexts["Your library is empty"].exists)
        capture("Library hasn't loaded yet", app)
        XCTAssertTrue(app.buttons["library-row-9900000"].waitForExistence(timeout: 50))
        XCTAssertFalse(unavailable.exists)
    }

    func testFullDeviceSignedIn() {
        let app = launch(storage: "full,account", account: "profile")
        expectTitle("Your iPhone is too full to open your saved shows", in: app)
        XCTAssertFalse(app.buttons["storage-start-fresh"].exists)
        capture("Full, signed in", app)
        app.buttons["storage-continue"].tap()
        openLibrary(app)
        XCTAssertTrue(app.buttons["library-row-9900000"].waitForExistence(timeout: 8))
    }

    func testSignedOutIsToldAboutAccounts() {
        let app = launch(storage: "unreadable", account: "signedOut")
        XCTAssertTrue(app.staticTexts["storage-account-hint"].waitForExistence(timeout: 8))
        capture("Signed out", app)
        app.buttons["storage-continue"].tap()
        XCTAssertTrue(app.buttons["auth-guest"].waitForExistence(timeout: 8))
    }

    // MARK: - Deleting the account

    func testDeletingAnAccountSaysWhatElseGoes() {
        var app = launch(storage: "unreadable=3,account", account: "profile")
        app.buttons["storage-continue"].tap()
        openDeleteSheet(app)
        XCTAssertTrue(text("This also deletes an older library on this device that Bingeable couldn\u{2019}t open. It may include shows you saved before you had an account.", in: app).exists)
        capture("Delete account, library can't be opened", app)
        answer("delete-account-confirm", in: app)
        XCTAssertTrue(app.staticTexts["auth-account-deleted"].waitForExistence(timeout: 10))
        app.buttons["auth-guest"].tap()
        openLibrary(app)
        XCTAssertTrue(app.staticTexts["Your library is empty"].waitForExistence(timeout: 5))

        app = launch(storage: "full,account", account: "profile")
        app.buttons["storage-continue"].tap()
        openDeleteSheet(app)
        XCTAssertTrue(text("This device is too full to open the shows saved on it. Once it has space, your account\u{2019}s shows are deleted from it too.", in: app).exists)
        capture("Delete account, device is full", app)
    }

    // MARK: - A change that can't be saved

    func testChangesThatCannotBeSavedAreToldAndDoNotHappen() {
        launchAsGuest(storage: "earlier=2")
        var app = launch(storage: "keep,cantSave=4,noSpace")
        let notice = app.staticTexts["change-not-saved"]
        func expect(_ message: String, line: UInt = #line) {
            let isShown = notice.wait(for: \.label, toEqual: message + " Your iPhone may be full.", timeout: 5)
            XCTAssertTrue(isShown, "Shows \(notice.exists ? notice.label : "nothing")", line: line)
        }

        save([94605], in: app)
        expect("Couldn\u{2019}t save this show.")
        XCTAssertEqual(app.buttons["discover-save-94605"].firstMatch.label, "Save to library")
        capture("Not saved, Discover", app)
        app.buttons["change-not-saved-dismiss"].tap()
        XCTAssertTrue(notice.waitForNonExistence(timeout: 5))
        save([94605], in: app)
        expect("Couldn\u{2019}t save this show.")

        openLibrary(app)
        let row = app.buttons["library-row-9900000"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        manageHarborNine("Move to Finished", in: app)
        expect("Couldn\u{2019}t move this show.")
        XCTAssertFalse(app.buttons["library-undo"].exists)
        capture("Not moved, Library", app)
        manageHarborNine("Remove from Library", in: app)
        expect("Couldn\u{2019}t remove this show.")
        XCTAssertTrue(row.exists)
        XCTAssertFalse(app.buttons["library-undo"].exists)
        capture("Not removed, Library", app)

        // Saving works again.
        manageHarborNine("Remove from Library", in: app)
        XCTAssertTrue(app.buttons["library-undo"].waitForExistence(timeout: 5))
        XCTAssertTrue(notice.waitForNonExistence(timeout: 5))
        XCTAssertFalse(row.exists)
        app = launch(storage: "keep")
        openLibrary(app)
        XCTAssertTrue(app.buttons["library-row-9900001"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["library-row-9900000"].exists)
        XCTAssertFalse(app.buttons["library-row-94605"].exists)
    }

    func testAnAccountsShowsThatCannotBeSavedAreNotCalledAnEmptyLibrary() {
        let app = launch(storage: "account,cantSave,noSpace", account: "profile")
        openLibrary(app)
        XCTAssertTrue(element("library-account-unavailable", in: app).waitForExistence(timeout: 8))
        XCTAssertTrue(text("Your shows are in your account, but they can\u{2019}t be saved on this iPhone right now. It may be full.", in: app).exists)
        XCTAssertFalse(element("library-empty-all", in: app).exists)
        capture("Account's shows not saved, Library", app)
    }

    func testAnUndoThatCannotBeSavedCanBeTriedAgain() {
        launchAsGuest(storage: "earlier=2")
        let app = launch(storage: "keep,savesFirst=1,cantSave=1")
        openLibrary(app)
        let row = app.buttons["library-row-9900000"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        manageHarborNine("Remove from Library", in: app)
        let undo = app.buttons["library-undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5))
        XCTAssertFalse(row.exists)
        undo.tap()
        XCTAssertTrue(app.staticTexts["change-not-saved"].waitForExistence(timeout: 5))
        XCTAssertFalse(row.exists)
        XCTAssertTrue(undo.exists)
        capture("Undo not saved, Library", app)
        undo.tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertTrue(undo.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["change-not-saved"].exists)
    }

    func testAChangeThatCannotBeSavedOnShowDetail() {
        launchAsGuest(storage: "earlier=1")
        let app = launch(storage: "keep,cantSave")
        openLibrary(app)
        let row = app.buttons["library-row-9900000"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        let shelf = app.buttons["detail-library-section"]
        XCTAssertTrue(shelf.waitForExistence(timeout: 8))
        let label = shelf.label
        shelf.tap()
        let notice = app.staticTexts["change-not-saved"]
        XCTAssertTrue(notice.waitForExistence(timeout: 5))
        XCTAssertEqual(notice.label, "Couldn\u{2019}t move this show. Try again.")
        XCTAssertEqual(shelf.label, label)
        XCTAssertFalse(app.staticTexts["Marked as finished."].exists)
        capture("Not moved, Show Detail", app)
        let back = app.navigationBars.buttons.firstMatch
        XCTAssertTrue(back.isHittable)
        XCTAssertGreaterThanOrEqual(notice.frame.minY, back.frame.maxY)
        XCTAssertTrue(notice.waitForNonExistence(timeout: 12), "It leaves by itself.")
    }

    // MARK: - Large text

    func testLargestTextReachesEveryChoice() {
        var app = launch(storage: "unreadable", account: "signedOut", largeText: true)
        expectTitle("Your saved shows couldn\u{2019}t be opened", in: app)
        capture("Largest text, top", app)
        show(app.buttons["storage-continue"], in: app)
        capture("Largest text, middle", app)
        show(app.buttons["storage-start-fresh"], in: app)
        capture("Largest text, bottom", app)
        app.buttons["storage-start-fresh"].tap()
        XCTAssertTrue(app.staticTexts["storage-question-title"].waitForExistence(timeout: 5))
        capture("Largest text, question", app)
        show(app.buttons["storage-question-cancel"], in: app)
        capture("Largest text, question's buttons", app)

        launchAsGuest(storage: "earlier=1,newer=1,unreadable")
        app = launch(storage: "keep,unreadable", largeText: true)
        openLibrary(app)
        XCTAssertTrue(app.buttons["library-see-choices"].waitForExistence(timeout: 5))
        capture("Largest text, Library", app)

        app = launch(storage: "keep", largeText: true)
        XCTAssertTrue(app.staticTexts["earlier-shows-back"].waitForExistence(timeout: 8))
        capture("Largest text, shows are back", app)

        app = launch(storage: "keep,cantSave,noSpace", largeText: true)
        save([94605], in: app)
        XCTAssertTrue(app.staticTexts["change-not-saved"].waitForExistence(timeout: 5))
        capture("Largest text, not saved", app)
    }

    // MARK: - Helpers

    /// The accounts are scripted too, so this never touches the sign-in the simulator has.
    @discardableResult
    private func launch(storage: String, account: String = "keepSession,signedOut", largeText: Bool = false) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment = [
            "UI_TEST_USE_FIXTURE_REPOSITORY": "1",
            "UI_TEST_STORAGE": storage,
            "UI_TEST_ACCOUNT_DELETION": account
        ]
        if largeText {
            app.launchArguments += [
                "-UIPreferredContentSizeCategoryName", UIContentSizeCategory.accessibilityExtraExtraExtraLarge.rawValue
            ]
        }
        app.launch()
        return app
    }

    /// Leaves a guest with a library behind, for the next launch to fail on. Newer shows are only
    /// left behind if the library is `unreadable` already.
    private func launchAsGuest(storage: String) {
        let app = launch(storage: storage, account: "signedOut")
        let guest = app.buttons["auth-guest"]
        XCTAssertTrue(guest.waitForExistence(timeout: 8))
        guest.tap()
        XCTAssertTrue(app.tabBars.buttons["Discover"].waitForExistence(timeout: 8))
        app.terminate()
    }

    private func expectTitle(_ title: String, in app: XCUIApplication, line: UInt = #line) {
        let element = app.staticTexts["storage-title"]
        XCTAssertTrue(element.waitForExistence(timeout: 8), line: line)
        XCTAssertEqual(element.label, title, line: line)
    }

    private func expectQuestion(_ title: String, in app: XCUIApplication, line: UInt = #line) {
        let element = app.staticTexts["storage-question-title"]
        XCTAssertTrue(element.waitForExistence(timeout: 5), line: line)
        XCTAssertEqual(element.label, title, line: line)
        XCTAssertTrue(app.buttons["storage-question-confirm"].wait(for: \.isHittable, toEqual: true, timeout: 5), line: line)
    }

    private func answer(_ button: String, in app: XCUIApplication, line: UInt = #line) {
        // A tap while the sheet is still sliding in is lost.
        XCTAssertTrue(app.buttons[button].wait(for: \.isHittable, toEqual: true, timeout: 5), line: line)
        app.buttons[button].tap()
    }

    private func save(_ ids: [Int], in app: XCUIApplication, line: UInt = #line) {
        for id in ids {
            let bookmark = app.buttons["discover-save-\(id)"].firstMatch
            XCTAssertTrue(bookmark.waitForExistence(timeout: 8), line: line)
            show(bookmark, in: app, line: line)
            bookmark.tap()
        }
    }

    private func openLibrary(_ app: XCUIApplication, line: UInt = #line) {
        let tab = app.tabBars.buttons["Library"]
        XCTAssertTrue(tab.wait(for: \.isHittable, toEqual: true, timeout: 10), line: line)
        tab.tap()
    }

    private func manageHarborNine(_ action: String, in app: XCUIApplication, line: UInt = #line) {
        let manage = app.buttons["Manage Harbor Nine"].firstMatch
        XCTAssertTrue(manage.wait(for: \.isHittable, toEqual: true, timeout: 5), line: line)
        manage.tap()
        XCTAssertTrue(app.buttons[action].wait(for: \.isHittable, toEqual: true, timeout: 5), line: line)
        app.buttons[action].tap()
    }

    private func openDeleteSheet(_ app: XCUIApplication, line: UInt = #line) {
        let you = app.tabBars.buttons["You"]
        XCTAssertTrue(you.wait(for: \.isHittable, toEqual: true, timeout: 10), line: line)
        you.tap()
        for button in ["you-settings", "settings-delete-account"] {
            XCTAssertTrue(app.buttons[button].wait(for: \.isHittable, toEqual: true, timeout: 6), line: line)
            app.buttons[button].tap()
        }
        XCTAssertTrue(app.buttons["delete-account-confirm"].wait(for: \.isHittable, toEqual: true, timeout: 6), line: line)
    }

    /// Subscripts take no more than 128 characters.
    private func text(_ label: String, in app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }
}

import XCTest
import notify

/// Season alerts, with a server that stays on the device (`SeasonAlertsUITestScript`).
final class SeasonAlertsUITests: WatchGuideUITestCase {
    private var app = XCUIApplication()

    func testTurningAlertsOffAndOn() {
        launch(alerts: "allowed")
        openSettings()
        let row = app.switches["settings-season-alerts"]
        XCTAssertEqual(row.label, "Season alerts")
        assertValue(row, "1")
        XCTAssertTrue(app.staticTexts["When a new season starts, and when every episode is out."].exists)
        // Between Account and Privacy.
        XCTAssertGreaterThan(row.frame.minY, app.buttons["settings-sign-in"].frame.maxY)
        XCTAssertLessThan(row.frame.maxY, app.buttons["settings-stored-data"].frame.minY)
        capture("Switch on", app)

        row.tap()
        assertValue(row, "0")
        expectNote("Season alerts are off. Your list of shows was deleted from Bingeable\u{2019}s servers. Your saved shows are still on this iPhone.")
        capture("Switch off", app)

        // Only said on the visit that turned them off.
        app.buttons["settings-done"].tap()
        openSettings()
        assertValue(row, "0")
        XCTAssertFalse(note.exists)
        row.tap()
        assertValue(row, "1")
    }

    func testTurningAlertsOffOfflineSaysItFinishesLater() {
        launch(alerts: "allowed,offline")
        openSettings()
        app.switches["settings-season-alerts"].tap()
        let text = "Season alerts are off. Your list of shows will be deleted from Bingeable\u{2019}s servers the next time you open Bingeable with a connection. Your saved shows are still on this iPhone."
        expectNote(text)
        capture("Finishes when online", app)

        launch(alerts: "keep,offline", keepsEverything: true)
        openSettings()
        assertValue(app.switches["settings-season-alerts"], "0")
        expectNote(text)
    }

    func testBlockedAlertsOpenTheDeviceSettingsAndComeBackOn() {
        launch(alerts: "denied,allowedLater")
        openSettings()
        let row = app.switches["settings-season-alerts"]
        assertValue(row, "0")
        capture("Switch blocked", app)
        row.tap()
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        XCTAssertTrue(settings.wait(for: .runningForeground, timeout: 10))
        app.activate()
        assertValue(row, "1")
    }

    func testAnsweringTheQuestionTurnsTheSwitchOn() {
        launch(alerts: "notAsked")
        openSettings()
        // The question at the first opening was answered yes.
        assertValue(app.switches["settings-season-alerts"], "1")
    }

    func testATapThatOpenedTheAppWaitsForTheGuestAndOpensTheShow() {
        launch(alerts: "tapped=9900000", entersApp: false)
        XCTAssertTrue(app.buttons["auth-guest"].waitForExistence(timeout: 8))
        app.buttons["auth-guest"].tap()
        // Nobody was a guest when it was tapped, so it belongs to no one.
        XCTAssertTrue(app.tabBars.buttons["Discover"].wait(for: \.isSelected, toEqual: true, timeout: 8))
        waitForFirstSet()

        launch(alerts: "keep,tapped=9900000", keepsEverything: true, entersApp: false)
        XCTAssertTrue(app.navigationBars["Harbor Nine"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.tabBars.buttons["Library"].isSelected)
        capture("Tap on one show", app)
        back(app)
        XCTAssertTrue(app.buttons["library-row-9900004"].waitForExistence(timeout: 5))

        launch(alerts: "keep,tapped", keepsEverything: true, entersApp: false)
        XCTAssertTrue(app.staticTexts["library-section-newUpdates"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.tabBars.buttons["Library"].isSelected)
        capture("Tap on several shows", app)
    }

    func testATappedShowThatIsNotSavedOpensToo() {
        launch(alerts: "allowed")
        waitForFirstSet()
        launch(alerts: "keep,tapped=9900011", keepsEverything: true, entersApp: false)
        XCTAssertTrue(app.navigationBars["Second Harbor"].waitForExistence(timeout: 8))
    }

    func testATapWhileTheAppIsOpenOrInTheBackgroundReplacesTheShowOnScreen() {
        launch(alerts: "allowed,tappable")
        waitForFirstSet()
        tapAlert("9900000")
        XCTAssertTrue(app.navigationBars["Harbor Nine"].waitForExistence(timeout: 8))
        // With one show's page open, and nothing else in between.
        tapAlert("9900004")
        XCTAssertTrue(app.navigationBars["Tin Comet"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.navigationBars["Harbor Nine"].exists)

        app.tabBars.buttons["Discover"].tap()
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 8))
        app.activate()
        tapAlert("9900000")
        XCTAssertTrue(app.navigationBars["Harbor Nine"].waitForExistence(timeout: 8))
        back(app)
        XCTAssertTrue(app.buttons["library-row-9900004"].waitForExistence(timeout: 5))
    }

    func testATappedAlertOpensItsSeason() {
        launch(alerts: "allowed,tappable", news: true)
        waitForFirstSet()
        tapAlert("9900001.4")
        XCTAssertTrue(app.navigationBars["The Long Orchard"].waitForExistence(timeout: 8))
        expectSeason(4)
        capture("Ready, season 4", app)

        // One that was cut off comes into view when it is picked.
        app.buttons["Season 1"].tap()
        expectSeason(1)
        // A season the show doesn't have changes nothing.
        tapAlert("9900001.9")
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        expectSeason(1)
        app.swipeDown()
        app.swipeDown()
        tapAlert("9900001.4")
        expectSeason(4)

        tapAlert("9900005.4.starts")
        XCTAssertTrue(app.navigationBars["Night Ferry"].waitForExistence(timeout: 8))
        expectSeason(4)
        XCTAssertFalse(app.descendants(matching: .any)["Loading Season 4 episodes"].exists)
        capture("Starts, season 4", app)

        // Opened from the Library afterwards, the same page starts at the top.
        tapAlert("9900001.4")
        XCTAssertTrue(app.navigationBars["The Long Orchard"].waitForExistence(timeout: 8))
        expectSeason(4)
        back(app)
        let row = app.buttons["library-row-9900001"].firstMatch
        XCTAssertTrue(app.navigationBars["The Long Orchard"].waitForNonExistence(timeout: 5))
        show(row, in: app)
        row.tap()
        XCTAssertTrue(app.navigationBars["The Long Orchard"].waitForExistence(timeout: 8))
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        XCTAssertGreaterThan(seasonsTitle.minY, app.frame.midY)
        XCTAssertTrue(app.buttons["Season 1"].isSelected)
    }

    func testComingBackToThePageStaysWhereThePersonWas() {
        launch(alerts: "allowed,tappable", news: true)
        waitForFirstSet()
        tapAlert("9900001.4")
        XCTAssertTrue(app.navigationBars["The Long Orchard"].waitForExistence(timeout: 8))
        expectSeason(4)
        let two = app.buttons["Season 2"]
        two.tap()
        XCTAssertTrue(two.wait(for: \.isSelected, toEqual: true, timeout: 5))
        for _ in 0..<3 { app.swipeDown() }
        let place = seasonsTitle.minY
        XCTAssertGreaterThan(place, app.frame.midY)

        app.tabBars.buttons["Discover"].tap()
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        app.tabBars.buttons["Library"].tap()
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        XCTAssertTrue(two.isSelected)
        XCTAssertEqual(seasonsTitle.minY, place, accuracy: 1)

        // The same alert tapped again is a new one.
        tapAlert("9900001.4")
        expectSeason(4)
    }

    func testLeavingBeforeTheDetailsArriveStillOpensTheSeason() {
        launch(alerts: "allowed", storage: "earlier=12,details", account: "signedOut")
        XCTAssertTrue(app.buttons["auth-guest"].waitForExistence(timeout: 8))
        app.buttons["auth-guest"].tap()
        waitForFirstSet()
        launch(alerts: "keep,tapped=9900011.3", slowDetails: true, keepsEverything: true, entersApp: false)
        XCTAssertTrue(app.staticTexts["Checking seasons\u{2026}"].waitForExistence(timeout: 8))
        app.tabBars.buttons["Discover"].tap()
        XCTAssertFalse(app.buttons["Season 3"].exists)
        RunLoop.current.run(until: Date().addingTimeInterval(5))
        app.tabBars.buttons["Library"].tap()
        expectSeason(3)
    }

    func testATappedAlertOpensItsSeasonOnceTheDetailsArrive() {
        launch(alerts: "allowed", news: true)
        waitForFirstSet()
        launch(alerts: "keep,tapped=9900001.4", news: true, slowDetails: true, keepsEverything: true, entersApp: false)
        XCTAssertTrue(app.navigationBars["The Long Orchard"].waitForExistence(timeout: 8))
        expectSeason(4)

        // Not for someone who is already moving through the page.
        launch(alerts: "allowed", storage: "earlier=12,details", account: "signedOut")
        XCTAssertTrue(app.buttons["auth-guest"].waitForExistence(timeout: 8))
        app.buttons["auth-guest"].tap()
        waitForFirstSet()
        launch(alerts: "keep,tapped=9900011.3", slowDetails: true, keepsEverything: true, entersApp: false)
        XCTAssertTrue(app.staticTexts["Checking seasons\u{2026}"].waitForExistence(timeout: 8))
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        from.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.42)))
        XCTAssertTrue(app.buttons["Season 3"].waitForExistence(timeout: 8))
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        XCTAssertGreaterThan(seasonsTitle.minY, app.frame.midY)
        XCTAssertTrue(app.buttons["Season 3"].isSelected)
    }

    func testATappedAlertOpensItsSeasonAtTheLargestText() {
        launch(alerts: "allowed", news: true)
        waitForFirstSet()
        // "Season 4 Upcoming" is the widest a chip gets.
        launch(alerts: "keep,tapped=9900005.4.starts", news: true, keepsEverything: true, entersApp: false, largeText: true)
        XCTAssertTrue(app.navigationBars["Night Ferry"].waitForExistence(timeout: 8))
        expectSeason(4)
        capture("Largest text, season 4", app)
    }

    func testAnAlertAboutSeveralShowsOpensTheTopOfTheLibrary() {
        launch(alerts: "allowed,tappable", news: true)
        waitForFirstSet()
        let updates = app.staticTexts["library-section-newUpdates"]
        let library = app.tabBars.buttons["Library"], discover = app.tabBars.buttons["Discover"]
        library.tap()
        XCTAssertTrue(updates.waitForExistence(timeout: 8))
        let top = updates.frame.minY
        func scrollDown() {
            app.swipeUp()
            app.swipeUp()
            RunLoop.current.run(until: Date().addingTimeInterval(1))
            XCTAssertLessThan(updates.frame.minY, 0)
        }
        func expectTop(line: UInt = #line) {
            RunLoop.current.run(until: Date().addingTimeInterval(1.5))
            XCTAssertTrue(library.isSelected, line: line)
            XCTAssertTrue(updates.isHittable, line: line)
            XCTAssertEqual(updates.frame.minY, top, accuracy: 1, line: line)
        }

        scrollDown()
        capture("Scrolled down", app)
        tapAlert("")
        expectTop()
        capture("Tap on several shows", app)

        // The tab, and closing a show's page, keep the place.
        scrollDown()
        let place = updates.frame.minY
        discover.tap()
        library.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertEqual(updates.frame.minY, place, accuracy: 1)
        let row = app.buttons["library-row-9900002"].firstMatch
        XCTAssertTrue(row.isHittable)
        row.tap()
        XCTAssertTrue(app.navigationBars["Low Tide"].waitForExistence(timeout: 8))
        back(app)
        XCTAssertTrue(app.navigationBars["Low Tide"].waitForNonExistence(timeout: 5))
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertEqual(updates.frame.minY, place, accuracy: 1)

        // Also when a show has left "New updates" meanwhile.
        tapAlert("9900004")
        XCTAssertTrue(app.navigationBars["Tin Comet"].waitForExistence(timeout: 8))
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        back(app)
        XCTAssertTrue(app.navigationBars["Tin Comet"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Tin Comet, Season 2 is out"].exists)
        XCTAssertLessThan(updates.frame.minY, 0)

        // With a show's page open, and from another tab.
        show(row, in: app)
        row.tap()
        XCTAssertTrue(app.navigationBars["Low Tide"].waitForExistence(timeout: 8))
        tapAlert("")
        XCTAssertTrue(app.navigationBars["Low Tide"].waitForNonExistence(timeout: 5))
        expectTop()
        scrollDown()
        discover.tap()
        tapAlert("")
        expectTop()
    }

    func testWithoutTheEarlierShowsNoListIsSent() {
        launch(alerts: "allowed,tappable", storage: "earlier=4,newer=2,unreadable,details", account: "signedOut")
        XCTAssertTrue(app.buttons["auth-guest"].waitForExistence(timeout: 8))
        app.buttons["auth-guest"].tap()
        waitForFirstSet()
        // The phone has no key, so no alert can be for it.
        tapAlert("9900004")
        XCTAssertFalse(app.navigationBars["Tin Comet"].waitForExistence(timeout: 3))
        app.tabBars.buttons["Library"].tap()
        XCTAssertTrue(app.staticTexts["library-earlier-shows"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["library-row-9900004"].exists)
    }

    func testTheLastOfTwoTapsOnShowsThatAreNotSavedOpens() {
        launch(alerts: "allowed,tappable", storage: "account,details,slowDetails")
        waitForFirstSet(seconds: 6)
        tapAlert("9900004")
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        // Its details arrive after those of the first.
        tapAlert("9900011")
        XCTAssertTrue(app.navigationBars["Second Harbor"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.navigationBars["Tin Comet"].exists)
    }

    func testATapWithSettingsOpenClosesSettings() {
        launch(alerts: "allowed,tappable")
        openSettings()
        tapAlert("9900000")
        XCTAssertTrue(app.navigationBars["Harbor Nine"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["settings-title"].exists)
    }

    func testATapWaitsForEditProfileAndKeepsWhatWasTyped() {
        launch(alerts: "allowed,tappable", storage: "account,details")
        waitForFirstSet(seconds: 6)
        app.tabBars.buttons["You"].tap()
        app.buttons["you-edit-avatar"].tap()
        let bio = app.textViews["edit-profile-bio"].exists ? app.textViews["edit-profile-bio"] : app.textFields["edit-profile-bio"]
        XCTAssertTrue(bio.waitForExistence(timeout: 5))
        bio.tap()
        bio.typeText("Slow shows only")
        tapAlert("9900000")
        XCTAssertFalse(app.navigationBars["Harbor Nine"].waitForExistence(timeout: 3))
        XCTAssertTrue((bio.value as? String)?.contains("Slow shows only") == true)
        capture("Edit profile stays", app)
        app.buttons["edit-profile-save"].tap()
        XCTAssertTrue(app.navigationBars["Harbor Nine"].waitForExistence(timeout: 15))
    }

    func testATapWaitsForTheQuestionAboutGuestShows() {
        launch(alerts: "allowed,tappable", storage: "earlier=5,account,accountSlow,details")
        let confirm = app.buttons["guest-shows-question-confirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 20))
        waitForFirstSet(seconds: 4)
        tapAlert("9900000")
        XCTAssertFalse(app.navigationBars["Harbor Nine"].waitForExistence(timeout: 3))
        XCTAssertTrue(confirm.isHittable)
        capture("Question stays", app)
        confirm.tap()
        XCTAssertTrue(app.navigationBars["Harbor Nine"].waitForExistence(timeout: 8))
        back(app)
        XCTAssertTrue(app.buttons["library-row-9900004"].waitForExistence(timeout: 5))
    }

    func testYourDataNamesWhatAlertsKeep() {
        launch(alerts: "allowed")
        openSettings()
        let stored = app.buttons["settings-stored-data"]
        show(stored, in: app)
        stored.tap()
        let heading = app.staticTexts["Season alerts"]
        XCTAssertTrue(heading.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["As a guest, your saved shows and when you saved each one, with no name or email"].exists)
        capture("Your data, top", app)
        show(heading, in: app)
        capture("Your data, season alerts", app)
        show(app.staticTexts["If you delete your account"], in: app)
        capture("Your data, end of season alerts", app)
    }

    func testLargestText() {
        launch(alerts: "allowed", largeText: true)
        openSettings()
        let row = app.switches["settings-season-alerts"]
        show(row, in: app)
        capture("Largest text", app)
        row.tap()
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        show(note, in: app)
        capture("Largest text, off", app)
    }

    func testOtherRunsHaveNoQuestionAndNoRow() {
        let app = launchGuest()
        app.tabBars.buttons["You"].tap()
        app.buttons["you-settings"].tap()
        XCTAssertTrue(app.buttons["settings-stored-data"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.switches["settings-season-alerts"].exists)
        XCTAssertFalse(app.staticTexts["Notifications"].exists)
        XCTAssertFalse(XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch.exists)
    }

    // MARK: - Helpers

    /// The device has a key once its first list went out.
    private func waitForFirstSet(seconds: TimeInterval = 3) {
        XCTAssertTrue(app.tabBars.buttons["Discover"].waitForExistence(timeout: 10))
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// Taps an alert about a show, as iOS tells the app.
    private func tapAlert(_ showID: String) {
        notify_post("com.kovalle.bingeable.ui-test.alert-tapped." + showID)
    }

    /// The season is selected, its chip isn't cut off, and it is right under the page's title.
    private func expectSeason(_ number: Int, line: UInt = #line) {
        let chip = app.buttons["Season \(number)"]
        XCTAssertTrue(chip.waitForExistence(timeout: 8), line: line)
        XCTAssertTrue(chip.wait(for: \.isSelected, toEqual: true, timeout: 8), line: line)
        // The page and the chips have settled.
        RunLoop.current.run(until: Date().addingTimeInterval(1.2))
        XCTAssertTrue(chip.isHittable, line: line)
        XCTAssertGreaterThanOrEqual(chip.frame.minX, 15, line: line)
        XCTAssertLessThanOrEqual(chip.frame.maxX, app.frame.maxX - 15, line: line)
        let bar = app.navigationBars.firstMatch.frame.maxY
        let title = seasonsTitle
        XCTAssertGreaterThanOrEqual(title.minY, bar, line: line)
        XCTAssertLessThan(title.minY, bar + 60, line: line)
    }

    /// The facts further up have a "Seasons" of their own.
    private var seasonsTitle: CGRect {
        app.staticTexts.matching(identifier: "Seasons").allElementsBoundByIndex.map(\.frame).max { $0.minY < $1.minY } ?? .zero
    }

    private var note: XCUIElement { app.staticTexts["settings-season-alerts-note"] }

    private func expectNote(_ text: String, line: UInt = #line) {
        XCTAssertTrue(note.waitForExistence(timeout: 5), line: line)
        XCTAssertEqual(note.label, text, line: line)
    }

    /// As a guest with five shows, or with another `storage`, signed in.
    private func launch(
        alerts: String, storage: String? = nil, account: String = "profile", news: Bool = false, slowDetails: Bool = false,
        keepsEverything: Bool = false, entersApp: Bool = true, largeText: Bool = false
    ) {
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
        app.launchEnvironment = [
            "UI_TEST_USE_FIXTURE_REPOSITORY": "1", "UI_TEST_SEASON_ALERTS": alerts,
            "UI_TEST_STORAGE": storage ?? (keepsEverything ? "keep,details" : news ? "earlier=7,details" : "earlier=5,details")
                + (news ? ",news" : "") + (slowDetails ? ",slowDetails" : ""),
            "UI_TEST_ACCOUNT_DELETION": storage != nil ? account : keepsEverything ? "keepSession,signedOut" : "signedOut"
        ]
        if largeText {
            app.launchArguments += [
                "-UIPreferredContentSizeCategoryName", UIContentSizeCategory.accessibilityExtraExtraExtraLarge.rawValue
            ]
        }
        app.launch()
        guard entersApp, !keepsEverything, storage == nil else { return }
        let guest = app.buttons["auth-guest"]
        XCTAssertTrue(guest.waitForExistence(timeout: 8))
        show(guest, in: app)
        guest.tap()
    }

    private func openSettings(line: UInt = #line) {
        let tab = app.tabBars.buttons["You"]
        XCTAssertTrue(tab.wait(for: \.isHittable, toEqual: true, timeout: 10), line: line)
        // Lets the first set go out, so there is something to delete.
        RunLoop.current.run(until: Date().addingTimeInterval(3))
        tab.tap()
        app.buttons["you-settings"].tap()
        XCTAssertTrue(app.staticTexts["settings-title"].waitForExistence(timeout: 5), line: line)
    }
}

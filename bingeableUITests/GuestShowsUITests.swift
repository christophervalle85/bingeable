import XCTest

/// What someone who saved shows without an account is asked once they sign in. The account and
/// its library are made up (`AccountDeletionUITestScript`, `LibraryStorageUITestScript`).
final class GuestShowsUITests: WatchGuideUITestCase {
    func testAddingTheShowsPutsThemInTheAccountsLibrary() {
        var app = launch("earlier=12,account,accountSlow,details")
        expectQuestion("Add your current shows to your account?", confirm: "Add 12 shows", other: "Start fresh", in: app)
        XCTAssertTrue(app.staticTexts["You saved 12 shows on this \(device) before you signed in."].exists)
        capture("First question", app)

        app.buttons["guest-shows-question-other"].tap()
        expectQuestion("Delete 12 shows from this \(device)?", confirm: "Delete 12 shows", other: "Go back", in: app)
        capture("Second question", app)
        app.buttons["guest-shows-question-other"].tap()
        expectQuestion("Add your current shows to your account?", confirm: "Add 12 shows", other: "Start fresh", in: app)

        XCTAssertTrue(app.tabBars.buttons["Discover"].isSelected)
        // Twice, as some people do. The second must not open what is underneath.
        app.buttons["guest-shows-question-confirm"].doubleTap()
        XCTAssertTrue(app.staticTexts["guest-shows-question-title"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.tabBars.buttons["Library"].wait(for: \.isSelected, toEqual: true, timeout: 5))
        XCTAssertTrue(app.buttons["library-row-9900011"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["library-section-readyNow"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["app-wordmark"].isHittable)
        XCTAssertFalse(app.staticTexts["change-not-saved"].exists)
        capture("Library after adding", app)
        // The account's own copy of a show stays. The guest had saved it too, and it is there once.
        let own = app.buttons.matching(identifier: "library-row-9900001")
        show(own.firstMatch, in: app)
        XCTAssertEqual(own.count, 1)
        assertValue(app.buttons["library-bookmark-9900001"], "Saved")

        app = launch("keep,account,details")
        expectNoQuestion(in: app)
    }

    func testStartingFreshLeavesOnlyTheAccountsShows() {
        var app = launch("earlier=5,account,accountSlow,details")
        waitForQuestion(in: app)
        app.buttons["guest-shows-question-other"].tap()
        expectQuestion("Delete 5 shows from this \(device)?", confirm: "Delete 5 shows", other: "Go back", in: app)
        app.buttons["guest-shows-question-confirm"].tap()
        XCTAssertTrue(app.staticTexts["guest-shows-question-title"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.tabBars.buttons["Library"].wait(for: \.isSelected, toEqual: true, timeout: 1.5))
        openLibrary(app)
        XCTAssertTrue(app.buttons["library-row-9900002"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["library-row-9900003"].exists)

        app = launch("keep,account,details")
        expectNoQuestion(in: app)
    }

    func testClosingTheQuestionAsksAgainOnlyAtTheNextLaunch() {
        var app = launch("earlier=1,account,accountSlow,details")
        openLibrary(app)
        waitForQuestion(in: app)
        XCTAssertEqual(app.buttons["guest-shows-question-confirm"].label, "Add 1 show")
        // A quick swipe while the sheet is still sliding in is lost, like a tap.
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        app.staticTexts["guest-shows-question-title"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(
            forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.99))
        )
        XCTAssertTrue(app.staticTexts["guest-shows-question-title"].waitForNonExistence(timeout: 5))
        XCUIDevice.shared.press(.home)
        app.activate()
        expectNoQuestion(in: app)

        app = launch("keep,account,details")
        waitForQuestion(in: app)
    }

    func testTheQuestionWaitsForWhateverIsOpen() {
        let app = launch("earlier=2,account,accountSlow,details")
        let you = app.tabBars.buttons["You"]
        XCTAssertTrue(you.wait(for: \.isHittable, toEqual: true, timeout: 10))
        you.tap()
        XCTAssertTrue(app.buttons["you-settings"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        app.buttons["you-settings"].tap()
        XCTAssertTrue(app.buttons["settings-done"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertFalse(app.staticTexts["guest-shows-question-title"].waitForExistence(timeout: 10))
        app.buttons["settings-done"].tap()
        waitForQuestion(in: app)
    }

    func testShowsThatCannotBeAddedAreToldAndStay() {
        let app = launch("earlier=5,account,accountSlow,details,savesFirst=1,cantSave=1,noSpace")
        waitForQuestion(in: app)
        app.buttons["guest-shows-question-confirm"].tap()
        let notice = app.staticTexts["change-not-saved"]
        XCTAssertTrue(notice.waitForExistence(timeout: 5))
        XCTAssertEqual(
            notice.label,
            "Couldn\u{2019}t add your shows. Your \(device) may be full. You\u{2019}ll be asked again the next time you open Bingeable."
        )
        XCTAssertTrue(app.tabBars.buttons["Discover"].isSelected)
        capture("Not added", app)
        openLibrary(app)
        XCTAssertFalse(app.buttons["library-row-9900003"].exists)

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 8))
        app.activate()
        waitForQuestion(in: app)
        XCTAssertEqual(app.buttons["guest-shows-question-confirm"].label, "Add 5 shows")
    }

    func testAddingShowsTheTopOfALibraryThatWasScrolled() {
        let app = launch("earlier=12,account,accountSlow,details,savesFirst=1,cantSave=1,noSpace", largeText: true)
        waitForQuestion(in: app)
        show(app.buttons["guest-shows-question-confirm"], in: app)
        app.buttons["guest-shows-question-confirm"].tap()
        XCTAssertTrue(app.staticTexts["change-not-saved"].waitForExistence(timeout: 5))
        openLibrary(app)
        let title = app.staticTexts.matching(identifier: "Library").firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        let top = title.frame.minY
        app.swipeUp()
        app.swipeUp()
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertLessThan(title.frame.minY, top - 200)

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 8))
        app.activate()
        waitForQuestion(in: app)
        show(app.buttons["guest-shows-question-confirm"], in: app)
        app.buttons["guest-shows-question-confirm"].tap()
        XCTAssertTrue(app.staticTexts["guest-shows-question-title"].waitForNonExistence(timeout: 5))
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        XCTAssertEqual(title.frame.minY, top, accuracy: 1)
        capture("Top of the Library after adding", app)
    }

    func testLargestTextReachesEveryAnswer() {
        let app = launch("earlier=12,account,accountSlow,details", largeText: true)
        openLibrary(app)
        waitForQuestion(in: app)
        capture("Largest text, first question", app)
        let top = app.staticTexts["guest-shows-question-title"].frame.minY
        show(app.buttons["guest-shows-question-other"], in: app)
        capture("Largest text, first question's buttons", app)
        app.buttons["guest-shows-question-other"].tap()
        XCTAssertTrue(app.staticTexts["guest-shows-question-title"].wait(for: \.label, toEqual: "Delete 12 shows from this \(device)?", timeout: 5))
        let title = app.staticTexts["guest-shows-question-title"]
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertEqual(title.frame.minY, top, accuracy: 1)
        capture("Largest text, second question", app)
        show(app.buttons["guest-shows-question-other"], in: app)
        capture("Largest text, second question's buttons", app)
        app.buttons["guest-shows-question-other"].tap()
        XCTAssertTrue(title.wait(for: \.label, toEqual: "Add your current shows to your account?", timeout: 5))
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertEqual(title.frame.minY, top, accuracy: 1)
    }

    // MARK: - Helpers

    private var device: String { UIDevice.current.model }

    private func launch(_ storage: String, largeText: Bool = false) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment = [
            "UI_TEST_USE_FIXTURE_REPOSITORY": "1", "UI_TEST_STORAGE": storage, "UI_TEST_ACCOUNT_DELETION": "profile"
        ]
        if largeText {
            app.launchArguments += [
                "-UIPreferredContentSizeCategoryName", UIContentSizeCategory.accessibilityExtraExtraExtraLarge.rawValue
            ]
        }
        app.launch()
        return app
    }

    private func openLibrary(_ app: XCUIApplication, line: UInt = #line) {
        let tab = app.tabBars.buttons["Library"]
        XCTAssertTrue(tab.wait(for: \.isHittable, toEqual: true, timeout: 10), line: line)
        tab.tap()
    }

    private func waitForQuestion(in app: XCUIApplication, line: UInt = #line) {
        XCTAssertTrue(app.staticTexts["guest-shows-question-title"].waitForExistence(timeout: 15), line: line)
        // A tap while the sheet is still sliding in is lost.
        _ = app.buttons["guest-shows-question-confirm"].wait(for: \.isHittable, toEqual: true, timeout: 5)
    }

    private func expectQuestion(_ title: String, confirm: String, other: String, in app: XCUIApplication, line: UInt = #line) {
        waitForQuestion(in: app, line: line)
        let element = app.staticTexts["guest-shows-question-title"]
        XCTAssertTrue(element.wait(for: \.label, toEqual: title, timeout: 5), "Asks \(element.label)", line: line)
        XCTAssertEqual(app.buttons["guest-shows-question-confirm"].label, confirm, line: line)
        XCTAssertEqual(app.buttons["guest-shows-question-other"].label, other, line: line)
        // The sheet settles at its new height.
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
    }

    /// Long enough for the account to have been read.
    private func expectNoQuestion(in app: XCUIApplication, line: UInt = #line) {
        XCTAssertFalse(app.staticTexts["guest-shows-question-title"].waitForExistence(timeout: 6), line: line)
    }
}

import XCTest

/// The row "Because you saved …" on Discover, with made-up suggestions (`UI_TEST_DISCOVER_SUGGESTIONS`).
final class DiscoverSuggestionsUITests: WatchGuideUITestCase {
    private let arcane = 94605, dragon = 94997
    private let firstSuggestion = 9_800_001, longTitle = 9_800_003
    private let longName = "The Remarkable Afterlife of Miss Adelaide Fairweather and Her Seven Brothers"
    /// The app waits 5 seconds after a save, then asks.
    private let untilAnswered: TimeInterval = 7

    func testTheRowComesWithTheNextVisitAndStaysPutDuringIt() {
        let app = launch()
        XCTAssertEqual(rows(in: app).prefix(2), ["ready", "genre-35"])
        save(dragon, in: app)
        save(arcane, in: app)
        Thread.sleep(forTimeInterval: untilAnswered)
        XCTAssertFalse(suggestions(in: app).exists, "An answer that comes during a visit waits for the next one.")
        XCTAssertEqual(rows(in: app).prefix(2), ["ready", "genre-35"])
        app.swipeUp()

        visitAgain(app)
        XCTAssertTrue(title(in: app).wait(for: \.isHittable, toEqual: true, timeout: 5), "A changed page starts at the top.")
        // The genre the two shows share comes right after it.
        XCTAssertEqual(rows(in: app).prefix(3), ["ready", "suggestions", "genre-10765"])
        XCTAssertEqual(heading(in: app).label, "Because you saved Arcane")
        capture("Because you saved Arcane", app)

        // Saving from the row marks the card and moves nothing.
        let saveButton = app.buttons["discover-suggestions-save-\(firstSuggestion)"]
        show(saveButton, in: app)
        // The title is above the row, so it would show a move of the page as well.
        let place = card(firstSuggestion, in: app).frame, headingPlace = heading(in: app).frame
        func assertNothingMoved(_ what: String) {
            XCTAssertEqual(card(firstSuggestion, in: app).frame, place, what)
            XCTAssertEqual(heading(in: app).frame, headingPlace, what)
        }
        saveButton.tap()
        assertValue(saveButton, "Waiting")
        assertNothingMoved("Saving moves nothing.")
        Thread.sleep(forTimeInterval: untilAnswered)
        assertNothingMoved("Nor does the answer.")
        XCTAssertEqual(heading(in: app).label, "Because you saved Arcane")
        XCTAssertTrue(card(firstSuggestion, in: app).exists)
        capture("Saved from the row", app)

        // Neither does opening a show and closing it.
        card(firstSuggestion, in: app).tap()
        XCTAssertTrue(app.buttons["detail-library-section"].waitForExistence(timeout: 6))
        back(app)
        XCTAssertTrue(heading(in: app).waitForExistence(timeout: 5))
        XCTAssertEqual(heading(in: app).label, "Because you saved Arcane")
        assertNothingMoved("Closing a show's page moves nothing.")

        // The next visit is about the show just saved, which isn't suggested any more.
        visitAgain(app)
        XCTAssertTrue(title(in: app).wait(for: \.isHittable, toEqual: true, timeout: 5))
        show(heading(in: app), in: app)
        XCTAssertEqual(heading(in: app).label, "Because you saved Small Hours")
        XCTAssertFalse(card(firstSuggestion, in: app).exists)
    }

    func testTheRowIsThereAfterARelaunchOffline() {
        var app = launch()
        save(arcane, in: app)
        Thread.sleep(forTimeInterval: untilAnswered)
        app.terminate()

        app = launch(suggestions: "offline", reset: false)
        XCTAssertEqual(rows(in: app).prefix(2), ["ready", "suggestions"])
        XCTAssertEqual(heading(in: app).label, "Because you saved Arcane")
    }

    func testUndoKeepsTheRowForTheNextVisit() {
        let app = launch()
        save(arcane, in: app)
        Thread.sleep(forTimeInterval: untilAnswered)
        app.tabBars.buttons["Library"].tap()
        let more = app.buttons["library-overflow-\(arcane)"]
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        app.tabBars.buttons["Discover"].tap()
        XCTAssertTrue(suggestions(in: app).waitForExistence(timeout: 5))

        app.tabBars.buttons["Library"].tap()
        more.tap()
        let remove = app.buttons["Remove from Library"]
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        remove.tap()
        let undo = app.buttons["library-undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5))
        undo.tap()
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        app.tabBars.buttons["Discover"].tap()
        XCTAssertTrue(suggestions(in: app).waitForExistence(timeout: 5))
        XCTAssertEqual(heading(in: app).label, "Because you saved Arcane")
    }

    func testThereIsNoRowWithTooFewSuggestions() {
        let app = launch(suggestions: "few")
        save(arcane, in: app)
        Thread.sleep(forTimeInterval: untilAnswered)
        visitAgain(app)
        XCTAssertEqual(rows(in: app).prefix(2), ["ready", "genre-35"])
        XCTAssertFalse(suggestions(in: app).exists)
    }

    func testASlowAnswerWaitsForAVisitToo() {
        let app = launch(suggestions: "slow")
        save(arcane, in: app)
        visitAgain(app)
        XCTAssertEqual(rows(in: app).prefix(2), ["ready", "genre-35"])
        Thread.sleep(forTimeInterval: untilAnswered + 9)
        XCTAssertFalse(suggestions(in: app).exists)
        visitAgain(app)
        XCTAssertTrue(suggestions(in: app).waitForExistence(timeout: 5))
    }

    func testTheRowLeavesWithTheAccount() {
        let app = launch(account: true)
        save(arcane, in: app)
        Thread.sleep(forTimeInterval: untilAnswered)
        visitAgain(app)
        XCTAssertTrue(suggestions(in: app).waitForExistence(timeout: 5))

        app.tabBars.buttons["You"].tap()
        let signOut = app.buttons["you-sign-out"]
        XCTAssertTrue(signOut.wait(for: \.isHittable, toEqual: true, timeout: 5))
        signOut.tap()
        let confirm = app.buttons.matching(NSPredicate(format: "label == 'Sign out' AND identifier != 'you-sign-out'")).firstMatch
        if confirm.waitForExistence(timeout: 2) { confirm.tap() }
        let guest = app.buttons["auth-guest"]
        XCTAssertTrue(guest.waitForExistence(timeout: 5))
        guest.tap()
        XCTAssertTrue(title(in: app).waitForExistence(timeout: 5))
        XCTAssertEqual(rows(in: app).prefix(2), ["ready", "genre-35"])
        XCTAssertFalse(suggestions(in: app).exists)
    }

    /// VoiceOver gets every name whole, and nothing overlaps at the largest text size.
    func testLongTitlesAndTheLargestText() {
        var app = launch()
        save(dragon, in: app)
        Thread.sleep(forTimeInterval: untilAnswered)
        visitAgain(app)
        let saveButton = app.buttons["discover-suggestions-save-\(longTitle)"]
        show(saveButton, in: app)
        XCTAssertTrue(card(firstSuggestion, in: app).label.contains("Small Hours"), card(firstSuggestion, in: app).label)
        XCTAssertTrue(card(longTitle, in: app).label.contains(longName), card(longTitle, in: app).label)
        saveButton.tap()
        assertValue(saveButton, "Waiting")
        Thread.sleep(forTimeInterval: untilAnswered)
        visitAgain(app)
        show(heading(in: app), in: app)
        XCTAssertEqual(heading(in: app).label, "Because you saved \(longName)")
        capture("A long name", app)
        app.terminate()

        app = launch(reset: false, largestText: true)
        show(heading(in: app), in: app)
        XCTAssertEqual(heading(in: app).label, "Because you saved \(longName)")
        capture("A long name at the largest text size", app)
        let card = card(firstSuggestion, in: app)
        show(card, in: app)
        XCTAssertLessThanOrEqual(heading(in: app).frame.maxY, card.frame.minY)
        XCTAssertLessThanOrEqual(heading(in: app).frame.maxX, app.frame.maxX)
        capture("Suggestions at the largest text size", app)
    }

    /// The page without published rows doesn't have this row either, so it has no reason to move.
    func testThePageWithoutRowsStaysWhereItWas() {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        for key in ["USE_FIXTURE_REPOSITORY", "RESET_LIBRARY", "RESET_PROFILE"] { app.launchEnvironment["UI_TEST_\(key)"] = "1" }
        app.launchEnvironment["UI_TEST_DISCOVER_SUGGESTIONS"] = "answers"
        app.launch()
        let guest = app.buttons["auth-guest"]
        if !app.tabBars.buttons["Discover"].waitForExistence(timeout: 3), guest.waitForExistence(timeout: 5) { guest.tap() }
        let saveButton = app.buttons["discover-save-\(arcane)"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 8))
        show(saveButton, in: app)
        saveButton.tap()
        assertValue(saveButton, "Waiting")
        Thread.sleep(forTimeInterval: untilAnswered)
        app.swipeUp()
        app.swipeUp()
        XCTAssertFalse(title(in: app).isHittable)
        app.tabBars.buttons["Library"].tap()
        XCTAssertTrue(app.buttons["library-overflow-\(arcane)"].waitForExistence(timeout: 5))
        app.tabBars.buttons["Discover"].tap()
        XCTAssertFalse(title(in: app).wait(for: \.isHittable, toEqual: true, timeout: 3))
    }

    // MARK: Helpers

    private func launch(suggestions: String = "answers", reset: Bool = true, account: Bool = false,
                        largestText: Bool = false) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment = [
            "UI_TEST_USE_FIXTURE_REPOSITORY": "1", "UI_TEST_DISCOVER_ROWS": "1", "UI_TEST_DISCOVER_SUGGESTIONS": suggestions
        ]
        if reset {
            for key in ["UI_TEST_RESET_LIBRARY", "UI_TEST_RESET_PROFILE"] { app.launchEnvironment[key] = "1" }
        }
        if account { app.launchEnvironment["UI_TEST_ACCOUNT_DELETION"] = "profile" }
        if largestText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launch()
        let guest = app.buttons["auth-guest"]
        if !app.tabBars.buttons["Discover"].waitForExistence(timeout: 3), guest.waitForExistence(timeout: 5) { guest.tap() }
        XCTAssertTrue(app.descendants(matching: .any)["discover-section-ready"].waitForExistence(timeout: 8))
        return app
    }

    private func title(in app: XCUIApplication) -> XCUIElement { app.staticTexts["The watch guide"] }

    private func suggestions(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "discover-section-suggestions").firstMatch
    }

    private func heading(in app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Because you saved '")).firstMatch
    }

    private func card(_ id: Int, in app: XCUIApplication) -> XCUIElement { app.buttons["discover-suggestions-card-\(id)"] }

    /// Goes to the Library and comes back.
    private func visitAgain(_ app: XCUIApplication) {
        app.tabBars.buttons["Library"].tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'library-overflow-'")).firstMatch
            .waitForExistence(timeout: 5))
        app.tabBars.buttons["Discover"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["discover-section-ready"].waitForExistence(timeout: 5))
    }

    /// Saves from the Ready to binge row.
    private func save(_ id: Int, in app: XCUIApplication) {
        let button = app.buttons["discover-ready-save-\(id)"]
        show(button, in: app)
        button.tap()
        assertValue(button, "Waiting")
    }

    /// The first rows from top to bottom. Ends at the top of the page.
    private func rows(in app: XCUIApplication) -> [String] {
        toTop(app)
        var order: [String] = []
        for _ in 0..<3 {
            for row in (try? app.snapshot()).map(rowsOnScreen(in:)) ?? [] where !order.contains(row) { order.append(row) }
            app.swipeUp()
        }
        toTop(app)
        return order
    }

    private func toTop(_ app: XCUIApplication) {
        for _ in 0..<8 where !title(in: app).isHittable { app.swipeDown(velocity: .fast) }
        XCTAssertTrue(title(in: app).isHittable)
    }

    private func rowsOnScreen(in element: any XCUIElementSnapshot) -> [String] {
        let prefix = "discover-section-"
        var rows: [(name: String, y: CGFloat)] = []
        func visit(_ element: any XCUIElementSnapshot) {
            if element.identifier.hasPrefix(prefix) {
                rows.append((String(element.identifier.dropFirst(prefix.count)), element.frame.minY))
            } else {
                element.children.forEach(visit)
            }
        }
        visit(element)
        return rows.sorted { $0.y < $1.y }.map(\.name)
    }
}

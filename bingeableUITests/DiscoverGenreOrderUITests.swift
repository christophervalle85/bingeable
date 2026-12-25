import XCTest

/// The personal order of Discover's genre rows, on rows made from the fixture shows. For everyone
/// it is Comedy, Drama, Sci-Fi & Fantasy, Animation, Action & Adventure, Crime, Mystery.
final class DiscoverGenreOrderUITests: WatchGuideUITestCase {
    private let today = [35, 18, 10765, 16, 10759, 80, 9648]
    private let arcane = 94605, dragon = 94997

    /// Arcane and House of the Dragon share Sci-Fi & Fantasy and Action & Adventure.
    func testSavedShowsMoveTheirGenresUpOnlyOnTheNextVisit() {
        let app = launch()
        XCTAssertEqual(genreOrder(in: app), today)
        toTop(app)
        capture("Before saving anything", app)

        save(arcane, in: app)
        save(dragon, in: app)
        XCTAssertEqual(genreOrder(in: app), today, "Saving moves nothing.")

        toTop(app)
        let card = app.buttons["discover-ready-card-\(arcane)"]
        show(card, in: app)
        card.tap()
        XCTAssertTrue(app.buttons["detail-library-section"].waitForExistence(timeout: 6))
        back(app)
        XCTAssertTrue(app.staticTexts["app-wordmark"].waitForExistence(timeout: 5))
        XCTAssertEqual(genreOrder(in: app), today, "Closing a show's page moves nothing.")

        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.staticTexts["app-wordmark"].waitForExistence(timeout: 5))
        XCTAssertFalse(title(in: app).wait(for: \.isHittable, toEqual: true, timeout: 2),
                       "A moment away from the app doesn't move the page.")

        app.tabBars.buttons["Library"].tap()
        XCTAssertTrue(app.buttons["library-overflow-\(dragon)"].waitForExistence(timeout: 5))
        app.tabBars.buttons["Discover"].tap()
        XCTAssertTrue(title(in: app).wait(for: \.isHittable, toEqual: true, timeout: 5), "A changed page starts at the top.")
        capture("The next visit starts at the top", app)
        let personal = [10765, 10759, 35, 18, 16, 80, 9648]
        XCTAssertEqual(genreOrder(in: app), personal)

        // Nothing changed since, so the page stays where it was.
        app.tabBars.buttons["Search"].tap()
        XCTAssertTrue(app.textFields["search-query"].waitForExistence(timeout: 5))
        app.tabBars.buttons["Discover"].tap()
        XCTAssertTrue(section(80, in: app).waitForExistence(timeout: 5))
        XCTAssertFalse(title(in: app).wait(for: \.isHittable, toEqual: true, timeout: 2))

        app.terminate()
        let relaunched = launch(reset: false)
        XCTAssertEqual(genreOrder(in: relaunched), personal, "A guest keeps their order.")
    }

    /// Coming back to Discover starts a visit even with a show's page still open there. The change is
    /// made then, under the page.
    func testPageUnderAnOpenShowIsReadyWhenItCloses() {
        let app = launch()
        save(arcane, in: app)
        save(dragon, in: app)
        show(section(10765, in: app), in: app)
        app.buttons["discover-genre-10765-card-\(arcane)"].tap()
        XCTAssertTrue(app.buttons["detail-library-section"].waitForExistence(timeout: 6))

        app.tabBars.buttons["Library"].tap()
        XCTAssertTrue(app.buttons["library-overflow-\(dragon)"].waitForExistence(timeout: 5))
        app.tabBars.buttons["Discover"].tap()
        XCTAssertTrue(app.buttons["detail-library-section"].waitForExistence(timeout: 5))
        back(app)
        XCTAssertTrue(title(in: app).wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(genreOrder(in: app), [10765, 10759, 35, 18, 16, 80, 9648])
    }

    func testALongTimeAwayStartsAVisit() {
        let app = launch(longBreak: 2)
        save(arcane, in: app)
        save(dragon, in: app)
        XCTAssertEqual(genreOrder(in: app), today)
        XCTAssertFalse(title(in: app).isHittable)

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5) || app.state == .runningBackgroundSuspended)
        Thread.sleep(forTimeInterval: 3)
        app.activate()
        XCTAssertTrue(title(in: app).wait(for: \.isHittable, toEqual: true, timeout: 5), "A changed page starts at the top.")
        XCTAssertEqual(genreOrder(in: app), [10765, 10759, 35, 18, 16, 80, 9648])
    }

    /// Sci-Fi & Fantasy and Action & Adventure have as many saved shows, so the published order
    /// decides between them. It changes during the first visit after launch and during a later one.
    func testNewlyPublishedRowsWaitForTheNextVisitToMovePersonalRows() throws {
        let newRows = FileManager.default.temporaryDirectory.appendingPathComponent("discover-new-rows-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: newRows) }
        var app = launch()
        save(arcane, in: app)
        save(dragon, in: app)
        // Also gives the shows' genres time to be stored.
        XCTAssertEqual(genreOrder(in: app), today)
        app.terminate()

        app = launch(reset: false, newRows: newRows)
        XCTAssertEqual(genreOrder(in: app), [10765, 10759, 35, 18, 16, 80, 9648])
        try Data().write(to: newRows)
        pullToRefresh(app)
        XCTAssertEqual(genreOrder(in: app), [10765, 10759, 35, 18, 9648, 80, 16],
                       "During the first visit, only the other rows follow what is published.")

        app.tabBars.buttons["Library"].tap()
        XCTAssertTrue(app.buttons["library-overflow-\(dragon)"].waitForExistence(timeout: 5))
        app.tabBars.buttons["Discover"].tap()
        XCTAssertTrue(title(in: app).wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(genreOrder(in: app), [10759, 10765, 35, 18, 9648, 80, 16], "The next visit takes the new order.")
        try FileManager.default.removeItem(at: newRows)
        pullToRefresh(app)
        XCTAssertEqual(genreOrder(in: app), [10759, 10765, 35, 18, 16, 80, 9648],
                       "During a later visit, only the other rows follow what is published.")
    }

    func testPicksComeFirstAndLeaveWithTheAccount() {
        let app = launch(account: true)
        XCTAssertEqual(genreOrder(in: app), today)
        app.tabBars.buttons["You"].tap()
        for id in [80, 16] {
            let chip = app.buttons["you-genre-\(id)"]
            show(chip, in: app)
            chip.tap()
            XCTAssertTrue(chip.wait(for: \.isSelected, toEqual: true, timeout: 3))
        }
        app.tabBars.buttons["Discover"].tap()
        XCTAssertTrue(title(in: app).wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(genreOrder(in: app), [80, 16, 35, 18, 10765, 10759, 9648])
        toTop(app)
        show(section(80, in: app), in: app)
        capture("Picked genres first", app)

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
        XCTAssertEqual(genreOrder(in: app), today)
    }

    // MARK: Helpers

    private func launch(reset: Bool = true, account: Bool = false, longBreak: Int? = nil,
                        newRows: URL? = nil) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment = ["UI_TEST_USE_FIXTURE_REPOSITORY": "1", "UI_TEST_DISCOVER_ROWS": "1"]
        if reset {
            for key in ["UI_TEST_RESET_LIBRARY", "UI_TEST_RESET_PROFILE"] { app.launchEnvironment[key] = "1" }
        }
        if let longBreak { app.launchEnvironment["UI_TEST_DISCOVER_LONG_BREAK"] = "\(longBreak)" }
        if let newRows { app.launchEnvironment["UI_TEST_DISCOVER_NEW_ROWS"] = newRows.path }
        if account { app.launchEnvironment["UI_TEST_ACCOUNT_DELETION"] = "profile" }
        app.launch()
        let guest = app.buttons["auth-guest"]
        if !app.tabBars.buttons["Discover"].waitForExistence(timeout: 3), guest.waitForExistence(timeout: 5) { guest.tap() }
        XCTAssertTrue(app.descendants(matching: .any)["discover-section-ready"].waitForExistence(timeout: 8))
        return app
    }

    private func title(in app: XCUIApplication) -> XCUIElement { app.staticTexts["The watch guide"] }

    private func section(_ genre: Int, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "discover-section-genre-\(genre)").firstMatch
    }

    /// Saves from the Ready to binge row.
    private func save(_ id: Int, in app: XCUIApplication) {
        toTop(app)
        let button = app.buttons["discover-ready-save-\(id)"]
        show(button, in: app)
        button.tap()
        assertValue(button, "Waiting")
    }

    private func toTop(_ app: XCUIApplication) {
        for _ in 0..<8 where !title(in: app).isHittable { app.swipeDown(velocity: .fast) }
        XCTAssertTrue(title(in: app).isHittable)
    }

    /// Gets the published rows again.
    private func pullToRefresh(_ app: XCUIApplication) {
        toTop(app)
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
        start.press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)))
        // The fixtures answer at once. This leaves time for the page to settle.
        Thread.sleep(forTimeInterval: 2)
    }

    /// The genre rows from top to bottom. Ends at the bottom of the page.
    private func genreOrder(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) -> [Int] {
        toTop(app)
        var order: [Int] = []
        for _ in 0..<10 {
            // One reading of the whole screen. Asking for each row takes seconds.
            for id in (try? app.snapshot()).map(genres(in:)) ?? [] where !order.contains(id) { order.append(id) }
            if order.count == today.count { break }
            app.swipeUp()
        }
        XCTAssertEqual(order.count, today.count, "Every row is on the page.", file: file, line: line)
        return order
    }

    /// The genre rows on screen, from top to bottom.
    private func genres(in element: any XCUIElementSnapshot) -> [Int] {
        let prefix = "discover-section-genre-"
        var rows: [(id: Int, y: CGFloat)] = []
        func visit(_ element: any XCUIElementSnapshot) {
            if element.identifier.hasPrefix(prefix), let id = Int(element.identifier.dropFirst(prefix.count)) {
                rows.append((id, element.frame.minY))
            } else {
                element.children.forEach(visit)
            }
        }
        visit(element)
        return rows.sorted { $0.y < $1.y }.map(\.id)
    }
}

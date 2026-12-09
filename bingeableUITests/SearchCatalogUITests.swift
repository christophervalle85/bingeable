import XCTest

// Run against the isolated Search fixture with TEST_RUNNER_SEARCH_CATALOG_UI_PORT.
final class SearchCatalogUITests: WatchGuideUITestCase {
    func testLoopbackReadinessNavigationAndBookmarks() throws {
        let app = try launchSearchCatalog()
        let field = app.textFields["search-query"]
        field.tap()
        field.typeText("Severance\n")
        let result = app.buttons["search-result-95396"]
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        XCTAssertTrue(result.label.contains("2 full seasons, Ongoing"), result.label)
        capture("Shared Search with verified Severance readiness", app)

        let bookmark = app.buttons["search-bookmark-95396"]
        bookmark.tap()
        assertValue(bookmark, "Waiting")
        bookmark.tap()
        app.buttons["Move to Watching"].tap()
        assertValue(bookmark, "Watching")
        app.buttons["search-undo"].tap()
        assertValue(bookmark, "Waiting")

        result.tap()
        XCTAssertTrue(app.buttons["detail-library-section"].waitForExistence(timeout: 8))
        back(app)
        XCTAssertEqual(field.value as? String, "Severance")
        XCTAssertTrue(result.exists)
        app.buttons["Clear text"].tap()
        let recent = app.buttons["search-recent-95396"]
        XCTAssertTrue(recent.waitForExistence(timeout: 6))
        XCTAssertFalse(recent.label.contains("full seasons"))
    }

    func testLoopbackSingleCharacterUnknownAndEmpty() throws {
        let app = try launchSearchCatalog()
        let field = app.textFields["search-query"]
        field.tap()
        // One letter only searches on Return.
        field.typeText("Q")
        XCTAssertTrue(app.staticTexts["search-keep-typing"].waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["search-result-99001"].exists)
        field.typeText("\n")
        let unknown = app.buttons["search-result-99001"]
        XCTAssertTrue(unknown.waitForExistence(timeout: 10))
        XCTAssertTrue(unknown.label.contains("Readiness unconfirmed"))

        app.buttons["Clear text"].tap()
        field.tap()
        field.typeText("zzzz\n")
        XCTAssertTrue(app.staticTexts["search-empty-no-results"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["search-error-message"].exists)
        XCTAssertFalse(app.buttons["search-recents-clear"].exists)
    }

    private func launchSearchCatalog() throws -> XCUIApplication {
        let environment = ProcessInfo.processInfo.environment
        let port = environment["SEARCH_CATALOG_UI_PORT"] ?? environment["TEST_RUNNER_SEARCH_CATALOG_UI_PORT"]
        try XCTSkipIf(port == nil, "Requires the isolated loopback Search catalog fixture.")
        let localPort = try XCTUnwrap(port.flatMap(UInt16.init))
        let app = XCUIApplication()
        app.launchEnvironment["UI_TEST_USE_FIXTURE_REPOSITORY"] = "1"
        app.launchEnvironment["UI_TEST_RESET_LIBRARY"] = "1"
        app.launchEnvironment["UI_TEST_RESET_RECENTS"] = "1"
        app.launchEnvironment["SEARCH_USE_CATALOG"] = "1"
        app.launchEnvironment["FUNCTIONS_USE_EMULATOR"] = "1"
        app.launchEnvironment["FUNCTIONS_EMULATOR_PORT"] = String(localPort)
        app.launch()
        let guest = app.buttons["Continue as Guest"]
        let search = app.tabBars.buttons["Search"]
        if !search.exists, guest.waitForExistence(timeout: 5) { guest.tap() }
        XCTAssertTrue(search.waitForExistence(timeout: 8))
        search.tap()
        XCTAssertTrue(app.textFields["search-query"].waitForExistence(timeout: 6))
        return app
    }
}

import XCTest

final class SearchViewUITests: WatchGuideUITestCase {
    func testViewedPosterReturnsToQueryAndCreatesClearableRecent() {
        let app = launchGuest()
        app.tabBars.buttons["Search"].tap()
        let field = app.textFields["search-query"]
        XCTAssertTrue(field.waitForExistence(timeout: 6))
        field.tap()
        field.typeText("arc\n")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        let result = app.buttons["search-result-94605"]
        XCTAssertTrue(result.waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["search-sort-menu"].exists)
        XCTAssertFalse(app.buttons["search-genre-menu"].exists)
        capture("Search with Arcane poster", app)
        result.tap()
        XCTAssertTrue(app.buttons["detail-library-section"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Arcane"].exists)
        back(app)
        XCTAssertEqual(field.value as? String, "arc")
        XCTAssertTrue(result.exists)
        app.buttons["Clear text"].tap()
        let recent = app.buttons["search-recent-94605"]
        XCTAssertTrue(recent.waitForExistence(timeout: 6))
        app.buttons["search-recents-clear"].tap()
        XCTAssertTrue(recent.waitForNonExistence(timeout: 5))
    }

    func testBookmarkKeepsSearchResults() {
        let app = launchGuest()
        app.tabBars.buttons["Search"].tap()
        let field = app.textFields["search-query"]
        field.tap()
        field.typeText("arc")
        let bookmark = app.buttons["search-bookmark-94605"]
        XCTAssertTrue(bookmark.waitForExistence(timeout: 8))
        bookmark.tap()
        assertValue(bookmark, "Saved")
        expectNotice("Saved Arcane to your library.", in: app)
        capture("Search, saved", app)
        bookmark.tap()
        assertValue(bookmark, "Not saved")
        expectNotice("Removed Arcane from your library.", in: app)
        bookmark.tap()
        assertValue(bookmark, "Saved")
        XCTAssertEqual(field.value as? String, "arc")
        app.terminate()
        let relaunched = launchGuest(reset: false)
        relaunched.tabBars.buttons["Library"].tap()
        assertValue(relaunched.buttons["library-bookmark-94605"], "Saved")
    }

    func testUnopenedSearchDoesNotCreateARecent() {
        let app = launchGuest()
        app.tabBars.buttons["Search"].tap()
        let field = app.textFields["search-query"]
        field.tap()
        field.typeText("zzzz")
        XCTAssertTrue(app.staticTexts["search-empty-no-results"].waitForExistence(timeout: 8))
        app.buttons["Clear text"].tap()
        field.typeText("arc")
        XCTAssertTrue(app.buttons["search-result-94605"].waitForExistence(timeout: 8))
        app.buttons["Clear text"].tap()
        XCTAssertFalse(app.buttons["search-recent-94605"].exists)
        XCTAssertFalse(app.buttons["search-recents-clear"].exists)
    }
}

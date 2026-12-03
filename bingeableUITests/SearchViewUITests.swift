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

    func testBookmarkRemovalUndoKeepsSearchResultsAndShelf() {
        let app = launchGuest()
        app.tabBars.buttons["Search"].tap()
        let field = app.textFields["search-query"]
        field.tap()
        field.typeText("arc")
        let bookmark = app.buttons["search-bookmark-94605"]
        XCTAssertTrue(bookmark.waitForExistence(timeout: 8))
        bookmark.tap()
        assertValue(bookmark, "Waiting")
        bookmark.tap()
        app.buttons["Move to Watching"].tap()
        assertValue(bookmark, "Watching")
        bookmark.tap()
        app.buttons["Remove from Library"].tap()
        let undo = app.buttons["search-undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5))
        undo.tap()
        assertValue(bookmark, "Watching")
        XCTAssertEqual(field.value as? String, "arc")
        app.terminate()
        let relaunched = launchGuest(reset: false)
        relaunched.tabBars.buttons["Library"].tap()
        assertValue(relaunched.buttons["library-overflow-94605"], "Watching")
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

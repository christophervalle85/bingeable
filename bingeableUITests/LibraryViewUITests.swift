import XCTest

final class LibraryViewUITests: WatchGuideUITestCase {
    func testMoveRemoveUndoAndWatchedArchive() {
        let app = launchGuest()
        let bookmark = app.buttons["discover-save-94605"]
        XCTAssertTrue(bookmark.waitForExistence(timeout: 8))
        bookmark.tap()
        app.tabBars.buttons["Library"].tap()

        let poster = app.buttons["library-row-94605"]
        let menu = app.buttons["library-overflow-94605"]
        let undo = app.buttons["library-undo"]
        XCTAssertTrue(poster.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Ready to watch"].waitForExistence(timeout: 8))
        capture("Library with saved Arcane", app)

        menu.tap()
        app.buttons["Move to Watching"].tap()
        assertValue(menu, "Watching")
        XCTAssertTrue(app.staticTexts["In progress"].exists)
        menu.tap()
        app.buttons["Remove from Library"].tap()
        XCTAssertTrue(poster.waitForNonExistence(timeout: 6))
        XCTAssertTrue(undo.waitForExistence(timeout: 4))
        undo.tap()
        assertValue(menu, "Watching")

        menu.tap()
        app.buttons["Move to Finished"].tap()
        XCTAssertTrue(poster.waitForNonExistence(timeout: 6))
        app.buttons["library-profile-button"].tap()
        XCTAssertTrue(app.staticTexts["profile-heading"].waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["app-settings"].exists)
        let archived = app.buttons["profile-watched-94605"]
        XCTAssertTrue(archived.waitForExistence(timeout: 6))
        capture("Profile Watched archive", app)
        archived.tap()
        XCTAssertTrue(app.buttons["detail-library-section"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["Arcane"].exists)
        back(app)
        XCTAssertTrue(archived.waitForExistence(timeout: 6))

        archived.tap()
        // A finished show offers "Save to Waiting", which takes it out of the archive.
        app.buttons["detail-library-section"].tap()
        back(app)
        XCTAssertTrue(app.staticTexts["profile-watched-empty"].waitForExistence(timeout: 6))
        XCTAssertFalse(archived.exists)
        back(app)
        assertValue(menu, "Waiting")
    }

    func testEmptyLibraryAndWatchedArchive() {
        let app = launchGuest()
        app.tabBars.buttons["Library"].tap()
        XCTAssertTrue(app.staticTexts["Your library is empty"].waitForExistence(timeout: 6))
        app.buttons["library-profile-button"].tap()
        XCTAssertTrue(app.staticTexts["profile-watched-empty"].waitForExistence(timeout: 6))
    }
}

import XCTest

final class LibraryViewUITests: WatchGuideUITestCase {
    func testMoveRemoveUndoAndFinishedSection() {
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
        // Finished sits at the end of the Library, collapsed.
        let finished = app.descendants(matching: .any).matching(identifier: "library-finished-toggle").firstMatch
        XCTAssertTrue(finished.waitForExistence(timeout: 6))
        XCTAssertTrue(poster.waitForNonExistence(timeout: 6))
        XCTAssertFalse(app.buttons["library-profile-button"].exists)
        show(finished, in: app)
        finished.tap()
        XCTAssertTrue(poster.waitForExistence(timeout: 6))
        assertValue(menu, "Finished")
        capture("Library Finished section expanded", app)
        poster.tap()
        XCTAssertTrue(app.buttons["detail-library-section"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["Arcane"].exists)
        back(app)
        XCTAssertTrue(poster.waitForExistence(timeout: 6))

        poster.tap()
        // A finished show offers "Save to Waiting", which takes it out of Finished.
        app.buttons["detail-library-section"].tap()
        back(app)
        XCTAssertTrue(finished.waitForNonExistence(timeout: 6))
        assertValue(menu, "Waiting")
    }

    func testEmptyLibraryHasNoFinishedSectionOrProfileButton() {
        let app = launchGuest()
        app.tabBars.buttons["Library"].tap()
        XCTAssertTrue(app.staticTexts["Your library is empty"].waitForExistence(timeout: 6))
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "library-finished-toggle").firstMatch.exists)
        XCTAssertFalse(app.buttons["library-profile-button"].exists)
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Profile")).firstMatch.exists)
    }
}

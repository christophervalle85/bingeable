import XCTest

final class LibraryViewUITests: WatchGuideUITestCase {
    func testARemovedCardStaysFadedUntilTheLibraryIsLeft() {
        let app = launchGuest()
        for id in ["discover-save-94605", "discover-binge-worthy-save-1396"] {
            let bookmark = app.buttons[id]
            XCTAssertTrue(bookmark.waitForExistence(timeout: 8))
            show(bookmark, in: app)
            bookmark.tap()
            assertValue(bookmark, "Saved")
        }
        app.tabBars.buttons["Library"].tap()

        // The first one saved, so it isn't first in its group.
        let poster = app.buttons["library-row-94605"], other = app.buttons["library-row-1396"]
        let bookmark = app.buttons["library-bookmark-94605"]
        XCTAssertTrue(app.staticTexts["Ready to watch"].waitForExistence(timeout: 8))
        XCTAssertTrue(poster.waitForExistence(timeout: 8))
        let place = poster.frame
        XCTAssertLessThan(other.frame.minX, place.minX)
        capture("Library", app)

        bookmark.tap()
        expectNotice("Removed Arcane from your library.", in: app)
        assertValue(bookmark, "Not saved")
        XCTAssertEqual(poster.frame, place)
        capture("Library, Arcane removed", app)
        bookmark.tap()
        expectNotice("Saved Arcane to your library.", in: app)
        assertValue(bookmark, "Saved")
        XCTAssertEqual(poster.frame, place, "It isn't moved to the front.")
        capture("Library, Arcane saved again", app)

        // Its page doesn't count as leaving.
        bookmark.tap()
        assertValue(bookmark, "Not saved")
        poster.tap()
        let save = app.buttons["detail-library-section"]
        XCTAssertTrue(save.waitForExistence(timeout: 6))
        XCTAssertEqual(save.label, "Save")
        back(app)
        XCTAssertTrue(poster.waitForExistence(timeout: 6))

        app.tabBars.buttons["Discover"].tap()
        app.tabBars.buttons["Library"].tap()
        XCTAssertTrue(other.waitForExistence(timeout: 6))
        XCTAssertFalse(poster.exists)
        capture("Library after coming back", app)

        // Leaving with its page open counts too.
        let otherBookmark = app.buttons["library-bookmark-1396"]
        otherBookmark.tap()
        assertValue(otherBookmark, "Not saved")
        other.tap()
        XCTAssertTrue(save.waitForExistence(timeout: 6))
        app.tabBars.buttons["Discover"].tap()
        app.tabBars.buttons["Library"].tap()
        XCTAssertTrue(save.waitForExistence(timeout: 6))
        back(app)
        XCTAssertTrue(app.staticTexts["Your library is empty"].waitForExistence(timeout: 6))
        XCTAssertFalse(other.exists)
    }

    func testShowPageSavesAndRemoves() {
        let app = launchGuest()
        let card = app.buttons["discover-card-94605"]
        XCTAssertTrue(card.waitForExistence(timeout: 8))
        card.tap()
        let save = app.buttons["detail-library-section"]
        XCTAssertTrue(save.waitForExistence(timeout: 6))
        XCTAssertEqual(save.label, "Save")
        save.tap()
        expectNotice("Saved Arcane to your library.", in: app)
        XCTAssertTrue(save.wait(for: \.label, toEqual: "Saved", timeout: 5))
        let backButton = app.navigationBars.buttons.firstMatch
        XCTAssertTrue(app.staticTexts["app-notice"].frame.intersects(backButton.frame), "It is over the header.")
        capture("Show page, saved", app)
        save.tap()
        expectNotice("Removed Arcane from your library.", in: app)
        XCTAssertTrue(save.wait(for: \.label, toEqual: "Save", timeout: 5))
        capture("Show page, removed", app)
    }

    func testEmptyLibraryHasNoProfileButton() {
        let app = launchGuest()
        app.tabBars.buttons["Library"].tap()
        XCTAssertTrue(app.staticTexts["Your library is empty"].waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["library-profile-button"].exists)
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Profile")).firstMatch.exists)
    }
}

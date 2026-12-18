import XCTest

final class bingeableUITests: WatchGuideUITestCase {
    func testDiscoverBookmarkRestoresPreviousShelfAfterUndo() {
        let app = launchGuest()
        let bookmark = app.buttons["discover-save-94605"]
        XCTAssertTrue(bookmark.waitForExistence(timeout: 8))
        XCTAssertEqual(bookmark.label, "Save to library")
        bookmark.tap()
        assertValue(bookmark, "Waiting")

        app.tabBars.buttons["Library"].tap()
        let libraryMenu = app.buttons["library-overflow-94605"]
        assertValue(libraryMenu, "Waiting")
        app.tabBars.buttons["Discover"].tap()
        bookmark.tap()
        let watching = app.buttons["Move to Watching"]
        XCTAssertTrue(watching.waitForExistence(timeout: 5))
        capture("Discover bookmark shelf menu", app)
        watching.tap()
        assertValue(bookmark, "Watching")

        let undo = app.buttons["Undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5))
        undo.tap()
        assertValue(bookmark, "Waiting")
        bookmark.tap()
        watching.tap()
        assertValue(bookmark, "Watching")
        bookmark.tap()
        app.buttons["Remove from Library"].tap()
        let unsaved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Save to library"), object: bookmark)
        XCTAssertEqual(XCTWaiter.wait(for: [unsaved], timeout: 5), .completed)
        capture("Removed bookmark with Undo", app)
        undo.tap()
        assertValue(bookmark, "Watching")

        app.terminate()
        let relaunched = launchGuest(reset: false)
        relaunched.tabBars.buttons["Library"].tap()
        assertValue(relaunched.buttons["library-overflow-94605"], "Watching")
        XCTAssertTrue(relaunched.staticTexts["In progress"].exists)
    }

    func testFeaturedMenuStaysOpenAndChangesOriginalShow() {
        let app = launchGuest()
        let arcane = app.buttons["discover-save-94605"]
        XCTAssertTrue(arcane.waitForExistence(timeout: 8))
        arcane.tap()
        assertValue(arcane, "Waiting")
        arcane.tap()
        let watching = app.buttons["Move to Watching"]
        XCTAssertTrue(watching.waitForExistence(timeout: 5))
        XCTAssertFalse(watching.waitForNonExistence(timeout: 9),
                       "An idle featured card must keep its shelf menu open.")
        watching.tap()
        app.tabBars.buttons["Library"].tap()
        assertValue(app.buttons["library-overflow-94605"], "Watching")
    }

    /// Show Detail's cover line reads "Genres · status" as one text.
    private func heroStatus(_ status: String, in app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label ENDSWITH %@", status)).firstMatch
    }

    func testGenrePosterSavesAndReturnsDirectlyFromDetail() {
        let app = launchGuest()
        let action = app.scrollViews["discover-rail-genre-10759"]
        let arcane = action.buttons["discover-genre-10759-card-94605"]
        let dragon = action.buttons["discover-genre-10759-card-94997"]
        let bookmark = action.buttons["discover-genre-10759-save-94997"]
        revealGenreShelf(action, in: app)
        XCTAssertTrue(arcane.label.contains("Full series"))
        XCTAssertTrue(dragon.label.contains("Through season 3"))
        capture("Direct genre shelves on Discover", app)
        let arcaneTitle = arcane.staticTexts["Arcane"]
        let dragonTitle = dragon.staticTexts["House of the Dragon"]
        XCTAssertTrue(arcaneTitle.exists && dragonTitle.exists)
        XCTAssertEqual(arcane.frame.minY, dragon.frame.minY, accuracy: 1)
        XCTAssertEqual(arcaneTitle.frame.minY, dragonTitle.frame.minY, accuracy: 1,
                       "A wrapped title should begin at the same poster baseline as a one-line title.")
        XCTAssertTrue(app.staticTexts["Action & Adventure"].isHittable)
        XCTAssertTrue(app.staticTexts["Animation"].exists)

        bookmark.tap()
        assertValue(bookmark, "Waiting")
        XCTAssertTrue(app.staticTexts["app-wordmark"].isHittable)
        dragon.tap()
        XCTAssertTrue(app.buttons["detail-library-section"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["House of the Dragon"].exists)
        XCTAssertTrue(heroStatus("3 full seasons · Ongoing", in: app).waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["app-wordmark"].exists)

        let watch = app.buttons["detail-providers-section"]
        show(watch, in: app)
        watch.tap()
        XCTAssertTrue(app.staticTexts["Streaming availability is unconfirmed for your region."].waitForExistence(timeout: 6))
        back(app)
        XCTAssertTrue(app.staticTexts["app-wordmark"].waitForExistence(timeout: 5))
        XCTAssertTrue(dragon.isHittable)
        assertValue(bookmark, "Waiting")
        app.tabBars.buttons["Library"].tap()
        assertValue(app.buttons["library-overflow-94997"], "Waiting")
    }

    func testDramaShelfScrollsHorizontallyAndRestoresItsPoster() {
        let app = launchGuest()
        let drama = app.scrollViews["discover-rail-genre-18"]
        let dragon = drama.buttons["discover-genre-18-card-94997"]
        let severance = drama.buttons["discover-genre-18-card-95396"]
        let breakingBad = drama.buttons["discover-genre-18-card-1396"]
        revealGenreShelf(drama, in: app)
        XCTAssertTrue(dragon.label.contains("Through season 3"))
        XCTAssertTrue(severance.label.contains("Through season 2"))
        let originalX = dragon.frame.minX
        drama.swipeLeft()
        XCTAssertLessThan(dragon.frame.minX, originalX - 15)
        XCTAssertTrue(breakingBad.isHittable)
        XCTAssertTrue(breakingBad.label.contains("Full series"))
        let posterPosition = breakingBad.frame.origin
        breakingBad.tap()
        XCTAssertTrue(app.staticTexts["Breaking Bad"].waitForExistence(timeout: 6))
        XCTAssertTrue(heroStatus("The whole series is out.", in: app).waitForExistence(timeout: 8))
        back(app)
        XCTAssertTrue(app.staticTexts["app-wordmark"].waitForExistence(timeout: 5))
        XCTAssertTrue(breakingBad.isHittable)
        XCTAssertEqual(breakingBad.frame.minX, posterPosition.x, accuracy: 3)
        XCTAssertEqual(breakingBad.frame.minY, posterPosition.y, accuracy: 3)

        let completeSeries = app.scrollViews["discover-rail-complete-series"]
        let releasePoster = completeSeries.buttons["discover-card-1396"]
        show(releasePoster, in: app)
        releasePoster.tap()
        XCTAssertTrue(app.staticTexts["Breaking Bad"].waitForExistence(timeout: 6))
    }

    private func revealGenreShelf(_ rail: XCUIElement, in app: XCUIApplication) {
        show(rail, in: app)
        // Keep the section heading and poster captions clear of the app header and tab bar.
        let desiredTop = app.frame.height * 0.19
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.46, dy: 0.55))
        for _ in 0..<5 {
            let distance = rail.frame.minY - desiredTop
            if abs(distance) < 20 { break }
            let end = start.withOffset(CGVector(dx: 0, dy: -min(max(distance, -260), 260)))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
    }

    func testBingeWorthyRailUsesVerifiedPilotsAndKeepsBookmarkOnItsShow() {
        let app = launchGuest()
        let rail = app.scrollViews["discover-rail-binge-worthy"]
        let breakingBad = rail.buttons["discover-binge-worthy-card-1396"]
        let arcane = rail.buttons["discover-binge-worthy-card-94605"]
        XCTAssertTrue(rail.waitForExistence(timeout: 10))
        show(breakingBad, in: app)
        if breakingBad.frame.maxY > app.frame.height * 0.84 {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
            let end = start.withOffset(CGVector(dx: 0, dy: -150))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        XCTAssertLessThan(breakingBad.frame.minX, arcane.frame.minX)
        capture("Binge-worthy rail with top-rated verified shows", app)

        let severance = rail.buttons["discover-binge-worthy-card-95396"]
        scrollToPoster(severance, in: rail, app: app)
        let dragon = rail.buttons["discover-binge-worthy-card-94997"]
        XCTAssertLessThan(dragon.frame.minX, severance.frame.minX)
        let save = rail.buttons["discover-binge-worthy-save-95396"]
        save.tap()
        assertValue(save, "Waiting")
        severance.tap()
        XCTAssertTrue(app.staticTexts["Severance"].waitForExistence(timeout: 6))
        XCTAssertTrue(heroStatus("2 full seasons · Ongoing", in: app).waitForExistence(timeout: 8))
        back(app)
        XCTAssertTrue(severance.waitForExistence(timeout: 6))
        app.tabBars.buttons["Library"].tap()
        assertValue(app.buttons["library-overflow-95396"], "Waiting")
    }

    private func scrollToPoster(_ poster: XCUIElement, in rail: XCUIElement, app: XCUIApplication) {
        let leading = rail.coordinate(withNormalizedOffset: CGVector(dx: 0.22, dy: 0.5))
        let trailing = rail.coordinate(withNormalizedOffset: CGVector(dx: 0.78, dy: 0.5))
        for _ in 0..<7 {
            let card = poster.exists ? poster.frame : .zero
            let viewport = rail.frame.intersection(app.frame)
            let center = CGPoint(x: card.midX, y: card.midY)
            if !card.isEmpty, viewport.contains(center), poster.isHittable { return }
            let scrollRight = !card.isEmpty && center.x < viewport.minX
            let start = scrollRight ? leading : trailing
            let end = scrollRight ? trailing : leading
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.15)
        }
        XCTFail("Could not reach \(poster.identifier) in \(rail.identifier).")
    }

    func testLaunchPerformance() {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TEST_USE_FIXTURE_REPOSITORY"] = "1"
        measure(metrics: [XCTApplicationLaunchMetric()]) { app.launch() }
    }
}

import XCTest

/// "New updates" at the top of the Library, with made-up shows whose dates are counted from today.
final class NewUpdatesUITests: WatchGuideUITestCase {
    func testNewUpdatesLeaveOnceTheirPageIsOpened() {
        var app = launch("earlier=7,details,news", account: "signedOut")
        XCTAssertTrue(app.buttons["auth-guest"].waitForExistence(timeout: 8))
        app.buttons["auth-guest"].tap()
        openLibrary(app)
        let section = app.staticTexts["library-section-newUpdates"]
        XCTAssertTrue(section.waitForExistence(timeout: 8))
        XCTAssertEqual(section.label, "New updates")
        let expected = [
            (1, "The Long Orchard, Season 4 is out"), (4, "Tin Comet, Season 2 is out"),
            (5, "Night Ferry, Season 4 starts tomorrow"), (3, "Salt Road, Season 2 starts tomorrow")
        ]
        for (id, label) in expected {
            XCTAssertEqual(row(id, in: app).label, label)
            XCTAssertEqual(app.buttons.matching(identifier: "library-row-990000\(id)").count, 1)
        }
        // In reading order, above the other groups.
        let frames = expected.map { row($0.0, in: app).frame }
        XCTAssertLessThan(frames[0].minX, frames[1].minX)
        XCTAssertLessThan(frames[1].minY, frames[2].minY)
        XCTAssertLessThan(frames[2].minX, frames[3].minX)
        XCTAssertLessThan(section.frame.minY, frames[0].minY)
        capture("New updates", app)

        row(4, in: app).tap()
        let status = app.staticTexts["2 full seasons · Ongoing"]
        XCTAssertTrue(status.waitForExistence(timeout: 8))
        // The show leaves the group behind this page, which must stay open, also after another tab.
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        XCTAssertTrue(status.exists)
        capture("One-day season, page", app)
        app.tabBars.buttons["Discover"].tap()
        app.tabBars.buttons["Library"].tap()
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        let season = app.buttons["Season 2"]
        show(season, in: app)
        XCTAssertEqual(season.value as? String, "Complete")
        season.tap()
        capture("One-day season, complete", app)

        back(app)
        XCTAssertTrue(section.waitForExistence(timeout: 5))
        capture("New updates after opening one", app)
        for id in [1, 5, 3] { XCTAssertTrue(row(id, in: app).label.contains("Season")) }
        XCTAssertFalse(app.buttons["Tin Comet, Season 2 is out"].exists)
        show(row(4, in: app), in: app)
        XCTAssertEqual(row(4, in: app).label, "Tin Comet, 2 full seasons")
        capture("Back in its usual group", app)

        app = launch("keep,details,news", account: "keepSession,signedOut")
        openLibrary(app)
        XCTAssertTrue(section.waitForExistence(timeout: 8))
        XCTAssertEqual(row(1, in: app).label, "The Long Orchard, Season 4 is out")
        show(row(4, in: app), in: app)
        XCTAssertEqual(row(4, in: app).label, "Tin Comet, 2 full seasons")
    }

    func testLargestText() {
        let app = launch("earlier=7,details,news", account: "signedOut", largeText: true)
        XCTAssertTrue(app.buttons["auth-guest"].waitForExistence(timeout: 8))
        show(app.buttons["auth-guest"], in: app)
        app.buttons["auth-guest"].tap()
        openLibrary(app)
        XCTAssertTrue(app.staticTexts["library-section-newUpdates"].waitForExistence(timeout: 8))
        show(row(1, in: app), in: app)
        capture("Largest text, New updates", app)
    }

    // MARK: - Helpers

    private func launch(_ storage: String, account: String, largeText: Bool = false) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment = [
            "UI_TEST_USE_FIXTURE_REPOSITORY": "1", "UI_TEST_STORAGE": storage, "UI_TEST_ACCOUNT_DELETION": account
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

    private func row(_ id: Int, in app: XCUIApplication) -> XCUIElement {
        app.buttons["library-row-990000\(id)"].firstMatch
    }
}

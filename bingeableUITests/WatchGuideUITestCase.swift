import XCTest

@MainActor
class WatchGuideUITestCase: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func launchGuest(reset: Bool = true, seededShows: Int = 0) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["UI_TEST_USE_FIXTURE_REPOSITORY"] = "1"
        if reset {
            for key in ["UI_TEST_RESET_LIBRARY", "UI_TEST_RESET_RECENTS", "UI_TEST_RESET_PROFILE"] {
                app.launchEnvironment[key] = "1"
            }
        }
        if seededShows > 0 { app.launchEnvironment["UI_TEST_LIBRARY_SEED_COUNT"] = String(seededShows) }
        app.launch()
        let guest = app.buttons["Continue as Guest"]
        if !app.tabBars.buttons["Discover"].exists, guest.waitForExistence(timeout: 5) { guest.tap() }
        XCTAssertTrue(app.tabBars.buttons["Discover"].waitForExistence(timeout: 8))
        return app
    }

    func show(_ element: XCUIElement, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.34))
        let bottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.7))
        for _ in 0..<7 {
            if element.exists && element.isHittable { return }
            let above = element.exists && element.frame.midY < app.frame.midY
            if above { top.press(forDuration: 0.05, thenDragTo: bottom) }
            else { bottom.press(forDuration: 0.05, thenDragTo: top) }
        }
        XCTAssertTrue(element.exists && element.isHittable, "Expected to reach \(element).", file: file, line: line)
    }

    /// Taps the first navigation-bar button that can actually be tapped. Show Detail hides the
    /// system back button (it draws its own), but the hidden one can still be listed first.
    func back(_ app: XCUIApplication) {
        let buttons = app.navigationBars.buttons
        XCTAssertTrue(buttons.firstMatch.waitForExistence(timeout: 5))
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let button = buttons.allElementsBoundByIndex.first(where: { $0.exists && $0.isHittable }) {
                button.tap()
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        XCTFail("No tappable navigation-bar button")
    }

    func assertValue(_ element: XCUIElement, _ value: String, file: StaticString = #filePath, line: UInt = #line) {
        let state = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND value == %@", value), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [state], timeout: 6), .completed, file: file, line: line)
    }

    func capture(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

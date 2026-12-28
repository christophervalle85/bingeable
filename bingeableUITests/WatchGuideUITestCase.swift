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
        let guest = app.buttons["auth-guest"]
        if !app.tabBars.buttons["Discover"].exists, guest.waitForExistence(timeout: 5) { guest.tap() }
        XCTAssertTrue(app.tabBars.buttons["Discover"].waitForExistence(timeout: 8))
        return app
    }

    func show(_ element: XCUIElement, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.34))
        for _ in 0..<7 {
            if element.exists && element.isHittable { return }
            // On the page, not on the keyboard or the bar above it, where a drag scrolls nothing.
            let keyboard = app.keyboards.firstMatch
            let lowest = keyboard.exists ? (keyboard.frame.minY - 70) / app.frame.height : 1
            let bottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: min(0.7, max(lowest, 0.45))))
            let above = element.exists && element.frame.midY < app.frame.midY
            if above { top.press(forDuration: 0.05, thenDragTo: bottom) }
            else { bottom.press(forDuration: 0.05, thenDragTo: top) }
        }
        XCTAssertTrue(element.exists && element.isHittable, "Expected to reach \(element).", file: file, line: line)
    }

    /// Drags from the leading edge to the previous page, or tries to.
    func swipeToPreviousPage(_ app: XCUIApplication) {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.4))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 320, dy: 0)))
        RunLoop.current.run(until: Date().addingTimeInterval(1))
    }

    /// Taps the first navigation-bar button that can actually be tapped. Show Detail hides the
    /// system back button (it draws its own), but the hidden one can still be listed first.
    /// Waits for a message over the button to leave.
    func back(_ app: XCUIApplication) {
        let buttons = app.navigationBars.buttons
        XCTAssertTrue(buttons.firstMatch.waitForExistence(timeout: 5))
        let deadline = Date().addingTimeInterval(8)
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

    /// The message about what was just done, at the top of the screen.
    func expectNotice(
        _ text: String, in app: XCUIApplication, timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line
    ) {
        let notice = app.staticTexts["app-notice"]
        XCTAssertTrue(notice.wait(for: \.label, toEqual: text, timeout: timeout), file: file, line: line)
        XCTAssertLessThan(notice.frame.maxY, app.frame.height / 4, file: file, line: line)
    }

    /// iOS may ask to save a password, or to update one it has for the address from another test.
    func dismissSavePasswordPrompt(_ app: XCUIApplication) {
        for owner in [app, XCUIApplication(bundleIdentifier: "com.apple.springboard")] {
            let notNow = owner.buttons["Not Now"]
            if notNow.waitForExistence(timeout: 2) { notNow.tap() }
        }
    }

    /// Taps the eye beside a password. iOS must not take that for a finished form: it would close
    /// the keyboard, and ask to save what is still being typed.
    func tapPasswordEye(
        _ app: XCUIApplication, field: String = "auth-password",
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let hadKeyboard = app.keyboards.firstMatch.exists
        app.buttons["\(field)-visibility"].tap()
        expectNoSavePasswordPrompt(app, file: file, line: line)
        XCTAssertEqual(app.keyboards.firstMatch.exists, hadKeyboard, file: file, line: line)
    }

    func expectNoSavePasswordPrompt(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        for owner in [app, XCUIApplication(bundleIdentifier: "com.apple.springboard")] {
            XCTAssertFalse(owner.buttons["Not Now"].waitForExistence(timeout: 2), file: file, line: line)
        }
    }

    /// The simulator may slide the keyboard away while a test types; a tap in the field brings it back.
    func bringBackKeyboard(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let keyboard = app.keyboards.firstMatch
        if keyboard.exists, keyboard.frame.minY <= app.frame.maxY - 100 { return }
        app.descendants(matching: .any).matching(NSPredicate(format: "hasKeyboardFocus == true")).firstMatch.tap()
        XCTAssertTrue(app.keyboards.firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 5), file: file, line: line)
    }

    /// Once the page has scrolled there.
    func expect(
        _ element: XCUIElement, endsAtLeast space: CGFloat, above other: XCUIElement,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        // The keyboard and the page can both still be moving.
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        XCTAssertLessThanOrEqual(element.frame.maxY + space, other.frame.minY, file: file, line: line)
    }

    /// Pastes into a field that is empty.
    func paste(_ text: String, into field: XCUIElement, app: XCUIApplication, line: UInt = #line) {
        UIPasteboard.general.string = text
        let paste = app.menuItems["Paste"]
        field.press(forDuration: 1.2)
        if !paste.waitForExistence(timeout: 3) { field.tap() }
        XCTAssertTrue(paste.waitForExistence(timeout: 5), line: line)
        paste.tap()
    }

    /// Taps a password that was hidden again. iOS can show it then, whatever the eye says.
    func expectStaysHidden(_ password: XCUIElement, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(password.waitForExistence(timeout: 5), file: file, line: line)
        password.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), file: file, line: line)
        XCTAssertFalse(password.waitForNonExistence(timeout: 2), "It shows.", file: file, line: line)
    }

    /// `wholeScreen` also shows what isn't the app's own, such as the keyboard.
    func capture(_ name: String, _ app: XCUIApplication, wholeScreen: Bool = false) {
        let attachment = XCTAttachment(screenshot: wholeScreen ? XCUIScreen.main.screenshot() : app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

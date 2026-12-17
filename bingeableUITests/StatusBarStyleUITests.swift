import XCTest

/// The clock and status icons are white over Show Detail's dark cover and bar, and dark again
/// on the light screens. Read from the screenshot, since the style isn't exposed to UI tests.
/// The clock's area assumes a portrait iPhone with a Dynamic Island, like the QA simulator.
final class StatusBarStyleUITests: WatchGuideUITestCase {
    func testStatusBarTurnsLightOnShowDetailAndBackOnLeaving() {
        let app = launchGuest()
        expectStatusBar(light: false, "Discover's clock should be dark on paper.")

        app.tabBars.buttons["Search"].tap()
        let field = app.textFields["search-query"]
        XCTAssertTrue(field.waitForExistence(timeout: 6))
        field.tap()
        field.typeText("arc\n")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        let result = app.buttons["search-result-94605"]
        XCTAssertTrue(result.waitForExistence(timeout: 8))
        result.tap()
        XCTAssertTrue(app.buttons["detail-library-section"].waitForExistence(timeout: 8))
        expectStatusBar(light: true, "The clock should be white over the cover.")

        // Another tab: Show Detail stays on the Search stack but leaves the window.
        app.tabBars.buttons["Discover"].tap()
        expectStatusBar(light: false, "Discover's clock should be dark while Show Detail waits in Search.")
        app.tabBars.buttons["Search"].tap()
        XCTAssertTrue(app.buttons["detail-library-section"].waitForExistence(timeout: 6))
        expectStatusBar(light: true, "Coming back to Show Detail should bring the white clock back.")

        // A swipe back that's let go early stays on Show Detail.
        let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
        edge.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)))
        XCTAssertTrue(app.buttons["detail-library-section"].waitForExistence(timeout: 4))
        expectStatusBar(light: true, "A cancelled swipe back should keep the white clock.")

        app.swipeUp(velocity: .fast)
        app.swipeUp(velocity: .fast)
        expectStatusBar(light: true, "The clock should stay white on the dark bar.")

        // A full swipe back.
        edge.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)))
        XCTAssertTrue(result.waitForExistence(timeout: 6))
        expectStatusBar(light: false, "Swiping back should bring the dark clock back.")

        result.tap()
        XCTAssertTrue(app.buttons["detail-library-section"].waitForExistence(timeout: 8))
        expectStatusBar(light: true, "Reopening Show Detail should turn the clock white again.")
        back(app)
        XCTAssertTrue(result.waitForExistence(timeout: 6))
        expectStatusBar(light: false, "The back button should bring the dark clock back.")
    }

    /// Waits up to 3 s for the clock to turn light or dark: the change follows a screen
    /// transition and a short fade.
    private func expectStatusBar(light: Bool, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(3)
        var brightness = Double.nan
        repeat {
            brightness = statusBarText(file: file, line: line)
            if light ? brightness > 0.7 : brightness < 0.35 { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        } while Date() < deadline
        XCTFail("\(message) Clock brightness: \(brightness)", file: file, line: line)
    }

    /// The brightness (0–1) of the clock's text: the pixels in the clock's area that stand out
    /// from that area's typical colour, averaged.
    private func statusBarText(file: StaticString = #filePath, line: UInt = #line) -> Double {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.lifetime = .deleteOnSuccess
        add(attachment)
        guard let image = screenshot.image.cgImage else {
            XCTFail("No screenshot", file: file, line: line)
            return .nan
        }
        let scale = screenshot.image.scale
        // The clock sits at the top left, above the navigation bar's buttons.
        let region = CGRect(x: 20 * scale, y: 12 * scale, width: 100 * scale, height: 32 * scale).integral
        guard let crop = image.cropping(to: region) else { return .nan }
        let width = crop.width, height = crop.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return .nan }
        let luminances = stride(from: 0, to: pixels.count, by: 4).map { i in
            (0.2126 * Double(pixels[i]) + 0.7152 * Double(pixels[i + 1]) + 0.0722 * Double(pixels[i + 2])) / 255
        }
        let background = luminances.sorted()[luminances.count / 2]
        let text = luminances.filter { abs($0 - background) > 0.3 }
        // No pixels stand out: the clock is the same shade as what's behind it.
        guard text.count > 20 else { return .nan }
        return text.reduce(0, +) / Double(text.count)
    }
}

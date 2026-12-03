import XCTest
import UIKit

final class SettingsViewUITests: WatchGuideUITestCase {
    func testRootSettingsReturnsToEachOfThreeTabsAndPreservesSearch() {
        let app = launchGuest(seededShows: 18)
        XCTAssertEqual(app.tabBars.buttons.allElementsBoundByIndex.map(\.label), ["Discover", "Search", "Library"])
        for tab in ["Discover", "Library", "Search"] {
            let root = app.tabBars.buttons[tab]
            root.tap()
            XCTAssertTrue(root.isSelected)
            var libraryAnchor: XCUIElement?
            var libraryOffset: CGFloat?
            if tab == "Library" {
                let list = app.scrollViews["library-list"]
                list.swipeUp()
                let visible = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "library-row-")).allElementsBoundByIndex
                guard let anchor = visible.first(where: { $0.isHittable && app.frame.insetBy(dx: 0, dy: 140).contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }) else {
                    XCTFail("A scrolled Library should have a visible poster.")
                    return
                }
                libraryAnchor = app.buttons[anchor.identifier]
                libraryOffset = anchor.frame.midY
            }
            if tab == "Search" {
                let field = app.textFields["search-query"]
                field.tap()
                field.typeText("arc")
                XCTAssertTrue(app.buttons["search-result-94605"].waitForExistence(timeout: 8))
            }
            app.buttons["app-settings"].tap()
            XCTAssertTrue(app.staticTexts["settings-heading"].waitForExistence(timeout: 5))
            XCTAssertFalse(app.buttons["app-settings"].exists)
            back(app)
            XCTAssertTrue(app.buttons["app-settings"].waitForExistence(timeout: 5))
            XCTAssertTrue(root.isSelected)
            if let libraryAnchor, let libraryOffset {
                XCTAssertEqual(libraryAnchor.frame.midY, libraryOffset, accuracy: 3)
            }
            if tab == "Search" {
                XCTAssertEqual(app.textFields["search-query"].value as? String, "arc")
                XCTAssertTrue(app.buttons["search-result-94605"].exists)
            }
        }
    }

    func testMultipleServiceChoicesSaveImmediatelyAndIndependently() {
        let app = launchGuest()
        app.buttons["app-settings"].tap()
        let providers = [
            (8, "Netflix"), (15, "Hulu"), (384, "Max"), (9, "Prime Video"),
            (350, "Apple TV+"), (337, "Disney+"), (386, "Peacock"), (531, "Paramount+")
        ]
        let serviceButtons = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "profile-provider-"))
        XCTAssertTrue(app.buttons["profile-provider-8"].waitForExistence(timeout: 6))
        XCTAssertEqual(serviceButtons.count, providers.count)
        for (id, name) in providers {
            let provider = app.buttons["profile-provider-\(id)"]
            XCTAssertEqual(provider.label, name)
            XCTAssertEqual(provider.value as? String, "not-selected")
        }

        let netflix = app.buttons["profile-provider-8"]
        let hulu = app.buttons["profile-provider-15"]
        netflix.tap()
        hulu.tap()
        assertValue(netflix, "selected")
        assertValue(hulu, "selected")
        XCTAssertTrue(app.staticTexts["settings-heading"].isHittable)
        capture("Settings with Netflix and Hulu selected", app)

        app.terminate()
        let relaunched = launchGuest(reset: false)
        relaunched.buttons["app-settings"].tap()
        let savedNetflix = relaunched.buttons["profile-provider-8"]
        let savedHulu = relaunched.buttons["profile-provider-15"]
        assertValue(savedNetflix, "selected")
        assertValue(savedHulu, "selected")
        savedHulu.tap()
        assertValue(savedHulu, "not-selected")
        assertValue(savedNetflix, "selected")
        back(relaunched)
        relaunched.buttons["app-settings"].tap()
        assertValue(savedHulu, "not-selected")
        assertValue(savedNetflix, "selected")
    }

    func testArcaneListsAllRegionalOffersAndPrioritizesAvailableSelectedServices() {
        let app = launchGuest()
        app.terminate()
        app.launchEnvironment["UI_TEST_REGIONAL_OFFERS"] = "1"
        app.launch()
        app.tabBars.buttons["Search"].tap()
        let search = app.textFields["search-query"]
        search.tap()
        search.typeText("Arcane\n")
        let arcane = app.buttons["search-result-94605"]
        XCTAssertTrue(arcane.waitForExistence(timeout: 8))

        let scenarios: [(addedService: Int?, expectedOrder: [Int])] = [
            (nil, [8, 337, 384]), (15, [8, 337, 384]), (337, [337, 8, 384])
        ]
        for (addedService, expectedOrder) in scenarios {
            if let addedService {
                app.buttons["app-settings"].tap()
                let provider = app.buttons["profile-provider-\(addedService)"]
                provider.tap()
                assertValue(provider, "selected")
                back(app)
            }
            arcane.tap()
            XCTAssertTrue(app.buttons["detail-library-section"].waitForExistence(timeout: 6))
            let rows = expectedOrder.map { id in
                app.descendants(matching: .any).matching(identifier: "detail-provider-\(id)").firstMatch
            }
            show(rows[2], in: app)
            for row in rows { XCTAssertTrue(row.isHittable) }
            XCTAssertLessThan(rows[0].frame.midY, rows[1].frame.midY)
            XCTAssertLessThan(rows[1].frame.midY, rows[2].frame.midY)
            let names = addedService == 337 ? ["Disney Plus", "Netflix", "HBO Max"] : ["Netflix", "Disney Plus", "HBO Max"]
            for (row, name) in zip(rows, names) { XCTAssertTrue(row.label.hasPrefix(name)) }
            XCTAssertEqual(rows.filter { $0.label.contains("One of your services") }.map(\.identifier),
                           addedService == 337 ? ["detail-provider-337"] : [])
            XCTAssertEqual(app.staticTexts["None of your services are listed."].exists, addedService == 15)
            XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "detail-provider-15").firstMatch.exists)
            if addedService == 337 { capture("Arcane regional offers with Disney Plus selected", app) }
            back(app)
            XCTAssertTrue(arcane.isHittable)
        }
    }

    func testAccessibilitySizeListsServicesInOneColumnAndKeepsFooterReachable() {
        let app = launchGuest()
        app.terminate()
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", UIContentSizeCategory.accessibilityExtraExtraExtraLarge.rawValue]
        app.launch()
        app.buttons["app-settings"].tap()

        let netflix = app.buttons["profile-provider-8"]
        let hulu = app.buttons["profile-provider-15"]
        XCTAssertTrue(netflix.waitForExistence(timeout: 6))
        XCTAssertEqual(netflix.frame.minX, hulu.frame.minX, accuracy: 1)
        XCTAssertGreaterThan(hulu.frame.minY, netflix.frame.maxY)
        netflix.tap()
        assertValue(netflix, "selected")
        capture("Settings services at accessibility text size", app)

        let paramount = app.buttons["profile-provider-531"]
        show(paramount, in: app)
        paramount.tap()
        assertValue(paramount, "selected")
        let account = app.buttons["profile-sign-out"]
        show(account, in: app)
        XCTAssertEqual(account.label, "Sign in")
        capture("Settings account at accessibility text size", app)

        app.scrollViews.firstMatch.swipeUp()
        let credit = app.descendants(matching: .any).matching(identifier: "settings-catalog-credit").firstMatch
        show(credit, in: app)
        let heading = app.staticTexts["Credits"]
        let logo = app.images["The Movie Database"]
        XCTAssertTrue(heading.isHittable)
        XCTAssertTrue(logo.isHittable)
        XCTAssertLessThan(account.frame.maxY, heading.frame.minY)
        XCTAssertLessThan(heading.frame.maxY, logo.frame.minY)
        XCTAssertLessThan(logo.frame.maxY, credit.frame.minY)
        XCTAssertGreaterThanOrEqual(credit.frame.minX, app.frame.minX)
        XCTAssertLessThanOrEqual(credit.frame.maxX, app.frame.maxX)
        XCTAssertLessThanOrEqual(credit.frame.maxY, app.tabBars.firstMatch.frame.minY)
        capture("Inline catalog credit at maximum accessibility text size", app)
    }

    func testSettingsShowsInlineCatalogCreditBelowAccountAndOpensGuestSignIn() {
        let app = launchGuest()
        app.buttons["app-settings"].tap()

        let serviceHeading = app.staticTexts.matching(NSPredicate(format: "label == %@", "Choose your streaming services"))
        XCTAssertTrue(serviceHeading.firstMatch.waitForExistence(timeout: 6))
        XCTAssertEqual(serviceHeading.count, 1)
        XCTAssertFalse(app.staticTexts["Streaming services"].exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Choose which services")).firstMatch.exists)
        XCTAssertFalse(app.buttons["settings-about"].exists)
        XCTAssertFalse(app.buttons["About Bingeable"].exists)
        XCTAssertFalse(app.staticTexts["Troubleshooting"].exists)
        XCTAssertFalse(app.buttons["profile-cache-clear"].exists)
        XCTAssertFalse(app.buttons["Clear catalog cache"].exists)

        let netflix = app.buttons["profile-provider-8"]
        netflix.tap()
        assertValue(netflix, "selected")
        let signIn = app.buttons["profile-sign-out"]
        let credit = app.descendants(matching: .any).matching(identifier: "settings-catalog-credit").firstMatch
        let heading = app.staticTexts["Credits"]
        let logo = app.images["The Movie Database"]
        show(credit, in: app)
        XCTAssertTrue(heading.isHittable)
        XCTAssertFalse(app.buttons["settings-credits"].exists)
        XCTAssertFalse(app.buttons["Credits"].exists)
        XCTAssertTrue(logo.isHittable)
        XCTAssertLessThan(signIn.frame.maxY, heading.frame.minY)
        XCTAssertLessThan(heading.frame.maxY, logo.frame.minY)
        XCTAssertLessThan(logo.frame.maxY, credit.frame.minY)
        XCTAssertEqual(credit.label, "This product uses the TMDB API but is not endorsed or certified by TMDB.")
        capture("Settings with inline TMDB attribution", app)
        show(signIn, in: app)
        XCTAssertEqual(signIn.label, "Sign in")
        signIn.tap()
        XCTAssertTrue(app.buttons["Continue as Guest"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.buttons["Sign In"].exists)
    }
}

import XCTest
import UIKit

final class YouViewUITests: WatchGuideUITestCase {
    func testYouTabSitsAfterLibraryAndLeavesOtherTabsWhereTheyWere() {
        let app = launchGuest(seededShows: 18)
        XCTAssertEqual(app.tabBars.buttons.allElementsBoundByIndex.map(\.label), ["Discover", "Search", "Library", "You"])
        let you = app.tabBars.buttons["You"]
        for tab in ["Discover", "Library", "Search"] {
            let root = app.tabBars.buttons[tab]
            root.tap()
            XCTAssertTrue(root.isSelected)
            XCTAssertTrue(app.staticTexts["app-wordmark"].waitForExistence(timeout: 5))
            XCTAssertFalse(app.buttons["app-settings"].exists)
            XCTAssertFalse(app.buttons["you-settings"].exists)
            XCTAssertFalse(app.buttons["Settings"].exists)
            XCTAssertFalse(app.buttons["library-profile-button"].exists)
            var libraryAnchor: XCUIElement?
            var libraryOffset: CGFloat?
            if tab == "Library" {
                let list = app.scrollViews["library-list"]
                list.swipeUp()
                // A swipe keeps scrolling for a moment; measure once the list has stopped.
                settle(list)
                let visible = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "library-row-")).allElementsBoundByIndex
                guard let anchor = visible.first(where: { $0.isHittable && app.frame.insetBy(dx: 0, dy: 140).contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }) else {
                    XCTFail("A scrolled Library should have a visible poster.")
                    return
                }
                libraryAnchor = app.buttons[anchor.identifier]
                libraryOffset = settledMidY(of: app.buttons[anchor.identifier])
            }
            if tab == "Search" {
                let field = app.textFields["search-query"]
                field.tap()
                // Submitting closes the keyboard, which otherwise covers the tab bar.
                field.typeText("arc\n")
                XCTAssertTrue(app.buttons["search-result-94605"].waitForExistence(timeout: 8))
            }
            XCTAssertTrue(you.wait(for: \.isHittable, toEqual: true, timeout: 5))
            you.tap()
            XCTAssertTrue(you.isSelected)
            XCTAssertTrue(identity(in: app).waitForExistence(timeout: 5))
            root.tap()
            XCTAssertTrue(root.isSelected)
            if let libraryAnchor, let libraryOffset {
                XCTAssertEqual(settledMidY(of: libraryAnchor), libraryOffset, accuracy: 3)
            }
            if tab == "Search" {
                XCTAssertEqual(app.textFields["search-query"].value as? String, "arc")
                XCTAssertTrue(app.buttons["search-result-94605"].exists)
            }
        }
    }

    /// Waits until the element stops moving, then returns where its middle is.
    private func settledMidY(of element: XCUIElement, timeout: TimeInterval = 4) -> CGFloat {
        var last = element.frame.midY
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.25)
            let now = element.frame.midY
            if abs(now - last) < 0.5 { return now }
            last = now
        }
        return last
    }

    private func settle(_ scrollView: XCUIElement) {
        let first = scrollView.descendants(matching: .button).firstMatch
        _ = settledMidY(of: first.exists ? first : scrollView)
    }

    func testGuestSeesSilhouetteNameAndSignInOnly() {
        let app = openYou(launchGuest())
        let identity = identity(in: app)
        XCTAssertEqual(identity.label, "Guest")
        XCTAssertTrue(app.buttons["you-sign-in"].exists)
        XCTAssertEqual(app.buttons["you-sign-in"].label, "Sign in")
        XCTAssertFalse(app.buttons["you-edit-profile"].exists)
        // Photos need an account: a guest's picture has no edit badge and isn't a button.
        XCTAssertFalse(app.buttons["you-edit-avatar"].exists)
        XCTAssertFalse(app.buttons["you-add-photo"].exists)
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "edit-profile-panel").firstMatch.exists)
        XCTAssertTrue(app.staticTexts["Your services"].exists)
        XCTAssertTrue(app.buttons["you-region-row"].exists)
        capture("You tab as a guest", app)
    }

    func testMultipleServiceChoicesSaveImmediatelyAndIndependently() {
        let app = openYou(launchGuest())
        let providers = [
            (8, "Netflix"), (15, "Hulu"), (384, "Max"), (9, "Prime Video"),
            (350, "Apple TV+"), (337, "Disney+"), (386, "Peacock"), (531, "Paramount+")
        ]
        let serviceButtons = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "you-provider-"))
        XCTAssertTrue(app.buttons["you-provider-8"].waitForExistence(timeout: 6))
        XCTAssertEqual(serviceButtons.count, providers.count)
        for (id, name) in providers {
            let provider = app.buttons["you-provider-\(id)"]
            XCTAssertEqual(provider.label, name)
            assertSelected(provider, false)
        }

        let netflix = app.buttons["you-provider-8"]
        let hulu = app.buttons["you-provider-15"]
        XCTAssertEqual(netflix.frame.minY, hulu.frame.minY, accuracy: 1, "Tiles sit two to a row.")
        netflix.tap()
        hulu.tap()
        assertSelected(netflix, true)
        assertSelected(hulu, true)
        capture("You tab with Netflix and Hulu selected", app)

        app.terminate()
        let relaunched = openYou(launchGuest(reset: false))
        let savedNetflix = relaunched.buttons["you-provider-8"]
        let savedHulu = relaunched.buttons["you-provider-15"]
        assertSelected(savedNetflix, true)
        assertSelected(savedHulu, true)
        savedHulu.tap()
        assertSelected(savedHulu, false)
        assertSelected(savedNetflix, true)
        relaunched.tabBars.buttons["Discover"].tap()
        relaunched.tabBars.buttons["You"].tap()
        assertSelected(savedHulu, false)
        assertSelected(savedNetflix, true)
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
                openYou(app)
                let provider = app.buttons["you-provider-\(addedService)"]
                show(provider, in: app)
                provider.tap()
                assertSelected(provider, true)
                app.tabBars.buttons["Search"].tap()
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

    func testChosenRegionChangesWhereToWatchAndIPhoneRegionRestoresIt() {
        let app = openYou(launchGuest())
        let row = app.buttons["you-region-row"]
        show(row, in: app)
        let deviceValue = row.value as? String
        row.tap()

        let useDevice = app.buttons["region-use-device"]
        XCTAssertTrue(useDevice.waitForExistence(timeout: 5))
        XCTAssertTrue(useDevice.label.hasPrefix("Use iPhone region"))
        assertSelected(useDevice, true)
        let field = app.searchFields.firstMatch
        field.tap()
        field.typeText("Indi")
        let india = app.buttons["region-IN"]
        XCTAssertTrue(india.waitForExistence(timeout: 5))
        capture("Region picker searching for India", app)
        india.tap()

        XCTAssertTrue(row.waitForExistence(timeout: 5))
        assertValue(row, "India")
        capture("You tab with India chosen", app)

        app.tabBars.buttons["Search"].tap()
        let search = app.textFields["search-query"]
        search.tap()
        search.typeText("Arcane\n")
        let arcane = app.buttons["search-result-94605"]
        XCTAssertTrue(arcane.waitForExistence(timeout: 8))
        arcane.tap()
        let watch = app.buttons["detail-providers-section"]
        XCTAssertTrue(watch.waitForExistence(timeout: 6))
        show(watch, in: app)
        watch.tap()
        XCTAssertTrue(app.staticTexts["No streaming data for India yet."].waitForExistence(timeout: 6))
        back(app)

        openYou(app)
        show(row, in: app)
        row.tap()
        XCTAssertTrue(useDevice.waitForExistence(timeout: 5))
        assertSelected(useDevice, false)
        useDevice.tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertEqual(row.value as? String, deviceValue)
    }

    func testAccessibilitySizeListsServicesInOneColumnAndKeepsAboutReachable() {
        let app = launchGuest()
        app.terminate()
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", UIContentSizeCategory.accessibilityExtraExtraExtraLarge.rawValue]
        app.launch()
        openYou(app)

        let netflix = app.buttons["you-provider-8"]
        let hulu = app.buttons["you-provider-15"]
        XCTAssertTrue(netflix.waitForExistence(timeout: 6))
        show(netflix, in: app)
        XCTAssertEqual(netflix.frame.minX, hulu.frame.minX, accuracy: 1)
        XCTAssertGreaterThan(hulu.frame.minY, netflix.frame.maxY)
        netflix.tap()
        assertSelected(netflix, true)
        capture("You services at accessibility text size", app)

        let paramount = app.buttons["you-provider-531"]
        show(paramount, in: app)
        paramount.tap()
        assertSelected(paramount, true)
        let region = app.buttons["you-region-row"]
        show(region, in: app)
        XCTAssertLessThan(region.frame.maxY, netflix.frame.minY, "Region sits above the services.")
        openSettings(in: app)
        let about = app.buttons["you-about"]
        show(about, in: app)
        capture("Settings at accessibility text size", app)
        about.tap()
        XCTAssertTrue(app.staticTexts["about-heading"].waitForExistence(timeout: 5))
    }

    func testAboutShowsTheCatalogCredit() {
        let app = openYou(launchGuest())
        openSettings(in: app)
        capture("Guest Settings", app)
        let about = app.buttons["you-about"]
        show(about, in: app)
        XCTAssertEqual(about.label, "About Bingeable")
        about.tap()

        let heading = app.staticTexts["about-heading"]
        XCTAssertTrue(heading.waitForExistence(timeout: 5))
        let logo = app.images["The Movie Database"]
        let credit = app.descendants(matching: .any).matching(identifier: "about-catalog-credit").firstMatch
        XCTAssertTrue(logo.isHittable)
        XCTAssertTrue(credit.exists)
        XCTAssertLessThan(heading.frame.maxY, logo.frame.minY)
        XCTAssertLessThan(logo.frame.maxY, credit.frame.minY)
        XCTAssertEqual(credit.label, "This product uses TMDB and the TMDB APIs but is not endorsed, certified, or otherwise approved by TMDB.")
        XCTAssertTrue(app.staticTexts["about-version"].exists)
        let justWatch = app.descendants(matching: .any).matching(identifier: "about-justwatch-credit").firstMatch
        XCTAssertTrue(justWatch.exists)
        XCTAssertLessThan(credit.frame.maxY, justWatch.frame.minY)
        capture("About Bingeable credits", app)
        back(app)
        XCTAssertTrue(about.wait(for: \.isHittable, toEqual: true, timeout: 5))
        closeSettings(in: app)
    }

    func testSettingsOpensAsAFullPageAndASwipeClosesItFromTheListOnly() {
        let app = openYou(launchGuest())
        openSettings(in: app)
        let panel = element("settings-panel", in: app)
        XCTAssertTrue(panel.exists)
        XCTAssertEqual(panel.frame.width, app.frame.width, accuracy: 1, "The page covers the whole width.")
        XCTAssertGreaterThan(panel.frame.height, app.frame.height * 0.8, "A full page, not a half-height sheet.")
        XCTAssertTrue(app.staticTexts["settings-title"].exists)
        XCTAssertFalse(app.tabBars.buttons["You"].isHittable, "The page covers the tab bar.")

        show(app.buttons["you-about"], in: app)
        app.buttons["you-about"].tap()
        XCTAssertTrue(app.staticTexts["about-heading"].waitForExistence(timeout: 5))
        swipeBack(app)
        XCTAssertTrue(app.staticTexts["about-heading"].exists, "A swipe on a page behind the list closes nothing.")
        back(app)

        XCTAssertTrue(app.buttons["settings-done"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        swipeBack(app)
        XCTAssertTrue(panel.waitForNonExistence(timeout: 5), "A swipe on the list closes the page.")
        XCTAssertTrue(app.buttons["you-settings"].wait(for: \.isHittable, toEqual: true, timeout: 5))
    }

    func testGuestSettingsOffersSignInAndNoAccountRows() {
        let app = openYou(launchGuest())
        openSettings(in: app)
        let signIn = app.buttons["settings-sign-in"]
        XCTAssertTrue(signIn.exists)
        XCTAssertEqual(signIn.label, "Sign in")
        XCTAssertGreaterThanOrEqual(signIn.frame.height, 44)
        XCTAssertFalse(element("settings-account-email", in: app).exists)
        XCTAssertFalse(app.buttons["settings-reset-password"].exists)
        XCTAssertFalse(app.buttons["settings-sign-out"].exists)
        XCTAssertFalse(app.buttons["settings-delete-account"].exists)

        // Sections run Account, Privacy, About.
        let stored = app.buttons["settings-stored-data"]
        let about = app.buttons["you-about"]
        XCTAssertLessThan(signIn.frame.maxY, stored.frame.minY)
        XCTAssertLessThan(stored.frame.maxY, about.frame.minY)
        for heading in ["Account", "Privacy", "About"] {
            XCTAssertTrue(app.staticTexts[heading].exists, heading)
        }
        closeSettings(in: app)
    }

    func testSettingsSignInClosesSettingsAndOpensSignIn() {
        let app = openYou(launchGuest())
        openSettings(in: app)
        app.buttons["settings-sign-in"].tap()
        let title = app.staticTexts["auth-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 8))
        XCTAssertEqual(title.label, "Sign in")
        XCTAssertFalse(app.buttons["settings-done"].exists, "Settings closed on the way.")
        back(app)
        XCTAssertTrue(app.buttons["auth-guest"].waitForExistence(timeout: 6))
    }

    func testStoredDataAcknowledgementsAndAboutOpenAndReturn() {
        let app = openYou(launchGuest())
        openSettings(in: app)

        let stored = app.buttons["settings-stored-data"]
        XCTAssertEqual(stored.label, "What Bingeable stores")
        show(stored, in: app)
        stored.tap()
        XCTAssertTrue(app.staticTexts["stored-data-heading"].waitForExistence(timeout: 5))
        for heading in ["With your account", "On this device", "If you delete your account", "When you look something up", "Tracking"] {
            XCTAssertTrue(app.staticTexts[heading].exists, heading)
        }
        for text in [
            "Suggestions based on the last show you saved",
            "As a guest, your library is kept on this device",
            "The IDs of shows you open or save are sent to Bingeable\u{2019}s servers",
            "Your searches, the shows you open or save, and your region are sent",
            "pass your search text and show IDs to TMDB, without your account ID or IP address"
        ] {
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.exists, text)
        }
        capture("What Bingeable stores", app)
        back(app)

        let acknowledgements = app.buttons["settings-acknowledgements"]
        XCTAssertTrue(acknowledgements.waitForExistence(timeout: 5))
        show(acknowledgements, in: app)
        acknowledgements.tap()
        let nuke = app.buttons["acknowledgement-Nuke"]
        XCTAssertTrue(nuke.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["acknowledgement-Firebase Apple SDK"].exists)
        capture("Acknowledgements", app)
        show(nuke, in: app)
        nuke.tap()
        let license = element("license-text", in: app)
        XCTAssertTrue(license.waitForExistence(timeout: 5))
        XCTAssertTrue(license.label.hasPrefix("The MIT License (MIT)"))
        back(app)
        XCTAssertTrue(nuke.waitForExistence(timeout: 5))
        back(app)

        let about = app.buttons["you-about"]
        XCTAssertTrue(about.waitForExistence(timeout: 5))
        show(about, in: app)
        about.tap()
        XCTAssertTrue(app.staticTexts["about-heading"].waitForExistence(timeout: 5))
        back(app)
        closeSettings(in: app)
    }

    #if DEBUG
    /// Without a policy, terms or support address, Debug builds list the rows as not set;
    /// Release builds leave them out. Empty launch values stand in for empty build settings,
    /// so this holds whatever the build settings say.
    func testLinksWithoutABuildSettingReadNotSet() {
        let app = openSettingsWithLinks(policy: "", terms: "", support: "")
        for (id, name) in [
            ("settings-privacy-policy", "Privacy policy"),
            ("settings-terms", "Terms of use"),
            ("settings-contact-support", "Contact support")
        ] {
            let row = element(id, in: app)
            XCTAssertTrue(row.exists, id)
            XCTAssertEqual(row.label, name)
            XCTAssertEqual(row.value as? String, "Not set", id)
            XCTAssertFalse(row.isEnabled, id)
        }
        closeSettings(in: app)
    }

    func testPolicyLinkOpensTheInAppBrowserAndOpensAgainAfterDone() {
        // A host that never resolves: the browser view opens without reaching a real site.
        let app = openSettingsWithLinks(policy: "https://policy.example.invalid/", terms: "", support: "")
        let row = app.buttons["settings-privacy-policy"]
        XCTAssertEqual(row.label, "Privacy policy")
        XCTAssertTrue(row.isEnabled)

        for visit in 1...2 {
            row.tap()
            // Settings has a Done of its own underneath; this is the browser's.
            let done = app.buttons.matching(
                NSPredicate(format: "label == %@ AND identifier != %@", "Done", "settings-done")
            ).firstMatch
            XCTAssertTrue(done.waitForExistence(timeout: 10), "The in-app browser opens, visit \(visit).")
            XCTAssertFalse(app.buttons["settings-done"].isHittable, "The browser covers Settings.")
            if visit == 1 { capture("Privacy policy in the in-app browser", app) }
            done.tap()
            XCTAssertTrue(app.buttons["settings-done"].wait(for: \.isHittable, toEqual: true, timeout: 8))
            XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 5))
        }
        closeSettings(in: app)
    }

    func testContactSupportWithoutAMailAppCopiesTheAddressAndSaysSo() {
        let app = openSettingsWithLinks(policy: "", terms: "", support: "help@example.com")
        let row = app.buttons["settings-contact-support"]
        XCTAssertEqual(row.label, "Contact support")
        XCTAssertTrue(row.isEnabled)
        XCTAssertFalse(element("settings-support-note", in: app).exists)
        row.tap()
        // The simulator has no mail app, so the row falls back to copying.
        let note = element("settings-support-note", in: app)
        XCTAssertTrue(note.waitForExistence(timeout: 8))
        XCTAssertEqual(note.label, "No mail app could open. The address help@example.com was copied.")
        capture("Contact support without a mail app", app)
        closeSettings(in: app)
    }

    func testGuestCanInspectDeveloperToolsWithoutChangingFixtureSettings() {
        let app = openYou(launchGuest())
        openSettings(in: app)
        show(app.buttons["developer-tools"], in: app)
        app.buttons["developer-tools"].tap()
        XCTAssertTrue(element("developer-environment", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(element("developer-current-source", in: app).exists)
        capture("Developer tools with fixture data", app)
        for id in ["developer-source", "developer-logging", "developer-reset"] {
            let control = element(id, in: app)
            XCTAssertTrue(control.exists, id)
            XCTAssertFalse(control.isEnabled, id)
        }
        XCTAssertFalse(element("developer-relaunch", in: app).exists)
        back(app)
        closeSettings(in: app)
    }
    #endif

    func testGuestSignInOpensSignIn() {
        let app = openYou(launchGuest())
        let signIn = app.buttons["you-sign-in"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 5))
        signIn.tap()
        let title = app.staticTexts["auth-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 6))
        XCTAssertEqual(title.label, "Sign in")
        back(app)
        XCTAssertTrue(app.buttons["auth-guest"].waitForExistence(timeout: 6))
    }

    func testGuestHasRegionAboveServicesAndNoAccountBlockOrSignOut() {
        let app = openYou(launchGuest())
        let region = app.buttons["you-region-row"]
        let services = app.staticTexts["Your services"]
        XCTAssertTrue(region.waitForExistence(timeout: 5))
        XCTAssertLessThan(identity(in: app).frame.maxY, region.frame.minY, "Region sits under the name.")
        XCTAssertLessThan(region.frame.maxY, services.frame.minY, "Region sits above Your services.")
        XCTAssertFalse(app.buttons["you-sign-out"].exists, "Guests have nothing to sign out of.")
        XCTAssertFalse(app.staticTexts["you-account-status"].exists)
        XCTAssertFalse(app.buttons["you-create-account"].exists)
        capture("You tab as a guest, Region first", app)
    }

    func testGuestYouTabShowsNoBioOrGenres() {
        let app = openYou(launchGuest())
        XCTAssertTrue(identity(in: app).exists)
        XCTAssertFalse(element("you-bio", in: app).exists, "Bios need an account.")
        XCTAssertFalse(app.staticTexts["Your genres"].exists, "Favorite genres need an account.")
        XCTAssertFalse(app.buttons["you-genre-18"].exists)
    }

    // MARK: Signed in

    func testEditBadgeOpensThePanelAndCancelClosesIt() {
        let app = openYouSignedIn()
        let avatar = app.buttons["you-edit-avatar"]
        XCTAssertTrue(avatar.waitForExistence(timeout: 5))
        XCTAssertEqual(avatar.label, "Edit profile")
        // The badge is the only way in: no pill under the name, no add-photo badge.
        XCTAssertFalse(app.buttons["you-edit-profile"].exists)
        XCTAssertFalse(app.buttons["you-add-photo"].exists)
        capture("You tab signed in", app)

        avatar.tap()
        let panel = editPanel(in: app)
        XCTAssertTrue(panel.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["edit-profile-title"].exists)
        XCTAssertEqual(panel.frame.width, app.frame.width, accuracy: 1, "The page covers the whole width.")
        let save = app.buttons["edit-profile-save"]
        XCTAssertTrue(save.exists)
        XCTAssertFalse(save.isEnabled, "Nothing to save yet.")
        capture("Edit profile page", app)

        app.buttons["edit-profile-cancel"].tap()
        XCTAssertTrue(panel.waitForNonExistence(timeout: 5))
        XCTAssertTrue(identity(in: app).exists)
    }

    func testPanelShowsTheUsernameAndHasNoSignOut() {
        let app = openYouSignedIn()
        app.buttons["you-edit-avatar"].tap()
        XCTAssertTrue(app.staticTexts["edit-profile-title"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["edit-profile-username"].label, "Username, @sam_99")
        XCTAssertFalse(app.textFields["edit-profile-username"].exists)
        XCTAssertFalse(app.buttons["edit-profile-sign-out"].exists, "Sign out lives on the You tab.")
        capture("Edit profile username", app)
    }

    func testSignedInHeaderSignOutAsksFirst() {
        let app = openYouSignedIn()
        let signOut = app.buttons["you-sign-out"]
        XCTAssertTrue(signOut.waitForExistence(timeout: 5))
        XCTAssertEqual(signOut.label, "Sign out")
        XCTAssertLessThan(signOut.frame.maxY, identity(in: app).frame.minY, "It sits in the header bar.")
        XCTAssertGreaterThan(signOut.frame.midX, app.frame.midX, "At the right end.")
        XCTAssertFalse(app.staticTexts["you-account-status"].exists)
        let settings = app.buttons["you-settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        XCTAssertEqual(settings.frame.midY, signOut.frame.midY, accuracy: 2)
        XCTAssertFalse(settings.frame.intersects(signOut.frame))
        openSettings(in: app)
        closeSettings(in: app)
        signOut.tap()
        XCTAssertTrue(app.buttons["you-confirm-sign-out"].waitForExistence(timeout: 5), "Asks first")
        capture("You tab header sign out", app)
    }

    func testSignedInSettingsShowsEmailResetAndSignOutAndAsksBeforeSigningOut() {
        let app = openYouSignedIn()
        openSettings(in: app)
        let email = element("settings-account-email", in: app)
        XCTAssertTrue(email.exists)
        XCTAssertTrue(email.label.hasPrefix("Signed in as "))
        XCTAssertTrue(email.label.contains("@"))
        let reset = app.buttons["settings-reset-password"]
        let signOut = app.buttons["settings-sign-out"]
        XCTAssertTrue(reset.exists)
        XCTAssertTrue(signOut.exists)
        XCTAssertLessThan(email.frame.maxY, reset.frame.minY)
        XCTAssertLessThan(reset.frame.maxY, signOut.frame.minY)
        XCTAssertFalse(app.buttons["settings-sign-in"].exists)
        XCTAssertLessThan(signOut.frame.minY, app.buttons["settings-delete-account"].frame.minY)
        XCTAssertFalse(app.textFields.firstMatch.exists, "Reset password asks for no email.")
        capture("Settings signed in", app)

        signOut.tap()
        let confirm = app.buttons["settings-confirm-sign-out"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "Asks first")
        XCTAssertTrue(app.staticTexts["Sign out of Bingeable?"].exists)
    }

    func testSwipingBackClosesThePageAndAsksFirstWithAnEdit() {
        let app = openYouSignedIn()
        let avatar = app.buttons["you-edit-avatar"]
        avatar.tap()
        let panel = editPanel(in: app)
        XCTAssertTrue(panel.waitForExistence(timeout: 5))
        swipeBack(app)
        XCTAssertTrue(panel.waitForNonExistence(timeout: 5), "With no edits, a swipe closes the page.")

        avatar.tap()
        let name = app.textFields["edit-profile-name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText("x")
        XCTAssertTrue(app.buttons["edit-profile-save"].isEnabled)
        // Leave the field first, with a tap beside the picture: the swipe doesn't start while typing.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.25)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        swipeBack(app)
        let discard = app.buttons["edit-profile-discard"].firstMatch
        XCTAssertTrue(discard.waitForExistence(timeout: 5))
        discard.tap()
        XCTAssertTrue(panel.waitForNonExistence(timeout: 5))
    }

    func testEditPageShowsPhotoAndUsernameThenNameBioAndGenres() {
        let app = openYouSignedIn()
        app.buttons["you-edit-avatar"].tap()
        let photo = app.buttons["edit-profile-choose-photo"]
        XCTAssertTrue(photo.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["edit-profile-avatar"].exists, "VoiceOver stops once, on Add photo.")
        let username = element("edit-profile-username", in: app)
        let name = app.textFields["edit-profile-name"]
        let bio = app.textViews["edit-profile-bio"].exists ? app.textViews["edit-profile-bio"] : app.textFields["edit-profile-bio"]
        XCTAssertTrue(bio.exists)
        XCTAssertEqual(photo.frame.midX, app.frame.midX, accuracy: 2, "The photo actions are centred.")
        XCTAssertLessThan(username.frame.maxY, photo.frame.maxY)
        XCTAssertLessThan(photo.frame.maxY, name.frame.minY)
        XCTAssertLessThan(name.frame.maxY, bio.frame.minY)
        capture("Edit profile top", app)

        XCTAssertFalse(app.buttons["edit-profile-genre-10759"].exists, "Genres are picked on the You tab.")
        app.buttons["edit-profile-cancel"].tap()
        XCTAssertTrue(editPanel(in: app).waitForNonExistence(timeout: 5))
    }

    func testBioCounterAppearsOnceTypingStartsAndAnOverlongBioCantBeSaved() {
        let app = openYouSignedIn()
        app.buttons["you-edit-avatar"].tap()
        XCTAssertTrue(app.buttons["edit-profile-choose-photo"].waitForExistence(timeout: 5))
        let bio = element("edit-profile-bio", in: app)
        show(bio, in: app)
        bio.tap()
        XCTAssertFalse(element("edit-profile-bio-count", in: app).exists)
        bio.typeText(String(repeating: "a", count: 120))
        let counter = element("edit-profile-bio-count", in: app)
        XCTAssertTrue(counter.waitForExistence(timeout: 3))
        XCTAssertEqual(counter.label, "120 of 150 characters")
        bringBackKeyboard(app)
        // The box ends 13 points lower, and the bar over the keys is about 43 high.
        expect(bio, endsAtLeast: 60, above: app.keyboards.firstMatch)
        capture("Edit profile, typing a bio", app, wholeScreen: true)

        bio.typeText(String(repeating: "b", count: 31))
        XCTAssertEqual(counter.label, "151 of 150 characters")
        let error = element("edit-profile-bio-error", in: app)
        XCTAssertTrue(error.exists)
        XCTAssertFalse(app.buttons["edit-profile-save"].isEnabled)
        bringBackKeyboard(app)
        expect(error, endsAtLeast: 48, above: app.keyboards.firstMatch)
        capture("Edit profile with a bio over the limit", app, wholeScreen: true)
        app.staticTexts["edit-profile-title"].tap()
        discardEdits(in: app)
    }

    func testGenresSitUnderServicesStopAtFiveAndPickedOnesComeFirst() {
        let app = openYouSignedIn()
        let ids = [10759, 16, 35, 80, 99, 18, 10751, 9648, 10764, 10765, 10768, 37]
        // Start from no picks, and put the account's own picks back at the end.
        // Picked chips are listed first, in pick order, so their positions give that order.
        // Read in one pass without scrolling, so every frame comes from the same scroll position.
        show(app.buttons["you-genre-\(ids[0])"], in: app)
        var picked: [(id: Int, y: CGFloat, x: CGFloat)] = []
        for id in ids {
            let chip = app.buttons["you-genre-\(id)"]
            if chip.isSelected { picked.append((id, chip.frame.minY, chip.frame.minX)) }
        }
        let original = picked.sorted { abs($0.y - $1.y) < 2 ? $0.x < $1.x : $0.y < $1.y }.map(\.id)
        for id in original {
            let chip = app.buttons["you-genre-\(id)"]
            show(chip, in: app)
            chip.tap()
        }
        let paramount = app.buttons["you-provider-531"]
        let first = app.buttons["you-genre-10759"]
        show(first, in: app)
        XCTAssertLessThan(paramount.frame.maxY, first.frame.minY, "Genres sit under the services.")

        for id in [37, 18, 80, 35, 9648] {
            let chip = app.buttons["you-genre-\(id)"]
            show(chip, in: app)
            chip.tap()
            assertSelected(chip, true)
        }
        let count = element("you-genre-count", in: app)
        XCTAssertEqual(count.label, "5 of 5 picked")
        let sixth = app.buttons["you-genre-16"]
        show(sixth, in: app)
        sixth.tap()
        assertSelected(sixth, false)
        XCTAssertTrue(element("you-genre-limit", in: app).waitForExistence(timeout: 3))
        XCTAssertEqual(count.label, "5 of 5 picked")
        capture("You tab with five genres picked", app)

        // Leaving and coming back puts the picks first, in the order they were picked.
        app.tabBars.buttons["Library"].tap()
        openYou(app)
        let order = [37, 18, 80, 35, 9648, 10759].map { app.buttons["you-genre-\($0)"] }
        show(order[0], in: app)
        for (earlier, later) in zip(order, order.dropFirst()) {
            XCTAssertTrue(
                earlier.frame.minY < later.frame.minY
                    || (abs(earlier.frame.minY - later.frame.minY) < 2 && earlier.frame.minX < later.frame.minX),
                "\(earlier.identifier) comes before \(later.identifier)"
            )
        }
        capture("You tab genres, picked first", app)

        for id in [37, 18, 80, 35, 9648] + original {
            let chip = app.buttons["you-genre-\(id)"]
            show(chip, in: app)
            chip.tap()
        }
    }

    // MARK: Helpers

    private func openSettings(in app: XCUIApplication) {
        let settings = app.buttons["you-settings"]
        XCTAssertTrue(settings.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(settings.label, "Settings")
        XCTAssertFalse(app.buttons["you-about"].exists)
        XCTAssertFalse(app.buttons["developer-tools"].exists)
        settings.tap()
        XCTAssertTrue(app.buttons["settings-done"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["you-about"].waitForExistence(timeout: 5))
        #if DEBUG
        XCTAssertTrue(app.buttons["developer-tools"].waitForExistence(timeout: 5))
        #else
        XCTAssertFalse(app.buttons["developer-tools"].exists)
        #endif
    }

    #if DEBUG
    /// Settings for a guest, with the three link values replaced for this launch. An empty
    /// value means not set.
    private func openSettingsWithLinks(policy: String, terms: String, support: String) -> XCUIApplication {
        let app = launchGuest()
        app.terminate()
        app.launchEnvironment["PRIVACY_POLICY_URL"] = policy
        app.launchEnvironment["TERMS_OF_USE_URL"] = terms
        app.launchEnvironment["SUPPORT_EMAIL"] = support
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["You"].waitForExistence(timeout: 8))
        openYou(app)
        openSettings(in: app)
        return app
    }
    #endif

    private func closeSettings(in app: XCUIApplication) {
        let done = app.buttons["settings-done"]
        XCTAssertTrue(done.wait(for: \.isHittable, toEqual: true, timeout: 5))
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["you-settings"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(app.tabBars.buttons["You"].isSelected)
    }

    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    /// Cancel throws the draft away without asking; the page closes.
    private func discardEdits(in app: XCUIApplication) {
        app.buttons["edit-profile-cancel"].tap()
        XCTAssertTrue(editPanel(in: app).waitForNonExistence(timeout: 5))
    }

    private func editPanel(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "edit-profile-panel").firstMatch
    }

    /// Drags across the middle of the page toward the leading edge.
    private func swipeBack(_ app: XCUIApplication) {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.62))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.62))
        start.press(forDuration: 0.05, thenDragTo: end)
    }

    /// The You tab for a pretend account with the username `sam_99` and a display name.
    private func openYouSignedIn() -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["UI_TEST_USE_FIXTURE_REPOSITORY"] = "1"
        app.launchEnvironment["UI_TEST_ACCOUNT_DELETION"] = "profile"
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["You"].waitForExistence(timeout: 8))
        openYou(app)
        XCTAssertFalse(app.buttons["you-sign-in"].exists)
        return app
    }

    @discardableResult
    private func openYou(_ app: XCUIApplication) -> XCUIApplication {
        app.tabBars.buttons["You"].tap()
        XCTAssertTrue(identity(in: app).waitForExistence(timeout: 6))
        return app
    }

    private func identity(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "you-identity").firstMatch
    }

    private func assertSelected(_ element: XCUIElement, _ selected: Bool, file: StaticString = #filePath, line: UInt = #line) {
        let state = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND selected == %@", NSNumber(value: selected)),
            object: element
        )
        XCTAssertEqual(XCTWaiter.wait(for: [state], timeout: 6), .completed, file: file, line: line)
    }
}

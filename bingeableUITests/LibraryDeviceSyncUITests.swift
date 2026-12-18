import XCTest

// With local Auth and Firestore emulators running, set A and B to two fresh,
// isolated simulator UDIDs. Use a fresh @example.test address for each pair.
// From the project root, run the Debug writer and then the reader:
//   export TEST_RUNNER_LIBRARY_SYNC_EMAIL="library-$(uuidgen)@example.test"
//   export TEST_RUNNER_LIBRARY_SYNC_AUTH_PORT=9099 TEST_RUNNER_LIBRARY_SYNC_FIRESTORE_PORT=8080
//   suite=bingeableUITests/LibraryDeviceSyncUITests
//   xcodebuild -scheme bingeable -configuration Debug -destination "id=$A" -parallel-testing-enabled NO -only-testing:"$suite/testWriterSavesGuestLocallyAndAccountToLibrary" test
//   xcodebuild -scheme bingeable -configuration Debug -destination "id=$B" -parallel-testing-enabled NO -only-testing:"$suite/testReaderSeesOnlyTheAccountSave" test
// To verify delivery to an already-open Library instead, use scripts/test-live-library.py.
final class LibraryDeviceSyncUITests: WatchGuideUITestCase {
    func testWriterSavesGuestLocallyAndAccountToLibrary() async throws {
        let (app, email) = try launchForSync()
        enterGuest(in: app)
        openEmptyLibrary(in: app)
        save("Breaking Bad", id: 1396, in: app)
        app.terminate()
        app.launch()
        openLibrary(in: app)
        assertValue(app.buttons["library-overflow-1396"], "Waiting")
        capture("Writer guest after relaunch", app)

        leaveGuest(in: app)
        authenticate(email: email, registering: true, in: app)
        openEmptyLibrary(in: app)
        let peer = try peerCoordinator()
        if let peer {
            try await peer.signal("registered")
            try await peer.wait(for: "reader-ready")
        }
        save("Arcane", id: 94605, in: app)
        openLibrary(in: app)
        assertValue(app.buttons["library-overflow-94605"], "Waiting")
        XCTAssertFalse(app.buttons["library-row-1396"].exists)
        capture("Writer signed-in library", app)
        if let peer {
            try await peer.signal("writer-saved")
            try await peer.wait(for: "reader-saw-save")
            let menu = app.buttons["library-overflow-94605"]
            menu.tap()
            app.buttons["Move to Watching"].tap()
            assertValue(menu, "Watching")
            try await peer.wait(for: "reader-saw-move")
            XCTAssertTrue(app.buttons["library-undo"].exists, "Undo should survive the synchronized shelf move.")
            capture("Writer Undo after synchronized move", app)
            menu.tap()
            app.buttons["Remove from Library"].tap()
            XCTAssertTrue(app.buttons["library-row-94605"].waitForNonExistence(timeout: 8))
        }
    }

    func testReaderSeesOnlyTheAccountSave() async throws {
        let (app, email) = try launchForSync()
        enterGuest(in: app)
        openEmptyLibrary(in: app)
        capture("Reader guest library", app)

        leaveGuest(in: app)
        let peer = try peerCoordinator()
        try await peer?.wait(for: "registered")
        authenticate(email: email, registering: false, in: app)
        if let peer {
            openEmptyLibrary(in: app)
            capture("Reader waiting on signed-in Library", app)
            try await peer.signal("reader-ready")
            try await peer.wait(for: "writer-saved")
        } else {
            openLibrary(in: app)
        }
        let arcane = app.buttons["library-row-94605"]
        XCTAssertTrue(arcane.waitForExistence(timeout: 20), "The second device must fetch Arcane saved by the first.")
        assertValue(app.buttons["library-overflow-94605"], "Waiting")
        XCTAssertFalse(app.buttons["library-row-1396"].exists)
        capture("Reader signed-in library", app)
        if let peer {
            try await peer.signal("reader-saw-save")
            let menu = app.buttons["library-overflow-94605"]
            let moved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Watching"), object: menu)
            await fulfillment(of: [moved], timeout: 20)
            capture("Reader after move to Watching", app)
            try await peer.signal("reader-saw-move")
            XCTAssertTrue(arcane.waitForNonExistence(timeout: 20))
            XCTAssertTrue(app.staticTexts["Your library is empty"].exists)
            capture("Reader after removal", app)
        }
    }

    private func peerCoordinator() throws -> PeerCoordinator? {
        guard let raw = ProcessInfo.processInfo.environment["LIBRARY_SYNC_PEER_PORT"] else { return nil }
        let port = try XCTUnwrap(UInt16(raw))
        XCTAssertGreaterThan(port, 0)
        return PeerCoordinator(port: port)
    }

    private struct PeerCoordinator {
        let port: UInt16

        func signal(_ step: String) async throws { try await request(step, method: "POST") }

        func wait(for step: String) async throws { try await request(step, method: "GET") }

        private func request(_ step: String, method: String) async throws {
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/\(step)"))
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 240)
            request.httpMethod = method
            let (_, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 204, "\(method) \(step)")
        }
    }

    private func launchForSync() throws -> (XCUIApplication, String) {
#if DEBUG && targetEnvironment(simulator)
        let environment = ProcessInfo.processInfo.environment
        guard let email = environment["LIBRARY_SYNC_EMAIL"], !email.isEmpty else {
            throw XCTSkip("Requires a fresh account email, two isolated simulators and local Firebase emulators.")
        }
        XCTAssertTrue(email.hasSuffix("@example.test"), "Use an isolated @example.test email.")
        func port(_ key: String) throws -> String {
            let raw = try XCTUnwrap(environment[key], "Missing \(key).")
            let value = try XCTUnwrap(UInt16(raw), "Invalid \(key).")
            XCTAssertGreaterThan(value, 0)
            return String(value)
        }
        // An explicit loopback endpoint keeps these opt-in tests local. Use the
        // normal repository and its bundled catalog so real Firestore sync runs.
        let app = XCUIApplication()
        app.launchEnvironment = [
            "FIREBASE_CONFIG_NAME": "GoogleService-Info-Dev",
            "FIREBASE_AUTH_USE_EMULATOR": "1",
            "FIREBASE_AUTH_EMULATOR_HOST": "127.0.0.1",
            "FIREBASE_AUTH_EMULATOR_PORT": try port("LIBRARY_SYNC_AUTH_PORT"),
            "FIRESTORE_USE_EMULATOR": "1",
            "FIRESTORE_EMULATOR_HOST": "127.0.0.1",
            "FIRESTORE_EMULATOR_PORT": try port("LIBRARY_SYNC_FIRESTORE_PORT"),
            "DISCOVER_HERO_AUTOPLAY": "0"
        ]
        app.launch()
        return (app, email)
#else
        throw XCTSkip("Local Firebase emulator checks require a Debug simulator build.")
#endif
    }

    private func enterGuest(in app: XCUIApplication) {
        let guest = app.buttons["Continue as Guest"]
        XCTAssertTrue(guest.waitForExistence(timeout: 8), "Start this check with fresh app and keychain data.")
        guest.tap()
        XCTAssertTrue(app.tabBars.buttons["Discover"].waitForExistence(timeout: 8))
    }

    private func leaveGuest(in app: XCUIApplication) {
        app.tabBars.buttons["You"].tap()
        let signIn = app.buttons["you-sign-in"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 8))
        XCTAssertEqual(signIn.label, "Sign in")
        signIn.tap()
        XCTAssertTrue(app.buttons["Continue as Guest"].waitForExistence(timeout: 8))
    }

    private func authenticate(email: String, registering: Bool, in app: XCUIApplication) {
        let action = registering ? "Create Account" : "Sign In"
        app.buttons[action].tap()
        let address = app.textFields["Email"]
        XCTAssertTrue(address.waitForExistence(timeout: 6))
        address.tap()
        address.typeText(email)
        let password = app.secureTextFields["Password"]
        password.tap()
        password.typeText("LocalTest123!")
        app.buttons[action].tap()
        XCTAssertTrue(app.tabBars.buttons["Discover"].waitForExistence(timeout: 12))
        app.terminate()
        app.launch()
    }

    private func openLibrary(in app: XCUIApplication) {
        let tab = app.tabBars.buttons["Library"]
        XCTAssertTrue(tab.wait(for: \.isHittable, toEqual: true, timeout: 12))
        tab.tap()
    }

    private func openEmptyLibrary(in app: XCUIApplication) {
        openLibrary(in: app)
        XCTAssertTrue(app.staticTexts["Your library is empty"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["library-row-1396"].exists)
        XCTAssertFalse(app.buttons["library-row-94605"].exists)
    }

    private func save(_ name: String, id: Int, in app: XCUIApplication) {
        app.tabBars.buttons["Search"].tap()
        let search = app.textFields["search-query"]
        search.tap()
        search.typeText(name + "\n")
        let bookmark = app.buttons["search-bookmark-\(id)"]
        XCTAssertTrue(bookmark.waitForExistence(timeout: 8))
        bookmark.tap()
        assertValue(bookmark, "Waiting")
    }
}

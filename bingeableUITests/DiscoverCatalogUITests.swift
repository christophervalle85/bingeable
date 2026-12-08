import XCTest

// Opt in with TEST_RUNNER_DISCOVER_CATALOG_UI_PORT=<local Firestore emulator port>.
// The test saves and restores this emulator's public Discover document.
final class DiscoverCatalogUITests: WatchGuideUITestCase {
    func testCatalogBookmarksCorrectionExpiryAndEmptyPage() async throws {
        let port = try emulatorPort()
        let document = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/projects/bingeable-b8e5e/databases/(default)/documents/catalogPages/discover-v1"))
        let original = try await request(document, method: "GET", allowMissing: true)
        let originalFields = try original.map { try XCTUnwrap($0["fields"] as? [String: Any]) }
        addTeardownBlock { @MainActor in
            if let originalFields {
                _ = try await self.request(document, method: "PATCH", fields: originalFields)
            } else {
                _ = try await self.request(document, method: "DELETE")
            }
        }

        let start = Date.now
        let ended = card(1396, "Breaking Bad", lifecycle: "ended", seasons: 5, declared: 5, time: start)
        let ongoing = card(95396, "Severance", lifecycle: "ongoing", seasons: 2, declared: 3, time: start)
        try await publish([ended, ongoing], at: start, to: document)
        // localhost and 127.0.0.1 share the emulator, but have isolated on-device cache keys.
        let app = launchCatalog(port: port, host: "localhost")
        let full = app.buttons["discover-card-1396"].firstMatch
        if !full.waitForExistence(timeout: 4) { refresh(app) }
        XCTAssertTrue(full.waitForExistence(timeout: 12))
        XCTAssertTrue(full.label.contains("Full series"))
        XCTAssertFalse(full.label.contains("Ended"), "A full series already means ended")
        let severance = app.buttons["discover-card-95396"].firstMatch
        XCTAssertTrue(severance.label.contains("2 full seasons, Ongoing"), severance.label)
        capture("Catalog guest with whole and running series", app)

        let save = app.buttons["discover-save-1396"].firstMatch
        save.tap()
        assertValue(save, "Waiting")
        save.tap()
        app.buttons["Move to Watching"].tap()
        assertValue(save, "Watching")
        app.buttons["Undo"].tap()
        assertValue(save, "Waiting")
        app.tabBars.buttons["Library"].tap()
        assertValue(app.buttons["library-overflow-1396"], "Waiting")
        app.tabBars.buttons["Discover"].tap()

        let correctionTime = Date.now
        let corrected = card(95396, "Severance", lifecycle: "ongoing", seasons: 1, declared: 3, time: correctionTime,
                             expires: correctionTime.addingTimeInterval(12))
        try await publish([ended, corrected], at: correctionTime, to: document)
        refresh(app)
        let oneSeason = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@",
                                                          "discover-card-95396", "1 full season")).firstMatch
        XCTAssertTrue(oneSeason.waitForExistence(timeout: 7))
        XCTAssertTrue(oneSeason.waitForNonExistence(timeout: 18), "An open Discover should automatically retire the expired claim")
        XCTAssertTrue(full.label.contains("Full series"))
        capture("Catalog after the running verdict expires", app)
        _ = try await request(document, method: "PATCH", fields: ["schemaVersion": ["integerValue": "2"]])
        refresh(app)
        let retry = app.buttons["Retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Showing the saved Discover catalog."].exists)
        XCTAssertTrue(full.label.contains("Full series"))
        try await publish([], at: .now, to: document)
        retry.tap()
        XCTAssertTrue(app.staticTexts["discover-catalog-empty"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["discover-card-1396"].exists)
    }

    // The captured live pilot is an optional local replay. Its metadata comes from
    // the recording; its external artwork is removed by the fixture seed.
    func testRecordedPublicCatalogOnReviewSimulator() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DISCOVER_CATALOG_CAPTURE"] == "1",
                          "Requires the recorded three-card public page seeded in the isolated emulator.")
        let app = try launchCatalog(port: emulatorPort(), host: "127.0.0.1")
        let outerBanks = app.buttons["discover-card-100757"].firstMatch
        if !outerBanks.waitForExistence(timeout: 5) { refresh(app) }
        XCTAssertTrue(outerBanks.waitForExistence(timeout: 10))
        XCTAssertTrue(outerBanks.label.contains("Outer Banks"))
        XCTAssertTrue(outerBanks.label.contains("Full series"))
        // The running title ages out of featured placement after its recorded deadline.
        let recordedExpiry = try Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse("2026-12-05T04:04:23.634Z")
        if Date.now < recordedExpiry {
            let panchayat = app.buttons["discover-card-101352"].firstMatch
            XCTAssertTrue(panchayat.label.contains("Panchayat"))
            XCTAssertTrue(panchayat.label.contains("5 full seasons"))
        }
        capture("Recorded Firestore Discover page", app)
    }

    private func emulatorPort() throws -> UInt16 {
        let value = ProcessInfo.processInfo.environment["DISCOVER_CATALOG_UI_PORT"]
        try XCTSkipIf(value == nil, "Requires an isolated loopback Firestore emulator.")
        return try XCTUnwrap(value.flatMap(UInt16.init))
    }

    private func launchCatalog(port: UInt16, host: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment = [
            "DISCOVER_USE_FIRESTORE": "1", "FIRESTORE_USE_EMULATOR": "1", "FIRESTORE_EMULATOR_HOST": host,
            "FIRESTORE_EMULATOR_PORT": String(port), "FIREBASE_AUTH_USE_EMULATOR": "1",
            "FIREBASE_AUTH_EMULATOR_HOST": "127.0.0.1", "FIREBASE_AUTH_EMULATOR_PORT": "45490",
            "UI_TEST_RESET_LIBRARY": "1", "UI_TEST_USE_FIXTURE_REPOSITORY": "1"
        ]
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        let guest = app.buttons["Continue as Guest"]
        if !app.tabBars.buttons["Discover"].exists, guest.waitForExistence(timeout: 5) { guest.tap() }
        XCTAssertTrue(app.tabBars.buttons["Discover"].waitForExistence(timeout: 8))
        app.tabBars.buttons["Discover"].tap()
        return app
    }

    private func refresh(_ app: XCUIApplication) {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.47, dy: 0.23))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.47, dy: 0.82))
        start.press(forDuration: 0.1, thenDragTo: end)
    }

    private func card(_ id: Int, _ name: String, lifecycle: String, seasons: Int, declared: Int,
                      time: Date, expires: Date? = nil) -> [String: Any] {
        let whole = lifecycle == "ended"
        let readiness: [String: Any] = [
            "ruleVersion": 1, "lifecycle": lifecycle, "verifiedSeasonCount": seasons,
            "fullSeasons": Array(1...seasons), "watchThroughSeason": seasons, "fullSeries": whole,
            "fullSeasonCount": whole ? seasons as Any : NSNull(), "sourceObservedAt": time.ISO8601Format(),
            "verifiedAt": time.ISO8601Format(),
            "expiresAt": whole ? NSNull() as Any : (expires ?? time.addingTimeInterval(3_600)).ISO8601Format() as Any
        ]
        return ["showID": id, "name": name, "overview": "", "voteAverage": 9.0, "voteCount": 1_000,
                "posterPath": id == 1396 ? "sample:breaking-bad" : "sample:severance",
                "genres": [["id": 18, "name": "Drama"]], "seasonCount": declared, "readiness": readiness]
    }

    private func publish(_ cards: [[String: Any]], at date: Date, to document: URL) async throws {
        let fields: [String: Any] = ["cards": cards,
                                     "publishedAt": date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)),
                                     "schemaVersion": 1]
        _ = try await request(document, method: "PATCH", fields: fields.mapValues(encodeValue))
    }

    private func encodeValue(_ value: Any) -> [String: Any] {
        switch value {
        case let object as [String: Any]: return ["mapValue": ["fields": object.mapValues(encodeValue)]]
        case let items as [Any]: return ["arrayValue": ["values": items.map(encodeValue)]]
        case let name as String: return ["stringValue": name]
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return ["booleanValue": number.boolValue] }
            return ["doubleValue": number.doubleValue]
        default: return ["nullValue": NSNull()]
        }
    }

    private func request(_ document: URL, method: String, fields: [String: Any]? = nil, allowMissing: Bool = false) async throws -> [String: Any]? {
        var request = URLRequest(url: document, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.httpMethod = method
        request.setValue("Bearer owner", forHTTPHeaderField: "Authorization")
        if let fields {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["fields": fields])
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        if http.statusCode == 404 && allowMissing { return nil }
        guard http.statusCode == 200 else {
            throw NSError(domain: "Local Firestore fixture", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: String(decoding: data, as: UTF8.self)])
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

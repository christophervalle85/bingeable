import Network
import XCTest

// Whether an account's shows really come back when the library on the device can't be opened.
// The library file is damaged on disk, and the account is a real one on the local emulators.
//
// With local Auth and Firestore emulators running, from the project root:
//   export TEST_RUNNER_LIBRARY_SYNC_AUTH_PORT=9099 TEST_RUNNER_LIBRARY_SYNC_FIRESTORE_PORT=8080
//   xcodebuild -scheme bingeable -configuration Debug -destination "id=$SIMULATOR" \
//     -parallel-testing-enabled NO -only-testing:bingeableUITests/LibraryRecoveryUITests test
// It replaces the library and the sign-in on that simulator. Never use one with anything to keep.
final class LibraryRecoveryUITests: WatchGuideUITestCase {
    private static let shows = [94605: "Arcane", 1396: "Breaking Bad", 95396: "Severance"]
    private static let shelves = [94605: "Waiting", 1396: "Watching", 95396: "Finished"]

    func testShowsComeBackFromTheAccount() async throws {
        let device = try await prepare()
        let before = try await device.account.library()
        XCTAssertEqual(before.mapValues(\.shelf), Self.shelves.mapValues { $0.lowercased() })
        try device.damageLibrary()

        let app = launch(device)
        XCTAssertTrue(app.staticTexts["storage-title"].waitForExistence(timeout: 10))
        app.buttons["storage-continue"].tap()
        expectShows(Self.shelves, in: app)
        capture("Loaded from the account", app)

        // Not even rewritten.
        try await Task.sleep(for: .seconds(3))
        let after = try await device.account.library()
        XCTAssertEqual(after, before)

        app.terminate()
        let again = launch(device)
        XCTAssertFalse(again.staticTexts["storage-title"].waitForExistence(timeout: 2))
        expectShows(Self.shelves, in: again)
    }

    func testShowsComeBackOnceTheAccountCanBeReached() async throws {
        let device = try await prepare()
        let before = try await device.account.library()
        try device.damageLibrary()
        device.link.close()

        let app = launch(device)
        XCTAssertTrue(app.staticTexts["storage-title"].waitForExistence(timeout: 10))
        app.buttons["storage-continue"].tap()
        // Saved again, because it seems to be gone: the account's shelf must win.
        save(1396, in: app)
        openLibrary(app)
        let unavailable = app.descendants(matching: .any).matching(identifier: "library-account-unavailable").firstMatch
        XCTAssertTrue(unavailable.waitForExistence(timeout: 20))
        capture("The account can't be reached", app)
        let whileOffline = try await device.account.library()
        XCTAssertEqual(whileOffline, before)

        try device.link.open()
        expectShows(Self.shelves, in: app, timeout: 90)
        XCTAssertFalse(unavailable.exists)
        capture("The account was reached", app)
        try await Task.sleep(for: .seconds(3))
        let after = try await device.account.library()
        XCTAssertEqual(after, before)
    }

    /// What is lost, and what isn't: changes made offline are only in the file on the device.
    func testChangesThatWereNeverSentAreInTheFileOnly() async throws {
        let device = try await prepare()
        device.link.close()
        var app = launch(device)
        openLibrary(app)
        move(94605, to: "Finished", in: app)
        remove(1396, in: app)
        save(94997, in: app)
        openLibrary(app)
        app.terminate()
        let before = try await device.account.library()
        XCTAssertEqual(before.mapValues(\.shelf), Self.shelves.mapValues { $0.lowercased() })
        let restoreLibrary = try device.damageLibrary()
        try device.link.open()

        app = launch(device)
        XCTAssertTrue(app.staticTexts["storage-title"].waitForExistence(timeout: 10))
        app.buttons["storage-continue"].tap()
        expectShows(Self.shelves, in: app)
        XCTAssertFalse(app.buttons["library-row-94997"].exists, "The new show was only on this device.")
        capture("Loaded without the unsent changes", app)
        let after = try await device.account.library()
        XCTAssertEqual(after, before)
        app.terminate()

        // The file can be opened after all: the new show and the move are back, and are sent now.
        // The removal isn't: the account has shown that show again since.
        try restoreLibrary()
        app = launch(device)
        expectShows([94605: "Finished", 95396: "Finished", 94997: "Waiting", 1396: "Watching"], in: app)
        capture("Unsent changes are back", app)
        let expected = [94605: "finished", 95396: "finished", 94997: "waiting", 1396: "watching"]
        var sent = try await device.account.library().mapValues(\.shelf)
        for _ in 0..<20 where sent != expected {
            try await Task.sleep(for: .seconds(1))
            sent = try await device.account.library().mapValues(\.shelf)
        }
        XCTAssertEqual(sent, expected)
    }

    // MARK: - Steps

    /// A new account with three shows, one on each shelf, and the app closed.
    private func prepare() async throws -> DeviceUnderTest {
#if DEBUG && targetEnvironment(simulator)
        let environment = ProcessInfo.processInfo.environment
        guard let auth = environment["LIBRARY_SYNC_AUTH_PORT"].flatMap(UInt16.init),
              let firestore = environment["LIBRARY_SYNC_FIRESTORE_PORT"].flatMap(UInt16.init) else {
            throw XCTSkip("Requires local Firebase emulators and a simulator with nothing to keep.")
        }
        let device = try DeviceUnderTest(authPort: auth, firestorePort: firestore)
        try device.link.open()
        addTeardownBlock { device.link.close() }
        // A first launch after installing may still move the app's files.
        launch(device).terminate()
        try device.removeLibrary()

        let app = launch(device)
        let signIn = leaveAccount(app)
        // The sign-in outlives the app, so the next test would start in this account.
        addTeardownBlock { @MainActor [self] in
            XCUIApplication().terminate()
            try device.removeLibrary()
            leaveAccount(launch(device))
        }
        let email = try await device.account.create()
        signIn.tap()
        let address = app.textFields["auth-email"]
        XCTAssertTrue(address.waitForExistence(timeout: 6))
        address.tap()
        address.typeText(email)
        let password = app.secureTextFields["auth-password"]
        password.tap()
        password.typeText(EmulatorAccount.password)
        app.buttons["auth-submit"].tap()
        XCTAssertTrue(app.buttons["auth-submit"].waitForNonExistence(timeout: 15))
        app.terminate()
        app.launch()

        for id in Self.shows.keys.sorted() { save(id, in: app) }
        openLibrary(app)
        for (id, shelf) in Self.shelves.sorted(by: { $0.key < $1.key }) where shelf != "Waiting" { move(id, to: shelf, in: app) }
        let expected = Self.shelves.mapValues { $0.lowercased() }
        for _ in 0..<20 {
            if try await device.account.library().mapValues(\.shelf) == expected { break }
            try await Task.sleep(for: .seconds(1))
        }
        app.terminate()
        return device
#else
        throw XCTSkip("Local Firebase emulator checks require a Debug simulator build.")
#endif
    }

    /// Goes to the welcome screen, signing out whoever is there. Returns its sign-in button.
    @discardableResult
    private func leaveAccount(_ app: XCUIApplication) -> XCUIElement {
        let signIn = app.buttons["auth-sign-in"]
        if !signIn.waitForExistence(timeout: 8) {
            app.tabBars.buttons["You"].tap()
            let leave = app.buttons["you-sign-in"]
            if leave.waitForExistence(timeout: 4) {
                // A guest gets the sign-in form, which is one step further.
                leave.tap()
                XCTAssertTrue(app.textFields["auth-email"].waitForExistence(timeout: 6))
                back(app)
            } else {
                app.buttons["you-sign-out"].tap()
                let confirm = app.buttons["you-confirm-sign-out"].firstMatch
                XCTAssertTrue(confirm.waitForExistence(timeout: 5))
                confirm.tap()
            }
            XCTAssertTrue(signIn.waitForExistence(timeout: 8))
        }
        return signIn
    }

    private func launch(_ device: DeviceUnderTest) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment = [
            "FIREBASE_CONFIG_NAME": "GoogleService-Info-Dev",
            "FIREBASE_AUTH_USE_EMULATOR": "1",
            "FIREBASE_AUTH_EMULATOR_HOST": "127.0.0.1",
            "FIREBASE_AUTH_EMULATOR_PORT": String(device.account.authPort),
            "FIRESTORE_USE_EMULATOR": "1",
            "FIRESTORE_EMULATOR_HOST": "127.0.0.1",
            "FIRESTORE_EMULATOR_PORT": String(device.link.port),
            "DISCOVER_HERO_AUTOPLAY": "0"
        ]
        app.launch()
        return app
    }

    private func openLibrary(_ app: XCUIApplication, line: UInt = #line) {
        let tab = app.tabBars.buttons["Library"]
        XCTAssertTrue(tab.wait(for: \.isHittable, toEqual: true, timeout: 15), line: line)
        tab.tap()
    }

    private func save(_ id: Int, in app: XCUIApplication, line: UInt = #line) {
        let search = app.tabBars.buttons["Search"]
        XCTAssertTrue(search.wait(for: \.isHittable, toEqual: true, timeout: 15), line: line)
        search.tap()
        let field = app.textFields["search-query"]
        if app.buttons["Clear text"].exists { app.buttons["Clear text"].tap() }
        field.tap()
        field.typeText((Self.shows[id] ?? "House of the Dragon") + "\n")
        let bookmark = app.buttons["search-bookmark-\(id)"]
        XCTAssertTrue(bookmark.waitForExistence(timeout: 8), line: line)
        bookmark.tap()
        assertValue(bookmark, "Waiting", line: line)
    }

    private func move(_ id: Int, to shelf: String, in app: XCUIApplication, line: UInt = #line) {
        let menu = app.buttons["library-overflow-\(id)"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10), line: line)
        show(menu, in: app, line: line)
        menu.tap()
        app.buttons["Move to \(shelf)"].tap()
        if shelf == "Finished" {
            XCTAssertTrue(menu.waitForNonExistence(timeout: 6), line: line)
        } else {
            assertValue(menu, shelf, line: line)
        }
    }

    private func remove(_ id: Int, in app: XCUIApplication, line: UInt = #line) {
        let menu = app.buttons["library-overflow-\(id)"]
        show(menu, in: app, line: line)
        menu.tap()
        app.buttons["Remove from Library"].tap()
        XCTAssertTrue(menu.waitForNonExistence(timeout: 6), line: line)
    }

    private func expectShows(
        _ shelves: [Int: String], in app: XCUIApplication, timeout: TimeInterval = 20, line: UInt = #line
    ) {
        openLibrary(app, line: line)
        // Finished sits at the end, collapsed.
        let finished = app.descendants(matching: .any).matching(identifier: "library-finished-toggle").firstMatch
        XCTAssertTrue(finished.waitForExistence(timeout: timeout), line: line)
        show(finished, in: app, line: line)
        finished.tap()
        for (id, shelf) in shelves {
            let menu = app.buttons["library-overflow-\(id)"]
            XCTAssertTrue(menu.waitForExistence(timeout: 10), "\(id)", line: line)
            assertValue(menu, shelf, line: line)
        }
    }
}

/// The app's files on this simulator, its account, and the connection between the two.
private final class DeviceUnderTest {
    let account: EmulatorAccount
    let link: NetworkLink

    init(authPort: UInt16, firestorePort: UInt16) throws {
        let bundle = try Self.container(in: "Bundle/Application")
        let settings = try XCTUnwrap(NSDictionary(
            contentsOf: bundle.appendingPathComponent("bingeable.app/GoogleService-Info-Dev.plist")
        ))
        let project = try XCTUnwrap(settings["PROJECT_ID"] as? String)
        account = EmulatorAccount(authPort: authPort, firestorePort: firestorePort, project: project)
        link = NetworkLink(to: firestorePort)
    }

    func removeLibrary() throws {
        for file in try files(startingWith: ["default.store", "newer-shows.store", "Earlier libraries"]) {
            try FileManager.default.removeItem(at: file)
        }
    }

    /// Returns what puts the library back as it was.
    @discardableResult
    func damageLibrary() throws -> () throws -> Void {
        let library = try Self.support().appendingPathComponent("default.store")
        let original = try files(startingWith: ["default.store"]).map { ($0, try Data(contentsOf: $0)) }
        XCTAssertFalse(original.isEmpty)
        try Data(repeating: 0x41, count: 40_000).write(to: library)
        return { [self] in
            for file in try files(startingWith: ["default.store"]) { try FileManager.default.removeItem(at: file) }
            for (file, data) in original { try data.write(to: file) }
        }
    }

    private func files(startingWith names: [String]) throws -> [URL] {
        let support = try Self.support()
        guard FileManager.default.fileExists(atPath: support.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: support, includingPropertiesForKeys: nil)
            .filter { file in names.contains { file.lastPathComponent.hasPrefix($0) } }
    }

    private static func support() throws -> URL {
        try container(in: "Data/Application").appendingPathComponent("Library/Application Support")
    }

    /// Every app on a simulator has its files under the same folder.
    private static func container(in name: String) throws -> URL {
        let directory = URL(fileURLWithPath: NSHomeDirectory())
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(name)
        let folders = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return try XCTUnwrap(folders.first {
            let details = NSDictionary(contentsOf: $0.appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist"))
            return details?["MCMMetadataIdentifier"] as? String == "com.kovalle.bingeable"
        }, "Install the app first.")
    }
}

/// Reads an account on the emulators directly, not through the app.
private final class EmulatorAccount {
    static let password = "LocalTest123!"

    struct Entry: Equatable {
        let shelf: String
        /// Changes with every write.
        let writtenAt: String
    }

    let authPort: UInt16
    private let firestorePort: UInt16
    private let project: String
    private var uid = ""

    init(authPort: UInt16, firestorePort: UInt16, project: String) {
        self.authPort = authPort
        self.firestorePort = firestorePort
        self.project = project
    }

    /// A new account that has chosen its username, which needs a server function otherwise.
    func create() async throws -> String {
        let name = "recovery_\(UUID().uuidString.prefix(8).lowercased())"
        let email = "\(name)@example.test"
        let signUp = "http://127.0.0.1:\(authPort)/identitytoolkit.googleapis.com/v1/accounts:signUp?key=local"
        let answer = try await send("POST", signUp, body: ["email": email, "password": Self.password])
        uid = try XCTUnwrap(answer["localId"] as? String)
        _ = try await send("PATCH", document, body: ["fields": [
            "schemaVersion": ["integerValue": "1"], "username": ["stringValue": name],
            "displayName": ["stringValue": "Recovery"], "providerIDs": ["arrayValue": [String: String]()]
        ]])
        return email
    }

    func library() async throws -> [Int: Entry] {
        let documents = try await send("GET", document + "/library")["documents"] as? [[String: Any]] ?? []
        return try documents.reduce(into: [:]) { library, document in
            let id = try XCTUnwrap((document["name"] as? String)?.split(separator: "/").last.flatMap { Int($0) })
            let fields = try XCTUnwrap(document["fields"] as? [String: [String: Any]])
            library[id] = Entry(
                shelf: try XCTUnwrap(fields["shelf"]?["stringValue"] as? String),
                writtenAt: try XCTUnwrap(document["updateTime"] as? String)
            )
        }
    }

    private var document: String {
        "http://127.0.0.1:\(firestorePort)/v1/projects/\(project)/databases/(default)/documents/users/\(uid)"
    }

    private func send(_ method: String, _ url: String, body: [String: Any]? = nil) async throws -> [String: Any] {
        var request = URLRequest(url: try XCTUnwrap(URL(string: url)))
        request.httpMethod = method
        request.setValue("Bearer owner", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

/// Passes connections on to a local port while it is open, and refuses them while it is closed.
private final class NetworkLink {
    let port: UInt16
    private let target: UInt16
    private let queue = DispatchQueue(label: "network-link")
    private var listener: NWListener?
    private var connections: [NWConnection] = []

    init(to target: UInt16) {
        self.target = target
        port = .random(in: 20_000..<40_000)
    }

    func open() throws {
        let options = NWParameters.tcp
        options.allowLocalEndpointReuse = true
        options.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: try XCTUnwrap(NWEndpoint.Port(rawValue: port)))
        let listener = try NWListener(using: options)
        let isReady = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if $0 == .ready { isReady.signal() } }
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        listener.start(queue: queue)
        XCTAssertEqual(isReady.wait(timeout: .now() + 5), .success)
        self.listener = listener
    }

    func close() {
        listener?.cancel()
        listener = nil
        queue.sync {
            connections.forEach { $0.forceCancel() }
            connections = []
        }
    }

    private func accept(_ app: NWConnection) {
        guard let port = NWEndpoint.Port(rawValue: target) else { return }
        let emulator = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        connections += [app, emulator]
        for connection in [app, emulator] { connection.start(queue: queue) }
        pass(from: app, to: emulator)
        pass(from: emulator, to: app)
    }

    private func pass(from source: NWConnection, to destination: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isDone, error in
            if let data { destination.send(content: data, completion: .idempotent) }
            guard !isDone, error == nil else {
                source.cancel()
                destination.cancel()
                return
            }
            self?.pass(from: source, to: destination)
        }
    }
}

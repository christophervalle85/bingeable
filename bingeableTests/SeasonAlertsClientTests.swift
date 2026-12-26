import Foundation
import Network
import Security
import Testing
@testable import bingeable

/// The season alerts request, its answers, the device keys and what an alert may say.
struct SeasonAlertsClientTests {
    private let saved = Date(timeIntervalSince1970: 1_790_000_000.5)
    /// The rest of a guest's ID token: the claims, and a signature nobody here checks.
    private static let guestClaims = "."
        + Data(#"{"sub":"anonymous-1","firebase":{"sign_in_provider":"anonymous"}}"#.utf8).base64EncodedString()
        .replacingOccurrences(of: "=", with: "") + ".signature"

    // MARK: - Requests

    @Test("A set has exactly the agreed fields, and the tokens the catalog calls carry")
    func setRequest() async throws {
        let transport = Transport(body: #"{"status":"on"}"#)
        try await client(transport).set(SeasonAlertsRegistration(
            deviceKey: "new-key", replaces: "old-key", registration: "fcm", timeZone: "America/New_York",
            shows: [.init(id: 7, savedAt: saved), .init(id: 9, savedAt: saved.addingTimeInterval(1))]
        ), for: "guest") { true }
        let request = try #require(await transport.requests.first)
        #expect(request.url?.absoluteString == "https://alerts.example/seasonAlerts")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer id-0\(Self.guestClaims)")
        #expect(request.value(forHTTPHeaderField: "X-Firebase-AppCheck") == "check-0")
        let body = try JSONSerialization.jsonObject(with: #require(request.httpBody)) as? NSDictionary
        #expect(body == [
            "action": "set", "deviceKey": "new-key", "replaces": "old-key", "registration": "fcm", "registrationKind": "token",
            "timeZone": "America/New_York", "shows": [[9, 1_790_000_001_500], [7, 1_790_000_000_500]]
        ])
    }

    @Test("Without an earlier key, the field is left out")
    func setWithoutReplaces() async throws {
        let transport = Transport(body: #"{"status":"on"}"#)
        try await client(transport).set(registration([]), for: "guest", if: { true })
        let body = try #require(await transport.requests.first?.httpBody)
        let fields = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(fields.keys.sorted() == ["action", "deviceKey", "registration", "registrationKind", "shows", "timeZone"])
        #expect((fields["shows"] as? [Any])?.isEmpty == true)
    }

    @Test("A large library is cut to the 1,000 shows saved last, and fits the server's limit")
    func largeLibrary() async throws {
        let transport = Transport(body: #"{"status":"on"}"#)
        let shows = (0..<1_200).map { SeasonAlertsRegistration.SavedShow(id: 100_000_000 + $0, savedAt: saved.addingTimeInterval(Double($0))) }
        let registration = SeasonAlertsRegistration(
            deviceKey: SeasonAlertsKeys.Key(owner: .guest).value, replaces: SeasonAlertsKeys.Key(owner: .guest).value,
            registration: String(repeating: "r", count: 250), timeZone: "America/Argentina/ComodRivadavia", shows: shows
        )
        #expect(registration.shows.count == 1_000)
        #expect(registration.shows.first?.id == 100_001_199)
        #expect(registration.shows.last?.id == 100_000_200)
        try await client(transport).set(registration, for: "guest", if: { true })
        #expect(try #require(await transport.requests.first?.httpBody).count <= 32 * 1_024)
    }

    @Test("A show saved twice is sent once, with the earlier time")
    func duplicates() {
        let shows = registration([
            .init(id: 7, savedAt: saved.addingTimeInterval(9)), .init(id: 7, savedAt: saved), .init(id: 8, savedAt: saved)
        ]).shows
        #expect(shows == [.init(id: 8, savedAt: saved), .init(id: 7, savedAt: saved)])
    }

    @Test("A removal says only the key, and doesn't even ask for tokens")
    func removeRequest() async throws {
        let transport = Transport(body: #"{"status":"off"}"#)
        let tokens = ScriptedCredentialProvider(offline: true)
        try await client(transport, tokens: tokens).remove(deviceKey: "old-key")
        let request = try #require(await transport.requests.first)
        let body = try JSONSerialization.jsonObject(with: #require(request.httpBody)) as? NSDictionary
        #expect(body == ["action": "remove", "deviceKey": "old-key"])
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(await tokens.requests.isEmpty)
    }

    // MARK: - Answers

    @Test("Each answer has its own meaning", arguments: [
        (400, #"{"error":"invalid"}"#, SeasonAlertsError.invalid), (413, #"{"error":"invalid"}"#, .invalid),
        (403, #"{"error":"refused"}"#, .refused), (403, "<html>Forbidden</html>", .unavailable), (404, "", .unavailable),
        (409, #"{"error":"key_used"}"#, .keyUsed), (409, "Conflict", .unavailable), (429, #"{"error":"busy"}"#, .busy(retryAfter: 40)),
        (503, #"{"error":"unavailable"}"#, .unavailable), (500, "", .unavailable), (302, "", .unavailable),
        (200, "not json", .unavailable), (200, #"{"status":"off"}"#, .unavailable)
    ])
    func answers(status: Int, body: String, expected: SeasonAlertsError) async {
        let transport = Transport(status: status, body: body, headers: ["Retry-After": "40"])
        await #expect(throws: expected) { try await client(transport).set(registration([]), for: "guest", if: { true }) }
        #expect(await transport.requests.count == 1)
    }

    @Test("Without a sign-in, or once somebody else has signed in, the list isn't sent", arguments: [true, false])
    func nothingSent(hasToken: Bool) async {
        let transport = Transport(body: #"{"status":"on"}"#)
        await #expect(throws: hasToken ? SeasonAlertsError.outdated : .unauthenticated) {
            let tokens = ScriptedCredentialProvider(idTokens: hasToken, claims: Self.guestClaims)
            try await client(transport, tokens: tokens).set(registration([]), for: "guest") { !hasToken }
        }
        #expect(await transport.requests.isEmpty)
    }

    @Test("Whoever is signed in is checked again before the second try")
    func changedBetweenTries() async {
        let transport = Transport(status: 401)
        let checks = await Checks(answers: [true, false])
        await #expect(throws: SeasonAlertsError.outdated) {
            try await client(transport).set(registration([]), for: "guest") { checks.next() }
        }
        #expect(await transport.requests.count == 1)
    }

    @Test("A call that takes too long in all is given up, which leaves open whether the server did it")
    func tooLong() async {
        let slow = SeasonAlertsClient(
            endpoint: { URL(string: "https://alerts.example/seasonAlerts") },
            credentials: CatalogRequestCredentials(provider: ScriptedCredentialProvider(claims: Self.guestClaims)),
            send: {
                try await Task.sleep(for: .seconds(2))
                return try await Transport(body: #"{"status":"on"}"#).respond(to: $0)
            },
            timeLimit: .milliseconds(50)
        )
        await #expect(throws: SeasonAlertsError.noAnswer) { try await slow.set(registration([]), for: "guest") { true } }
        await #expect(throws: SeasonAlertsError.noAnswer) { try await slow.remove(deviceKey: "k") }
        #expect(SeasonAlertsClient.timeLimit == .seconds(20))
    }

    @Test("An answer is read up to a few KB, and only for so long", .timeLimit(.minutes(1)))
    func limits() async throws {
        let server = try await SlowServer()
        let request = URLRequest(url: server.url)
        let (data, response) = try await CatalogFunctionEndpoint.send(request, within: .seconds(20), upTo: 40)
        #expect(data == Data(repeating: UInt8(ascii: "x"), count: 40))
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        await #expect(throws: URLError.self) {
            try await CatalogFunctionEndpoint.send(request, within: .seconds(20), upTo: 39)
        }
        server.isDripping = true
        let start = ContinuousClock.now
        await #expect(throws: URLError.self) {
            try await CatalogFunctionEndpoint.send(request, within: .seconds(1), upTo: 4_096)
        }
        #expect(ContinuousClock.now - start < .seconds(10))
    }

    @Test("An expired sign-in is renewed once")
    func unauthenticated() async {
        let transport = Transport(status: 401, body: #"{"error":"unauthenticated"}"#)
        await #expect(throws: SeasonAlertsError.unauthenticated) { try await client(transport).set(registration([]), for: "guest", if: { true }) }
        #expect(await transport.requests.map { $0.value(forHTTPHeaderField: "Authorization") }
            == ["Bearer id-0\(Self.guestClaims)", "Bearer id-1\(Self.guestClaims)"])
    }

    @Test("No connection means no answer, for the call and for the tokens it needs")
    func offline() async {
        await #expect(throws: SeasonAlertsError.noAnswer) {
            try await client(Transport(failure: .timedOut)).set(registration([]), for: "guest", if: { true })
        }
        let transport = Transport()
        await #expect(throws: SeasonAlertsError.noAnswer) {
            try await client(transport, tokens: ScriptedCredentialProvider(offline: true)).set(registration([]), for: "guest", if: { true })
        }
        #expect(await transport.requests.isEmpty)
        await #expect(throws: SeasonAlertsError.noAnswer) {
            try await client(Transport(failure: .notConnectedToInternet)).remove(deviceKey: "k")
        }
    }

    // MARK: - Device keys

    @Test("A device key is 32 random bytes in 43 URL-safe characters")
    func deviceKey() throws {
        let keys = (0..<50).map { _ in SeasonAlertsKeys.Key(owner: .guest).value }
        #expect(Set(keys).count == 50)
        for key in keys {
            #expect(key.wholeMatch(of: /[A-Za-z0-9_-]{43}/) != nil)
            let base64 = key.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "="
            #expect(Data(base64Encoded: base64)?.count == 32)
        }
    }

    @Test("A key's tag is what the server puts in its alerts")
    func tag() throws {
        let key = try JSONDecoder().decode(SeasonAlertsKeys.Key.self, from: Data(#"{"value":"abc","owner":{"guest":{}}}"#.utf8))
        #expect(key.tag == "ba7816bf8f01cfea")
    }

    @Test("The keychain keeps the keys on this device only, readable after the first unlock")
    func keychain() throws {
        let keychain = SeasonAlertsKeychain(service: "season-alerts-test-\(UUID().uuidString)")
        let item: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: keychain.service]
        defer { SecItemDelete(item as CFDictionary) }
        #expect(try keychain.load() == nil)

        var keys = SeasonAlertsKeys(current: .init(owner: .account(uid: "uid-a")), person: .account(uid: "uid-a"))
        try keychain.save(keys)
        #expect(try keychain.load() == keys)
        keys.retireCurrent()
        try keychain.save(keys)
        #expect(try keychain.load() == keys)
        #expect(keys.current == nil && keys.toRemove.count == 1)

        var result: CFTypeRef?
        let query = item.merging([kSecReturnAttributes: true, kSecAttrSynchronizable: kSecAttrSynchronizableAny]) { $1 }
        #expect(SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess)
        let attributes = try #require(result as? [CFString: Any])
        #expect(attributes[kSecAttrAccessible] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        #expect(attributes[kSecAttrSynchronizable] as? Bool != true)
    }

    // MARK: - Alerts

    @Test("An alert about one show opens its page", arguments: ["starts", "ready"])
    func oneShow(kind: String) {
        let alert = SeasonAlert(data: ["kind": kind, "show": "1399", "season": "8", "aps": ["alert": "x"]])
        #expect(alert.destination == .show(1399, season: 8))
        #expect(alert.season == 8)
        #expect(alert.kind?.rawValue == kind)
    }

    @Test("An alert about several opens the Library and names them")
    func several() {
        let alert = SeasonAlert(data: ["kind": "several", "shows": "3,1,2"])
        #expect(alert.destination == .library)
        #expect(alert.showIDs == [3, 1, 2])
        #expect(alert.kind == .several)
    }

    @Test("Anything else in an alert opens the Library and names nothing", arguments: [
        [:], ["kind": "other", "show": "1", "season": "1"], ["kind": "starts"], ["kind": "starts", "show": "1"],
        ["kind": "starts", "show": "0", "season": "1"], ["kind": "ready", "show": "-5", "season": "1"],
        ["kind": "ready", "show": "+5", "season": "1"], ["kind": "ready", "show": " 5", "season": "1"],
        ["kind": "ready", "show": "5.0", "season": "1"], ["kind": "ready", "show": "\u{0665}", "season": "1"],
        ["kind": "ready", "show": "99999999999999999999", "season": "1"], ["kind": "ready", "show": "5", "season": "x"],
        ["kind": "ready", "show": "../5", "season": "1"], ["kind": "several"], ["kind": "several", "shows": ""],
        ["kind": "several", "shows": "1,,2"], ["kind": "several", "shows": "1,x"],
        ["kind": "several", "shows": (1...51).map(String.init).joined(separator: ",")]
    ] as [[String: String]])
    func badData(data: [String: String]) {
        let alert = SeasonAlert(data: data)
        #expect(alert.destination == .library)
        #expect(alert.showIDs.isEmpty)
        #expect(alert.kind == nil)
    }

    @Test("Numbers that aren't text don't count either")
    func numbersAsNumbers() {
        #expect(SeasonAlert(data: ["kind": "ready", "show": 5, "season": 1]).destination == .library)
    }

    private func registration(_ shows: [SeasonAlertsRegistration.SavedShow]) -> SeasonAlertsRegistration {
        SeasonAlertsRegistration(deviceKey: "k", replaces: nil, registration: "fcm", timeZone: "Asia/Tokyo", shows: shows)
    }

    private func client(
        _ transport: Transport, tokens: ScriptedCredentialProvider = ScriptedCredentialProvider(claims: guestClaims)
    ) -> SeasonAlertsClient {
        SeasonAlertsClient(
            endpoint: { URL(string: "https://alerts.example/seasonAlerts") },
            credentials: CatalogRequestCredentials(provider: tokens), send: { try await transport.respond(to: $0) }
        )
    }
}

@MainActor
private final class Checks {
    private var answers: [Bool]
    init(answers: [Bool]) { self.answers = answers }
    func next() -> Bool { answers.removeFirst() }
}

/// Answers on this device with 40 bytes, or one byte at a time without ever finishing.
private final class SlowServer: @unchecked Sendable {
    private let listener: NWListener
    let url: URL
    var isDripping = false

    init() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        self.listener = listener
        let port = await withCheckedContinuation { continuation in
            listener.stateUpdateHandler = { if case .ready = $0 { continuation.resume(returning: listener.port!.rawValue) } }
            listener.newConnectionHandler = { $0.cancel() }
            listener.start(queue: .main)
        }
        url = URL(string: "http://127.0.0.1:\(port)/")!
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .main)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { _, _, _, _ in self?.answer(connection) }
        }
    }

    deinit { listener.cancel() }

    private func answer(_ connection: NWConnection) {
        let isDripping = isDripping
        let head = "HTTP/1.1 200 OK\r\nContent-Length: \(isDripping ? 4_000 : 40)\r\n\r\n"
        connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in
            isDripping ? Self.drip(connection)
                : connection.send(content: Data(repeating: UInt8(ascii: "x"), count: 40), completion: .contentProcessed { _ in })
        })
    }

    private static func drip(_ connection: NWConnection) {
        connection.send(content: Data("x".utf8), completion: .contentProcessed { error in
            guard error == nil else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { drip(connection) }
        })
    }
}

private actor Transport {
    private(set) var requests: [URLRequest] = []
    private let status: Int
    private let body: String
    private let headers: [String: String]
    private let failure: URLError.Code?

    init(status: Int = 200, body: String = "", headers: [String: String] = [:], failure: URLError.Code? = nil) {
        self.status = status
        self.body = body
        self.headers = headers
        self.failure = failure
    }

    func respond(to request: URLRequest) throws -> (Data, URLResponse) {
        requests.append(request)
        if let failure { throw URLError(failure) }
        return (Data(body.utf8), HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers
        )!)
    }
}

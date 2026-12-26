import Foundation
import Testing
@testable import bingeable

/// Caller tokens for the catalog functions (catalog abuse protection spec, Layer 2
/// "Client credentials"; AC15).

// MARK: - Shared fakes

/// Hands out `id-N` / `check-N`, where N is the number of forced refreshes so far. `claims` follows
/// the first part, for clients that read whose token it is.
actor ScriptedCredentialProvider: CatalogCredentialProviding {
    /// `forceRefresh` for each call, in order.
    private(set) var requests: [Bool] = []
    private let offline: Bool
    private let idTokens: Bool
    private let refreshChangesTokens: Bool
    private let claims: String

    init(offline: Bool = false, idTokens: Bool = true, refreshChangesTokens: Bool = true, claims: String = "") {
        self.offline = offline
        self.idTokens = idTokens
        self.refreshChangesTokens = refreshChangesTokens
        self.claims = claims
    }

    var forcedCount: Int { requests.filter { $0 }.count }

    func credentials(forceRefresh: Bool) async throws -> CatalogCredentials {
        requests.append(forceRefresh)
        if offline { throw URLError(.notConnectedToInternet) }
        let generation = refreshChangesTokens ? forcedCount : 0
        return CatalogCredentials(idToken: idTokens ? "id-\(generation)\(claims)" : nil, appCheckToken: "check-\(generation)")
    }
}

/// Holds each caller until `expected` callers have arrived, then lets them all through.
actor ArrivalGate {
    private let expected: Int
    private var arrived = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(expected: Int) {
        self.expected = expected
    }

    func arrive() async {
        arrived += 1
        if arrived >= expected {
            waiting.forEach { $0.resume() }
            waiting.removeAll()
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }
}

private func authError(_ code: Int, underlying: (any Error)? = nil) -> NSError {
    NSError(domain: CatalogCredentialFailure.authErrorDomain, code: code,
            userInfo: underlying.map { [NSUnderlyingErrorKey: $0] } ?? [:])
}

/// Firebase Auth codes, as `AuthErrorCode` raw values.
private enum AuthCode {
    static let userDisabled = 17005
    static let userNotFound = 17011
    static let invalidUserToken = 17017
    static let networkError = 17020
    static let userTokenExpired = 17021
}

// MARK: - Search

@MainActor
struct SearchCatalogAuthorizationTests {
    private let endpoint = URL(string: "http://127.0.0.1:45562/demo-bingeable/us-central1/searchCatalog")!

    @Test("Search sends both tokens when they exist and neither when they don't")
    func headers() async throws {
        var sent: [URLRequest] = []
        let send: SearchCatalogRepository.SendRequest = { [endpoint] request in
            sent.append(request)
            return (try Self.emptyPage(), Self.response(200, at: endpoint))
        }

        let withTokens = SearchCatalogRepository(
            endpoint: endpoint, credentials: CatalogRequestCredentials(provider: ScriptedCredentialProvider()), send: send
        )
        _ = try await withTokens.search(query: "Q")
        let withoutTokens = SearchCatalogRepository(endpoint: endpoint, send: send)
        _ = try await withoutTokens.search(query: "Q")

        #expect(sent.count == 2)
        #expect(sent[0].value(forHTTPHeaderField: "Authorization") == "Bearer id-0")
        #expect(sent[0].value(forHTTPHeaderField: "X-Firebase-AppCheck") == "check-0")
        #expect(sent[1].value(forHTTPHeaderField: "Authorization") == nil)
        #expect(sent[1].value(forHTTPHeaderField: "X-Firebase-AppCheck") == nil)
        #expect(sent[1].value(forHTTPHeaderField: "Content-Type") == "application/json")
    }

    @Test("A Search 401 is retried once with refreshed tokens, then shown as unavailable")
    func retriedOnceThenUnavailable() async throws {
        var accepted = "Bearer id-1"
        var authorizations: [String?] = []
        let provider = ScriptedCredentialProvider()
        let repository = SearchCatalogRepository(
            endpoint: endpoint, credentials: CatalogRequestCredentials(provider: provider)
        ) { [endpoint] request in
            let authorization = request.value(forHTTPHeaderField: "Authorization")
            authorizations.append(authorization)
            guard authorization == accepted else {
                return (Data(#"{"error":"Unauthorized"}"#.utf8), Self.response(401, at: endpoint))
            }
            return (try Self.emptyPage(), Self.response(200, at: endpoint))
        }

        #expect(try await repository.search(query: "Q").isEmpty)
        #expect(authorizations == ["Bearer id-0", "Bearer id-1"])
        #expect(await provider.requests == [false, true])

        accepted = "Bearer never"
        authorizations = []
        await #expect(throws: SearchCatalogError.unavailable) { try await repository.search(query: "Q") }
        #expect(authorizations == ["Bearer id-1", "Bearer id-2"])
        #expect(await provider.forcedCount == 2)
    }

    @Test("Concurrent searches that all get a 401 share one forced refresh")
    func concurrentUnauthorizedShareOneRefresh() async throws {
        var authorizations: [String?] = []
        let provider = ScriptedCredentialProvider()
        let gate = ArrivalGate(expected: 3)
        let repository = SearchCatalogRepository(
            endpoint: endpoint, credentials: CatalogRequestCredentials(provider: provider)
        ) { [endpoint] request in
            let authorization = request.value(forHTTPHeaderField: "Authorization")
            authorizations.append(authorization)
            guard authorization == "Bearer id-1" else {
                await gate.arrive()
                return (Data(#"{"error":"Unauthorized"}"#.utf8), Self.response(401, at: endpoint))
            }
            return (try Self.emptyPage(), Self.response(200, at: endpoint))
        }

        async let first = repository.search(query: "A")
        async let second = repository.search(query: "B")
        async let third = repository.search(query: "C")
        let results = try await [first, second, third]

        #expect(results.map(\.count) == [0, 0, 0])
        #expect(await provider.forcedCount == 1)
        #expect(authorizations.count == 6)
        #expect(authorizations.filter { $0 == "Bearer id-1" }.count == 3)
    }

    @Test("Offline while fetching tokens is Search's offline error, with no request")
    func offlineCredentials() async throws {
        var sendCount = 0
        let repository = SearchCatalogRepository(
            endpoint: endpoint, credentials: CatalogRequestCredentials(provider: ScriptedCredentialProvider(offline: true))
        ) { [endpoint] _ in
            sendCount += 1
            return (try Self.emptyPage(), Self.response(200, at: endpoint))
        }
        await #expect(throws: SearchCatalogError.offline) { try await repository.search(query: "Q") }
        #expect(sendCount == 0)
    }

    private static func response(_ status: Int, at url: URL) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    private static func emptyPage() throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "publishedAt": Date(timeIntervalSince1970: 1_800_000_000).ISO8601Format(), "cards": []
        ])
    }
}

// MARK: - Firebase provider logic (with a fake Firebase Auth)

@MainActor
struct FirebaseCatalogCredentialProviderTests {
    @Test("With no user and protected data available, an anonymous identity is created and both tokens are sent")
    func createsIdentityWhenNeeded() async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth, isProtectedDataAvailable: { true })
        let provider = makeProvider(session)

        let credentials = try await provider.credentials(forceRefresh: false)

        #expect(auth.anonymousSignInCount == 1)
        #expect(credentials == CatalogCredentials(idToken: "id-anon-1", appCheckToken: "check"))
        #expect(session.authState == .signedOut)
    }

    @Test("With protected data unavailable, no anonymous sign-in happens and no ID token is sent")
    func skipsIdentityBeforeFirstUnlock() async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth, isProtectedDataAvailable: { true })
        let provider = makeProvider(session, protectedData: false)

        let credentials = try await provider.credentials(forceRefresh: false)
        await provider.prewarm()

        #expect(auth.anonymousSignInCount == 0)
        #expect(auth.log.isEmpty)
        #expect(credentials == CatalogCredentials(idToken: nil, appCheckToken: "check"))
    }

    @Test("forceRefresh reaches both token sources")
    func forceRefreshPassesThrough() async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth, isProtectedDataAvailable: { true })
        try await session.ensureCatalogIdentity()
        let recorder = AppCheckRecorder()
        let provider = FirebaseCatalogCredentialProvider(
            session: session,
            appCheckToken: { force in await recorder.record(force); return "check" },
            isProtectedDataAvailable: { true }
        )

        _ = try await provider.credentials(forceRefresh: true)

        #expect(auth.idTokenRequests == ["anon-1+forced"])
        #expect(await recorder.requests == [true])
    }

    @Test("A stale anonymous identity the SDK signed out is replaced once and the fetch retried",
          arguments: [AuthCode.userNotFound, AuthCode.userTokenExpired, AuthCode.invalidUserToken, AuthCode.userDisabled])
    func staleAnonymousIdentityIsReplaced(code: Int) async throws {
        let defaults = isolatedDefaults()
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: defaults, authAdapter: auth, isProtectedDataAvailable: { true })
        session.enterGuestLocal()
        try await session.ensureCatalogIdentity()
        auth.idTokenErrors = [authError(code)]

        let credentials = try await makeProvider(session).credentials(forceRefresh: false)

        #expect(credentials.idToken == "id-anon-2")
        #expect(auth.idTokenRequests == ["anon-1", "anon-2"])
        // The SDK signed the stale user out; the app only signed in a new anonymous user.
        #expect(auth.signOutCount == 0)
        #expect(auth.anonymousSignInCount == 2)
        await settle()
        #expect(session.authState == .guestLocal)
        #expect(SessionManager(defaults: defaults, authAdapter: auth).authState == .guestLocal)
    }

    @Test("If the SDK left the stale anonymous user in place, it is replaced through the uid-guarded fallback")
    func staleAnonymousIdentityFallback() async throws {
        let auth = FakeAuthAdapter()
        auth.staleTokenErrorsSignOut = false
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth, isProtectedDataAvailable: { true })
        try await session.ensureCatalogIdentity()
        auth.idTokenErrors = [authError(AuthCode.userNotFound)]

        let credentials = try await makeProvider(session).credentials(forceRefresh: false)

        #expect(credentials.idToken == "id-anon-2")
        #expect(auth.signOutCount == 1)
        #expect(auth.anonymousSignInCount == 2)
    }

    @Test("If the new identity also fails, it is not replaced again and the request goes without an ID token")
    func replacementHappensOnce() async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth, isProtectedDataAvailable: { true })
        try await session.ensureCatalogIdentity()
        auth.idTokenErrors = [authError(AuthCode.userNotFound), authError(AuthCode.userNotFound)]

        let credentials = try await makeProvider(session).credentials(forceRefresh: false)

        #expect(credentials == CatalogCredentials(idToken: nil, appCheckToken: "check"))
        #expect(auth.idTokenRequests == ["anon-1", "anon-2"])
        #expect(auth.anonymousSignInCount == 2)
        #expect(auth.current == nil)
    }

    @Test("A real account the SDK signs out over a rejected token is not followed by an anonymous identity in that fetch",
          arguments: [AuthCode.userNotFound, AuthCode.userTokenExpired, AuthCode.invalidUserToken, AuthCode.userDisabled])
    func realAccountIsNeverReplaced(code: Int) async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth, isProtectedDataAvailable: { true })
        try await session.signIn(email: "viewer@example.com", password: "secret1")
        await settle()
        auth.idTokenErrors = [authError(code)]

        let credentials = try await makeProvider(session).credentials(forceRefresh: false)

        #expect(credentials == CatalogCredentials(idToken: nil, appCheckToken: "check"))
        #expect(auth.signOutCount == 0)
        #expect(auth.anonymousSignInCount == 0)
        #expect(auth.idTokenRequests == ["uid_viewer@example.com"])
        await settle()
        // The SDK's own sign-out shows as signed out, like any Firebase sign-out.
        #expect(session.authState == .signedOut)
    }

    @Test("Before first unlock, a real account's marker keeps a fetch from creating an anonymous identity")
    func markerBlocksAnonymousIdentityBeforeFirstUnlock() async throws {
        let defaults = isolatedDefaults()
        let earlier = SessionManager(defaults: defaults, authAdapter: FakeAuthAdapter(), isProtectedDataAvailable: { true })
        try await earlier.signIn(email: "viewer@example.com", password: "secret1")

        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: defaults, authAdapter: auth, isProtectedDataAvailable: { false })
        // Even if a caller skipped its own protected-data check, the marker holds.
        let credentials = try await makeProvider(session).credentials(forceRefresh: false)

        #expect(credentials == CatalogCredentials(idToken: nil, appCheckToken: "check"))
        #expect(auth.anonymousSignInCount == 0)
    }

    @Test("A stale anonymous identity is not replaced while protected data is unavailable")
    func noReplacementBeforeFirstUnlock() async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth, isProtectedDataAvailable: { true })
        try await session.ensureCatalogIdentity()
        auth.idTokenErrors = [authError(AuthCode.userNotFound)]

        let credentials = try await makeProvider(session, protectedData: false).credentials(forceRefresh: false)

        #expect(credentials.idToken == nil)
        #expect(auth.signOutCount == 0)
        #expect(auth.anonymousSignInCount == 1)
    }

    @Test("Offline token failures are offline; other failures just omit the token")
    func offlineAndOtherFailures() async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth, isProtectedDataAvailable: { true })
        try await session.ensureCatalogIdentity()

        auth.idTokenErrors = [authError(AuthCode.networkError, underlying: URLError(.notConnectedToInternet))]
        await #expect(throws: URLError(.notConnectedToInternet)) {
            _ = try await makeProvider(session).credentials(forceRefresh: false)
        }

        let offlineAppCheck = FirebaseCatalogCredentialProvider(
            session: session,
            appCheckToken: { _ in
                throw NSError(domain: "com.firebase.appCheck", code: 1,
                              userInfo: [NSUnderlyingErrorKey: URLError(.notConnectedToInternet)])
            },
            isProtectedDataAvailable: { true }
        )
        await #expect(throws: URLError(.notConnectedToInternet)) {
            _ = try await offlineAppCheck.credentials(forceRefresh: false)
        }

        auth.idTokenErrors = [authError(17999)]
        let failingAppCheck = FirebaseCatalogCredentialProvider(
            session: session,
            appCheckToken: { _ in throw NSError(domain: "com.firebase.appCheck", code: 0) },
            isProtectedDataAvailable: { true }
        )
        #expect(try await failingAppCheck.credentials(forceRefresh: false) == .none)
        #expect(auth.signOutCount == 0)
    }

    @Test("An Auth network error that isn't offline (a timeout) sends the request without the ID token")
    func authNetworkTimeoutIsNotOffline() async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth, isProtectedDataAvailable: { true })
        try await session.ensureCatalogIdentity()
        auth.idTokenErrors = [authError(AuthCode.networkError, underlying: NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut))]

        let credentials = try await makeProvider(session).credentials(forceRefresh: false)

        #expect(credentials == CatalogCredentials(idToken: nil, appCheckToken: "check"))
        #expect(!CatalogCredentialFailure.isOffline(authError(AuthCode.networkError)))
    }

    @Test("Pre-warm creates an identity when protected data is available and there is no user")
    func prewarmCreatesIdentity() async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth, isProtectedDataAvailable: { true })
        let recorder = AppCheckRecorder()
        let provider = FirebaseCatalogCredentialProvider(
            session: session,
            appCheckToken: { force in await recorder.record(force); return "check" },
            isProtectedDataAvailable: { true }
        )

        await provider.prewarm()

        #expect(auth.anonymousSignInCount == 1)
        #expect(await recorder.requests == [false])
    }

    @Test("Pre-warm does nothing to the identity when a user already exists")
    func prewarmLeavesExistingUser() async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth, isProtectedDataAvailable: { true })
        try await session.signIn(email: "viewer@example.com", password: "secret1")
        let log = auth.log

        await makeProvider(session).prewarm()

        #expect(auth.log == log)
        #expect(auth.anonymousSignInCount == 0)
        #expect(auth.current?.uid == "uid_viewer@example.com")
    }

    @Test("A hung pre-warm step gives up at the deadline")
    func prewarmDeadline() async throws {
        let auth = FakeAuthAdapter()
        auth.holdsAnonymousSignIn = true
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth, isProtectedDataAvailable: { true })
        let provider = FirebaseCatalogCredentialProvider(
            session: session,
            appCheckToken: { _ in
                try await Task.sleep(for: .seconds(30))
                return "late"
            },
            isProtectedDataAvailable: { true },
            timeout: .milliseconds(200)
        )

        let clock = ContinuousClock()
        let started = clock.now
        await provider.prewarm()
        #expect(clock.now - started < .seconds(5))
        auth.releaseAnonymousSignIn()
    }

    @Test("A token that takes longer than the timeout is left out")
    func slowTokenTimesOut() async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth, isProtectedDataAvailable: { true })
        try await session.ensureCatalogIdentity()
        let provider = FirebaseCatalogCredentialProvider(
            session: session,
            appCheckToken: { _ in
                try await Task.sleep(for: .seconds(30))
                return "late"
            },
            isProtectedDataAvailable: { true },
            timeout: .milliseconds(200)
        )

        let clock = ContinuousClock()
        let started = clock.now
        let credentials = try await provider.credentials(forceRefresh: false)

        #expect(credentials == CatalogCredentials(idToken: "id-anon-1", appCheckToken: nil))
        #expect(clock.now - started < .seconds(5))
    }

    @Test("Cancelling the request while waiting for a token throws CancellationError promptly")
    func cancellationWhileWaiting() async throws {
        let task = Task {
            try await CatalogTokenDeadline.value(within: .seconds(30)) {
                try? await Task.sleep(for: .seconds(30))
                return "late"
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    // MARK: - Helpers

    private func makeProvider(_ session: SessionManager, protectedData: Bool = true) -> FirebaseCatalogCredentialProvider {
        FirebaseCatalogCredentialProvider(
            session: session,
            appCheckToken: { _ in "check" },
            isProtectedDataAvailable: { protectedData }
        )
    }

    private func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }

    private func isolatedDefaults() -> UserDefaults {
        let suiteName = "FirebaseCatalogCredentialProviderTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }
}

private actor AppCheckRecorder {
    private(set) var requests: [Bool] = []
    func record(_ forceRefresh: Bool) { requests.append(forceRefresh) }
}

// MARK: - Shared refresh

/// A wall clock the tests move by hand, readable from any isolation.
final class LockedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = ContinuousClock.now
    var now: ContinuousClock.Instant { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.advanced(by: .seconds(seconds)) } }
}

/// Holds forced refreshes until released.
actor GatedRefreshProvider: CatalogCredentialProviding {
    private(set) var forcedCount = 0
    private var gate: CheckedContinuation<Void, Never>?
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []

    func credentials(forceRefresh: Bool) async throws -> CatalogCredentials {
        guard forceRefresh else { return CatalogCredentials(idToken: "id-0", appCheckToken: "check-0") }
        forcedCount += 1
        await withCheckedContinuation { continuation in
            gate = continuation
            startedWaiters.forEach { $0.resume() }
            startedWaiters.removeAll()
        }
        return CatalogCredentials(idToken: "id-\(forcedCount)", appCheckToken: "check-\(forcedCount)")
    }

    func waitUntilRefreshStarts() async {
        guard gate == nil else { return }
        await withCheckedContinuation { startedWaiters.append($0) }
    }

    func release() {
        gate?.resume()
        gate = nil
    }
}

private let unauthorized: (Data, URLResponse) = (
    Data(#"{"error":"Unauthorized"}"#.utf8),
    HTTPURLResponse(url: URL(string: "https://example.invalid")!, statusCode: 401, httpVersion: nil, headerFields: nil)!
)

/// Counts sends; every request gets a 401.
private actor AlwaysUnauthorized {
    private(set) var authorizations: [String?] = []
    func send(_ request: URLRequest) -> (Data, URLResponse) {
        authorizations.append(request.value(forHTTPHeaderField: "Authorization"))
        return unauthorized
    }
}

struct CatalogRequestCredentialsTests {
    @Test("A request issued while a forced refresh is in flight waits for it and shares it")
    func currentWaitsForRefresh() async throws {
        let provider = GatedRefreshProvider()
        let credentials = CatalogRequestCredentials(provider: provider)
        let rejected = try await credentials.current()
        let refresh = Task { try await credentials.refreshed(after: rejected) }
        await provider.waitUntilRefreshStarts()

        let during = Task { try await credentials.current() }
        await provider.release()
        let issued = try await during.value

        #expect(try await refresh.value?.idToken == "id-1")
        #expect(issued.credentials.idToken == "id-1")
        #expect(await provider.forcedCount == 1)
    }

    @Test("A refresh that returns the rejected tokens unchanged is not retried")
    func unchangedTokensAreNotRetried() async throws {
        for idTokens in [true, false] {
            let provider = ScriptedCredentialProvider(idTokens: idTokens, refreshChangesTokens: false)
            let sender = AlwaysUnauthorized()
            let credentials = CatalogRequestCredentials(provider: provider)

            let (_, response) = try await CatalogFunctionEndpoint.sendAuthorized(
                URLRequest(url: URL(string: "https://example.invalid")!), credentials: credentials
            ) { await sender.send($0) }

            #expect((response as? HTTPURLResponse)?.statusCode == 401)
            #expect(await sender.authorizations.count == 1)
            #expect(await provider.forcedCount == 1)
        }
    }

    @Test("A refresh that changes nothing also starts the cooldown")
    func unchangedTokensStartCooldown() async throws {
        let clock = LockedClock()
        let provider = ScriptedCredentialProvider(idTokens: false, refreshChangesTokens: false)
        let sender = AlwaysUnauthorized()
        let credentials = CatalogRequestCredentials(provider: provider, now: { clock.now })
        let request = URLRequest(url: URL(string: "https://example.invalid")!)

        for _ in 0..<5 {
            _ = try await CatalogFunctionEndpoint.sendAuthorized(request, credentials: credentials) { await sender.send($0) }
            clock.advance(10)
        }
        #expect(await provider.forcedCount == 1)
        #expect(await sender.authorizations.count == 5)

        clock.advance(20)
        _ = try await CatalogFunctionEndpoint.sendAuthorized(request, credentials: credentials) { await sender.send($0) }
        #expect(await provider.forcedCount == 2)
    }

    @Test("Sequential always-401 requests force at most one refresh per 60 s window")
    func sequentialCooldown() async throws {
        let clock = LockedClock()
        let provider = ScriptedCredentialProvider()
        let sender = AlwaysUnauthorized()
        let credentials = CatalogRequestCredentials(provider: provider, now: { clock.now })
        let request = URLRequest(url: URL(string: "https://example.invalid")!)

        for _ in 0..<5 {
            _ = try await CatalogFunctionEndpoint.sendAuthorized(request, credentials: credentials) { await sender.send($0) }
            clock.advance(10)
        }
        // First request: send, refresh, retry. The next four: one send each, no refresh.
        #expect(await provider.forcedCount == 1)
        #expect(await sender.authorizations.count == 6)

        clock.advance(20)
        _ = try await CatalogFunctionEndpoint.sendAuthorized(request, credentials: credentials) { await sender.send($0) }
        #expect(await provider.forcedCount == 2)
        #expect(await sender.authorizations.count == 8)
    }

    @Test("Concurrent always-401 requests force at most one refresh per 60 s window")
    func concurrentCooldown() async throws {
        let clock = LockedClock()
        let provider = ScriptedCredentialProvider()
        let sender = AlwaysUnauthorized()
        let gate = ArrivalGate(expected: 4)
        let credentials = CatalogRequestCredentials(provider: provider, now: { clock.now })
        let request = URLRequest(url: URL(string: "https://example.invalid")!)
        let send: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { request in
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer id-0" { await gate.arrive() }
            return await sender.send(request)
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask { _ = try await CatalogFunctionEndpoint.sendAuthorized(request, credentials: credentials, send: send) }
            }
            try await group.waitForAll()
        }
        #expect(await provider.forcedCount == 1)
        // 4 first sends; each retries unless the cooldown already started.
        let firstRound = await sender.authorizations.count
        #expect((5...8).contains(firstRound))

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask { _ = try await CatalogFunctionEndpoint.sendAuthorized(request, credentials: credentials, send: send) }
            }
            try await group.waitForAll()
        }
        #expect(await provider.forcedCount == 1)
        #expect(await sender.authorizations.count == firstRound + 4)
    }

    @Test("Cancelling one caller waiting on a shared refresh doesn't cancel it for the others")
    func cancelledSharerDoesNotCancelRefresh() async throws {
        let provider = GatedRefreshProvider()
        let credentials = CatalogRequestCredentials(provider: provider)
        let rejected = try await credentials.current()

        let first = Task { try await credentials.refreshed(after: rejected) }
        await provider.waitUntilRefreshStarts()
        let second = Task { try await credentials.refreshed(after: rejected) }
        await Task.yield()
        first.cancel()
        await provider.release()

        #expect(try await second.value?.idToken == "id-1")
        #expect(await provider.forcedCount == 1)
    }

    @Test("A request issued after a refresh started gets its own refresh on a later 401")
    func laterRejectionRefreshesAgain() async throws {
        let provider = ScriptedCredentialProvider()
        let credentials = CatalogRequestCredentials(provider: provider)

        let first = try await credentials.current()
        #expect(try await credentials.refreshed(after: first) == CatalogCredentials(idToken: "id-1", appCheckToken: "check-1"))
        // Another holder of the same rejected tokens shares that refresh.
        #expect(try await credentials.refreshed(after: first)?.idToken == "id-1")
        #expect(await provider.forcedCount == 1)

        let second = try await credentials.current()
        #expect(try await credentials.refreshed(after: second)?.idToken == "id-2")
        #expect(await provider.forcedCount == 2)
    }

    @Test("Headers are set for present tokens and removed for missing ones")
    func appliedHeaders() {
        var request = URLRequest(url: URL(string: "https://example.invalid")!)
        request.setValue("Bearer stale", forHTTPHeaderField: "Authorization")
        request.setValue("stale", forHTTPHeaderField: "X-Firebase-AppCheck")

        let both = CatalogCredentials(idToken: "a", appCheckToken: "b").applied(to: request)
        #expect(both.value(forHTTPHeaderField: "Authorization") == "Bearer a")
        #expect(both.value(forHTTPHeaderField: "X-Firebase-AppCheck") == "b")

        let neither = CatalogCredentials.none.applied(to: request)
        #expect(neither.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(neither.value(forHTTPHeaderField: "X-Firebase-AppCheck") == nil)
    }
}

// MARK: - Which builds send tokens

@MainActor
struct CatalogCredentialConfigurationTests {
    @Test("Firebase tokens only when a catalog function is in use, outside previews, fixtures and unit tests", arguments: [
        (false, false, false, false, false),
        (true, false, false, false, true),
        (false, true, false, false, true),
        (true, true, false, false, true),
        (true, true, true, false, false),
        (true, true, false, true, false)
    ] as [(Bool, Bool, Bool, Bool, Bool)])
    func providerChoice(search: Bool, showDetail: Bool, localOnly: Bool, underXCTest: Bool, sendsTokens: Bool) {
        let session = SessionManager(defaults: UserDefaults(suiteName: "CatalogCredentialConfigurationTests.\(UUID().uuidString)")!,
                                     authAdapter: FakeAuthAdapter(), isProtectedDataAvailable: { true })
        let provider = AppContainer.makeCatalogCredentialProvider(
            session: session, searchUsesCatalog: search, showDetailUsesCatalog: showDetail,
            localOnly: localOnly, runningUnderXCTest: underXCTest
        )
        #expect((provider is FirebaseCatalogCredentialProvider) == sendsTokens)
        #expect((provider is NoCatalogCredentials) == !sendsTokens)
    }
}

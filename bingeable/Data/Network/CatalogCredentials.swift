import Foundation
#if canImport(UIKit)
import UIKit
#endif
#if canImport(FirebaseCore)
import FirebaseCore
#endif
#if canImport(FirebaseAuth)
import FirebaseAuth
#endif
#if canImport(FirebaseAppCheck)
import FirebaseAppCheck
#endif

/// The tokens a catalog request carries. A nil token is sent without its header; the
/// functions serve token-less requests in monitor mode and answer 401 in enforce mode.
nonisolated struct CatalogCredentials: Equatable, Sendable {
    var idToken: String?
    var appCheckToken: String?

    static let none = CatalogCredentials(idToken: nil, appCheckToken: nil)

    /// `request` with `Authorization: Bearer` and `X-Firebase-AppCheck` set for the tokens
    /// that exist and removed for the ones that don't.
    func applied(to request: URLRequest) -> URLRequest {
        var request = request
        request.setValue(idToken.map { "Bearer \($0)" }, forHTTPHeaderField: "Authorization")
        request.setValue(appCheckToken, forHTTPHeaderField: "X-Firebase-AppCheck")
        return request
    }
}

/// Supplies catalog request tokens.
///
/// A token that is missing, failed or timed out comes back nil, so the request still goes
/// out. Implementations throw only `URLError(.notConnectedToInternet)` when the device is
/// offline, or `CancellationError`.
nonisolated protocol CatalogCredentialProviding: Sendable {
    func credentials(forceRefresh: Bool) async throws -> CatalogCredentials
}

/// Sends no tokens. Used by previews, UI-test fixtures, unit tests and the test seams.
nonisolated struct NoCatalogCredentials: CatalogCredentialProviding {
    func credentials(forceRefresh _: Bool) async throws -> CatalogCredentials { .none }
}

/// The one credentials source shared by every catalog client. Hands out tokens for a request
/// and, after a 401, a single forced refresh that every request already holding the
/// rejected tokens shares (Show Detail loads season batches concurrently).
///
/// When a retry with refreshed tokens is refused too, or a forced refresh returns the rejected
/// tokens unchanged, no further forced refresh happens for `retryCooldown`: requests go out
/// once with the current tokens, and a 401 is final.
actor CatalogRequestCredentials {
    /// Credentials for one request, stamped with the refresh generation they came from.
    struct Issued: Sendable {
        let credentials: CatalogCredentials
        fileprivate let generation: Int
    }

    static let defaultRetryCooldown: Duration = .seconds(60)

    private let provider: any CatalogCredentialProviding
    /// Monotonic, so changing the device clock can't shorten or extend the cooldown.
    private let now: @Sendable () -> ContinuousClock.Instant
    private let retryCooldown: Duration
    /// Bumped each time a forced refresh starts.
    private var generation = 0
    /// The most recent forced refresh, in flight or finished.
    private var latestRefresh: Task<CatalogCredentials, Error>?
    /// The forced refresh that hasn't finished yet, if any.
    private var inFlightRefresh: Task<CatalogCredentials, Error>?
    /// Whose request started the latest refresh, if it said so.
    private var refreshOwner: String?
    /// When the cooldown started: a retry with refreshed tokens also got a 401, or a forced
    /// refresh changed nothing.
    private var cooldownStartedAt: ContinuousClock.Instant?

    init(
        provider: any CatalogCredentialProviding = NoCatalogCredentials(),
        retryCooldown: Duration = CatalogRequestCredentials.defaultRetryCooldown,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.provider = provider
        self.retryCooldown = retryCooldown
        self.now = now
    }

    /// Tokens for a new request. While a forced refresh is in flight, waits for it, so a
    /// request issued during a refresh carries the new tokens and shares that refresh. Unless it was
    /// started for someone else, or its tokens are theirs, because the account changed meanwhile.
    func current() async throws -> Issued {
        let owner = CatalogRequestOwner.scopeID
        if let inFlightRefresh, owner == nil || refreshOwner == nil || owner == refreshOwner {
            let refreshGeneration = generation
            let credentials = try await inFlightRefresh.value
            if owner.map({ CatalogTokenOwner.isOwner($0, of: credentials.idToken) }) ?? true {
                return Issued(credentials: credentials, generation: refreshGeneration)
            }
        }
        let issuedGeneration = generation
        return Issued(credentials: try await provider.credentials(forceRefresh: false), generation: issuedGeneration)
    }

    /// Force-refreshed credentials after `rejected` got a 401, or nil when the request should
    /// not be retried: the cooldown is running, or the refresh produced exactly the rejected
    /// tokens (which starts the cooldown). A refresh that started after `rejected` was issued
    /// is shared instead of starting another one.
    func refreshed(after rejected: Issued) async throws -> CatalogCredentials? {
        if let cooldownStartedAt, now() - cooldownStartedAt < retryCooldown {
            return nil
        }
        let credentials: CatalogCredentials
        if rejected.generation != generation, let latestRefresh {
            credentials = try await latestRefresh.value
        } else {
            generation += 1
            // Unstructured, so one caller's cancellation never fails the refresh for the others.
            let refresh = Task { [provider] in try await provider.credentials(forceRefresh: true) }
            latestRefresh = refresh
            inFlightRefresh = refresh
            refreshOwner = CatalogRequestOwner.scopeID
            let result = await refresh.result
            if inFlightRefresh == refresh { inFlightRefresh = nil }
            credentials = try result.get()
        }
        guard credentials != rejected.credentials else {
            // Usually both tokens are nil; retrying would only repeat the 401.
            cooldownStartedAt = now()
            return nil
        }
        return credentials
    }

    /// Records that a retry with refreshed tokens got a 401 too.
    func retryWasRejected() {
        cooldownStartedAt = now()
    }
}

/// Fetches the Firebase ID token and the App Check token for catalog requests.
///
/// - The ID token belongs to the current Firebase user. With no user, it first makes sure the
///   install has an anonymous catalog identity, but only while protected data is available:
///   before first unlock Firebase can report no user while a real account sits in the keychain.
/// - Anonymous accounts are deleted server-side after 30 days. When the ID token can't be
///   fetched because that anonymous user is gone, the identity is replaced once (through the
///   serial auth queue, never touching a real account) and the fetch is retried once. The
///   SDK itself signs out a user whose token is invalid before the error arrives, so the
///   replacement is usually a fresh `ensureCatalogIdentity()`.
nonisolated struct FirebaseCatalogCredentialProvider: CatalogCredentialProviding {
    typealias AppCheckTokenFetch = @Sendable (_ forceRefresh: Bool) async throws -> String?
    typealias ProtectedDataCheck = @MainActor @Sendable () -> Bool

    private let session: SessionManager
    private let appCheckToken: AppCheckTokenFetch
    private let isProtectedDataAvailable: ProtectedDataCheck
    private let timeout: Duration

    init(
        session: SessionManager,
        appCheckToken: @escaping AppCheckTokenFetch = Self.firebaseAppCheckToken,
        isProtectedDataAvailable: @escaping ProtectedDataCheck = Self.deviceProtectedDataAvailable,
        timeout: Duration = .seconds(10)
    ) {
        self.session = session
        self.appCheckToken = appCheckToken
        self.isProtectedDataAvailable = isProtectedDataAvailable
        self.timeout = timeout
    }

    func credentials(forceRefresh: Bool) async throws -> CatalogCredentials {
        async let idToken = CatalogTokenDeadline.value(within: timeout) { [self] in
            try await fetchIDToken(forceRefresh: forceRefresh)
        }
        async let appCheck = CatalogTokenDeadline.value(within: timeout) { [self] in
            try await fetchAppCheckToken(forceRefresh: forceRefresh)
        }
        let (id, check) = try await (idToken, appCheck)
        return CatalogCredentials(idToken: id ?? nil, appCheckToken: check ?? nil)
    }

    /// Launch pre-warm: an anonymous identity if there is no user, and a cached App Check
    /// token. Never blocks the caller's UI work for long and never throws.
    func prewarm() async {
        var failures: [String] = []
        if await isProtectedDataAvailable() {
            do {
                let finished: Void? = try await CatalogTokenDeadline.value(within: timeout) { [session] in
                    try await session.ensureCatalogIdentity()
                }
                if finished == nil { failures.append("identity timed out") }
            } catch {
                failures.append("identity \(Self.describe(error))")
            }
        }
        do {
            let finished: Void? = try await CatalogTokenDeadline.value(within: timeout) { [appCheckToken] in
                _ = try await appCheckToken(false)
            }
            if finished == nil { failures.append("appCheck timed out") }
        } catch {
            failures.append("appCheck \(Self.describe(error))")
        }
        if !failures.isEmpty {
            // Error domains and codes only; never token values.
            NSLog("Catalog pre-warm incomplete: %@", failures.joined(separator: ", "))
        }
    }

    // MARK: - ID token

    private func fetchIDToken(forceRefresh: Bool) async throws -> String? {
        var user = await session.catalogIdentityUser()
        if user == nil {
            guard await isProtectedDataAvailable() else { return nil }
            do {
                try await session.ensureCatalogIdentity()
            } catch {
                try CatalogCredentialFailure.rethrowIfOffline(error)
                return nil
            }
            user = await session.catalogIdentityUser()
            guard user != nil else { return nil }
        }

        do {
            return try await session.catalogIDToken(forceRefresh: forceRefresh)
        } catch {
            try CatalogCredentialFailure.rethrowIfOffline(error)
            // Only an anonymous catalog identity is ever replaced. A real account the SDK just
            // signed out stays signed out; this fetch goes without an ID token.
            guard CatalogCredentialFailure.isStaleUser(error),
                  let stale = user, stale.isAnonymous,
                  await isProtectedDataAvailable()
            else { return nil }
            do {
                if await session.catalogIdentityUser() == nil {
                    // The SDK signed the stale user out before reporting the error.
                    try await session.ensureCatalogIdentity()
                } else {
                    // Fallback: the stale user is still current. Replaced only if it still is.
                    try await session.replaceStaleAnonymousIdentity(uid: stale.uid)
                }
                guard await session.catalogIdentityUser() != nil else { return nil }
                return try await session.catalogIDToken(forceRefresh: forceRefresh)
            } catch {
                try CatalogCredentialFailure.rethrowIfOffline(error)
                return nil
            }
        }
    }

    // MARK: - App Check

    private func fetchAppCheckToken(forceRefresh: Bool) async throws -> String? {
        do {
            return try await appCheckToken(forceRefresh)
        } catch {
            try CatalogCredentialFailure.rethrowIfOffline(error)
            return nil
        }
    }

    static let firebaseAppCheckToken: AppCheckTokenFetch = { forceRefresh in
#if canImport(FirebaseAppCheck) && canImport(FirebaseCore)
        guard FirebaseApp.app() != nil else { return nil }
        return try await AppCheck.appCheck().token(forcingRefresh: forceRefresh).token
#else
        return nil
#endif
    }

    static let deviceProtectedDataAvailable: ProtectedDataCheck = {
#if canImport(UIKit)
        UIApplication.shared.isProtectedDataAvailable
#else
        true
#endif
    }

    private static func describe(_ error: any Error) -> String {
        let nsError = error as NSError
        return "\(nsError.domain) \(nsError.code)"
    }
}

/// Classifies token errors without exposing their messages.
nonisolated enum CatalogCredentialFailure {
#if canImport(FirebaseAuth)
    static let authErrorDomain = AuthErrors.domain
    /// The user no longer exists or its session is no longer valid.
    static let staleUserCodes = Set([
        AuthErrorCode.userDisabled, .userNotFound, .invalidUserToken, .userTokenExpired
    ].map(\.rawValue))
#else
    static let authErrorDomain = "FIRAuthErrorDomain"
    static let staleUserCodes: Set<Int> = [17005, 17011, 17017, 17021]
#endif

    /// Offline is the only token failure that fails the request; it surfaces as the
    /// callers' existing offline error.
    static func rethrowIfOffline(_ error: any Error) throws {
        if error is CancellationError { throw error }
        if isOffline(error) { throw URLError(.notConnectedToInternet) }
    }

    /// `URLError.notConnectedToInternet`, directly or anywhere in the `NSUnderlyingErrorKey`
    /// chain. Firebase Auth's `networkError` and App Check's `serverUnreachable` count only when
    /// they wrap it; a timeout or any other network failure sends the request without that token.
    static func isOffline(_ error: any Error, depth: Int = 0) -> Bool {
        if let urlError = error as? URLError { return urlError.code == .notConnectedToInternet }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain { return nsError.code == NSURLErrorNotConnectedToInternet }
        guard depth < 3, let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? any Error else { return false }
        return isOffline(underlying, depth: depth + 1)
    }

    /// The user no longer exists.
    static func isDeletedUser(_ error: any Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == authErrorDomain && nsError.code == FirebaseAuthCode.userNotFound
    }

    static func isStaleUser(_ error: any Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == authErrorDomain && staleUserCodes.contains(nsError.code)
    }
}

/// Waits for a token at most `limit`. The underlying Firebase calls can't be cancelled, so a
/// late answer is dropped instead of awaited.
nonisolated enum CatalogTokenDeadline {
    /// The operation's value, or nil if `limit` passed first.
    static func value<T: Sendable>(
        within limit: Duration,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T? {
        let race = DeadlineRace<T?>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.attach(continuation)
                let work = Task {
                    do {
                        race.finish(.success(try await operation()))
                    } catch {
                        race.finish(.failure(error))
                    }
                }
                let timer = Task {
                    try? await Task.sleep(for: limit)
                    race.finish(.success(nil))
                }
                race.track([work, timer])
            }
        } onCancel: {
            race.finish(.failure(CancellationError()))
        }
    }
}

/// The first of work, timer or cancellation wins; the rest are cancelled and ignored.
private nonisolated final class DeadlineRace<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var outcome: Result<Value, Error>?
    private var tasks: [Task<Void, Never>] = []

    func attach(_ continuation: CheckedContinuation<Value, Error>) {
        lock.lock()
        if let outcome {
            lock.unlock()
            continuation.resume(with: outcome)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func track(_ newTasks: [Task<Void, Never>]) {
        lock.lock()
        let finished = outcome != nil
        if !finished { tasks += newTasks }
        lock.unlock()
        if finished { newTasks.forEach { $0.cancel() } }
    }

    func finish(_ result: Result<Value, Error>) {
        lock.lock()
        guard outcome == nil else {
            lock.unlock()
            return
        }
        outcome = result
        let continuation = continuation
        self.continuation = nil
        let tasks = tasks
        self.tasks = []
        lock.unlock()
        continuation?.resume(with: result)
        tasks.forEach { $0.cancel() }
    }
}

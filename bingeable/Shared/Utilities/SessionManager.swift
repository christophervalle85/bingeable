import Foundation
import Combine
#if canImport(UIKit)
import UIKit
#endif
#if canImport(FirebaseAuth)
import FirebaseAuth
#endif

@MainActor
final class SessionManager: ObservableObject {
    enum AuthState: Equatable {
        case signedOut
        case guestLocal
        case signedIn(uid: String, email: String?)

        var libraryScopeIdentifier: String {
            switch self {
            case let .signedIn(uid, _):
                return uid
            case .guestLocal, .signedOut:
                return "guest"
            }
        }
    }

    enum AuthError: LocalizedError, Equatable {
        case invalidEmail
        /// Sign-in with an empty password.
        case missingPassword
        /// Sign-up with a password shorter than `minimumNewPasswordLength`.
        case passwordTooShort
        /// Firebase rejected the new password as too weak.
        case weakPassword
        case emailAlreadyInUse
        /// Wrong password, unknown account or invalid credential: one message for all three.
        case credentialsMismatch
        case userDisabled
        case tooManyRequests
        case network
        /// A password reset link was sent a moment ago.
        case resetCooldown
        case backendUnavailable
        case unknown

        var errorDescription: String? {
            switch self {
            case .invalidEmail:
                return "Enter a valid email address."
            case .missingPassword:
                return "Enter your password."
            case .passwordTooShort:
                return "Use at least \(SessionManager.minimumNewPasswordLength) characters for your password."
            case .weakPassword:
                return "That password is too easy to guess. Try a longer one."
            case .emailAlreadyInUse:
                return "An account already exists for that email."
            case .credentialsMismatch:
                return "That email and password don’t match."
            case .userDisabled:
                return "This account has been turned off."
            case .tooManyRequests:
                return "Too many tries. Wait a few minutes, then try again."
            case .network:
                return "You’re offline. Check your connection and try again."
            case .resetCooldown:
                return "A link was just sent. Wait a moment before sending another."
            case .backendUnavailable:
                return "Sign-in isn’t available right now."
            case .unknown:
                return "Something went wrong. Try again."
            }
        }
    }

    static let minimumNewPasswordLength = 8
    /// How long the reset button stays off after a reset email is requested.
    static let passwordResetCooldown: Duration = .seconds(30)
    /// Shown after any reset request that reached Firebase, whether or not the account exists.
    static let passwordResetSentMessage = "If an account exists for that email, a reset link is on its way."

    @Published private(set) var authState: AuthState = .signedOut

    var profileScopeIdentifier: String {
        switch authState {
        case let .signedIn(uid, email):
            return email ?? uid
        case .guestLocal:
            return "guest"
        case .signedOut:
            return "signed_out"
        }
    }

    private let defaults: UserDefaults
    private let authAdapter: any FirebaseAuthAdapting
    private var authStateListener: AuthStateListenerHandle?
    /// The signed-in, non-anonymous Firebase user. An anonymous user is a
    /// catalog identity only and is never stored here.
    private var remoteUser: AuthSessionUser?
    private var isGuestLocalEnabled: Bool
    /// Tail of the serial auth queue. Every operation that can change the
    /// Firebase user runs after the previous one finishes, so a late anonymous
    /// sign-in can never replace a real account.
    private var authOperationTail: Task<Void, Never>?
    /// Queued auth operations that have not finished. Zero means nothing can
    /// interleave with a synchronous auth change on the main actor.
    private var pendingAuthOperationCount = 0
    private let isProtectedDataAvailable: @MainActor () -> Bool
    /// Monotonic, so changing the device clock can't shorten or extend the backoff.
    private let now: @MainActor () -> ContinuousClock.Instant
    /// No anonymous sign-in is attempted before this instant (backoff after a failure).
    private var anonymousSignInBlockedUntil: ContinuousClock.Instant?
    /// The current backoff; zero after a success.
    private var anonymousSignInBackoff: Duration = .zero
    /// Whether this process has seen protected data available. Until then the
    /// real-account marker blocks anonymous sign-in.
    private var hasSeenProtectedData = false
    private var protectedDataObserver: AnyCancellable?
    /// No reset email is requested before this instant. Kept here, not in the sheet, so
    /// closing and reopening the sheet doesn't reset it.
    private var passwordResetBlockedUntil: ContinuousClock.Instant?
    /// True while a reset request is waiting on Firebase, however long it takes.
    private var isPasswordResetInFlight = false

    static let initialAnonymousSignInBackoff: Duration = .seconds(60)
    static let maxAnonymousSignInBackoff: Duration = .seconds(300)

    private enum Keys {
        static let guestLocalEnabled = "session.guestLocal.enabled"
        /// Set while a real (non-anonymous) account is believed to be signed in on this
        /// install. Not a secret. It blocks anonymous sign-in only until this process
        /// first sees protected data available: before first unlock Firebase can't read
        /// the keychain and reports no user even though a real account is stored.
        static let realAccountSignedIn = "session.realAccount.signedIn"
    }

    init(
        defaults: UserDefaults = .standard,
        authAdapter: (any FirebaseAuthAdapting)? = nil,
        isProtectedDataAvailable: @escaping @MainActor () -> Bool = SessionManager.deviceProtectedDataAvailable,
        now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.defaults = defaults
        self.isProtectedDataAvailable = isProtectedDataAvailable
        self.now = now
        if let authAdapter {
            self.authAdapter = authAdapter
        } else if AppConfiguration.isRunningInPreviewHost || AppConfiguration.isRunningUnderXCTest {
            self.authAdapter = DisabledFirebaseAuthAdapter()
        } else {
            self.authAdapter = FirebaseAuthAdapter()
        }
        self.isGuestLocalEnabled = defaults.bool(forKey: Keys.guestLocalEnabled)
        self.authState = isGuestLocalEnabled ? .guestLocal : .signedOut
        attachAuthListener()
        noteProtectedDataAvailability()
#if canImport(UIKit)
        protectedDataObserver = NotificationCenter.default
            .publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.noteProtectedDataAvailability() }
            }
#endif
    }

    /// Call when protected data may have become available (launch, scene active,
    /// `protectedDataDidBecomeAvailable`). The first time this process sees it
    /// available, a real-account marker with no Firebase user is cleared: Firebase
    /// has had its chance to load a stored account by then (`currentUser` reads
    /// wait for its queued keychain reload), so the account isn't on this device,
    /// for example after a device migration.
    func noteProtectedDataAvailability() {
        guard !hasSeenProtectedData, isProtectedDataAvailable() else { return }
        hasSeenProtectedData = true
        if authAdapter.currentUser() == nil {
            setRealAccountMarker(false)
        }
    }

    func enterGuestLocal() {
        isGuestLocalEnabled = true
        defaults.set(true, forKey: Keys.guestLocalEnabled)
        authState = .guestLocal
    }

    func continueAsGuest() {
        enterGuestLocal()
    }

    /// Leaves guest mode. Any anonymous Firebase session is kept: it is the
    /// install's catalog identity, not an account.
    func exitGuestLocal() {
        isGuestLocalEnabled = false
        defaults.set(false, forKey: Keys.guestLocalEnabled)
        updateAuthStateFromSources()
    }

    /// Makes sure Firebase has a user to issue catalog ID tokens for. Signs in
    /// anonymously only if there is no current user when this operation's turn
    /// comes in the serial auth queue. Never changes `authState` or the guest
    /// flag. Errors from the adapter are rethrown unmapped so callers can tell
    /// offline from unavailable.
    ///
    /// Does nothing (no error) while a real account is marked as signed in and
    /// this process hasn't yet seen protected data available, or while backing
    /// off after a failed anonymous sign-in.
    ///
    /// - Important: Call this only while protected data is available
    ///   (`UIApplication.shared.isProtectedDataAvailable`). Before first unlock
    ///   Firebase can report no user even though a real account is persisted
    ///   in the keychain; an anonymous sign-in then would replace that account.
    func ensureCatalogIdentity() async throws {
        try await performSerializedAuthOperation { [self] in
            noteProtectedDataAvailability()
            guard authAdapter.currentUser() == nil, !isRealAccountMarked else {
                return
            }
            try await signInAnonymouslyWithBackoff()
        }
    }

    /// The current Firebase user, real or anonymous, whose ID token catalog requests carry.
    func catalogIdentityUser() -> AuthSessionUser? {
        authAdapter.currentUser()
    }

    /// The current Firebase user's ID token, or nil when there is no user. Adapter errors
    /// are rethrown unmapped (see `CatalogCredentialFailure`).
    func catalogIDToken(forceRefresh: Bool) async throws -> String? {
        try await authAdapter.idToken(forceRefresh: forceRefresh)
    }

    /// Replaces an anonymous catalog identity that Firebase no longer accepts (anonymous
    /// accounts are cleaned up server-side after 30 days) with a new anonymous user.
    ///
    /// Runs in the serial auth queue. Does nothing unless the current user is still the
    /// anonymous user `uid` when its turn comes, so it never signs out or replaces a real
    /// account. Never changes `authState` or the guest flag. Adapter errors are rethrown
    /// unmapped.
    ///
    /// - Important: Like `ensureCatalogIdentity()`, call this only while protected data is
    ///   available.
    func replaceStaleAnonymousIdentity(uid: String) async throws {
        try await performSerializedAuthOperation { [self] in
            guard let current = authAdapter.currentUser(), current.isAnonymous, current.uid == uid,
                  !isAnonymousSignInBackingOff
            else {
                return
            }
            try authAdapter.signOut()
            try await signInAnonymouslyWithBackoff()
        }
    }

    private var isRealAccountMarked: Bool {
        defaults.bool(forKey: Keys.realAccountSignedIn)
    }

    private func setRealAccountMarker(_ value: Bool) {
        defaults.set(value, forKey: Keys.realAccountSignedIn)
    }

    private var isAnonymousSignInBackingOff: Bool {
        guard let anonymousSignInBlockedUntil else { return false }
        return now() < anonymousSignInBlockedUntil
    }

    /// Signs in anonymously unless backing off. A failure that isn't offline blocks further
    /// attempts for 60 s, doubling up to 5 min; a success resets the backoff.
    private func signInAnonymouslyWithBackoff() async throws {
        guard !isAnonymousSignInBackingOff else { return }
        do {
            try await authAdapter.signInAnonymously()
            anonymousSignInBackoff = .zero
            anonymousSignInBlockedUntil = nil
        } catch {
            if !(error is CancellationError), !CatalogCredentialFailure.isOffline(error) {
                anonymousSignInBackoff = anonymousSignInBackoff == .zero
                    ? Self.initialAnonymousSignInBackoff
                    : min(anonymousSignInBackoff * 2, Self.maxAnonymousSignInBackoff)
                anonymousSignInBlockedUntil = now() + anonymousSignInBackoff
            }
            throw error
        }
    }

    /// Signs in with email. Waits for any pending anonymous sign-in, then
    /// replaces the anonymous user if there is one (no account linking).
    func signIn(email: String, password: String) async throws {
        let normalizedEmail = try validateEmail(email)
        guard !password.isEmpty else { throw AuthError.missingPassword }

        try await performSerializedAuthOperation { [self] in
            clearGuestLocalFlag()
            do {
                try await authAdapter.signIn(email: normalizedEmail, password: password)
            } catch {
                throw mapAuthError(error)
            }
            markRealAccountIfCurrent()
        }
    }

    /// Creates an email account. Waits for any pending anonymous sign-in, then
    /// replaces the anonymous user if there is one (no account linking).
    func signUp(email: String, password: String) async throws {
        let normalizedEmail = try validateEmail(email)
        guard password.count >= Self.minimumNewPasswordLength else { throw AuthError.passwordTooShort }

        try await performSerializedAuthOperation { [self] in
            clearGuestLocalFlag()
            do {
                try await authAdapter.signUp(email: normalizedEmail, password: password)
            } catch {
                throw mapAuthError(error)
            }
            markRealAccountIfCurrent()
        }
    }

    /// Time left before another reset email can be requested, or nil when one can be.
    var passwordResetCooldownRemaining: Duration? {
        if isPasswordResetInFlight { return Self.passwordResetCooldown }
        guard let passwordResetBlockedUntil else { return nil }
        let remaining = passwordResetBlockedUntil - now()
        return remaining > .zero ? remaining : nil
    }

    /// Asks Firebase to email a password reset link.
    ///
    /// Returns normally whenever the request reached Firebase, including when no account
    /// uses the address, so callers show `passwordResetSentMessage` either way. Throws
    /// `.invalidEmail` for a malformed address (Firebase isn't called), `.network` when
    /// offline, `.backendUnavailable` when the request couldn't be made, and `.resetCooldown`
    /// while a request is in flight or within `passwordResetCooldown` of the last one.
    ///
    /// Doesn't change the signed-in user, guest mode or `authState`, so it doesn't wait in
    /// the auth queue.
    func sendPasswordReset(email: String) async throws {
        let normalizedEmail = try validateEmail(email)
        guard passwordResetCooldownRemaining == nil else { throw AuthError.resetCooldown }
        isPasswordResetInFlight = true
        defer { isPasswordResetInFlight = false }
        do {
            try await authAdapter.sendPasswordReset(email: normalizedEmail)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            switch mapAuthError(error) {
            case .network:
                throw AuthError.network
            case .invalidEmail:
                throw AuthError.invalidEmail
            case .backendUnavailable:
                throw AuthError.backendUnavailable
            default:
                break
            }
        }
        passwordResetBlockedUntil = now() + Self.passwordResetCooldown
    }

    /// Signs out a real account. In guest mode this only leaves guest mode and
    /// keeps the anonymous Firebase session. When signed out, it does nothing.
    ///
    /// The Firebase sign-out goes through the serial auth queue. When the queue
    /// is idle it runs before this call first suspends. When another auth
    /// operation is still running, it is queued behind it and this call waits
    /// for it. Either way a failure is thrown to the caller and leaves the
    /// account signed in.
    func signOut() async throws {
        if authState == .guestLocal {
            exitGuestLocal()
            return
        }

        guard case .signedIn = authState else {
            return
        }

        if pendingAuthOperationCount == 0 {
            try signOutRealAccount()
            return
        }

        try await performSerializedAuthOperation { [self] in
            try signOutRealAccount()
        }
    }

    /// Signs out the current Firebase user only if it is a real account, so a
    /// queued sign-out never removes an anonymous catalog identity.
    private func signOutRealAccount() throws {
        guard let current = authAdapter.currentUser(), !current.isAnonymous else {
            return
        }

        do {
            try authAdapter.signOut()
        } catch {
            throw mapAuthError(error)
        }
        setRealAccountMarker(false)
    }

    private func markRealAccountIfCurrent() {
        if let current = authAdapter.currentUser(), !current.isAnonymous {
            setRealAccountMarker(true)
        }
    }

    private func clearGuestLocalFlag() {
        isGuestLocalEnabled = false
        defaults.set(false, forKey: Keys.guestLocalEnabled)
    }

    /// Runs `operation` after every previously queued auth operation has
    /// finished, whether it succeeded or failed. Ordering is fixed when this
    /// is called, because the queue is only touched on the main actor.
    private func performSerializedAuthOperation(
        _ operation: @escaping @MainActor () async throws -> Void
    ) async throws {
        try await enqueueAuthOperation(operation).value
    }

    private func enqueueAuthOperation(
        _ operation: @escaping @MainActor () async throws -> Void
    ) -> Task<Void, Error> {
        let previous = authOperationTail
        pendingAuthOperationCount += 1
        let current = Task { @MainActor in
            // Reaches zero before anyone awaiting this task resumes, so an
            // idle signOut() right after it takes the immediate path.
            defer { pendingAuthOperationCount -= 1 }
            await previous?.value
            try await operation()
        }
        authOperationTail = Task { @MainActor in
            _ = await current.result
        }
        return current
    }

    private func attachAuthListener() {
        authStateListener?.cancel()
        authStateListener = authAdapter.listenAuthState { [weak self] user in
            guard let self else { return }

            Task { @MainActor in
                self.handleRemoteAuthStateChange(user)
            }
        }

        handleRemoteAuthStateChange(authAdapter.currentUser())
    }

    private func handleRemoteAuthStateChange(_ user: AuthSessionUser?) {
        if let user, user.isAnonymous {
            // A delayed anonymous event must not undo a real account that is
            // already current.
            if let current = authAdapter.currentUser(), !current.isAnonymous {
                return
            }
            // Anonymous users are a catalog identity only: keep the guest flag
            // and stay .guestLocal or .signedOut.
            remoteUser = nil
            updateAuthStateFromSources()
            return
        }

        // A reordered real-user event must not show an account Firebase no
        // longer holds.
        if let user, authAdapter.currentUser()?.uid != user.uid {
            return
        }

        // A delayed sign-out event must not hide a real account that is
        // current again (sign out, then sign in).
        if user == nil, let current = authAdapter.currentUser(), !current.isAnonymous {
            return
        }

        if user != nil {
            setRealAccountMarker(true)
        } else if remoteUser != nil {
            // A real account this process saw is gone (for example Firebase signed out a
            // deleted or disabled account), whatever the protected-data state. A nil at
            // launch, when no real user was seen, is handled by
            // noteProtectedDataAvailability() instead.
            setRealAccountMarker(false)
        }

        remoteUser = user

        if user != nil, isGuestLocalEnabled {
            isGuestLocalEnabled = false
            defaults.set(false, forKey: Keys.guestLocalEnabled)
        }

        updateAuthStateFromSources()
    }

    private func updateAuthStateFromSources() {
        if let user = remoteUser {
            authState = .signedIn(uid: user.uid, email: user.email)
            return
        }

        if isGuestLocalEnabled {
            authState = .guestLocal
            return
        }

        authState = .signedOut
    }

    nonisolated static let deviceProtectedDataAvailable: @MainActor () -> Bool = {
#if canImport(UIKit)
        UIApplication.shared.isProtectedDataAvailable
#else
        true
#endif
    }

    private func validateEmail(_ input: String) throws -> String {
        let normalized = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalized.contains("@"), normalized.contains(".") else {
            throw AuthError.invalidEmail
        }
        return normalized
    }

    func mapAuthError(_ error: Error) -> AuthError {
        if error is FirebaseAuthAdapterError {
            return .backendUnavailable
        }
        if CatalogCredentialFailure.isOffline(error) {
            return .network
        }

        let nsError = error as NSError
        guard nsError.domain == CatalogCredentialFailure.authErrorDomain else {
            return .unknown
        }
        switch nsError.code {
        case FirebaseAuthCode.invalidEmail:
            return .invalidEmail
        case FirebaseAuthCode.emailAlreadyInUse:
            return .emailAlreadyInUse
        case FirebaseAuthCode.userNotFound, FirebaseAuthCode.wrongPassword, FirebaseAuthCode.invalidCredential:
            return .credentialsMismatch
        case FirebaseAuthCode.weakPassword:
            return .weakPassword
        case FirebaseAuthCode.userDisabled:
            return .userDisabled
        case FirebaseAuthCode.tooManyRequests:
            return .tooManyRequests
        case FirebaseAuthCode.networkError:
            return .network
        default:
            return .unknown
        }
    }
}

/// Firebase Auth error codes the session maps to its own messages.
enum FirebaseAuthCode {
#if canImport(FirebaseAuth)
    static let invalidCredential = AuthErrorCode.invalidCredential.rawValue
    static let userDisabled = AuthErrorCode.userDisabled.rawValue
    static let emailAlreadyInUse = AuthErrorCode.emailAlreadyInUse.rawValue
    static let invalidEmail = AuthErrorCode.invalidEmail.rawValue
    static let wrongPassword = AuthErrorCode.wrongPassword.rawValue
    static let tooManyRequests = AuthErrorCode.tooManyRequests.rawValue
    static let userNotFound = AuthErrorCode.userNotFound.rawValue
    static let networkError = AuthErrorCode.networkError.rawValue
    static let weakPassword = AuthErrorCode.weakPassword.rawValue
#else
    static let invalidCredential = 17004
    static let userDisabled = 17005
    static let emailAlreadyInUse = 17007
    static let invalidEmail = 17008
    static let wrongPassword = 17009
    static let tooManyRequests = 17010
    static let userNotFound = 17011
    static let networkError = 17020
    static let weakPassword = 17026
#endif
}

private struct DisabledFirebaseAuthAdapter: FirebaseAuthAdapting {
    func currentUser() -> AuthSessionUser? {
        nil
    }

    func listenAuthState(_ handler: @escaping @Sendable (AuthSessionUser?) -> Void) -> AuthStateListenerHandle {
        handler(nil)
        return AuthStateListenerHandle {}
    }

    func signIn(email _: String, password _: String) async throws {
        throw FirebaseAuthAdapterError.unavailable
    }

    func signUp(email _: String, password _: String) async throws {
        throw FirebaseAuthAdapterError.unavailable
    }

    func signInAnonymously() async throws {
        throw FirebaseAuthAdapterError.unavailable
    }

    func idToken(forceRefresh _: Bool) async throws -> String? {
        nil
    }

    func signOut() throws {}

    func sendPasswordReset(email _: String) async throws {}
}

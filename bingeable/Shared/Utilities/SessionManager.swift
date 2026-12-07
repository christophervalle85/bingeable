import Foundation
import Combine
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

    enum AuthError: LocalizedError {
        case invalidEmail
        case invalidPassword
        case emailAlreadyInUse
        case accountNotFound
        case wrongPassword
        case backendUnavailable
        case unknown

        var errorDescription: String? {
            switch self {
            case .invalidEmail:
                return "Enter a valid email address."
            case .invalidPassword:
                return "Password must have at least 6 characters."
            case .emailAlreadyInUse:
                return "An account already exists for that email."
            case .accountNotFound:
                return "No account found for that email."
            case .wrongPassword:
                return "The password is incorrect."
            case .backendUnavailable:
                return "Authentication service is unavailable."
            case .unknown:
                return "Authentication failed. Please try again."
            }
        }
    }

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

    private enum Keys {
        static let guestLocalEnabled = "session.guestLocal.enabled"
    }

    init(
        defaults: UserDefaults = .standard,
        authAdapter: (any FirebaseAuthAdapting)? = nil
    ) {
        self.defaults = defaults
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
    /// - Important: Call this only while protected data is available
    ///   (`UIApplication.shared.isProtectedDataAvailable`). Before first unlock
    ///   Firebase can report no user even though a real account is persisted
    ///   in the keychain; an anonymous sign-in then would replace that account.
    func ensureCatalogIdentity() async throws {
        try await performSerializedAuthOperation { [authAdapter] in
            guard authAdapter.currentUser() == nil else {
                return
            }
            try await authAdapter.signInAnonymously()
        }
    }

    /// Signs in with email. Waits for any pending anonymous sign-in, then
    /// replaces the anonymous user if there is one (no account linking).
    func signIn(email: String, password: String) async throws {
        let normalizedEmail = try validateEmail(email)
        let password = try validatePassword(password)

        try await performSerializedAuthOperation { [self] in
            clearGuestLocalFlag()
            do {
                try await authAdapter.signIn(email: normalizedEmail, password: password)
            } catch {
                throw mapAuthError(error)
            }
        }
    }

    /// Creates an email account. Waits for any pending anonymous sign-in, then
    /// replaces the anonymous user if there is one (no account linking).
    func signUp(email: String, password: String) async throws {
        let normalizedEmail = try validateEmail(email)
        let password = try validatePassword(password)

        try await performSerializedAuthOperation { [self] in
            clearGuestLocalFlag()
            do {
                try await authAdapter.signUp(email: normalizedEmail, password: password)
            } catch {
                throw mapAuthError(error)
            }
        }
    }

    /// Signs out a real account. In guest mode this only leaves guest mode and
    /// keeps the anonymous Firebase session. When signed out, it does nothing.
    ///
    /// The Firebase sign-out goes through the serial auth queue. When the queue
    /// is idle it runs now and errors are thrown to the caller. When another
    /// auth operation is still running, it is queued behind it and this call
    /// returns at once; a failure then leaves the account signed in, which the
    /// UI shows through `authState`.
    func signOut() throws {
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

        _ = enqueueAuthOperation { [self] in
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

    private func validateEmail(_ input: String) throws -> String {
        let normalized = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalized.contains("@"), normalized.contains(".") else {
            throw AuthError.invalidEmail
        }
        return normalized
    }

    private func validatePassword(_ input: String) throws -> String {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 6 else {
            throw AuthError.invalidPassword
        }
        return trimmed
    }

    private func mapAuthError(_ error: Error) -> AuthError {
        if error is FirebaseAuthAdapterError {
            return .backendUnavailable
        }

#if canImport(FirebaseAuth)
        let nsError = error as NSError
        guard let code = AuthErrorCode(rawValue: nsError.code) else {
            return .unknown
        }

        switch code {
        case .invalidEmail:
            return .invalidEmail
        case .emailAlreadyInUse:
            return .emailAlreadyInUse
        case .userNotFound:
            return .accountNotFound
        case .wrongPassword, .invalidCredential:
            return .wrongPassword
        default:
            return .unknown
        }
#else
        return .unknown
#endif
    }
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

    func signOut() throws {}
}

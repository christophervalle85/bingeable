import Foundation

struct AuthSessionUser: Equatable, Sendable {
    let uid: String
    let email: String?
    /// True for a Firebase anonymous account. The app uses one only as a
    /// catalog identity; it never counts as a signed-in account.
    let isAnonymous: Bool
    /// Whether someone has shown that they receive email at the address. As of the sign-in or the
    /// last `reloadUser()`.
    let isEmailConfirmed: Bool

    nonisolated init(uid: String, email: String?, isAnonymous: Bool = false, isEmailConfirmed: Bool = false) {
        self.uid = uid
        self.email = email
        self.isAnonymous = isAnonymous
        self.isEmailConfirmed = isEmailConfirmed
    }
}

final class AuthStateListenerHandle {
    private let cancelClosure: () -> Void
    private var isCancelled = false

    init(cancelClosure: @escaping () -> Void) {
        self.cancelClosure = cancelClosure
    }

    func cancel() {
        guard !isCancelled else {
            return
        }

        isCancelled = true
        cancelClosure()
    }

    deinit {
        cancel()
    }
}

protocol FirebaseAuthAdapting {
    func currentUser() -> AuthSessionUser?
    func listenAuthState(_ handler: @escaping @Sendable (AuthSessionUser?) -> Void) -> AuthStateListenerHandle
    func signIn(email: String, password: String) async throws
    func signUp(email: String, password: String) async throws
    /// Signs in with a new Firebase anonymous account. Callers must only use
    /// this when there is no current user; `SessionManager.ensureCatalogIdentity()`
    /// enforces that.
    func signInAnonymously() async throws
    /// The current user's ID token, or nil when there is no user. Errors are the SDK's own,
    /// unmapped, so callers can tell offline and deleted users apart.
    func idToken(forceRefresh: Bool) async throws -> String?
    /// Asks the server for a token with the sign-in that account `uid` had when Firebase signed it
    /// out, which can say why it did. Works once for each sign-out, and never after `signOut()`.
    /// Returns nil when there is nothing to ask with. Errors are the SDK's own, unmapped.
    func idTokenAfterSignOut(uid: String) async throws -> String?
    /// Asks the server for the current user's address and whether it's confirmed. `currentUser()`
    /// has the answer afterwards; no auth event is sent. Errors are the SDK's own, unmapped.
    func reloadUser() async throws
    func signOut() throws
    /// Asks Firebase to email a password reset link. Errors are the SDK's own, unmapped.
    func sendPasswordReset(email: String) async throws
}

enum FirebaseAuthAdapterError: LocalizedError {
    case unavailable

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Firebase Auth is unavailable. Add FirebaseAuth via Swift Package Manager and configure GoogleService-Info.plist."
        }
    }
}

#if canImport(FirebaseAuth)
import FirebaseAuth

struct FirebaseAuthAdapter: FirebaseAuthAdapting {
    /// The last real user seen, kept because Firebase drops its own reference on signing out.
    private final class LastUser {
        var user: User?
    }

    private let lastUser = LastUser()

    init() {
#if DEBUG
        if AppConfiguration.firebaseAuthUseEmulator, FirebaseBootstrap.isConfigured {
            Auth.auth().useEmulator(
                withHost: AppConfiguration.firebaseAuthEmulatorHost,
                port: AppConfiguration.firebaseAuthEmulatorPort
            )
        }
#endif
    }

    func currentUser() -> AuthSessionUser? {
        guard FirebaseBootstrap.isConfigured else {
            return nil
        }
        let user = Auth.auth().currentUser
        remember(user)
        return map(user: user)
    }

    func listenAuthState(_ handler: @escaping @Sendable (AuthSessionUser?) -> Void) -> AuthStateListenerHandle {
        guard FirebaseBootstrap.isConfigured else {
            handler(nil)
            return AuthStateListenerHandle {}
        }

        let listener = Auth.auth().addStateDidChangeListener { _, user in
            remember(user)
            handler(map(user: user))
        }

        return AuthStateListenerHandle {
            Auth.auth().removeStateDidChangeListener(listener)
        }
    }

    func signIn(email: String, password: String) async throws {
        guard FirebaseBootstrap.isConfigured else {
            throw FirebaseAuthAdapterError.unavailable
        }
        _ = try await Auth.auth().signIn(withEmail: email, password: password)
    }

    func signUp(email: String, password: String) async throws {
        guard FirebaseBootstrap.isConfigured else {
            throw FirebaseAuthAdapterError.unavailable
        }
        _ = try await Auth.auth().createUser(withEmail: email, password: password)
    }

    func signInAnonymously() async throws {
        guard FirebaseBootstrap.isConfigured else {
            throw FirebaseAuthAdapterError.unavailable
        }
        _ = try await Auth.auth().signInAnonymously()
    }

    func idToken(forceRefresh: Bool) async throws -> String? {
        guard FirebaseBootstrap.isConfigured, let user = Auth.auth().currentUser else {
            return nil
        }
        return try await user.getIDToken(forcingRefresh: forceRefresh)
    }

    func idTokenAfterSignOut(uid: String) async throws -> String? {
        guard let user = lastUser.user, user.uid == uid, Auth.auth().currentUser?.uid != uid else { return nil }
        lastUser.user = nil
        // For a user that isn't current the SDK stores nothing, and signs nobody out unless the
        // same account has signed in again meanwhile.
        return try await user.getIDToken(forcingRefresh: true)
    }

    func reloadUser() async throws {
        guard FirebaseBootstrap.isConfigured, let user = Auth.auth().currentUser else { return }
        try await user.reload()
    }

    func signOut() throws {
        guard FirebaseBootstrap.isConfigured else {
            return
        }
        try Auth.auth().signOut()
        lastUser.user = nil
    }

    func sendPasswordReset(email: String) async throws {
        guard FirebaseBootstrap.isConfigured else {
            throw FirebaseAuthAdapterError.unavailable
        }
        try await Auth.auth().sendPasswordReset(withEmail: email)
    }

    private func remember(_ user: User?) {
        if let user, !user.isAnonymous { lastUser.user = user }
    }

    private func map(user: User?) -> AuthSessionUser? {
        guard let user else {
            return nil
        }

        return AuthSessionUser(
            uid: user.uid, email: user.email, isAnonymous: user.isAnonymous, isEmailConfirmed: user.isEmailVerified
        )
    }

}
#else
struct FirebaseAuthAdapter: FirebaseAuthAdapting {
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

    func idTokenAfterSignOut(uid _: String) async throws -> String? {
        nil
    }

    func reloadUser() async throws {}

    func signOut() throws {}

    func sendPasswordReset(email _: String) async throws {
        throw FirebaseAuthAdapterError.unavailable
    }
}
#endif

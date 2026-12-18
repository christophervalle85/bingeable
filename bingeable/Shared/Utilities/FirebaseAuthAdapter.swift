import Foundation

struct AuthSessionUser: Equatable, Sendable {
    let uid: String
    let email: String?
    /// True for a Firebase anonymous account. The app uses one only as a
    /// catalog identity; it never counts as a signed-in account.
    let isAnonymous: Bool

    nonisolated init(uid: String, email: String?, isAnonymous: Bool = false) {
        self.uid = uid
        self.email = email
        self.isAnonymous = isAnonymous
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
        return map(user: Auth.auth().currentUser)
    }

    func listenAuthState(_ handler: @escaping @Sendable (AuthSessionUser?) -> Void) -> AuthStateListenerHandle {
        guard FirebaseBootstrap.isConfigured else {
            handler(nil)
            return AuthStateListenerHandle {}
        }

        let listener = Auth.auth().addStateDidChangeListener { _, user in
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

    func signOut() throws {
        guard FirebaseBootstrap.isConfigured else {
            return
        }
        try Auth.auth().signOut()
    }

    func sendPasswordReset(email: String) async throws {
        guard FirebaseBootstrap.isConfigured else {
            throw FirebaseAuthAdapterError.unavailable
        }
        try await Auth.auth().sendPasswordReset(withEmail: email)
    }

    private func map(user: User?) -> AuthSessionUser? {
        guard let user else {
            return nil
        }

        return AuthSessionUser(uid: user.uid, email: user.email, isAnonymous: user.isAnonymous)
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

    func signOut() throws {}

    func sendPasswordReset(email _: String) async throws {
        throw FirebaseAuthAdapterError.unavailable
    }
}
#endif

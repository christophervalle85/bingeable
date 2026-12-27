#if DEBUG
import Foundation

/// Stands in for the reset service and Firebase sign-in during UI tests, so no request leaves
/// the device. Chosen with `UI_TEST_PASSWORD_RESET`, a comma-separated list of:
/// - `signedIn`: start with an account signed in
/// - `unavailable`: codes can't be sent
/// - `resendFails`: a new code can't be sent, though the first one was
/// - `shortResend`: a new code can be requested after 3 seconds instead of 60
/// - `signInFails`: the first sign-in with the new password fails
///
/// The right code is `12345678` and `00000000` has expired. Any other code is wrong, and the
/// fifth wrong one ends the reset.
struct PasswordResetUITestScript {
    static let environmentKey = "UI_TEST_PASSWORD_RESET"

    let options: Set<String>

    init?(environment: [String: String]) {
        guard environment["UI_TEST_USE_FIXTURE_REPOSITORY"] == "1",
              let value = environment[Self.environmentKey] else { return nil }
        options = Set(value.split(separator: ",").map(String.init))
    }

    func makeClient() -> any PasswordResetServing {
        UITestPasswordResetService(
            isAvailable: !options.contains("unavailable"),
            canResend: !options.contains("resendFails"),
            resendIn: options.contains("shortResend") ? 3 : 60
        )
    }

    func makeAuthAdapter() -> any FirebaseAuthAdapting {
        UITestAuthAdapter(
            startsSignedIn: options.contains("signedIn"), failsFirstSignIn: options.contains("signInFails")
        )
    }
}

private actor UITestPasswordResetService: PasswordResetServing {
    private let isAvailable: Bool
    private let canResend: Bool
    private let resendIn: TimeInterval
    private var triesLeft = 5

    init(isAvailable: Bool, canResend: Bool, resendIn: TimeInterval) {
        self.canResend = canResend
        self.isAvailable = isAvailable
        self.resendIn = resendIn
    }

    func requestCode(for _: PasswordResetRecipient) async throws -> PasswordResetChallenge {
        guard isAvailable else { throw PasswordResetError.unavailable }
        triesLeft = 5
        return PasswordResetChallenge(id: "ui-test", expiresIn: 600, resendIn: resendIn)
    }

    func resendCode(challengeID _: String) async throws -> PasswordResetChallenge {
        guard canResend else { throw PasswordResetError.unavailable }
        return PasswordResetChallenge(id: "ui-test", expiresIn: 600, resendIn: 60)
    }

    func verifyCode(_ code: String, challengeID _: String) async throws -> PasswordResetTicket {
        switch code {
        case "12345678": return PasswordResetTicket(value: "ui-test", expiresIn: 300)
        case "00000000": throw PasswordResetError.expired
        default:
            triesLeft -= 1
            throw triesLeft > 0 ? PasswordResetError.wrongCode(attemptsLeft: triesLeft) : .tooManyTries
        }
    }

    func complete(challengeID _: String, ticket _: String, newPassword _: String) async throws {}
}

/// Firebase sign-in for a UI test. Any email and password are accepted, except that
/// `taken@example.com` already has an account.
final class UITestAuthAdapter: FirebaseAuthAdapting {
    private var user: AuthSessionUser?
    private var failsNextSignIn: Bool
    private var failsNextTokenRefresh: Bool
    private var listeners: [UUID: @Sendable (AuthSessionUser?) -> Void] = [:]

    init(startsSignedIn: Bool, failsFirstSignIn: Bool = false, failsFirstTokenRefresh: Bool = false) {
        user = startsSignedIn ? AuthSessionUser(uid: "ui-test", email: "viewer@example.com") : nil
        failsNextSignIn = failsFirstSignIn
        failsNextTokenRefresh = failsFirstTokenRefresh
    }

    func currentUser() -> AuthSessionUser? { user }

    func listenAuthState(_ handler: @escaping @Sendable (AuthSessionUser?) -> Void) -> AuthStateListenerHandle {
        let id = UUID()
        listeners[id] = handler
        handler(user)
        return AuthStateListenerHandle { [weak self] in self?.listeners[id] = nil }
    }

    func signIn(email: String, password _: String) async throws {
        if failsNextSignIn {
            failsNextSignIn = false
            throw URLError(.notConnectedToInternet)
        }
        setUser(AuthSessionUser(uid: "ui-test", email: email))
    }

    func signUp(email: String, password _: String) async throws {
        if email == "taken@example.com" {
            throw NSError(domain: "FIRAuthErrorDomain", code: FirebaseAuthCode.emailAlreadyInUse)
        }
        setUser(AuthSessionUser(uid: "ui-test", email: email))
    }

    func signInAnonymously() async throws { throw FirebaseAuthAdapterError.unavailable }
    func idToken(forceRefresh: Bool) async throws -> String? {
        if forceRefresh, failsNextTokenRefresh {
            failsNextTokenRefresh = false
            throw URLError(.notConnectedToInternet)
        }
        return user.map { _ in "ui-test" }
    }
    func idTokenAfterSignOut(uid _: String) async throws -> String? { nil }
    func reloadUser() async throws {}
    func signOut() throws { setUser(nil) }
    func sendPasswordReset(email _: String) async throws {}

    private func setUser(_ user: AuthSessionUser?) {
        self.user = user
        listeners.values.forEach { $0(user) }
    }
}
#endif

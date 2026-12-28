import Foundation
import Testing
@testable import bingeable

/// Sign-in messages, password rules and password reset.
@MainActor
struct SessionManagerPasswordTests {

    // MARK: - Error messages

    @Test(
        "Wrong password, unknown account and invalid credential show one message",
        arguments: [FirebaseAuthCode.wrongPassword, FirebaseAuthCode.userNotFound, FirebaseAuthCode.invalidCredential]
    )
    func signInFailuresShareOneMessage(code: Int) async throws {
        let auth = FakeAuthAdapter()
        auth.emailAuthError = firebaseError(code)
        let session = makeSession(auth)

        let error = await #expect(throws: SessionManager.AuthError.self) {
            try await session.signIn(email: "viewer@example.com", password: "secret1")
        }
        #expect(error == .credentialsMismatch)
        #expect(error?.localizedDescription == "That email and password don\u{2019}t match.")
    }

    @Test(
        "Firebase errors map to their own plain messages",
        arguments: [
            (FirebaseAuthCode.tooManyRequests, SessionManager.AuthError.tooManyRequests),
            (FirebaseAuthCode.networkError, .network),
            (FirebaseAuthCode.weakPassword, .weakPassword),
            (FirebaseAuthCode.userDisabled, .userDisabled),
            (FirebaseAuthCode.emailAlreadyInUse, .emailAlreadyInUse),
            (FirebaseAuthCode.invalidEmail, .invalidEmail),
            (17999, .unknown)
        ]
    )
    func firebaseErrorsMap(code: Int, expected: SessionManager.AuthError) {
        let session = makeSession(FakeAuthAdapter())
        #expect(session.mapAuthError(firebaseError(code)) == expected)
    }

    @Test("An offline error and an error from another domain map to network and unknown")
    func nonFirebaseErrorsMap() {
        let session = makeSession(FakeAuthAdapter())
        #expect(session.mapAuthError(URLError(.notConnectedToInternet)) == .network)
        #expect(session.mapAuthError(NSError(domain: "OtherDomain", code: FirebaseAuthCode.wrongPassword)) == .unknown)
        #expect(session.mapAuthError(FirebaseAuthAdapterError.unavailable) == .backendUnavailable)
    }

    @Test("Create account keeps the already-exists message")
    func signUpKeepsAlreadyExists() async {
        let auth = FakeAuthAdapter()
        auth.emailAuthError = firebaseError(FirebaseAuthCode.emailAlreadyInUse)
        let session = makeSession(auth)

        await #expect(throws: SessionManager.AuthError.emailAlreadyInUse) {
            try await session.signUp(email: "viewer@example.com", password: "long enough")
        }
    }

    // MARK: - Password rules

    @Test("Passwords reach Firebase exactly as typed, spaces included")
    func passwordsAreNotTrimmed() async throws {
        let auth = FakeAuthAdapter()
        let session = makeSession(auth)

        try await session.signIn(email: "viewer@example.com", password: " pass word ")
        try await session.signOut()
        try await session.signUp(email: "new@example.com", password: "  spaced out  ")

        #expect(auth.receivedPasswords == [" pass word ", "  spaced out  "])
    }

    @Test("Create account needs at least 8 characters")
    func signUpMinimumLength() async throws {
        let auth = FakeAuthAdapter()
        let session = makeSession(auth)

        await #expect(throws: SessionManager.AuthError.passwordTooShort) {
            try await session.signUp(email: "new@example.com", password: "1234567")
        }
        #expect(auth.receivedPasswords.isEmpty)

        try await session.signUp(email: "new@example.com", password: "12345678")
        #expect(auth.receivedPasswords == ["12345678"])
    }

    @Test("Sign in only needs a password, so older short passwords still work")
    func signInNeedsNonEmptyPassword() async throws {
        let auth = FakeAuthAdapter()
        let session = makeSession(auth)

        await #expect(throws: SessionManager.AuthError.missingPassword) {
            try await session.signIn(email: "viewer@example.com", password: "")
        }
        #expect(auth.receivedPasswords.isEmpty)

        try await session.signIn(email: "viewer@example.com", password: "abc123")
        #expect(auth.receivedPasswords == ["abc123"])
    }

    // MARK: - Password reset

    @Test(
        "A reset that reaches Firebase ends the same way whether or not the account exists",
        arguments: [nil, FirebaseAuthCode.userNotFound, FirebaseAuthCode.tooManyRequests, 17999]
    )
    func resetOutcomesAreNeutral(code: Int?) async throws {
        let auth = FakeAuthAdapter()
        auth.passwordResetError = code.map(firebaseError)
        let session = makeSession(auth)

        try await session.sendPasswordReset(email: "  Viewer@Example.com ")

        #expect(auth.passwordResetEmails == ["viewer@example.com"])
        #expect(session.passwordResetCooldownRemaining != nil)
    }

    @Test("Offline, a reset reports the network and can be retried at once")
    func resetOffline() async throws {
        let auth = FakeAuthAdapter()
        auth.passwordResetError = NSError(
            domain: "FIRAuthErrorDomain", code: FirebaseAuthCode.networkError,
            userInfo: [NSUnderlyingErrorKey: URLError(.notConnectedToInternet)]
        )
        let session = makeSession(auth)

        await #expect(throws: SessionManager.AuthError.network) {
            try await session.sendPasswordReset(email: "viewer@example.com")
        }
        #expect(session.passwordResetCooldownRemaining == nil)

        auth.passwordResetError = nil
        try await session.sendPasswordReset(email: "viewer@example.com")
        #expect(auth.passwordResetEmails.count == 2)
    }

    @Test("A reset that couldn't reach Firebase says so and can be retried at once")
    func resetBackendUnavailable() async throws {
        let auth = FakeAuthAdapter()
        auth.passwordResetError = FirebaseAuthAdapterError.unavailable
        let session = makeSession(auth)

        await #expect(throws: SessionManager.AuthError.backendUnavailable) {
            try await session.sendPasswordReset(email: "viewer@example.com")
        }
        #expect(session.passwordResetCooldownRemaining == nil)
    }

    @Test("A slow reset still blocks another request after 30 s, until it finishes")
    func resetInFlightBlocksPastCooldown() async throws {
        let auth = FakeAuthAdapter()
        auth.holdsPasswordReset = true
        let clock = SessionTestClock()
        let session = makeSession(auth, clock: clock)

        let first = Task { try await session.sendPasswordReset(email: "viewer@example.com") }
        while auth.passwordResetEmails.isEmpty { await Task.yield() }

        clock.advance(45)
        #expect(session.passwordResetCooldownRemaining != nil)
        await #expect(throws: SessionManager.AuthError.resetCooldown) {
            try await session.sendPasswordReset(email: "viewer@example.com")
        }
        #expect(auth.passwordResetEmails.count == 1)

        auth.releasePasswordReset()
        try await first.value
        #expect(session.passwordResetCooldownRemaining == .seconds(30))
    }

    @Test("A malformed email is rejected before Firebase is asked", arguments: ["", "viewer", "viewer@example", "   "])
    func resetRejectsMalformedEmail(email: String) async {
        let auth = FakeAuthAdapter()
        let session = makeSession(auth)

        await #expect(throws: SessionManager.AuthError.invalidEmail) {
            try await session.sendPasswordReset(email: email)
        }
        #expect(auth.passwordResetEmails.isEmpty)
        #expect(session.passwordResetCooldownRemaining == nil)
    }

    @Test("An international domain reaches Firebase in one form, however it was typed", arguments: [
        "me@b\u{FC}cher.de", " Me@B\u{DC}CHER.de ", "me@xn--bcher-kva.de"
    ])
    func internationalDomain(email: String) async throws {
        let auth = FakeAuthAdapter()
        let session = makeSession(auth)
        try await session.sendPasswordReset(email: email)
        #expect(auth.passwordResetEmails == ["me@xn--bcher-kva.de"])
        try await session.signIn(email: email, password: "late night tv 1")
        #expect(auth.signInEmails == ["me@xn--bcher-kva.de"])

        let newAuth = FakeAuthAdapter()
        try await makeSession(newAuth).signUp(email: email, password: "late night tv 1")
        #expect(newAuth.current?.email == "me@xn--bcher-kva.de")
    }

    @Test("After a reset, another waits 30 s on the session's clock")
    func resetCooldown() async throws {
        let auth = FakeAuthAdapter()
        let clock = SessionTestClock()
        let session = makeSession(auth, clock: clock)

        try await session.sendPasswordReset(email: "viewer@example.com")
        #expect(session.passwordResetCooldownRemaining == .seconds(30))

        // The cooldown belongs to the session, not the page: a page opened again
        // reads the same remaining time and can't send.
        clock.advance(29)
        #expect(session.passwordResetCooldownRemaining == .seconds(1))
        await #expect(throws: SessionManager.AuthError.resetCooldown) {
            try await session.sendPasswordReset(email: "other@example.com")
        }
        #expect(auth.passwordResetEmails == ["viewer@example.com"])

        clock.advance(1)
        #expect(session.passwordResetCooldownRemaining == nil)
        try await session.sendPasswordReset(email: "other@example.com")
        #expect(auth.passwordResetEmails == ["viewer@example.com", "other@example.com"])
    }

    @Test("A reset in guest mode leaves the session, guest flag and account marker alone")
    func resetLeavesIdentityAlone() async throws {
        let defaults = isolatedDefaults()
        let auth = FakeAuthAdapter()
        let session = makeSession(auth, defaults: defaults)
        session.enterGuestLocal()
        defaults.set(true, forKey: "session.realAccount.signedIn")

        try await session.sendPasswordReset(email: "viewer@example.com")
        #expect(session.authState == .guestLocal)
        #expect(defaults.bool(forKey: "session.guestLocal.enabled"))
        #expect(defaults.bool(forKey: "session.realAccount.signedIn"))
        #expect(auth.current == nil)
        #expect(auth.log == ["passwordReset"])
    }

    // MARK: - Helpers

    private func makeSession(
        _ auth: FakeAuthAdapter,
        defaults: UserDefaults? = nil,
        clock: SessionTestClock? = nil
    ) -> SessionManager {
        let clock = clock ?? SessionTestClock()
        return SessionManager(
            defaults: defaults ?? isolatedDefaults(),
            authAdapter: auth,
            isProtectedDataAvailable: { true },
            now: { clock.now }
        )
    }

    private func firebaseError(_ code: Int) -> NSError {
        NSError(domain: "FIRAuthErrorDomain", code: code)
    }

    private func isolatedDefaults() -> UserDefaults {
        let suiteName = "SessionManagerPasswordTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }
}

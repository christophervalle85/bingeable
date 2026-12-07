import Foundation
import Testing
@testable import bingeable

/// Anonymous Firebase users are a catalog identity only (catalog abuse
/// protection spec, Layer 2 "Session fix"; AC13 and AC14).
@MainActor
struct SessionManagerAnonymousTests {

    // MARK: - AC13

    @Test("AC13: a guest stays guest when an anonymous user arrives, and after relaunch")
    func guestSurvivesAnonymousUserAndRelaunch() async throws {
        let defaults = isolatedDefaults()
        let auth = FakeAuthAdapter()

        // An existing guest from an earlier version: the flag is already stored.
        let firstLaunch = SessionManager(defaults: defaults, authAdapter: auth)
        firstLaunch.enterGuestLocal()
        #expect(firstLaunch.authState == .guestLocal)

        try await firstLaunch.ensureCatalogIdentity()
        await settle { false }

        #expect(auth.current?.isAnonymous == true)
        #expect(firstLaunch.authState == .guestLocal)
        #expect(firstLaunch.authState.libraryScopeIdentifier == "guest")

        // Relaunch: Firebase restores the persisted anonymous user at startup.
        let relaunch = SessionManager(defaults: defaults, authAdapter: auth)
        await settle { false }

        #expect(relaunch.authState == .guestLocal)
        #expect(relaunch.authState.libraryScopeIdentifier == "guest")
        #expect(relaunch.profileScopeIdentifier == "guest")
    }

    @Test("An anonymous user with guest mode off leaves the app signed out")
    func anonymousUserWithoutGuestIsSignedOut() async throws {
        let defaults = isolatedDefaults()
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: defaults, authAdapter: auth)

        try await session.ensureCatalogIdentity()
        await settle { false }

        #expect(auth.current?.isAnonymous == true)
        #expect(session.authState == .signedOut)
        #expect(session.authState.libraryScopeIdentifier == "guest")

        let relaunch = SessionManager(defaults: defaults, authAdapter: auth)
        await settle { false }
        #expect(relaunch.authState == .signedOut)
    }

    // MARK: - AC14

    @Test("AC14: signing in while an anonymous sign-in is in flight ends signed in with the real uid")
    func signInWaitsForPendingAnonymousSignIn() async throws {
        let auth = FakeAuthAdapter()
        auth.holdsAnonymousSignIn = true
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth)

        let anonymous = Task { try await session.ensureCatalogIdentity() }
        await auth.waitForHeldAnonymousSignIn()

        let emailSignIn = Task {
            try await session.signIn(email: "Viewer@Example.com", password: "secret1")
        }
        await settle { false }
        // The email sign-in is queued behind the anonymous one, not racing it.
        #expect(auth.log == ["anonymous.start"])

        auth.releaseAnonymousSignIn()
        try await anonymous.value
        try await emailSignIn.value
        await settle { session.authState != .signedOut }

        #expect(auth.log == ["anonymous.start", "anonymous.end", "email.signIn"])
        #expect(auth.current == AuthSessionUser(uid: "uid_viewer@example.com", email: "viewer@example.com"))
        #expect(session.authState == .signedIn(uid: "uid_viewer@example.com", email: "viewer@example.com"))
        #expect(session.authState.libraryScopeIdentifier == "uid_viewer@example.com")
    }

    @Test("A catalog identity request queued behind an email sign-in does not replace the account")
    func lateAnonymousSignInNeverReplacesRealAccount() async throws {
        let auth = FakeAuthAdapter()
        auth.holdsEmailSignIn = true
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth)

        let emailSignIn = Task {
            try await session.signIn(email: "viewer@example.com", password: "secret1")
        }
        await auth.waitForHeldEmailSignIn()

        let anonymous = Task { try await session.ensureCatalogIdentity() }
        await settle { false }

        auth.releaseEmailSignIn()
        try await emailSignIn.value
        try await anonymous.value
        await settle { false }

        #expect(auth.anonymousSignInCount == 0)
        #expect(auth.current?.isAnonymous == false)
        #expect(session.authState == .signedIn(uid: "uid_viewer@example.com", email: "viewer@example.com"))
    }

    @Test("A stale anonymous auth event does not undo a current real account")
    func staleAnonymousEventIsIgnored() async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth)

        try await session.signIn(email: "viewer@example.com", password: "secret1")
        await settle { session.authState != .signedOut }

        auth.deliver(AuthSessionUser(uid: "anon-stale", email: nil, isAnonymous: true))
        await settle { false }

        #expect(session.authState == .signedIn(uid: "uid_viewer@example.com", email: "viewer@example.com"))
    }

    @Test("A reordered real-user event does not show an account Firebase no longer holds")
    func staleRealUserEventIsIgnored() async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth)
        let first = AuthSessionUser(uid: "uid_first@example.com", email: "first@example.com")
        let second = AuthSessionUser(uid: "uid_second@example.com", email: "second@example.com")

        try await session.signIn(email: "first@example.com", password: "secret1")
        await settle { false }
        try session.signOut()
        await settle { false }
        try await session.signIn(email: "second@example.com", password: "secret1")
        await settle { false }
        #expect(auth.current == second)

        // A late event for the earlier account arrives after the newer one.
        auth.deliver(first)
        await settle { false }
        #expect(session.authState == .signedIn(uid: second.uid, email: second.email))

        // With no Firebase user at all, a late real-user event is ignored too.
        try session.signOut()
        await settle { false }
        auth.deliver(second)
        await settle { false }
        #expect(auth.current == nil)
        #expect(session.authState == .signedOut)
    }

    @Test("A delayed sign-out event does not hide a real account that is current again")
    func staleSignOutEventIsIgnored() async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth)

        try await session.signIn(email: "first@example.com", password: "secret1")
        await settle { false }
        try session.signOut()
        await settle { false }
        try await session.signIn(email: "second@example.com", password: "secret1")
        await settle { false }

        // The sign-out event for the first account arrives after the second sign-in.
        auth.deliver(nil)
        await settle { false }

        #expect(session.authState == .signedIn(uid: "uid_second@example.com", email: "second@example.com"))
    }

    // MARK: - Sign-out and replacement

    @Test("An idle sign-out right after a completed sign-in throws its error to the caller")
    func signOutAfterSignInThrowsImmediately() async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth)
        auth.signOutError = FirebaseAuthAdapterError.unavailable

        try await session.signIn(email: "viewer@example.com", password: "secret1")
        // Only wait for the sign-in to be reflected; no extra yields.
        await settle { session.authState != .signedOut }
        #expect(session.authState == .signedIn(uid: "uid_viewer@example.com", email: "viewer@example.com"))

        #expect(throws: SessionManager.AuthError.backendUnavailable) {
            try session.signOut()
        }
        #expect(auth.current?.uid == "uid_viewer@example.com")
        #expect(session.authState == .signedIn(uid: "uid_viewer@example.com", email: "viewer@example.com"))
    }

    @Test("Signing out while an email sign-in is pending runs after it, in call order")
    func signOutWaitsForPendingEmailSignIn() async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth)
        try await session.signIn(email: "first@example.com", password: "secret1")
        await settle { false }

        auth.holdsEmailSignIn = true
        let secondSignIn = Task {
            try await session.signIn(email: "second@example.com", password: "secret1")
        }
        await auth.waitForHeldEmailSignIn()

        try session.signOut()
        await settle { false }
        // Queued behind the pending sign-in instead of signing out the first account now.
        #expect(auth.signOutCount == 0)
        #expect(auth.current?.uid == "uid_first@example.com")

        auth.releaseEmailSignIn()
        try await secondSignIn.value
        await settle { auth.signOutCount == 1 && session.authState == .signedOut }

        #expect(auth.log == ["email.signIn", "email.signIn", "signOut"])
        #expect(auth.signOutCount == 1)
        #expect(auth.current == nil)
        #expect(session.authState == .signedOut)
    }

    @Test("Signing out with no pending auth operation takes effect immediately")
    func idleSignOutIsImmediate() async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth)
        try await session.signIn(email: "viewer@example.com", password: "secret1")
        await settle { false }

        try session.signOut()

        #expect(auth.signOutCount == 1)
        #expect(auth.current == nil)
    }

    @Test("Signing out of guest mode keeps the anonymous Firebase session")
    func guestSignOutKeepsAnonymousSession() async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth)
        session.enterGuestLocal()
        try await session.ensureCatalogIdentity()
        await settle { false }
        let anonymousUser = try #require(auth.current)

        try session.signOut()
        await settle { false }

        #expect(session.authState == .signedOut)
        #expect(auth.signOutCount == 0)
        #expect(auth.current == anonymousUser)

        // Signing out again from the signed-out state also leaves it alone.
        try session.signOut()
        #expect(auth.signOutCount == 0)
        #expect(auth.current == anonymousUser)
    }

    @Test("Leaving guest mode keeps the anonymous Firebase session")
    func exitGuestKeepsAnonymousSession() async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth)
        session.enterGuestLocal()
        try await session.ensureCatalogIdentity()
        await settle { false }

        session.exitGuestLocal()
        await settle { false }

        #expect(session.authState == .signedOut)
        #expect(auth.signOutCount == 0)
        #expect(auth.current?.isAnonymous == true)
    }

    @Test("Signing up from guest replaces the anonymous user without linking")
    func signUpReplacesAnonymousUser() async throws {
        let defaults = isolatedDefaults()
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: defaults, authAdapter: auth)
        session.enterGuestLocal()
        try await session.ensureCatalogIdentity()
        await settle { false }

        try await session.signUp(email: "new@example.com", password: "secret1")
        await settle { session.authState != .guestLocal }

        #expect(auth.log == ["anonymous.start", "anonymous.end", "email.signUp"])
        #expect(auth.current == AuthSessionUser(uid: "uid_new@example.com", email: "new@example.com"))
        #expect(session.authState == .signedIn(uid: "uid_new@example.com", email: "new@example.com"))
    }

    @Test("After a real sign-out, a new anonymous identity can be created")
    func anonymousIdentityAfterRealSignOut() async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth)
        try await session.signIn(email: "viewer@example.com", password: "secret1")
        await settle { session.authState != .signedOut }

        try session.signOut()
        await settle { session.authState == .signedOut }
        #expect(auth.signOutCount == 1)
        #expect(auth.current == nil)
        #expect(auth.anonymousSignInCount == 0)

        try await session.ensureCatalogIdentity()
        await settle { false }

        #expect(auth.anonymousSignInCount == 1)
        #expect(auth.current?.isAnonymous == true)
        #expect(session.authState == .signedOut)
    }

    @Test("ensureCatalogIdentity does nothing when a user already exists")
    func ensureCatalogIdentityIsIdempotent() async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth)

        try await session.ensureCatalogIdentity()
        try await session.ensureCatalogIdentity()

        #expect(auth.anonymousSignInCount == 1)
    }

    // MARK: - Existing behavior

    @Test("A real email user still maps to signed in and clears the guest flag")
    func realUserClearsGuestFlag() async throws {
        let defaults = isolatedDefaults()
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: defaults, authAdapter: auth)
        session.enterGuestLocal()

        // A real user arriving from outside the app's own sign-in call.
        auth.setCurrentAndNotify(AuthSessionUser(uid: "uid-real", email: "real@example.com"))
        await settle { session.authState != .guestLocal }

        #expect(session.authState == .signedIn(uid: "uid-real", email: "real@example.com"))

        // The flag was cleared: once that user signs out, relaunch is signed out, not guest.
        let relaunch = SessionManager(defaults: defaults, authAdapter: FakeAuthAdapter())
        await settle { false }
        #expect(relaunch.authState == .signedOut)
    }

    // MARK: - Helpers

    private func isolatedDefaults() -> UserDefaults {
        let suiteName = "SessionManagerAnonymousTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    /// Lets main-actor work already queued by auth listeners run. Stops early
    /// once `condition` holds; otherwise yields a fixed, bounded number of
    /// times. Assertions after it decide pass or fail.
    private func settle(maxYields: Int = 50, until condition: () -> Bool) async {
        for _ in 0..<maxYields {
            if condition() {
                return
            }
            await Task.yield()
        }
    }
}

/// Firebase stand-in. Notifies listeners synchronously, like the real SDK on
/// the main thread, and can hold anonymous or email sign-in open so tests can
/// interleave them deterministically.
@MainActor
private final class FakeAuthAdapter: FirebaseAuthAdapting {
    private(set) var current: AuthSessionUser?
    private(set) var log: [String] = []
    private(set) var anonymousSignInCount = 0
    private(set) var signOutCount = 0

    var holdsAnonymousSignIn = false
    var signOutError: Error?
    var holdsEmailSignIn = false

    private var listeners: [UUID: @Sendable (AuthSessionUser?) -> Void] = [:]
    private var anonymousGate: CheckedContinuation<Void, Never>?
    private var anonymousHeldWaiters: [CheckedContinuation<Void, Never>] = []
    private var emailGate: CheckedContinuation<Void, Never>?
    private var emailHeldWaiters: [CheckedContinuation<Void, Never>] = []

    func currentUser() -> AuthSessionUser? {
        current
    }

    func listenAuthState(_ handler: @escaping @Sendable (AuthSessionUser?) -> Void) -> AuthStateListenerHandle {
        let id = UUID()
        listeners[id] = handler
        handler(current)
        return AuthStateListenerHandle { [weak self] in
            Task { @MainActor in
                self?.listeners[id] = nil
            }
        }
    }

    func signIn(email: String, password _: String) async throws {
        if holdsEmailSignIn {
            await withCheckedContinuation { continuation in
                emailGate = continuation
                emailHeldWaiters.forEach { $0.resume() }
                emailHeldWaiters.removeAll()
            }
        }
        log.append("email.signIn")
        setCurrentAndNotify(AuthSessionUser(uid: "uid_\(email)", email: email))
    }

    func signUp(email: String, password _: String) async throws {
        log.append("email.signUp")
        setCurrentAndNotify(AuthSessionUser(uid: "uid_\(email)", email: email))
    }

    func signInAnonymously() async throws {
        anonymousSignInCount += 1
        log.append("anonymous.start")
        if holdsAnonymousSignIn {
            await withCheckedContinuation { continuation in
                anonymousGate = continuation
                anonymousHeldWaiters.forEach { $0.resume() }
                anonymousHeldWaiters.removeAll()
            }
        }
        log.append("anonymous.end")
        setCurrentAndNotify(AuthSessionUser(uid: "anon-\(anonymousSignInCount)", email: nil, isAnonymous: true))
    }

    func signOut() throws {
        if let signOutError {
            throw signOutError
        }
        signOutCount += 1
        log.append("signOut")
        setCurrentAndNotify(nil)
    }

    func waitForHeldAnonymousSignIn() async {
        guard anonymousGate == nil else { return }
        await withCheckedContinuation { anonymousHeldWaiters.append($0) }
    }

    func releaseAnonymousSignIn() {
        anonymousGate?.resume()
        anonymousGate = nil
    }

    func waitForHeldEmailSignIn() async {
        guard emailGate == nil else { return }
        await withCheckedContinuation { emailHeldWaiters.append($0) }
    }

    func releaseEmailSignIn() {
        emailGate?.resume()
        emailGate = nil
    }

    func setCurrentAndNotify(_ user: AuthSessionUser?) {
        current = user
        deliver(user)
    }

    /// Sends an event without changing `current`, to simulate a delayed one.
    func deliver(_ user: AuthSessionUser?) {
        for listener in listeners.values {
            listener(user)
        }
    }
}

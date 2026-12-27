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
        try await session.signOut()
        await settle { false }
        try await session.signIn(email: "second@example.com", password: "secret1")
        await settle { false }
        #expect(auth.current == second)

        // A late event for the earlier account arrives after the newer one.
        auth.deliver(first)
        await settle { false }
        #expect(session.authState == .signedIn(uid: second.uid, email: second.email))

        // With no Firebase user at all, a late real-user event is ignored too.
        try await session.signOut()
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
        try await session.signOut()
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

        await #expect(throws: SessionManager.AuthError.backendUnavailable) {
            try await session.signOut()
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

        let signOut = Task { try await session.signOut() }
        await settle { false }
        // Queued behind the pending sign-in instead of signing out the first account now.
        #expect(auth.signOutCount == 0)
        #expect(auth.current?.uid == "uid_first@example.com")

        auth.releaseEmailSignIn()
        try await secondSignIn.value
        try await signOut.value
        await settle { session.authState == .signedOut }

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

        try await session.signOut()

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

        try await session.signOut()
        await settle { false }

        #expect(session.authState == .signedOut)
        #expect(auth.signOutCount == 0)
        #expect(auth.current == anonymousUser)

        // Signing out again from the signed-out state also leaves it alone.
        try await session.signOut()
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

        try await session.signUp(email: "new@example.com", password: "secret12")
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

        try await session.signOut()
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

    @Test("A queued sign-out that fails throws its error to the caller")
    func queuedSignOutFailureReachesCaller() async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth)
        try await session.signIn(email: "first@example.com", password: "secret1")
        await settle { session.authState != .signedOut }

        auth.holdsEmailSignIn = true
        let secondSignIn = Task {
            try await session.signIn(email: "second@example.com", password: "secret1")
        }
        await auth.waitForHeldEmailSignIn()

        auth.signOutError = FirebaseAuthAdapterError.unavailable
        let signOut = Task { try await session.signOut() }
        await settle { false }
        auth.releaseEmailSignIn()
        try await secondSignIn.value

        await #expect(throws: SessionManager.AuthError.backendUnavailable) {
            try await signOut.value
        }
        await settle { false }
        #expect(auth.signOutCount == 0)
        #expect(session.authState == .signedIn(uid: "uid_second@example.com", email: "second@example.com"))
    }

    // MARK: - Stale anonymous identity

    @Test("Replacing a stale anonymous identity signs in a new anonymous user and keeps guest mode")
    func staleAnonymousIdentityIsReplaced() async throws {
        let defaults = isolatedDefaults()
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: defaults, authAdapter: auth)
        session.enterGuestLocal()
        try await session.ensureCatalogIdentity()
        await settle { false }
        let stale = try #require(auth.current)

        try await session.replaceStaleAnonymousIdentity(uid: stale.uid)
        await settle { false }

        #expect(auth.log == ["anonymous.start", "anonymous.end", "signOut", "anonymous.start", "anonymous.end"])
        #expect(auth.current?.isAnonymous == true)
        #expect(auth.current?.uid != stale.uid)
        #expect(session.authState == .guestLocal)
        let relaunch = SessionManager(defaults: defaults, authAdapter: auth)
        await settle { false }
        #expect(relaunch.authState == .guestLocal)
    }

    @Test("Replacing a stale identity never signs out a real account or a different anonymous user")
    func staleReplacementLeavesOtherUsersAlone() async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth)
        try await session.ensureCatalogIdentity()
        await settle { false }

        // A different anonymous uid than the current one: nothing happens.
        try await session.replaceStaleAnonymousIdentity(uid: "anon-other")
        #expect(auth.signOutCount == 0)
        #expect(auth.anonymousSignInCount == 1)

        try await session.signIn(email: "viewer@example.com", password: "secret1")
        await settle { session.authState != .signedOut }

        // The real account's own uid: still nothing, because it isn't anonymous.
        try await session.replaceStaleAnonymousIdentity(uid: "uid_viewer@example.com")
        await settle { false }
        #expect(auth.signOutCount == 0)
        #expect(auth.anonymousSignInCount == 1)
        #expect(session.authState == .signedIn(uid: "uid_viewer@example.com", email: "viewer@example.com"))
    }

    @Test("Signing in while a stale-identity replacement is in flight ends signed in with the real uid")
    func signInWaitsForStaleReplacement() async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth)
        try await session.ensureCatalogIdentity()
        await settle { false }
        let stale = try #require(auth.current)

        auth.holdsAnonymousSignIn = true
        let replacement = Task { try await session.replaceStaleAnonymousIdentity(uid: stale.uid) }
        await auth.waitForHeldAnonymousSignIn()

        let emailSignIn = Task {
            try await session.signIn(email: "viewer@example.com", password: "secret1")
        }
        await settle { false }
        #expect(auth.log == ["anonymous.start", "anonymous.end", "signOut", "anonymous.start"])

        auth.releaseAnonymousSignIn()
        try await replacement.value
        try await emailSignIn.value
        await settle { session.authState != .signedOut }

        #expect(auth.log.last == "email.signIn")
        #expect(auth.current == AuthSessionUser(uid: "uid_viewer@example.com", email: "viewer@example.com"))
        #expect(session.authState == .signedIn(uid: "uid_viewer@example.com", email: "viewer@example.com"))
    }

    @Test("A stale-identity replacement queued behind an email sign-in leaves the account alone")
    func staleReplacementQueuedBehindSignIn() async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth)
        try await session.ensureCatalogIdentity()
        await settle { false }
        let stale = try #require(auth.current)

        auth.holdsEmailSignIn = true
        let emailSignIn = Task {
            try await session.signIn(email: "viewer@example.com", password: "secret1")
        }
        await auth.waitForHeldEmailSignIn()
        let replacement = Task { try await session.replaceStaleAnonymousIdentity(uid: stale.uid) }
        await settle { false }

        auth.releaseEmailSignIn()
        try await emailSignIn.value
        try await replacement.value
        await settle { false }

        #expect(auth.signOutCount == 0)
        #expect(auth.anonymousSignInCount == 1)
        #expect(session.authState == .signedIn(uid: "uid_viewer@example.com", email: "viewer@example.com"))
    }

    // MARK: - Real-account marker (pre-first-unlock guard)

    @Test("Before first unlock the marker blocks anonymous sign-in; a real user that loads by the protected-data event wins")
    func realUserLoadingByProtectedDataEventWins() async throws {
        let defaults = isolatedDefaults()
        try await markRealAccount(in: defaults)

        // Relaunch before first unlock: Firebase can't read the keychain and reports no user.
        let auth = FakeAuthAdapter()
        let protectedData = ProtectedDataFlag(false)
        let session = SessionManager(defaults: defaults, authAdapter: auth,
                                     isProtectedDataAvailable: { protectedData.value })
        await settle { false }
        #expect(session.authState == .signedOut)
        try await session.ensureCatalogIdentity()
        #expect(auth.anonymousSignInCount == 0)

        // Unlock: Firebase's queued keychain reload lands before the re-read of currentUser.
        protectedData.value = true
        auth.pendingReload = AuthSessionUser(uid: "uid_viewer@example.com", email: "viewer@example.com")
        session.noteProtectedDataAvailability()
        try await session.ensureCatalogIdentity()
        await settle { session.authState != .signedOut }

        #expect(session.authState == .signedIn(uid: "uid_viewer@example.com", email: "viewer@example.com"))
        #expect(auth.anonymousSignInCount == 0)
    }

    @Test("A launch-time nil keeps the marker only until protected data is available")
    func launchNilKeepsMarkerBeforeFirstUnlock() async throws {
        let defaults = isolatedDefaults()
        try await markRealAccount(in: defaults)

        let auth = FakeAuthAdapter()
        let protectedData = ProtectedDataFlag(false)
        let session = SessionManager(defaults: defaults, authAdapter: auth,
                                     isProtectedDataAvailable: { protectedData.value })
        auth.deliver(nil)
        await settle { false }
        try await session.ensureCatalogIdentity()
        #expect(auth.anonymousSignInCount == 0)

        // First unlock with still no user: the account isn't on this device.
        protectedData.value = true
        session.noteProtectedDataAvailability()
        try await session.ensureCatalogIdentity()
        #expect(auth.anonymousSignInCount == 1)
    }

    @Test("After a device migration (marker set, no user, protected data available at launch) an identity is allowed")
    func migratedMarkerIsCleared() async throws {
        let defaults = isolatedDefaults()
        try await markRealAccount(in: defaults)

        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: defaults, authAdapter: auth, isProtectedDataAvailable: { true })
        try await session.ensureCatalogIdentity()

        #expect(auth.anonymousSignInCount == 1)
        #expect(session.authState == .signedOut)
        // The marker is gone for later launches too.
        let relaunchAuth = FakeAuthAdapter()
        let relaunch = SessionManager(defaults: defaults, authAdapter: relaunchAuth, isProtectedDataAvailable: { false })
        try await relaunch.ensureCatalogIdentity()
        #expect(relaunchAuth.anonymousSignInCount == 1)
    }

    @Test("An explicit sign-out clears the marker, so a later anonymous identity works")
    func explicitSignOutClearsMarker() async throws {
        let defaults = isolatedDefaults()
        let auth = FakeAuthAdapter()
        let session = SessionManager(defaults: defaults, authAdapter: auth, isProtectedDataAvailable: { true })
        try await session.signIn(email: "viewer@example.com", password: "secret1")
        await settle { session.authState != .signedOut }

        try await session.signOut()
        await settle { session.authState == .signedOut }
        try await session.ensureCatalogIdentity()
        #expect(auth.anonymousSignInCount == 1)

        // A relaunch before first unlock sees no marker either.
        let relaunchAuth = FakeAuthAdapter()
        let relaunch = SessionManager(defaults: defaults, authAdapter: relaunchAuth, isProtectedDataAvailable: { false })
        try await relaunch.ensureCatalogIdentity()
        #expect(relaunchAuth.anonymousSignInCount == 1)
    }

    @Test("A real user going to nil in-process clears the marker whatever the protected-data state",
          arguments: [true, false])
    func realToNilClearsMarker(protectedDataAvailable: Bool) async throws {
        let auth = FakeAuthAdapter()
        let defaults = isolatedDefaults()
        let session = SessionManager(defaults: defaults, authAdapter: auth,
                                     isProtectedDataAvailable: { protectedDataAvailable })
        try await session.signIn(email: "viewer@example.com", password: "secret1")
        await settle { session.authState != .signedOut }

        // Firebase signs out a deleted or disabled account on its own.
        auth.setCurrentAndNotify(nil)
        await settle { session.authState == .signedOut }
        #expect(session.authState == .signedOut)

        try await session.ensureCatalogIdentity()
        #expect(auth.anonymousSignInCount == 1)
    }

    // MARK: - Anonymous sign-in backoff

    @Test("A failed anonymous sign-in backs off 60 s, doubling to a 5 min cap, and resets on success")
    func anonymousSignInBackoff() async throws {
        let auth = FakeAuthAdapter()
        let clock = SessionTestClock()
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth,
                                     isProtectedDataAvailable: { true }, now: { clock.now })
        auth.anonymousSignInError = NSError(domain: "FIRAuthErrorDomain", code: 17999)

        await #expect(throws: (any Error).self) { try await session.ensureCatalogIdentity() }
        var attempts = 1
        #expect(auth.anonymousSignInCount == attempts)

        // Each window: no attempt a second before it ends, one attempt when it ends.
        for window: TimeInterval in [60, 120, 240, 300, 300] {
            clock.advance(window - 1)
            try await session.ensureCatalogIdentity()
            #expect(auth.anonymousSignInCount == attempts, "no attempt inside the \(window) s window")
            clock.advance(1)
            await #expect(throws: (any Error).self) { try await session.ensureCatalogIdentity() }
            attempts += 1
            #expect(auth.anonymousSignInCount == attempts, "one attempt when the \(window) s window ends")
        }

        // Success resets: the next failure backs off 60 s again, not 5 min.
        clock.advance(301)
        auth.anonymousSignInError = nil
        try await session.ensureCatalogIdentity()
        #expect(auth.current?.isAnonymous == true)
        auth.setCurrentAndNotify(nil)
        auth.anonymousSignInError = NSError(domain: "FIRAuthErrorDomain", code: 17999)
        await #expect(throws: (any Error).self) { try await session.ensureCatalogIdentity() }
        let count = auth.anonymousSignInCount
        clock.advance(61)
        await #expect(throws: (any Error).self) { try await session.ensureCatalogIdentity() }
        #expect(auth.anonymousSignInCount == count + 1)
    }

    @Test("An offline anonymous sign-in failure doesn't back off")
    func offlineFailureDoesNotBackOff() async throws {
        let auth = FakeAuthAdapter()
        let fixed = ContinuousClock.now
        let session = SessionManager(defaults: isolatedDefaults(), authAdapter: auth,
                                     isProtectedDataAvailable: { true }, now: { fixed })
        auth.anonymousSignInError = NSError(domain: "FIRAuthErrorDomain", code: 17020,
                                            userInfo: [NSUnderlyingErrorKey: URLError(.notConnectedToInternet)])
        await #expect(throws: (any Error).self) { try await session.ensureCatalogIdentity() }
        await #expect(throws: (any Error).self) { try await session.ensureCatalogIdentity() }
        #expect(auth.anonymousSignInCount == 2)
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

    /// Leaves the real-account marker set in `defaults`, as an earlier launch with a
    /// signed-in account would.
    private func markRealAccount(in defaults: UserDefaults) async throws {
        let earlier = SessionManager(defaults: defaults, authAdapter: FakeAuthAdapter(), isProtectedDataAvailable: { true })
        try await earlier.signIn(email: "viewer@example.com", password: "secret1")
    }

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

/// A settable flag the injected protected-data check reads.
@MainActor
final class ProtectedDataFlag {
    var value: Bool
    init(_ value: Bool) { self.value = value }
}

/// A clock the tests move by hand.
@MainActor
final class SessionTestClock {
    private(set) var now = ContinuousClock.now
    func advance(_ seconds: TimeInterval) { now = now.advanced(by: .seconds(seconds)) }
}

/// Firebase stand-in. Notifies listeners synchronously, like the real SDK on
/// the main thread, and can hold anonymous or email sign-in open so tests can
/// interleave them deterministically. Also used by `CatalogCredentialsTests`.
@MainActor
final class FakeAuthAdapter: FirebaseAuthAdapting {
    private(set) var current: AuthSessionUser?
    private(set) var log: [String] = []
    private(set) var anonymousSignInCount = 0
    private(set) var signOutCount = 0

    var holdsAnonymousSignIn = false
    var signOutError: Error?
    var onSignOut: () -> Void = {}
    var holdsEmailSignIn = false
    /// Thrown, in order, by the next `idToken` calls.
    var idTokenErrors: [Error] = []
    /// When true, `idToken` waits until `releaseIDToken()`, even if its task is cancelled.
    var holdsIDToken = false
    private(set) var isIDTokenHeld = false
    private var idTokenGates: [CheckedContinuation<Void, Never>] = []
    /// Like Firebase 12.9 (`User.signOutIfTokenIsInvalid`): a stale-user token error signs
    /// the user out and notifies listeners before the error reaches the caller.
    var staleTokenErrorsSignOut = true
    /// Thrown by the next anonymous sign-ins while set.
    var anonymousSignInError: Error?
    /// A keychain reload Firebase has queued: it lands on the next `currentUser()` read.
    var pendingReload: AuthSessionUser?
    /// `uid` or `uid+forced` for each `idToken` call made with a current user.
    private(set) var idTokenRequests: [String] = []
    /// The uid of each account asked about after Firebase signed it out.
    private(set) var signedOutTokenRequests: [String] = []
    /// What the server answers about them.
    var signedOutTokenError: Error?
    /// Thrown by the next email sign-ins and sign-ups while set.
    var emailAuthError: Error?
    /// Passwords exactly as the session passed them.
    private(set) var receivedPasswords: [String] = []
    /// The uid the next email sign-ins get, instead of one made from the address.
    var signInUID: String?
    /// The same for single addresses.
    var signInUIDs: [String: String] = [:]
    /// Thrown by email sign-ins with these addresses, in order.
    var signInErrors: [String: [Error]] = [:]
    /// Addresses passed to `signIn`.
    private(set) var signInEmails: [String] = []
    /// Accounts signing in with one of these are confirmed.
    var confirmedEmails: Set<String> = []
    /// When true, listeners hear nothing while the uid stays the same, like the real ones.
    var skipsEventsForSameAccount = false
    /// What the server has for the account, for the next `reloadUser` calls.
    var serverUser: AuthSessionUser?
    /// Thrown, in order, by the next `reloadUser` calls.
    var reloadErrors: [Error] = []
    /// Runs during each `reloadUser`, before the answer.
    var onReload: @MainActor () async -> Void = {}
    private(set) var reloadCount = 0
    /// Addresses passed to `sendPasswordReset`.
    private(set) var passwordResetEmails: [String] = []
    /// Thrown by the next password reset requests while set.
    var passwordResetError: Error?
    /// When true, `sendPasswordReset` waits until `releasePasswordReset()`.
    var holdsPasswordReset = false
    private var passwordResetGate: CheckedContinuation<Void, Never>?

    private var listeners: [UUID: @Sendable (AuthSessionUser?) -> Void] = [:]
    private var anonymousGate: CheckedContinuation<Void, Never>?
    private var anonymousHeldWaiters: [CheckedContinuation<Void, Never>] = []
    private var emailGate: CheckedContinuation<Void, Never>?
    private var emailHeldWaiters: [CheckedContinuation<Void, Never>] = []

    func currentUser() -> AuthSessionUser? {
        if let pendingReload {
            self.pendingReload = nil
            current = pendingReload
            deliver(pendingReload)
        }
        return current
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

    func signIn(email: String, password: String) async throws {
        receivedPasswords.append(password)
        signInEmails.append(email)
        if let emailAuthError { throw emailAuthError }
        if var errors = signInErrors[email], !errors.isEmpty {
            let error = errors.removeFirst()
            signInErrors[email] = errors
            throw error
        }
        if holdsEmailSignIn {
            await withCheckedContinuation { continuation in
                emailGate = continuation
                emailHeldWaiters.forEach { $0.resume() }
                emailHeldWaiters.removeAll()
            }
        }
        log.append("email.signIn")
        setCurrentAndNotify(AuthSessionUser(
            uid: signInUIDs[email] ?? signInUID ?? "uid_\(email)", email: email, isEmailConfirmed: confirmedEmails.contains(email)
        ))
    }

    func signUp(email: String, password: String) async throws {
        receivedPasswords.append(password)
        if let emailAuthError { throw emailAuthError }
        log.append("email.signUp")
        setCurrentAndNotify(AuthSessionUser(uid: "uid_\(email)", email: email))
    }

    func signInAnonymously() async throws {
        anonymousSignInCount += 1
        log.append("anonymous.start")
        if let anonymousSignInError {
            log.append("anonymous.failed")
            throw anonymousSignInError
        }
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

    func idToken(forceRefresh: Bool) async throws -> String? {
        guard let current else { return nil }
        idTokenRequests.append(forceRefresh ? "\(current.uid)+forced" : current.uid)
        if holdsIDToken {
            isIDTokenHeld = true
            await withCheckedContinuation { idTokenGates.append($0) }
        }
        if !idTokenErrors.isEmpty {
            let error = idTokenErrors.removeFirst()
            if staleTokenErrorsSignOut, CatalogCredentialFailure.isStaleUser(error) {
                setCurrentAndNotify(nil)
            }
            throw error
        }
        return "id-\(current.uid)"
    }

    func idTokenAfterSignOut(uid: String) async throws -> String? {
        signedOutTokenRequests.append(uid)
        if let signedOutTokenError { throw signedOutTokenError }
        return nil
    }

    func reloadUser() async throws {
        reloadCount += 1
        await onReload()
        if !reloadErrors.isEmpty {
            let error = reloadErrors.removeFirst()
            if CatalogCredentialFailure.isStaleUser(error) { setCurrentAndNotify(nil) }
            throw error
        }
        if let serverUser, serverUser.uid == current?.uid { current = serverUser }
    }

    func signOut() throws {
        if let signOutError {
            throw signOutError
        }
        signOutCount += 1
        log.append("signOut")
        setCurrentAndNotify(nil)
        onSignOut()
    }

    func sendPasswordReset(email: String) async throws {
        passwordResetEmails.append(email)
        log.append("passwordReset")
        if holdsPasswordReset {
            await withCheckedContinuation { passwordResetGate = $0 }
        }
        if let passwordResetError { throw passwordResetError }
    }

    func releasePasswordReset() {
        passwordResetGate?.resume()
        passwordResetGate = nil
    }

    func releaseIDToken() {
        holdsIDToken = false
        isIDTokenHeld = false
        let gates = idTokenGates
        idTokenGates = []
        gates.forEach { $0.resume() }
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
        let isSameAccount = user?.uid == current?.uid
        current = user
        if isSameAccount, skipsEventsForSameAccount { return }
        deliver(user)
    }

    /// Sends an event without changing `current`, to simulate a delayed one.
    func deliver(_ user: AuthSessionUser?) {
        for listener in listeners.values {
            listener(user)
        }
    }
}

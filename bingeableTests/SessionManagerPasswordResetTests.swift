import Combine
import Foundation
import Testing
@testable import bingeable

private let accountEmail = "viewer@example.com"
private let accountUID = "uid_viewer@example.com"
private let offlineError = NSError(
    domain: "FIRAuthErrorDomain", code: 17020,
    userInfo: [NSUnderlyingErrorKey: URLError(.notConnectedToInternet)]
)
private let staleSessionError = NSError(domain: "FIRAuthErrorDomain", code: 17021)
private let mismatchError = NSError(domain: "FIRAuthErrorDomain", code: 17004)

/// Saving a new password and signing in with it, signed in, signed out and as a guest.
@MainActor
struct SessionManagerPasswordResetTests {
    private let account = SessionManager.AuthState.signedIn(uid: accountUID, email: accountEmail)

    // MARK: - Signed in

    @Test("Signed-out and anonymous events before the new sign-in never reach the auth state")
    func accountIsHeldAcrossTheReset() async throws {
        let fixture = try await Fixture.signedIn()
        let (auth, session) = (fixture.auth, fixture.session)
        auth.holdsEmailSignIn = true

        let reset = Task { try await fixture.finish() }
        await auth.waitForHeldEmailSignIn()
        #expect(fixture.service.completions == ["ch-1/t-1/new password"])

        auth.setCurrentAndNotify(nil)
        await settle()
        #expect(session.authState == account)
        auth.setCurrentAndNotify(AuthSessionUser(uid: "anon", email: nil, isAnonymous: true))
        await settle()
        #expect(session.authState == account)
        #expect(fixture.restored.isEmpty)

        auth.releaseEmailSignIn()
        #expect(try await reset.value == .signedIn)
        await settle()

        #expect(fixture.published.isEmpty)
        #expect(session.authState.libraryScopeIdentifier == accountUID)
        #expect(fixture.restored == [accountUID])
        #expect(!session.canRetryPasswordReset)
        #expect(auth.idTokenRequests == ["\(accountUID)+forced"])

        // The hold is over: a real sign-out counts again.
        auth.setCurrentAndNotify(nil)
        await settle()
        #expect(session.authState == .signedOut)
    }

    @Test("Offline or unreachable before saving, nothing changes", arguments: [
        (offlineError, PasswordResetError.offline),
        (NSError(domain: "FIRAuthErrorDomain", code: 17020), .network)
    ])
    func offlineStopsBeforeSaving(failure: NSError, expected: PasswordResetError) async throws {
        let fixture = try await Fixture.signedIn()
        fixture.auth.idTokenErrors = [failure]

        await #expect(throws: expected) { _ = try await fixture.finish() }
        await settle()

        #expect(fixture.service.completions.isEmpty)
        #expect(fixture.auth.receivedPasswords == ["old password"])
        #expect(fixture.published.isEmpty)
        #expect(!fixture.session.canRetryPasswordReset)
    }

    @Test("A session that already ended doesn't stop the reset")
    func endedSessionIsReplaced() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.auth.idTokenErrors = [NSError(domain: "FIRAuthErrorDomain", code: 17021)]

        #expect(try await fixture.finish() == .signedIn)
        await settle()
        #expect(fixture.auth.current?.uid == accountUID)
        #expect(fixture.published.isEmpty)
        #expect(fixture.restored == [accountUID])
    }

    @Test("A refused password or ticket changes nothing and isn't followed by a sign-in", arguments: [
        PasswordResetError.weakPassword, .startAgain, .expired, .rateLimited(retryAfter: 60)
    ])
    func refusalIsReported(refusal: PasswordResetError) async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.errors = [refusal]

        await #expect(throws: refusal) { _ = try await fixture.finish() }
        #expect(fixture.auth.receivedPasswords == ["old password"])
        #expect(fixture.published.isEmpty)
        #expect(fixture.restored.isEmpty)
        #expect(!fixture.session.canRetryPasswordReset)
    }

    @Test("A lost reply after the password changed still signs in", arguments: [
        PasswordResetError.network, .offline, .unavailable, .invalidResponse
    ])
    func lostReplyWithPasswordChanged(failure: PasswordResetError) async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.errors = [failure]

        #expect(try await fixture.finish() == .signedIn)
        await settle()
        #expect(fixture.published.isEmpty)
        #expect(fixture.auth.receivedPasswords == ["old password", "new password"])
    }

    @Test("A lost reply and a refused sign-in don't prove the password is unchanged")
    func lostReplyWithPasswordUnchanged() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.errors = [.network]
        fixture.auth.emailAuthError = mismatchError

        #expect(try await fixture.finish() == .signInFailed(passwordChanged: false, reason: .credentialsMismatch))
        await settle()
        #expect(fixture.session.authState == account)
        #expect(fixture.published.isEmpty)
        #expect(fixture.restored.isEmpty)
        #expect(fixture.session.canRetryPasswordReset)
    }

    @Test("A save that finishes after its reply was lost is picked up without saving again")
    func lateSaveIsFoundOnRetry() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.errors = [.unavailable]
        fixture.auth.emailAuthError = mismatchError
        #expect(try await fixture.finish() == .signInFailed(passwordChanged: false, reason: .credentialsMismatch))

        // The server finished in the meantime.
        fixture.auth.emailAuthError = nil
        #expect(try await fixture.session.retryPasswordReset() == .signedIn)
        await settle()
        #expect(fixture.service.completions.count == 1)
        #expect(fixture.published.isEmpty)
        #expect(fixture.restored == [accountUID])
    }

    @Test("When a retry finds the reset over, the account stays until the person leaves", arguments: [true, false])
    func unconfirmedThenOver(sessionEnded: Bool) async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.errors = [.unavailable, .startAgain]
        fixture.auth.emailAuthError = mismatchError
        _ = try await fixture.finish()

        await #expect(throws: PasswordResetError.startAgain) { _ = try await fixture.session.retryPasswordReset() }
        await settle()
        #expect(fixture.session.authState == account)
        #expect(!fixture.session.canRetryPasswordReset)

        if sessionEnded { fixture.auth.idTokenErrors = [staleSessionError] }
        await fixture.session.abandonPasswordReset()
        await settle()
        #expect(fixture.session.authState == (sessionEnded ? .signedOut : account))
    }

    @Test("Being told to wait keeps an unconfirmed reset open")
    func unconfirmedThenRateLimited() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.errors = [.network, .rateLimited(retryAfter: 60)]
        fixture.auth.emailAuthError = mismatchError
        _ = try await fixture.finish()
        #expect(try await fixture.session.retryPasswordReset()
            == .signInFailed(passwordChanged: false, reason: .tooManyRequests))
        #expect(fixture.session.canRetryPasswordReset)
    }

    @Test("Offline for both the save and the sign-in is reported as offline", arguments: [true, false])
    func offlineAtSave(signedIn: Bool) async throws {
        let fixture = signedIn ? try await Fixture.signedIn() : Fixture()
        fixture.service.errors = [.offline]
        fixture.auth.emailAuthError = offlineError
        #expect(try await fixture.finish() == .offline)
        #expect(try await fixture.session.retryPasswordReset() == .offline)
        #expect(fixture.service.completions.count == 1)

        // Back online: the first save never arrived, so it is sent again.
        fixture.auth.emailAuthError = mismatchError
        fixture.service.onComplete = { [auth = fixture.auth] in auth.emailAuthError = nil }
        #expect(try await fixture.session.retryPasswordReset() == .signedIn)
        #expect(fixture.service.completions.count == 2)
    }

    @Test("Leaving after the password was saved signs out a session the server ended", arguments: [true, false])
    func leavingChecksTheSession(firebaseSignsOut: Bool) async throws {
        let fixture = try await Fixture.signedIn()
        fixture.auth.emailAuthError = offlineError
        fixture.auth.staleTokenErrorsSignOut = firebaseSignsOut
        _ = try await fixture.finish()
        fixture.auth.idTokenErrors = [staleSessionError]

        await fixture.session.abandonPasswordReset()
        await settle()
        #expect(fixture.auth.idTokenRequests.suffix(1) == ["\(accountUID)+forced"])
        #expect(fixture.auth.current == nil)
        #expect(fixture.published == [.signedOut])
    }

    @Test("Leaving offline after the password was saved keeps the account for now")
    func leavingOffline() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.auth.emailAuthError = offlineError
        _ = try await fixture.finish()
        fixture.auth.idTokenErrors = [offlineError]

        await fixture.session.abandonPasswordReset()
        await settle()
        #expect(fixture.published.isEmpty)
        // Nothing is held any more: Firebase signing out later counts.
        fixture.auth.setCurrentAndNotify(nil)
        await settle()
        #expect(fixture.published == [.signedOut])
    }

    @Test("A second reset that stops early still checks the session on leaving", arguments: SecondReset.allCases)
    func secondResetStopsAfterAnUnconfirmedSave(second: SecondReset) async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.errors = [.unavailable]
        fixture.auth.emailAuthError = mismatchError
        _ = try await fixture.finish()

        switch second {
        case .offline:
            fixture.auth.idTokenErrors = [offlineError]
            await #expect(throws: PasswordResetError.offline) {
                _ = try await fixture.finish(password: "newer password")
            }
            #expect(fixture.service.completions.count == 1)
        case .refused:
            fixture.service.errors = [.weakPassword]
            await #expect(throws: PasswordResetError.weakPassword) {
                _ = try await fixture.finish(password: "newer password")
            }
        }
        await settle()
        #expect(!fixture.session.canRetryPasswordReset, "Neither password is kept.")
        #expect(fixture.session.authState == account)

        let requests = fixture.auth.idTokenRequests.count
        fixture.auth.idTokenErrors = [staleSessionError]
        await fixture.session.abandonPasswordReset()
        await settle()
        #expect(fixture.auth.idTokenRequests.count == requests + 1)
        #expect(fixture.published == [.signedOut])
    }

    enum SecondReset: CaseIterable, Sendable {
        /// The device is offline before anything is sent.
        case offline
        /// The service turns the password down.
        case refused
    }

    @Test("A first reset that can't reach the account lets go of it at once")
    func firstResetOffline() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.auth.idTokenErrors = [offlineError]
        await #expect(throws: PasswordResetError.offline) { _ = try await fixture.finish() }

        // Not held: Firebase signing out counts without the person leaving first.
        let requests = fixture.auth.idTokenRequests.count
        fixture.auth.setCurrentAndNotify(nil)
        await settle()
        #expect(fixture.published == [.signedOut])
        await fixture.session.abandonPasswordReset()
        #expect(fixture.auth.idTokenRequests.count == requests)
    }

    @Test("A session check that never answers is given up, and a waiting sign-in goes ahead", .timeLimit(.minutes(1)))
    func sessionCheckTimesOut() async throws {
        let fixture = try await Fixture.signedIn(sessionCheckTimeout: .milliseconds(100))
        fixture.auth.emailAuthError = offlineError
        _ = try await fixture.finish()
        fixture.auth.emailAuthError = nil
        fixture.auth.holdsIDToken = true

        let leaving = Task { await fixture.session.abandonPasswordReset() }
        #expect(await ProfileTestSupport.waitUntil { fixture.auth.isIDTokenHeld })
        fixture.auth.setCurrentAndNotify(nil)
        let signIn = Task { try await fixture.session.signIn(email: "other@example.com", password: "other password") }

        let other = SessionManager.AuthState.signedIn(uid: "uid_other@example.com", email: "other@example.com")
        #expect(await ProfileTestSupport.waitUntil { fixture.session.authState == other })
        // The check is still waiting: only its limit let the sign-in through.
        #expect(fixture.auth.isIDTokenHeld)
        #expect(fixture.published == [.signedOut, other])

        fixture.auth.releaseIDToken()
        await leaving.value
        try await signIn.value
        await settle()
        #expect(fixture.session.authState == other)
    }

    @Test("Leaving before anything was saved doesn't check the session")
    func leavingWithNothingSaved() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.errors = [.weakPassword]
        await #expect(throws: PasswordResetError.weakPassword) { _ = try await fixture.finish() }
        let requests = fixture.auth.idTokenRequests.count
        await fixture.session.abandonPasswordReset()
        #expect(fixture.auth.idTokenRequests.count == requests)
    }

    @Test("A sign-out waits for a running reset, then signs out")
    func signOutBehindARunningReset() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.auth.holdsEmailSignIn = true
        let reset = Task { try await fixture.finish() }
        await fixture.auth.waitForHeldEmailSignIn()
        let signOut = Task { try await fixture.session.signOut() }
        await settle()
        #expect(fixture.auth.signOutCount == 0)
        #expect(fixture.session.authState == account)

        fixture.auth.releaseEmailSignIn()
        #expect(try await reset.value == .signedIn)
        try await signOut.value
        await settle()
        #expect(fixture.auth.signOutCount == 1)
        #expect(fixture.published == [.signedOut])
    }

    @Test("A second reset waits for the first, and each saves its own password")
    func secondResetBehindTheFirst() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.auth.holdsEmailSignIn = true
        let first = Task { try await fixture.finish() }
        await fixture.auth.waitForHeldEmailSignIn()
        let second = Task { try await fixture.finish(password: "newer password") }
        await settle()
        #expect(fixture.service.completions == ["ch-1/t-1/new password"])

        fixture.auth.holdsEmailSignIn = false
        fixture.auth.releaseEmailSignIn()
        #expect(try await first.value == .signedIn)
        #expect(try await second.value == .signedIn)
        await settle()
        #expect(fixture.service.completions == ["ch-1/t-1/new password", "ch-1/t-1/newer password"])
        #expect(fixture.published.isEmpty)
        #expect(!fixture.session.canRetryPasswordReset)
    }

    @Test("When the reply and the sign-in are both lost, a retry saves the password if it wasn't")
    func unconfirmedResetIsRetried() async throws {
        let fixture = try await Fixture.signedIn()
        let auth = fixture.auth
        fixture.service.errors = [.network]
        auth.emailAuthError = offlineError
        #expect(try await fixture.finish() == .signInFailed(passwordChanged: false, reason: .network))

        // The new password is refused until the second save goes through.
        auth.emailAuthError = mismatchError
        fixture.service.onComplete = { auth.emailAuthError = nil }
        #expect(try await fixture.session.retryPasswordReset() == .signedIn)
        await settle()
        #expect(fixture.service.completions.count == 2)
        #expect(fixture.published.isEmpty)
    }

    @Test("A failed sign-in keeps the account on screen until a retry works")
    func signInFailureThenRetry() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.auth.emailAuthError = offlineError

        let failed = PasswordResetResult.signInFailed(passwordChanged: true, reason: .network)
        #expect(try await fixture.finish() == failed)
        #expect(fixture.session.canRetryPasswordReset)

        fixture.auth.setCurrentAndNotify(nil)
        await settle()
        #expect(fixture.session.authState == account)
        // A catalog request in the meantime doesn't put an anonymous user in the account's place.
        try await fixture.session.ensureCatalogIdentity()
        #expect(fixture.auth.anonymousSignInCount == 0)

        #expect(try await fixture.session.retryPasswordReset() == failed)
        #expect(fixture.restored.isEmpty)
        fixture.auth.emailAuthError = nil
        #expect(try await fixture.session.retryPasswordReset() == .signedIn)
        await settle()

        #expect(fixture.service.completions.count == 1)
        #expect(fixture.published.isEmpty)
        #expect(fixture.restored == [accountUID])
        #expect(!fixture.session.canRetryPasswordReset)
    }

    @Test("Giving up shows the account Firebase really has", arguments: [true, false])
    func givingUp(sessionEnded: Bool) async throws {
        let fixture = try await Fixture.signedIn()
        fixture.auth.emailAuthError = offlineError
        _ = try await fixture.finish()
        if sessionEnded { fixture.auth.setCurrentAndNotify(nil) }
        await settle()

        await fixture.session.abandonPasswordReset()

        #expect(fixture.session.authState == (sessionEnded ? .signedOut : account))
        #expect(fixture.published == (sessionEnded ? [.signedOut] : []))
        #expect(fixture.restored.isEmpty)
        #expect(!fixture.session.canRetryPasswordReset)
        await #expect(throws: PasswordResetError.startAgain) {
            _ = try await fixture.session.retryPasswordReset()
        }

        // Once the account is gone from this device, a catalog identity is allowed again.
        try await fixture.session.ensureCatalogIdentity()
        #expect(fixture.auth.anonymousSignInCount == (sessionEnded ? 1 : 0))
    }

    @Test("Signing out during an unfinished reset ends it, even if the session is already gone", arguments: [true, false])
    func signOutEndsTheReset(sessionEnded: Bool) async throws {
        let fixture = try await Fixture.signedIn()
        fixture.auth.emailAuthError = offlineError
        _ = try await fixture.finish()
        if sessionEnded { fixture.auth.setCurrentAndNotify(nil) }

        try await fixture.session.signOut()
        await settle()
        #expect(fixture.session.authState == .signedOut)
        #expect(!fixture.session.canRetryPasswordReset)
    }

    @Test("If the address now belongs to another account, the app switches to that account")
    func accountMismatch() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.auth.signInUID = "uid-other"

        #expect(try await fixture.finish() == .signedInToAnotherAccount)
        await settle()
        #expect(fixture.published == [.signedIn(uid: "uid-other", email: accountEmail)])
        #expect(fixture.session.authState.libraryScopeIdentifier == "uid-other")
        #expect(fixture.restored.isEmpty)
    }

    // MARK: - Signed out and guest

    @Test("Signed out, the reset saves the password and signs in once")
    func signedOut() async throws {
        let fixture = Fixture()
        // The catalog's anonymous user is replaced, and its token is never fetched.
        try await fixture.session.ensureCatalogIdentity()
        await settle()

        #expect(try await fixture.finish() == .signedIn)
        #expect(fixture.session.authState == account)
        await settle()
        #expect(fixture.published == [account])
        #expect(fixture.auth.idTokenRequests.isEmpty)
        #expect(fixture.restored.isEmpty)
    }

    @Test("A guest stays a guest until the new sign-in works")
    func guest() async throws {
        let fixture = Fixture()
        fixture.session.enterGuestLocal()
        try await fixture.session.ensureCatalogIdentity()
        await settle()
        fixture.published = []
        fixture.auth.emailAuthError = offlineError

        #expect(try await fixture.finish() == .signInFailed(passwordChanged: true, reason: .network))
        await settle()
        #expect(fixture.published.isEmpty)
        #expect(fixture.defaults.bool(forKey: "session.guestLocal.enabled"))

        fixture.auth.emailAuthError = nil
        #expect(try await fixture.session.retryPasswordReset() == .signedIn)
        #expect(fixture.published == [account])
        #expect(!fixture.defaults.bool(forKey: "session.guestLocal.enabled"))
    }

    @Test("Only a real account's token is offered for a signed-in request")
    func accountToken() async throws {
        let fixture = Fixture()
        try await fixture.session.ensureCatalogIdentity()
        #expect(try await fixture.session.accountIDToken() == nil)
        try await fixture.session.signIn(email: accountEmail, password: "old password")
        await settle()
        #expect(try await fixture.session.accountIDToken() == "id-\(accountUID)")
    }

    @Test("A malformed address or short password never reaches the service")
    func localChecks() async {
        let fixture = Fixture()
        await #expect(throws: PasswordResetError.invalidEmail) { _ = try await fixture.finish(email: "viewer") }
        await #expect(throws: PasswordResetError.weakPassword) { _ = try await fixture.finish(password: "1234567") }
        #expect(fixture.service.completions.isEmpty)
    }

    /// Lets main-actor work already queued by auth listeners run.
    private func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }
}

@MainActor
private final class Fixture {
    let auth = FakeAuthAdapter()
    let service = FakePasswordResetService()
    let defaults: UserDefaults
    let session: SessionManager
    /// Auth states published since the fixture was ready.
    var published: [SessionManager.AuthState] = []
    private(set) var restored: [String] = []
    private var subscriptions: Set<AnyCancellable> = []

    init(sessionCheckTimeout: Duration = .seconds(5)) {
        defaults = ProfileTestSupport.isolatedDefaults()
        session = SessionManager(
            defaults: defaults, authAdapter: auth, isProtectedDataAvailable: { true },
            heldSessionCheckTimeout: sessionCheckTimeout
        )
        session.$authState.dropFirst().sink { [weak self] in self?.published.append($0) }.store(in: &subscriptions)
        session.accountSessionRestored.sink { [weak self] in self?.restored.append($0) }.store(in: &subscriptions)
    }

    static func signedIn(sessionCheckTimeout: Duration = .seconds(5)) async throws -> Fixture {
        let fixture = Fixture(sessionCheckTimeout: sessionCheckTimeout)
        try await fixture.session.signIn(email: accountEmail, password: "old password")
        for _ in 0..<50 { await Task.yield() }
        fixture.published = []
        return fixture
    }

    func finish(
        email: String = accountEmail, password: String = "new password"
    ) async throws -> PasswordResetResult {
        try await session.finishPasswordReset(
            PasswordResetSubmission(email: email, challengeID: "ch-1", ticket: "t-1", newPassword: password),
            using: service
        )
    }
}

@MainActor
final class FakePasswordResetService: PasswordResetServing {
    /// Thrown, in order, by the next `complete` calls.
    var errors: [PasswordResetError] = []
    var onComplete: @MainActor () -> Void = {}
    private(set) var completions: [String] = []

    func requestCode(for _: PasswordResetRecipient) async throws -> PasswordResetChallenge {
        throw PasswordResetError.unavailable
    }

    func resendCode(challengeID _: String) async throws -> PasswordResetChallenge {
        throw PasswordResetError.unavailable
    }

    func verifyCode(_: String, challengeID _: String) async throws -> PasswordResetTicket {
        throw PasswordResetError.unavailable
    }

    @MainActor
    func complete(challengeID: String, ticket: String, newPassword: String) async throws {
        completions.append("\(challengeID)/\(ticket)/\(newPassword)")
        if !errors.isEmpty { throw errors.removeFirst() }
        onComplete()
    }
}

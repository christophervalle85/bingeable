import Combine
import Foundation
import SwiftUI
import Testing
@testable import bingeable

private let email = "viewer@example.com"
private let uid = "uid_viewer@example.com"
private let recordKey = "session.pendingCheck"
private let offlineError = NSError(
    domain: "FIRAuthErrorDomain", code: 17020,
    userInfo: [NSUnderlyingErrorKey: URLError(.notConnectedToInternet)]
)
private let staleSessionError = NSError(domain: "FIRAuthErrorDomain", code: 17021)
private let mismatchError = NSError(domain: "FIRAuthErrorDomain", code: 17004)

/// Checking a session again after a password reset ended without knowing whether the server
/// closed it.
@MainActor
struct SessionCheckTests {
    private let account = SessionManager.AuthState.signedIn(uid: uid, email: email)

    // MARK: - The record

    @Test("The record holds the account and the time of the save, and nothing else")
    func recordContents() async throws {
        let fixture = try await Fixture.leftOffline()
        let record = try #require(fixture.record)
        #expect(Set(record.keys) == ["uid", "savedAt"])
        #expect(record["uid"] as? String == uid)
        #expect(record["savedAt"] as? Date == fixture.clock.date)
        #expect(fixture.isCheckNeeded)
    }

    @Test("It is written before the save is sent, so closing the app during the save keeps it")
    func recordedBeforeSending() async throws {
        let fixture = try await Fixture.signedIn()
        var duringSave: [String: Any]?
        fixture.service.onComplete = { duringSave = fixture.record }
        #expect(try await fixture.finish() == .signedIn)
        #expect(duringSave?["uid"] as? String == uid)
        #expect(fixture.record == nil, "The new sign-in replaced the session.")
    }

    @Test("Time spent waiting for the save's reply doesn't count towards the margin")
    func savedAtIsTheEndOfTheSave() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.onComplete = { fixture.clock.advance(25) }
        fixture.auth.emailAuthError = offlineError
        _ = try await fixture.finish()
        #expect(fixture.record?["savedAt"] as? Date == fixture.clock.date)
    }

    @Test("A refused save leaves no record, and keeps the one from an earlier save")
    func refusedSave() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.errors = [.weakPassword]
        await #expect(throws: PasswordResetError.weakPassword) { _ = try await fixture.finish() }
        #expect(fixture.record == nil)

        try await fixture.leaveOffline()
        let savedAt = fixture.clock.date
        fixture.clock.advance(30)
        fixture.service.errors = [.weakPassword]
        await #expect(throws: PasswordResetError.weakPassword) { _ = try await fixture.finish() }
        #expect(fixture.record?["savedAt"] as? Date == savedAt)
        #expect(fixture.isCheckNeeded)
    }

    @Test("Resetting while signed out or as a guest records nothing", arguments: [true, false])
    func noAccountNoRecord(asGuest: Bool) async throws {
        let fixture = Fixture()
        if asGuest { fixture.session.continueAsGuest() }
        fixture.auth.emailAuthError = offlineError
        _ = try await fixture.finish()
        await fixture.session.abandonPasswordReset()
        #expect(fixture.record == nil)
        #expect(!fixture.isCheckNeeded)
    }

    // MARK: - What a check does

    @Test("An ended session signs out, whether or not Firebase does it first", arguments: [true, false])
    func endedSessionSignsOut(firebaseSignsOut: Bool) async throws {
        let fixture = try await Fixture.leftOffline()
        fixture.auth.staleTokenErrorsSignOut = firebaseSignsOut
        fixture.auth.idTokenErrors = [staleSessionError]
        await fixture.session.recheckSessionIfNeeded()
        await settle()
        #expect(fixture.auth.current == nil)
        #expect(fixture.session.authState == .signedOut)
        #expect(fixture.record == nil)
    }

    @Test("If signing out fails, the session is checked again later")
    func signOutFails() async throws {
        let fixture = try await Fixture.leftOffline()
        fixture.auth.staleTokenErrorsSignOut = false
        fixture.auth.signOutError = offlineError
        fixture.auth.idTokenErrors = [staleSessionError]
        await fixture.session.recheckSessionIfNeeded()
        #expect(fixture.record != nil)
        #expect(fixture.isCheckNeeded)
    }

    @Test("A pass before the margin keeps the record; one after it clears it")
    func marginAfterTheSave() async throws {
        let fixture = try await Fixture.leftOffline()
        fixture.clock.advance(SessionManager.sessionCheckMargin - 1)
        await fixture.session.recheckSessionIfNeeded()
        #expect(fixture.record != nil)
        #expect(fixture.isCheckNeeded)

        fixture.clock.advance(1)
        await fixture.session.recheckSessionIfNeeded()
        await settle()
        #expect(fixture.record == nil)
        #expect(!fixture.isCheckNeeded)
        #expect(fixture.session.authState == account)
    }

    @Test("A save that finishes after an early pass is still found")
    func lateSave() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.errors = [.network]
        fixture.auth.emailAuthError = offlineError
        _ = try await fixture.finish()
        // The server hasn't finished, so the session passes on leaving.
        await fixture.session.abandonPasswordReset()
        await settle()
        #expect(fixture.session.authState == account)
        #expect(fixture.isCheckNeeded)

        fixture.auth.idTokenErrors = [staleSessionError]
        await fixture.session.recheckSessionIfNeeded()
        await settle()
        #expect(fixture.session.authState == .signedOut)
    }

    @Test("Offline or failing for another reason, the record stays however old it is", arguments: [
        offlineError, NSError(domain: "FIRAuthErrorDomain", code: 17020), NSError(domain: "FIRAuthErrorDomain", code: 17999)
    ])
    func noAnswerKeepsTheRecord(error: NSError) async throws {
        let fixture = try await Fixture.leftOffline()
        fixture.clock.advance(86_400)
        fixture.auth.idTokenErrors = [error]
        await fixture.session.recheckSessionIfNeeded()
        await settle()
        #expect(fixture.record != nil)
        #expect(fixture.session.authState == account)
    }

    @Test("A check that never answers keeps the record", .timeLimit(.minutes(1)))
    func timeoutKeepsTheRecord() async throws {
        let fixture = try await Fixture.leftOffline(sessionCheckTimeout: .milliseconds(20))
        fixture.clock.advance(86_400)
        fixture.auth.holdsIDToken = true
        await fixture.session.recheckSessionIfNeeded()
        #expect(fixture.auth.isIDTokenHeld)
        #expect(fixture.record != nil)
        #expect(fixture.session.authState == account)
        fixture.auth.releaseIDToken()
    }

    @Test("Setting the clock back starts the margin again")
    func clockSetBack() async throws {
        let fixture = try await Fixture.leftOffline()
        fixture.clock.advance(-3_600)
        await fixture.session.recheckSessionIfNeeded()
        #expect(fixture.record?["savedAt"] as? Date == fixture.clock.date)
        fixture.clock.advance(SessionManager.sessionCheckMargin)
        await fixture.session.recheckSessionIfNeeded()
        #expect(fixture.record == nil)
    }

    // MARK: - After a relaunch

    @Test("The record survives a relaunch, and the next activation signs out an ended session")
    func survivesRelaunch() async throws {
        let first = try await Fixture.leftOffline()
        let relaunched = Fixture(defaults: first.defaults, auth: first.auth)
        #expect(relaunched.session.authState == account)
        #expect(relaunched.isCheckNeeded)

        first.auth.idTokenErrors = [staleSessionError]
        let device = Device(session: relaunched.session)
        device.scheduler.scenePhaseDidChange(.active)
        #expect(await ProfileTestSupport.waitUntil { relaunched.session.authState == .signedOut })
        #expect(relaunched.record == nil)
    }

    @Test("Before the first unlock the account can't be seen, and the record waits for it")
    func beforeFirstUnlock() async throws {
        let first = try await Fixture.leftOffline()
        let locked = ProtectedDataFlag(false)
        let auth = FakeAuthAdapter()
        let session = SessionManager(
            defaults: first.defaults, authAdapter: auth, isProtectedDataAvailable: { locked.value }
        )
        await session.recheckSessionIfNeeded()
        #expect(first.record != nil)

        // Unlocked, and Firebase has no account either. Once no save can still be running,
        // nothing is left to check.
        locked.value = true
        session.noteProtectedDataAvailability()
        #expect(first.record != nil)
        first.clock.advance(SessionManager.sessionCheckMargin)
        let later = Fixture(defaults: first.defaults, auth: auth, clock: first.clock)
        #expect(later.record == nil)
    }

    @Test("A record that can't be read before the first unlock is read after it")
    func recordReadAfterFirstUnlock() async throws {
        let defaults = ProfileTestSupport.isolatedDefaults()
        let unlocked = ProtectedDataFlag(false)
        let auth = FakeAuthAdapter()
        auth.setCurrentAndNotify(AuthSessionUser(uid: uid, email: email))
        let session = SessionManager(defaults: defaults, authAdapter: auth, isProtectedDataAvailable: { unlocked.value })
        var need: SessionManager.SessionCheckNeed?
        let watch = session.sessionCheckNeed.sink { need = $0 }
        defer { watch.cancel() }
        #expect(need == SessionManager.SessionCheckNeed.none)

        defaults.set(["uid": uid, "savedAt": Date()], forKey: recordKey)
        unlocked.value = true
        session.noteProtectedDataAvailability()
        #expect(need == .routine)
    }

    @Test("Another account or a guest's Firebase user is never checked, and an account drops the record", arguments: [
        AuthSessionUser(uid: "someone-else", email: "other@example.com"),
        AuthSessionUser(uid: "anon", email: nil, isAnonymous: true)
    ])
    func otherUser(user: AuthSessionUser) async throws {
        let first = try await Fixture.leftOffline()
        let auth = FakeAuthAdapter()
        auth.setCurrentAndNotify(user)
        auth.idTokenErrors = [staleSessionError]
        let relaunched = Fixture(defaults: first.defaults, auth: auth)
        await relaunched.session.recheckSessionIfNeeded()
        await settle()
        #expect(auth.idTokenRequests.isEmpty)
        #expect(auth.current == user)
        #expect(auth.signOutCount == 0)
        #expect((relaunched.record == nil) == !user.isAnonymous)
        #expect(!relaunched.isCheckNeeded)
    }

    // MARK: - What makes a check unnecessary

    @Test("After a confirmed save, a sign-in, sign-up, finished reset or sign-out clears the record at once", arguments: Clearing.allCases)
    func cleared(by event: Clearing) async throws {
        let fixture = try await Fixture.leftOffline()
        fixture.auth.emailAuthError = nil
        #expect(fixture.record != nil)
        switch event {
        case .signIn: try await fixture.session.signIn(email: email, password: "new password")
        case .signUp: try await fixture.session.signUp(email: "new@example.com", password: "new password")
        case .reset: #expect(try await fixture.finish() == .signedIn)
        case .signOut: try await fixture.session.signOut()
        case .firebaseSignOut: fixture.auth.setCurrentAndNotify(nil)
        }
        await settle()
        #expect(fixture.record == nil)
        #expect(!fixture.isCheckNeeded)

        let requests = fixture.auth.idTokenRequests.count
        await fixture.session.recheckSessionIfNeeded()
        #expect(fixture.auth.idTokenRequests.count == requests)
    }

    enum Clearing: CaseIterable, Sendable {
        case signIn, signUp, reset, signOut, firebaseSignOut
    }

    @Test("A sign-in that fails keeps the record")
    func failedSignIn() async throws {
        let fixture = try await Fixture.leftOffline()
        await #expect(throws: SessionManager.AuthError.network) {
            try await fixture.session.signIn(email: email, password: "new password")
        }
        #expect(fixture.record != nil)
    }

    // MARK: - Signing in while the server may still be saving

    @Test("After a lost reply, a sign-in to the same account keeps the check, which finds a session ended later",
          arguments: SignInAfterLostReply.allCases)
    func lostReplyThenSessionEnds(signIn: SignInAfterLostReply) async throws {
        let fixture = try await Fixture.signedInAfterLostReply(signIn)
        #expect(fixture.session.authState == account)
        #expect(Set(try #require(fixture.record).keys) == ["uid", "savedAt"])
        #expect(fixture.record?["uid"] as? String == uid)
        #expect(fixture.isCheckNeeded)

        fixture.clock.advance(30)
        fixture.auth.idTokenErrors = [staleSessionError]
        await fixture.session.recheckSessionIfNeeded()
        await settle()
        #expect(fixture.session.authState == .signedOut)
        // A save may still be running, and would end the next session too.
        #expect(fixture.record != nil)
        #expect(!fixture.isCheckNeeded, "There is no session to check.")

        try await fixture.session.signIn(email: email, password: "new password")
        await settle()
        #expect(fixture.isCheckNeeded)
        fixture.clock.advance(SessionManager.sessionCheckMargin)
        fixture.auth.idTokenErrors = [staleSessionError]
        await fixture.session.recheckSessionIfNeeded()
        await settle()
        #expect(fixture.session.authState == .signedOut)
        #expect(fixture.record == nil)
    }

    @Test("If the new session stays valid, the check clears after the margin and nothing changes on screen",
          arguments: SignInAfterLostReply.allCases)
    func lostReplyThenSessionStays(signIn: SignInAfterLostReply) async throws {
        let fixture = try await Fixture.signedInAfterLostReply(signIn)
        var published: [SessionManager.AuthState] = []
        let watch = fixture.session.$authState.dropFirst().sink { published.append($0) }
        defer { watch.cancel() }

        fixture.clock.advance(SessionManager.sessionCheckMargin - 1)
        await fixture.session.recheckSessionIfNeeded()
        #expect(fixture.record != nil)
        fixture.clock.advance(1)
        await fixture.session.recheckSessionIfNeeded()
        await settle()
        #expect(fixture.record == nil)
        #expect(!fixture.isCheckNeeded)
        #expect(published.isEmpty)
        #expect(fixture.auth.signOutCount == 0)
    }

    @Test("A confirmed save after a lost reply doesn't settle the first one")
    func confirmedAfterLostReply() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.errors = [.network]
        fixture.auth.emailAuthError = mismatchError
        _ = try await fixture.finish()
        fixture.service.onComplete = { [auth = fixture.auth] in auth.emailAuthError = nil }
        #expect(try await fixture.session.retryPasswordReset() == .signedIn)
        #expect(fixture.service.completions.count == 2)
        #expect(fixture.record != nil)

        // Nor does a whole new reset.
        #expect(try await fixture.finish() == .signedIn)
        #expect(fixture.record != nil)
    }

    @Test("After a relaunch it isn't known whether the save was confirmed, so a sign-in keeps the check")
    func signInAfterRelaunch() async throws {
        let first = try await Fixture.leftOffline()
        first.auth.emailAuthError = nil
        let relaunched = Fixture(defaults: first.defaults, auth: first.auth)
        try await relaunched.session.signIn(email: email, password: "new password")
        #expect(relaunched.record != nil)
        #expect(relaunched.isCheckNeeded)
    }

    @Test("After a lost reply, a sign-out keeps the record for the same account's next sign-in")
    func lostReplyThenSignOutAndIn() async throws {
        let fixture = try await Fixture.signedInAfterLostReply(.reset)
        let savedAt = fixture.record?["savedAt"] as? Date
        try await fixture.session.signOut()
        await settle()
        #expect(fixture.record?["savedAt"] as? Date == savedAt)
        #expect(!fixture.isCheckNeeded, "Signed out, there is no session to check.")

        fixture.clock.advance(30)
        try await fixture.session.signIn(email: email, password: "new password")
        await settle()
        #expect(fixture.record?["savedAt"] as? Date == savedAt)
        #expect(fixture.isCheckNeeded)
        fixture.auth.idTokenErrors = [staleSessionError]
        await fixture.session.recheckSessionIfNeeded()
        await settle()
        #expect(fixture.session.authState == .signedOut)
    }

    @Test("A sign-in after the margin needs no check, since no save can still be running")
    func signInAfterTheMargin() async throws {
        let fixture = try await Fixture.signedInAfterLostReply(.reset)
        try await fixture.session.signOut()
        fixture.clock.advance(SessionManager.sessionCheckMargin)
        try await fixture.session.signIn(email: email, password: "new password")
        await settle()
        #expect(fixture.record == nil)
        #expect(!fixture.isCheckNeeded)
    }

    @Test("A refused second save leaves the first one confirmed, so a sign-in still clears the check")
    func refusedSecondSaveKeepsConfirmation() async throws {
        let fixture = try await Fixture.leftOffline()
        fixture.service.errors = [.weakPassword]
        await #expect(throws: PasswordResetError.weakPassword) { _ = try await fixture.finish() }
        #expect(fixture.record != nil)
        fixture.auth.emailAuthError = nil
        try await fixture.session.signIn(email: email, password: "new password")
        #expect(fixture.record == nil)
    }

    @Test("After a lost reply, signing up or signing in to another account still clears the check",
          arguments: Leaving.allCases)
    func lostReplyThenLeaving(by event: Leaving) async throws {
        let fixture = try await Fixture.signedInAfterLostReply(.reset)
        switch event {
        case .signUp: try await fixture.session.signUp(email: "new@example.com", password: "new password")
        case .otherAccount: try await fixture.session.signIn(email: "other@example.com", password: "other password")
        }
        await settle()
        #expect(fixture.record == nil)
        #expect(!fixture.isCheckNeeded)
    }

    enum SignInAfterLostReply: CaseIterable, Sendable {
        /// The reset's own sign-in, right after the save.
        case reset
        /// The reset's sign-in, tried again.
        case retry
        /// The reset's own sign-in, started while signed out.
        case resetWhileSignedOut
        /// The person left the reset, then signed in.
        case ordinary
    }

    enum Leaving: CaseIterable, Sendable {
        case signUp, otherAccount
    }

    // MARK: - When checks run

    @Test("Left offline, the session is checked and signed out when the connection returns")
    func connectionReturns() async throws {
        let fixture = try await Fixture.signedIn()
        let device = Device(session: fixture.session)
        device.scheduler.scenePhaseDidChange(.active)
        try await fixture.leaveOffline()
        #expect(await ProfileTestSupport.waitUntil { device.monitors == 1 })
        device.setOnline(false)
        await settle()
        #expect(fixture.session.authState == account)

        fixture.auth.idTokenErrors = [staleSessionError]
        device.setOnline(true)
        #expect(await ProfileTestSupport.waitUntil { fixture.session.authState == .signedOut })
        #expect(fixture.record == nil)
        #expect(await ProfileTestSupport.waitUntil { device.openMonitors == 0 })
    }

    @Test("With no record, launch and activation make no token request and watch no connection")
    func ordinaryLaunch() async throws {
        let fixture = try await Fixture.signedIn()
        let device = Device(session: fixture.session)
        for phase in [ScenePhase.active, .inactive, .active, .background, .active] {
            device.scheduler.scenePhaseDidChange(phase)
            await settle()
        }
        #expect(fixture.auth.idTokenRequests.isEmpty)
        #expect(device.monitors == 0)
        #expect(device.sleeps.requested.isEmpty)
    }

    @Test("While the app stays active, checks repeat a limited number of times with growing waits")
    func retriesAreBounded() async throws {
        let fixture = try await Fixture.leftOffline()
        fixture.auth.idTokenErrors = Array(repeating: offlineError, count: 50)
        let requests = fixture.auth.idTokenRequests.count
        let device = Device(session: fixture.session)
        device.sleeps.isInstant = true
        let delays = SessionCheckScheduler.retryDelays

        device.scheduler.scenePhaseDidChange(.active)
        #expect(await ProfileTestSupport.waitUntil { fixture.auth.idTokenRequests.count == requests + 1 + delays.count })
        await settle()
        #expect(fixture.auth.idTokenRequests.count == requests + 1 + delays.count)
        #expect(device.sleeps.requested == delays)
        // Enough of them fall after the margin to settle it without leaving the app.
        #expect(delays.prefix(3).reduce(.zero, +) > .seconds(SessionManager.sessionCheckMargin))
    }

    @Test("In the background nothing is checked, and coming back checks at once")
    func backgroundStops() async throws {
        let fixture = try await Fixture.leftOffline()
        fixture.auth.idTokenErrors = [offlineError, offlineError]
        let requests = fixture.auth.idTokenRequests.count
        let device = Device(session: fixture.session)
        device.scheduler.scenePhaseDidChange(.active)
        #expect(await ProfileTestSupport.waitUntil { device.sleeps.requested.count == 1 && device.monitors == 1 })
        #expect(fixture.auth.idTokenRequests.count == requests + 1)

        device.scheduler.scenePhaseDidChange(.background)
        #expect(await ProfileTestSupport.waitUntil { device.openMonitors == 0 })
        #expect(await ProfileTestSupport.waitUntil { device.sleeps.cancelled == 1 }, "The next check no longer waits.")
        #expect(fixture.auth.idTokenRequests.count == requests + 1)

        device.scheduler.scenePhaseDidChange(.active)
        #expect(await ProfileTestSupport.waitUntil { fixture.auth.idTokenRequests.count == requests + 2 })
    }

    @Test("An account whose document is gone is checked at once, then a few times in quick succession")
    func missingDocumentIsUrgent() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.auth.idTokenErrors = Array(repeating: offlineError, count: 50)
        let device = Device(session: fixture.session)
        device.sleeps.isInstant = true
        device.scheduler.scenePhaseDidChange(.active)
        await settle()
        #expect(fixture.auth.idTokenRequests.isEmpty)

        fixture.session.accountDocumentIsMissing(uid: uid)
        let delays = SessionCheckScheduler.urgentDelays + SessionCheckScheduler.retryDelays
        #expect(await ProfileTestSupport.waitUntil { fixture.auth.idTokenRequests.count == 1 + delays.count })
        await settle()
        #expect(device.sleeps.requested == delays)
        let quick = SessionCheckScheduler.urgentDelays.reduce(.zero, +)
        #expect(quick == .seconds(30))
        #expect(quick > .seconds(SessionManager.deletionCheckWindow))
    }

    @Test("Nothing is checked while a reset is still open, so it isn't ended from outside")
    func openResetIsLeftAlone() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.auth.emailAuthError = offlineError
        _ = try await fixture.finish()
        #expect(fixture.record != nil)
        #expect(!fixture.isCheckNeeded)

        let requests = fixture.auth.idTokenRequests.count
        let device = Device(session: fixture.session)
        device.scheduler.scenePhaseDidChange(.active)
        await fixture.session.recheckSessionIfNeeded()
        await settle()
        #expect(fixture.auth.idTokenRequests.count == requests)
        #expect(fixture.session.canRetryPasswordReset)
    }

    /// Lets main-actor work already queued by auth listeners run.
    private func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }
}

@MainActor
final class WallClock {
    private(set) var date = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(_ seconds: TimeInterval) { date += seconds }
}

@MainActor
private final class Fixture {
    let auth: FakeAuthAdapter
    let service = FakePasswordResetService()
    let clock: WallClock
    let defaults: UserDefaults
    let session: SessionManager
    private(set) var isCheckNeeded = false
    private var subscription: AnyCancellable?

    init(
        defaults: UserDefaults = ProfileTestSupport.isolatedDefaults(), auth existing: FakeAuthAdapter? = nil,
        clock existingClock: WallClock? = nil, sessionCheckTimeout: Duration = .seconds(5)
    ) {
        let clock = existingClock ?? WallClock()
        self.clock = clock
        let auth = existing ?? FakeAuthAdapter()
        self.defaults = defaults
        self.auth = auth
        session = SessionManager(
            defaults: defaults, authAdapter: auth, isProtectedDataAvailable: { true },
            date: { clock.date }, sessionCheckTimeout: sessionCheckTimeout
        )
        subscription = session.sessionCheckNeed.sink { [weak self] in self?.isCheckNeeded = $0 != .none }
    }

    static func signedIn(sessionCheckTimeout: Duration = .seconds(5)) async throws -> Fixture {
        let fixture = Fixture(sessionCheckTimeout: sessionCheckTimeout)
        try await fixture.session.signIn(email: email, password: "old password")
        for _ in 0..<50 { await Task.yield() }
        return fixture
    }

    /// Signed in, with a reset that was saved and then left without a connection.
    static func leftOffline(sessionCheckTimeout: Duration = .seconds(5)) async throws -> Fixture {
        let fixture = try await signedIn(sessionCheckTimeout: sessionCheckTimeout)
        try await fixture.leaveOffline()
        return fixture
    }

    func leaveOffline() async throws {
        auth.emailAuthError = offlineError
        _ = try await finish()
        auth.idTokenErrors = [offlineError]
        await session.abandonPasswordReset()
    }

    /// Signed in with the new password after a save whose reply was lost.
    static func signedInAfterLostReply(_ signIn: SessionCheckTests.SignInAfterLostReply) async throws -> Fixture {
        let fixture = signIn == .resetWhileSignedOut ? Fixture() : try await signedIn()
        fixture.service.errors = [.network]
        switch signIn {
        case .reset, .resetWhileSignedOut:
            #expect(try await fixture.finish() == .signedIn)
        case .retry:
            fixture.auth.emailAuthError = offlineError
            _ = try await fixture.finish()
            fixture.auth.emailAuthError = nil
            #expect(try await fixture.session.retryPasswordReset() == .signedIn)
        case .ordinary:
            try await fixture.leaveOffline()
            fixture.auth.emailAuthError = nil
            try await fixture.session.signIn(email: email, password: "new password")
        }
        for _ in 0..<50 { await Task.yield() }
        return fixture
    }

    var record: [String: Any]? { defaults.dictionary(forKey: recordKey) }

    func finish() async throws -> PasswordResetResult {
        try await session.finishPasswordReset(
            PasswordResetSubmission(email: email, challengeID: "ch-1", ticket: "t-1", newPassword: "new password"),
            using: service
        )
    }
}

/// The scheduler with a connection and waits the test controls.
@MainActor
private final class Device {
    let sleeps = Sleeps()
    private(set) var monitors = 0
    private(set) var openMonitors = 0
    private var continuation: AsyncStream<Bool>.Continuation?
    private(set) var scheduler: SessionCheckScheduler!

    init(session: SessionManager) {
        scheduler = SessionCheckScheduler(
            session: session,
            connection: { [weak self] in self?.openMonitor() ?? AsyncStream { $0.finish() } },
            sleep: { [sleeps] in try await sleeps.sleep($0) }
        )
    }

    func setOnline(_ online: Bool) { continuation?.yield(online) }

    private func openMonitor() -> AsyncStream<Bool> {
        monitors += 1
        openMonitors += 1
        let (stream, continuation) = AsyncStream.makeStream(of: Bool.self)
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.openMonitors -= 1 }
        }
        self.continuation = continuation
        return stream
    }

    @MainActor
    final class Sleeps {
        /// When false, a wait lasts until its task is cancelled.
        var isInstant = false
        private(set) var requested: [Duration] = []
        private(set) var cancelled = 0

        func sleep(_ duration: Duration) async throws {
            requested.append(duration)
            guard !isInstant else { return }
            do {
                try await Task.sleep(for: .seconds(3_600))
            } catch {
                cancelled += 1
                throw error
            }
        }
    }
}

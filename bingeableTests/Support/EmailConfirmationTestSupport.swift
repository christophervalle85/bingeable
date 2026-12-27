import Combine
import Foundation
@testable import bingeable

/// A session with an account in it, for the tests about its email.
@MainActor
final class EmailSessionFixture {
    nonisolated static let uid = "u-1"
    nonisolated static let oldAddress = "viewer@example.com"
    nonisolated static let newAddress = "new@example.com"
    static let password = "late night tv 1"
    static let mismatch = NSError(domain: "FIRAuthErrorDomain", code: 17004)
    static let staleSession = NSError(domain: "FIRAuthErrorDomain", code: 17021)
    static let userNotFound = NSError(domain: "FIRAuthErrorDomain", code: 17011)
    static let offline = NSError(
        domain: "FIRAuthErrorDomain", code: 17020,
        userInfo: [NSUnderlyingErrorKey: URLError(.notConnectedToInternet)]
    )
    nonisolated static let ownChallenge = EmailChallenge(id: "ch-1", purpose: .confirm, expiresIn: 600, resendIn: 60)
    nonisolated static let changeChallenge = EmailChallenge(
        id: "ch-1", purpose: .change(to: newAddress), expiresIn: 600, resendIn: 60
    )

    let auth: FakeAuthAdapter
    let service = FakeEmailService()
    let clock = SessionTestClock()
    let sleeper = ManualSleeper()
    let defaults: UserDefaults
    let wallClock: WallClock
    let session: SessionManager
    /// Auth states and restored accounts since the fixture was ready.
    var published: [SessionManager.AuthState] = []
    private(set) var restored: [String] = []
    /// Whether the device was told that the account is deleted.
    private(set) var isDeleted = false
    private var subscriptions: Set<AnyCancellable> = []

    @MainActor
    final class WallClock {
        var date = Date(timeIntervalSince1970: 1_790_000_000)
    }

    init(
        defaults: UserDefaults? = nil, auth: FakeAuthAdapter? = nil, wallClock: WallClock? = nil,
        isUnlocked: @escaping @MainActor @Sendable () -> Bool = { true }
    ) {
        let auth = auth ?? FakeAuthAdapter()
        auth.skipsEventsForSameAccount = true
        auth.signInUID = Self.uid
        let (clock, wall, sleeper) = (clock, wallClock ?? WallClock(), sleeper)
        self.auth = auth
        self.wallClock = wall
        self.defaults = defaults ?? ProfileTestSupport.isolatedDefaults()
        session = SessionManager(
            defaults: self.defaults, authAdapter: auth, isProtectedDataAvailable: isUnlocked,
            now: { clock.now }, date: { wall.date }, deletionTokenTimeout: .milliseconds(200),
            sleep: { try await sleeper.sleep(nanoseconds: UInt64($0 / .nanoseconds(1))) }
        )
        session.$authState.dropFirst().sink { [weak self] in self?.published.append($0) }.store(in: &subscriptions)
        session.accountSessionRestored.sink { [weak self] in self?.restored.append($0) }.store(in: &subscriptions)
        session.accountEnded.sink { [weak self] in self?.isDeleted = $0.reason == .deleted }.store(in: &subscriptions)
    }

    /// Signed in with the password just now.
    static func signedIn() async throws -> EmailSessionFixture {
        let fixture = EmailSessionFixture()
        try await fixture.session.signIn(email: oldAddress, password: password)
        await fixture.settle()
        fixture.published = []
        return fixture
    }

    var account: SessionManager.AuthState { .signedIn(uid: Self.uid, email: Self.oldAddress) }
    var changedAccount: SessionManager.AuthState { .signedIn(uid: Self.uid, email: Self.newAddress) }

    var sessionCheckNeed: SessionManager.SessionCheckNeed {
        var need = SessionManager.SessionCheckNeed.none
        // Sends the current value at once.
        session.sessionCheckNeed.sink { need = $0 }.cancel()
        return need
    }

    /// Reaches `.signInNeeded` with a lost connection. The old session has ended or is still there.
    func leaveChangeUnfinished(sessionEnded: Bool = true) async throws -> EmailConfirmationResult {
        if sessionEnded { service.onCall = { self.auth.setCurrentAndNotify(nil) } }
        auth.signInErrors = [Self.newAddress: [Self.offline]]
        return try await confirm()
    }

    func confirm(_ challenge: EmailChallenge = changeChallenge) async throws -> EmailConfirmationResult {
        try await session.confirmEmail(code: "12345678", for: challenge, using: service)
    }

    func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }
}

/// Stands in for the three functions and records what was asked.
@MainActor
final class FakeEmailService: EmailConfirming {
    private(set) var calls: [String] = []
    /// Used up in order by the next calls. After the last one, calls succeed.
    var errors: [any Error] = []
    var isAlreadyConfirmed = false
    var expiresIn: TimeInterval = 600
    /// Runs during each call, before the answer.
    var onCall: @MainActor () async -> Void = {}

    @MainActor
    func sendCode(for purpose: EmailCodePurpose, replacing challengeID: String?, idToken: String) async throws -> EmailCodeSending {
        let target = if case let .change(address) = purpose { "change \(address)" } else { "confirm" }
        try await record("send \(target)" + (challengeID.map { " again \($0)" } ?? ""))
        if isAlreadyConfirmed { return .alreadyConfirmed }
        return .sent(EmailChallenge(id: "ch-1", purpose: purpose, expiresIn: expiresIn, resendIn: 60))
    }

    @MainActor
    func confirm(_ code: String, for challenge: EmailChallenge, idToken: String) async throws -> String {
        try await record("check \(code)")
        return if case let .change(address) = challenge.purpose { address } else { EmailSessionFixture.oldAddress }
    }

    @MainActor
    func endEmailChanges(idToken: String) async throws {
        try await record("end \(idToken)")
    }

    private func record(_ call: String) async throws {
        calls.append(call)
        await onCall()
        if !errors.isEmpty { throw errors.removeFirst() }
    }
}

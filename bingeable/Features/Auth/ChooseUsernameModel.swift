import Foundation
import Observation

/// What the username field says about the name typed so far.
nonisolated enum UsernameCheck: Equatable, Sendable {
    /// Nothing typed yet.
    case idle
    case invalid(ProfileUsername.Problem)
    case checking
    case available
    /// Already this account's.
    case yours
    case taken
    case offline
    case failed

    /// The line under the field, or nil when there's nothing to say.
    var message: String? {
        switch self {
        case .idle, .checking: nil
        case let .invalid(problem): problem.message
        case .available: "Available"
        case .yours: "That\u{2019}s yours"
        case .taken: "That username is taken. Try another."
        case .offline: "Checking needs a connection"
        case .failed: "Couldn\u{2019}t check that name"
        }
    }

    var isGood: Bool {
        self == .available || self == .yours
    }

    init(_ availability: UsernameAvailability) {
        switch availability {
        case .available: self = .available
        case .yours: self = .yours
        case .taken: self = .taken
        }
    }

    init(_ error: UsernameServiceError) {
        switch error {
        case .taken: self = .taken
        case .offline: self = .offline
        case .unavailable, .failed: self = .failed
        }
    }
}

/// Drives "Choose your username": a live check as the name is typed. The name is claimed at the
/// end of "Set up your profile", and until then it can still be changed.
@Observable
@MainActor
final class ChooseUsernameModel {
    static let checkDelay: Duration = .milliseconds(400)
    static let offlineMessage = "You\u{2019}re offline. Creating your profile needs a connection."
    static let failedMessage = "Your profile wasn\u{2019}t created. Try again."
    static let needsConnectionMessage = "Needs a connection"

    let uid: String
    let scope: ProfileScopeKey
    /// Bound to the field. `usernameDidChange()` tidies it as it's typed.
    var username = ""
    private(set) var check: UsernameCheck = .idle
    /// Continue is waiting for the name's check.
    private(set) var isConfirming = false
    private(set) var isClaiming = false
    /// Why the last claim didn't go through, unless the name was taken: `check` says that.
    private(set) var claimMessage: String?
    /// False until the app has heard from the server about this account. Until then it can't
    /// tell whether the account already has a username, so Continue stays off.
    var isAccountConfirmed = true

    @ObservationIgnored private let service: any UsernameServicing
    @ObservationIgnored private let store: ProfileSettingsStore
    @ObservationIgnored private let gate: AccountUsernameGate
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    /// The check waiting out the typing pause or running. Exposed for tests.
    @ObservationIgnored private(set) var pendingCheck: Task<Void, Never>?

    init(
        uid: String,
        scope: ProfileScopeKey,
        service: any UsernameServicing,
        store: ProfileSettingsStore,
        gate: AccountUsernameGate,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.uid = uid
        self.scope = scope
        self.service = service
        self.store = store
        self.gate = gate
        self.sleep = sleep
    }

    /// The typed name, as it would be claimed.
    var name: String { ProfileUsername.normalized(username) }

    var isOffline: Bool {
        !isAccountConfirmed || check == .offline
    }

    /// Continue may be tapped while a check is pending or couldn't run: `confirm()` checks again.
    var canContinue: Bool {
        guard isAccountConfirmed, !isConfirming, !isClaiming else { return false }
        switch check {
        case .idle, .invalid, .taken: return false
        case .checking, .available, .yours, .offline, .failed: return true
        }
    }

    /// Lowercases and tidies the field, then checks the name after a short pause.
    func usernameDidChange() {
        let typed = ProfileUsername.typed(username)
        if typed != username { username = typed }
        scheduleCheck(after: Self.checkDelay)
    }

    /// Checks again at once, for Try again and for a return to this page.
    func recheck() {
        claimMessage = nil
        scheduleCheck(after: .zero)
    }

    private func scheduleCheck(after delay: Duration) {
        pendingCheck?.cancel()
        pendingCheck = nil
        let name = name
        if name.isEmpty {
            check = .idle
            return
        }
        if let problem = ProfileUsername.problem(with: name) {
            check = .invalid(problem)
            return
        }
        check = .checking
        pendingCheck = Task { [weak self, sleep] in
            if delay > .zero {
                do { try await sleep(delay) } catch { return }
            }
            guard let self, !Task.isCancelled else { return }
            await self.runCheck(name)
        }
    }

    private func runCheck(_ name: String) async {
        let result: UsernameCheck
        do {
            result = UsernameCheck(try await service.availability(of: name, for: uid))
        } catch {
            result = UsernameCheck(error)
        }
        // Drop a result for a name that has since changed.
        guard !Task.isCancelled, self.name == name else { return }
        check = result
    }

    /// Whether sign-up can go on with the typed name. Asks the server unless it just said so.
    func confirm() async -> Bool {
        guard canContinue else { return false }
        if check.isGood { return true }
        pendingCheck?.cancel()
        pendingCheck = nil
        let name = name
        isConfirming = true
        defer { isConfirming = false }
        check = .checking
        await runCheck(name)
        return self.name == name && check.isGood
    }

    /// Shows the name the account turned out to have.
    func adopt(_ name: String) {
        pendingCheck?.cancel()
        pendingCheck = nil
        claimMessage = nil
        username = name
        check = .yours
    }

    /// Claims the name that Continue went on with. Returns whether the account now has it.
    func claim(_ name: String) async -> Bool {
        guard isAccountConfirmed, !isClaiming, ProfileUsername.problem(with: name) == nil else { return false }
        pendingCheck?.cancel()
        pendingCheck = nil
        isClaiming = true
        claimMessage = nil
        defer { isClaiming = false }
        gate.willClaim(name, uid: uid)

        do {
            try await service.claim(name, for: uid)
        } catch {
            guard await isClaimed(name, despite: error) else { return false }
        }
        // Signed out meanwhile: this device keeps nothing of the account.
        guard gate.uid == uid else { return false }

        var settings = store.storedSettings(for: scope) ?? .defaults(for: scope)
        settings.username = name
        settings.accountUID = uid
        store.applySynced(settings, scope: scope)
        gate.didClaim(name, uid: uid)
        return true
    }

    /// Whether the account has the name after all, since the answer to an earlier claim can get
    /// lost. If not, says why.
    private func isClaimed(_ name: String, despite error: UsernameServiceError) async -> Bool {
        if gate.claimedUsername(for: uid) == name { return true }
        switch error {
        case .taken:
            // The server refuses every claim this way, so ask whose the name is.
            do {
                switch try await service.availability(of: name, for: uid) {
                case .yours: return true
                case .available: claimMessage = Self.failedMessage
                case .taken: check = .taken
                }
            } catch {
                // Without an answer, it may still be this account's.
                if error == .taken { check = .taken } else { claimMessage = Self.message(for: error) }
            }
        case .offline, .unavailable, .failed:
            claimMessage = Self.message(for: error)
        }
        return false
    }

    private static func message(for error: UsernameServiceError) -> String {
        error == .offline ? offlineMessage : failedMessage
    }
}

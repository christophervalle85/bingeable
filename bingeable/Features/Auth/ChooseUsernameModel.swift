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
        case .yours: "That's yours"
        case .taken: "Taken"
        case .offline: "Checking needs a connection"
        case .failed: "Couldn't check that name"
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

/// Drives "Choose your username": a live check as the name is typed, then one claim the
/// screen waits on. An optional display name is saved after the claim succeeds.
@Observable
@MainActor
final class ChooseUsernameModel {
    static let checkDelay: Duration = .milliseconds(400)
    static let takenMessage = "That username is taken."
    static let offlineMessage = "You're offline. Choosing a username needs a connection."
    static let failedMessage = "Your username wasn't saved. Try again."
    /// A claim was refused but the name still looks free, so it wasn't someone else's.
    static let refusedMessage = "Couldn't save that name. Try again."
    static let needsConnectionMessage = "Needs a connection"

    let uid: String
    let scope: ProfileScopeKey
    /// Bound to the field. `usernameDidChange()` tidies it as it's typed.
    var username = ""
    var displayName = ""
    private(set) var check: UsernameCheck = .idle
    private(set) var isClaiming = false
    /// Why the last claim didn't go through.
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

    var displayNameProblem: ProfileDisplayName.Problem? {
        ProfileDisplayName.problem(with: displayName)
    }

    var isOffline: Bool {
        !isAccountConfirmed || check == .offline || claimMessage == Self.offlineMessage
    }

    /// The server makes the final call, so a claim may go ahead while a check is pending or
    /// couldn't run.
    var canContinue: Bool {
        guard isAccountConfirmed, !isClaiming, displayNameProblem == nil else { return false }
        switch check {
        case .idle, .invalid, .taken: return false
        case .checking, .available, .yours, .offline, .failed: return true
        }
    }

    /// Lowercases and tidies the field, then checks the name after a short pause.
    func usernameDidChange() {
        let typed = ProfileUsername.typed(username)
        if typed != username { username = typed }
        claimMessage = nil
        scheduleCheck(after: Self.checkDelay)
    }

    /// Checks again at once, for Retry.
    func retry() {
        claimMessage = nil
        scheduleCheck(after: .zero)
    }

    private func scheduleCheck(after delay: Duration) {
        pendingCheck?.cancel()
        pendingCheck = nil
        let name = ProfileUsername.normalized(username)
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

    private func runCheck(_ name: String, afterRefusedClaim: Bool = false) async {
        let result: UsernameCheck
        do {
            result = UsernameCheck(try await service.availability(of: name, for: uid))
        } catch {
            result = UsernameCheck(error)
        }
        // Drop a result for a name that has since changed.
        guard !Task.isCancelled, ProfileUsername.normalized(username) == name else { return }
        check = result
        if afterRefusedClaim, result.isGood, claimMessage == Self.takenMessage {
            claimMessage = Self.refusedMessage
        }
    }

    /// Claims the typed name and, if it works, saves the display name. Returns whether the
    /// account now has the username.
    @discardableResult
    func claim() async -> Bool {
        guard canContinue else { return false }
        let name = ProfileUsername.normalized(username)
        guard ProfileUsername.problem(with: name) == nil else { return false }
        let draftName = ProfileDisplayName.normalized(displayName)
        pendingCheck?.cancel()
        pendingCheck = nil
        isClaiming = true
        claimMessage = nil
        defer { isClaiming = false }

        do {
            try await service.claim(name, for: uid)
        } catch {
            switch error {
            case .taken:
                claimMessage = Self.takenMessage
                check = .taken
                // Someone may have just taken it, or the account already has one: look again,
                // keeping "Taken" up meanwhile.
                pendingCheck = Task { [weak self] in await self?.runCheck(name, afterRefusedClaim: true) }
            case .offline:
                claimMessage = Self.offlineMessage
                check = .offline
            case .unavailable, .failed:
                claimMessage = Self.failedMessage
            }
            return false
        }

        var settings = store.storedSettings(for: scope) ?? .defaults(for: scope)
        settings.username = name
        settings.accountUID = uid
        store.applySynced(settings, scope: scope)
        gate.didClaim(name, uid: uid)
        if !draftName.isEmpty {
            var named = store.storedSettings(for: scope) ?? settings
            named.displayName = draftName
            store.save(settings: named, scope: scope)
        }
        return true
    }
}

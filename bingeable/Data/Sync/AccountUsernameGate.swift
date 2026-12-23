import Combine
import Foundation

/// Whether the signed-in account still has to choose a username before using the app.
///
/// `ProfileSyncController` reports what each copy of `users/{uid}` says. A copy from the
/// server settles it. Until one arrives the app shows "Checking your account…"; after a short
/// wait with no server copy it shows "Choose your username" in its offline state, so an
/// account with a username doesn't flash the screen on a slow connection and an offline
/// account isn't stuck on a spinner.
@MainActor
final class AccountUsernameGate: ObservableObject {
    enum Status: Equatable {
        /// Not signed in to an account, or profile sync isn't available.
        case notRequired
        /// Waiting for the account's copy.
        case checking
        /// The account has no username yet.
        case required
        /// The account has a username.
        case satisfied
    }

    static let serverCopyGrace: Duration = .milliseconds(2_500)

    @Published private(set) var status: Status = .notRequired
    /// Whether a server copy of this account has arrived. Until then a username can't be
    /// claimed, since the account may already have one.
    @Published private(set) var hasServerCopy = false
    /// Whether sign-up has reached "Set up your profile". The username picked before it is only
    /// claimed at its end, so an account that leaves the app there chooses one again.
    @Published private(set) var isSettingUpProfile = false
    private(set) var uid: String?
    /// A name this device claimed for `uid`. Usernames can't be removed, so later copies
    /// that don't show it yet are older than the claim.
    private var claimedName: String?
    /// Every name a claim was sent for, whatever came of it. Its answer can get lost.
    private var requestedNames: Set<String> = []
    private var graceTask: Task<Void, Never>?
    private let sleep: @Sendable (Duration) async throws -> Void

    init(sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.sleep = sleep
    }

    /// Starts checking a newly signed-in account. A username already confirmed for it on this
    /// device lets it straight in.
    func begin(uid: String, knownUsername: String) {
        cancelGrace()
        self.uid = uid
        claimedName = nil
        requestedNames = []
        isSettingUpProfile = false
        hasServerCopy = false
        status = knownUsername.isEmpty ? .checking : .satisfied
        if status == .checking { startGrace(for: uid) }
    }

    /// What a copy of the account's document says its username is ("" for none).
    func accountReported(username: String, fromServer: Bool, uid: String) {
        guard uid == self.uid else { return }
        if fromServer { hasServerCopy = true }
        // The account's copy can arrive before the claim's own answer, or after that was lost.
        if !username.isEmpty, claimedName == nil {
            // One claimed here still has its profile to save, even if the person had gone back.
            // One chosen on another device leaves nothing to choose.
            isSettingUpProfile = requestedNames.contains(username)
            if isSettingUpProfile { didClaim(username, uid: uid) }
        }
        if !username.isEmpty || claimedName != nil {
            cancelGrace()
            status = .satisfied
        } else if fromServer {
            cancelGrace()
            status = .required
        } else if status == .checking, graceTask == nil {
            startGrace(for: uid)
        }
    }

    /// After the wait, an account still unconfirmed sees the screen in its offline state.
    private func startGrace(for uid: String) {
        cancelGrace()
        graceTask = Task { [weak self, sleep] in
            try? await sleep(Self.serverCopyGrace)
            guard let self, !Task.isCancelled else { return }
            self.graceTask = nil
            if self.status == .checking, self.uid == uid { self.status = .required }
        }
    }

    /// The account's copy can't be read. Without a known username, the screen that sets one
    /// is shown; it has its own retry and Sign out.
    func listenerFailed(uid: String) {
        guard uid == self.uid, status == .checking else { return }
        cancelGrace()
        status = .required
    }

    /// Profile sync isn't available in this build or run, so usernames can't be claimed.
    func syncUnavailable(uid: String) {
        guard uid == self.uid else { return }
        cancelGrace()
        status = .notRequired
    }

    /// A claim for `uid` is about to be sent.
    func willClaim(_ name: String, uid: String) {
        guard uid == self.uid else { return }
        requestedNames.insert(name)
    }

    /// A claim for `uid` succeeded. "Set up your profile" stays until the profile is saved too.
    func didClaim(_ name: String, uid: String) {
        guard uid == self.uid else { return }
        cancelGrace()
        claimedName = name
        status = .satisfied
    }

    /// A username was picked, but not claimed yet.
    func beginProfileSetUp(uid: String) {
        guard uid == self.uid, status == .required else { return }
        isSettingUpProfile = true
    }

    /// The profile was created, or the person went back to choose another username.
    func endProfileSetUp(uid: String) {
        guard uid == self.uid else { return }
        isSettingUpProfile = false
    }

    func claimedUsername(for uid: String) -> String? {
        uid == self.uid ? claimedName : nil
    }

    /// Signed out or back to guest.
    func end() {
        cancelGrace()
        uid = nil
        claimedName = nil
        requestedNames = []
        isSettingUpProfile = false
        hasServerCopy = false
        status = .notRequired
    }

    private func cancelGrace() {
        graceTask?.cancel()
        graceTask = nil
    }
}

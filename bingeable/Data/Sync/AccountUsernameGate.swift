import Combine
import Foundation

/// Whether the signed-in account still has to choose a username before using the app.
///
/// `ProfileSyncController` reports what each copy of `users/{uid}` says. A copy from the
/// server settles it. A cached copy with no username is trusted only after a short wait, so an
/// account that has one doesn't flash the "Choose your username" screen while the server's
/// copy is on its way, and an offline account still reaches the screen.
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

    static let cachedCopyGrace: Duration = .milliseconds(2_500)

    @Published private(set) var status: Status = .notRequired
    private(set) var uid: String?
    /// A name this device claimed for `uid`. Usernames can't be removed, so later copies
    /// that don't show it yet are older than the claim.
    private var claimedName: String?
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
        status = knownUsername.isEmpty ? .checking : .satisfied
    }

    /// What a copy of the account's document says its username is ("" for none).
    func accountReported(username: String, fromServer: Bool, uid: String) {
        guard uid == self.uid else { return }
        if !username.isEmpty || claimedName != nil {
            cancelGrace()
            status = .satisfied
        } else if fromServer {
            cancelGrace()
            status = .required
        } else if status == .checking, graceTask == nil {
            graceTask = Task { [weak self, sleep] in
                try? await sleep(Self.cachedCopyGrace)
                guard let self, !Task.isCancelled else { return }
                self.graceTask = nil
                if self.status == .checking, self.uid == uid { self.status = .required }
            }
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

    /// A claim for `uid` succeeded.
    func didClaim(_ name: String, uid: String) {
        guard uid == self.uid else { return }
        cancelGrace()
        claimedName = name
        status = .satisfied
    }

    func claimedUsername(for uid: String) -> String? {
        uid == self.uid ? claimedName : nil
    }

    /// Signed out or back to guest.
    func end() {
        cancelGrace()
        uid = nil
        claimedName = nil
        status = .notRequired
    }

    private func cancelGrace() {
        graceTask?.cancel()
        graceTask = nil
    }
}

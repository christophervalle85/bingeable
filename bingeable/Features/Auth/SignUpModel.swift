import Foundation
import Observation

/// The two steps after Create account: "Choose your username", then "Set up your profile".
/// Nothing is saved until the end of the second, so going back can still change the username.
@Observable
@MainActor
final class SignUpModel {
    let username: ChooseUsernameModel
    /// Nil until a username has been picked.
    private(set) var profile: EditProfileModel?
    private(set) var isCreating = false
    /// The person returned to choose another username, and hasn't yet.
    private var isChoosingAgain = false
    /// Set when an earlier username turned out to be saved after all.
    private var savedNameMessage: String?
    /// Why the profile isn't created yet.
    var message: String? { savedNameMessage ?? username.claimMessage }

    @ObservationIgnored private let store: ProfileSettingsStore
    @ObservationIgnored private let gate: AccountUsernameGate

    init(username: ChooseUsernameModel, store: ProfileSettingsStore, gate: AccountUsernameGate) {
        self.username = username
        self.store = store
        self.gate = gate
    }

    /// The app shows another screen while it finds out whether the account still exists, and
    /// what was typed goes with it. Sign-up then starts over.
    func start() {
        if profile == nil { gate.endProfileSetUp(uid: username.uid) }
    }

    /// Call when what is known about the account's username changed.
    func accountChanged() {
        start()
        adoptClaimedUsername()
    }

    func continueToProfile() async {
        guard await username.confirm() else { return }
        if let profile, profile.hasChanges || profile.isLoadingPhoto {
            profile.chooseUsername(username.name)
        } else {
            profile = EditProfileModel(store: store, scope: username.scope, chosenUsername: username.name)
        }
        isChoosingAgain = false
        gate.beginProfileSetUp(uid: username.uid)
    }

    /// Shows the username the account turned out to have. The answer to a claim can get lost, and a
    /// name picked after that can't replace the one that was saved. Returns whether that is news to
    /// the person, which the page then says.
    @discardableResult
    private func adoptClaimedUsername() -> Bool {
        guard let profile, let name = gate.claimedUsername(for: username.uid),
              isChoosingAgain || name != profile.username else { return false }
        isChoosingAgain = false
        username.adopt(name)
        profile.chooseUsername(name)
        savedNameMessage = "Your username was already saved as @\(name)."
        return true
    }

    /// Not once the username is claimed, which only leaves the profile to save.
    var canGoBack: Bool {
        !isCreating && gate.claimedUsername(for: username.uid) == nil
    }

    func goBack() {
        guard gate.isSettingUpProfile, canGoBack else { return }
        isChoosingAgain = true
        gate.endProfileSetUp(uid: username.uid)
        username.recheck()
    }

    /// Claims the username, then saves the profile. A name that was taken meanwhile leads back to
    /// choosing one; anything else that goes wrong stays on the page, which says why.
    func createProfile(currentScope: @escaping @MainActor () -> ProfileScopeKey) async {
        guard gate.isSettingUpProfile, let profile, profile.isReady, !isCreating else { return }
        // Creates nothing under a name the person hasn't seen.
        if adoptClaimedUsername() { return }
        isCreating = true
        defer { isCreating = false }
        if gate.claimedUsername(for: username.uid) == nil, await !username.claim(profile.username) {
            if username.check == .taken, gate.claimedUsername(for: username.uid) == nil {
                isChoosingAgain = true
                gate.endProfileSetUp(uid: username.uid)
            }
            return
        }
        if profile.hasChanges {
            guard await profile.save(currentScope: currentScope) == .saved else { return }
        }
        gate.endProfileSetUp(uid: username.uid)
    }
}

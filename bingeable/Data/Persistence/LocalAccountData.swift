import Foundation

/// An account that has just stopped being signed in without the person signing out.
struct EndedAccount: Equatable {
    enum Reason: Equatable {
        /// The account no longer exists.
        case deleted
        /// Firebase ended the session for another reason, or didn't say why.
        case sessionEnded
    }

    let uid: String
    let email: String?
    let reason: Reason
    /// Deleted from this device, so the person was told what goes with it.
    var wasRequestedHere = false
}

/// Removes what this device keeps for one account. Guest data and other accounts' data stay.
@MainActor
struct LocalAccountData {
    let libraryStorage: LibraryStorage
    let libraryStore: LibraryStore
    let profileSettingsStore: ProfileSettingsStore
    let readinessStore: any LibraryReadinessPersisting
    let showDetailSnapshots: ShowDetailSnapshotStore
    var defaults: UserDefaults = .standard

    /// Returns whether it worked. Safe to repeat.
    @discardableResult
    func accountDidEnd(_ account: EndedAccount) -> Bool {
        switch account.reason {
        case .deleted:
            // Unsent edits go too: there is no account left to send them to. Shows that were still
            // to be added to it may stay as a guest's.
            libraryStorage.accountWasDeleted(uid: account.uid, wasRequestedHere: account.wasRequestedHere)
            let areRowsGone = libraryStore.removeAllRows(
                ofAccount: account.uid, wasDeletedHere: account.wasRequestedHere
            )
            if areRowsGone { libraryStorage.accountRowsWereRemoved(uid: account.uid) }
            profileSettingsStore.removeDeviceCopy(
                for: ProfileScopeKey(accountUID: account.uid, email: account.email), ownedBy: account.uid
            )
            readinessStore.remove(scopeID: account.uid)
            showDetailSnapshots.removeAll()
            FirestoreCacheReset.request(in: defaults)
            // With nothing open, storage removes them as soon as something is.
            return areRowsGone || libraryStorage.place == nil
        case .sessionEnded:
            // The profile copy was handled when profile sync stopped, as on any sign-out.
            libraryStorage.accountSessionEnded(uid: account.uid)
            if libraryStore.removeConfirmedRows(ofAccount: account.uid) {
                libraryStorage.endedSessionRowsWereRemoved(uid: account.uid)
            }
            return true
        }
    }
}

/// Firestore's disk cache can hold documents of a deleted account. Clearing it while the app is
/// using Firestore breaks the next sign-in, so it is cleared at the next launch, before first use.
enum FirestoreCacheReset {
    static let key = "firestore.clearCacheAtLaunch"

    static func request(in defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: key)
    }

    /// Runs `clear` if a clear was requested, and forgets the request only once it worked.
    static func performIfRequested(in defaults: UserDefaults = .standard, clear: () -> Bool) {
        guard defaults.bool(forKey: key), clear() else { return }
        defaults.removeObject(forKey: key)
    }
}

import Foundation
import Observation

/// Drives "Set up your profile" and the Edit profile panel. It works on a draft and touches the
/// store only on Save.
///
/// The scope is captured when the screen opens. If the signed-in account changes
/// while it is open, it closes without saving. The username is only shown: it is
/// chosen once, on its own screen, and never changes.
@Observable
@MainActor
final class EditProfileModel {
    enum PendingPhoto: Equatable {
        case unchanged
        /// Photo library data waiting to be resized on Save.
        case replace(Data)
        case remove
    }

    enum SaveResult: Equatable {
        case saved
        /// The account changed while the sheet was open; nothing was saved.
        case scopeChanged
        case failed
    }

    let scope: ProfileScopeKey
    /// Starts as the username for an account without a name. Left like that, or emptied, no name
    /// is saved, and the You tab shows the username.
    var displayName: String
    var bio: String
    private(set) var pendingPhoto: PendingPhoto = .unchanged
    private(set) var isSaving = false
    /// A picked photo is being read.
    private(set) var isLoadingPhoto = false
    private(set) var photoErrorMessage: String?

    @ObservationIgnored private let store: ProfileSettingsStore
    /// Goes up with every photo picked, removed or given up, so that a slow one can't come back.
    @ObservationIgnored private var photoLoad = 0
    /// The saved settings the draft started from.
    private let original: ProfileSettings
    /// During sign-up, the username picked but not claimed yet. "" otherwise.
    private var chosenUsername: String

    init(store: ProfileSettingsStore, scope: ProfileScopeKey, chosenUsername: String = "") {
        self.store = store
        self.scope = scope
        let settings = store.storedSettings(for: scope) ?? .defaults(for: scope)
        self.original = settings
        self.chosenUsername = chosenUsername
        self.displayName = Self.filledName(settings, chosenUsername: chosenUsername)
        self.bio = settings.profileBio
    }

    private static func filledName(_ settings: ProfileSettings, chosenUsername: String) -> String {
        if !settings.displayName.isEmpty { return settings.displayName }
        return chosenUsername.isEmpty ? settings.username : chosenUsername
    }

    /// The name the box starts with.
    private var filledName: String {
        Self.filledName(original, chosenUsername: chosenUsername)
    }

    /// Another username was picked. A name that was only filled in follows it.
    func chooseUsername(_ username: String) {
        let isUntouched = displayName == filledName
        chosenUsername = username
        if isUntouched { displayName = filledName }
    }

    /// The account's username, only shown. "" only until the account's copy arrives.
    var username: String {
        if !chosenUsername.isEmpty { return chosenUsername }
        return original.username.isEmpty ? latest.username : original.username
    }

    /// What is saved now, which may be newer than what the draft started from.
    private var latest: ProfileSettings {
        store.storedSettings(for: scope) ?? original
    }

    var displayNameError: String? {
        // A name that came from the account unchanged is kept even if it predates the rules.
        guard isNameChanged, !draftDisplayName.isEmpty else { return nil }
        return ProfileDisplayName.problem(with: displayName)?.message
    }

    var bioError: String? {
        // A bio that came from the account unchanged is kept even if it predates the rules.
        guard isBioChanged else { return nil }
        return ProfileBio.problem(with: bio)?.message
    }

    /// Characters counted against the limit, as they will be saved.
    var bioLength: Int {
        normalizedBio.count
    }

    var isBioCounterShown: Bool {
        bioLength > 0
    }

    var isBioOverLimit: Bool {
        bioLength > ProfileBio.maxLength
    }

    /// The saved photo, unless the draft replaces or removes it. The account's own can still be
    /// downloading when the screen opens.
    var savedPhotoURL: URL? {
        pendingPhoto == .unchanged ? store.photoURL(for: latest, scope: scope) : nil
    }

    var pendingPhotoData: Data? {
        if case let .replace(data) = pendingPhoto { return data }
        return nil
    }

    var hasPhoto: Bool {
        switch pendingPhoto {
        case .unchanged: savedPhotoURL != nil
        case .replace: true
        case .remove: false
        }
    }

    var hasChanges: Bool {
        pendingPhoto != .unchanged
            || isNameChanged
            || isBioChanged
    }

    var canSave: Bool {
        isReady && hasChanges
    }

    /// Nothing in the draft is wrong or still on its way.
    var isReady: Bool {
        !isSaving && !isLoadingPhoto && displayNameError == nil && bioError == nil
    }

    /// Reads a photo picked from the library into the draft.
    func loadPhoto(_ load: () async -> Data?) async {
        cancelPhotoLoad()
        let current = photoLoad
        isLoadingPhoto = true
        photoErrorMessage = nil
        let data = await load()
        guard current == photoLoad else { return }
        isLoadingPhoto = false
        if let data {
            choosePhoto(data)
        } else {
            photoErrorMessage = "This photo can\u{2019}t be loaded. Try another one."
        }
    }

    /// Gives up on the photo being read and keeps the one shown before.
    func cancelPhotoLoad() {
        photoLoad += 1
        isLoadingPhoto = false
    }

    func choosePhoto(_ data: Data) {
        photoErrorMessage = nil
        pendingPhoto = .replace(data)
    }

    func removePhoto() {
        cancelPhotoLoad()
        photoErrorMessage = nil
        pendingPhoto = latest.photoFileName == nil ? .unchanged : .remove
    }

    /// Whether the sheet must close because the account is no longer the one it opened for.
    func shouldClose(currentScope: ProfileScopeKey) -> Bool {
        currentScope != scope
    }

    /// Discards the draft. The store is not touched.
    /// Ignored while a save is running; the panel can't close then.
    func cancel() {
        guard !isSaving else { return }
        cancelPhotoLoad()
        pendingPhoto = .unchanged
        displayName = filledName
        bio = original.profileBio
        photoErrorMessage = nil
    }

    func save(currentScope: @escaping @MainActor () -> ProfileScopeKey) async -> SaveResult {
        guard currentScope() == scope else { return .scopeChanged }
        guard canSave else { return .failed }
        // The draft as it was when Save was tapped. Nothing below reads the editable
        // fields again, so a reset partway through can't change what is saved.
        // Nil for a field the draft didn't change, so a newer copy from the account, stored
        // while the page was open, isn't overwritten with the one the page opened with.
        let draftName = isNameChanged ? draftDisplayName : nil
        let draftBio = isBioChanged ? normalizedBio : nil
        let draftPhoto = pendingPhoto
        isSaving = true
        defer { isSaving = false }

        var newPhotoFileName: String?
        if case let .replace(data) = draftPhoto {
            do {
                newPhotoFileName = try await store.photoStore.storePickedPhoto(data, for: scope)
            } catch {
                photoErrorMessage = "This photo can\u{2019}t be used. Try another one."
                return .failed
            }
        }
        guard currentScope() == scope else {
            if let newPhotoFileName { store.photoStore.delete(fileName: newPhotoFileName) }
            return .scopeChanged
        }

        // Read after the photo step so a service toggled meanwhile is kept.
        var settings = store.storedSettings(for: scope) ?? original
        if let draftName { settings.displayName = draftName }
        if let draftBio { settings.profileBio = draftBio }
        switch draftPhoto {
        case .unchanged: break
        case .remove: settings.photoFileName = nil
        case .replace: settings.photoFileName = newPhotoFileName
        }
        store.save(settings: settings, scope: scope)
        return .saved
    }

    /// The name as it will be saved: none when it's only the username again.
    private var draftDisplayName: String {
        let name = ProfileDisplayName.normalized(displayName)
        return name == username && name != original.displayName ? "" : name
    }

    /// The name the screen opened with, left untouched, never counts as an edit either.
    private var isNameChanged: Bool {
        displayName != filledName && draftDisplayName != original.displayName
    }

    private var normalizedBio: String {
        ProfileBio.normalized(bio)
    }

    /// The account's own bio, left untouched, never counts as an edit, even if tidying would
    /// change it.
    private var isBioChanged: Bool {
        bio != original.profileBio && normalizedBio != original.profileBio
    }
}

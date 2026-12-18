import Foundation
import Observation

/// Drives the Edit profile panel. It works on a draft and touches the store only on Save.
///
/// The scope is captured when the panel opens. If the signed-in account changes
/// while it is open, the panel closes without saving. A username is chosen once:
/// after that the model never changes it.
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
    var displayName: String
    var username: String
    private(set) var pendingPhoto: PendingPhoto = .unchanged
    private(set) var isSaving = false
    private(set) var photoErrorMessage: String?

    @ObservationIgnored private let store: ProfileSettingsStore
    /// The saved settings the draft started from. Replaced when a username turns out to
    /// be set already, so the panel shows it locked.
    private var original: ProfileSettings
    /// Shown by the username when Save found the account already had one.
    private(set) var usernameNotice: String?

    init(store: ProfileSettingsStore, scope: ProfileScopeKey) {
        self.store = store
        self.scope = scope
        let settings = store.storedSettings(for: scope) ?? .defaults(for: scope)
        self.original = settings
        self.displayName = settings.displayName
        self.username = settings.username
    }

    /// Whether the account already has a username. It is shown but can't be edited.
    var isUsernameLocked: Bool {
        !original.username.isEmpty
    }

    /// The username the account keeps, or "" when it has none yet.
    var lockedUsername: String {
        original.username
    }

    /// Whether Save would set the username for the first time, which needs confirming.
    var choosesUsername: Bool {
        !isUsernameLocked && !ProfileUsername.normalized(username).isEmpty
    }

    var usernameError: ProfileUsername.Problem? {
        isUsernameLocked ? nil : ProfileUsername.problem(with: username)
    }

    var displayNameError: String? {
        let count = displayName.trimmingCharacters(in: .whitespacesAndNewlines).count
        return count > ProfileSettings.displayNameMaxLength
            ? "Use \(ProfileSettings.displayNameMaxLength) characters or fewer."
            : nil
    }

    /// The saved photo, unless the draft replaces or removes it.
    var savedPhotoURL: URL? {
        pendingPhoto == .unchanged ? store.photoURL(for: original, scope: scope) : nil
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
            || trimmedDisplayName != original.displayName
            || choosesUsername
    }

    var canSave: Bool {
        !isSaving && hasChanges && usernameError == nil && displayNameError == nil
    }

    func choosePhoto(_ data: Data) {
        photoErrorMessage = nil
        pendingPhoto = .replace(data)
    }

    func removePhoto() {
        photoErrorMessage = nil
        pendingPhoto = original.photoFileName == nil ? .unchanged : .remove
    }

    /// Whether the sheet must close because the account is no longer the one it opened for.
    func shouldClose(currentScope: ProfileScopeKey) -> Bool {
        currentScope != scope
    }

    /// Discards the draft. The store is not touched.
    /// Ignored while a save is running; the panel can't close then.
    func cancel() {
        guard !isSaving else { return }
        pendingPhoto = .unchanged
        displayName = original.displayName
        username = original.username
        photoErrorMessage = nil
    }

    func save(currentScope: @escaping @MainActor () -> ProfileScopeKey) async -> SaveResult {
        guard currentScope() == scope else { return .scopeChanged }
        guard canSave else { return .failed }
        // The draft as it was when Save was tapped. Nothing below reads the editable
        // fields again, so a reset partway through can't change what is saved.
        let draftName = trimmedDisplayName
        let draftPhoto = pendingPhoto
        let draftUsername = choosesUsername ? ProfileUsername.normalized(username) : ""
        if takeAccountUsernameIfSet(over: draftUsername) { return .failed }
        isSaving = true
        defer { isSaving = false }

        var newPhotoFileName: String?
        if case let .replace(data) = draftPhoto {
            do {
                newPhotoFileName = try await store.photoStore.storePickedPhoto(data, for: scope)
            } catch {
                photoErrorMessage = "This photo can't be used. Try another one."
                return .failed
            }
        }
        guard currentScope() == scope else {
            if let newPhotoFileName { store.photoStore.delete(fileName: newPhotoFileName) }
            return .scopeChanged
        }

        // A username synced while the photo was being prepared.
        if takeAccountUsernameIfSet(over: draftUsername) {
            if let newPhotoFileName { store.photoStore.delete(fileName: newPhotoFileName) }
            return .failed
        }

        // Read after the photo step so a service toggled meanwhile is kept.
        var settings = store.storedSettings(for: scope) ?? original
        settings.displayName = draftName
        if settings.username.isEmpty, !draftUsername.isEmpty {
            settings.username = draftUsername
        }
        switch draftPhoto {
        case .unchanged: break
        case .remove: settings.photoFileName = nil
        case .replace: settings.photoFileName = newPhotoFileName
        }
        store.save(settings: settings, scope: scope)
        return .saved
    }

    /// When a username was typed but the account already has a different one (it synced
    /// while the panel was open), keeps the account's, shows it locked with a notice, and
    /// returns true so nothing is saved yet. The rest of the draft stays for another Save.
    private func takeAccountUsernameIfSet(over draftUsername: String) -> Bool {
        guard !draftUsername.isEmpty,
              let stored = store.storedSettings(for: scope),
              !stored.username.isEmpty,
              stored.username != draftUsername else { return false }
        original.username = stored.username
        username = stored.username
        usernameNotice = "Your account already has @\(stored.username)."
        return true
    }

    private var trimmedDisplayName: String {
        displayName.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

import Foundation
import Observation

/// Drives the Edit profile panel. It works on a draft and touches the store only on Save.
///
/// The scope is captured when the panel opens. If the signed-in account changes
/// while it is open, the panel closes without saving. The username is only shown: it is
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
    var displayName: String
    var bio: String
    /// Picked genres, in pick order.
    private(set) var genreIDs: [Int]
    /// Set when a pick past the limit was refused; cleared by the next change to the picks.
    private(set) var isGenreLimitNoticeShown = false
    /// Counts refused picks, so each one can be announced even while the notice already shows.
    private(set) var refusedGenrePicks = 0
    private(set) var pendingPhoto: PendingPhoto = .unchanged
    private(set) var isSaving = false
    private(set) var photoErrorMessage: String?

    @ObservationIgnored private let store: ProfileSettingsStore
    /// The saved settings the draft started from.
    private let original: ProfileSettings

    init(store: ProfileSettingsStore, scope: ProfileScopeKey) {
        self.store = store
        self.scope = scope
        let settings = store.storedSettings(for: scope) ?? .defaults(for: scope)
        self.original = settings
        self.displayName = settings.displayName
        self.bio = settings.profileBio
        self.genreIDs = settings.favoriteGenreIDs
    }

    /// The account's username, shown locked. "" only until the account's copy arrives.
    var username: String {
        store.storedSettings(for: scope)?.username ?? original.username
    }

    var displayNameError: String? {
        // A name that came from the account unchanged is kept even if it predates the rules.
        guard trimmedDisplayName != original.displayName else { return nil }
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
        bioLength >= ProfileBio.counterThreshold
    }

    var isBioOverLimit: Bool {
        bioLength > ProfileBio.maxLength
    }

    /// The draft as the profile will show it.
    var previewBio: String {
        normalizedBio
    }

    var previewDisplayName: String {
        trimmedDisplayName
    }

    func isGenreSelected(_ id: Int) -> Bool {
        genreIDs.contains(id)
    }

    /// Adds or removes a pick. A pick past the limit is refused and shows a notice instead.
    func toggleGenre(_ id: Int) {
        if let index = genreIDs.firstIndex(of: id) {
            genreIDs.remove(at: index)
            isGenreLimitNoticeShown = false
            return
        }
        guard ProfileGenreOption.name(for: id) != nil else { return }
        guard genreIDs.count < ProfileGenreOption.maxPicks else {
            isGenreLimitNoticeShown = true
            refusedGenrePicks += 1
            return
        }
        genreIDs.append(id)
        isGenreLimitNoticeShown = false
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
            || isBioChanged
            || genreIDs != original.favoriteGenreIDs
    }

    var canSave: Bool {
        !isSaving && hasChanges && displayNameError == nil && bioError == nil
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
        bio = original.profileBio
        genreIDs = original.favoriteGenreIDs
        isGenreLimitNoticeShown = false
        photoErrorMessage = nil
    }

    func save(currentScope: @escaping @MainActor () -> ProfileScopeKey) async -> SaveResult {
        guard currentScope() == scope else { return .scopeChanged }
        guard canSave else { return .failed }
        // The draft as it was when Save was tapped. Nothing below reads the editable
        // fields again, so a reset partway through can't change what is saved.
        let draftName = trimmedDisplayName
        // Nil for a field the draft didn't change, so a newer copy from the account, stored
        // while the page was open, isn't overwritten with the one the page opened with.
        let draftBio = isBioChanged ? normalizedBio : nil
        let draftGenres = genreIDs != original.favoriteGenreIDs ? genreIDs : nil
        let draftPhoto = pendingPhoto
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

        // Read after the photo step so a service toggled meanwhile is kept.
        var settings = store.storedSettings(for: scope) ?? original
        settings.displayName = draftName
        if let draftBio { settings.profileBio = draftBio }
        if let draftGenres { settings.favoriteGenreIDs = draftGenres }
        switch draftPhoto {
        case .unchanged: break
        case .remove: settings.photoFileName = nil
        case .replace: settings.photoFileName = newPhotoFileName
        }
        store.save(settings: settings, scope: scope)
        return .saved
    }

    private var trimmedDisplayName: String {
        ProfileDisplayName.normalized(displayName)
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

import Combine
import Foundation
import os

struct ProfileProviderOption: Identifiable, Hashable {
    let id: Int
    let name: String
    let symbolName: String
    /// The service's TMDB logo, the same image Where to watch shows. Max uses the logo of its
    /// current listing (1899); `WatchServiceGrouping` matches the saved 384 to it.
    let logoPath: String?

    static let curatedOptions: [ProfileProviderOption] = [
        ProfileProviderOption(id: 8, name: "Netflix", symbolName: "n.circle.fill", logoPath: "/pbpMk2JmcoNnQwx5JGpXngfoWtp.jpg"),
        ProfileProviderOption(id: 15, name: "Hulu", symbolName: "h.circle.fill", logoPath: "/bxBlRPEPpMVDc4jMhSrTf2339DW.jpg"),
        ProfileProviderOption(id: 384, name: "Max", symbolName: "m.circle.fill", logoPath: "/fksCUZ9QDWZMUwL2LgMtLckROUN.jpg"),
        ProfileProviderOption(id: 9, name: "Prime Video", symbolName: "p.circle.fill", logoPath: "/pvske1MyAoymrs5bguRfVqYiM9a.jpg"),
        ProfileProviderOption(id: 350, name: "Apple TV+", symbolName: "apple.logo", logoPath: "/6uhKBfmtzFqOcLousHwZuzcrScK.jpg"),
        ProfileProviderOption(id: 337, name: "Disney+", symbolName: "d.circle.fill", logoPath: "/97yvRBw1GzX7fXprcF80er19ot.jpg"),
        ProfileProviderOption(id: 386, name: "Peacock", symbolName: "bird.fill", logoPath: "/2aGrp1xw3qhwCYvNGAJZPdjfeeX.jpg"),
        ProfileProviderOption(id: 531, name: "Paramount+", symbolName: "mountain.2.fill", logoPath: "/h5DcR0J2EESLitnhR8xLG1QymTE.jpg")
    ]
}

nonisolated enum ProfileScopeKey: Hashable, Sendable {
    case signedIn(String)
    case guest
    case signedOut

    /// The scope of a signed-in account. Matches `SessionManager.profileScopeIdentifier`.
    init(accountUID uid: String, email: String?) {
        self = .signedIn(email ?? uid)
    }

    init(identifier: String) {
        switch identifier {
        case "guest":
            self = .guest
        case "signed_out":
            self = .signedOut
        default:
            self = .signedIn(identifier)
        }
    }

    var storageKey: String {
        switch self {
        case let .signedIn(email):
            return "signed_in:\(email)"
        case .guest:
            return "guest"
        case .signedOut:
            return "signed_out"
        }
    }

    /// An account has no name until one is chosen; the You tab shows its username instead.
    var defaultDisplayName: String {
        switch self {
        case .signedIn:
            return ""
        case .guest:
            return "Guest"
        case .signedOut:
            return "Viewer"
        }
    }
}

enum ProfileAvatarStyle: String, Codable, CaseIterable, Identifiable {
    case classic
    case cinema
    case sparkle

    var id: String { rawValue }

    var title: String {
        switch self {
        case .classic:
            return "Classic"
        case .cinema:
            return "Cinema"
        case .sparkle:
            return "Sparkle"
        }
    }

    var symbolName: String {
        switch self {
        case .classic:
            return "person.crop.circle.fill"
        case .cinema:
            return "film.circle.fill"
        case .sparkle:
            return "sparkles"
        }
    }
}

struct ProfileSettings: Codable, Equatable {
    var displayName: String
    var avatarStyle: ProfileAvatarStyle
    /// A bio typed by older versions, before bios synced. Kept only so those settings
    /// round-trip: it is never shown or sent. The synced bio is `profileBio`.
    var bio: String
    var subscribedProviderIDs: Set<Int>
    var username: String
    /// A file name inside the profile photo directory, never a path.
    var photoFileName: String?
    /// The account these settings were last synced with.
    var accountUID: String?
    /// The server time of the account photo this device last stored or sent.
    var photoUpdatedAt: Date?
    /// An edit on this device the account hasn't confirmed yet.
    var hasUnsyncedChanges: Bool
    /// A photo change on this device the account hasn't confirmed yet.
    var hasUnsyncedPhoto: Bool
    /// When this device last edited the profile. Only identifies an edit; it is
    /// never compared with server time.
    var editedAt: Date?
    /// The account's `updatedAt` (server time) in the last copy this device saw.
    var serverUpdatedAt: Date?
    /// `serverUpdatedAt` when the unsynced edits began. The edits are sent only
    /// while the account is still at or before this time.
    var syncBaseline: Date?
    /// Set once someone saves a profile edit on this device. Until then a name equal to the
    /// email's first part is the old automatic default, not a name they chose.
    var hasEditedProfile: Bool
    /// The bio shown on the You tab and synced with the account. "" means none.
    var profileBio: String
    /// Curated TMDB genre ids, in the order they were picked.
    var favoriteGenreIDs: [Int]
    /// The bio was edited on this device and the account hasn't confirmed it. Only then is it
    /// sent: a device that never saw the account's bio must not send its own empty one.
    var hasUnsyncedBio: Bool
    /// The same for the favorite genres.
    var hasUnsyncedGenres: Bool

    init(
        displayName: String,
        avatarStyle: ProfileAvatarStyle,
        bio: String,
        subscribedProviderIDs: Set<Int>,
        username: String = "",
        photoFileName: String? = nil,
        accountUID: String? = nil,
        photoUpdatedAt: Date? = nil,
        hasUnsyncedChanges: Bool = false,
        hasUnsyncedPhoto: Bool = false,
        editedAt: Date? = nil,
        serverUpdatedAt: Date? = nil,
        syncBaseline: Date? = nil,
        hasEditedProfile: Bool = false,
        profileBio: String = "",
        favoriteGenreIDs: [Int] = [],
        hasUnsyncedBio: Bool = false,
        hasUnsyncedGenres: Bool = false
    ) {
        self.displayName = displayName
        self.avatarStyle = avatarStyle
        self.bio = bio
        self.subscribedProviderIDs = subscribedProviderIDs
        self.username = username
        self.photoFileName = photoFileName
        self.accountUID = accountUID
        self.photoUpdatedAt = photoUpdatedAt
        self.hasUnsyncedChanges = hasUnsyncedChanges
        self.hasUnsyncedPhoto = hasUnsyncedPhoto
        self.editedAt = editedAt
        self.serverUpdatedAt = serverUpdatedAt
        self.syncBaseline = syncBaseline
        self.hasEditedProfile = hasEditedProfile
        self.profileBio = profileBio
        self.favoriteGenreIDs = favoriteGenreIDs
        self.hasUnsyncedBio = hasUnsyncedBio
        self.hasUnsyncedGenres = hasUnsyncedGenres
    }

    private enum CodingKeys: String, CodingKey {
        case displayName
        case avatarStyle
        case bio
        case subscribedProviderIDs
        case username
        case photoFileName
        case accountUID
        case photoUpdatedAt
        case hasUnsyncedChanges
        case hasUnsyncedPhoto
        case editedAt
        case serverUpdatedAt
        case syncBaseline
        case hasEditedProfile
        case profileBio
        case favoriteGenreIDs
        case hasUnsyncedBio
        case hasUnsyncedGenres
    }

    // A failed decode discards every saved scope, so each key is optional and
    // falls back to its default instead of throwing.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        displayName = (try? container.decodeIfPresent(String.self, forKey: .displayName)) ?? ""
        avatarStyle = (try? container.decodeIfPresent(ProfileAvatarStyle.self, forKey: .avatarStyle)) ?? .classic
        bio = (try? container.decodeIfPresent(String.self, forKey: .bio)) ?? ""
        subscribedProviderIDs = (try? container.decodeIfPresent(Set<Int>.self, forKey: .subscribedProviderIDs)) ?? []
        username = (try? container.decodeIfPresent(String.self, forKey: .username)) ?? ""
        photoFileName = try? container.decodeIfPresent(String.self, forKey: .photoFileName)
        accountUID = try? container.decodeIfPresent(String.self, forKey: .accountUID)
        photoUpdatedAt = try? container.decodeIfPresent(Date.self, forKey: .photoUpdatedAt)
        hasUnsyncedChanges = (try? container.decodeIfPresent(Bool.self, forKey: .hasUnsyncedChanges)) ?? false
        hasUnsyncedPhoto = (try? container.decodeIfPresent(Bool.self, forKey: .hasUnsyncedPhoto)) ?? false
        editedAt = try? container.decodeIfPresent(Date.self, forKey: .editedAt)
        serverUpdatedAt = try? container.decodeIfPresent(Date.self, forKey: .serverUpdatedAt)
        syncBaseline = try? container.decodeIfPresent(Date.self, forKey: .syncBaseline)
        hasEditedProfile = (try? container.decodeIfPresent(Bool.self, forKey: .hasEditedProfile)) ?? false
        profileBio = (try? container.decodeIfPresent(String.self, forKey: .profileBio)) ?? ""
        favoriteGenreIDs = (try? container.decodeIfPresent([Int].self, forKey: .favoriteGenreIDs)) ?? []
        hasUnsyncedBio = (try? container.decodeIfPresent(Bool.self, forKey: .hasUnsyncedBio)) ?? false
        hasUnsyncedGenres = (try? container.decodeIfPresent(Bool.self, forKey: .hasUnsyncedGenres)) ?? false
    }

    /// Whether anything this device could send differs from the defaults for the scope.
    /// The username isn't counted: it belongs to the account.
    func hasContent(for scope: ProfileScopeKey) -> Bool {
        displayName != scope.defaultDisplayName
            || !subscribedProviderIDs.isEmpty
            || photoFileName != nil
            || !profileBio.isEmpty
            || !favoriteGenreIDs.isEmpty
    }

    static func defaults(for scope: ProfileScopeKey) -> ProfileSettings {
        ProfileSettings(
            displayName: scope.defaultDisplayName,
            avatarStyle: .classic,
            bio: "",
            subscribedProviderIDs: []
        )
    }
}

/// A user edit saved to the store. Synced copies applied from the account are not reported.
struct ProfileSettingsChange {
    let scope: ProfileScopeKey
    let previous: ProfileSettings
    let current: ProfileSettings
}

@MainActor
final class ProfileSettingsStore: ObservableObject {
    @Published private(set) var currentSettings: ProfileSettings = .defaults(for: .guest)
    private(set) var currentScope: ProfileScopeKey = .guest

    /// Emits after each user edit (save or service toggle), for account sync.
    let localChanges = PassthroughSubject<ProfileSettingsChange, Never>()
    let photoStore: ProfilePhotoStore

    private let defaults: UserDefaults
    private let logger = Logger(subsystem: "bingeable", category: "Profile")

    private enum Keys {
        static let settingsByScope = "profile.settings.byScope.v1"
    }

    private let now: () -> Date

    init(
        defaults: UserDefaults = .standard,
        photoStore: ProfilePhotoStore = ProfilePhotoStore(),
        now: @escaping () -> Date = Date.init
    ) {
        self.defaults = defaults
        self.photoStore = photoStore
        self.now = now
    }

    func load(scope: ProfileScopeKey) -> ProfileSettings {
        var byScope = loadSettingsByScope()
        let loaded = byScope[scope.storageKey] ?? ProfileSettings.defaults(for: scope)
        let normalized = normalizedSettings(loaded, for: scope)

        if byScope[scope.storageKey] != normalized {
            byScope[scope.storageKey] = normalized
            persist(byScope)
        }

        currentScope = scope
        currentSettings = normalized
        return normalized
    }

    /// The saved settings for a scope, without making it the current scope.
    /// Nil when nothing has been saved for it.
    func storedSettings(for scope: ProfileScopeKey) -> ProfileSettings? {
        loadSettingsByScope()[scope.storageKey].map { normalizedSettings($0, for: scope) }
    }

    /// The local file for the settings' photo, if it is present on disk.
    func photoURL(for settings: ProfileSettings, scope: ProfileScopeKey) -> URL? {
        guard let name = settings.photoFileName, photoStore.isValidFileName(name, for: scope) else { return nil }
        let url = photoStore.url(forFileName: name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Saves a user edit. For an account it stays marked unsynced until the account confirms it.
    /// An edit never changes the username: only the account's copy sets it.
    func save(settings: ProfileSettings, scope: ProfileScopeKey) {
        let previous = storedSettings(for: scope) ?? .defaults(for: scope)
        var edited = settings
        edited.username = previous.username
        // Only a name the person changed is tidied; one from the account is kept as it came.
        if settings.displayName != previous.displayName {
            edited.displayName = ProfileDisplayName.normalized(settings.displayName)
        }
        // A field stays marked edited until the account confirms it; an edit to another field
        // doesn't mark it.
        edited.hasUnsyncedBio = previous.hasUnsyncedBio
        edited.hasUnsyncedGenres = previous.hasUnsyncedGenres
        if settings.profileBio != previous.profileBio {
            edited.profileBio = ProfileBio.normalized(settings.profileBio)
            edited.hasUnsyncedBio = true
        }
        if ProfileGenreOption.sanitized(settings.favoriteGenreIDs) != previous.favoriteGenreIDs {
            edited.hasUnsyncedGenres = true
        }
        edited.hasEditedProfile = true
        edited.hasUnsyncedChanges = true
        edited.editedAt = now()
        edited.serverUpdatedAt = previous.serverUpdatedAt
        // The first unsynced edit records which account copy it was based on.
        edited.syncBaseline = previous.hasUnsyncedChanges || previous.hasUnsyncedPhoto
            ? previous.syncBaseline
            : previous.serverUpdatedAt
        if previous.photoFileName != settings.photoFileName {
            edited.hasUnsyncedPhoto = true
            edited.photoUpdatedAt = nil
        }
        let saved = write(edited, scope: scope, replacing: previous)
        localChanges.send(ProfileSettingsChange(scope: scope, previous: previous, current: saved))
    }

    /// Stores a copy received from the account. It is not reported as a local change.
    func applySynced(_ settings: ProfileSettings, scope: ProfileScopeKey) {
        let previous = storedSettings(for: scope) ?? .defaults(for: scope)
        write(settings, scope: scope, replacing: previous)
    }

    func toggleProvider(_ id: Int, for scope: ProfileScopeKey) {
        var settings = load(scope: scope)
        settings.subscribedProviderIDs.formSymmetricDifference([id])
        save(settings: settings, scope: scope)
    }

    /// Picks or unpicks a favorite genre and saves at once. Genres belong to accounts; a guest's
    /// pick, a pick past the limit or an unknown genre is refused and returns false.
    @discardableResult
    func toggleGenre(_ id: Int, for scope: ProfileScopeKey) -> Bool {
        guard case .signedIn = scope, ProfileGenreOption.curatedIDs.contains(id) else { return false }
        var settings = load(scope: scope)
        if let index = settings.favoriteGenreIDs.firstIndex(of: id) {
            settings.favoriteGenreIDs.remove(at: index)
        } else {
            guard settings.favoriteGenreIDs.count < ProfileGenreOption.maxPicks else { return false }
            settings.favoriteGenreIDs.append(id)
        }
        save(settings: settings, scope: scope)
        return true
    }

    func reset(scope: ProfileScopeKey) {
        var byScope = loadSettingsByScope()
        byScope.removeValue(forKey: scope.storageKey)
        persist(byScope)
        photoStore.deleteAll(for: scope)
        currentScope = scope
        currentSettings = ProfileSettings.defaults(for: scope)
    }

    /// Deletes this device's copy of an account's profile and photo, for sign-out.
    /// The account keeps its synced copy.
    func removeDeviceCopy(for scope: ProfileScopeKey) {
        var byScope = loadSettingsByScope()
        byScope.removeValue(forKey: scope.storageKey)
        persist(byScope)
        photoStore.deleteAll(for: scope)
        if currentScope == scope {
            currentSettings = ProfileSettings.defaults(for: scope)
        }
    }

    /// The same, for a deleted account. A copy that belongs to another account using the same
    /// address stays, with its photos.
    func removeDeviceCopy(for scope: ProfileScopeKey, ownedBy uid: String) {
        guard case .signedIn = scope else { return }
        let owner = storedSettings(for: scope)?.accountUID
        guard owner == nil || owner == uid else { return }
        removeDeviceCopy(for: scope)
    }

    func clearAll() {
        defaults.removeObject(forKey: Keys.settingsByScope)
        photoStore.deleteAllFiles()
        currentScope = .guest
        currentSettings = .defaults(for: .guest)
    }

    @discardableResult
    private func write(_ settings: ProfileSettings, scope: ProfileScopeKey, replacing previous: ProfileSettings) -> ProfileSettings {
        var byScope = loadSettingsByScope()
        let normalized = normalizedSettings(settings, for: scope)
        byScope[scope.storageKey] = normalized
        persist(byScope)
        // The new file is already on disk, so the old one can go.
        if let old = previous.photoFileName, old != normalized.photoFileName,
           photoStore.isValidFileName(old, for: scope) {
            photoStore.delete(fileName: old)
        }
        currentScope = scope
        currentSettings = normalized
        return normalized
    }

    private func normalizedSettings(_ settings: ProfileSettings, for scope: ProfileScopeKey) -> ProfileSettings {
        let allowedIDs = Set(ProfileProviderOption.curatedOptions.map(\.id))
        let selectedIDs = settings.subscribedProviderIDs.intersection(allowedIDs)
        // Stored as given: names from the account can predate the current rules, and
        // changing them here would make them look edited.
        var displayName = settings.displayName.isEmpty ? scope.defaultDisplayName : settings.displayName
        // The account allows 64 UTF-16 units.
        while displayName.utf16.count > ProfileDisplayName.storedMaxLength { displayName.removeLast() }
        if case let .signedIn(key) = scope, !settings.hasEditedProfile,
           let emailName = key.split(separator: "@", maxSplits: 1).first, key.contains("@"),
           displayName == String(emailName) {
            // Older versions filled in the email's first part when there was no name.
            displayName = ""
        }
        let bio = settings.bio.trimmingCharacters(in: .whitespacesAndNewlines)
        // Stored as given, like the name; only the account's size limit is applied.
        var profileBio = settings.profileBio
        while profileBio.utf16.count > ProfileBio.storedMaxLength { profileBio.removeLast() }

        // Photos and usernames belong to accounts. Guests keep a name and services only.
        let isAccount: Bool
        if case .signedIn = scope { isAccount = true } else { isAccount = false }
        let photoFileName = settings.photoFileName.flatMap { name in
            isAccount && photoStore.isValidFileName(name, for: scope) ? name : nil
        }

        return ProfileSettings(
            displayName: displayName,
            avatarStyle: settings.avatarStyle,
            bio: bio,
            subscribedProviderIDs: selectedIDs,
            username: isAccount ? ProfileUsername.sanitized(settings.username) : "",
            photoFileName: photoFileName,
            accountUID: isAccount ? settings.accountUID : nil,
            photoUpdatedAt: isAccount ? settings.photoUpdatedAt : nil,
            hasUnsyncedChanges: isAccount && settings.hasUnsyncedChanges,
            hasUnsyncedPhoto: isAccount && settings.hasUnsyncedPhoto,
            editedAt: isAccount ? settings.editedAt : nil,
            serverUpdatedAt: isAccount ? settings.serverUpdatedAt : nil,
            syncBaseline: isAccount ? settings.syncBaseline : nil,
            hasEditedProfile: isAccount && settings.hasEditedProfile,
            // Bios and favorite genres belong to accounts, like photos.
            profileBio: isAccount ? profileBio : "",
            favoriteGenreIDs: isAccount ? ProfileGenreOption.sanitized(settings.favoriteGenreIDs) : [],
            hasUnsyncedBio: isAccount && settings.hasUnsyncedBio,
            hasUnsyncedGenres: isAccount && settings.hasUnsyncedGenres
        )
    }

    private func loadSettingsByScope() -> [String: ProfileSettings] {
        guard let data = defaults.data(forKey: Keys.settingsByScope) else {
            return [:]
        }

        guard let decoded = try? JSONDecoder().decode([String: ProfileSettings].self, from: data) else {
            defaults.removeObject(forKey: Keys.settingsByScope)
            return [:]
        }

        return decoded
    }

    private func persist(_ byScope: [String: ProfileSettings]) {
        if let encoded = try? JSONEncoder().encode(byScope) {
            defaults.set(encoded, forKey: Keys.settingsByScope)
        }
    }
}

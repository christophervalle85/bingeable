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

    var defaultDisplayName: String {
        switch self {
        case let .signedIn(email):
            return email.split(separator: "@").first.map(String.init) ?? "Viewer"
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

/// The handle shown with "@". Optional, not unique, only stored for accounts, and set once.
nonisolated enum ProfileUsername {
    static let minLength = 3
    static let maxLength = 20

    enum Problem: Equatable, Sendable {
        case tooShort
        case tooLong
        case invalidCharacters

        var message: String {
            switch self {
            case .tooShort:
                return "Use at least \(ProfileUsername.minLength) characters."
            case .tooLong:
                return "Use \(ProfileUsername.maxLength) characters or fewer."
            case .invalidCharacters:
                return "Use only letters, numbers and underscores."
            }
        }
    }

    /// Trims and lowercases what was typed. An empty result means no username.
    static func normalized(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Why a typed username can't be saved, or nil when it can (including empty).
    static func problem(with raw: String) -> Problem? {
        let value = normalized(raw)
        guard !value.isEmpty else { return nil }
        let allowed = value.unicodeScalars.allSatisfy { scalar in
            ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) || scalar == "_"
        }
        guard allowed else { return .invalidCharacters }
        if value.count < minLength { return .tooShort }
        if value.count > maxLength { return .tooLong }
        return nil
    }

    /// The stored form of a username, or "" when it isn't valid.
    static func sanitized(_ raw: String) -> String {
        problem(with: raw) == nil ? normalized(raw) : ""
    }
}

struct ProfileSettings: Codable, Equatable {
    static let displayNameMaxLength = 32

    var displayName: String
    var avatarStyle: ProfileAvatarStyle
    /// No longer shown. Kept so settings saved by older versions round-trip.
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
        syncBaseline: Date? = nil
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
    }

    /// Whether anything differs from the defaults for the scope.
    func hasContent(for scope: ProfileScopeKey) -> Bool {
        displayName != scope.defaultDisplayName
            || !username.isEmpty
            || !subscribedProviderIDs.isEmpty
            || photoFileName != nil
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
    /// A one-off message for an account's You tab, such as a username from sign-up that
    /// couldn't be saved. Kept in memory only.
    @Published private(set) var notice: (scope: ProfileScopeKey, text: String)?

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
    /// A username that is already set is kept whatever the edit holds.
    func save(settings: ProfileSettings, scope: ProfileScopeKey) {
        let previous = storedSettings(for: scope) ?? .defaults(for: scope)
        var edited = settings
        if !previous.username.isEmpty {
            edited.username = previous.username
        }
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

    /// Sets the username of an account that has none, such as one chosen at sign-up.
    /// Returns false, changing nothing, when the scope isn't an account, the value isn't
    /// valid, or a username is already set.
    @discardableResult
    func claimUsername(_ raw: String, for scope: ProfileScopeKey) -> Bool {
        guard case .signedIn = scope else { return false }
        let username = ProfileUsername.normalized(raw)
        guard !username.isEmpty, ProfileUsername.problem(with: username) == nil else { return false }
        var settings = storedSettings(for: scope) ?? .defaults(for: scope)
        guard settings.username.isEmpty else { return false }
        settings.username = username
        save(settings: settings, scope: scope)
        return true
    }

    /// Sets the username chosen on Create account for the account that was just created.
    /// Anonymous and missing users are ignored.
    @discardableResult
    func claimUsername(_ raw: String, forNewAccount user: AuthSessionUser?) -> Bool {
        guard let user, !user.isAnonymous else { return false }
        return claimUsername(raw, for: ProfileScopeKey(accountUID: user.uid, email: user.email))
    }

    /// Saves the username chosen at sign-up, or leaves a notice on the You tab when it
    /// can't be, saying where to set it instead. Returns whether it was saved.
    @discardableResult
    func saveSignUpUsername(_ raw: String, forNewAccount user: AuthSessionUser?) -> Bool {
        if claimUsername(raw, forNewAccount: user) { return true }
        logger.error("A username chosen at sign-up was not saved")
        if let user, !user.isAnonymous {
            notice = (
                ProfileScopeKey(accountUID: user.uid, email: user.email),
                "Your username wasn't saved. You can set it in Edit profile."
            )
        }
        return false
    }

    func clearNotice() {
        notice = nil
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
        let trimmedDisplayName = String(
            settings.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(ProfileSettings.displayNameMaxLength)
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = trimmedDisplayName.isEmpty ? scope.defaultDisplayName : trimmedDisplayName
        let bio = settings.bio.trimmingCharacters(in: .whitespacesAndNewlines)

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
            syncBaseline: isAccount ? settings.syncBaseline : nil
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

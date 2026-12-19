import Combine
import Foundation
import Testing
@testable import bingeable

struct ProfileSettingsStoreTests {

    @Test("Profile settings persist and load per scope")
    @MainActor
    func profileSettingsRoundTripPerScope() {
        let defaults = isolatedDefaults()
        let store = ProfileSettingsStore(defaults: defaults)

        let signedScope = ProfileScopeKey(identifier: "person@example.com")
        let guestScope = ProfileScopeKey(identifier: "guest")

        store.save(
            settings: ProfileSettings(
                displayName: "Person",
                avatarStyle: .cinema,
                bio: "Drama fan",
                subscribedProviderIDs: [8, 337]
            ),
            scope: signedScope
        )

        store.save(
            settings: ProfileSettings(
                displayName: "Guest",
                avatarStyle: .sparkle,
                bio: "Just browsing",
                subscribedProviderIDs: [384]
            ),
            scope: guestScope
        )

        let signed = store.load(scope: signedScope)
        let guest = store.load(scope: guestScope)

        #expect(signed.displayName == "Person")
        #expect(signed.avatarStyle == .cinema)
        #expect(signed.subscribedProviderIDs == [8, 337])

        #expect(guest.displayName == "Guest")
        #expect(guest.avatarStyle == .sparkle)
        #expect(guest.subscribedProviderIDs == [384])
    }

    @Test("Service toggles from two settings screens preserve other choices and profile fields")
    @MainActor
    func togglesUseLatestScopedRecord() {
        let defaults = isolatedDefaults()
        let first = ProfileSettingsStore(defaults: defaults)
        let second = ProfileSettingsStore(defaults: defaults)
        first.save(settings: ProfileSettings(displayName: "Viewer", avatarStyle: .cinema, bio: "Drama fan", subscribedProviderIDs: []), scope: .guest)
        _ = second.load(scope: .guest)
        first.toggleProvider(8, for: .guest)
        second.toggleProvider(15, for: .guest)
        #expect(second.currentSettings.subscribedProviderIDs == [8, 15])
        first.toggleProvider(8, for: .guest)
        let saved = second.load(scope: .guest)
        #expect(saved == ProfileSettings(displayName: "Viewer", avatarStyle: .cinema, bio: "Drama fan", subscribedProviderIDs: [15]))

        let account = ProfileScopeKey.signedIn("viewer")
        first.toggleProvider(337, for: account)
        #expect(first.currentScope == account)
        #expect(first.currentSettings.subscribedProviderIDs == [337])
        #expect(second.load(scope: .guest) == saved)
    }

    @Test("Genre toggles save at once, keep pick order and stop at five")
    @MainActor
    func genreTogglesKeepOrderAndStopAtFive() {
        let defaults = isolatedDefaults()
        let store = ProfileSettingsStore(defaults: defaults)
        let account = ProfileScopeKey.signedIn("viewer")
        for id in [18, 80, 35, 9648, 16] {
            #expect(store.toggleGenre(id, for: account))
        }
        #expect(store.currentSettings.favoriteGenreIDs == [18, 80, 35, 9648, 16])
        #expect(store.currentSettings.hasUnsyncedGenres, "A pick counts as a genre edit to send.")

        #expect(!store.toggleGenre(37, for: account), "A sixth pick is refused.")
        #expect(store.currentSettings.favoriteGenreIDs == [18, 80, 35, 9648, 16])

        #expect(store.toggleGenre(80, for: account), "Unpicking always works.")
        #expect(store.toggleGenre(37, for: account))
        #expect(ProfileSettingsStore(defaults: defaults).load(scope: account).favoriteGenreIDs == [18, 35, 9648, 16, 37])

        #expect(!store.toggleGenre(10762, for: account), "Genres outside the list are refused.")
        #expect(!store.toggleGenre(18, for: .guest), "Guests have no favorite genres.")
        #expect(store.load(scope: .guest).favoriteGenreIDs.isEmpty)
    }

    @Test("Picked genres come first in pick order, then the rest in list order")
    func pickedGenresComeFirst() {
        let all = ProfileGenreOption.curatedIDs
        #expect(ProfileGenreOption.pickedFirst([]) == all)
        let order = ProfileGenreOption.pickedFirst([37, 18, 80])
        #expect(Array(order.prefix(3)) == [37, 18, 80])
        #expect(Array(order.dropFirst(3)) == all.filter { ![37, 18, 80].contains($0) })
        #expect(ProfileGenreOption.pickedFirst([18, 10762, 18]).prefix(1) == [18], "Unknown and repeated picks are dropped.")
        #expect(ProfileGenreOption.pickedFirst([18, 10762, 18]).count == all.count)
    }

    @Test("Corrupt settings payload falls back to defaults")
    @MainActor
    func corruptPayloadFallbacksToDefaults() {
        let defaults = isolatedDefaults()
        defaults.set(Data("not-json".utf8), forKey: "profile.settings.byScope.v1")

        let store = ProfileSettingsStore(defaults: defaults)
        let scope = ProfileScopeKey(identifier: "guest")

        let loaded = store.load(scope: scope)

        #expect(loaded == .defaults(for: .guest))
    }

    @Test("Unknown providers are pruned during normalization")
    @MainActor
    func providerPruning() {
        let defaults = isolatedDefaults()
        let store = ProfileSettingsStore(defaults: defaults)
        let scope = ProfileScopeKey(identifier: "guest")

        store.save(
            settings: ProfileSettings(
                displayName: "Guest",
                avatarStyle: .classic,
                bio: "",
                subscribedProviderIDs: [8, 9999]
            ),
            scope: scope
        )

        let loaded = store.load(scope: scope)

        #expect(loaded.subscribedProviderIDs == [8])
    }

    @Test("Settings saved by the current app version still load with every field")
    @MainActor
    func decodesSettingsSavedBeforeAccountFields() throws {
        // The exact payload the shipped app writes: no username, photo or sync keys.
        let saved = #"{"guest":{"displayName":"Guest","avatarStyle":"sparkle","bio":"Just browsing","subscribedProviderIDs":[384]},"signed_in:person@example.com":{"displayName":"Person","avatarStyle":"cinema","bio":"Drama fan","subscribedProviderIDs":[337,8]}}"#
        let defaults = isolatedDefaults()
        defaults.set(Data(saved.utf8), forKey: "profile.settings.byScope.v1")
        let store = ProfileSettingsStore(defaults: defaults, photoStore: ProfileTestSupport.temporaryPhotoStore())

        let person = store.load(scope: ProfileScopeKey(identifier: "person@example.com"))
        #expect(person == ProfileSettings(displayName: "Person", avatarStyle: .cinema, bio: "Drama fan",
                                          subscribedProviderIDs: [8, 337]))
        #expect(person.username.isEmpty)
        #expect(person.photoFileName == nil)
        let guest = store.load(scope: .guest)
        #expect(guest.displayName == "Guest")
        #expect(guest.subscribedProviderIDs == [384])
    }

    @Test("A record missing keys or with an unknown avatar keeps the other scopes")
    @MainActor
    func partialRecordDoesNotWipeOtherScopes() {
        let saved = #"{"guest":{"subscribedProviderIDs":[8],"avatarStyle":"retro"},"signed_in:a@example.com":{"displayName":"A","avatarStyle":"classic","bio":"","subscribedProviderIDs":[15]}}"#
        let defaults = isolatedDefaults()
        defaults.set(Data(saved.utf8), forKey: "profile.settings.byScope.v1")
        let store = ProfileSettingsStore(defaults: defaults, photoStore: ProfileTestSupport.temporaryPhotoStore())

        let guest = store.load(scope: .guest)
        #expect(guest.displayName == "Guest")
        #expect(guest.avatarStyle == .classic)
        #expect(guest.subscribedProviderIDs == [8])
        #expect(store.load(scope: .signedIn("a@example.com")).subscribedProviderIDs == [15])
    }

    @Test("Saving and reloading keeps the username, photo and sync fields")
    @MainActor
    func normalizationKeepsAccountFields() throws {
        let photos = ProfileTestSupport.temporaryPhotoStore()
        let defaults = isolatedDefaults()
        let scope = ProfileScopeKey.signedIn("sam@example.com")
        let photoName = "\(ProfilePhotoStore.fileNamePrefix(for: scope))-\(UUID().uuidString).jpg"
        let stamp = Date(timeIntervalSince1970: 1_800_000_000)
        let settings = ProfileSettings(displayName: "  Sam  ", avatarStyle: .classic, bio: "", subscribedProviderIDs: [8],
                                       username: " Sam_99 ", photoFileName: photoName, accountUID: "uid-1",
                                       photoUpdatedAt: stamp)
        ProfileSettingsStore(defaults: defaults, photoStore: photos).applySynced(settings, scope: scope)

        let loaded = ProfileSettingsStore(defaults: defaults, photoStore: photos).load(scope: scope)
        // A name from the account is kept exactly as it came.
        #expect(loaded.displayName == "  Sam  ")
        #expect(loaded.username == "sam_99")
        #expect(loaded.photoFileName == photoName)
        #expect(loaded.accountUID == "uid-1")
        #expect(loaded.photoUpdatedAt == stamp)
    }

    @Test("An account edit stays marked unsynced; a guest edit is never marked")
    @MainActor
    func editsAreMarkedUnsynced() throws {
        let edited = Date(timeIntervalSince1970: 1_900_000_000)
        let store = ProfileSettingsStore(defaults: isolatedDefaults(), photoStore: ProfileTestSupport.temporaryPhotoStore(),
                                         now: { edited })
        let scope = ProfileScopeKey.signedIn("sam@example.com")
        store.applySynced(ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [],
                                          photoUpdatedAt: .distantPast), scope: scope)
        #expect(store.storedSettings(for: scope)?.hasUnsyncedChanges == false)

        store.toggleProvider(8, for: scope)
        let toggled = try #require(store.storedSettings(for: scope))
        #expect(toggled.hasUnsyncedChanges)
        #expect(!toggled.hasUnsyncedPhoto)
        #expect(toggled.editedAt == edited)
        #expect(toggled.photoUpdatedAt == .distantPast)

        var withPhoto = toggled
        withPhoto.photoFileName = "\(ProfilePhotoStore.fileNamePrefix(for: scope))-\(UUID().uuidString).jpg"
        store.save(settings: withPhoto, scope: scope)
        let saved = try #require(store.storedSettings(for: scope))
        #expect(saved.hasUnsyncedPhoto)
        #expect(saved.photoUpdatedAt == nil)

        store.toggleProvider(8, for: .guest)
        #expect(store.storedSettings(for: .guest)?.hasUnsyncedChanges == false)
    }

    @Test("Invalid usernames, foreign photo names and long display names are cleaned up")
    @MainActor
    func normalizationRejectsInvalidAccountFields() {
        let store = ProfileTestSupport.makeStore()
        let scope = ProfileScopeKey.signedIn("sam@example.com")
        let otherScope = ProfileScopeKey.signedIn("other@example.com")
        for photoName in ["../../secret.jpg", "\(ProfilePhotoStore.fileNamePrefix(for: otherScope))-\(UUID().uuidString).jpg",
                          "sam@example.com.jpg"] {
            store.applySynced(ProfileSettings(displayName: String(repeating: "n", count: 70), avatarStyle: .classic,
                                              bio: "", subscribedProviderIDs: [], username: "no spaces",
                                              photoFileName: photoName), scope: scope)
            let loaded = store.load(scope: scope)
            #expect(loaded.photoFileName == nil, "\(photoName)")
            #expect(loaded.username.isEmpty)
            // Kept to what the account allows, not cut to the app's own limit.
            #expect(loaded.displayName.count == ProfileDisplayName.storedMaxLength)
        }
    }

    @Test("A name from the account is kept as it came; the person's own edits are tidied")
    @MainActor
    func syncedNamesAreNotTidied() {
        let store = ProfileTestSupport.makeStore()
        let scope = ProfileScopeKey.signedIn("sam@example.com")
        store.applySynced(ProfileSettings(displayName: "Sam  @home", avatarStyle: .classic, bio: "",
                                          subscribedProviderIDs: []), scope: scope)
        #expect(store.load(scope: scope).displayName == "Sam  @home")
        var edited = store.load(scope: scope)
        edited.displayName = "  Sam   Home "
        store.save(settings: edited, scope: scope)
        #expect(store.load(scope: scope).displayName == "Sam Home")
    }

    @Test("A name equal to the email's first part, left by older versions, counts as no name")
    @MainActor
    func oldEmailDefaultIsCleared() {
        let store = ProfileTestSupport.makeStore()
        let scope = ProfileScopeKey.signedIn("sam@example.com")
        store.applySynced(ProfileSettings(displayName: "sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [8]),
                          scope: scope)
        let loaded = store.load(scope: scope)
        #expect(loaded.displayName == "")
        #expect(loaded.subscribedProviderIDs == [8])

        // Once someone saves it as their name, it stays.
        var named = loaded
        named.displayName = "sam"
        store.save(settings: named, scope: scope)
        #expect(store.load(scope: scope).displayName == "sam")

        // Guests and other names are untouched.
        store.save(settings: ProfileSettings(displayName: "sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: []),
                   scope: .guest)
        #expect(store.load(scope: .guest).displayName == "sam")
        let other = ProfileScopeKey.signedIn("max@example.com")
        store.applySynced(ProfileSettings(displayName: "sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: []),
                          scope: other)
        #expect(store.load(scope: other).displayName == "sam")
    }

    @Test("Guests keep a name and services but no username or photo")
    @MainActor
    func guestsHaveNoAccountFields() {
        let store = ProfileTestSupport.makeStore()
        let name = "\(ProfilePhotoStore.fileNamePrefix(for: .guest))-\(UUID().uuidString).jpg"
        store.save(settings: ProfileSettings(displayName: "Me", avatarStyle: .classic, bio: "", subscribedProviderIDs: [8],
                                             username: "me_too", photoFileName: name, accountUID: "uid"), scope: .guest)
        let loaded = store.load(scope: .guest)
        #expect(loaded == ProfileSettings(displayName: "Me", avatarStyle: .classic, bio: "", subscribedProviderIDs: [8]))
    }

    @Test("User edits are reported for sync; copies applied from the account are not")
    @MainActor
    func onlyLocalEditsArePublished() {
        let store = ProfileTestSupport.makeStore()
        let scope = ProfileScopeKey.signedIn("sam@example.com")
        var changes: [ProfileSettingsChange] = []
        let subscription = store.localChanges.sink { changes.append($0) }
        defer { subscription.cancel() }

        store.toggleProvider(8, for: scope)
        store.applySynced(ProfileSettings(displayName: "Remote", avatarStyle: .classic, bio: "", subscribedProviderIDs: [15]),
                          scope: scope)
        store.save(settings: store.load(scope: scope), scope: scope)

        #expect(changes.count == 2)
        #expect(changes.first?.previous.subscribedProviderIDs == [])
        #expect(changes.first?.current.subscribedProviderIDs == [8])
        #expect(changes.last?.previous.displayName == "Remote")
    }

    @Test("Replacing or removing a photo, reset, sign-out and clearAll delete photo files")
    @MainActor
    func photoFilesAreDeleted() async throws {
        let photos = ProfileTestSupport.temporaryPhotoStore()
        let store = ProfileSettingsStore(defaults: isolatedDefaults(), photoStore: photos)
        let scope = ProfileScopeKey.signedIn("sam@example.com")
        let other = ProfileScopeKey.signedIn("other@example.com")
        let image = ProfileTestSupport.image(width: 40, height: 40)

        func savePhoto(_ scope: ProfileScopeKey) async throws -> String {
            let name = try await photos.storePickedPhoto(image, for: scope)
            var settings = store.storedSettings(for: scope) ?? .defaults(for: scope)
            settings.photoFileName = name
            store.save(settings: settings, scope: scope)
            return name
        }

        let first = try await savePhoto(scope)
        let second = try await savePhoto(scope)
        #expect(photos.fileNames() == [second])
        #expect(store.photoURL(for: store.load(scope: scope), scope: scope) == photos.url(forFileName: second))

        var removed = store.load(scope: scope)
        removed.photoFileName = nil
        store.save(settings: removed, scope: scope)
        #expect(photos.fileNames().isEmpty)
        #expect(first != second)

        _ = try await savePhoto(scope)
        let otherName = try await savePhoto(other)
        store.reset(scope: scope)
        #expect(photos.fileNames() == [otherName])

        _ = try await savePhoto(scope)
        store.removeDeviceCopy(for: scope)
        #expect(photos.fileNames() == [otherName])
        #expect(store.storedSettings(for: scope) == nil)
        #expect(store.storedSettings(for: other)?.photoFileName == otherName)

        store.clearAll()
        #expect(photos.fileNames().isEmpty)
    }

    @Test("The older bio setting round-trips but never becomes the synced bio")
    @MainActor
    func legacyBioStaysSeparate() throws {
        let saved = #"{"signed_in:person@example.com":{"displayName":"Person","avatarStyle":"cinema","bio":"Drama fan","subscribedProviderIDs":[8],"hasEditedProfile":true}}"#
        let defaults = isolatedDefaults()
        defaults.set(Data(saved.utf8), forKey: "profile.settings.byScope.v1")
        let store = ProfileSettingsStore(defaults: defaults, photoStore: ProfileTestSupport.temporaryPhotoStore())

        let person = store.load(scope: .signedIn("person@example.com"))
        #expect(person.bio == "Drama fan")
        #expect(person.profileBio == "")
        #expect(person.favoriteGenreIDs == [])

        let encoded = try JSONEncoder().encode(person)
        let object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["bio"] as? String == "Drama fan")
        #expect(object["profileBio"] as? String == "")
    }

    @Test("Bio and genres belong to accounts; genres are kept curated, once each, at most five")
    @MainActor
    func bioAndGenresAreNormalized() throws {
        let store = ProfileTestSupport.makeStore()
        let account = ProfileScopeKey.signedIn("person@example.com")
        store.save(settings: ProfileSettings(displayName: "", avatarStyle: .classic, bio: "", subscribedProviderIDs: [],
                                             profileBio: " Hello  \n\n\n\nthere ",
                                             favoriteGenreIDs: [35, 35, 12345, 18, 80, 99, 37, 16]),
                   scope: account)
        let saved = try #require(store.storedSettings(for: account))
        #expect(saved.profileBio == "Hello\n\nthere")
        #expect(saved.favoriteGenreIDs == [35, 18, 80, 99, 37])
        #expect(saved.hasContent(for: account))

        store.save(settings: ProfileSettings(displayName: "Guest", avatarStyle: .classic, bio: "", subscribedProviderIDs: [],
                                             profileBio: "Guest bio", favoriteGenreIDs: [35]),
                   scope: .guest)
        let guest = try #require(store.storedSettings(for: .guest))
        #expect(guest.profileBio == "")
        #expect(guest.favoriteGenreIDs == [])
    }

    @Test("The bio, genres and their edit marks survive saving; older settings load without them")
    func bioFieldsRoundTrip() throws {
        let settings = ProfileSettings(displayName: "Person", avatarStyle: .classic, bio: "", subscribedProviderIDs: [8],
                                       profileBio: "Line one\nLine two", favoriteGenreIDs: [35, 18],
                                       hasUnsyncedBio: true, hasUnsyncedGenres: true)
        let decoded = try JSONDecoder().decode(ProfileSettings.self, from: JSONEncoder().encode(settings))
        #expect(decoded == settings)
        #expect(decoded.profileBio == "Line one\nLine two")
        #expect(decoded.favoriteGenreIDs == [35, 18])
        #expect(decoded.hasUnsyncedBio)
        #expect(decoded.hasUnsyncedGenres)

        let older = #"{"displayName":"Person","avatarStyle":"classic","bio":"","subscribedProviderIDs":[8],"hasUnsyncedChanges":true}"#
        let old = try JSONDecoder().decode(ProfileSettings.self, from: Data(older.utf8))
        #expect(old.profileBio == "")
        #expect(old.favoriteGenreIDs == [])
        #expect(!old.hasUnsyncedBio)
        #expect(!old.hasUnsyncedGenres)
        #expect(old.hasUnsyncedChanges)
    }

    @Test("The edit marks are kept through the store for accounts and dropped for guests")
    @MainActor
    func marksPersistForAccountsOnly() throws {
        let defaults = isolatedDefaults()
        let photos = ProfileTestSupport.temporaryPhotoStore()
        let store = ProfileSettingsStore(defaults: defaults, photoStore: photos)
        let account = ProfileScopeKey.signedIn("person@example.com")
        let marked = ProfileSettings(displayName: "", avatarStyle: .classic, bio: "", subscribedProviderIDs: [],
                                     profileBio: "Hi", favoriteGenreIDs: [35], hasUnsyncedBio: true, hasUnsyncedGenres: true)
        store.applySynced(marked, scope: account)
        let reloaded = ProfileSettingsStore(defaults: defaults, photoStore: photos)
        let saved = try #require(reloaded.storedSettings(for: account))
        #expect(saved.hasUnsyncedBio)
        #expect(saved.hasUnsyncedGenres)
        store.applySynced(marked, scope: .guest)
        let guest = try #require(store.storedSettings(for: .guest))
        #expect(!guest.hasUnsyncedBio)
        #expect(!guest.hasUnsyncedGenres)
    }

    private func isolatedDefaults() -> UserDefaults {
        ProfileTestSupport.isolatedDefaults()
    }
}

import Combine
import Foundation
import Testing
@testable import bingeable

@MainActor
struct EditProfileModelTests {
    let scope = ProfileScopeKey.signedIn("sam@example.com")

    /// Settings as they arrive from the account, which is the only way a username is set.
    private func seedAccountCopy(_ store: ProfileSettingsStore, name: String = "Sam", username: String = "sam_99",
                                 providers: Set<Int> = []) {
        store.applySynced(ProfileSettings(displayName: name, avatarStyle: .classic, bio: "",
                                          subscribedProviderIDs: providers, username: username,
                                          accountUID: "uid-sam"), scope: scope)
    }

    @Test("Save stores the name and photo for the scope it opened with, keeping the username")
    func savePersists() async throws {
        let store = ProfileTestSupport.makeStore()
        seedAccountCopy(store, name: "")
        store.toggleProvider(8, for: scope)
        let model = EditProfileModel(store: store, scope: scope)
        model.displayName = "  Sam   Lee  "
        model.choosePhoto(ProfileTestSupport.image(width: 700, height: 700))
        #expect(model.canSave)

        let result = await model.save(currentScope: { self.scope })
        #expect(result == .saved)
        let saved = try #require(store.storedSettings(for: scope))
        #expect(saved.displayName == "Sam Lee")
        #expect(saved.username == "sam_99")
        #expect(saved.subscribedProviderIDs == [8])
        let photo = try #require(store.photoURL(for: saved, scope: scope))
        #expect(ProfilePhotoCodec.pixelSize(of: try Data(contentsOf: photo))?.width == 512)
    }

    @Test("Cancel leaves the store unchanged")
    func cancelDiscards() {
        let store = ProfileTestSupport.makeStore()
        seedAccountCopy(store, username: "sam", providers: [15])
        let before = store.storedSettings(for: scope)
        var changes = 0
        let subscription = store.localChanges.sink { _ in changes += 1 }
        defer { subscription.cancel() }

        let model = EditProfileModel(store: store, scope: scope)
        model.displayName = "Someone else"
        model.choosePhoto(ProfileTestSupport.image(width: 50, height: 50))
        model.cancel()

        #expect(store.storedSettings(for: scope) == before)
        #expect(changes == 0)
        #expect(!model.hasChanges)
        #expect(model.displayName == "Sam")
        #expect(store.photoStore.fileNames().isEmpty)
    }

    @Test("Resetting the panel partway through a save still saves the draft, with its photo")
    func resetDuringSaveKeepsDraft() async throws {
        let store = ProfileTestSupport.makeStore()
        seedAccountCopy(store)
        let model = EditProfileModel(store: store, scope: scope)
        model.displayName = "Samantha"
        model.choosePhoto(ProfileTestSupport.image(width: 64, height: 64))
        var calls = 0
        let result = await model.save(currentScope: {
            calls += 1
            if calls == 2 {
                // After the photo has been stored, mid-save: Cancel and a field reset.
                #expect(model.isSaving)
                model.cancel()
                model.displayName = "Reset"
            }
            return self.scope
        })
        #expect(result == .saved)
        let saved = try #require(store.storedSettings(for: scope))
        #expect(saved.displayName == "Samantha")
        #expect(saved.username == "sam_99")
        let photo = try #require(saved.photoFileName)
        #expect(store.photoStore.fileNames() == [photo], "The stored photo is the one the settings name.")
        #expect(model.pendingPhoto != .unchanged, "Cancel is ignored while saving.")
    }

    @Test("The username is only shown, and an edit never changes it")
    func usernameIsLocked() async throws {
        let store = ProfileTestSupport.makeStore()
        seedAccountCopy(store)
        let model = EditProfileModel(store: store, scope: scope)
        #expect(model.username == "sam_99")
        model.displayName = "Samantha"
        #expect(await model.save(currentScope: { self.scope }) == .saved)
        #expect(store.storedSettings(for: scope)?.username == "sam_99")
    }

    @Test("Saving to the store never sets, replaces or clears a username")
    func storeKeepsUsername() {
        let store = ProfileTestSupport.makeStore()
        var edit = ProfileSettings.defaults(for: scope)
        edit.username = "typed_here"
        store.save(settings: edit, scope: scope)
        #expect(store.storedSettings(for: scope)?.username == "")

        seedAccountCopy(store)
        for attempt in ["", "other_name"] {
            var edited = store.storedSettings(for: scope) ?? .defaults(for: scope)
            edited.username = attempt
            store.save(settings: edited, scope: scope)
            #expect(store.storedSettings(for: scope)?.username == "sam_99")
        }
    }

    @Test("A new display name that breaks the rules disables Save", arguments: [
        String(repeating: "n", count: ProfileDisplayName.maxLength + 1),
        "sam@home",
        "Sam\u{200B}Lee",
        "visit www.example",
        "Sam\nLee"
    ])
    func badDisplayNameBlocksSave(name: String) {
        let model = EditProfileModel(store: ProfileTestSupport.makeStore(), scope: scope)
        model.displayName = name
        #expect(model.displayNameError != nil)
        #expect(!model.canSave)
    }

    @Test("A synced name that predates the rules stays and saves while unchanged")
    func legacyDisplayNameIsKept() async throws {
        let store = ProfileTestSupport.makeStore()
        seedAccountCopy(store, name: "Sam @ home")
        let model = EditProfileModel(store: store, scope: scope)
        #expect(model.displayNameError == nil)
        model.choosePhoto(ProfileTestSupport.image(width: 64, height: 64))
        #expect(model.canSave)
        #expect(await model.save(currentScope: { self.scope }) == .saved)
        #expect(store.storedSettings(for: scope)?.displayName == "Sam @ home")

        let reopened = EditProfileModel(store: store, scope: scope)
        reopened.displayName = "Sam @ work"
        #expect(reopened.displayNameError == ProfileDisplayName.Problem.atSign.message)
    }

    @Test("Clearing the name is allowed and saves no name")
    func emptyDisplayNameSaves() async throws {
        let store = ProfileTestSupport.makeStore()
        seedAccountCopy(store)
        let model = EditProfileModel(store: store, scope: scope)
        model.displayName = "   "
        #expect(model.canSave)
        #expect(await model.save(currentScope: { self.scope }) == .saved)
        #expect(store.storedSettings(for: scope)?.displayName == "")
    }

    @Test("Without a name, the box starts with the username, which isn't an edit and isn't saved")
    func usernameFillsInTheName() async {
        let store = ProfileTestSupport.makeStore()
        seedAccountCopy(store, name: "")
        let model = EditProfileModel(store: store, scope: scope)
        #expect(model.displayName == "sam_99")
        #expect(!model.hasChanges)
        #expect(model.isReady)
        model.displayName = ""
        #expect(!model.hasChanges, "Emptying it means the same")
        model.cancel()
        #expect(model.displayName == "sam_99")
        model.bio = "Crime dramas"
        #expect(await model.save(currentScope: { self.scope }) == .saved)
        #expect(store.storedSettings(for: scope)?.displayName == "")
        #expect(store.storedSettings(for: scope)?.profileBio == "Crime dramas")
    }

    @Test("Going back to the username removes a saved name")
    func usernameAsTheNameSavesNone() async {
        let store = ProfileTestSupport.makeStore()
        seedAccountCopy(store)
        let model = EditProfileModel(store: store, scope: scope)
        #expect(model.displayName == "Sam")
        model.displayName = " sam_99 "
        #expect(model.canSave)
        #expect(await model.save(currentScope: { self.scope }) == .saved)
        #expect(store.storedSettings(for: scope)?.displayName == "")
    }

    @Test("A saved name that is the username isn't an edit")
    func savedNameThatIsTheUsername() {
        let store = ProfileTestSupport.makeStore()
        seedAccountCopy(store, name: "sam_99")
        #expect(!EditProfileModel(store: store, scope: scope).hasChanges)
    }

    @Test("Nothing can be saved while a picked photo is read, and one that can't be read says so")
    func loadingAPhoto() async {
        let store = ProfileTestSupport.makeStore()
        seedAccountCopy(store)
        let model = EditProfileModel(store: store, scope: scope)
        await model.loadPhoto {
            #expect(model.isLoadingPhoto)
            #expect(!model.isReady)
            return nil
        }
        #expect(model.isReady)
        #expect(!model.hasPhoto)
        #expect(model.photoErrorMessage == "This photo can\u{2019}t be loaded. Try another one.")

        await model.loadPhoto { ProfileTestSupport.image(width: 64, height: 64) }
        #expect(model.hasPhoto)
        #expect(model.photoErrorMessage == nil)
        #expect(model.canSave)
    }

    @Test("Only the photo picked last is used, whichever finishes first")
    func overlappingPhotoLoads() async {
        let store = ProfileTestSupport.makeStore()
        seedAccountCopy(store)
        let model = EditProfileModel(store: store, scope: scope)
        let slow = AsyncStream<Data>.makeStream()
        let first = ProfileTestSupport.image(width: 64, height: 64)
        let second = ProfileTestSupport.image(width: 32, height: 32)
        let slowLoad = Task { await model.loadPhoto { await slow.stream.first { _ in true } } }
        #expect(await ProfileTestSupport.waitUntil { model.isLoadingPhoto })
        await model.loadPhoto { second }
        #expect(model.pendingPhotoData == second)
        #expect(model.isReady)
        slow.continuation.yield(first)
        await slowLoad.value
        #expect(model.pendingPhotoData == second)
    }

    @Test("Giving up on a photo that is loading keeps the one from before")
    func cancelledPhotoLoad() async {
        let store = ProfileTestSupport.makeStore()
        seedAccountCopy(store)
        let model = EditProfileModel(store: store, scope: scope)
        let earlier = ProfileTestSupport.image(width: 32, height: 32)
        model.choosePhoto(earlier)
        let slow = AsyncStream<Data>.makeStream()
        let load = Task { await model.loadPhoto { await slow.stream.first { _ in true } } }
        #expect(await ProfileTestSupport.waitUntil { model.isLoadingPhoto })
        model.cancelPhotoLoad()
        #expect(model.isReady)
        slow.continuation.yield(ProfileTestSupport.image(width: 64, height: 64))
        await load.value
        #expect(model.pendingPhotoData == earlier)
    }

    @Test("The account's photo shows even if it arrives while the screen is open")
    func latePhoto() async throws {
        let store = ProfileTestSupport.makeStore()
        seedAccountCopy(store)
        let model = EditProfileModel(store: store, scope: scope)
        #expect(!model.hasPhoto)
        let name = try await store.photoStore.storePickedPhoto(ProfileTestSupport.image(width: 64, height: 64), for: scope)
        var newer = try #require(store.storedSettings(for: scope))
        newer.photoFileName = name
        store.applySynced(newer, scope: scope)
        #expect(model.hasPhoto)
        #expect(!model.hasChanges)
        model.removePhoto()
        #expect(await model.save(currentScope: { self.scope }) == .saved)
        #expect(store.storedSettings(for: scope)?.photoFileName == nil)
    }

    @Test("Saving only a bio keeps a name the account got while the page was open", arguments: ["", "Sam"])
    func bioOnlySaveKeepsNewerName(name: String) async throws {
        let store = ProfileTestSupport.makeStore()
        seedAccountCopy(store, name: name)
        let model = EditProfileModel(store: store, scope: scope)
        var newer = try #require(store.storedSettings(for: scope))
        newer.displayName = "Chris"
        store.applySynced(newer, scope: scope)
        model.bio = "Crime dramas"
        #expect(await model.save(currentScope: { self.scope }) == .saved)
        #expect(store.storedSettings(for: scope)?.displayName == "Chris")
        #expect(store.storedSettings(for: scope)?.profileBio == "Crime dramas")
    }

    @Test("An older name that tidying would change isn't an edit while it's left alone")
    func untouchedOlderName() {
        let store = ProfileTestSupport.makeStore()
        seedAccountCopy(store, name: "Sam  @ home")
        let model = EditProfileModel(store: store, scope: scope)
        #expect(!model.hasChanges)
        #expect(model.isReady)
    }

    @Test("If the account changes while the sheet is open, nothing is saved")
    func scopeChangeClosesWithoutSaving() async {
        let store = ProfileTestSupport.makeStore()
        let model = EditProfileModel(store: store, scope: scope)
        model.displayName = "Changed"
        model.choosePhoto(ProfileTestSupport.image(width: 64, height: 64))
        let other = ProfileScopeKey.signedIn("other@example.com")

        #expect(model.shouldClose(currentScope: other))
        #expect(await model.save(currentScope: { other }) == .scopeChanged)

        // The account changes while the photo is being resized.
        var calls = 0
        let result = await model.save(currentScope: {
            calls += 1
            return calls == 1 ? self.scope : other
        })
        #expect(result == .scopeChanged)
        #expect(store.storedSettings(for: scope) == nil)
        #expect(store.storedSettings(for: other) == nil)
        #expect(store.photoStore.fileNames().isEmpty)
    }

    @Test("Remove photo deletes the file on Save")
    func removePhoto() async throws {
        let store = ProfileTestSupport.makeStore()
        let first = EditProfileModel(store: store, scope: scope)
        first.choosePhoto(ProfileTestSupport.image(width: 64, height: 64))
        #expect(await first.save(currentScope: { self.scope }) == .saved)
        #expect(store.photoStore.fileNames().count == 1)

        let second = EditProfileModel(store: store, scope: scope)
        #expect(second.hasPhoto)
        second.removePhoto()
        #expect(!second.hasPhoto)
        #expect(await second.save(currentScope: { self.scope }) == .saved)
        #expect(store.storedSettings(for: scope)?.photoFileName == nil)
        #expect(store.photoStore.fileNames().isEmpty)
    }

    // MARK: Bio and genres

    @Test("Save stores the tidied bio and leaves the genres as they are")
    func saveStoresBioAndKeepsGenres() async throws {
        let store = ProfileTestSupport.makeStore()
        seedAccountCopy(store)
        let model = EditProfileModel(store: store, scope: scope)
        let genresBefore = try #require(store.storedSettings(for: scope)).favoriteGenreIDs
        model.bio = "  Crime dramas   \n\n\n\nand baking shows "
        #expect(model.canSave)

        #expect(await model.save(currentScope: { self.scope }) == .saved)
        let saved = try #require(store.storedSettings(for: scope))
        #expect(saved.profileBio == "Crime dramas\n\nand baking shows")
        #expect(saved.favoriteGenreIDs == genresBefore, "Genres are picked on the You tab.")
        #expect(!saved.hasUnsyncedGenres)
        #expect(saved.bio == "", "The older bio setting is left alone")
    }

    @Test("A bio the rules refuse blocks Save and says why")
    func invalidBioBlocksSave() {
        let store = ProfileTestSupport.makeStore()
        seedAccountCopy(store)
        let model = EditProfileModel(store: store, scope: scope)
        model.bio = String(repeating: "a", count: 151)
        #expect(model.hasChanges)
        #expect(!model.canSave)
        #expect(model.bioError == "Use 150 characters or fewer.")
        #expect(model.isBioCounterShown)
        #expect(model.isBioOverLimit)

        model.bio = String(repeating: "a", count: 119)
        #expect(model.isBioCounterShown)
        #expect(!model.isBioOverLimit)
        #expect(model.canSave)
        model.bio = " "
        #expect(!model.isBioCounterShown)
    }

    @Test("The account's bio, left as it is, isn't an edit even if tidying would change it")
    func untouchedAccountBioIsNotAnEdit() {
        let store = ProfileTestSupport.makeStore()
        store.applySynced(ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [],
                                          username: "sam_99", accountUID: "uid-sam",
                                          profileBio: "Line   \nTwo", favoriteGenreIDs: [35]), scope: scope)
        let model = EditProfileModel(store: store, scope: scope)
        #expect(model.bio == "Line   \nTwo")
        #expect(!model.hasChanges)
        #expect(model.bioError == nil)
    }

    @Test("Cancel puts the bio back")
    func cancelResetsBio() {
        let store = ProfileTestSupport.makeStore()
        store.applySynced(ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [],
                                          username: "sam_99", accountUID: "uid-sam",
                                          profileBio: "Mine", favoriteGenreIDs: [35]), scope: scope)
        let model = EditProfileModel(store: store, scope: scope)
        model.bio = "Changed"
        #expect(model.hasChanges)
        model.cancel()
        #expect(model.bio == "Mine")
        #expect(!model.hasChanges)
    }

    @Test("The legacy bio is never shown in the editor")
    func legacyBioIsNotShown() {
        let store = ProfileTestSupport.makeStore()
        store.applySynced(ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "Old local bio",
                                          subscribedProviderIDs: [], username: "sam_99", accountUID: "uid-sam",
                                          hasEditedProfile: true), scope: scope)
        let model = EditProfileModel(store: store, scope: scope)
        #expect(model.bio == "")
    }

    @Test("A name-only save keeps a bio and genres the account changed while the page was open")
    func nameOnlySaveKeepsNewerAccountBio() async throws {
        let store = ProfileTestSupport.makeStore()
        store.applySynced(ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [],
                                          username: "sam_99", accountUID: "uid-sam",
                                          profileBio: "A", favoriteGenreIDs: [35]), scope: scope)
        let model = EditProfileModel(store: store, scope: scope)
        // Another device's edit arrives while the page is open.
        var newer = try #require(store.storedSettings(for: scope))
        newer.profileBio = "B"
        newer.favoriteGenreIDs = [18, 80]
        store.applySynced(newer, scope: scope)

        model.displayName = "Samantha"
        #expect(await model.save(currentScope: { self.scope }) == .saved)
        let saved = try #require(store.storedSettings(for: scope))
        #expect(saved.displayName == "Samantha")
        #expect(saved.profileBio == "B")
        #expect(saved.favoriteGenreIDs == [18, 80])
        #expect(!saved.hasUnsyncedBio)
        #expect(!saved.hasUnsyncedGenres)
    }
}

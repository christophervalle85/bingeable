import Combine
import Foundation
import Testing
@testable import bingeable

@MainActor
struct EditProfileModelTests {
    let scope = ProfileScopeKey.signedIn("sam@example.com")

    @Test("Save stores the name, username and photo for the scope it opened with")
    func savePersists() async throws {
        let store = ProfileTestSupport.makeStore()
        store.toggleProvider(8, for: scope)
        let model = EditProfileModel(store: store, scope: scope)
        model.displayName = "  Sam  "
        model.username = "Sam_99"
        model.choosePhoto(ProfileTestSupport.image(width: 700, height: 700))
        #expect(model.canSave)

        let result = await model.save(currentScope: { self.scope })
        #expect(result == .saved)
        let saved = try #require(store.storedSettings(for: scope))
        #expect(saved.displayName == "Sam")
        #expect(saved.username == "sam_99")
        #expect(saved.subscribedProviderIDs == [8])
        let photo = try #require(store.photoURL(for: saved, scope: scope))
        #expect(ProfilePhotoCodec.pixelSize(of: try Data(contentsOf: photo))?.width == 512)
    }

    @Test("Cancel leaves the store unchanged")
    func cancelDiscards() {
        let store = ProfileTestSupport.makeStore()
        store.save(settings: ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [15],
                                             username: "sam"), scope: scope)
        let before = store.storedSettings(for: scope)
        var changes = 0
        let subscription = store.localChanges.sink { _ in changes += 1 }
        defer { subscription.cancel() }

        let model = EditProfileModel(store: store, scope: scope)
        model.displayName = "Someone else"
        model.username = "other"
        model.choosePhoto(ProfileTestSupport.image(width: 50, height: 50))
        model.cancel()

        #expect(store.storedSettings(for: scope) == before)
        #expect(changes == 0)
        #expect(!model.hasChanges)
        #expect(model.displayName == "Sam")
        #expect(store.photoStore.fileNames().isEmpty)
    }

    @Test("A username that is already set is shown but never changed")
    func setUsernameIsLocked() async throws {
        let store = ProfileTestSupport.makeStore()
        store.save(settings: ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [],
                                             username: "sam_99"), scope: scope)
        let model = EditProfileModel(store: store, scope: scope)
        #expect(model.isUsernameLocked)
        #expect(model.lockedUsername == "sam_99")

        model.username = "someone_else"
        #expect(!model.hasChanges)
        #expect(!model.choosesUsername)
        #expect(model.usernameError == nil)

        model.displayName = "Samantha"
        #expect(await model.save(currentScope: { self.scope }) == .saved)
        let saved = try #require(store.storedSettings(for: scope))
        #expect(saved.username == "sam_99")
        #expect(saved.displayName == "Samantha")
    }

    @Test("An account without a username can choose one once, which needs confirming")
    func usernameCanBeSetOnce() async throws {
        let store = ProfileTestSupport.makeStore()
        let model = EditProfileModel(store: store, scope: scope)
        #expect(!model.isUsernameLocked)
        #expect(!model.choosesUsername)
        model.username = "  Sam_99 "
        #expect(model.choosesUsername)
        #expect(model.hasChanges)
        #expect(await model.save(currentScope: { self.scope }) == .saved)
        #expect(store.storedSettings(for: scope)?.username == "sam_99")

        let reopened = EditProfileModel(store: store, scope: scope)
        #expect(reopened.isUsernameLocked)
        #expect(!reopened.choosesUsername)
    }

    @Test("A username synced while the panel is open is kept, and the panel says so instead of closing")
    func usernameSyncedDuringEditWins() async throws {
        let store = ProfileTestSupport.makeStore()
        let model = EditProfileModel(store: store, scope: scope)
        model.displayName = "Samantha"
        model.username = "typed_here"
        var synced = store.storedSettings(for: scope) ?? .defaults(for: scope)
        synced.username = "from_account"
        store.applySynced(synced, scope: scope)

        #expect(await model.save(currentScope: { self.scope }) == .failed)
        #expect(model.usernameNotice == "Your account already has @from_account.")
        #expect(model.isUsernameLocked)
        #expect(model.lockedUsername == "from_account")
        #expect(store.storedSettings(for: scope)?.displayName != "Samantha", "Nothing is saved until Save again.")

        // The rest of the draft is still there for a second Save.
        #expect(model.canSave)
        #expect(await model.save(currentScope: { self.scope }) == .saved)
        let saved = try #require(store.storedSettings(for: scope))
        #expect(saved.username == "from_account")
        #expect(saved.displayName == "Samantha")
    }

    @Test("A username synced while the photo is prepared leaves no photo file behind")
    func usernameSyncedDuringPhotoStepCleansUp() async {
        let store = ProfileTestSupport.makeStore()
        let model = EditProfileModel(store: store, scope: scope)
        model.username = "typed_here"
        model.choosePhoto(ProfileTestSupport.image(width: 64, height: 64))
        var calls = 0
        let result = await model.save(currentScope: {
            calls += 1
            if calls == 2 {
                var synced = store.storedSettings(for: self.scope) ?? .defaults(for: self.scope)
                synced.username = "from_account"
                store.applySynced(synced, scope: self.scope)
            }
            return self.scope
        })
        #expect(result == .failed)
        #expect(model.usernameNotice == "Your account already has @from_account.")
        #expect(store.photoStore.fileNames().isEmpty)
    }

    @Test("Resetting the panel partway through a save still saves the draft, with its photo")
    func resetDuringSaveKeepsDraft() async throws {
        let store = ProfileTestSupport.makeStore()
        let model = EditProfileModel(store: store, scope: scope)
        model.displayName = "Samantha"
        model.username = "sam_99"
        model.choosePhoto(ProfileTestSupport.image(width: 64, height: 64))
        var calls = 0
        let result = await model.save(currentScope: {
            calls += 1
            if calls == 2 {
                // After the photo has been stored, mid-save: Cancel and a field reset.
                #expect(model.isSaving)
                model.cancel()
                model.displayName = "Reset"
                model.username = ""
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

    @Test("A sign-up username that can't be saved leaves a notice for that account")
    func failedSignUpUsernameLeavesNotice() throws {
        let store = ProfileTestSupport.makeStore()
        let user = AuthSessionUser(uid: "uid-sam", email: "sam@example.com")
        store.save(settings: ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [],
                                             username: "already"), scope: scope)
        #expect(!store.saveSignUpUsername("sam_99", forNewAccount: user))
        let notice = try #require(store.notice)
        #expect(notice.scope == scope)
        #expect(notice.text == "Your username wasn't saved. You can set it in Edit profile.")
        store.clearNotice()
        #expect(store.notice == nil)

        let other = ProfileTestSupport.makeStore()
        #expect(other.saveSignUpUsername("sam_99", forNewAccount: user))
        #expect(other.notice == nil)
        #expect(!other.saveSignUpUsername("sam_99", forNewAccount: nil))
        #expect(other.notice == nil, "Without an account there is no You tab to tell.")
    }

    @Test("Saving to the store never replaces or clears a set username")
    func storeKeepsSetUsername() {
        let store = ProfileTestSupport.makeStore()
        store.save(settings: ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [],
                                             username: "sam_99"), scope: scope)
        for attempt in ["", "other_name"] {
            var edited = store.storedSettings(for: scope) ?? .defaults(for: scope)
            edited.username = attempt
            store.save(settings: edited, scope: scope)
            #expect(store.storedSettings(for: scope)?.username == "sam_99")
        }
    }

    @Test("A username chosen at sign-up is saved to the new account and sent for sync")
    func signUpUsernameIsClaimed() throws {
        let store = ProfileTestSupport.makeStore()
        var changes: [ProfileSettingsChange] = []
        let subscription = store.localChanges.sink { changes.append($0) }
        defer { subscription.cancel() }

        let user = AuthSessionUser(uid: "uid-sam", email: "sam@example.com")
        #expect(store.claimUsername("Sam_99", forNewAccount: user))
        #expect(store.storedSettings(for: scope)?.username == "sam_99")
        #expect(store.storedSettings(for: scope)?.hasUnsyncedChanges == true)
        #expect(changes.count == 1)

        // Set once: a second claim changes nothing.
        #expect(!store.claimUsername("another", forNewAccount: user))
        #expect(store.storedSettings(for: scope)?.username == "sam_99")
        #expect(changes.count == 1)
    }

    @Test("Sign-up usernames that can't be claimed", arguments: [
        ("", AuthSessionUser(uid: "uid-sam", email: "sam@example.com")),
        ("no way", AuthSessionUser(uid: "uid-sam", email: "sam@example.com")),
        ("ab", AuthSessionUser(uid: "uid-sam", email: "sam@example.com")),
        ("sam_99", AuthSessionUser(uid: "anon", email: nil, isAnonymous: true))
    ] as [(String, AuthSessionUser)])
    func unclaimableSignUpUsernames(raw: String, user: AuthSessionUser) {
        let store = ProfileTestSupport.makeStore()
        #expect(!store.claimUsername(raw, forNewAccount: user))
        #expect(!store.claimUsername(raw, forNewAccount: nil))
        #expect(store.storedSettings(for: ProfileScopeKey(accountUID: user.uid, email: user.email)) == nil)
    }

    @Test("Guests can't claim a username")
    func guestsCantClaim() {
        let store = ProfileTestSupport.makeStore()
        #expect(!store.claimUsername("sam_99", for: .guest))
        #expect(store.storedSettings(for: .guest) == nil)
    }

    @Test("An invalid username shows a reason and disables Save")
    func invalidUsernameBlocksSave() async {
        let store = ProfileTestSupport.makeStore()
        let model = EditProfileModel(store: store, scope: scope)
        model.username = "no way"
        #expect(model.usernameError == .invalidCharacters)
        #expect(!model.canSave)
        #expect(await model.save(currentScope: { self.scope }) == .failed)
        #expect(store.storedSettings(for: scope) == nil)

        model.username = "ok_now"
        #expect(model.usernameError == nil)
        #expect(model.canSave)
    }

    @Test("A display name over the limit disables Save")
    func longDisplayNameBlocksSave() {
        let model = EditProfileModel(store: ProfileTestSupport.makeStore(), scope: scope)
        model.displayName = String(repeating: "n", count: ProfileSettings.displayNameMaxLength + 1)
        #expect(model.displayNameError != nil)
        #expect(!model.canSave)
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
}

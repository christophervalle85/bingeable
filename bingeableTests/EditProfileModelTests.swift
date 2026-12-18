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

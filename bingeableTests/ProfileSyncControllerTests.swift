import Combine
import UniformTypeIdentifiers
import Foundation
import Testing
@testable import bingeable

@MainActor
struct ProfileSyncControllerTests {
    let uid = "uid-sam"
    let email = "sam@example.com"
    var scope: ProfileScopeKey { .signedIn(email) }

    private func serverSnapshot(_ profile: RemoteProfile?) -> ProfileDocumentSnapshot {
        ProfileDocumentSnapshot(profile: profile, isFromCache: false, hasPendingWrites: false)
    }

    @Test("Guests and signed-out sessions never sync")
    func guestsNeverSync() {
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)

        controller.authStateDidChange(.signedOut)
        controller.authStateDidChange(.guestLocal)
        store.toggleProvider(8, for: .guest)

        #expect(service.observedUserIDs.isEmpty)
        #expect(service.writes.isEmpty)
        #expect(controller.activeUserID == nil)
        #expect(store.storedSettings(for: .guest)?.subscribedProviderIDs == [8])
    }

    @Test("Signing in listens to the account's user document only")
    func listensToTheUserDocument() {
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: ProfileTestSupport.makeStore())
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        #expect(service.observedUserIDs == [uid])
        #expect(controller.activeUserID == uid)
    }

    @Test("First sign-in uploads this device's settings once when the account has none")
    func firstSignInUploadsLocalSettings() async throws {
        let store = ProfileTestSupport.makeStore()
        let photoName = try await store.photoStore.storePickedPhoto(ProfileTestSupport.image(width: 600, height: 600), for: scope)
        // Saved before sync existed, so no account uid yet.
        store.applySynced(ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [337, 8],
                                          username: "sam_99", photoFileName: photoName), scope: scope)
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))

        // A cached "no document" result is not enough to decide.
        service.send(ProfileDocumentSnapshot(profile: nil, isFromCache: true, hasPendingWrites: false))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(service.uploads.isEmpty)

        service.send(serverSnapshot(nil))
        #expect(await ProfileTestSupport.waitUntil { store.storedSettings(for: scope)?.accountUID == uid })
        let upload = try #require(service.uploads.first)
        #expect(service.uploads.count == 1)
        #expect(upload.userID == uid)
        #expect(upload.upload.displayName == "Sam")
        #expect(upload.upload.username == "sam_99")
        #expect(upload.upload.providerIDs == [8, 337])
        guard case let .replace(jpeg) = upload.upload.photo else {
            Issue.record("Expected the photo in the first upload")
            return
        }
        #expect(ProfilePhotoCodec.pixelSize(of: jpeg)?.width == 256)

        service.send(serverSnapshot(RemoteProfile()))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(service.uploads.count == 1)
    }

    @Test("Settings that belong to another account are never uploaded")
    func otherAccountSettingsStayLocal() async {
        let store = ProfileTestSupport.makeStore()
        store.applySynced(ProfileSettings(displayName: "Previous owner", avatarStyle: .classic, bio: "",
                                          subscribedProviderIDs: [8], accountUID: "uid-old"), scope: scope)
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(nil))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(service.uploads.isEmpty)
    }

    @Test("Untouched default settings are not uploaded")
    func defaultsAreNotUploaded() async {
        let service = FakeProfileSyncService()
        let store = ProfileTestSupport.makeStore()
        _ = store.load(scope: scope)
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(nil))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(service.uploads.isEmpty)
    }

    @Test("The account's profile replaces the device copy, keeping only valid values")
    func remoteProfileIsAppliedAndFiltered() async {
        let store = ProfileTestSupport.makeStore()
        store.applySynced(ProfileSettings(displayName: "Local", avatarStyle: .cinema, bio: "", subscribedProviderIDs: [15]),
                          scope: scope)
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        var localChanges = 0
        let subscription = store.localChanges.sink { _ in localChanges += 1 }
        defer { subscription.cancel() }
        controller.authStateDidChange(.signedIn(uid: uid, email: email))

        service.send(serverSnapshot(RemoteProfile(displayName: "Remote Sam", username: "Not Valid!",
                                                  providerIDs: [8, 999, 8, -1], photoUpdatedAt: nil)))

        let settings = store.storedSettings(for: scope)
        #expect(settings?.displayName == "Remote Sam")
        #expect(settings?.username == "")
        #expect(settings?.subscribedProviderIDs == [8])
        #expect(settings?.avatarStyle == .cinema)
        #expect(settings?.accountUID == uid)
        #expect(localChanges == 0)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(service.writes.isEmpty)
        #expect(service.uploads.isEmpty)
    }

    @Test("Snapshots with this device's pending writes are ignored")
    func pendingWritesAreIgnored() {
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        store.save(settings: ProfileSettings(displayName: "Mine", avatarStyle: .classic, bio: "", subscribedProviderIDs: []),
                   scope: scope)
        service.send(ProfileDocumentSnapshot(profile: RemoteProfile(displayName: "Older"), isFromCache: true,
                                             hasPendingWrites: true))
        #expect(store.storedSettings(for: scope)?.displayName == "Mine")
    }

    @Test("A service toggle is written with server-side merge once the document exists")
    func localEditsAreWritten() async throws {
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam", providerIDs: [])))

        store.toggleProvider(9, for: scope)
        #expect(await ProfileTestSupport.waitUntil { service.writes.count == 1 })
        let write = try #require(service.writes.first)
        #expect(write.userID == uid)
        #expect(write.documentExists)
        #expect(write.upload == ProfileUpload(displayName: "Sam", username: nil, providerIDs: [9], photo: .unchanged))
    }

    @Test("Before the document is known to exist, a write uses the create path")
    func firstWriteCreatesTheDocument() async throws {
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        store.toggleProvider(8, for: scope)
        #expect(await ProfileTestSupport.waitUntil { service.writes.count == 1 })
        #expect(service.writes.first?.documentExists == false)
    }

    @Test("A new photo is sent at 256 px, a removed one is deleted, and changes are spaced 5 s apart")
    func photoChangesAreWrittenAndThrottled() async throws {
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        let clock = TestClock()
        let controller = ProfileSyncController(service: service, store: store,
                                               sleep: { duration in await clock.record(duration) },
                                               now: { clock.now })
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam")))

        let model = EditProfileModel(store: store, scope: scope)
        model.choosePhoto(ProfileTestSupport.image(width: 800, height: 600))
        #expect(await model.save(currentScope: { self.scope }) == .saved)
        #expect(await ProfileTestSupport.waitUntil { service.writes.count == 1 })
        guard case let .replace(jpeg) = service.writes[0].upload.photo else {
            Issue.record("Expected a photo upload")
            return
        }
        #expect(ProfilePhotoCodec.pixelSize(of: jpeg)?.width == 256)

        clock.advance(by: .seconds(1))
        let remover = EditProfileModel(store: store, scope: scope)
        remover.removePhoto()
        #expect(await remover.save(currentScope: { self.scope }) == .saved)
        #expect(await ProfileTestSupport.waitUntil { service.writes.count == 2 })
        #expect(service.writes[1].upload.photo == .remove)
        let waited = try #require(clock.sleeps.first)
        #expect(waited == ProfileSyncController.photoWriteInterval - .seconds(1))
    }

    @Test("A new account photo is downloaded once and stored on the device")
    func remotePhotoIsFetched() async throws {
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        service.photo = ProfileTestSupport.image(width: 256, height: 256)
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        let stamp = Date(timeIntervalSince1970: 1_800_000_000)

        service.send(serverSnapshot(RemoteProfile(displayName: "Sam", photoUpdatedAt: stamp)))
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam", photoUpdatedAt: stamp)))
        #expect(await ProfileTestSupport.waitUntil { store.storedSettings(for: scope)?.photoUpdatedAt == stamp })
        let settings = try #require(store.storedSettings(for: scope))
        #expect(store.photoURL(for: settings, scope: scope) != nil)
        #expect(service.photoFetches == 1)

        // Removing the photo on another device clears it here.
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam", photoUpdatedAt: nil)))
        #expect(store.storedSettings(for: scope)?.photoFileName == nil)
        #expect(store.photoStore.fileNames().isEmpty)
    }

    @Test("A downloaded photo that fails validation is not stored")
    func invalidRemotePhotoIsDropped() async {
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        service.photo = ProfileTestSupport.image(width: 64, height: 64, type: .png)
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam", photoUpdatedAt: Date())))
        #expect(await ProfileTestSupport.waitUntil { service.photoFetches == 1 })
        try? await Task.sleep(for: .milliseconds(100))
        #expect(store.storedSettings(for: scope)?.photoFileName == nil)
        #expect(store.photoStore.fileNames().isEmpty)
    }

    @Test("Signing out deletes the device copy and stops syncing")
    func signOutRemovesDeviceCopy() async throws {
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        service.photo = ProfileTestSupport.image(width: 256, height: 256)
        let controller = ProfileSyncController(service: service, store: store)
        store.applySynced(ProfileSettings(displayName: "Guest", avatarStyle: .classic, bio: "", subscribedProviderIDs: [8]),
                          scope: .guest)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam", photoUpdatedAt: Date())))
        #expect(await ProfileTestSupport.waitUntil { store.storedSettings(for: scope)?.photoFileName != nil })

        controller.authStateDidChange(.signedOut)
        #expect(store.storedSettings(for: scope) == nil)
        #expect(store.photoStore.fileNames().isEmpty)
        #expect(service.cancellations == 1)
        #expect(controller.activeUserID == nil)
        #expect(store.storedSettings(for: .guest)?.subscribedProviderIDs == [8])

        store.toggleProvider(15, for: scope)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(service.writes.isEmpty)
    }

    @Test("Switching accounts deletes the first account's copy and listens to the second")
    func switchingAccounts() {
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam")))
        controller.authStateDidChange(.signedIn(uid: "uid-kim", email: "kim@example.com"))
        #expect(store.storedSettings(for: scope) == nil)
        #expect(service.observedUserIDs == [uid, "uid-kim"])
    }

#if canImport(FirebaseFirestore)
    @Test("The first write is a full create; later writes keep createdAt")
    func firestorePayloads() {
        let upload = ProfileUpload(displayName: "Sam", username: nil, providerIDs: [8], photo: .replace(Data([1])))
        let create = FirestoreProfileSyncService.userFields(upload, isNewDocument: true)
        let update = FirestoreProfileSyncService.userFields(upload, isNewDocument: false)
        #expect(Set(create.keys) == ["schemaVersion", "createdAt", "updatedAt", "displayName", "providerIDs", "photoUpdatedAt"])
        #expect(create["schemaVersion"] as? Int == 1)
        #expect(Set(update.keys) == ["updatedAt", "displayName", "providerIDs", "username", "photoUpdatedAt"])
        #expect(!(create["updatedAt"] is Date))
        let photo = FirestoreProfileSyncService.photoFields(Data([1, 2]))
        #expect(Set(photo.keys) == ["schemaVersion", "jpeg", "updatedAt"])
    }

    @Test("Received fields of the wrong type are ignored")
    func remoteProfileDecoding() {
        let profile = FirestoreProfileSyncService.remoteProfile(from: [
            "displayName": 12, "username": "sam", "providerIDs": [8, "15", 337], "photoUpdatedAt": "yesterday"
        ])
        #expect(profile == RemoteProfile(displayName: nil, username: "sam", providerIDs: [8, 337], photoUpdatedAt: nil))
    }
#endif
}

@MainActor
private final class FakeProfileSyncService: ProfileSyncServicing {
    struct Write { let upload: ProfileUpload; let userID: String; let documentExists: Bool }
    struct Upload { let upload: ProfileUpload; let userID: String }

    var observedUserIDs: [String] = []
    var cancellations = 0
    var writes: [Write] = []
    var uploads: [Upload] = []
    var photo: Data?
    var photoFetches = 0
    private var onChange: (@MainActor (Result<ProfileDocumentSnapshot, Error>) -> Void)?

    func send(_ snapshot: ProfileDocumentSnapshot) {
        onChange?(.success(snapshot))
    }

    func observeProfile(
        for userID: String, onChange: @escaping @MainActor (Result<ProfileDocumentSnapshot, Error>) -> Void
    ) throws -> ProfileObservation {
        observedUserIDs.append(userID)
        self.onChange = onChange
        return ProfileObservation { [weak self] in
            self?.cancellations += 1
            self?.onChange = nil
        }
    }

    func write(_ upload: ProfileUpload, for userID: String, documentExists: Bool) async throws {
        writes.append(Write(upload: upload, userID: userID, documentExists: documentExists))
    }

    func uploadIfAbsent(_ upload: ProfileUpload, for userID: String) async throws -> Bool {
        uploads.append(Upload(upload: upload, userID: userID))
        return true
    }

    func fetchPhoto(for _: String) async throws -> Data? {
        photoFetches += 1
        return photo
    }
}

@MainActor
private final class TestClock {
    private(set) var now = ContinuousClock.now
    private(set) var sleeps: [Duration] = []

    func advance(by duration: Duration) { now += duration }

    func record(_ duration: Duration) {
        sleeps.append(duration)
        now += duration
    }
}

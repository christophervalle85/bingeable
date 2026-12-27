import Combine
import UniformTypeIdentifiers
import Foundation
import Testing
@testable import bingeable

@MainActor
struct ProfileSyncControllerTests {
    let uid = "uid-sam"
    let email = "sam@example.com"
    var scope: ProfileScopeKey { .signedIn(uid) }

    private func serverSnapshot(_ profile: RemoteProfile?) -> ProfileDocumentSnapshot {
        ProfileDocumentSnapshot(profile: profile, isFromCache: false, hasPendingWrites: false)
    }

    // MARK: Paused while the account may be gone

    @Test("A first upload that was being prepared when the pause began is sent only after it ends")
    func pauseStopsAFirstUpload() async throws {
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        let watch = FakeDeletionWatch()
        let controller = ProfileSyncController(service: service, store: store, deletionWatch: watch)
        // Saved before profiles synced, so it isn't marked as an unsent edit.
        store.applySynced(ProfileSettings(
            displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [337]
        ), scope: scope)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        // Starts preparing the upload, which waits for its turn on the main actor.
        service.send(serverSnapshot(nil))
        #expect(service.uploads.isEmpty)
        watch.isPaused = true
        service.send(serverSnapshot(nil))
        try await Task.sleep(for: .milliseconds(100))
        #expect(service.uploads.isEmpty)
        #expect(service.writes.isEmpty)

        watch.isPaused = false
        controller.syncPauseDidChange()
        #expect(await ProfileTestSupport.waitUntil { !service.uploads.isEmpty })
        #expect(service.uploads.map(\.upload.providerIDs) == [[337]])
    }

    @Test("A copy held back by a write is used when a pause ends, not overwritten")
    func pauseEndsWithAHeldCopy() async throws {
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        let watch = FakeDeletionWatch()
        let controller = ProfileSyncController(service: service, store: store, deletionWatch: watch)
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam", providerIDs: [8], updatedAt: stamp)))
        service.holdsWrites = true
        store.toggleProvider(337, for: scope)
        #expect(await ProfileTestSupport.waitUntil { service.hasHeldWrite })

        // Another device's change arrives, then the pause, and the write fails during it.
        service.send(serverSnapshot(RemoteProfile(
            displayName: "Newer", providerIDs: [15], updatedAt: stamp.addingTimeInterval(60)
        )))
        watch.isPaused = true
        service.writeError = OfflineError()
        service.releaseWrites()
        try await Task.sleep(for: .milliseconds(50))
        #expect(store.storedSettings(for: scope)?.displayName == "Sam")

        service.holdsWrites = false
        service.writeError = nil
        watch.isPaused = false
        controller.syncPauseDidChange()
        #expect(store.storedSettings(for: scope)?.displayName == "Newer")
        try await Task.sleep(for: .milliseconds(50))
        #expect(service.writes.count == 1, "The older edit isn't sent again.")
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

    @Test("A renewed sign-in reattaches the listener, keeps unsent edits and receives later changes")
    func reconnectKeepsUnsentEdits() async {
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        let gate = AccountUsernameGate()
        let controller = ProfileSyncController(service: service, store: store, usernameGate: gate)
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        var remote = RemoteProfile(displayName: "Sam", username: "sam_99", providerIDs: [8], updatedAt: stamp)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(remote))

        // The write fails while the session is gone, so the edit stays unsent.
        service.writeError = OfflineError()
        store.toggleProvider(337, for: scope)
        #expect(await ProfileTestSupport.waitUntil { service.writes.count == 1 })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(store.storedSettings(for: scope)?.hasUnsyncedChanges == true)

        var statuses: [AccountUsernameGate.Status] = []
        let watch = gate.$status.sink { statuses.append($0) }
        defer { watch.cancel() }

        // Another account's renewal is ignored.
        controller.reconnect(uid: "uid-someone-else")
        #expect(service.observedUserIDs == [uid])

        service.writeError = nil
        controller.reconnect(uid: uid)
        #expect(service.observedUserIDs == [uid, uid])
        #expect(service.cancellations == 1)
        #expect(controller.activeUserID == uid)
        #expect(store.storedSettings(for: scope)?.displayName == "Sam")
        #expect(store.storedSettings(for: scope)?.subscribedProviderIDs == [8, 337])

        service.send(serverSnapshot(remote))
        #expect(await ProfileTestSupport.waitUntil { service.writes.count == 2 })
        #expect(service.writes.last?.upload.providerIDs == [8, 337])
        #expect(await ProfileTestSupport.waitUntil { store.storedSettings(for: scope)?.hasUnsyncedChanges == false })

        remote.displayName = "Sam on another device"
        remote.providerIDs = [8, 337]
        remote.updatedAt = stamp.addingTimeInterval(60)
        service.send(serverSnapshot(remote))
        #expect(await ProfileTestSupport.waitUntil {
            store.storedSettings(for: scope)?.displayName == "Sam on another device"
        })
        #expect(statuses.allSatisfy { $0 == .satisfied })
    }

    @Test("A renewed sign-in after signing out does nothing")
    func reconnectAfterSignOut() {
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: ProfileTestSupport.makeStore())
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        controller.authStateDidChange(.signedOut)
        controller.reconnect(uid: uid)
        #expect(service.observedUserIDs == [uid])
        #expect(controller.activeUserID == nil)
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

    @Test("A device username the account doesn't have is cleared, not sent", arguments: [
        (nil, "uid-sam", false), ("", "uid-sam", true), ("Not Valid!", nil, true), (nil, "uid-other", false)
    ] as [(String?, String?, Bool)])
    func deviceUsernameIsCleared(remote: String?, localUID: String?, unsynced: Bool) async {
        let store = ProfileTestSupport.makeStore()
        store.applySynced(ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [],
                                          username: "sam_99", accountUID: localUID, hasUnsyncedChanges: unsynced),
                          scope: scope)
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))

        service.send(serverSnapshot(RemoteProfile(displayName: "Remote Sam", username: remote, providerIDs: [8])))
        #expect(store.storedSettings(for: scope)?.username == "")
        // Unsynced edits to other fields may still be sent; a profile write has no username
        // field at all (see the userFields tests).
        try? await Task.sleep(for: .milliseconds(50))
        #expect(store.storedSettings(for: scope)?.username == "")
        if !unsynced { #expect(service.writes.isEmpty) }
    }

    @Test("A cached copy without a username doesn't clear one; a server copy does")
    func cachedCopyKeepsUsernameUntilServerSays() {
        let store = ProfileTestSupport.makeStore()
        store.applySynced(ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [],
                                          username: "sam_99", accountUID: uid), scope: scope)
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(ProfileDocumentSnapshot(profile: RemoteProfile(displayName: "Sam"), isFromCache: true,
                                             hasPendingWrites: false))
        #expect(store.storedSettings(for: scope)?.username == "sam_99")
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam")))
        #expect(store.storedSettings(for: scope)?.username == "")
    }

    @Test("The account's username replaces the device's", arguments: [
        ("", "sam_99"), ("sam_local", "sam_99"), ("sam_99", "sam_99"), ("", "old.name"), ("sam_local", "")
    ])
    func accountUsernameWins(local: String, remote: String) {
        let store = ProfileTestSupport.makeStore()
        store.applySynced(ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [],
                                          username: local, accountUID: uid), scope: scope)
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam", username: remote, providerIDs: [])))
        #expect(store.storedSettings(for: scope)?.username == ProfileUsername.sanitized(remote))
    }

    @Test("A name just claimed on this device survives a copy that predates the claim")
    func claimedNameSurvivesOlderCopy() {
        let store = ProfileTestSupport.makeStore()
        let gate = AccountUsernameGate()
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store, usernameGate: gate)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(nil))
        #expect(gate.status == .required)

        gate.didClaim("sam_99", uid: uid)
        var settings = store.storedSettings(for: scope) ?? .defaults(for: scope)
        settings.username = "sam_99"
        store.applySynced(settings, scope: scope)
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam")))
        #expect(store.storedSettings(for: scope)?.username == "sam_99")
        #expect(gate.status == .satisfied)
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
        // The name matches the account's, so it is left out.
        #expect(write.upload == ProfileUpload(displayName: nil, providerIDs: [9], photo: .unchanged))
    }

    @Test("A name saved before the current rules stays as it is, and later edits still save")
    func legacyNameIsKept() async throws {
        let legacy = "Sam  @home"
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(displayName: legacy, username: "sam_99", providerIDs: [])))
        #expect(store.storedSettings(for: scope)?.displayName == legacy)

        store.toggleProvider(9, for: scope)
        #expect(await ProfileTestSupport.waitUntil { service.writes.count == 1 })
        let write = try #require(service.writes.first)
        #expect(write.upload.displayName == nil, "The unchanged name isn't sent back")
        #expect(write.upload.providerIDs == [9])
        #expect(store.storedSettings(for: scope)?.displayName == legacy)

        // The account's copy of that write settles it; nothing is sent again.
        service.send(serverSnapshot(RemoteProfile(displayName: legacy, username: "sam_99", providerIDs: [9],
                                                  updatedAt: Date())))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(service.writes.count == 1)
        #expect(store.storedSettings(for: scope)?.hasUnsyncedChanges == false)
        #expect(store.storedSettings(for: scope)?.displayName == legacy)
    }

    @Test("A changed name is sent, tidied")
    func editedNameIsSent() async throws {
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam  @home", providerIDs: [])))
        var settings = try #require(store.storedSettings(for: scope))
        settings.displayName = "  Sam   Home "
        store.save(settings: settings, scope: scope)
        #expect(await ProfileTestSupport.waitUntil { service.writes.count == 1 })
        #expect(service.writes.first?.upload.displayName == "Sam Home")
    }

    @Test("The account's username is set even when this account has no device copy yet")
    func applySetsUsernameWithoutLocalCopy() {
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        #expect(store.storedSettings(for: scope) == nil)
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam", username: "sam_99", providerIDs: [])))
        #expect(store.storedSettings(for: scope)?.username == "sam_99")
    }

    @Test("A username alone on the account doesn't stop the first upload")
    func usernameOnlyDocumentStillGetsFirstUpload() async {
        let store = ProfileTestSupport.makeStore()
        store.save(settings: ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [8]),
                   scope: scope)
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(username: "sam_99")))
        #expect(await ProfileTestSupport.waitUntil { !service.uploads.isEmpty || !service.writes.isEmpty })
        let sent = service.uploads.first?.upload ?? service.writes.first?.upload
        #expect(sent?.providerIDs == [8])
        #expect(store.storedSettings(for: scope)?.username == "sam_99")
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

    // MARK: The account's email changes

    /// Signed in with a server copy, and what its username gate says from then on.
    @MainActor
    private final class SyncedAccount {
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        let controller: ProfileSyncController
        var remote = RemoteProfile(displayName: "Sam", username: "sam_99", providerIDs: [8],
                                   updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        private let uid: String
        private let gate = AccountUsernameGate()
        private var statuses: [AccountUsernameGate.Status] = []
        private var watch: AnyCancellable?

        init(uid: String, email: String) {
            self.uid = uid
            controller = ProfileSyncController(service: service, store: store, usernameGate: gate, sleep: { _ in })
            controller.authStateDidChange(.signedIn(uid: uid, email: email))
            sendRemote()
            watch = gate.$status.sink { [weak self] in self?.statuses.append($0) }
        }

        var settings: ProfileSettings? { store.storedSettings(for: .signedIn(uid)) }

        func sendRemote() {
            service.send(ProfileDocumentSnapshot(profile: remote, isFromCache: false, hasPendingWrites: false))
        }

        func changeEmail() {
            controller.authStateDidChange(.signedIn(uid: uid, email: "sam.new@example.com"))
        }

        func expectSyncKeptRunning(sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(controller.activeUserID == uid, sourceLocation: sourceLocation)
            #expect(service.observedUserIDs == [uid], sourceLocation: sourceLocation)
            #expect(service.cancellations == 0, sourceLocation: sourceLocation)
            #expect(statuses.allSatisfy { $0 == .satisfied }, sourceLocation: sourceLocation)
            #expect(gate.hasServerCopy, sourceLocation: sourceLocation)
        }
    }

    @Test("A new email keeps the device copy, its photo and the sync that was running")
    func emailChangeKeepsACleanCopy() async throws {
        let account = SyncedAccount(uid: uid, email: email)
        account.service.photo = ProfileTestSupport.image(width: 256, height: 256)
        account.remote.photoUpdatedAt = account.remote.updatedAt
        account.sendRemote()
        #expect(await ProfileTestSupport.waitUntil { account.settings?.photoFileName != nil })
        let before = try #require(account.settings)
        let photo = try #require(before.photoFileName)

        account.changeEmail()
        #expect(account.settings == before)
        #expect(account.store.photoStore.fileNames() == [photo])
        account.expectSyncKeptRunning()
        #expect(account.service.writes.isEmpty && account.service.uploads.isEmpty)

        // The same listener goes on, and signing out still removes the copy.
        account.remote.displayName = "Sam on another device"
        account.sendRemote()
        #expect(account.settings?.displayName == "Sam on another device")
        #expect(account.service.photoFetches == 1)
        account.controller.authStateDidChange(.signedOut)
        #expect(account.settings == nil)
        #expect(account.store.photoStore.fileNames().isEmpty)
    }

    @Test("A new email keeps unsent edits, and they go to the same account")
    func emailChangeKeepsUnsentEdits() async throws {
        let account = SyncedAccount(uid: uid, email: email)
        account.service.writeError = OfflineError()
        account.store.toggleProvider(337, for: scope)
        #expect(await ProfileTestSupport.waitUntil { account.service.writes.count == 1 })
        try await Task.sleep(for: .milliseconds(50))
        let before = try #require(account.settings)
        #expect(before.hasUnsyncedChanges)

        account.changeEmail()
        #expect(account.settings == before)
        account.expectSyncKeptRunning()

        account.service.writeError = nil
        account.sendRemote()
        #expect(await ProfileTestSupport.waitUntil { account.settings?.hasUnsyncedChanges == false })
        #expect(account.service.writes.map(\.userID) == [uid, uid])
        #expect(account.service.writes.last?.upload.providerIDs == [8, 337])
    }

    @Test("A new email keeps an unsent photo, and it goes to the same account")
    func emailChangeKeepsAnUnsentPhoto() async throws {
        let account = SyncedAccount(uid: uid, email: email)
        account.service.writeError = OfflineError()
        let model = EditProfileModel(store: account.store, scope: scope)
        model.choosePhoto(ProfileTestSupport.image(width: 300, height: 300))
        #expect(await model.save(currentScope: { self.scope }) == .saved)
        #expect(await ProfileTestSupport.waitUntil { account.service.writes.count == 1 })
        try await Task.sleep(for: .milliseconds(50))
        let photo = try #require(account.settings?.photoFileName)

        account.changeEmail()
        #expect(account.settings?.hasUnsyncedPhoto == true)
        #expect(account.settings?.photoFileName == photo)
        #expect(account.store.photoStore.fileNames() == [photo])
        account.expectSyncKeptRunning()

        account.service.writeError = nil
        account.sendRemote()
        #expect(await ProfileTestSupport.waitUntil { account.settings?.hasUnsyncedPhoto == false })
        #expect(account.service.writes.map(\.userID) == [uid, uid])
        guard case .replace = account.service.writes.last?.upload.photo else {
            Issue.record("Expected the photo to be sent")
            return
        }
        #expect(account.store.photoStore.fileNames() == [photo])
    }

    @Test("A write that is running when the email changes finishes and settles the edit")
    func emailChangeDuringAWrite() async throws {
        let account = SyncedAccount(uid: uid, email: email)
        account.service.holdsWrites = true
        account.store.toggleProvider(337, for: scope)
        #expect(await ProfileTestSupport.waitUntil { account.service.hasHeldWrite })

        account.changeEmail()
        // A copy from before the write waits for it.
        account.sendRemote()
        #expect(account.settings?.subscribedProviderIDs == [8, 337])
        #expect(account.settings?.hasUnsyncedChanges == true)

        account.service.holdsWrites = false
        account.service.releaseWrites()
        #expect(await ProfileTestSupport.waitUntil { account.settings?.hasUnsyncedChanges == false })
        try await Task.sleep(for: .milliseconds(50))
        #expect(account.settings?.subscribedProviderIDs == [8, 337])
        #expect(account.service.writes.count == 1)
        account.expectSyncKeptRunning()
    }

    @Test("Another account that uses the first one's email gets its own copy, and neither is lost or mixed up")
    func sameEmailOtherAccount() async throws {
        let account = SyncedAccount(uid: uid, email: email)
        account.service.writeError = OfflineError()
        account.store.toggleProvider(337, for: scope)
        #expect(await ProfileTestSupport.waitUntil { account.service.writes.count == 1 })
        try await Task.sleep(for: .milliseconds(50))
        let unsent = try #require(account.settings)

        let kim = ProfileScopeKey.signedIn("uid-kim")
        account.controller.authStateDidChange(.signedIn(uid: "uid-kim", email: email))
        #expect(account.service.observedUserIDs == [uid, "uid-kim"])
        #expect(account.store.storedSettings(for: kim) == nil)
        account.service.writeError = nil
        account.service.send(serverSnapshot(RemoteProfile(displayName: "Kim", username: "kim", providerIDs: [15])))
        #expect(account.store.storedSettings(for: kim)?.displayName == "Kim")
        #expect(account.settings == unsent)
        #expect(account.service.writes.count == 1)

        account.controller.authStateDidChange(.signedIn(uid: uid, email: email))
        #expect(account.store.storedSettings(for: kim) == nil, "Kim's account has everything in it.")
        account.sendRemote()
        #expect(await ProfileTestSupport.waitUntil { account.settings?.hasUnsyncedChanges == false })
        #expect(account.service.writes.map(\.userID) == [uid, uid])
        #expect(account.service.writes.last?.upload.providerIDs == [8, 337])
    }

    @Test("A name equal to the email's first part, left by older versions, counts as no name")
    func oldEmailDefaultIsCleared() {
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(displayName: "sam", providerIDs: [8])))
        #expect(store.load(scope: scope).displayName == "")
        #expect(store.load(scope: scope).subscribedProviderIDs == [8])
        #expect(service.writes.isEmpty)

        // Once someone saves it as their name, it stays, also when the account's copy comes back.
        var named = store.load(scope: scope)
        named.displayName = "sam"
        store.save(settings: named, scope: scope)
        #expect(store.load(scope: scope).displayName == "sam")
        controller.authStateDidChange(.signedOut)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(displayName: "sam", providerIDs: [8, 15],
                                                  updatedAt: Date(timeIntervalSince1970: 1))))
        #expect(store.load(scope: scope).displayName == "sam")

        // Guests and other names are untouched.
        store.save(settings: ProfileSettings(displayName: "sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: []),
                   scope: .guest)
        #expect(store.load(scope: .guest).displayName == "sam")
        controller.authStateDidChange(.signedIn(uid: "uid-max", email: "max@example.com"))
        service.send(serverSnapshot(RemoteProfile(displayName: "sam")))
        #expect(store.load(scope: .signedIn("uid-max")).displayName == "sam")
    }

    // MARK: Account changes and unsynced edits

    @Test("Signing in as another account while a first upload runs still delivers that account's profile")
    func accountSwitchDuringUpload() async throws {
        let store = ProfileTestSupport.makeStore()
        store.applySynced(ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [8]),
                          scope: scope)
        let service = FakeProfileSyncService()
        service.holdsUploads = true
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(nil))
        #expect(await ProfileTestSupport.waitUntil { service.hasHeldUpload })

        controller.authStateDidChange(.signedOut)
        let kim = ProfileScopeKey.signedIn("uid-kim")
        controller.authStateDidChange(.signedIn(uid: "uid-kim", email: "kim@example.com"))
        service.send(serverSnapshot(RemoteProfile(displayName: "Kim", providerIDs: [15])))
        #expect(store.storedSettings(for: kim)?.displayName == "Kim")

        // The first account's upload finishing late changes nothing for the second.
        service.releaseUploads()
        try? await Task.sleep(for: .milliseconds(50))
        service.send(serverSnapshot(RemoteProfile(displayName: "Kim Two", providerIDs: [15])))
        #expect(store.storedSettings(for: kim)?.displayName == "Kim Two")
        #expect(store.storedSettings(for: scope)?.accountUID == nil)
    }

    @Test("Sign-out keeps a profile the account never received")
    func signOutKeepsUnsyncedProfile() async {
        // The first upload fails.
        let store = ProfileTestSupport.makeStore()
        store.applySynced(ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [8]),
                          scope: scope)
        let service = FakeProfileSyncService()
        service.uploadError = OfflineError()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(nil))
        #expect(await ProfileTestSupport.waitUntil { service.uploads.count == 1 })
        try? await Task.sleep(for: .milliseconds(50))
        controller.authStateDidChange(.signedOut)
        #expect(store.storedSettings(for: scope)?.displayName == "Sam")

        // An edit fails to write.
        service.writeError = OfflineError()
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam")))
        store.toggleProvider(15, for: scope)
        #expect(await ProfileTestSupport.waitUntil { service.writes.count == 1 })
        try? await Task.sleep(for: .milliseconds(50))
        controller.authStateDidChange(.signedOut)
        #expect(store.storedSettings(for: scope)?.hasUnsyncedChanges == true)
        // The account's copy (no services) replaced the older device copy before the edit.
        #expect(store.storedSettings(for: scope)?.subscribedProviderIDs == [15])

        // An edit made before any server answer.
        let fresh = ProfileTestSupport.makeStore()
        let quiet = FakeProfileSyncService()
        quiet.writeError = OfflineError()
        let other = ProfileSyncController(service: quiet, store: fresh)
        other.authStateDidChange(.signedIn(uid: uid, email: email))
        fresh.toggleProvider(9, for: scope)
        other.authStateDidChange(.signedOut)
        #expect(fresh.storedSettings(for: scope)?.subscribedProviderIDs == [9])
    }

    @Test("A kept edit is sent on the next sign-in when the account lacks it or has an older copy")
    func keptEditIsSentNextTime() async throws {
        let seen = Date(timeIntervalSince1970: 1_800_000_000)
        for remote in [nil, RemoteProfile(displayName: "Old", providerIDs: [8], updatedAt: seen)] {
            let store = ProfileTestSupport.makeStore()
            seedEdit(store, baseline: seen)
            let service = FakeProfileSyncService()
            let controller = ProfileSyncController(service: service, store: store)
            controller.authStateDidChange(.signedIn(uid: uid, email: email))
            // A write from the change above is not expected: the store saved before sign-in.
            service.send(serverSnapshot(remote))

            #expect(await ProfileTestSupport.waitUntil { store.storedSettings(for: scope)?.hasUnsyncedChanges == false })
            let write = try #require(service.writes.last)
            #expect(write.upload.displayName == "Offline edit")
            #expect(write.upload.providerIDs == [337])
            #expect(write.documentExists == (remote != nil))
            #expect(service.uploads.isEmpty)
            #expect(store.storedSettings(for: scope)?.accountUID == uid)

            controller.authStateDidChange(.signedOut)
            #expect(store.storedSettings(for: scope) == nil)
        }
    }

    @Test("A newer copy on the account replaces a kept edit")
    func newerAccountCopyWins() async {
        let store = ProfileTestSupport.makeStore()
        let seen = Date(timeIntervalSince1970: 1_800_000_000)
        seedEdit(store, baseline: seen)
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(displayName: "Other phone", providerIDs: [8],
                                                  updatedAt: seen.addingTimeInterval(60))))

        let settings = store.storedSettings(for: scope)
        #expect(settings?.displayName == "Other phone")
        #expect(settings?.subscribedProviderIDs == [8])
        #expect(settings?.hasUnsyncedChanges == false)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(service.writes.isEmpty)
    }

    @Test("Offline, a cached document lets edits queue as plain writes, and an older server copy doesn't overwrite them")
    func offlineEditsSurvive() async throws {
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        service.writeError = OfflineError()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(ProfileDocumentSnapshot(profile: RemoteProfile(displayName: "Sam", providerIDs: [8],
                                                                    updatedAt: .distantPast),
                                             isFromCache: true, hasPendingWrites: false))
        store.toggleProvider(15, for: scope)
        #expect(await ProfileTestSupport.waitUntil { service.writes.count == 1 })
        #expect(service.writes[0].documentExists)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(store.storedSettings(for: scope)?.hasUnsyncedChanges == true)

        // Back online, the server still has the older copy.
        service.writeError = nil
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam", providerIDs: [8], updatedAt: .distantPast)))
        #expect(store.storedSettings(for: scope)?.subscribedProviderIDs == [8, 15])
        #expect(await ProfileTestSupport.waitUntil { service.writes.count == 2 })
        #expect(service.writes[1].upload.providerIDs == [8, 15])
        #expect(await ProfileTestSupport.waitUntil { store.storedSettings(for: scope)?.hasUnsyncedChanges == false })
    }

    @Test("A photo whose file is gone stops being unsynced; the other changes are still written")
    func missingPhotoFileStillWritesFields() async throws {
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam")))

        // A valid name whose file is missing.
        var settings = store.load(scope: scope)
        settings.displayName = "Sam New"
        settings.photoFileName = "\(ProfilePhotoStore.fileNamePrefix(for: scope))-\(UUID().uuidString).jpg"
        store.save(settings: settings, scope: scope)

        #expect(await ProfileTestSupport.waitUntil { service.writes.count == 1 })
        #expect(service.writes[0].upload.displayName == "Sam New")
        #expect(service.writes[0].upload.photo == .unchanged)
        #expect(await ProfileTestSupport.waitUntil { store.storedSettings(for: scope)?.hasUnsyncedChanges == false })
        #expect(store.storedSettings(for: scope)?.hasUnsyncedPhoto == false)
        #expect(store.storedSettings(for: scope)?.photoFileName == nil)
    }

    @Test("A photo that can't be prepared survives the acknowledgement of the other changes, without repeat writes")
    func unreadablePhotoSurvivesOwnAcknowledgement() async throws {
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        let seen = Date(timeIntervalSince1970: 1_800_000_000)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam", updatedAt: seen)))

        // The file exists but isn't an image the codec can read.
        let name = "\(ProfilePhotoStore.fileNamePrefix(for: scope))-\(UUID().uuidString).jpg"
        try FileManager.default.createDirectory(at: store.photoStore.directory, withIntermediateDirectories: true)
        try Data("not a photo".utf8).write(to: store.photoStore.url(forFileName: name))
        var settings = store.load(scope: scope)
        settings.displayName = "Sam New"
        settings.photoFileName = name
        store.save(settings: settings, scope: scope)
        #expect(await ProfileTestSupport.waitUntil { service.writes.count == 1 })
        #expect(await ProfileTestSupport.waitUntil { store.storedSettings(for: scope)?.hasUnsyncedChanges == false })

        // The server's copy of that write, stamped later than anything seen before.
        let acknowledged = RemoteProfile(displayName: "Sam New", providerIDs: [], updatedAt: seen.addingTimeInterval(5))
        service.send(serverSnapshot(acknowledged))
        service.send(serverSnapshot(acknowledged))
        try? await Task.sleep(for: .milliseconds(100))

        let kept = try #require(store.storedSettings(for: scope))
        #expect(kept.photoFileName == name)
        #expect(kept.hasUnsyncedPhoto)
        #expect(kept.syncBaseline == acknowledged.updatedAt)
        #expect(service.writes.count == 1)
    }

    @Test("The device clock doesn't decide who wins", arguments: [-86_400.0 * 365, 0, 86_400.0 * 365])
    func deviceClockDoesNotDecide(_ skew: TimeInterval) async throws {
        let seen = Date(timeIntervalSince1970: 1_800_000_000)
        for (serverTime, editWins) in [(seen, true), (seen.addingTimeInterval(1), false)] {
            let store = ProfileSettingsStore(defaults: ProfileTestSupport.isolatedDefaults(),
                                             photoStore: ProfileTestSupport.temporaryPhotoStore(),
                                             now: { Date().addingTimeInterval(skew) })
            seedEdit(store, baseline: seen)
            let service = FakeProfileSyncService()
            let controller = ProfileSyncController(service: service, store: store)
            controller.authStateDidChange(.signedIn(uid: uid, email: email))
            service.send(serverSnapshot(RemoteProfile(displayName: "Other phone", providerIDs: [8], updatedAt: serverTime)))

            if editWins {
                // Nobody changed the account since the edit began, so the edit is sent.
                #expect(await ProfileTestSupport.waitUntil { service.writes.count == 1 })
                #expect(service.writes.first?.upload.displayName == "Offline edit")
            } else {
                // The account changed after the edit began, so its copy wins.
                try? await Task.sleep(for: .milliseconds(50))
                #expect(service.writes.isEmpty)
                #expect(store.storedSettings(for: scope)?.displayName == "Other phone")
                #expect(store.storedSettings(for: scope)?.hasUnsyncedChanges == false)
            }
        }
    }

    @Test("An edit with no known account copy behind it gives way to the account's copy")
    func editWithoutBaselineGivesWay() async {
        let store = ProfileTestSupport.makeStore()
        store.save(settings: ProfileSettings(displayName: "Offline edit", avatarStyle: .classic, bio: "",
                                             subscribedProviderIDs: [337]), scope: scope)
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(displayName: "Account", updatedAt: Date(timeIntervalSince1970: 1))))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(service.writes.isEmpty)
        #expect(store.storedSettings(for: scope)?.displayName == "Account")
    }

    @Test("A copy stamped with another account's uid is never sent")
    func otherAccountsUnsyncedCopyIsNotPushed() async {
        let seen = Date(timeIntervalSince1970: 1_800_000_000)
        for remote in [nil, RemoteProfile(displayName: "Sam", updatedAt: seen)] {
            let store = ProfileTestSupport.makeStore()
            store.applySynced(ProfileSettings(displayName: "Previous owner", avatarStyle: .classic, bio: "",
                                              subscribedProviderIDs: [8], accountUID: "uid-old", hasUnsyncedChanges: true,
                                              editedAt: seen, serverUpdatedAt: seen, syncBaseline: seen), scope: scope)
            let service = FakeProfileSyncService()
            let controller = ProfileSyncController(service: service, store: store)
            controller.authStateDidChange(.signedIn(uid: uid, email: email))
            service.send(serverSnapshot(remote))
            try? await Task.sleep(for: .milliseconds(50))
            #expect(service.writes.isEmpty)
            #expect(service.uploads.isEmpty)
        }
    }

    /// An unsynced edit made after the device saw the account at `baseline`.
    private func seedEdit(_ store: ProfileSettingsStore, baseline: Date) {
        store.applySynced(ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [8],
                                          accountUID: uid, serverUpdatedAt: baseline), scope: scope)
        store.save(settings: ProfileSettings(displayName: "Offline edit", avatarStyle: .classic, bio: "",
                                             subscribedProviderIDs: [337], accountUID: uid,
                                             serverUpdatedAt: baseline), scope: scope)
    }

    // MARK: Bio and genres

    @Test("A bio typed by older versions is never uploaded, even after a profile edit")
    func legacyBioIsNeverUploaded() {
        let settings = ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "Old local bio",
                                       subscribedProviderIDs: [8], hasEditedProfile: true)
        let unknown = ProfileSyncController.upload(from: settings, photo: .unchanged)
        #expect(unknown.bio == nil)
        let known = ProfileSyncController.upload(
            from: settings, photo: .unchanged, account: .init(displayName: "Sam", bio: "", genreIDs: [])
        )
        #expect(known.bio == nil)
        #expect(known.genreIDs == nil)
    }

    @Test("The bio and genres are sent only when they differ from the account's", arguments: [
        // (local bio, local genres, account bio, account genres, expected bio, expected genres)
        ("Same", [35], "Same", [35], nil, nil),
        ("New", [35], "Old", [35], "New", nil),
        ("", [35], "Old", [35], "", nil),
        ("Same", [18, 35], "Same", [35, 18], nil, [18, 35]),
        ("Same", [], "Same", [35], nil, [])
    ] as [(String, [Int], String, [Int], String?, [Int]?)])
    func onlyChangedFieldsAreSent(
        bio: String, genres: [Int], accountBio: String, accountGenres: [Int], expectedBio: String?, expectedGenres: [Int]?
    ) {
        let settings = ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [],
                                       profileBio: bio, favoriteGenreIDs: genres,
                                       hasUnsyncedBio: true, hasUnsyncedGenres: true)
        let upload = ProfileSyncController.upload(
            from: settings, photo: .unchanged, account: .init(displayName: "Sam", bio: accountBio, genreIDs: accountGenres)
        )
        #expect(upload.bio == expectedBio)
        #expect(upload.genreIDs == expectedGenres)
    }

    @Test("Only a bio and genres edited on this device are sent; a cleared bio is sent as a removal")
    func onlyEditedFieldsAreSent() {
        let unedited = ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [],
                                       profileBio: "Seen before", favoriteGenreIDs: [35])
        for account in [ProfileSyncController.AccountCopy.unknown, .init(displayName: "Sam", bio: "Other", genreIDs: [18])] {
            let upload = ProfileSyncController.upload(from: unedited, photo: .unchanged, account: account)
            #expect(upload.bio == nil)
            #expect(upload.genreIDs == nil)
        }
        var cleared = unedited
        cleared.profileBio = ""
        cleared.favoriteGenreIDs = []
        cleared.hasUnsyncedBio = true
        cleared.hasUnsyncedGenres = true
        let sent = ProfileSyncController.upload(from: cleared, photo: .unchanged)
        #expect(sent.bio == "", "A deliberate clear is sent even before the account's copy is known")
        #expect(sent.genreIDs == [])
    }

    @Test("A bio the app's rules refuse is never sent", arguments: [
        String(repeating: "a", count: 151), "Zero\u{200B}width", "One\nTwo\nThree\nFour", " untidy"
    ])
    func invalidBioIsNotSent(bio: String) {
        let settings = ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [],
                                       profileBio: bio, hasUnsyncedBio: true)
        let upload = ProfileSyncController.upload(
            from: settings, photo: .unchanged, account: .init(displayName: "Sam", bio: "", genreIDs: [])
        )
        #expect(upload.bio == nil)
    }

    @Test("A saved bio and genres are written once, and the account's copy of them settles the edit")
    func bioAndGenresAreWritten() async throws {
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam", providerIDs: [], updatedAt: Date())))

        var settings = try #require(store.storedSettings(for: scope))
        settings.profileBio = "Crime and cooking"
        settings.favoriteGenreIDs = [80, 18]
        store.save(settings: settings, scope: scope)
        #expect(await ProfileTestSupport.waitUntil { service.writes.count == 1 })
        let upload = try #require(service.writes.first?.upload)
        #expect(upload == ProfileUpload(displayName: nil, providerIDs: [], photo: .unchanged,
                                        bio: "Crime and cooking", genreIDs: [80, 18]))

        service.send(serverSnapshot(RemoteProfile(displayName: "Sam", providerIDs: [], updatedAt: Date(),
                                                  bio: "Crime and cooking", genreIDs: [80, 18])))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(service.writes.count == 1)
        let synced = try #require(store.storedSettings(for: scope))
        #expect(!synced.hasUnsyncedChanges)
        #expect(synced.profileBio == "Crime and cooking")
        #expect(synced.favoriteGenreIDs == [80, 18])
    }

    @Test("A device that never saw the account's bio keeps it when the copy of its own write arrives while still unsynced")
    func echoWhileUnsyncedKeepsAccountBio() async throws {
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(ProfileDocumentSnapshot(profile: nil, isFromCache: true, hasPendingWrites: false))

        // A name edit before any copy of the account arrives: its bio isn't known yet.
        store.save(settings: ProfileSettings(displayName: "First", avatarStyle: .classic, bio: "", subscribedProviderIDs: []),
                   scope: scope)
        #expect(await ProfileTestSupport.waitUntil { service.writes.count == 1 })
        #expect(service.writes[0].upload.bio == nil)
        // A second edit fails to send, so the device copy stays unsynced.
        service.writeError = OfflineError()
        var second = try #require(store.storedSettings(for: scope))
        second.displayName = "Second"
        store.save(settings: second, scope: scope)
        #expect(await ProfileTestSupport.waitUntil { service.writes.count == 2 })
        try? await Task.sleep(for: .milliseconds(30))
        #expect(store.storedSettings(for: scope)?.hasUnsyncedChanges == true)
        service.writeError = nil

        // The account's copy of the first write, with a bio set on another device.
        service.send(serverSnapshot(RemoteProfile(displayName: "First", providerIDs: [], updatedAt: Date(),
                                                  bio: "X", genreIDs: [35])))
        #expect(await ProfileTestSupport.waitUntil { service.writes.count == 3 })
        let retry = try #require(service.writes.last?.upload)
        #expect(retry.displayName == "Second")
        #expect(retry.bio == nil, "Never a removal of a bio this device didn't edit")
        #expect(retry.genreIDs == nil)
        let local = try #require(store.storedSettings(for: scope))
        #expect(local.profileBio == "X")
        #expect(local.favoriteGenreIDs == [35])
    }

    @Test("A pending edit from before bios synced takes the account's bio and genres instead of clearing them")
    func pendingEditFromOlderVersionKeepsAccountBio() async throws {
        let baseline = Date(timeIntervalSince1970: 1_800_000_000)
        let store = ProfileTestSupport.makeStore()
        // Saved by a version without bio sync: an offline edit, no bio fields at all.
        store.applySynced(ProfileSettings(displayName: "Offline", avatarStyle: .classic, bio: "Old local bio",
                                          subscribedProviderIDs: [8], accountUID: uid, hasUnsyncedChanges: true,
                                          serverUpdatedAt: baseline, syncBaseline: baseline, hasEditedProfile: true),
                          scope: scope)
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam", providerIDs: [], updatedAt: baseline,
                                                  bio: "X", genreIDs: [35])))

        #expect(await ProfileTestSupport.waitUntil { service.writes.count == 1 })
        let upload = try #require(service.writes.first?.upload)
        #expect(upload.displayName == "Offline")
        #expect(upload.bio == nil)
        #expect(upload.genreIDs == nil)
        #expect(store.storedSettings(for: scope)?.profileBio == "X")
        #expect(store.storedSettings(for: scope)?.favoriteGenreIDs == [35])
    }

    @Test("Clearing the bio on this device removes it from the account, even before the account's copy arrives")
    func deliberateClearIsSent() async throws {
        let store = ProfileTestSupport.makeStore()
        store.applySynced(ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [],
                                          accountUID: uid, profileBio: "X", favoriteGenreIDs: [35]), scope: scope)
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))

        var settings = try #require(store.storedSettings(for: scope))
        settings.profileBio = ""
        settings.favoriteGenreIDs = []
        store.save(settings: settings, scope: scope)
        #expect(await ProfileTestSupport.waitUntil { service.writes.count == 1 })
        let upload = try #require(service.writes.first?.upload)
        #expect(upload.bio == "")
        #expect(upload.genreIDs == [])
    }

    @Test("A save that leaves the bio and genres alone doesn't mark them edited")
    func otherEditsDontMarkBio() throws {
        let store = ProfileTestSupport.makeStore()
        store.applySynced(ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [],
                                          accountUID: uid, profileBio: "X", favoriteGenreIDs: [35]), scope: scope)
        store.toggleProvider(8, for: scope)
        let saved = try #require(store.storedSettings(for: scope))
        #expect(!saved.hasUnsyncedBio)
        #expect(!saved.hasUnsyncedGenres)
        var edited = saved
        edited.profileBio = "Y"
        store.save(settings: edited, scope: scope)
        store.toggleProvider(15, for: scope)
        let after = try #require(store.storedSettings(for: scope))
        #expect(after.hasUnsyncedBio, "Stays marked until the account confirms it")
        #expect(!after.hasUnsyncedGenres)
    }

    @Test("An older upload doesn't make a newer copy from another device look like this device's own write")
    func settledUploadIsNotMistakenForEcho() async throws {
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam", providerIDs: [], updatedAt: t0)))

        // A confirmed write that only touched the services, and the account's copy of it.
        store.toggleProvider(8, for: scope)
        #expect(await ProfileTestSupport.waitUntil { service.writes.count == 1 })
        #expect(service.writes[0].upload == ProfileUpload(displayName: nil, providerIDs: [8], photo: .unchanged))
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam", providerIDs: [8], updatedAt: t0 + 10)))
        #expect(store.storedSettings(for: scope)?.hasUnsyncedChanges == false)

        // An offline bio edit, based on that copy.
        service.writeError = OfflineError()
        var settings = try #require(store.storedSettings(for: scope))
        settings.profileBio = "Mine"
        store.save(settings: settings, scope: scope)
        #expect(await ProfileTestSupport.waitUntil { service.writes.count == 2 })
        try? await Task.sleep(for: .milliseconds(30))
        #expect(store.storedSettings(for: scope)?.hasUnsyncedBio == true)
        service.writeError = nil

        // Another device sets a bio after that. The copy still matches the first upload.
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam", providerIDs: [8], updatedAt: t0 + 20, bio: "Z")))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(service.writes.count == 2, "The older offline edit isn't pushed over the newer bio")
        let local = try #require(store.storedSettings(for: scope))
        #expect(local.profileBio == "Z")
        #expect(!local.hasUnsyncedBio)
        #expect(!local.hasUnsyncedChanges)
    }

    @Test("A cached copy of this device's write, then the server's, both count as its own")
    func cachedThenServerEchoStillMatch() async throws {
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam", providerIDs: [], updatedAt: t0)))

        var settings = try #require(store.storedSettings(for: scope))
        settings.profileBio = "First"
        store.save(settings: settings, scope: scope)
        #expect(await ProfileTestSupport.waitUntil { service.writes.count == 1 })
        // A failing second edit keeps the copy unsynced, so the echo path is the one taken.
        service.writeError = OfflineError()
        settings = try #require(store.storedSettings(for: scope))
        settings.favoriteGenreIDs = [35]
        store.save(settings: settings, scope: scope)
        #expect(await ProfileTestSupport.waitUntil { service.writes.count == 2 })
        try? await Task.sleep(for: .milliseconds(30))
        service.writeError = nil

        let echo = RemoteProfile(displayName: "Sam", providerIDs: [], updatedAt: t0 + 10, bio: "First")
        service.send(ProfileDocumentSnapshot(profile: echo, isFromCache: true, hasPendingWrites: false))
        #expect(store.storedSettings(for: scope)?.favoriteGenreIDs == [35], "The cached echo keeps the pending genres")
        service.send(serverSnapshot(echo))
        #expect(await ProfileTestSupport.waitUntil { service.writes.count == 3 })
        #expect(service.writes.last?.upload.genreIDs == [35])
        #expect(store.storedSettings(for: scope)?.profileBio == "First")
    }

    @Test("A confirmed write clears the bio and genre marks")
    func confirmedWriteClearsMarks() async throws {
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam", providerIDs: [], updatedAt: Date())))

        var settings = try #require(store.storedSettings(for: scope))
        settings.profileBio = "Mine"
        settings.favoriteGenreIDs = [18]
        store.save(settings: settings, scope: scope)
        #expect(store.storedSettings(for: scope)?.hasUnsyncedBio == true)
        #expect(store.storedSettings(for: scope)?.hasUnsyncedGenres == true)
        #expect(await ProfileTestSupport.waitUntil { store.storedSettings(for: scope)?.hasUnsyncedChanges == false })
        let confirmed = try #require(store.storedSettings(for: scope))
        #expect(!confirmed.hasUnsyncedBio)
        #expect(!confirmed.hasUnsyncedGenres)
    }

    @Test("An edit made while a write is running keeps its marks until its own write is confirmed")
    func editDuringWriteKeepsMarks() async throws {
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam", providerIDs: [], updatedAt: Date())))
        service.holdsWrites = true

        var settings = try #require(store.storedSettings(for: scope))
        settings.profileBio = "First"
        store.save(settings: settings, scope: scope)
        #expect(await ProfileTestSupport.waitUntil { service.hasHeldWrite })
        settings = try #require(store.storedSettings(for: scope))
        settings.profileBio = "Second"
        settings.favoriteGenreIDs = [80]
        store.save(settings: settings, scope: scope)

        // The first write finishes; the copy was edited since, so nothing is cleared.
        service.releaseWrites()
        #expect(await ProfileTestSupport.waitUntil { service.writes.count == 2 && service.hasHeldWrite })
        let pending = try #require(store.storedSettings(for: scope))
        #expect(pending.hasUnsyncedChanges)
        #expect(pending.hasUnsyncedBio)
        #expect(pending.hasUnsyncedGenres)
        #expect(service.writes[1].upload.bio == "Second")
        #expect(service.writes[1].upload.genreIDs == [80])

        service.holdsWrites = false
        service.releaseWrites()
        #expect(await ProfileTestSupport.waitUntil { store.storedSettings(for: scope)?.hasUnsyncedChanges == false })
        let confirmed = try #require(store.storedSettings(for: scope))
        #expect(!confirmed.hasUnsyncedBio)
        #expect(!confirmed.hasUnsyncedGenres)
    }

    @Test("A newer account copy that replaces the device's edits clears the bio and genre marks")
    func remoteReplaceClearsMarks() throws {
        let baseline = Date(timeIntervalSince1970: 1_800_000_000)
        let store = ProfileTestSupport.makeStore()
        store.applySynced(ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [],
                                          accountUID: uid, hasUnsyncedChanges: true, serverUpdatedAt: baseline,
                                          syncBaseline: baseline, profileBio: "Mine", favoriteGenreIDs: [18],
                                          hasUnsyncedBio: true, hasUnsyncedGenres: true), scope: scope)
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam", providerIDs: [], updatedAt: baseline + 60,
                                                  bio: "Theirs", genreIDs: [37])))

        let local = try #require(store.storedSettings(for: scope))
        #expect(local.profileBio == "Theirs")
        #expect(local.favoriteGenreIDs == [37])
        #expect(!local.hasUnsyncedChanges)
        #expect(!local.hasUnsyncedBio)
        #expect(!local.hasUnsyncedGenres)
        #expect(service.writes.isEmpty)
    }

    @Test("The account's bio and genres replace the device's, keeping only curated genres")
    func remoteBioAndGenresAreApplied() {
        let store = ProfileTestSupport.makeStore()
        store.applySynced(ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [],
                                          accountUID: uid, profileBio: "Old", favoriteGenreIDs: [35]), scope: scope)
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam", providerIDs: [], bio: "From another phone",
                                                  genreIDs: [99, 12345, 37])))
        #expect(store.storedSettings(for: scope)?.profileBio == "From another phone")
        #expect(store.storedSettings(for: scope)?.favoriteGenreIDs == [99, 37])

        service.send(serverSnapshot(RemoteProfile(displayName: "Sam", providerIDs: [])))
        #expect(store.storedSettings(for: scope)?.profileBio == "")
        #expect(store.storedSettings(for: scope)?.favoriteGenreIDs == [])
    }

    @Test("Only a copy with the written bio and genres counts as this device's own write")
    func echoComparesBioAndGenres() {
        let upload = ProfileUpload(displayName: nil, providerIDs: [8], photo: .unchanged, bio: "Mine", genreIDs: [35, 18])
        let same = RemoteProfile(displayName: "Sam", providerIDs: [8], bio: "Mine", genreIDs: [35, 18])
        #expect(ProfileSyncController.profile(same, shows: upload))
        var otherBio = same
        otherBio.bio = "Another device"
        #expect(!ProfileSyncController.profile(otherBio, shows: upload))
        var otherOrder = same
        otherOrder.genreIDs = [18, 35]
        #expect(!ProfileSyncController.profile(otherOrder, shows: upload))
        let cleared = ProfileUpload(displayName: nil, providerIDs: [8], photo: .unchanged, bio: "", genreIDs: [])
        #expect(ProfileSyncController.profile(RemoteProfile(displayName: "Sam", providerIDs: [8]), shows: cleared))
        #expect(!ProfileSyncController.profile(same, shows: cleared))
    }

#if canImport(FirebaseFirestore)
    @Test("A bio is written as a string; an empty one is removed, never stored as \"\"")
    func bioPayloads() {
        let set = ProfileUpload(displayName: nil, providerIDs: [], photo: .unchanged, bio: "Hi", genreIDs: [35, 18])
        let update = FirestoreProfileSyncService.userFields(set, isNewDocument: false)
        #expect(update["bio"] as? String == "Hi")
        #expect(update["genreIDs"] as? [Int] == [35, 18])

        let cleared = ProfileUpload(displayName: nil, providerIDs: [], photo: .unchanged, bio: "", genreIDs: [])
        let clearedUpdate = FirestoreProfileSyncService.userFields(cleared, isNewDocument: false)
        #expect(clearedUpdate.keys.contains("bio"))
        #expect(!(clearedUpdate["bio"] is String))
        #expect(clearedUpdate["genreIDs"] as? [Int] == [])
        let clearedCreate = FirestoreProfileSyncService.userFields(cleared, isNewDocument: true)
        #expect(!clearedCreate.keys.contains("bio"))
        #expect(!clearedCreate.keys.contains("genreIDs"))

        let untouched = ProfileUpload(displayName: nil, providerIDs: [], photo: .unchanged)
        let untouchedUpdate = FirestoreProfileSyncService.userFields(untouched, isNewDocument: false)
        #expect(!untouchedUpdate.keys.contains("bio"))
        #expect(!untouchedUpdate.keys.contains("genreIDs"))
    }

    @Test("Received genres keep whole curated numbers only, once each, at most five")
    func remoteGenreDecoding() {
        let profile = FirestoreProfileSyncService.remoteProfile(from: [
            "bio": "Hi",
            "genreIDs": [35, "18", 35, 99999, NSNumber(value: 18.0), NSNumber(value: 80.5), true, 10759, 16, 80, 99]
        ])
        #expect(profile.bio == "Hi")
        #expect(profile.genreIDs == [35, 18, 10759, 16, 80])
        #expect(profile.hasProfileFields)

        let wrongTypes = FirestoreProfileSyncService.remoteProfile(from: ["bio": 12, "genreIDs": "35"])
        #expect(wrongTypes.bio == nil)
        #expect(wrongTypes.genreIDs == nil)
    }

    @Test("The first write is a full create; later writes keep createdAt")
    func firestorePayloads() {
        let upload = ProfileUpload(displayName: "Sam", providerIDs: [8], photo: .replace(Data([1])))
        let create = FirestoreProfileSyncService.userFields(upload, isNewDocument: true)
        let update = FirestoreProfileSyncService.userFields(upload, isNewDocument: false)
        #expect(Set(create.keys) == ["schemaVersion", "createdAt", "updatedAt", "displayName", "providerIDs", "photoUpdatedAt"])
        #expect(create["schemaVersion"] as? Int == 1)
        // A profile write never carries a username; a merge leaves the account's as it is.
        #expect(Set(update.keys) == ["updatedAt", "displayName", "providerIDs", "photoUpdatedAt"])
        #expect(!(create["updatedAt"] is Date))
        let photo = FirestoreProfileSyncService.photoFields(Data([1, 2]))
        #expect(Set(photo.keys) == ["schemaVersion", "jpeg", "updatedAt"])
    }

    @Test("An empty display name is left out of a new document and removed from an existing one, never sent as \"\"")
    func emptyDisplayNameIsLeftOut() {
        let upload = ProfileUpload(displayName: "", providerIDs: [8], photo: .unchanged)
        let create = FirestoreProfileSyncService.userFields(upload, isNewDocument: true)
        #expect(!create.keys.contains("displayName"))
        #expect(!create.keys.contains("username"))
        let update = FirestoreProfileSyncService.userFields(upload, isNewDocument: false)
        // A field delete, never an empty string.
        #expect(update.keys.contains("displayName"))
        #expect(!(update["displayName"] is String))
        #expect(!update.keys.contains("username"))
    }

    @Test("A name left out of the upload is left out of the write")
    func unchangedNameIsLeftOut() {
        let upload = ProfileUpload(displayName: nil, providerIDs: [8], photo: .unchanged)
        #expect(!FirestoreProfileSyncService.userFields(upload, isNewDocument: false).keys.contains("displayName"))
        #expect(!FirestoreProfileSyncService.userFields(upload, isNewDocument: true).keys.contains("displayName"))
    }

    @Test("A claim writes the username with the fields a new user document needs")
    func claimFields() {
        let create = FirestoreUsernameService.userFields(name: "sam_99", isNewDocument: true)
        #expect(Set(create.keys) == ["username", "updatedAt", "schemaVersion", "createdAt"])
        #expect(create["username"] as? String == "sam_99")
        let update = FirestoreUsernameService.userFields(name: "sam_99", isNewDocument: false)
        #expect(Set(update.keys) == ["username", "updatedAt"])
        let claim = FirestoreUsernameService.claimFields(uid: "uid-sam")
        #expect(Set(claim.keys) == ["uid", "createdAt"])
        #expect(claim["uid"] as? String == "uid-sam")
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

private struct OfflineError: Error {}

@MainActor
private final class FakeDeletionWatch: AccountDeletionWatching {
    var isPaused = false

    func accountDocumentIsMissing(uid _: String) {}
    func accountDocumentIsPresent(uid _: String) {}
    func isSyncPaused(for _: String) -> Bool { isPaused }
}

@MainActor
final class FakeProfileSyncService: ProfileSyncServicing {
    struct Write { let upload: ProfileUpload; let userID: String; let documentExists: Bool }
    struct Upload { let upload: ProfileUpload; let userID: String }

    var observedUserIDs: [String] = []
    var cancellations = 0
    var writes: [Write] = []
    var uploads: [Upload] = []
    var photo: Data?
    var photoFetches = 0
    var writeError: Error?
    var uploadError: Error?
    /// When set, first-sign-in uploads wait until `releaseUploads()`.
    var holdsUploads = false
    private var heldUploads: [CheckedContinuation<Void, Never>] = []
    /// When set, writes are recorded and then wait until `releaseWrites()`.
    var holdsWrites = false
    private var heldWrites: [CheckedContinuation<Void, Never>] = []
    private var onChange: (@MainActor (Result<ProfileDocumentSnapshot, Error>) -> Void)?

    func send(_ snapshot: ProfileDocumentSnapshot) {
        onChange?(.success(snapshot))
    }

    func fail(_ error: Error) {
        onChange?(.failure(error))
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
        if holdsWrites {
            await withCheckedContinuation { heldWrites.append($0) }
        }
        if let writeError { throw writeError }
    }

    func uploadIfAbsent(_ upload: ProfileUpload, for userID: String) async throws -> Bool {
        uploads.append(Upload(upload: upload, userID: userID))
        if holdsUploads {
            await withCheckedContinuation { heldUploads.append($0) }
        }
        if let uploadError { throw uploadError }
        return true
    }

    var hasHeldUpload: Bool { !heldUploads.isEmpty }
    var hasHeldWrite: Bool { !heldWrites.isEmpty }

    func releaseWrites() {
        let held = heldWrites
        heldWrites = []
        held.forEach { $0.resume() }
    }

    func releaseUploads() {
        let held = heldUploads
        heldUploads = []
        held.forEach { $0.resume() }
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

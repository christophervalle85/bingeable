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

    @Test("An account copy without a username keeps the one set on this device")
    func accountCopyNeverClearsUsername() async {
        let store = ProfileTestSupport.makeStore()
        store.applySynced(ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [],
                                          username: "sam_99", accountUID: uid), scope: scope)
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))

        for username in [nil, "", "Not Valid!"] as [String?] {
            service.send(serverSnapshot(RemoteProfile(displayName: "Remote Sam", username: username, providerIDs: [8])))
            #expect(store.storedSettings(for: scope)?.username == "sam_99")
            #expect(store.storedSettings(for: scope)?.displayName == "Remote Sam")
        }
    }

    @Test("A username arriving for an account without one is taken")
    func accountUsernameFillsAnEmptyOne() {
        let store = ProfileTestSupport.makeStore()
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam", username: "sam_99", providerIDs: [])))
        #expect(store.storedSettings(for: scope)?.username == "sam_99")
    }

    @Test("Synced usernames", arguments: [
        ("sam_99", "uid-sam", false, nil, "sam_99"),
        ("sam_99", "uid-sam", false, "", "sam_99"),
        ("sam_99", "uid-sam", false, "Bad Name", "sam_99"),
        ("sam_99", "uid-sam", false, "sam_99", "sam_99"),
        ("", "uid-sam", false, "sam_99", "sam_99"),
        ("", nil, false, nil, ""),
        // Not stamped yet but an unsent edit on this device: kept.
        ("sam_99", nil, true, nil, "sam_99"),
        // Not stamped and not an edit: cleared to the account's (none).
        ("sam_99", nil, false, nil, ""),
        // Another account's copy is cleared, even with unsent edits.
        ("sam_99", "uid-other", false, nil, ""),
        ("sam_99", "uid-other", true, nil, ""),
        // The account holds the username that was set first; it can't change there.
        ("sam_local", "uid-sam", true, "sam_99", "sam_99")
    ] as [(String, String?, Bool, String?, String)])
    func syncedUsernameRule(local: String, localUID: String?, unsynced: Bool, remote: String?, expected: String) {
        let settings = ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [],
                                       username: local, accountUID: localUID, hasUnsyncedChanges: unsynced)
        #expect(ProfileSyncController.syncedUsername(local: settings, remote: remote, accountUID: uid) == expected)
    }

    @Test("A copy stamped with another account's uid doesn't keep its username")
    func otherAccountsUsernameIsCleared() async {
        let store = ProfileTestSupport.makeStore()
        store.applySynced(ProfileSettings(displayName: "Other", avatarStyle: .classic, bio: "", subscribedProviderIDs: [],
                                          username: "other_name", accountUID: "uid-other"), scope: scope)
        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        service.send(serverSnapshot(RemoteProfile(displayName: "Sam", providerIDs: [])))

        #expect(store.storedSettings(for: scope)?.username == "")
        try? await Task.sleep(for: .milliseconds(50))
        #expect(service.writes.allSatisfy { $0.upload.username == nil })
    }

    @Test("An unsent username for this account is pushed even when a newer account copy arrives")
    func unsyncedUsernameIsPushed() async throws {
        let store = ProfileTestSupport.makeStore()
        let base = Date(timeIntervalSince1970: 1_000)
        store.applySynced(ProfileSettings(displayName: "Sam", avatarStyle: .classic, bio: "", subscribedProviderIDs: [],
                                          accountUID: uid, serverUpdatedAt: base), scope: scope)
        var edit = try #require(store.storedSettings(for: scope))
        edit.username = "sam_99"
        store.save(settings: edit, scope: scope)

        let service = FakeProfileSyncService()
        let controller = ProfileSyncController(service: service, store: store)
        controller.authStateDidChange(.signedIn(uid: uid, email: email))
        // Another device changed the name since; the account still has no username.
        service.send(serverSnapshot(RemoteProfile(displayName: "Samantha", providerIDs: [8],
                                                  updatedAt: base.addingTimeInterval(60))))

        #expect(await ProfileTestSupport.waitUntil { service.writes.contains { $0.upload.username == "sam_99" } })
        let write = try #require(service.writes.last)
        #expect(write.upload.displayName == "Samantha", "The newer account copy is kept for the other fields.")
        #expect(write.upload.providerIDs == [8])
        #expect(await ProfileTestSupport.waitUntil { store.storedSettings(for: scope)?.hasUnsyncedChanges == false })
        #expect(store.storedSettings(for: scope)?.username == "sam_99")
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
        let kim = ProfileScopeKey.signedIn("kim@example.com")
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

#if canImport(FirebaseFirestore)
    @Test("The first write is a full create; later writes keep createdAt")
    func firestorePayloads() {
        let upload = ProfileUpload(displayName: "Sam", username: nil, providerIDs: [8], photo: .replace(Data([1])))
        let create = FirestoreProfileSyncService.userFields(upload, isNewDocument: true)
        let update = FirestoreProfileSyncService.userFields(upload, isNewDocument: false)
        #expect(Set(create.keys) == ["schemaVersion", "createdAt", "updatedAt", "displayName", "providerIDs", "photoUpdatedAt"])
        #expect(create["schemaVersion"] as? Int == 1)
        // No username means "leave it": a username on the account is never removed.
        #expect(Set(update.keys) == ["updatedAt", "displayName", "providerIDs", "photoUpdatedAt"])
        let named = ProfileUpload(displayName: "Sam", username: "sam_99", providerIDs: [], photo: .unchanged)
        #expect(FirestoreProfileSyncService.userFields(named, isNewDocument: false)["username"] as? String == "sam_99")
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

private struct OfflineError: Error {}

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
    var writeError: Error?
    var uploadError: Error?
    /// When set, first-sign-in uploads wait until `releaseUploads()`.
    var holdsUploads = false
    private var heldUploads: [CheckedContinuation<Void, Never>] = []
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

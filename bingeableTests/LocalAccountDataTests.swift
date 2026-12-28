import FirebaseAppCheck
import FirebaseCore
import FirebaseFirestore
import Foundation
import SwiftData
import Testing
@testable import bingeable

/// What a deleted account leaves on the device: nothing of its own, everything of others.
@MainActor
struct LocalAccountDataTests {
    private let a = EndedAccount(uid: "uid-a", reason: .deleted)
    private let scopeA = ProfileScopeKey.signedIn("uid-a")
    private let scopeB = ProfileScopeKey.signedIn("uid-b")

    @Test("Removes everything of the deleted account and nothing of a guest's or another account's")
    func scopedWipe() async throws {
        let device = try DeviceData()
        try device.insert(["uid-a", "uid-b", "guest", ""])
        let photos = try await [
            device.saveProfile(for: scopeA, uid: "uid-a"), device.saveProfile(for: scopeB, uid: "uid-b"),
            device.saveProfile(for: .guest, uid: nil)
        ]
        device.saveReadiness(["uid-a", "uid-b", "guest"])

        device.data.accountDidEnd(a)

        // Rows saved without a scope count as the guest's.
        #expect(try device.scopes() == Array(repeating: "guest", count: 8) + Array(repeating: "uid-b", count: 4))
        #expect(device.profiles.storedSettings(for: scopeA) == nil)
        #expect(device.profiles.storedSettings(for: scopeB)?.accountUID == "uid-b")
        #expect(device.profiles.storedSettings(for: .guest)?.displayName == "Someone")
        #expect(Set(device.profiles.photoStore.fileNames()) == Set(photos.dropFirst()))
        #expect(device.readiness.load(scopeID: "uid-a").entries.isEmpty)
        #expect(!device.readiness.load(scopeID: "uid-b").entries.isEmpty)
        #expect(!device.readiness.load(scopeID: "guest").entries.isEmpty)
        #expect(device.snapshots.count == 0)
        #expect(device.defaults.bool(forKey: FirestoreCacheReset.key))
    }

    @Test("When the card about the email was put away is forgotten with the account only")
    func forgetsConfirmEmailCard() throws {
        let device = try DeviceData()
        let card = ConfirmEmailCardRecord(defaults: device.defaults)
        card.putAway(for: "uid-a")
        card.putAway(for: "uid-b")
        device.data.accountDidEnd(EndedAccount(uid: "uid-a", reason: .sessionEnded))
        #expect(card.isPutAway(for: "uid-a"))
        device.data.accountDidEnd(a)
        #expect(!card.isPutAway(for: "uid-a"))
        #expect(card.isPutAway(for: "uid-b"))
    }

    @Test("Shows still to be added to it stay as a guest's, unless it was deleted from this device", arguments: [true, false])
    func showsNeverSent(wasRequestedHere: Bool) throws {
        let device = try DeviceData()
        try device.insert(["uid-a"])
        try #require(device.rows().first { $0.cloudSyncState == "pendingCreate" }).cloudSyncState = "pendingAdd"
        try device.container.mainContext.save()
        var account = a
        account.wasRequestedHere = wasRequestedHere
        #expect(device.data.accountDidEnd(account))
        #expect(try device.scopes() == (wasRequestedHere ? [] : ["guest"]))
        #expect(device.defaults.stringArray(forKey: "library.accountsDeletedHere") == nil)
    }

    @Test("Removing a deleted account's data again changes nothing")
    func repeatedWipe() async throws {
        let device = try DeviceData()
        try device.insert(["uid-a", "uid-b", "guest"])
        _ = try await device.saveProfile(for: scopeA, uid: "uid-a")
        let kept = try await device.saveProfile(for: scopeB, uid: "uid-b")
        #expect(device.data.accountDidEnd(a))
        let scopes = try device.scopes()
        #expect(device.data.accountDidEnd(a))
        #expect(try device.scopes() == scopes)
        #expect(device.profiles.photoStore.fileNames() == [kept])
    }

    @Test("A new account with the same address keeps its profile and photo")
    func sameAddressNewAccount() async throws {
        let device = try DeviceData()
        try device.insert(["uid-a", "uid-new"])
        let scopeNew = ProfileScopeKey.signedIn("uid-new")
        _ = try await device.saveProfile(for: scopeA, uid: "uid-a")
        let photo = try await device.saveProfile(for: scopeNew, uid: "uid-new")

        device.data.accountDidEnd(a)

        #expect(device.profiles.storedSettings(for: scopeA) == nil)
        #expect(device.profiles.storedSettings(for: scopeNew)?.accountUID == "uid-new")
        #expect(device.profiles.photoStore.fileNames() == [photo])
        #expect(try Set(device.scopes()) == ["uid-new"])
    }

    @Test("A profile saved before copies carried an account id goes with the account")
    func unstampedProfile() async throws {
        let device = try DeviceData()
        _ = try await device.saveProfile(for: scopeA, uid: nil)
        device.data.accountDidEnd(a)
        #expect(device.profiles.storedSettings(for: scopeA) == nil)
        #expect(device.profiles.photoStore.fileNames().isEmpty)
    }

    @Test("Guest and empty ids never remove rows", arguments: ["guest", "", "  ", "signed_out"])
    func refusesSharedScopes(uid: String) throws {
        let device = try DeviceData()
        try device.insert(["guest", "", "uid-b"])
        device.library.removeAllRows(ofAccount: uid, wasDeletedHere: true)
        device.library.removeConfirmedRows(ofAccount: uid)
        #expect(try device.scopes().count == 12)
    }

    @Test("A session that ended for another reason loses only the rows the account already has")
    func sessionEnded() async throws {
        let device = try DeviceData()
        try device.insert(["uid-a", "uid-b"])
        _ = try await device.saveProfile(for: scopeA, uid: "uid-a")
        device.data.accountDidEnd(EndedAccount(uid: "uid-a", reason: .sessionEnded))

        let rows = try device.rows().filter { $0.scopeID == "uid-a" }
        #expect(Set(rows.map(\.cloudSyncState)) == [nil, "pendingCreate", "pendingRemoval"])
        #expect(try device.rows().filter { $0.scopeID == "uid-b" }.count == 4)
        #expect(device.profiles.storedSettings(for: scopeA) != nil)
        #expect(!device.defaults.bool(forKey: FirestoreCacheReset.key))
    }

    @Test("While paused a library sends nothing, and sends the edits when the pause ends")
    func pausedUploads() async throws {
        let device = try DeviceData()
        let sync = MockLibrarySyncService()
        device.library.setUploadsPaused(scopeID: "uid-a")
        device.library.setActiveScope("uid-a")
        device.library.configure(syncService: sync)
        #expect(await ProfileTestSupport.waitUntil { sync.snapshot().fetchCalls == ["uid-a"] })
        device.library.upsert(show: Self.show(7), shelf: .waiting)
        try await Task.sleep(for: .milliseconds(50))
        #expect(sync.snapshot().upsertCalls.isEmpty)
        #expect(device.library.items.map(\.showID) == [7])

        device.library.setUploadsPaused(scopeID: nil)
        #expect(await ProfileTestSupport.waitUntil { sync.snapshot().upsertCalls.map(\.showID) == [7] })
    }

    // MARK: - Firestore's disk cache

    @Test("The request is kept until a clear works, and nothing runs without one")
    func cacheResetRequest() {
        let defaults = ProfileTestSupport.isolatedDefaults()
        var clears = 0
        FirestoreCacheReset.performIfRequested(in: defaults) { clears += 1; return true }
        #expect(clears == 0)

        FirestoreCacheReset.request(in: defaults)
        FirestoreCacheReset.performIfRequested(in: defaults) { clears += 1; return false }
        #expect(defaults.bool(forKey: FirestoreCacheReset.key))
        FirestoreCacheReset.performIfRequested(in: defaults) { clears += 1; return true }
        #expect(clears == 2)
        #expect(!defaults.bool(forKey: FirestoreCacheReset.key))
    }

    @Test("Clearing before first use empties the real cache and leaves Firestore working", .timeLimit(.minutes(1)))
    func clearsRealCache() async throws {
        // Without a provider this app asks for no App Check token, so the test stays off the network.
        AppCheck.setAppCheckProviderFactory(nil)
        defer { AppCheck.setAppCheckProviderFactory(AppCheckDebugProviderFactory()) }
        let options = FirebaseOptions(googleAppID: "1:1234567890:ios:0123456789abcdef", gcmSenderID: "1234567890")
        options.projectID = "demo-cache-test"
        // Firebase checks only the prefix and the length.
        options.apiKey = "AIza" + String(repeating: "0", count: 35)
        let name = "cachetest\(UUID().uuidString.prefix(8))"
        FirebaseApp.configure(name: name, options: options)
        let app = try #require(FirebaseApp.app(name: name))

        func open() -> Firestore {
            let db = Firestore.firestore(app: app)
            let settings = db.settings
            settings.host = "127.0.0.1:9"
            settings.isSSLEnabled = false
            db.settings = settings
            return db
        }
        func cachedName(_ db: Firestore) async throws -> String? {
            try await db.disableNetwork()
            return try? await db.document("users/a").getDocument(source: .cache).data()?["name"] as? String
        }

        let first = open()
        try await first.disableNetwork()
        // Offline the write is only queued, so there is nothing to wait for.
        first.document("users/a").setData(["name": "A"], completion: nil)
        #expect(try await cachedName(first) == "A")
        try await first.terminate()

        let kept = open()
        #expect(try await cachedName(kept) == "A", "The cache survives a relaunch.")
        try await kept.terminate()

        let cleared = open()
        #expect(FirebaseBootstrap.clearCache(of: cleared))
        #expect(cleared.settings.dispatchQueue === DispatchQueue.main)
        #expect(try await cachedName(cleared) == nil)
        try await cleared.terminate()
        _ = await app.delete()
    }

    static func show(_ id: Int) -> Show {
        Show(id: id, name: "Show \(id)", posterPath: nil, overview: "", genres: [], status: nil,
             lastAirDate: nil, nextEpisodeAirDate: nil, airedEpisodeCount: nil)
    }
}

/// Every local store, on storage of its own.
@MainActor
private final class DeviceData {
    let defaults = ProfileTestSupport.isolatedDefaults()
    let container: ModelContainer
    let library: LibraryStore
    let profiles = ProfileTestSupport.makeStore()
    let readiness = LibraryReadinessStore(directory: FileManager.default.temporaryDirectory
        .appending(path: "LocalAccountDataTests-\(UUID().uuidString)", directoryHint: .isDirectory))
    let snapshots = ShowDetailSnapshotStore()
    let data: LocalAccountData

    init() throws {
        container = try ModelContainer(
            for: TrackedShowEntity.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        library = LibraryStore(context: container.mainContext)
        snapshots.store(ShowDetailSnapshot(
            show: LocalAccountDataTests.show(1), episodesBySeason: [:], lastRefreshAt: nil, watchAvailability: nil
        ))
        data = LocalAccountData(
            libraryStorage: LibraryStorage(open: container, defaults: defaults), libraryStore: library, profileSettingsStore: profiles, readinessStore: readiness,
            showDetailSnapshots: snapshots, defaults: defaults
        )
    }

    /// Four rows for each scope: older with no sync state, confirmed, and two unsent.
    func insert(_ scopes: [String]) throws {
        for (index, scope) in scopes.enumerated() {
            for (offset, state) in [nil, "confirmed", "pendingCreate", "pendingRemoval"].enumerated() {
                let id = index * 10 + offset + 1
                let row = TrackedShowEntity(showID: id, shelf: .waiting, name: "Show", posterPath: nil, overview: "")
                row.scopeID = scope
                row.scopedShowID = TrackedShowEntity.makeScopedShowID(scopeID: scope, showID: id)
                row.cloudSyncState = state
                container.mainContext.insert(row)
            }
        }
        try container.mainContext.save()
    }

    func rows() throws -> [TrackedShowEntity] {
        try container.mainContext.fetch(FetchDescriptor<TrackedShowEntity>())
    }

    func scopes() throws -> [String] { try rows().map(\.scopeID).sorted() }

    /// Unsent edits and a photo. Returns the photo's file name.
    func saveProfile(for scope: ProfileScopeKey, uid: String?) async throws -> String {
        let photo = try await profiles.photoStore.storePickedPhoto(ProfileTestSupport.image(width: 40, height: 40), for: scope)
        profiles.applySynced(ProfileSettings(
            displayName: "Someone", avatarStyle: .classic, bio: "", subscribedProviderIDs: [8], photoFileName: photo,
            accountUID: uid, hasUnsyncedChanges: true, hasUnsyncedPhoto: true
        ), scope: scope)
        return photo
    }

    func saveReadiness(_ scopes: [String]) {
        for scope in scopes {
            let entry = LibraryReadinessEntry(
                show: LocalAccountDataTests.show(1), lastCheckedAt: Date(), savedState: .notYet, savedRelease: ""
            )
            readiness.save(LibraryReadinessSnapshot(
                version: LibraryReadinessSnapshot.currentVersion, scopeKey: scope, entries: [1: entry]
            ), scopeID: scope)
        }
        readiness.flushForTesting()
    }
}

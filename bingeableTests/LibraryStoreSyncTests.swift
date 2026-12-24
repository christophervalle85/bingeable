import Combine
import Foundation
import SwiftData
import Testing
@testable import bingeable

struct LibraryStoreSyncTests {
    @Test("Signed-in mutations write through to remote sync")
    @MainActor
    func signedInMutationsWriteThrough() async throws {
        let harness = try makeStoreHarness()
        let store = harness.store
        let sync = MockLibrarySyncService()
        let userID = "uid-write-through"

        store.configure(syncService: sync)
        store.setActiveScope(userID)

        let show = makeShow(id: 101, name: "Write Through")
        store.upsert(show: show, shelf: .waiting)
        #expect(await waitUntil { sync.snapshot().upsertCalls.contains { $0.shelf == .waiting } })
        store.move(showID: show.id, to: .watching)
        #expect(await waitUntil { sync.snapshot().upsertCalls.contains { $0.shelf == .watching } })
        store.remove(showID: show.id)

        let synced = await waitUntil {
            let snapshot = sync.snapshot()
            let upsertCount = snapshot.upsertCalls.filter {
                $0.userID == userID && $0.showID == show.id
            }.count
            let removed = snapshot.removeCalls.contains {
                $0.userID == userID && $0.showID == show.id
            }
            return upsertCount >= 2 && removed
        }

        #expect(synced)
        #expect(sync.snapshot().fetchCalls.contains(userID))
    }

    @Test("Guest scope never issues remote sync calls")
    @MainActor
    func guestScopeStaysLocalOnly() async throws {
        let harness = try makeStoreHarness()
        let store = harness.store
        let sync = MockLibrarySyncService()
        let show = makeShow(id: 102, name: "Guest Only")

        store.configure(syncService: sync)
        store.setActiveScope(LibraryStore.guestScopeID)
        store.upsert(show: show, shelf: .waiting)
        store.move(showID: show.id, to: .finished)
        store.remove(showID: show.id)

        try await Task.sleep(nanoseconds: 150_000_000)

        let snapshot = sync.snapshot()
        #expect(snapshot.fetchCalls.isEmpty)
        #expect(snapshot.upsertCalls.isEmpty)
        #expect(snapshot.removeCalls.isEmpty)
    }

    @Test("Scope sync pulls remote record when remote is newer")
    @MainActor
    func scopeSyncPrefersRemoteWhenNewer() async throws {
        let harness = try makeStoreHarness()
        let store = harness.store
        let sync = MockLibrarySyncService()
        let userID = "uid-remote-newer"
        let show = makeShow(id: 103, name: "Local Old")

        store.setActiveScope(userID)
        store.upsert(show: show, shelf: .waiting)

        guard let local = store.allTrackedShows().first(where: { $0.id == show.id }) else {
            Issue.record("Expected local tracked show for setup.")
            return
        }

        let remote = TrackedShow(
            id: show.id,
            shelf: .finished,
            addedAt: local.addedAt,
            updatedAt: local.updatedAt.addingTimeInterval(120),
            name: "Remote New",
            posterPath: "/remote.jpg",
            overview: "Remote overview"
        )
        sync.seedRemote([remote], for: userID)

        store.configure(syncService: sync)

        let applied = await waitUntil {
            guard let merged = store.allTrackedShows().first(where: { $0.id == show.id }) else {
                return false
            }
            return merged.shelf == .finished && merged.name == "Remote New"
        }

        #expect(applied)
    }

    @Test("Scope sync pushes local record when local is newer")
    @MainActor
    func scopeSyncPushesLocalWhenNewer() async throws {
        let harness = try makeStoreHarness()
        let store = harness.store
        let sync = MockLibrarySyncService()
        let userID = "uid-local-newer"
        let show = makeShow(id: 104, name: "Local New")

        store.setActiveScope(userID)
        store.upsert(show: show, shelf: .watching)

        guard let local = store.allTrackedShows().first(where: { $0.id == show.id }) else {
            Issue.record("Expected local tracked show for setup.")
            return
        }

        let remote = TrackedShow(
            id: show.id,
            shelf: .waiting,
            addedAt: local.addedAt,
            updatedAt: local.updatedAt.addingTimeInterval(-120),
            name: "Remote Old",
            posterPath: nil,
            overview: "Older data"
        )
        sync.seedRemote([remote], for: userID)

        store.configure(syncService: sync)

        let pushed = await waitUntil {
            sync.snapshot().upsertCalls.contains {
                $0.userID == userID && $0.showID == show.id && $0.shelf == .watching
            }
        }

        #expect(pushed)
        #expect(store.shelf(for: show.id) == .watching)
    }

    @Test("Deleting on one device removes the confirmed copy on another")
    @MainActor
    func remoteDeletionStaysDeleted() async throws {
        let first = try makeStoreHarness()
        let second = try makeStoreHarness()
        let sync = MockLibrarySyncService()
        let user = "shared-account"
        let show = makeShow(id: 1, name: "Saved on two devices")

        first.store.configure(syncService: sync)
        first.store.setActiveScope(user)
        first.store.upsert(show: show, shelf: .waiting)
        #expect(await waitUntil { sync.snapshot().upsertCalls.count == 1 })
        second.store.configure(syncService: sync)
        second.store.setActiveScope(user)
        #expect(await waitUntil { second.store.shelf(for: show.id) == .waiting })

        first.store.remove(showID: show.id)
        #expect(await waitUntil { sync.snapshot().removeCalls.count == 1 })
        second.store.configure(syncService: sync)
        #expect(await waitUntil { second.store.shelf(for: show.id) == nil })
        #expect(sync.snapshot().upsertCalls.count == 1)

        // An explicit new save after deletion is still permitted.
        second.store.upsert(show: show, shelf: .finished)
        #expect(await waitUntil { sync.remoteByUser[user]?[show.id]?.shelf == .finished })
    }

    @Test("Offline removals remain hidden and replay when the store reopens")
    @MainActor
    func pendingRemovalSurvivesRestart() async throws {
        let first = try makeStoreHarness()
        let sync = MockLibrarySyncService()
        let user = "offline-account"
        let show = makeShow(id: 2, name: "Offline removal")
        first.store.configure(syncService: sync)
        first.store.setActiveScope(user)
        first.store.upsert(show: show, shelf: .waiting)
        #expect(await waitUntil { sync.snapshot().upsertCalls.count == 1 })

        sync.offline = true
        first.store.remove(showID: show.id)
        #expect(await waitUntil { sync.failedCalls > 0 })
        #expect(first.store.shelf(for: show.id) == nil)
        let reopened = LibraryStore(context: ModelContext(first.container))
        reopened.configure(syncService: sync)
        reopened.setActiveScope(user)
        #expect(await waitUntil { sync.failedCalls > 1 })
        #expect(reopened.shelf(for: show.id) == nil)
        #expect(sync.remoteByUser[user]?[show.id] != nil)

        sync.offline = false
        reopened.configure(syncService: sync)
        #expect(await waitUntil { sync.remoteByUser[user]?[show.id] == nil })
        #expect(reopened.shelf(for: show.id) == nil)
    }

    @Test("Stale edits cannot recreate a deleted show or overwrite a newer remote edit")
    func mutationConflictResolution() {
        let date = Date.now
        let original = TrackedShow(id: 7, shelf: .waiting, addedAt: date, updatedAt: date,
                                   name: "A show", posterPath: nil, overview: "")
        var newer = original
        newer.shelf = .watching
        newer.updatedAt = date.addingTimeInterval(4)
        #expect(LibraryMutation.save(original, createIfMissing: false).result(against: nil) == nil)
        #expect(LibraryMutation.save(original, createIfMissing: true).result(against: nil) == original)
        #expect(LibraryMutation.save(original, createIfMissing: false).result(against: newer) == newer)
        #expect(LibraryMutation.remove(id: 7, date: date).result(against: newer) == newer)
    }

    @Test("An offline save updates the shelf and keeps the original cloud save date")
    func concurrentSavesKeepOriginalDate() throws {
        let firstSave = Date(timeIntervalSince1970: 1_700_000_000)
        let remote = TrackedShow(id: 7, shelf: .waiting, addedAt: firstSave, updatedAt: firstSave,
                                 name: "A show", posterPath: nil, overview: "")
        var local = remote
        local.shelf = .watching
        local.addedAt = firstSave.addingTimeInterval(60)
        local.updatedAt = local.addedAt

        let result = try #require(LibraryMutation.save(local, createIfMissing: true).result(against: remote))
        #expect(result.addedAt == firstSave)
        #expect(result.updatedAt == local.updatedAt)
        #expect(result.shelf == .watching)
    }

#if canImport(FirebaseFirestore)
    @Test("Library writes carry schema version 1 and only send the save date on creation")
    func versionedWriteFields() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let show = TrackedShow(id: 7, shelf: .waiting, addedAt: date, updatedAt: date,
                               name: "A show", posterPath: nil, overview: "")

        let create = FirestoreLibrarySyncService.payload(from: show, isNewDocument: true)
        let edit = FirestoreLibrarySyncService.payload(from: show, isNewDocument: false)
        #expect(create["schemaVersion"] as? Int == 1)
        #expect(edit["schemaVersion"] as? Int == 1)
        #expect(create["addedAt"] as? Date == date)
        #expect(edit["addedAt"] == nil)
        #expect(create["posterPath"] is NSNull)
    }
#endif

    @Test("One visible listener handles shelf changes without additional fetches")
    @MainActor
    func visibleLibraryUsesOneSubscription() async throws {
        let harness = try makeStoreHarness()
        let store = harness.store
        let window = UUID()
        let sync = MockLibrarySyncService()
        store.configure(syncService: sync)
        store.setLiveLibraryVisible(true, for: window)
        #expect(sync.observations.isEmpty)
        store.setActiveScope("alice")
        store.setLiveLibraryVisible(true, for: window)
        try #require(await waitUntil { sync.observations.count == 1 })
        #expect(sync.observations.map(\.user) == ["alice"])

        let row = liveRow()
        sync.send([row])
        #expect(await waitUntil { store.shelf(for: row.id) == .waiting })
        sync.send([], cached: true)
        sync.send([], pending: true)
        sync.observations[0].receive(.failure(LibrarySyncServiceError.unavailable))
        let duplicate = liveRow(name: "Malformed duplicate")
        sync.send([duplicate, duplicate])
        #expect(store.trackedShow(for: row.id)?.name == row.name)
        #expect(store.shelf(for: row.id) == .waiting)

        var moved = row
        moved.shelf = .watching
        moved.updatedAt = row.updatedAt.addingTimeInterval(5)
        sync.send([moved])
        #expect(await waitUntil { store.shelf(for: row.id) == .watching })
        sync.send([])
        #expect(await waitUntil { store.shelf(for: row.id) == nil })
        #expect(sync.snapshot().fetchCalls.isEmpty)
        #expect(sync.snapshot().upsertCalls.isEmpty)
        #expect(sync.observations.count == 1)

        let secondWindow = UUID()
        store.setLiveLibraryVisible(true, for: secondWindow)
        store.setLiveLibraryVisible(false, for: window)
        #expect(sync.cancellations.isEmpty)
        store.setLiveLibraryVisible(false, for: secondWindow)
        store.setLiveLibraryVisible(false, for: window)
        #expect(sync.cancellations == [0])
        store.setLiveLibraryVisible(true, for: window)
        try #require(await waitUntil { sync.observations.count == 2 })
        store.setActiveScope(LibraryStore.guestScopeID)
        #expect(sync.cancellations == [0, 1])
        #expect(sync.observations.count == 2)
    }

    @Test("Late snapshots cannot cross accounts or restore an expired subscription")
    @MainActor
    func lateSnapshotsCannotRepopulateLibrary() async throws {
        let harness = try makeStoreHarness()
        let store = harness.store
        let window = UUID()
        let sync = MockLibrarySyncService()
        store.configure(syncService: sync)
        store.setLiveLibraryVisible(true, for: window)
        store.setActiveScope("alice")
        try #require(await waitUntil { sync.observations.count == 1 })
        let alice = liveRow(name: "Alice’s save")
        sync.send([alice])
        #expect(await waitUntil { store.trackedShow(for: alice.id)?.name == alice.name })
        store.setActiveScope("bob")
        try #require(await waitUntil { sync.observations.count == 2 })
        let bob = liveRow(name: "Bob’s save")
        sync.send([bob])
        #expect(await waitUntil { store.trackedShow(for: bob.id)?.name == bob.name })
        sync.send([], registration: 0)
        #expect(store.trackedShow(for: bob.id)?.name == bob.name)
        store.setActiveScope("alice")
        try #require(await waitUntil { sync.observations.count == 3 })
        sync.send([alice])
        #expect(await waitUntil { store.trackedShow(for: alice.id)?.name == alice.name })
        sync.send([], registration: 0)
        sync.send([bob], registration: 1)
        #expect(store.trackedShow(for: alice.id)?.name == alice.name)
        store.setActiveScope(LibraryStore.guestScopeID)
        sync.send([alice], registration: 2)
        #expect(store.allTrackedShows().isEmpty)
        #expect(sync.cancellations == [0, 1, 2])
    }

    @Test("An earlier sign-in fetch cannot erase data from the active listener")
    @MainActor
    func delayedBootstrapCannotReplaceNewerSnapshot() async throws {
        let harness = try makeStoreHarness()
        let store = harness.store
        let window = UUID()
        let sync = MockLibrarySyncService()
        var unblock: CheckedContinuation<Void, Never>?
        sync.beforeFetchReturns = { await withCheckedContinuation { unblock = $0 } }
        store.configure(syncService: sync)
        store.setActiveScope("alice")
        try #require(await waitUntil { unblock != nil })
        store.setLiveLibraryVisible(true, for: window)
        try #require(await waitUntil { sync.observations.count == 1 })
        let row = liveRow()
        sync.send([row])
        unblock?.resume()
        #expect(await waitUntil { store.shelf(for: row.id) == .waiting })
        // Let the resumed fetch finish before checking the final shelf.
        store.upsert(show: makeShow(id: 902, name: "Another save"), shelf: .watching)
        #expect(await waitUntil { sync.snapshot().upsertCalls.contains { $0.showID == 902 } })
        #expect(store.shelf(for: row.id) == .waiting)
        #expect(sync.snapshot().fetchCalls == ["alice"])
    }

    @Test("Leaving Library before its first snapshot still restores bookmarks in other tabs")
    @MainActor
    func leavingLibraryDuringInitialRestore() async throws {
        let harness = try makeStoreHarness()
        let store = harness.store
        let sync = MockLibrarySyncService()
        let window = UUID()
        let row = liveRow()
        sync.seedRemote([row], for: "alice")
        var unblock: CheckedContinuation<Void, Never>?
        sync.beforeFetchReturns = { await withCheckedContinuation { unblock = $0 } }
        store.configure(syncService: sync)
        store.setActiveScope("alice")
        try #require(await waitUntil { unblock != nil })
        sync.beforeFetchReturns = nil
        store.setLiveLibraryVisible(true, for: window)
        try #require(sync.observations.count == 1)
        sync.send([], cached: true)
        store.setLiveLibraryVisible(false, for: window)
        unblock?.resume()
        try #require(await waitUntil { store.shelf(for: row.id) == .waiting })

        let fetches = sync.snapshot().fetchCalls
        #expect((1...2).contains(fetches.count))
        store.setLiveLibraryVisible(true, for: window)
        sync.send([row])
        store.setLiveLibraryVisible(false, for: window)
        await Task.yield()
        #expect(sync.snapshot().fetchCalls == fetches)
    }

    @Test("A newer remote move survives a delayed local write acknowledgement")
    @MainActor
    func laterRemoteMoveSurvivesWriteAcknowledgement() async throws {
        let harness = try makeStoreHarness()
        let store = harness.store
        let window = UUID()
        let sync = MockLibrarySyncService()
        store.configure(syncService: sync)
        store.setLiveLibraryVisible(true, for: window)
        store.setActiveScope("alice")
        try #require(await waitUntil { sync.observations.count == 1 })
        sync.send([])
        var unblock: CheckedContinuation<Void, Never>?
        sync.beforeWriteReturns = { await withCheckedContinuation { unblock = $0 } }
        let show = makeShow(id: 903, name: "Concurrent save")
        store.upsert(show: show, shelf: .waiting)
        try #require(await waitUntil { unblock != nil })
        var newer = try #require(store.trackedShow(for: show.id))
        newer.shelf = .finished
        newer.updatedAt = newer.updatedAt.addingTimeInterval(20)
        sync.send([newer])
        sync.beforeWriteReturns = nil
        unblock?.resume()
        #expect(await waitUntil { store.shelf(for: show.id) == .finished })
    }

    @Test("Reconnecting the live shelf replays offline changes without uploading remote changes")
    @MainActor
    func liveReconnectReplaysOfflineEdit() async throws {
        let harness = try makeStoreHarness()
        let store = harness.store
        let sync = MockLibrarySyncService()
        let user = "alice"
        let row = liveRow()
        sync.seedRemote([row], for: user)
        store.configure(syncService: sync)
        store.setLiveLibraryVisible(true, for: UUID())
        store.setActiveScope(user)
        try #require(await waitUntil { sync.observations.count == 1 })
        sync.send([row])
        try #require(await waitUntil { store.shelf(for: row.id) == .waiting })

        sync.offline = true
        store.move(showID: row.id, to: .watching)
        try #require(await waitUntil { sync.failedCalls > 0 })
        sync.send([], cached: true)
        #expect(store.shelf(for: row.id) == .watching)
        sync.offline = false
        sync.send([row])
        #expect(await waitUntil { sync.remoteByUser[user]?[row.id]?.shelf == .watching })
        #expect(store.shelf(for: row.id) == .watching)
        #expect(sync.snapshot().fetchCalls.isEmpty)
    }

    @Test("A remote re-save arriving during removal stays in the Library", arguments: [false, true])
    @MainActor
    func deletionAckRespectsObservedRecreation(recreated: Bool) async throws {
        let harness = try makeStoreHarness()
        let store = harness.store
        let sync = MockLibrarySyncService()
        let row = liveRow()
        sync.seedRemote([row], for: "alice")
        store.configure(syncService: sync)
        store.setLiveLibraryVisible(true, for: UUID())
        store.setActiveScope("alice")
        sync.send([row])
        var unblock: CheckedContinuation<Void, Never>?
        sync.beforeWriteReturns = { await withCheckedContinuation { unblock = $0 } }
        store.remove(showID: row.id)
        try #require(await waitUntil { unblock != nil })
        if recreated { sync.send([]) }
        // A phone may reconnect and explicitly re-save with an older local clock.
        sync.send([row])
        sync.beforeWriteReturns = nil
        unblock?.resume()
        store.upsert(show: makeShow(id: 904, name: "Following save"), shelf: .waiting)
        try #require(await waitUntil { sync.snapshot().upsertCalls.contains { $0.showID == 904 } })
        #expect(store.trackedShow(for: row.id) == (recreated ? row : nil))
    }

    @Test("A server timestamp echo keeps the same Library move available for Undo")
    @MainActor
    func serverEchoPreservesUndoVersion() async throws {
        let harness = try makeStoreHarness()
        let store = harness.store
        let sync = MockLibrarySyncService()
        let row = liveRow()
        store.configure(syncService: sync)
        store.setLiveLibraryVisible(true, for: UUID())
        store.setActiveScope("alice")
        sync.seedRemote([row], for: "alice")
        sync.send([row])
        store.move(showID: row.id, to: .watching)
        let move = try #require(store.trackedShow(for: row.id))
        try #require(await waitUntil { store.items.first?.cloudSyncState == "confirmed" })

        var echo = move
        let instant = move.updatedAt.timeIntervalSince1970
        let seconds = floor(instant)
        let microseconds = floor((instant - seconds) * 1_000_000)
        echo.updatedAt = Date(timeIntervalSince1970: seconds + microseconds / 1_000_000)
        sync.send([echo])
        #expect(store.trackedShow(for: row.id) == move)

        echo.shelf = .finished
        echo.updatedAt = echo.updatedAt.addingTimeInterval(1)
        sync.send([echo])
        #expect(store.trackedShow(for: row.id) == echo)
    }

    @Test("A renewed sign-in reattaches the listener, keeps unsent changes and receives later ones")
    @MainActor
    func reconnectKeepsPendingChanges() async throws {
        let harness = try makeStoreHarness()
        let store = harness.store
        let sync = MockLibrarySyncService()
        let uid = "uid-reconnect"
        store.setLiveLibraryVisible(true, for: UUID())
        store.setActiveScope(uid)
        store.configure(syncService: sync)
        let row = liveRow()
        sync.seedRemote([row], for: uid)
        sync.send([row])

        sync.offline = true
        store.move(showID: row.id, to: .finished)
        store.upsert(show: makeShow(id: 902, name: "Unsent"), shelf: .watching)
        #expect(await waitUntil { sync.failedCalls >= 2 })

        var counts: [Int] = []
        var scopes: [String] = []
        let itemsWatch = store.$items.sink { counts.append($0.count) }
        let scopeWatch = store.$activeScopeID.sink { scopes.append($0) }
        defer { itemsWatch.cancel(); scopeWatch.cancel() }
        let registrations = sync.observations.count

        // Another account's renewal is ignored.
        store.reconnect(scopeID: "uid-someone-else")
        #expect(sync.observations.count == registrations)

        sync.offline = false
        store.reconnect(scopeID: uid)
        #expect(sync.observations.count == registrations + 1)
        #expect(sync.observations.last?.user == uid)
        #expect(sync.cancellations.last == registrations - 1)
        #expect(await waitUntil { sync.remoteByUser[uid]?[902] != nil && sync.remoteByUser[uid]?[901]?.shelf == .finished })
        #expect(await waitUntil { store.trackedShow(for: 901)?.shelf == .finished && store.trackedShow(for: 902) != nil })

        var remote = Array((sync.remoteByUser[uid] ?? [:]).values)
        remote.append(TrackedShow(id: 903, shelf: .waiting, addedAt: row.addedAt, updatedAt: row.updatedAt,
                                  name: "Added elsewhere", posterPath: nil, overview: ""))
        sync.send(remote)
        #expect(await waitUntil { store.trackedShow(for: 903) != nil })
        #expect(counts.allSatisfy { $0 >= 2 })
        #expect(Set(scopes) == [uid])
    }

    @Test("A finished password reset reattaches both the library and the profile")
    @MainActor
    func resetReconnectsLibraryAndProfile() async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(
            defaults: ProfileTestSupport.isolatedDefaults(), authAdapter: auth, isProtectedDataAvailable: { true }
        )
        try await session.signIn(email: "viewer@example.com", password: "old password")
        #expect(await waitUntil { session.authState.libraryScopeIdentifier == "uid_viewer@example.com" })
        let uid = session.authState.libraryScopeIdentifier

        let harness = try makeStoreHarness()
        let library = MockLibrarySyncService()
        harness.store.setLiveLibraryVisible(true, for: UUID())
        harness.store.setActiveScope(uid)
        harness.store.configure(syncService: library)
        let profile = FakeProfileSyncService()
        let controller = ProfileSyncController(service: profile, store: ProfileTestSupport.makeStore())
        controller.authStateDidChange(session.authState)
        #expect(library.observations.map(\.user) == [uid])
        #expect(profile.observedUserIDs == [uid])

        let subscription = bingeableApp.reconnectAfterReset(
            session: session, libraryStore: harness.store, profileSyncController: controller
        )
        defer { subscription.cancel() }
        let result = try await session.finishPasswordReset(
            PasswordResetSubmission(
                email: "viewer@example.com", challengeID: "ch-1", ticket: "t-1", newPassword: "new password"
            ),
            using: FakePasswordResetService()
        )
        #expect(result == .signedIn)
        #expect(library.observations.map(\.user) == [uid, uid])
        #expect(profile.observedUserIDs == [uid, uid])
    }

    @Test("Launch connects a finished password reset to the library and the profile")
    @MainActor
    func launchReconnectsAfterReset() async throws {
        let session = SessionManager(
            defaults: ProfileTestSupport.isolatedDefaults(), authAdapter: FakeAuthAdapter(),
            isProtectedDataAvailable: { true }
        )
        try await session.signIn(email: "viewer@example.com", password: "old password")
        #expect(await waitUntil { session.authState.libraryScopeIdentifier == "uid_viewer@example.com" })
        let uid = session.authState.libraryScopeIdentifier
        let library = MockLibrarySyncService()
        let profile = FakeProfileSyncService()
        let container = try ModelContainer(
            for: TrackedShowEntity.self, RecentSearchEntity.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )

        let app = bingeableApp(
            libraryStorage: LibraryStorage(open: container),
            appContainer: AppContainer(
                sessionManager: session, librarySyncService: library, profileSyncService: profile
            ),
            profileSettingsStore: ProfileTestSupport.makeStore()
        )
        // With no Library on screen, the library reads once instead of listening.
        #expect(await waitUntil { library.snapshot().fetchCalls == [uid] })
        #expect(profile.observedUserIDs == [uid])

        _ = try await session.finishPasswordReset(
            PasswordResetSubmission(
                email: "viewer@example.com", challengeID: "ch-1", ticket: "t-1", newPassword: "new password"
            ),
            using: FakePasswordResetService()
        )
        #expect(await waitUntil { library.snapshot().fetchCalls == [uid, uid] })
        #expect(profile.observedUserIDs == [uid, uid])
        withExtendedLifetime(app) {}
    }

    @Test("A session found to have ended leaves unsent changes as an ordinary sign-out does", arguments: [true, false])
    @MainActor
    func unsentChangesAfterTheSessionEnds(foundByCheck: Bool) async throws {
        let auth = FakeAuthAdapter()
        let session = SessionManager(
            defaults: ProfileTestSupport.isolatedDefaults(), authAdapter: auth, isProtectedDataAvailable: { true }
        )
        try await session.signIn(email: "viewer@example.com", password: "old password")
        #expect(await waitUntil { session.authState.libraryScopeIdentifier == "uid_viewer@example.com" })
        let uid = session.authState.libraryScopeIdentifier
        let container = try ModelContainer(
            for: TrackedShowEntity.self, RecentSearchEntity.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let library = MockLibrarySyncService()
        library.offline = true
        let profile = FakeProfileSyncService()
        profile.writeError = URLError(.notConnectedToInternet)
        let profileStore = ProfileTestSupport.makeStore()
        let scope = ProfileScopeKey(accountUID: uid, email: "viewer@example.com")

        // One show and one profile edit that never reach the account.
        let editor = LibraryStore(context: container.mainContext)
        editor.setActiveScope(uid)
        editor.upsert(show: makeShow(id: 904, name: "Unsent"), shelf: .waiting)
        let rows = { try container.mainContext.fetch(FetchDescriptor<TrackedShowEntity>()) }
        let unsentState = try #require(rows().first).cloudSyncState
        let app = bingeableApp(
            libraryStorage: LibraryStorage(open: container),
            appContainer: AppContainer(
                sessionManager: session, librarySyncService: library, profileSyncService: profile
            ),
            profileSettingsStore: profileStore
        )
        profileStore.toggleProvider(8, for: scope)
        #expect(profileStore.storedSettings(for: scope)?.hasUnsyncedChanges == true)

        if foundByCheck {
            auth.emailAuthError = URLError(.notConnectedToInternet)
            _ = try await session.finishPasswordReset(
                PasswordResetSubmission(
                    email: "viewer@example.com", challengeID: "ch-1", ticket: "t-1", newPassword: "new password"
                ),
                using: FakePasswordResetService()
            )
            auth.idTokenErrors = [URLError(.notConnectedToInternet), NSError(domain: "FIRAuthErrorDomain", code: 17021)]
            await session.abandonPasswordReset()
            #expect(session.authState.libraryScopeIdentifier == uid)
            await session.recheckSessionIfNeeded()
        } else {
            try await session.signOut()
        }
        #expect(await waitUntil { session.authState == .signedOut })

        #expect(profile.cancellations == 1)
        let kept = profileStore.storedSettings(for: scope)
        #expect(kept?.hasUnsyncedChanges == true)
        #expect(kept?.subscribedProviderIDs == [8])
        let row = try #require(rows().first)
        #expect(try rows().count == 1)
        #expect(row.scopeID == uid)
        #expect(row.showID == 904)
        #expect(row.cloudSyncState == unsentState)
        #expect(library.snapshot().upsertCalls.isEmpty)
        withExtendedLifetime(app) {}
    }

    @Test("A renewed sign-in for a guest does nothing")
    @MainActor
    func reconnectIgnoresGuests() async throws {
        let harness = try makeStoreHarness()
        let sync = MockLibrarySyncService()
        harness.store.setLiveLibraryVisible(true, for: UUID())
        harness.store.configure(syncService: sync)
        harness.store.reconnect(scopeID: "uid-reconnect")
        #expect(sync.observations.isEmpty)
        #expect(sync.snapshot().fetchCalls.isEmpty)
    }

    private func liveRow(name: String = "Live save") -> TrackedShow {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        return TrackedShow(id: 901, shelf: .waiting, addedAt: date, updatedAt: date,
                           name: name, posterPath: nil, overview: "")
    }

    @MainActor
    private func makeStoreHarness() throws -> StoreHarness {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: TrackedShowEntity.self, configurations: configuration)
        let store = LibraryStore(context: container.mainContext)
        return StoreHarness(container: container, store: store)
    }

    private func makeShow(id: Int, name: String) -> Show {
        Show(
            id: id,
            name: name,
            posterPath: nil,
            overview: "Overview for \(name)",
            genres: [],
            status: nil,
            lastAirDate: nil,
            nextEpisodeAirDate: nil,
            airedEpisodeCount: nil
        )
    }

    private func waitUntil(
        timeoutNanoseconds: UInt64 = 1_200_000_000,
        pollNanoseconds: UInt64 = 20_000_000,
        condition: @escaping () async -> Bool
    ) async -> Bool {
        let start = DispatchTime.now().uptimeNanoseconds
        let deadline = start + timeoutNanoseconds

        while DispatchTime.now().uptimeNanoseconds < deadline {
            if await condition() {
                return true
            }
            try? await Task.sleep(nanoseconds: pollNanoseconds)
        }

        return await condition()
    }
}

private struct StoreHarness {
    let container: ModelContainer
    let store: LibraryStore
}

@MainActor
final class MockLibrarySyncService: LibrarySyncServicing {
    struct UpsertCall: Equatable {
        let userID: String
        let showID: Int
        let shelf: LibraryShelf
    }

    struct RemoveCall: Equatable {
        let userID: String
        let showID: Int
    }

    struct Snapshot {
        let fetchCalls: [String]
        let upsertCalls: [UpsertCall]
        let removeCalls: [RemoveCall]
    }

    struct Observation {
        let user: String
        let receive: @MainActor (Result<LibrarySnapshot, Error>) -> Void
    }

    private(set) var observations: [Observation] = []
    private(set) var cancellations: [Int] = []
    var beforeFetchReturns: (() async -> Void)?
    var beforeWriteReturns: (() async -> Void)?

    func observeLibrary(
        for userID: String, onChange: @escaping @MainActor (Result<LibrarySnapshot, Error>) -> Void
    ) throws -> LibraryObservation {
        let index = observations.count
        observations.append(Observation(user: userID, receive: onChange))
        return LibraryObservation { [weak self] in self?.cancellations.append(index) }
    }

    func send(_ rows: [TrackedShow], registration: Int? = nil, cached: Bool = false, pending: Bool = false) {
        observations[registration ?? (observations.count - 1)].receive(.success(
            LibrarySnapshot(shows: rows, isFromCache: cached, hasPendingWrites: pending)
        ))
    }

    var offline = false
    private(set) var failedCalls = 0
    private(set) var remoteByUser: [String: [Int: TrackedShow]] = [:]
    private var fetchCalls: [String] = []
    private var upsertCalls: [UpsertCall] = []
    private var removeCalls: [RemoveCall] = []

    func seedRemote(_ shows: [TrackedShow], for userID: String) {
        remoteByUser[userID] = Dictionary(uniqueKeysWithValues: shows.map { ($0.id, $0) })
    }

    func snapshot() -> Snapshot {
        return Snapshot(
            fetchCalls: fetchCalls,
            upsertCalls: upsertCalls,
            removeCalls: removeCalls
        )
    }

    func fetchLibrary(for userID: String) async throws -> [TrackedShow] {
        fetchCalls.append(userID)
        try checkOnline()
        let result = Array((remoteByUser[userID] ?? [:]).values).sorted { $0.updatedAt > $1.updatedAt }
        await beforeFetchReturns?()
        return result
    }

    func apply(_ mutation: LibraryMutation, for userID: String) async throws -> TrackedShow? {
        try checkOnline()
        switch mutation {
        case let .save(show, _), let .add(show):
            upsertCalls.append(UpsertCall(userID: userID, showID: show.id, shelf: show.shelf))
        case let .remove(id, _):
            removeCalls.append(RemoveCall(userID: userID, showID: id))
        }
        let updated = mutation.result(against: remoteByUser[userID]?[mutation.showID])
        remoteByUser[userID, default: [:]][mutation.showID] = updated
        await beforeWriteReturns?()
        return updated
    }

    private func checkOnline() throws {
        if offline {
            failedCalls += 1
            throw LibrarySyncServiceError.unavailable
        }
    }
}

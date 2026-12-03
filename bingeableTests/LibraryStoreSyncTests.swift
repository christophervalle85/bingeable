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
private final class MockLibrarySyncService: LibrarySyncServicing {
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
        return Array((remoteByUser[userID] ?? [:]).values).sorted { $0.updatedAt > $1.updatedAt }
    }

    func apply(_ mutation: LibraryMutation, for userID: String) async throws -> TrackedShow? {
        try checkOnline()
        switch mutation {
        case let .save(show, _):
            upsertCalls.append(UpsertCall(userID: userID, showID: show.id, shelf: show.shelf))
        case let .remove(id, _):
            removeCalls.append(RemoveCall(userID: userID, showID: id))
        }
        let updated = mutation.result(against: remoteByUser[userID]?[mutation.showID])
        remoteByUser[userID, default: [:]][mutation.showID] = updated
        return updated
    }

    private func checkOnline() throws {
        if offline {
            failedCalls += 1
            throw LibrarySyncServiceError.unavailable
        }
    }
}

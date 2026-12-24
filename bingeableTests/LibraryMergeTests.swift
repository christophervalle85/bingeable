import Foundation
import SwiftData
import Testing
@testable import bingeable

/// Joining the shows saved while the library wouldn't open with the library, and reading an
/// account's shows into a library that starts without them.
@MainActor
struct LibraryMergeTests {
    // MARK: - Joining

    @Test("The newer change to a show wins, and the earlier date it was added stays")
    func newerWins() throws {
        let library = try Self.context()
        let newer = try Self.context()
        Self.insert(1, .waiting, day: 1, into: library)
        Self.insert(2, .watching, day: 9, into: library)
        Self.insert(1, .finished, day: 5, into: newer)
        Self.insert(2, .waiting, day: 5, into: newer)
        Self.insert(3, .waiting, day: 5, into: newer)

        #expect(try LibraryMerge.add(newer, to: library) == [1, 2, 3])

        #expect(try Self.shelves(in: library) == ["guest#1": .finished, "guest#2": .watching, "guest#3": .waiting])
        let first = try #require(Self.rows(in: library).first { $0.showID == 1 })
        #expect(first.addedAt == Self.day(1))
        #expect(first.updatedAt == Self.day(5))
    }

    @Test("Joining twice changes nothing more")
    func repeatable() throws {
        let library = try Self.context()
        let newer = try Self.context()
        Self.insert(1, .waiting, day: 1, into: library)
        Self.insert(1, .finished, day: 5, into: newer)
        Self.insert(3, .waiting, day: 5, scope: "uid-a", state: "pendingCreate", into: newer)
        _ = try LibraryMerge.add(newer, to: library)
        let once = try Self.shelves(in: library)
        _ = try LibraryMerge.add(newer, to: library)
        #expect(try Self.shelves(in: library) == once)
        #expect(try Self.rows(in: library).count == 2)
    }

    @Test("Shows stay with the guest or account they belong to")
    func ownersStay() throws {
        let library = try Self.context()
        let newer = try Self.context()
        // Saved by a build that didn't store the key yet.
        let old = Self.insert(1, .watching, day: 1, scope: "", into: library)
        old.scopedShowID = nil
        for scope in ["guest", "uid-a", "uid-b"] {
            Self.insert(1, .waiting, day: 5, scope: scope, state: scope == "guest" ? nil : "confirmed", into: newer)
        }
        #expect(try LibraryMerge.add(newer, to: library) == [1])
        #expect(try Self.rows(in: library).count == 3)
        #expect(Set(try Self.rows(in: library).map { LibraryStore.normalizeScopeID($0.scopeID) }) == ["guest", "uid-a", "uid-b"])
    }

    @Test("Unsent account changes in the library are kept, and shows removed since go")
    func accountRows() throws {
        let library = try Self.context()
        let newer = try Self.context()
        Self.insert(1, .waiting, day: 1, scope: "uid-a", state: "confirmed", into: library)
        Self.insert(2, .watching, day: 8, scope: "uid-a", state: "pendingEdit", into: library)
        Self.insert(3, .waiting, day: 2, scope: "uid-a", state: "pendingCreate", into: library)
        Self.insert(4, .waiting, day: 1, scope: "uid-b", state: "confirmed", into: library)
        // The account was read: it still has 2, and 1 is no longer in it.
        Self.insert(2, .waiting, day: 3, scope: "uid-a", state: "confirmed", into: newer)

        _ = try LibraryMerge.add(newer, to: library)

        #expect(try Self.states(in: library) == [
            "uid-a#2": "pendingEdit", "uid-a#3": "pendingCreate", "uid-b#4": "confirmed"
        ])
        #expect(try Self.shelves(in: library)["uid-a#2"] == .watching)
    }

    @Test("A removal that was never sent doesn't remove a show the account has shown since")
    func oldRemoval() throws {
        let library = try Self.context()
        let newer = try Self.context()
        Self.insert(1, .waiting, day: 8, scope: "uid-a", state: "pendingRemoval", into: library)
        Self.insert(2, .waiting, day: 8, scope: "uid-a", state: "pendingRemoval", into: library)
        Self.insert(1, .watching, day: 3, scope: "uid-a", state: "confirmed", into: newer)
        _ = try LibraryMerge.add(newer, to: library)
        #expect(try Self.states(in: library) == ["uid-a#1": "confirmed", "uid-a#2": "pendingRemoval"])
        #expect(try Self.shelves(in: library)["uid-a#1"] == .watching)
    }

    @Test("A show saved again before the account loaded keeps the shelf it was on", arguments: [true, false])
    func savedAgain(accountWasRead: Bool) throws {
        let library = try Self.context()
        let newer = try Self.context()
        Self.insert(1, .finished, day: 1, scope: "uid-a", state: "confirmed", into: library)
        Self.insert(1, .waiting, day: 5, scope: "uid-a", state: "pendingCreate", into: newer)
        if accountWasRead { Self.insert(2, .waiting, day: 5, scope: "uid-a", state: "confirmed", into: newer) }
        _ = try LibraryMerge.add(newer, to: library)
        // Once the account was read without it, saving it again was meant.
        #expect(try Self.shelves(in: library)["uid-a#1"] == (accountWasRead ? .waiting : .finished))
        #expect(try Self.states(in: library)["uid-a#1"] == "pendingCreate")
    }

    @Test("A show saved again isn't lost if the account no longer has it", arguments: ["confirmed", "pendingEdit"])
    func savedAgainAfterRemovalElsewhere(state: String) async throws {
        let library = try Self.context()
        let newer = try Self.context()
        Self.insert(1, .finished, day: 1, scope: "uid-a", state: state, into: library)
        Self.insert(1, .waiting, day: 5, scope: "uid-a", state: "pendingCreate", into: newer)
        _ = try LibraryMerge.add(newer, to: library)

        let sync = MockLibrarySyncService()
        let store = LibraryStore(context: library)
        store.setActiveScope("uid-a")
        store.configure(syncService: sync)
        #expect(await ProfileTestSupport.waitUntil { sync.remoteByUser["uid-a", default: [:]][1] != nil })
        #expect(store.shelf(for: 1) == .finished)
    }

    @Test("A newer choice wins over an earlier save that was never sent", arguments: ["pendingCreate", "pendingAdd", "pendingAddRemoval"])
    func unsentSave(state: String) throws {
        let library = try Self.context()
        let newer = try Self.context()
        Self.insert(1, .waiting, day: 1, scope: "uid-a", state: state, into: library)
        Self.insert(1, .watching, day: 5, scope: "uid-a", state: "pendingCreate", into: newer)
        _ = try LibraryMerge.add(newer, to: library)
        #expect(try Self.shelves(in: library)["uid-a#1"] == .watching)
        // A guest's show that the account never had is still one.
        #expect(try Self.states(in: library)["uid-a#1"] == (state == "pendingCreate" ? "pendingCreate" : "pendingAdd"))
    }

    @Test("Recent searches join, newest first, up to the usual number")
    func recentSearches() throws {
        let library = try Self.context()
        let newer = try Self.context()
        for id in 1...6 { library.insert(Self.search(id, day: id)) }
        for id in 5...10 { newer.insert(Self.search(id, day: id + 10)) }
        _ = try LibraryMerge.add(newer, to: library)
        #expect(RecentSearchStore(context: library).items.map(\.showID) == [10, 9, 8, 7, 6, 5, 4, 3])
    }

    @Test("Removing accounts never touches a guest's shows")
    func removeAccounts() throws {
        let library = try Self.context()
        for scope in ["guest", "uid-a", "uid-b"] { Self.insert(1, .waiting, day: 1, scope: scope, into: library) }
        try LibraryMerge.removeRows(ofAccounts: ["uid-a", "guest", "", "signed_out"], from: library)
        #expect(Set(try Self.shelves(in: library).keys) == ["guest#1", "uid-b#1"])
    }

    // MARK: - Loading from the account

    @Test("Nothing is sent until the account's shows were read, and its shelf wins over a new save", arguments: [true, false])
    func accountIsReadFirst(isLibraryOpen: Bool) async throws {
        let sync = MockLibrarySyncService()
        sync.seedRemote([Self.tracked(1, .finished, day: 1), Self.tracked(2, .watching, day: 1)], for: "uid-a")
        sync.offline = true
        let store = LibraryStore(context: try Self.context(), readsAccountFirst: true)
        store.setActiveScope("uid-a")
        store.configure(syncService: sync)
        let window = UUID()
        if isLibraryOpen { store.setLiveLibraryVisible(true, for: window) }
        store.upsert(show: Self.show(1), shelf: .waiting)
        store.upsert(show: Self.show(3), shelf: .waiting)
        store.upsert(show: Self.show(4), shelf: .waiting)
        store.remove(showID: 4)
        store.upsert(show: Self.show(2), shelf: .waiting)
        store.remove(showID: 2)
        try await Task.sleep(for: .milliseconds(80))
        #expect(sync.snapshot().upsertCalls.isEmpty && sync.snapshot().removeCalls.isEmpty)
        #expect(store.isMissingAccountShows)

        sync.offline = false
        if isLibraryOpen {
            sync.send([Self.tracked(1, .finished, day: 1), Self.tracked(2, .watching, day: 1)])
        } else {
            #expect(await ProfileTestSupport.waitUntil { store.accountLoad == .unavailable })
            store.retryAccountLoad()
        }
        #expect(await ProfileTestSupport.waitUntil { sync.snapshot().upsertCalls.map(\.showID) == [3] })
        #expect(store.accountLoad == nil)
        #expect(!store.isMissingAccountShows)
        #expect(store.shelf(for: 1) == .finished)
        #expect(store.shelf(for: 2) == .watching, "Taking back a save made before it loaded removes nothing from the account.")
        #expect(store.shelf(for: 3) == .waiting)
        #expect(store.shelf(for: 4) == nil)
        #expect(sync.snapshot().removeCalls.isEmpty)
        #expect(Set(sync.remoteByUser["uid-a", default: [:]].keys) == [1, 2, 3])
    }

    @Test("An account that doesn't answer is given up on, then tried again by itself")
    func accountDoesNotAnswer() async throws {
        let sync = MockLibrarySyncService()
        let sleeper = ManualSleeper()
        let store = LibraryStore(context: try Self.context(), readsAccountFirst: true) { duration in
            try await sleeper.sleep(nanoseconds: UInt64(duration.components.seconds))
        }
        store.setLiveLibraryVisible(true, for: UUID())
        store.setActiveScope("uid-a")
        store.configure(syncService: sync)
        #expect(store.accountLoad == .loading)
        // Firestore answers from its cache while it can't reach the server.
        sync.send([], cached: true)
        #expect(store.accountLoad == .loading)
        await sleeper.waitForRequests(1)
        await sleeper.releaseAll()
        #expect(await ProfileTestSupport.waitUntil { store.accountLoad == .unavailable })
        await sleeper.waitForRequests(2)
        await sleeper.releaseAll()
        #expect(await ProfileTestSupport.waitUntil { store.accountLoad == .loading })
        sync.send([])
        #expect(store.accountLoad == nil)
        #expect(!store.isMissingAccountShows, "Read, and empty.")
    }

    @Test("Everyone else's sync and guests are unchanged")
    func onlyAfterAProblem() async throws {
        let sync = MockLibrarySyncService()
        sync.offline = true
        let store = LibraryStore(context: try Self.context())
        store.setActiveScope("uid-a")
        store.configure(syncService: sync)
        #expect(await ProfileTestSupport.waitUntil { sync.failedCalls > 0 })
        #expect(store.accountLoad == nil)
        let guest = LibraryStore(context: try Self.context(), readsAccountFirst: true)
        guest.configure(syncService: sync)
        #expect(guest.accountLoad == nil)
    }

    // MARK: - Helpers

    private static func context() throws -> ModelContext {
        ModelContext(try ModelContainer(
            for: TrackedShowEntity.self, RecentSearchEntity.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        ))
    }

    private static func day(_ number: Int) -> Date { Date(timeIntervalSince1970: 1_790_000_000 + Double(number) * 86_400) }

    @discardableResult
    private static func insert(
        _ id: Int, _ shelf: LibraryShelf, day: Int, scope: String = "guest", state: String? = nil, into context: ModelContext
    ) -> TrackedShowEntity {
        let row = TrackedShowEntity(
            showID: id, shelf: shelf, name: "Show \(id)", posterPath: nil, overview: "",
            addedAt: Self.day(day), updatedAt: Self.day(day)
        )
        row.scopeID = scope
        row.scopedShowID = TrackedShowEntity.makeScopedShowID(scopeID: scope, showID: id)
        row.cloudSyncState = state
        context.insert(row)
        return row
    }

    private static func rows(in context: ModelContext) throws -> [TrackedShowEntity] {
        try context.fetch(FetchDescriptor<TrackedShowEntity>())
    }

    private static func shelves(in context: ModelContext) throws -> [String: LibraryShelf] {
        try rows(in: context).reduce(into: [:]) { $0["\($1.scopeID)#\($1.showID)"] = $1.shelf }
    }

    private static func states(in context: ModelContext) throws -> [String: String?] {
        try rows(in: context).reduce(into: [:]) { $0["\($1.scopeID)#\($1.showID)"] = $1.cloudSyncState }
    }

    private static func search(_ id: Int, day: Int) -> RecentSearchEntity {
        RecentSearchEntity(showID: id, name: "Show \(id)", posterPath: nil, overview: "", updatedAt: Self.day(day))
    }

    private static func tracked(_ id: Int, _ shelf: LibraryShelf, day: Int) -> TrackedShow {
        TrackedShow(
            id: id, shelf: shelf, addedAt: Self.day(day), updatedAt: Self.day(day), name: "Show \(id)",
            posterPath: nil, overview: ""
        )
    }

    private static func show(_ id: Int) -> Show {
        Show(
            id: id, name: "Show \(id)", posterPath: nil, overview: "", genres: [], status: nil,
            lastAirDate: nil, nextEpisodeAirDate: nil, airedEpisodeCount: nil
        )
    }
}

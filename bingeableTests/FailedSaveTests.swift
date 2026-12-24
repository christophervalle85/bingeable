import CoreData
import Foundation
import SwiftData
import Testing
@testable import bingeable

/// A change to the library that can't be saved on the device: what stays on screen is what was
/// kept, the person is told, and nothing of it turns up later.
@MainActor
struct FailedSaveTests {
    private let uid = "uid-a"

    // MARK: - What the person changes

    @Test("A change that can't be saved didn't happen, now or after a relaunch", arguments: Change.allCases, [true, false])
    func undone(change: Change, isDeviceFull: Bool) throws {
        let device = try Device()
        let store = device.makeStore()
        store.upsert(show: Device.show(1), shelf: .waiting)
        store.upsert(show: Device.show(2), shelf: .finished)
        #expect(store.failedChange == nil)

        device.saveError = isDeviceFull ? CocoaError(.fileWriteOutOfSpace) : CocoaError(.fileWriteUnknown)
        change.make(in: store)
        let failed = try #require(store.failedChange)
        #expect(failed.kind == change.kind)
        #expect(failed.isDeviceFull == isDeviceFull)
        #expect(device.shelves(in: store) == [1: .waiting, 2: .finished])
        #expect(!device.context.hasChanges)

        // Another change that works neither brings it back nor loses anything.
        device.saveError = nil
        store.upsert(show: Device.show(4), shelf: .watching)
        #expect(store.failedChange == nil)
        #expect(device.shelves(in: store) == [1: .waiting, 2: .finished, 4: .watching])
        #expect(try device.savedShelves() == [1: .waiting, 2: .finished, 4: .watching])

        change.make(in: store)
        #expect(store.failedChange == nil)
        let expected = change.result.merging([4: .watching]) { first, _ in first }
        #expect(device.shelves(in: store) == expected)
        #expect(try device.savedShelves() == expected)
    }

    @Test("Each failure is told, and the message goes with the next change, another account or its button")
    func messageEnds() throws {
        let device = try Device()
        let store = device.makeStore()
        device.saveError = CocoaError(.fileWriteUnknown)
        Change.add.make(in: store)
        let first = try #require(store.failedChange)
        Change.add.make(in: store)
        #expect(store.failedChange != nil && store.failedChange != first)
        store.dismissFailedChange()
        #expect(store.failedChange == nil)
        Change.add.make(in: store)
        store.setActiveScope(uid)
        #expect(store.failedChange == nil)
    }

    @Test("A store that refuses every write gives the same answer")
    func refusedByStore() throws {
        let device = try Device()
        device.makeStore().upsert(show: Device.show(1), shelf: .waiting)
        let container = try ModelContainer(
            for: TrackedShowEntity.self, RecentSearchEntity.self,
            configurations: ModelConfiguration(url: device.url, allowsSave: false)
        )
        let store = LibraryStore(context: container.mainContext, writer: LibraryWriter(isDeviceFull: { false }))
        for change in Change.allCases {
            change.make(in: store)
            #expect(store.failedChange?.kind == change.kind)
            #expect(device.shelves(in: store) == [1: .waiting])
        }
    }

    @Test("The message says what didn't happen, and mentions a full device only when that is likely")
    func words() {
        func text(_ kind: LibraryStore.FailedChange.Kind, isDeviceFull: Bool = true) -> String {
            LibraryStore.FailedChange(kind: kind, isDeviceFull: isDeviceFull).message(deviceName: "iPhone")
        }
        #expect(text(.save) == "Couldn\u{2019}t save this show. Your iPhone may be full.")
        #expect(text(.move) == "Couldn\u{2019}t move this show. Your iPhone may be full.")
        #expect(text(.remove, isDeviceFull: false) == "Couldn\u{2019}t remove this show. Try again.")

        let writer = LibraryWriter(isDeviceFull: { false })
        #expect(writer.isForLackOfSpace(NSError(domain: NSSQLiteErrorDomain, code: 13)))
        #expect(writer.isForLackOfSpace(NSError(domain: NSCocoaErrorDomain, code: 256, userInfo: [NSSQLiteErrorDomain: 13])))
        #expect(writer.isForLackOfSpace(NSError(domain: NSPOSIXErrorDomain, code: 28)))
        #expect(!writer.isForLackOfSpace(NSError(domain: NSCocoaErrorDomain, code: 256, userInfo: [NSSQLiteErrorDomain: 11])))
        #expect(LibraryWriter(isDeviceFull: { true }).isForLackOfSpace(CocoaError(.fileReadUnknown)))
    }

    // MARK: - A disk that is really full

    /// Needs the path of a small, empty disk in `SMALL_DISK`. Fills it, then makes space again.
    @Test(
        "On a full disk changes fail without stopping the app, and work again once there is space",
        .enabled(if: ProcessInfo.processInfo.environment["SMALL_DISK"] != nil), arguments: Change.allCases
    )
    func fullDisk(first: Change) throws {
        let disk = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["SMALL_DISK"]))
        let device = try Device(in: disk)
        let store = device.makeStore(writer: LibraryWriter(isDeviceFull: { LibraryFileAccess.hasNoSpace(in: disk) }))
        let recents = RecentSearchStore(context: device.context)
        store.upsert(show: Device.show(1), shelf: .waiting)
        store.upsert(show: Device.show(2), shelf: .finished)
        recents.record(show: Device.show(7))

        let filler = try Filler(in: disk)
        // Once a save has failed, SQLite may no longer be able to read the file either.
        for change in [first] + Change.allCases + [first] {
            change.make(in: store)
            #expect(store.failedChange?.kind == change.kind)
            #expect(store.failedChange?.isDeviceFull == true)
            #expect(device.shelves(in: store) == [1: .waiting, 2: .finished])
            recents.record(show: Device.show(8))
            #expect(recents.items.map(\.showID) == [7])
        }

        filler.remove()
        first.make(in: store)
        #expect(store.failedChange == nil)
        #expect(device.shelves(in: store) == first.result)
        #expect(try device.savedShelves() == first.result)
    }

    // MARK: - Accounts

    @Test("A failed change isn't sent to the account either", arguments: Change.allCases)
    func notSent(change: Change) async throws {
        let device = try Device()
        let sync = MockLibrarySyncService()
        sync.seedRemote([Device.tracked(1, .waiting), Device.tracked(2, .finished)], for: uid)
        let store = device.makeStore(account: uid, sync: sync)
        #expect(await ProfileTestSupport.waitUntil { store.items.count == 2 })

        device.saveError = CocoaError(.fileWriteOutOfSpace)
        change.make(in: store)
        #expect(store.failedChange?.kind == change.kind)
        try await Task.sleep(for: .milliseconds(50))
        #expect(sync.snapshot().upsertCalls.isEmpty && sync.snapshot().removeCalls.isEmpty)

        device.saveError = nil
        store.upsert(show: Device.show(4), shelf: .watching)
        #expect(await ProfileTestSupport.waitUntil { sync.snapshot().upsertCalls.map(\.showID) == [4] })
        #expect(sync.remoteByUser[uid]?.mapValues(\.shelf) == [1: .waiting, 2: .finished, 4: .watching])
        #expect(sync.snapshot().removeCalls.isEmpty)
    }

    @Test("What sync can't save is only logged, isn't sent over and over, and is caught up with later", arguments: [true, false])
    func syncWaits(personMakesAChange: Bool) async throws {
        let device = try Device()
        let sync = MockLibrarySyncService()
        let store = device.makeStore(account: uid, sync: sync)
        store.setLiveLibraryVisible(true, for: UUID())
        sync.send([])
        sync.offline = true
        store.upsert(show: Device.show(1), shelf: .waiting)
        #expect(await ProfileTestSupport.waitUntil { sync.failedCalls > 0 })

        // The account gets the show, but the device can't note that it has.
        sync.offline = false
        device.saveError = CocoaError(.fileWriteOutOfSpace)
        store.setUploadsPaused(scopeID: nil)
        #expect(await ProfileTestSupport.waitUntil { sync.snapshot().upsertCalls.count == 1 })
        // Nothing new in the account says nothing about whether saving works.
        for _ in 0..<3 {
            sync.send([Device.tracked(1, .waiting)])
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(sync.snapshot().upsertCalls.count == 1)
        // Then another device adds one.
        sync.seedRemote([Device.tracked(1, .waiting), Device.tracked(9, .watching)], for: uid)
        for _ in 0..<3 {
            sync.send([Device.tracked(1, .waiting), Device.tracked(9, .watching)])
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(sync.snapshot().upsertCalls.count == 1)
        #expect(store.failedChange == nil)
        #expect(device.shelves(in: store) == [1: .waiting])
        #expect(!device.context.hasChanges)

        device.saveError = nil
        if personMakesAChange {
            store.upsert(show: Device.show(4), shelf: .finished)
        } else {
            store.retryAfterFailedSave()
        }
        sync.send(Array(sync.remoteByUser[uid, default: [:]].values))
        #expect(await ProfileTestSupport.waitUntil {
            store.items.allSatisfy { $0.cloudSyncState == "confirmed" } && store.shelf(for: 9) == .watching
        })
        #expect(sync.remoteByUser[uid]?.keys.sorted() == (personMakesAChange ? [1, 4, 9] : [1, 9]))
    }

    @Test("An account's shows that couldn't be saved here still count as not loaded")
    func firstReadFails() async throws {
        let device = try Device()
        let sync = MockLibrarySyncService()
        device.saveError = CocoaError(.fileWriteOutOfSpace)
        var waits: [Duration] = []
        let store = LibraryStore(context: device.context, readsAccountFirst: true, writer: device.writer) { duration in
            await MainActor.run { waits.append(duration) }
            try await Task.sleep(for: .seconds(60))
        }
        store.setLiveLibraryVisible(true, for: UUID())
        store.setActiveScope(uid)
        store.configure(syncService: sync)
        sync.send([Device.tracked(1, .waiting)])
        #expect(store.accountLoad == .notSaved(isDeviceFull: true))
        try await Task.sleep(for: .milliseconds(20))
        #expect(!waits.contains(LibraryStore.accountLoadRetryDelay), "Reading it over and over wouldn't help.")
        #expect(store.isMissingAccountShows)
        #expect(store.failedChange == nil)

        device.saveError = nil
        sync.send([Device.tracked(1, .waiting)])
        #expect(store.accountLoad == nil)
        #expect(device.shelves(in: store) == [1: .waiting])
    }

    @Test("In a library that opened as usual too, an account's shows that can't be saved aren't called an empty library")
    func accountShowsNotSaved() async throws {
        let device = try Device()
        let sync = MockLibrarySyncService()
        device.saveError = CocoaError(.fileWriteUnknown)
        let store = device.makeStore(account: uid, sync: sync)
        store.setLiveLibraryVisible(true, for: UUID())
        #expect(!store.isMissingAccountShows)
        sync.send([Device.tracked(1, .waiting)])
        #expect(store.isMissingAccountShows)
        #expect(store.accountLoad == .notSaved(isDeviceFull: false))
        store.retryAfterFailedSave()
        #expect(store.isMissingAccountShows, "Until it has worked.")
        sync.send([Device.tracked(1, .waiting)])
        #expect(store.isMissingAccountShows)

        device.saveError = nil
        store.retryAfterFailedSave()
        sync.send([Device.tracked(1, .waiting)])
        #expect(store.accountLoad == nil && device.shelves(in: store) == [1: .waiting])

        device.saveError = CocoaError(.fileWriteUnknown)
        sync.send([Device.tracked(1, .waiting), Device.tracked(2, .waiting)])
        #expect(!store.isMissingAccountShows, "The others are there.")
        store.setActiveScope("guest")
        #expect(store.accountLoad == nil)
    }

    @Test("An unsent change isn't lost if the shows couldn't be read when its account came back")
    func unreadScope() async throws {
        let device = try Device()
        let sync = MockLibrarySyncService()
        sync.offline = true
        let store = device.makeStore(account: uid, sync: sync)
        store.setLiveLibraryVisible(true, for: UUID())
        store.upsert(show: Device.show(1), shelf: .finished)
        store.setActiveScope("guest")
        store.upsert(show: Device.show(2), shelf: .waiting)

        device.readError = CocoaError(.fileReadUnknown)
        store.upsert(show: Device.show(3), shelf: .waiting)
        #expect(store.failedChange != nil)
        #expect(device.shelves(in: store) == [2: .waiting], "Those read before are still there.")
        store.setActiveScope(uid)
        #expect(store.items.isEmpty)
        sync.send([Device.tracked(1, .waiting)])
        store.upsert(show: Device.show(1), shelf: .waiting)
        #expect(store.failedChange?.kind == .save)

        device.readError = nil
        sync.send([Device.tracked(1, .waiting)])
        #expect(device.shelves(in: store) == [1: .finished])
        #expect(store.items.first?.cloudSyncState == "pendingCreate")
        #expect(try device.savedShelves() == [1: .finished, 2: .waiting])
    }

    @Test("Rows an account left behind stay whole if they can't all be removed")
    func removalFails() throws {
        let device = try Device()
        let store = device.makeStore()
        store.upsert(show: Device.show(1), shelf: .waiting)
        store.setActiveScope(uid)
        store.upsert(show: Device.show(2), shelf: .waiting)
        store.setActiveScope("guest")
        device.saveError = CocoaError(.fileWriteUnknown)
        #expect(!store.removeAllRows(ofAccount: uid, wasDeletedHere: true))
        #expect(store.failedChange == nil)
        #expect(try device.savedShelves().count == 2)
        device.saveError = nil
        #expect(store.removeAllRows(ofAccount: uid, wasDeletedHere: true))
        #expect(try device.savedShelves() == [1: .waiting])
    }

    // MARK: - Other background work

    @Test("Shows saved by an old version are still listed when their new key can't be saved")
    func scopeMigrationFails() throws {
        let device = try Device()
        let row = TrackedShowEntity(showID: 1, shelf: .waiting, name: "Show 1", posterPath: nil, overview: "")
        row.scopeID = ""
        row.scopedShowID = nil
        device.context.insert(row)
        try device.context.save()

        device.saveError = CocoaError(.fileWriteUnknown)
        let store = device.makeStore()
        #expect(device.shelves(in: store) == [1: .waiting])
        #expect(store.failedChange == nil)
        #expect(!device.context.hasChanges)
        device.saveError = nil
        store.move(showID: 1, to: .finished)
        #expect(try device.savedShelves() == [1: .finished])
    }

    @Test("A recent search that can't be saved changes nothing, and doesn't get in the way of the library")
    func recentSearches() throws {
        let device = try Device()
        let store = device.makeStore()
        let recents = RecentSearchStore(context: device.context, maxEntries: 2, writer: device.writer)
        recents.record(show: Device.show(1))
        recents.record(show: Device.show(2))
        device.saveError = CocoaError(.fileWriteUnknown)
        recents.record(show: Device.show(3))
        recents.record(show: Device.show(1))
        recents.clearAll()
        #expect(recents.items.map(\.showID) == [2, 1])
        #expect(!device.context.hasChanges)

        device.saveError = nil
        store.upsert(show: Device.show(1), shelf: .waiting)
        #expect(try ModelContext(device.container).fetchCount(FetchDescriptor<RecentSearchEntity>()) == 2)
        recents.record(show: Device.show(3))
        #expect(recents.items.map(\.showID) == [3, 2])
    }
}

/// Starts from show 1 on Waiting and show 2 on Finished.
enum Change: CaseIterable {
    case add, saveAgain, move, remove

    var kind: LibraryStore.FailedChange.Kind {
        switch self {
        case .add, .saveAgain: .save
        case .move: .move
        case .remove: .remove
        }
    }

    var result: [Int: LibraryShelf] {
        switch self {
        case .add: [1: .waiting, 2: .finished, 3: .waiting]
        case .saveAgain, .move: [1: .watching, 2: .finished]
        case .remove: [2: .finished]
        }
    }

    @MainActor
    func make(in store: LibraryStore) {
        switch self {
        case .add: store.upsert(show: Device.show(3), shelf: .waiting)
        case .saveAgain: store.upsert(show: Device.show(1), shelf: .watching)
        case .move: store.move(showID: 1, to: .watching)
        case .remove: store.remove(showID: 1)
        }
    }
}

/// A library file, and whether saving to it works.
@MainActor
private final class Device {
    let url: URL
    let container: ModelContainer
    var saveError: Error?
    var readError: Error?

    init(in directory: URL = FileManager.default.temporaryDirectory) throws {
        url = directory.appendingPathComponent("FailedSaveTests-\(UUID().uuidString)/default.store")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        container = try LibraryFileAccess().open(url)
    }

    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

    var context: ModelContext { container.mainContext }

    var writer: LibraryWriter {
        LibraryWriter(
            save: { [unowned self] context in
                if let saveError { throw saveError }
                try context.save()
            },
            fetch: { [unowned self] context, descriptor in
                if let readError { throw readError }
                return try context.fetch(descriptor)
            },
            isDeviceFull: { false }
        )
    }

    func makeStore(readsAccountFirst: Bool = false, writer: LibraryWriter? = nil) -> LibraryStore {
        LibraryStore(context: context, readsAccountFirst: readsAccountFirst, writer: writer ?? self.writer)
    }

    func makeStore(account: String, sync: MockLibrarySyncService) -> LibraryStore {
        let store = makeStore()
        store.setActiveScope(account)
        store.configure(syncService: sync)
        return store
    }

    func shelves(in store: LibraryStore) -> [Int: LibraryShelf] {
        store.items.reduce(into: [:]) { $0[$1.showID] = $1.shelf }
    }

    /// What a relaunch would find.
    func savedShelves() throws -> [Int: LibraryShelf] {
        try ModelContext(LibraryFileAccess().open(url)).fetch(FetchDescriptor<TrackedShowEntity>())
            .reduce(into: [:]) { $0[$1.showID] = $1.shelf }
    }

    static func show(_ id: Int) -> Show {
        Show(
            id: id, name: "Show \(id)", posterPath: nil, overview: "", genres: [], status: nil,
            lastAirDate: nil, nextEpisodeAirDate: nil, airedEpisodeCount: nil
        )
    }

    static func tracked(_ id: Int, _ shelf: LibraryShelf) -> TrackedShow {
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        return TrackedShow(id: id, shelf: shelf, addedAt: date, updatedAt: date, name: "Show \(id)", posterPath: nil, overview: "")
    }
}

/// Files that take up all the space there is, down to the last block.
struct Filler {
    private let files: [URL]

    init(in disk: URL) throws {
        files = [1_048_576, 65_536, 4_096, 512].map { disk.appendingPathComponent("filler-\(UUID().uuidString)-\($0)") }
        for (file, size) in zip(files, [1_048_576, 65_536, 4_096, 512]) {
            let descriptor = open(file.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard descriptor >= 0 else { continue }
            let block = [UInt8](repeating: 1, count: size)
            while write(descriptor, block, size) == size {}
            fsync(descriptor)
            close(descriptor)
        }
    }

    func remove() {
        for file in files { try? FileManager.default.removeItem(at: file) }
        sync()
    }
}

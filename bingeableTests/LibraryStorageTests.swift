import Foundation
import SQLite3
import SwiftData
import Testing
@testable import bingeable

/// What happens to the files that hold saved shows. Everything here uses real files.
@MainActor
struct LibraryStorageTests {
    // MARK: - Opening

    @Test("A new install gets an empty library, where the app has always kept it")
    func newInstall() throws {
        let device = try Device()
        let storage = device.launch()
        #expect(storage.place == .library)
        #expect(storage.problem == nil)
        #expect(FileManager.default.fileExists(atPath: device.library.path))
        #expect(
            ModelConfiguration().url == LibraryFileAccess().directory.appendingPathComponent("default.store"),
            "Anywhere else, everyone's shows would seem to be gone after the update."
        )
    }

    @Test("A library from version 1.0 opens with nothing changed")
    func versionOneLibrary() throws {
        let device = try Device()
        let fixture = try #require(Bundle(for: BundleMarker.self).url(forResource: "library-1.0", withExtension: "store"))
        try FileManager.default.copyItem(at: fixture, to: device.library)

        let storage = device.launch()

        #expect(storage.place == .library, "A change to the saved models needs a way to open older libraries.")
        let context = try #require(storage.container?.mainContext)
        let rows = try context.fetch(FetchDescriptor<TrackedShowEntity>(sortBy: [SortDescriptor(\.scopedShowID)]))
        #expect(rows.map(\.scopedShowID) == [
            "guest#1", "guest#2", "guest#3",
            "sample-account#1", "sample-account#4", "sample-account#5", "sample-account#6", "sample-account#7"
        ])
        #expect(rows.map(\.name) == [
            "Harbor Nine", "The Long Orchard", "Low Tide",
            "Harbor Nine", "Tin Comet", "Night Ferry", "Salt Road", "Paper Lanterns"
        ])
        #expect(rows.map(\.shelf) == [.waiting, .watching, .finished, .finished, .waiting, .watching, .finished, .waiting])
        #expect(rows.map(\.cloudSyncState) == [
            nil, nil, nil, "confirmed", "confirmed", "pendingEdit", "pendingCreate", "pendingRemoval"
        ])
        #expect(rows.map(\.posterPath) == ["/harbor-nine.jpg", nil, nil, nil, "/tin-comet.jpg", nil, nil, nil])
        #expect(rows.map(\.overview) == rows.map { "A made-up show called \($0.name)." })
        for row in rows {
            #expect(row.addedAt.timeIntervalSince1970 == 1_790_000_000 + Double(row.showID) * 86_400)
            #expect(row.updatedAt.timeIntervalSince(row.addedAt) == 43_200)
        }
        let recents = try context.fetch(FetchDescriptor<RecentSearchEntity>(sortBy: [SortDescriptor(\.showID)]))
        #expect(recents.map(\.name) == ["The Long Orchard", "Glass Meridian"])
    }

    @Test(
        "A library that won't open is reported, and its file is left exactly as it was",
        // If the app was stopped while running, the latest changes are still in a file of their own,
        // and damage to a page of the main file can go unnoticed.
        arguments: [
            (Damage.replaced, true), (.replaced, false), (.truncated, true), (.truncated, false),
            (.pages, true), (.emptied, false)
        ]
    )
    func damagedLibrary(damage: Damage, wasClosed: Bool) throws {
        let device = try Device()
        try device.saveLibrary(guest: 40, wasClosed: wasClosed)
        try damage.apply(to: device.library)
        let before = try device.contents(of: device.library)

        let storage = device.launch()
        #expect(storage.place == nil)
        #expect(storage.problem == .unreadable)
        #expect(!storage.isWaitingForUnlock)
        #expect(!storage.tryAgain())
        #expect(!storage.tryAgain())

        #expect(try device.contents(of: device.library) == before)
        #expect(!device.exists("newer-shows.store"))
        #expect(!device.exists("Earlier libraries"))
        #expect(!device.exists("space-check"))
    }

    @Test("Try again opens the library as soon as it can be opened")
    func tryAgain() throws {
        let device = try Device()
        try device.saveLibrary(guest: 3)
        device.failsToOpen = ["default.store"]
        let storage = device.launch()
        #expect(storage.problem == .unreadable)

        device.failsToOpen = []
        #expect(storage.tryAgain())
        #expect(storage.place == .library)
        #expect(storage.problem == nil)
        #expect(storage.recovery == nil, "Nothing to tell: the person never went on without it.")
        #expect(try device.names(in: storage) == ["Show 1", "Show 2", "Show 3"])
    }

    @Test("With no space left the problem is a full device")
    func fullDevice() throws {
        let device = try Device()
        try device.saveLibrary(guest: 1)
        device.failsToOpen = ["default.store", "newer-shows.store"]
        device.isFull = true
        let storage = device.launch()
        #expect(storage.problem == .full)
        #expect(!storage.startFresh(), "The library is probably fine.")
        #expect(storage.continueInMemory())
        #expect(storage.place == .memory)
        #expect(!storage.isLibraryOpen)
        #expect(storage.problem == .full)

        device.isFull = false
        device.failsToOpen = []
        #expect(storage.tryAgain())
        #expect(try device.names(in: storage) == ["Show 1"])
    }

    @Test("Before the first unlock nothing is reported, and the library opens afterwards")
    func lockedDevice() throws {
        let device = try Device()
        try device.saveLibrary(guest: 1)
        device.failsToOpen = ["default.store"]
        device.isUnlocked = false
        let storage = device.launch()
        #expect(storage.isWaitingForUnlock)

        device.failsToOpen = []
        device.isUnlocked = true
        storage.start()
        #expect(storage.place == .library)
        #expect(storage.isLibraryOpen)
        #expect(try device.names(in: storage) == ["Show 1"])
    }

    // MARK: - Going on without it

    @Test("Shows saved meanwhile are kept across launches, then join the earlier ones")
    func continueForNow() throws {
        let device = try Device()
        try device.saveLibrary(guest: 3)
        device.failsToOpen = ["default.store"]
        var storage = device.launch()
        #expect(storage.continueWithoutLibrary())
        #expect(storage.place == .newerShows)
        #expect(!storage.isLibraryOpen, "The earlier shows are missing from it.")
        try device.add(id: 11, "New one", to: storage)

        storage = device.launch()
        #expect(storage.place == .newerShows, "Asked once, not at every launch.")
        #expect(storage.problem == .unreadable)
        #expect(try device.names(in: storage) == ["New one"])
        try device.add(id: 12, "New two", to: storage)

        device.failsToOpen = []
        storage = device.launch()
        #expect(storage.place == .library)
        #expect(storage.recovery == .init(newerShows: 2))
        #expect(try device.names(in: storage) == ["New one", "New two", "Show 1", "Show 2", "Show 3"])
        #expect(!device.exists("newer-shows.store"))

        storage = device.launch()
        #expect(storage.recovery == nil, "Said once.")
        #expect(try device.names(in: storage).count == 5)
    }

    @Test("Trying again while the app runs without the library swaps the stores over")
    func tryAgainWhileRunning() throws {
        let device = try Device()
        try device.saveLibrary(guest: 1)
        device.failsToOpen = ["default.store"]
        let storage = device.launch()
        #expect(storage.continueInMemory())
        let store = LibraryStore(context: storage.container?.mainContext)
        storage.didOpen = { store.use($0.mainContext, readsAccountFirst: false) }
        store.upsert(show: Device.show(11, "New one"), shelf: .watching)
        let shownBefore = store.items

        device.failsToOpen = []
        #expect(storage.tryAgain())
        #expect(shownBefore.map(\.name) == ["New one"], "A view may still read a row from before.")
        #expect(Set(store.items.map(\.name)) == ["Show 1", "New one"])
        store.move(showID: 11, to: .finished)
        let reopened = device.launch()
        #expect(try device.rows(in: reopened).first { $0.showID == 11 }?.shelf == .finished)
    }

    @Test("When new shows can't be kept either, that is only done after asking")
    func cannotKeep() throws {
        let device = try Device()
        try device.saveLibrary(guest: 1)
        device.failsToOpen = ["default.store", "newer-shows.store"]
        let storage = device.launch()
        #expect(!storage.continueWithoutLibrary())
        #expect(storage.place == nil)
        device.failsInMemory = true
        #expect(!storage.continueInMemory(), "Used to stop the app.")
        #expect(storage.place == nil)
        #expect(storage.problem == .unreadable)
        device.failsInMemory = false
        #expect(storage.continueInMemory())
        #expect(storage.place == .memory)
    }

    @Test("Newer shows that go bad too are moved aside, never deleted")
    func newerShowsGoBad() throws {
        let device = try Device()
        try device.saveLibrary(guest: 1)
        try Data("not a store".utf8).write(to: device.newerShows)
        device.failsToOpen = ["default.store"]
        var storage = device.launch()
        #expect(storage.place == nil)
        #expect(storage.continueWithoutLibrary())
        #expect(try device.asideFiles() == ["newer-shows.store": Data("not a store".utf8)])

        storage = device.launch()
        try Data("bad again".utf8).write(to: device.newerShows)
        device.failsToOpen = []
        storage = device.launch()
        #expect(storage.place == .library)
        #expect(storage.recovery == .init(newerShows: 0, lostNewerShows: true))
        #expect(try device.names(in: storage) == ["Show 1"])
    }

    @Test("Shows saved before the device filled up aren't lost when it runs in memory afterwards", arguments: [true, false])
    func newerShowsAndMemory(isSignedIn: Bool) throws {
        let device = try Device()
        try device.saveLibrary(guest: 1)
        device.failsToOpen = ["default.store"]
        var storage = device.launch()
        storage.continueWithoutLibrary()
        try device.add(id: 11, "Saved to the file", to: storage)

        device.failsToOpen = ["default.store", "newer-shows.store"]
        device.isFull = true
        device.isSignedIn = isSignedIn
        storage = device.launch()
        #expect(storage.problem == .full)
        #expect(isSignedIn ? storage.loadFromAccount() : storage.continueInMemory())
        #expect(storage.place == .memory)
        try device.add(id: 12, "Saved in memory", to: storage)
        if isSignedIn { #expect(device.launch().place == .memory, "Not asked again at each launch.") }

        device.failsToOpen = []
        device.isFull = false
        #expect(storage.tryAgain())
        #expect(storage.recovery == .init(newerShows: 2))
        #expect(try device.names(in: storage) == ["Saved in memory", "Saved to the file", "Show 1"])
        #expect(try device.names(in: device.launch()).count == 3)
    }

    @Test("Newer shows that can't be opened are reported even when there is nothing else to show")
    func lostAfterStartingFresh() throws {
        let device = try Device()
        try device.saveLibrary(guest: 1)
        try Damage.replaced.apply(to: device.library)
        try Data("not a store".utf8).write(to: device.newerShows)
        let storage = device.launch()
        #expect(storage.startFresh())
        let recovery = try #require(storage.recovery)
        #expect(recovery.message == "The shows you saved in the meantime couldn\u{2019}t be opened.")
        #expect(try device.asideFiles().keys.sorted() == ["default.store", "newer-shows.store"])
    }

    @Test("Newer shows stay where they are when they can't be saved into the library")
    func mergeFails() throws {
        let device = try Device()
        try device.saveLibrary(guest: 1)
        device.failsToOpen = ["default.store"]
        let storage = device.launch()
        storage.continueWithoutLibrary()
        try device.add(id: 11, "New one", to: storage)

        // Opens and reads, but takes no changes.
        device.failsToOpen = []
        device.opensReadOnly = ["default.store"]
        let next = device.launch()
        #expect(next.place == .newerShows)
        #expect(try device.names(in: next) == ["New one"])

        device.opensReadOnly = []
        #expect(try device.names(in: device.launch()) == ["New one", "Show 1"])
    }

    // MARK: - Start fresh

    @Test("Starting fresh moves the library aside unchanged and keeps the newer shows")
    func startFresh() throws {
        let device = try Device()
        try device.saveLibrary(guest: 3)
        try Damage.replaced.apply(to: device.library)
        let before = try Data(contentsOf: device.library)
        var storage = device.launch()
        storage.continueWithoutLibrary()
        try device.add(id: 11, "New one", to: storage)

        #expect(storage.startFresh())
        #expect(storage.place == .library)
        #expect(storage.problem == nil)
        #expect(storage.recovery == nil)
        #expect(try device.names(in: storage) == ["New one"])
        #expect(try device.asideFiles()["default.store"] == before)

        storage = device.launch()
        #expect(storage.place == .library)
        #expect(try device.names(in: storage) == ["New one"])
    }

    @Test("If starting fresh fails, everything is where it was", arguments: ["default.store", "default.store-wal"])
    func startFreshFails(file: String) throws {
        let device = try Device()
        try device.saveLibrary(guest: 3)
        try Damage.replaced.apply(to: device.library)
        try Data("latest changes".utf8).write(to: URL(fileURLWithPath: device.library.path + "-wal"))
        let storage = device.launch()
        let before = try device.contents(of: device.library)
        device.failsToMove = file
        #expect(!storage.startFresh())
        #expect(storage.place == nil)
        #expect(storage.problem == .unreadable)
        #expect(try device.contents(of: device.library) == before)
        #expect(!device.exists("Earlier libraries"))
    }

    @Test("If the new library can't be made, the old one goes back")
    func startFreshCannotOpen() throws {
        let device = try Device()
        try device.saveLibrary(guest: 3)
        let before = try device.contents(of: device.library)
        device.failsToOpen = ["default.store"]
        let storage = device.launch()
        #expect(!storage.startFresh())
        #expect(try device.contents(of: device.library) == before)

        device.failsToOpen = []
        #expect(try device.names(in: device.launch()).count == 3)
    }

    @Test("Latest changes that a cut-off move left behind stay with the library", arguments: [true, false])
    func interruptedMoveIsKept(startsFresh: Bool) throws {
        let device = try Device()
        try device.saveLibrary(guest: 3, wasClosed: false)
        let folder = try device.moveLatestChangesAside()
        device.failsToMove = "default.store-wal"
        let storage = device.launch()
        #expect(storage.problem == .unreadable)

        if startsFresh {
            device.failsToMove = nil
            #expect(storage.startFresh())
            let parent = device.directory.appendingPathComponent("Earlier libraries")
            let folders = try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
            #expect(folders.count == 1)
            let aside = try LibraryFileAccess().open(try #require(folders.first).appendingPathComponent("default.store"))
            #expect(try aside.mainContext.fetchCount(FetchDescriptor<TrackedShowEntity>()) == 3)
        } else {
            // Deleted on another device, so nobody was asked about these shows.
            #expect(device.delete("uid-a", from: storage))
            #expect(FileManager.default.fileExists(atPath: folder.path))
            device.failsToMove = nil
            #expect(try device.names(in: device.launch()).count == 3)
        }
    }

    @Test("Closed halfway through moving the library, the next launch puts back the changes that were moved")
    func interruptedMove() throws {
        let device = try Device()
        // All three shows are still only in the file of latest changes.
        try device.saveLibrary(guest: 3, wasClosed: false)
        let folder = try device.moveLatestChangesAside()
        let changes = folder.appendingPathComponent("default.store-wal")
        #expect(try Data(contentsOf: changes).count > 0)

        device.failsToMove = "default.store-wal"
        let storage = device.launch()
        #expect(storage.problem == .unreadable, "Opened without them, it would seem fine and be missing shows.")
        #expect(FileManager.default.fileExists(atPath: changes.path))

        device.failsToMove = nil
        #expect(storage.tryAgain())
        #expect(try device.names(in: storage) == ["Show 1", "Show 2", "Show 3"])
        #expect(!device.exists("Earlier libraries"))
    }

    // MARK: - Accounts

    @Test("An account's shows load into a second file, which joins the library later without a message")
    func loadFromAccount() throws {
        let device = try Device()
        try device.saveLibrary(guest: 1, account: "uid-a")
        device.failsToOpen = ["default.store"]
        device.isSignedIn = true
        let storage = device.launch()
        #expect(storage.place == nil, "Signed in or not, the person chooses first.")
        #expect(storage.loadFromAccount())
        #expect(storage.place == .newerShows)

        device.failsToOpen = []
        let next = device.launch()
        #expect(next.place == .library)
        #expect(try device.rows(in: next).count == 3)
    }

    @Test("On a full device an account's shows load again at each launch without asking")
    func loadFromAccountOnFullDevice() throws {
        let device = try Device()
        device.failsToOpen = ["default.store", "newer-shows.store"]
        device.isFull = true
        device.isSignedIn = true
        #expect(device.launch().loadFromAccount())
        #expect(device.launch().place == .memory)
        device.isSignedIn = false
        #expect(device.launch().place == nil, "A guest has nowhere to load them from.")

        device.failsToOpen = []
        #expect(device.launch().place == .library)
        device.failsToOpen = ["default.store", "newer-shows.store"]
        device.isSignedIn = true
        #expect(device.launch().place == nil, "A new problem is a new question.")
    }

    // MARK: - Deleting an account

    @Test("Someone told beforehand loses the library that won't open, and every file of it")
    func deletionWithConsent() throws {
        let device = try Device()
        try device.saveLibrary(guest: 2, account: "uid-a")
        try Damage.replaced.apply(to: device.library)
        let storage = device.launch()
        storage.loadFromAccount()
        try device.add(id: 11, "Guest's new one", to: storage)
        #expect(storage.deletionEffects == [.deletesUnopenedLibrary])
        storage.confirmAccountDeletion(uid: "uid-a")

        #expect(device.delete("uid-a", from: storage))
        #expect(storage.place == .library)
        #expect(storage.problem == nil)
        #expect(storage.deletionEffects.isEmpty)
        #expect(!device.exists("Earlier libraries"))
        #expect(!device.exists("newer-shows.store"))
        #expect(try device.names(in: storage) == ["Guest's new one"])
        #expect(device.accountsToRemove == nil)
    }

    @Test("If the library opens after all, only the account's shows go")
    func deletionTriesOnceMore() throws {
        let device = try Device()
        try device.saveLibrary(guest: 2, account: "uid-a")
        device.failsToOpen = ["default.store"]
        let storage = device.launch()
        storage.loadFromAccount()
        storage.confirmAccountDeletion(uid: "uid-a")
        device.failsToOpen = []

        #expect(device.delete("uid-a", from: storage))
        #expect(storage.place == .library)
        #expect(try device.names(in: storage) == ["Show 1", "Show 2"])
        #expect(device.accountsToRemove == nil)
    }

    @Test("Closed before it was done, a confirmed deletion finishes at the next launch, even one that starts too early")
    func deletionFinishesLater() throws {
        let device = try Device()
        try device.saveLibrary(guest: 2, account: "uid-a")
        try Damage.replaced.apply(to: device.library)
        device.launch().confirmAccountDeletion(uid: "uid-a")

        device.isUnlocked = false
        let storage = device.launch()
        #expect(device.delete("uid-a", from: storage))
        #expect(device.exists("default.store"))
        #expect(storage.isWaitingForUnlock)

        device.isUnlocked = true
        storage.start()
        #expect(storage.place == .library)
        #expect(try device.names(in: storage).isEmpty)
        #expect(!device.exists("Earlier libraries"))
        #expect(device.accountsToRemove == nil)
    }

    @Test("Locked while the account was deleted, the library that won't open goes after the unlock")
    func deletionFinishesAfterUnlock() throws {
        let device = try Device()
        try device.saveLibrary(guest: 2, account: "uid-a")
        try Damage.replaced.apply(to: device.library)
        let storage = device.launch()
        storage.continueWithoutLibrary()
        storage.confirmAccountDeletion(uid: "uid-a")
        device.isUnlocked = false
        #expect(device.delete("uid-a", from: storage))
        #expect(device.exists("default.store") && storage.place == .newerShows)
        device.isUnlocked = true
        storage.appDidBecomeActive()
        #expect(storage.place == .library && device.accountsToRemove == nil)
        #expect(try device.names(in: storage).isEmpty)
    }

    @Test("Files left by a deletion that was cut off go at the next launch")
    func leftovers() throws {
        let device = try Device()
        try device.saveLibrary(guest: 1)
        let trash = device.directory.appendingPathComponent("trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: device.library, to: trash.appendingPathComponent("default.store"))
        #expect(device.launch().place == .library)
        #expect(!device.exists("trash"))
    }

    @Test("Someone with a library moved aside and a full device is told what happens to both")
    func bothEffects() throws {
        let device = try Device()
        try device.saveLibrary(guest: 1)
        try Damage.replaced.apply(to: device.library)
        #expect(device.launch().startFresh())
        device.failsToOpen = ["default.store"]
        device.isFull = true
        #expect(device.launch().deletionEffects == [.deletesUnopenedLibrary, .waitsForSpace])
    }

    @Test("An answer given for a deletion that didn't happen doesn't count for a later one", arguments: [true, false])
    func withdrawnDeletion(isWithdrawn: Bool) throws {
        let device = try Device()
        try device.saveLibrary(guest: 2, account: "uid-a")
        try Damage.replaced.apply(to: device.library)
        let before = try device.contents(of: device.library)
        let storage = device.launch()
        storage.confirmAccountDeletion(uid: "uid-a")
        // The app can also be closed before anything was sent. Then it is deleted on another device.
        if isWithdrawn { storage.withdrawAccountDeletion() }
        #expect(device.delete("uid-a", from: isWithdrawn ? storage : device.launch(), isRequestedHere: isWithdrawn))
        #expect(try device.contents(of: device.library) == before)
    }

    @Test("Deleting an account keeps a guest's shows in a second file that isn't in use")
    func deletionKeepsNewerGuestShows() throws {
        let device = try Device()
        try device.saveLibrary(guest: 1, account: "uid-a")
        try Damage.replaced.apply(to: device.library)
        var storage = device.launch()
        storage.continueWithoutLibrary()
        try device.add(id: 11, "Guest's", to: storage)
        try device.add(id: 12, "Account's", scope: "uid-a", to: storage)
        device.failsToOpen = ["newer-shows.store"]
        storage = device.launch()
        storage.continueInMemory()
        device.failsToOpen = []
        storage.confirmAccountDeletion(uid: "uid-a")
        #expect(device.delete("uid-a", from: storage))
        #expect(try device.names(in: storage) == ["Guest's"])
        #expect(device.accountsToRemove == nil)
    }

    @Test("After a session ends, the shows its account has leave a closed library too, and unsent ones stay")
    func sessionEndsWhileClosed() throws {
        let device = try Device()
        try device.saveLibrary(guest: 1, account: "uid-a")
        var storage = device.launch()
        try device.add(id: 11, "Unsent", scope: "uid-a", to: storage)
        device.failsToOpen = ["default.store"]
        storage = device.launch()
        #expect(device.delete("uid-a", from: storage, reason: .sessionEnded))
        #expect(device.exists("default.store"))
        device.failsToOpen = []
        #expect(try device.names(in: device.launch()) == ["Show 1", "Unsent"])
        #expect(device.defaults.object(forKey: "library.endedAccounts") == nil)
    }

    @Test("If they can't be removed when the session ends, it is done at the next launch that can")
    func sessionEndsWhenNothingCanBeSaved() throws {
        let device = try Device()
        try device.saveLibrary(guest: 1, account: "uid-a")
        device.cantSave = true
        #expect(device.delete("uid-a", from: device.launch(), reason: .sessionEnded))
        #expect(try device.names(in: device.launchReadOnly()).count == 3, "It opens, although nothing can be removed.")

        device.cantSave = false
        #expect(try device.names(in: device.launch()) == ["Show 1"])
        #expect(device.defaults.object(forKey: "library.endedAccounts") == nil)
    }

    @Test("Signed in again after its session ended, an account keeps its shows")
    func signedInAgain() throws {
        let device = try Device()
        try device.saveLibrary(guest: 1, account: "uid-a")
        device.failsToOpen = ["default.store"]
        let storage = device.launch()
        storage.continueWithoutLibrary()
        #expect(device.delete("uid-a", from: storage, reason: .sessionEnded))
        storage.accountDidSignIn(uid: "uid-a")
        device.failsToOpen = []
        #expect(try device.names(in: device.launch()) == ["Account show 1", "Account show 50", "Show 1"])
    }

    @Test("Without being told, or on a full device, the library stays until it opens", arguments: [true, false])
    func deletionWithoutConsent(isFull: Bool) throws {
        let device = try Device()
        try device.saveLibrary(guest: 2, account: "uid-a")
        device.failsToOpen = ["default.store"]
        device.isFull = isFull
        let storage = device.launch()
        storage.continueInMemory()
        #expect(storage.deletionEffects == [isFull ? .waitsForSpace : .deletesUnopenedLibrary])
        if isFull { storage.confirmAccountDeletion(uid: "uid-a") }

        #expect(device.delete("uid-a", from: storage))
        #expect(device.exists("default.store"))
        #expect(device.accountsToRemove == ["uid-a"])

        // A second account is deleted before the library opens.
        #expect(device.delete("uid-b", from: device.launch()))
        #expect(device.accountsToRemove == ["uid-a", "uid-b"])

        device.failsToOpen = []
        let next = device.launch()
        #expect(try device.names(in: next) == ["Show 1", "Show 2"], "Gone before anything could show them.")
        #expect(device.accountsToRemove == nil)
    }

    @Test("A library moved aside goes when any account is deleted")
    func deletionAfterStartingFresh() throws {
        let device = try Device()
        try device.saveLibrary(guest: 1, account: "uid-a")
        try Damage.replaced.apply(to: device.library)
        let storage = device.launch()
        #expect(storage.startFresh())
        #expect(storage.deletionEffects == [.deletesUnopenedLibrary])

        #expect(device.delete("uid-a", from: storage))
        #expect(!device.exists("Earlier libraries"))
        #expect(device.accountsToRemove == nil)
    }

    @Test("Starting fresh while a deleted account's shows may be in the library deletes it")
    func startFreshAfterDeletion() throws {
        let device = try Device()
        try device.saveLibrary(guest: 1, account: "uid-a")
        try Damage.replaced.apply(to: device.library)
        let storage = device.launch()
        #expect(!storage.startingFreshDeletesLibrary)
        #expect(device.delete("uid-a", from: storage))
        #expect(storage.startingFreshDeletesLibrary)
        #expect(device.exists("default.store"))

        #expect(storage.startFresh())
        #expect(!device.exists("Earlier libraries"))
        #expect(device.accountsToRemove == nil)
    }

    @Test("A deleted account's shows don't come back with the newer ones, and a guest's aren't lost", arguments: [true, false])
    func deletedAccountIsNotMerged(canChangeNewerFile: Bool) throws {
        let device = try Device()
        try device.saveLibrary(guest: 1)
        device.failsToOpen = ["default.store"]
        let storage = device.launch()
        storage.continueWithoutLibrary()
        try device.add(id: 11, "Account's", scope: "uid-a", to: storage)
        try device.add(id: 12, "Guest's", to: storage)
        // Closed before the rows were removed.
        storage.accountWasDeleted(uid: "uid-a", wasRequestedHere: true)

        if !canChangeNewerFile {
            device.opensReadOnly = ["newer-shows.store"]
            #expect(device.launch().place == .newerShows, "It opens, so it is used.")
        }
        device.failsToOpen = []
        #expect(try device.names(in: device.launch()) == ["Guest's", "Show 1"])
        #expect(device.accountsToRemove == nil)
    }

    @Test(
        "A library that opens later gives a guest back the shows a deleted account never got, unless it was deleted here",
        arguments: [true, false], [true, false]
    )
    func deletedAccountsUnsentShows(isRequestedHere: Bool, goesOnWithout: Bool) throws {
        let device = try Device()
        try device.saveLibrary(guest: 1)
        do {
            let storage = device.launch()
            try device.add(id: 11, "Added", scope: "uid-a", state: "pendingAdd", to: storage)
            try device.add(id: 12, "Account's", scope: "uid-a", state: "confirmed", to: storage)
        }
        device.failsToOpen = ["default.store"]
        let storage = device.launch()
        if goesOnWithout { #expect(storage.continueWithoutLibrary()) }
        #expect(device.delete("uid-a", from: storage, isRequestedHere: isRequestedHere))
        #expect(device.accountsToRemove == ["uid-a"])
        // Heard of again at a later launch, which may no longer know who asked.
        #expect(device.launch().problem == .unreadable)

        device.failsToOpen = []
        let opened = device.launch()
        #expect(try device.names(in: opened) == (isRequestedHere ? ["Show 1"] : ["Added", "Show 1"]))
        #expect(try device.rows(in: opened).allSatisfy { $0.scopeID == "guest" && $0.cloudSyncState == nil })
        #expect(device.accountsToRemove == nil)
        #expect(device.defaults.stringArray(forKey: "library.accountsDeletedHere") == nil)
    }

    // MARK: - Newer shows that no longer open when an account was deleted

    @Test("Started after the deletion, they are kept, also at later launches, and the removal is finished")
    func newerShowsStartedAfterDeletion() throws {
        let device = try Device()
        try device.saveLibrary(guest: 1, account: "uid-a")
        device.failsToOpen = ["default.store"]
        #expect(device.delete("uid-a", from: device.launch(), isRequestedHere: false))
        let storage = device.launch()
        #expect(storage.continueWithoutLibrary())
        try device.add(id: 9, "Low Tide", to: storage)
        // Still in use at a later launch, which hears of the same deletion again.
        let later = device.launch()
        #expect(later.place == .newerShows)
        #expect(device.delete("uid-a", from: later, isRequestedHere: false))
        try Data("not a database".utf8).write(to: device.newerShows)

        device.failsToOpen = ["newer-shows.store"]
        let opened = device.launch()
        #expect(opened.place == .library)
        #expect(opened.recovery == .init(newerShows: 0, lostNewerShows: true))
        #expect(try device.names(in: opened) == ["Show 1"])
        #expect(try device.asideFiles() == ["newer-shows.store": Data("not a database".utf8)])
        #expect(device.accountsToRemove == nil, "Keeping the file doesn't hold up the removal.")
        #expect(device.startedAfterDeletions == nil)

        for _ in 0..<2 {
            #expect(device.launch().place == .library)
            #expect(try device.asideFiles().count == 1)
        }

        let last = device.launch()
        #expect(last.deletionEffects == [.deletesUnopenedLibrary], "The question asked before the next deletion says it goes.")
        #expect(device.delete("uid-b", from: last))
        #expect(!device.exists("Earlier libraries"))
        #expect(device.accountsToRemove == nil)
    }

    enum Doubt: CaseIterable {
        case startedBefore, anotherAccountDeletedSince, restoredFromBackup, changesLeftFromAnEarlierFile
        case accountStillInUse, accountInUseAgain, accountInUseBeforeUnlock
    }

    @Test("Unless it is certain that they were started after it, they are deleted", arguments: Doubt.allCases)
    func newerShowsInDoubt(doubt: Doubt) throws {
        let device = try Device()
        try device.saveLibrary(guest: 1, account: "uid-a")
        device.failsToOpen = ["default.store"]
        var storage = device.launch()
        if doubt == .startedBefore { #expect(storage.continueWithoutLibrary()) }
        #expect(device.delete("uid-a", from: storage, isRequestedHere: false))
        storage = device.launch()
        if doubt == .changesLeftFromAnEarlierFile {
            try Data("uid-a".utf8).write(to: URL(fileURLWithPath: device.newerShows.path + "-wal"))
        }
        if doubt == .accountStillInUse { storage.accountDidSignIn(uid: "uid-a") }
        #expect(storage.continueWithoutLibrary())
        try device.add(id: 9, "Low Tide", to: storage)
        switch doubt {
        case .anotherAccountDeletedSince:
            #expect(device.delete("uid-b", from: storage, isRequestedHere: false))
        case .restoredFromBackup:
            let copy = device.directory.appendingPathComponent("copy")
            try FileManager.default.copyItem(at: device.newerShows, to: copy)
            try FileManager.default.removeItem(at: device.newerShows)
            try FileManager.default.moveItem(at: copy, to: device.newerShows)
        case .accountInUseAgain:
            storage.accountDidSignIn(uid: "uid-a")
        case .accountInUseBeforeUnlock:
            // Saved settings can't be read yet, so nothing says that the account was deleted.
            let settings = ["library.accountsToRemove", "library.startedAfterDeletions"].map { ($0, device.defaults.object(forKey: $0)) }
            settings.forEach { device.defaults.removeObject(forKey: $0.0) }
            device.isUnlocked = false
            let locked = device.launch()
            #expect(locked.isWaitingForUnlock)
            locked.accountDidSignIn(uid: "uid-a")
            settings.forEach { device.defaults.set($0.1, forKey: $0.0) }
            device.isUnlocked = true
            locked.appDidBecomeActive()
            #expect(locked.place == .newerShows)
        case .startedBefore, .changesLeftFromAnEarlierFile, .accountStillInUse:
            break
        }

        device.failsToOpen = ["newer-shows.store"]
        let opened = device.launch()
        #expect(opened.place == .library)
        #expect(opened.recovery == .init(newerShows: 0, lostNewerShows: true))
        #expect(!device.exists("Earlier libraries"))
        #expect(!device.exists("newer-shows.store"))
        #expect(!device.exists("trash"))
        #expect(device.accountsToRemove == nil)
    }

    @Test("Told of the same deletion again after finishing it, the app keeps what it kept")
    func deletionToldAgain() throws {
        let device = try Device()
        try device.saveLibrary(guest: 1, account: "uid-a")
        device.failsToOpen = ["default.store"]
        #expect(device.delete("uid-a", from: device.launch(), isRequestedHere: false))
        #expect(device.launch().continueWithoutLibrary())

        device.failsToOpen = ["newer-shows.store"]
        let opened = device.launch()
        #expect(device.accountsToRemove == nil)
        #expect(device.delete("uid-a", from: opened, isRequestedHere: false))
        #expect(try device.asideFiles().count == 1)
        #expect(device.accountsToRemove == nil)

        opened.accountDidSignIn(uid: "uid-a")
        #expect(device.delete("uid-a", from: opened, isRequestedHere: false))
        #expect(!device.exists("Earlier libraries"), "In use again since, so this is a new deletion.")

        // Its removal is finished again, but it is still in use, so the next time is new too.
        let folder = device.directory.appendingPathComponent("Earlier libraries/later")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("damaged".utf8).write(to: folder.appendingPathComponent("default.store"))
        #expect(device.delete("uid-a", from: opened, isRequestedHere: false))
        #expect(!device.exists("Earlier libraries"))
    }

    @Test("A new file isn't trusted while an earlier one's latest changes may still be put beside it", arguments: [true, false])
    func changesLeftByACutOffMove(canPutBack: Bool) throws {
        let device = try Device()
        try device.saveLibrary(guest: 1, account: "uid-a")
        device.failsToOpen = ["default.store"]
        #expect(device.launch().continueWithoutLibrary())
        #expect(device.delete("uid-a", from: device.launch(), isRequestedHere: false))
        try Data("damaged".utf8).write(to: device.newerShows)
        let storage = device.launch()
        #expect(storage.place == nil)
        // What a move that was cut off, and couldn't be undone, leaves.
        let folder = device.directory.appendingPathComponent("Earlier libraries/2026-01-01")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: device.newerShows.path + suffix) }
        try Data("uid-a".utf8).write(to: folder.appendingPathComponent("newer-shows.store-wal"))

        if canPutBack {
            #expect(storage.continueWithoutLibrary())
            #expect(!FileManager.default.fileExists(atPath: folder.path), "It went with the file it belongs to.")
            #expect(device.startedAfterDeletions?.count == 1)
        } else {
            try FileManager.default.removeItem(at: device.newerShows)
            #expect(storage.continueWithoutLibrary())
            #expect(device.startedAfterDeletions == nil)
        }
    }

    @Test("One set-aside library that can't be deleted yet doesn't keep the others, and goes later")
    func deletionOfOneFails() throws {
        let device = try Device()
        try device.saveLibrary(guest: 1)
        let parent = device.directory.appendingPathComponent("Earlier libraries")
        for name in ["1", "2", "3"] {
            let folder = parent.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(name.utf8).write(to: folder.appendingPathComponent("default.store"))
        }
        let storage = device.launch()
        device.failsToMove = "1"
        _ = device.delete("uid-a", from: storage)
        #expect(try device.asideContents() == [Data("1".utf8)])
        #expect(!device.exists("trash"))
        #expect(device.accountsToRemove == ["uid-a"])

        device.failsToMove = nil
        let later = device.launch()
        #expect(!device.exists("Earlier libraries"))
        #expect(device.accountsToRemove == nil)
        #expect(later.deletionEffects.isEmpty)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        #expect(later.deletionEffects.isEmpty, "An empty folder is nothing to warn about.")
    }

    @Test("Each file is judged by itself while the library stays closed", arguments: [true, false])
    func severalNewerFiles(startsFresh: Bool) throws {
        let device = try Device()
        try device.saveLibrary(guest: 1, account: "uid-a")
        device.failsToOpen = ["default.store"]
        #expect(device.launch().continueWithoutLibrary())
        #expect(device.delete("uid-a", from: device.launch(), isRequestedHere: false))
        // Two of them go bad, one after the other. Only the first was there before the deletion.
        for name in ["first", "second"] {
            try Data(name.utf8).write(to: device.newerShows)
            device.failsToOpen = ["default.store", "newer-shows.store"]
            let storage = device.launch()
            #expect(storage.place == nil)
            device.failsToOpen = ["default.store"]
            // It is moved aside, and a new file is started.
            device.failsNextOpen = "newer-shows.store"
            #expect(storage.continueWithoutLibrary())
        }
        try device.add(id: 9, "Low Tide", to: device.launch())
        #expect(try device.asideContents().contains(Data("second".utf8)))
        #expect(device.accountsToRemove == ["uid-a"], "The library may still have its shows.")

        if startsFresh {
            let storage = device.launch()
            device.failsToOpen = []
            device.failsNextOpen = nil
            try Data("damaged".utf8).write(to: device.library)
            #expect(storage.startFresh())
        } else {
            device.failsToOpen = []
        }
        let opened = device.launch()
        #expect(opened.place == .library)
        #expect(try device.names(in: opened) == (startsFresh ? ["Low Tide"] : ["Low Tide", "Show 1"]))
        #expect(try device.asideContents() == [Data("second".utf8)])
        #expect(device.accountsToRemove == nil)
    }

    // MARK: - Diagnosis

    @Test("SQLite's answer tells a damaged file from one in an unknown format, and changes nothing")
    func sqliteResult() throws {
        let device = try Device()
        #expect(LibraryFileAccess.sqliteResult(for: device.library) == nil)
        try device.saveLibrary(guest: 40)
        let before = try device.contents(of: device.library)
        #expect(LibraryFileAccess.sqliteResult(for: device.library) == 0)
        #expect(try device.contents(of: device.library) == before)
        try Damage.pages.apply(to: device.library)
        #expect(LibraryFileAccess.sqliteResult(for: device.library) == 11)
        try Damage.replaced.apply(to: device.library)
        #expect(LibraryFileAccess.sqliteResult(for: device.library) == 26)
    }

    @Test("The check for space leaves nothing behind")
    func spaceCheck() throws {
        let device = try Device()
        #expect(!LibraryFileAccess.hasNoSpace(in: device.directory))
        #expect(!LibraryFileAccess.hasNoSpace(in: device.directory.appendingPathComponent("missing")))
        #expect(try FileManager.default.contentsOfDirectory(atPath: device.directory.path).isEmpty)
    }

    // MARK: - Words

    @Test("An unfinished deletion comes before the library that won't open")
    func firstScreen() {
        let account = SessionManager.AuthState.signedIn(uid: "uid-a", email: nil)
        func screen(
            isOpen: Bool = false, _ problem: LibraryStorage.Problem? = .unreadable,
            _ state: SessionManager.AuthState = account, _ deletion: SessionManager.AccountDeletionState = .none
        ) -> LibraryStorageGate.Screen {
            LibraryStorageGate.screen(isOpen: isOpen, problem: problem, for: state, deletion: deletion)
        }
        #expect(screen() == .problem)
        #expect(screen(.full, .guestLocal) == .problem)
        #expect(screen(.unreadable, account, .unfinished) == .app)
        #expect(screen(isOpen: true) == .app)
        #expect(screen(nil) == .nothingYet)
    }

    @Test("Each situation gets its own words and choices")
    func words() {
        let guest = StorageProblemText(isFull: false, authState: .guestLocal, deviceName: "iPhone")
        #expect(guest.title == "Your saved shows couldn\u{2019}t be opened")
        #expect(guest.goOn == "Continue for now")
        #expect(guest.startFreshNote?.hasSuffix("Your library starts empty.") == true)
        #expect(guest.accountHint == nil)
        #expect(StorageProblemText(isFull: false, authState: .signedOut, deviceName: "iPhone").accountHint != nil)

        let account = StorageProblemText(isFull: false, authState: .signedIn(uid: "u", email: nil), deviceName: "iPhone")
        #expect(account.goOn == "Load from my account")
        #expect(account.startFreshNote == nil)

        let full = StorageProblemText(isFull: true, authState: .guestLocal, deviceName: "iPad")
        #expect(full.title == "Your iPad is too full to open your saved shows")
        #expect(full.subtitle.contains("then iPad Storage"))
        #expect(full.goOn == "Just look around")
        #expect(full.startFreshNote == nil)
        #expect(StorageProblemText(isFull: true, authState: .signedIn(uid: "u", email: nil), deviceName: "iPad").goOn
            == "Load from my account")

        func later(_ count: Int, isKept: Bool = true) -> StorageProblemText {
            StorageProblemText(isFull: false, authState: .guestLocal, deviceName: "iPhone", newerShows: count, isKept: isKept)
        }
        #expect(later(2).subtitle == "Nothing has been deleted. The 2 shows you\u{2019}ve saved since then are safe too.")
        #expect(later(1).startFreshNote == "Stops trying to open your earlier shows. You keep the newer one.")
        #expect(later(0).subtitle == "Nothing has been deleted.")
        #expect(!later(2, isKept: false).subtitle.contains("safe"))
        #expect(later(2, isKept: false).startFreshNote?.contains("If a new library can be made, you keep the 2 newer ones.") == true)
        let deletes = StorageProblemText(
            isFull: false, authState: .guestLocal, deviceName: "iPhone", startingFreshDeletesLibrary: true
        )
        #expect(deletes.startFreshNote == "Deletes your earlier shows. Your library starts empty.")
        #expect(StorageProblemText(isFull: true, authState: .signedOut, deviceName: "iPad").goOn == "Continue")

        #expect(StorageQuestion.startFresh(newerShows: 0, isKept: true, deletesLibrary: false).title == "Start with an empty library?")
        #expect(StorageQuestion.startFresh(newerShows: 2, isKept: true, deletesLibrary: false).text.contains(" You keep the 2 newer ones."))
        #expect(StorageQuestion.startFresh(newerShows: 2, isKept: false, deletesLibrary: false).text.contains(" If a new library can be made, you keep"))
        #expect(!StorageQuestion.startFresh(newerShows: 0, isKept: true, deletesLibrary: true).text.contains("won\u{2019}t be deleted"))
        #expect(LibraryStorage.Recovery(newerShows: 2).message
            == "Your earlier shows are back, along with the 2 you saved in the meantime.")
    }
}

private final class BundleMarker {}

enum Damage: CaseIterable {
    /// Something else is in the file.
    case replaced
    /// Cut short.
    case truncated
    /// Opens, but some shows can't be read.
    case pages
    /// Nothing left in the main file, with changes still waiting beside it.
    case emptied

    func apply(to url: URL) throws {
        switch self {
        case .replaced:
            try Data(repeating: 0x41, count: 40_000).write(to: url)
        case .emptied:
            try Data().write(to: url)
        case .truncated:
            let data = try Data(contentsOf: url)
            try data.prefix(data.count / 3).write(to: url)
        case .pages:
            var data = try Data(contentsOf: url)
            let shows = try #require(data.range(of: Data("Show 1".utf8)))
            let page = shows.lowerBound / 4096 * 4096
            data.replaceSubrange(page..<page + 4096, with: Data(repeating: 0xA5, count: 4096))
            try data.write(to: url)
        }
    }
}

/// One device's files and settings, with faults to switch on.
@MainActor
private final class Device {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("LibraryStorageTests-\(UUID().uuidString)", isDirectory: true)
    let defaults = ProfileTestSupport.isolatedDefaults()
    var failsToOpen: Set<String> = []
    var failsNextOpen: String?
    var opensReadOnly: Set<String> = []
    var failsInMemory = false
    var failsToMove: String?
    var cantSave = false
    var isFull = false
    var isUnlocked = true
    var isSignedIn = false

    var library: URL { directory.appendingPathComponent("default.store") }
    var newerShows: URL { directory.appendingPathComponent("newer-shows.store") }
    var accountsToRemove: [String]? { defaults.stringArray(forKey: "library.accountsToRemove") }
    var startedAfterDeletions: [Int]? { defaults.array(forKey: "library.startedAfterDeletions") as? [Int] }

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func launch() -> LibraryStorage {
        var access = LibraryFileAccess(directory: directory, trash: directory.appendingPathComponent("trash"))
        let open = access.open
        access.open = { [unowned self] url in
            guard !failsToOpen.contains(url.lastPathComponent) else { throw CocoaError(.fileReadUnknown) }
            if url.lastPathComponent == failsNextOpen {
                failsNextOpen = nil
                throw CocoaError(.fileReadUnknown)
            }
            guard !opensReadOnly.contains(url.lastPathComponent) else {
                return try ModelContainer(
                    for: TrackedShowEntity.self, RecentSearchEntity.self,
                    configurations: ModelConfiguration(url: url, allowsSave: false)
                )
            }
            return try open(url)
        }
        let openInMemory = access.openInMemory
        access.openInMemory = { [unowned self] in
            guard !failsInMemory else { throw CocoaError(.fileReadUnknown) }
            return try openInMemory()
        }
        access.isFull = { [unowned self] _ in isFull }
        access.isProtectedDataAvailable = { [unowned self] in isUnlocked }
        access.move = { [unowned self] from, to in
            guard from.lastPathComponent != failsToMove else { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.moveItem(at: from, to: to)
        }
        let storage = LibraryStorage(access: access, defaults: defaults)
        storage.isSignedIn = { [unowned self] in isSignedIn }
        storage.start()
        return storage
    }

    func launchReadOnly() -> LibraryStorage {
        opensReadOnly = ["default.store"]
        defer { opensReadOnly = [] }
        return launch()
    }

    /// A closed library with a guest's shows, and two of an account's.
    func saveLibrary(guest: Int, account: String? = nil, wasClosed: Bool = true) throws {
        let source = directory.appendingPathComponent("source-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let original = source.appendingPathComponent("default.store")
        let container = try LibraryFileAccess().open(original)
        for id in 1...guest {
            container.mainContext.insert(Self.row(id, "Show \(id)", scope: "guest"))
        }
        if let account {
            for id in [1, 50] {
                let row = Self.row(id, "Account show \(id)", scope: account)
                row.cloudSyncState = "confirmed"
                container.mainContext.insert(row)
            }
        }
        try container.mainContext.save()
        // Copied while still open, which is what is left when the app is stopped.
        for suffix in ["", "-wal", "-shm"] {
            try FileManager.default.copyItem(atPath: original.path + suffix, toPath: library.path + suffix)
        }
        withExtendedLifetime(container) {}
        guard wasClosed else { return }
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        try #require(sqlite3_open(library.path, &database) == SQLITE_OK)
        try #require(sqlite3_exec(database, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil) == SQLITE_OK)
    }

    func add(
        id: Int, _ name: String, scope: String = "guest", state: String? = nil, to storage: LibraryStorage
    ) throws {
        let context = try #require(storage.container?.mainContext)
        let row = Self.row(id, name, scope: scope)
        row.cloudSyncState = state
        context.insert(row)
        try context.save()
    }

    /// Leaves the files as if the app was closed while it moved the library aside.
    func moveLatestChangesAside() throws -> URL {
        let folder = directory.appendingPathComponent("Earlier libraries/2026-01-01")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for suffix in ["-wal", "-shm"] {
            try FileManager.default.moveItem(
                atPath: library.path + suffix, toPath: folder.appendingPathComponent("default.store").path + suffix
            )
        }
        return folder
    }

    /// Ends an account the way the app does.
    func delete(
        _ uid: String, from storage: LibraryStorage, reason: EndedAccount.Reason = .deleted, isRequestedHere: Bool = true
    ) -> Bool {
        let writer = LibraryWriter(save: { [unowned self] in
            if cantSave { throw CocoaError(.fileWriteUnknown) }
            try $0.save()
        })
        let store = LibraryStore(context: storage.container?.mainContext, writer: writer)
        storage.didOpen = { store.use($0.mainContext, readsAccountFirst: false) }
        return LocalAccountData(
            libraryStorage: storage, libraryStore: store, profileSettingsStore: ProfileTestSupport.makeStore(),
            readinessStore: LibraryReadinessStore(directory: directory.appendingPathComponent("readiness")),
            showDetailSnapshots: ShowDetailSnapshotStore(), defaults: defaults
        ).accountDidEnd(EndedAccount(uid: uid, email: nil, reason: reason, wasRequestedHere: isRequestedHere))
    }

    func rows(in storage: LibraryStorage) throws -> [TrackedShowEntity] {
        try #require(storage.container?.mainContext).fetch(FetchDescriptor<TrackedShowEntity>())
    }

    func names(in storage: LibraryStorage) throws -> [String] {
        try rows(in: storage).map(\.name).sorted()
    }

    func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path)
    }

    /// The main file and its latest changes. The third file is only an index of those.
    func contents(of url: URL) throws -> [Data?] {
        ["", "-wal"].map { FileManager.default.contents(atPath: url.path + $0) }
    }

    func asideFiles() throws -> [String: Data] {
        let parent = directory.appendingPathComponent("Earlier libraries")
        var files: [String: Data] = [:]
        for folder in try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) {
            for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            where file.pathExtension == "store" {
                files[file.lastPathComponent] = try Data(contentsOf: file)
            }
        }
        return files
    }

    /// The main file of every library that was moved aside.
    func asideContents() throws -> [Data] {
        let parent = directory.appendingPathComponent("Earlier libraries")
        return try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil).flatMap { folder in
            try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "store" }.map { try Data(contentsOf: $0) }
        }
    }

    static func show(_ id: Int, _ name: String) -> Show {
        Show(
            id: id, name: name, posterPath: nil, overview: "", genres: [], status: nil,
            lastAirDate: nil, nextEpisodeAirDate: nil, airedEpisodeCount: nil
        )
    }

    private static func row(_ id: Int, _ name: String, scope: String) -> TrackedShowEntity {
        TrackedShowEntity(
            showID: id, scopeID: scope, shelf: .waiting, name: name, posterPath: nil,
            overview: String(repeating: "A made-up show. ", count: 20)
        )
    }
}

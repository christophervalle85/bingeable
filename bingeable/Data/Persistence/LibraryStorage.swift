import Combine
import Foundation
import os
import SQLite3
import SwiftData

/// Opens the file that holds the saved shows, and keeps the app usable when it won't open.
///
/// The library is one file. When it can't be opened or read, nothing in it is changed: the person
/// chooses what to do, and shows saved meanwhile go to a second file. That file is joined with the
/// library as soon as the library opens again.
@MainActor
final class LibraryStorage: ObservableObject {
    /// Why the library isn't open.
    enum Problem: String {
        /// No free space, which stops even a healthy library from opening.
        case full
        /// Anything else: damaged, not readable, or written in a format this version can't open.
        case unreadable
    }

    /// Where shows are read and saved.
    enum Place {
        case library
        /// The second file, used while the library won't open.
        case newerShows
        /// Nowhere: whatever is saved is gone when the app closes.
        case memory
    }

    /// What came back when the library opened again, for a guest.
    struct Recovery: Equatable {
        /// Shows saved while the library was closed.
        let newerShows: Int
        /// Some were saved to the second file, and it wouldn't open.
        var lostNewerShows = false
        /// Whether the library has shows from before. It has none after starting fresh.
        var hasEarlierShows = true
    }

    /// Nil while nothing is open. With no `problem` either, it is too early to tell what is wrong:
    /// the device may not have been unlocked since it started. iOS also says so while the app is
    /// still launching. The library is tried again once the app is active or the device unlocked.
    @Published private(set) var place: Place?
    @Published private(set) var problem: Problem?
    /// Whether the shows here are all of them. The ones saved while the library won't open aren't.
    var isLibraryOpen: Bool { place == .library }
    /// Set when a guest's earlier shows are back, until `dismissRecovery()`.
    @Published private(set) var recovery: Recovery?

    private(set) var container: ModelContainer?
    /// Containers used earlier in this launch. SwiftData stops the app when a row is read after its
    /// container is gone, and a view that is on its way out may still do that.
    private var replacedContainers: [ModelContainer] = []
    /// Called with each newly opened container.
    var didOpen: (ModelContainer) -> Void = { _ in }
    /// Whether an account is signed in, so its shows can be read again from the server.
    var isSignedIn: () -> Bool = { false }

    var isWaitingForUnlock: Bool { place == nil && problem == nil }

    /// Saves to the stores opened here.
    var writer: LibraryWriter {
        LibraryWriter(save: access.save, isDeviceFull: { [access] in access.isFull(access.directory) })
    }

    private static let log = Logger(subsystem: "com.bingeable.library", category: "LibraryStorage")

    private enum Keys {
        static let loadsFromAccount = "library.loadsFromAccount"
        static let accountsToRemove = "library.accountsToRemove"
        static let accountsDeletedHere = "library.accountsDeletedHere"
        static let confirmedRemoval = "library.confirmedRemoval"
        static let endedAccounts = "library.endedAccounts"
        static let startedAfterDeletions = "library.startedAfterDeletions"
    }

    private let access: LibraryFileAccess
    private let defaults: UserDefaults
    private var directory: URL { access.directory }
    private var libraryURL: URL { directory.appendingPathComponent("default.store") }
    private var newerShowsURL: URL { directory.appendingPathComponent("newer-shows.store") }
    /// Files that "Start fresh" moved out of the way, and newer shows that wouldn't open. Only
    /// deleting an account deletes them.
    private var earlierLibrariesURL: URL { directory.appendingPathComponent("Earlier libraries", isDirectory: true) }

    init(access: LibraryFileAccess = LibraryFileAccess(), defaults: UserDefaults = .standard) {
        self.access = access
        self.defaults = defaults
    }

    /// Storage that is already open and has no files, for tests and previews.
    init(open container: ModelContainer, defaults: UserDefaults = .standard) {
        access = LibraryFileAccess(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        self.defaults = defaults
        self.container = container
        place = .library
    }

    // MARK: - Opening

    /// Opens the library at launch, or after the first unlock. If it won't open, someone who has
    /// already chosen to go on without it isn't asked again.
    func start() {
        guard place == nil else { return }
        emptyTrash()
        guard !openLibrary(), problem != nil, !finishConfirmedDeletion() else { return }
        if exists(newerShowsURL), open(newerShowsURL, as: .newerShows) { return }
        if isSignedIn(), defaults.bool(forKey: Keys.loadsFromAccount) {
            loadFromAccount()
        }
    }

    /// Tries the library again, now or from the app while it runs without it.
    @discardableResult
    func tryAgain() -> Bool {
        place == .library || openLibrary() || finishConfirmedDeletion()
    }

    /// The person may be back from making space, or have unlocked the device since.
    func appDidBecomeActive() {
        if isWaitingForUnlock {
            start()
        } else if problem == .full || isDeletionConfirmed {
            tryAgain()
        }
    }

    /// Goes on with the second file. Returns false if that can't be used either.
    @discardableResult
    func continueWithoutLibrary() -> Bool {
        if open(newerShowsURL, as: .newerShows) { return true }
        // One left from before that has gone bad too. It may hold shows, so it is kept.
        guard exists(newerShowsURL), !access.isFull(directory),
              // First, or what an earlier move left behind would no longer be told apart from it.
              (try? putBackInterruptedMoves()) != nil,
              (try? moveAside(newerShowsURL)) != nil else { return false }
        return open(newerShowsURL, as: .newerShows)
    }

    /// Goes on without saving anything.
    @discardableResult
    func continueInMemory() -> Bool {
        do {
            use(try access.openInMemory(), at: .memory)
            return true
        } catch {
            note(error, opening: "memory")
            return false
        }
    }

    /// Goes on with an empty library that the account's shows are then read into. Remembered, so
    /// that a device too full to keep them loads them again at the next launch without asking.
    @discardableResult
    func loadFromAccount() -> Bool {
        defaults.set(true, forKey: Keys.loadsFromAccount)
        return continueWithoutLibrary() || continueInMemory()
    }

    /// Moves the library that won't open out of the way and starts an empty one, which gets the
    /// newer shows. If any of it fails, everything is put back.
    func startFresh() -> Bool {
        guard problem == .unreadable else { return false }
        do {
            // First, or the library would be moved without its latest changes.
            try putBackInterruptedMoves()
            let folder = try moveAside(libraryURL)
            if openLibrary() { return true }
            problem = .unreadable
            removeFiles(of: libraryURL)
            try moveBack(from: folder)
        } catch {
            note(error, opening: "a new library")
        }
        return false
    }

    func dismissRecovery() {
        recovery = nil
    }

    /// Opens the library, reads every show in it, and adds the newer ones.
    @discardableResult
    private func openLibrary() -> Bool {
        do {
            try putBackInterruptedMoves()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard !LibraryFileAccess.wasEmptied(libraryURL) else { throw CocoaError(.fileReadCorruptFile) }
            let library = try access.open(libraryURL)
            // A damaged file can open and still not read.
            let shows = try ModelContext(library).fetch(FetchDescriptor<TrackedShowEntity>())
            let hasEarlierShows = shows.contains { LibraryMerge.isGuest($0) }
            var recovery = try addNewerShows(to: library)
            recovery?.hasEarlierShows = hasEarlierShows
            removeEndedSessions(from: library)
            use(library, at: .library)
            problem = nil
            self.recovery = hasEarlierShows || recovery?.lostNewerShows == true ? recovery : nil
            for key in [Keys.loadsFromAccount, Keys.confirmedRemoval] { defaults.removeObject(forKey: key) }
            // Its shows were added, or it was moved aside.
            removeFiles(of: newerShowsURL)
            if !accountsToRemove.isEmpty {
                try? deleteEarlierLibraries()
                accountsToRemove.forEach(accountRowsWereRemoved)
            }
            return true
        } catch {
            problem = if access.isFull(directory) {
                .full
            } else if !access.isProtectedDataAvailable() {
                // Too early to tell. With the app already running, what was known still holds.
                place == nil ? nil : problem
            } else {
                .unreadable
            }
            note(error, opening: "the library", file: libraryURL)
            return false
        }
    }

    /// Adds what was saved while the library was closed, which can be in the second file, in memory,
    /// or both: someone may have used the file until the device filled up. Nil if there was
    /// nothing to add. Throws, with the newer shows still in place, if they couldn't be saved.
    /// Leaves out what accounts that have ended may no longer have here.
    private func addNewerShows(to library: ModelContainer) throws -> Recovery? {
        try removeDeletedAccounts(from: library)
        var stores: [ModelContainer] = []
        var lostNewerShows = false
        if place != .newerShows, exists(newerShowsURL) {
            do {
                let newer = try access.open(newerShowsURL)
                _ = try ModelContext(newer).fetch(FetchDescriptor<TrackedShowEntity>())
                stores.append(newer)
            } catch {
                note(error, opening: "the newer shows", file: newerShowsURL)
                guard !access.isFull(directory) else { throw error }
                try moveAside(newerShowsURL)
                lostNewerShows = true
            }
        }
        // Last, because what is in use now is newest.
        if place != nil, let container { stores.append(container) }
        guard !stores.isEmpty || lostNewerShows else { return nil }
        var added: Set<Int> = []
        for store in stores {
            added.formUnion(try LibraryMerge.add(store.mainContext, to: library.mainContext) {
                LibraryMerge.isRow($0, ofAccounts: accountsToRemove)
                    || LibraryMerge.isRow($0, ofAccounts: endedAccounts, onlyConfirmed: true)
            })
        }
        return Recovery(newerShows: added.count, lostNewerShows: lostNewerShows)
    }

    private func removeDeletedAccounts(from container: ModelContainer) throws {
        try LibraryMerge.removeRows(
            ofDeletedAccounts: accountsToRemove, requestedHere: accountsDeletedHere, from: container.mainContext
        )
    }

    /// If it can't be saved, it is done the next time. The library is fine without it: an
    /// account's shows are only shown to that account.
    private func removeEndedSessions(from library: ModelContainer) {
        do {
            try LibraryMerge.removeRows(ofAccounts: endedAccounts, onlyConfirmed: true, from: library.mainContext)
            endedAccounts = []
        } catch {
            note(error, opening: "shows to remove")
        }
    }

    @discardableResult
    private func open(_ url: URL, as place: Place) -> Bool {
        // Changes that a cut-off move left behind may still be put beside it.
        let isNew = !Self.files(of: url).contains(where: exists) && interruptedMoves().isEmpty
        do {
            let container = try access.open(url)
            _ = try ModelContext(container).fetch(FetchDescriptor<TrackedShowEntity>())
            do {
                try removeDeletedAccounts(from: container)
            } catch {
                // The file opens, so it is used. These rows are left out when the library gets the rest.
                note(error, opening: "shows to remove")
            }
            noteInUse(url, isNew: isNew)
            use(container, at: place)
            return true
        } catch {
            note(error, opening: "the newer shows", file: url)
            return false
        }
    }

    private func use(_ container: ModelContainer, at place: Place) {
        if let previous = self.container { replacedContainers.append(previous) }
        self.container = container
        self.place = place
        didOpen(container)
    }

    // MARK: - Account deletion

    /// What deleting an account does to a library that isn't open, for the question asked first.
    enum DeletionEffect {
        /// It goes as a whole: an account's shows in it can't be told apart from a guest's.
        case deletesUnopenedLibrary
        /// It only needs space, so it stays, and the account's shows are removed once it opens.
        case waitsForSpace
    }

    var deletionEffects: [DeletionEffect] {
        var effects: [DeletionEffect] = []
        if problem == .unreadable || hasEarlierLibraries { effects.append(.deletesUnopenedLibrary) }
        if problem == .full { effects.append(.waitsForSpace) }
        return effects
    }

    private var hasEarlierLibraries: Bool {
        exists(earlierLibrariesURL) && (try? FileManager.default.contentsOfDirectory(atPath: earlierLibrariesURL.path))?.isEmpty != true
    }

    /// Deleted accounts that may still have shows in a library that isn't open. They are removed
    /// before that library is used again. Kept across launches.
    private var accountsToRemove: [String] {
        get { defaults.stringArray(forKey: Keys.accountsToRemove) ?? [] }
        set { defaults.set(newValue.isEmpty ? nil : newValue, forKey: Keys.accountsToRemove) }
    }

    /// Those of them that were deleted from this device.
    private var accountsDeletedHere: [String] {
        get { defaults.stringArray(forKey: Keys.accountsDeletedHere) ?? [] }
        set { defaults.set(newValue.isEmpty ? nil : newValue, forKey: Keys.accountsDeletedHere) }
    }

    /// The file numbers of stores that were started after every account in `accountsToRemove` was
    /// deleted, so they can't have those accounts' shows even if they no longer open. A file keeps
    /// its number when it is moved, whatever the clock says, and a copy, such as one restored from
    /// a backup, gets another. Anything not listed counts as uncertain.
    private var startedAfterDeletions: [Int] {
        get { defaults.array(forKey: Keys.startedAfterDeletions) as? [Int] ?? [] }
        set { defaults.set(newValue.isEmpty ? nil : newValue, forKey: Keys.startedAfterDeletions) }
    }

    /// The account in use, or the guest's scope.
    private var activeUID: String?

    /// Accounts whose removal was finished since the app was opened.
    private var removedAccounts: Set<String> = []

    private func noteInUse(_ url: URL, isNew: Bool) {
        let removed = accountsToRemove
        if let activeUID, removed.contains(activeUID) {
            // A deleted account that is somehow still in use can save shows to any file.
            startedAfterDeletions = []
        } else if isNew, !removed.isEmpty, let number = Self.fileNumber(of: url) {
            startedAfterDeletions.append(number)
        }
    }

    /// Accounts whose session ended while they may still have shows here that the account has too.
    private var endedAccounts: [String] {
        get { defaults.stringArray(forKey: Keys.endedAccounts) ?? [] }
        set { defaults.set(newValue.isEmpty ? nil : newValue, forKey: Keys.endedAccounts) }
    }

    /// Whether the library that won't open may hold a deleted account's shows, so "Start fresh"
    /// can't keep the file.
    var startingFreshDeletesLibrary: Bool { !accountsToRemove.isEmpty }

    /// The person was shown `deletionEffects` and went on with deleting the account.
    func confirmAccountDeletion(uid: String) {
        defaults.set(problem == .unreadable ? uid : nil, forKey: Keys.confirmedRemoval)
    }

    /// The account they were asked about wasn't deleted, so their answer no longer counts.
    func withdrawAccountDeletion() {
        defaults.removeObject(forKey: Keys.confirmedRemoval)
    }

    /// Call it before removing the account's shows from the store in use.
    func accountWasDeleted(uid: String, wasRequestedHere: Bool) {
        // An answer left from an earlier try doesn't cover a deletion made somewhere else, and an
        // open library only loses the account's shows.
        if !wasRequestedHere || place == .library { withdrawAccountDeletion() }
        // Told again, after everything of it was removed. Nothing here was used by it since.
        guard !removedAccounts.contains(uid) else { return }
        // First, for the same reason as below.
        if wasRequestedHere, !accountsDeletedHere.contains(uid) { accountsDeletedHere.append(uid) }
        if !accountsToRemove.contains(uid) {
            // Every file so far was started before this deletion. First, so that being cut off
            // here can't leave one listed.
            startedAfterDeletions = []
            accountsToRemove.append(uid)
        }
        do {
            // Unless one is part of the library, left by a move that was cut off.
            try putBackInterruptedMoves()
            // Nothing opens these any more, so this is the only way to remove its shows from them.
            try deleteEarlierLibraries()
        } catch {
            note(error, opening: "files to delete")
        }
        if isDeletionConfirmed { tryAgain() }
    }

    /// Whether someone was told that deleting their account takes the library that won't open with
    /// it, and that account is now gone.
    private var isDeletionConfirmed: Bool {
        defaults.string(forKey: Keys.confirmedRemoval).map(accountsToRemove.contains) == true
    }

    /// Deletes the library that has just failed to open, if that was confirmed. Otherwise it stays,
    /// as when the account was deleted on another device: it may hold a guest's shows, and the
    /// account's are removed if it ever opens. Also called at launch, in case the app was closed
    /// first, or it was too early to tell what was wrong.
    @discardableResult
    private func finishConfirmedDeletion() -> Bool {
        guard isDeletionConfirmed, problem == .unreadable, access.isProtectedDataAvailable() else { return false }
        do {
            try moveAside(libraryURL)
            try deleteEarlierLibraries()
        } catch {
            note(error, opening: "files to delete")
            return false
        }
        defaults.removeObject(forKey: Keys.confirmedRemoval)
        return openLibrary()
    }

    /// An account's session ended without the person signing out. The shows its account already has
    /// leave the store in use, and any that are still here leave when the library next opens.
    func accountSessionEnded(uid: String) {
        if !endedAccounts.contains(uid) { endedAccounts.append(uid) }
    }

    /// They are gone from the store in use, which is all there is if that is the library.
    func endedSessionRowsWereRemoved(uid: String) {
        guard place == .library else { return }
        endedAccounts.removeAll { $0 == uid }
    }

    /// If its session had ended, its shows may stay after all.
    func accountDidSignIn(uid: String) {
        activeUID = uid
        removedAccounts.remove(uid)
        // As in `noteInUse`.
        if accountsToRemove.contains(uid) { startedAfterDeletions = [] }
        if endedAccounts.contains(uid) { endedAccounts.removeAll { $0 == uid } }
    }

    /// The account's shows are gone from the store in use. It is done with once that is the
    /// library and no other file may have them.
    func accountRowsWereRemoved(uid: String) {
        guard place == .library, !exists(newerShowsURL), (try? earlierLibrariesToDelete().isEmpty) == true else { return }
        accountsToRemove.removeAll { $0 == uid }
        accountsDeletedHere.removeAll { $0 == uid }
        if uid != activeUID { removedAccounts.insert(uid) }
        if accountsToRemove.isEmpty { startedAfterDeletions = [] }
    }

    // MARK: - Files

    /// SQLite's files for one store. The main file comes last: a move that is cut off then leaves
    /// a folder without one, which is how `putBackInterruptedMoves()` recognizes it.
    private static func files(of url: URL) -> [URL] {
        ["-wal", "-shm", ""].map { URL(fileURLWithPath: url.path + $0) }
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private static func fileNumber(of url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.systemFileNumber] as? Int
    }

    @discardableResult
    private func moveAside(_ url: URL) throws -> URL {
        let time = Date.now.formatted(.iso8601.timeSeparator(.omitted))
        let folder = earlierLibrariesURL.appendingPathComponent("\(time) \(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            for file in Self.files(of: url) where exists(file) {
                try access.move(file, folder.appendingPathComponent(file.lastPathComponent))
            }
        } catch {
            try moveBack(from: folder)
            throw error
        }
        return folder
    }

    /// Never replaces a file. The main file goes first, so that `putBackInterruptedMoves()` can
    /// finish this too.
    private func moveBack(from folder: URL) throws {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        for file in files.sorted(by: { $0.lastPathComponent.count < $1.lastPathComponent.count }) {
            try access.move(file, directory.appendingPathComponent(file.lastPathComponent))
        }
        try FileManager.default.removeItem(at: folder)
        // Only if it was the last one.
        if try FileManager.default.contentsOfDirectory(atPath: earlierLibrariesURL.path).isEmpty {
            try FileManager.default.removeItem(at: earlierLibrariesURL)
        }
    }

    /// The app was closed while it moved a library aside: its main file is still in place, and the
    /// rest, which can hold the latest changes, belongs beside it. Throws if it can't be put back,
    /// because the library would then open without those changes.
    private func putBackInterruptedMoves() throws {
        for folder in interruptedMoves() { try moveBack(from: folder) }
    }

    private func interruptedMoves() -> [URL] {
        let folders = try? FileManager.default.contentsOfDirectory(at: earlierLibrariesURL, includingPropertiesForKeys: nil)
        return (folders ?? []).filter { folder in
            let files = try? FileManager.default.contentsOfDirectory(atPath: folder.path)
            return files?.contains { $0.hasSuffix(".store") } == false
        }
    }

    /// Those that may have a deleted account's shows: all but the ones known to be started later.
    private func earlierLibrariesToDelete() throws -> [URL] {
        guard exists(earlierLibrariesURL) else { return [] }
        let isStartedLater = Set(startedAfterDeletions).contains
        return try FileManager.default.contentsOfDirectory(at: earlierLibrariesURL, includingPropertiesForKeys: nil).filter { folder in
            let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            guard let store = files?.first(where: { $0.pathExtension == "store" }) else { return true }
            return Self.fileNumber(of: store).map(isStartedLater) != true
        }
    }

    /// Each leaves Application Support in one step, so that a deletion that is cut off can't be
    /// taken for an interrupted move. One that can't be deleted doesn't keep the others.
    private func deleteEarlierLibraries() throws {
        guard exists(earlierLibrariesURL) else { return }
        defer { emptyTrash() }
        try FileManager.default.createDirectory(at: access.trash, withIntermediateDirectories: true)
        var failure: Error?
        for folder in try earlierLibrariesToDelete() {
            do {
                try access.move(folder, access.trash.appendingPathComponent(UUID().uuidString))
            } catch {
                failure = failure ?? error
            }
        }
        if let failure { throw failure }
        if try FileManager.default.contentsOfDirectory(atPath: earlierLibrariesURL.path).isEmpty {
            try FileManager.default.removeItem(at: earlierLibrariesURL)
        }
    }

    /// Also at each launch, for a deletion that was cut off.
    private func emptyTrash() {
        guard exists(access.trash) else { return }
        do {
            try FileManager.default.removeItem(at: access.trash)
        } catch {
            note(error, opening: "files to delete")
        }
    }

    private func removeFiles(of url: URL) {
        // The main file first: without it the others mean nothing.
        for file in Self.files(of: url).reversed() where exists(file) {
            do {
                try FileManager.default.removeItem(at: file)
            } catch {
                note(error, opening: "a file to delete")
            }
        }
    }

    // MARK: - Logging

    /// Records what failed, and nothing about the shows, the account or where files are. SwiftData
    /// reports every failure as the same error, so SQLite is asked about the file too.
    private func note(_ error: Error, opening what: StaticString, file: URL? = nil) {
        let error = error as NSError
        let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError
        let sqlite = file.flatMap(LibraryFileAccess.sqliteResult(for:)).map(String.init) ?? "none"
        let kind = problem?.rawValue ?? (place == nil ? "not known yet" : "none")
        Self.log.error("""
            Couldn't open \(what, privacy: .public): problem \(kind, privacy: .public), \
            error \(error.domain, privacy: .public) \(error.code), \
            cause \(cause?.domain ?? "none", privacy: .public) \(cause?.code ?? 0), \
            SQLite \(sqlite, privacy: .public)
            """)
    }
}

/// What `LibraryStorage` needs from the device. Tests replace parts of it.
nonisolated struct LibraryFileAccess {
    var directory = URL.applicationSupportDirectory
    /// Where files go to be deleted.
    var trash = FileManager.default.temporaryDirectory.appendingPathComponent("Deleted libraries", isDirectory: true)
    var open: @MainActor (URL) throws -> ModelContainer = {
        try ModelContainer(for: TrackedShowEntity.self, RecentSearchEntity.self, configurations: ModelConfiguration(url: $0))
    }
    var openInMemory: @MainActor () throws -> ModelContainer = {
        try ModelContainer(
            for: TrackedShowEntity.self, RecentSearchEntity.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
    }
    /// Saves a change made in the app.
    var save: (ModelContext) throws -> Void = { try $0.save() }
    var isFull: (URL) -> Bool = Self.hasNoSpace(in:)
    var isProtectedDataAvailable: @MainActor () -> Bool = SessionManager.deviceProtectedDataAvailable
    var move: (URL, URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: $1) }

    /// Whether there is no room for a small file. Writing one needs no access to the device's
    /// storage figures.
    static func hasNoSpace(in directory: URL) -> Bool {
        let file = directory.appendingPathComponent("space-check")
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            try Data(count: 1_048_576).write(to: file)
            return false
        } catch {
            return (error as? CocoaError)?.code == .fileWriteOutOfSpace
        }
    }

    /// Whether a store's main file is empty while changes are still waiting to be written to it.
    /// Opening it would make a new, empty store and drop those changes, with no error.
    static func wasEmptied(_ url: URL) -> Bool {
        func size(_ path: String) -> Int? {
            (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int
        }
        return size(url.path) == 0 && size(url.path + "-wal") ?? 0 > 0
    }

    /// What SQLite says about a store's main file, without changing any of its files: 0 if it is
    /// sound, 11 if it is damaged, 14 if it can't be opened, 26 if it isn't a database. A sound file
    /// that still won't open has a format this version doesn't know. Nil if there is no file.
    static func sqliteResult(for url: URL) -> Int32? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(
            url.absoluteString + "?immutable=1", &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil
        ) == SQLITE_OK else {
            return sqlite3_errcode(database)
        }
        var check: OpaquePointer?
        defer { sqlite3_finalize(check) }
        guard sqlite3_prepare_v2(database, "PRAGMA quick_check(1)", -1, &check, nil) == SQLITE_OK,
              sqlite3_step(check) == SQLITE_ROW, let answer = sqlite3_column_text(check, 0) else {
            return sqlite3_errcode(database)
        }
        return String(cString: answer) == "ok" ? SQLITE_OK : SQLITE_CORRUPT
    }
}

import Foundation
import Combine
import SwiftData

nonisolated extension Date {
    // Firebase converts Date through Unix seconds and stores whole microseconds.
    // Keep the local value when a server echo differs only by that conversion.
    func preservingPrecision(of local: Date) -> Date {
        let original = local.timeIntervalSince1970
        let seconds = original.rounded(.down)
        let micros = ((original - seconds) * 1_000_000).rounded(.down)
        let cloudSeconds = timeIntervalSince1970
        return cloudSeconds == original || cloudSeconds == seconds + micros / 1_000_000 ? local : self
    }
}

private extension TrackedShow {
    func preservingDates(of local: TrackedShow) -> TrackedShow {
        var row = self
        row.addedAt = addedAt.preservingPrecision(of: local.addedAt)
        row.updatedAt = updatedAt.preservingPrecision(of: local.updatedAt)
        return row
    }
}

@MainActor
final class LibraryStore: ObservableObject {
    static let guestScopeID = "guest"

    @Published private(set) var items: [TrackedShowEntity] = []
    @Published private(set) var activeScopeID: String = guestScopeID

    /// Set while the account's shows are being read into a library that starts without them (see
    /// `use`), until they have been read. Also set, for any library, while they can't be saved here.
    enum AccountLoad: Equatable {
        case loading
        /// The account couldn't be reached. It is tried again.
        case unavailable
        /// The account's shows were read, but saving them on this device failed.
        case notSaved(isDeviceFull: Bool)
    }

    @Published private(set) var accountLoad: AccountLoad?

    /// A change the person made that couldn't be saved on this device, and so didn't happen: not
    /// here, and not in their account either.
    struct FailedChange: Equatable, Identifiable {
        enum Kind { case save, move, remove, addGuestShows, deleteGuestShows }

        let id = UUID()
        let kind: Kind
        let isDeviceFull: Bool
    }

    /// The last one, until it is dismissed or another change is made.
    @Published private(set) var failedChange: FailedChange?

    // Nil belongs to rows saved by older builds, before sync acknowledgements
    // were persisted. Preserve those rows on their first successful sync.
    enum SyncState: String {
        case confirmed, pendingCreate, pendingEdit, pendingRemoval
        /// Saved without an account and added to this one since, which as far as is known here has
        /// never had it. If the account turns out to have the show, its own copy stays, whichever
        /// is newer. If the account is gone first, the show is a guest's again.
        case pendingAdd
        /// One of those, removed before it was sent. Saved again, it is what it was.
        case pendingAddRemoval

        var isRemoval: Bool { self == .pendingRemoval || self == .pendingAddRemoval }
    }

    /// Shows saved without an account, for the signed-in account to add or delete.
    struct GuestShows: Identifiable {
        let id = UUID()
        /// The account that is asked about them.
        let accountScopeID: String
        /// Each show once, even if it has several rows.
        let count: Int
        fileprivate let rowIDs: Set<PersistentIdentifier>
    }

    /// Runs right after a guest's shows were added to an account or deleted, with the ones that were
    /// added.
    var didClearGuestShows: ((_ added: Set<Int>) -> Void)?
    /// Whether the signed-in account was asked about the guest's shows since it signed in or the
    /// app was opened.
    @Published private(set) var hasAskedAboutGuestShows = false
    /// The last answer couldn't be saved, and the person was told when the question comes again.
    private var couldNotClearGuestShows = false
    private var wasInBackground = false

    private var storedItems: [TrackedShowEntity] = []
    /// Whose shows `storedItems` are. Nil before any were read.
    private var storedScopeID: String?
    /// Nil until storage opens.
    private var context: ModelContext?
    /// Whether to read the account's shows before sending any change to them.
    private var readsAccountFirst: Bool
    private var accountLoadTimeout: Task<Void, Never>?
    private var accountLoadRetry: Task<Void, Never>?
    private let sleep: @Sendable (Duration) async throws -> Void
    private let writer: LibraryWriter
    /// Set when something from the account couldn't be saved here. Nothing is sent until saving
    /// works again: every send would end the same way. The account is then read again, for what
    /// was missed.
    @Published private var isSyncOnHold = false
    private var syncService: (any LibrarySyncServicing)?
    private var syncTask: Task<Void, Never>?
    private var bootstrapTask: Task<Void, Never>?
    private var observation: LibraryObservation?
    private var visibleSources: Set<UUID> = []
    private var session = UUID()
    private var reader = UUID()
    /// Whether the active account's shows were read from the server since it became active.
    @Published private var hasRestoredSession = false
    @Published private var pausedScopeID: String?

    // A listener can deliver a newer server edit while a transaction is suspended.
    // Retain only that show's observations for the lifetime of its transaction.
    private struct ObservedWrite {
        let showID: Int
        var present: TrackedShow?
        var removed: TrackedShow?
        var sawAbsence = false

        mutating func observe(_ show: TrackedShow?) {
            if let show {
                present = show
                removed = nil
            } else {
                sawAbsence = true
                if let present { removed = present }
                self.present = nil
            }
        }

        func resolve(_ result: TrackedShow?, mutationDate: Date) -> TrackedShow? {
            // A device can explicitly re-save a deleted show with an older clock.
            if result == nil, sawAbsence, let present { return present }
            if let present, present.updatedAt > (result?.updatedAt ?? mutationDate) { return present }
            if let removed, let result,
               removed.updatedAt.preservingPrecision(of: result.updatedAt) >= result.updatedAt {
                return nil
            }
            return result
        }
    }

    private var observedWrite: ObservedWrite?

    /// How long the account may take to answer before the Library says it hasn't loaded.
    static let accountLoadLimit: Duration = .seconds(10)
    static let accountLoadRetryDelay: Duration = .seconds(30)

    init(
        context: ModelContext?, readsAccountFirst: Bool = false, writer: LibraryWriter? = nil,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.context = context
        self.readsAccountFirst = readsAccountFirst
        self.sleep = sleep
        self.writer = writer ?? LibraryWriter()
        refresh()
    }

    deinit {
        syncTask?.cancel()
        bootstrapTask?.cancel()
        accountLoadTimeout?.cancel()
        accountLoadRetry?.cancel()
    }

    /// Goes on with another store. With `readsAccountFirst`, that store may lack shows the account
    /// has: nothing is sent before they have been read, and a show saved before that keeps the
    /// shelf it has in the account.
    func use(_ context: ModelContext, readsAccountFirst: Bool) {
        self.context = context
        self.readsAccountFirst = readsAccountFirst
        storedScopeID = nil
        failedChange = nil
        refresh()
        restartSession()
    }

    /// Whether the account's shows are still missing here.
    var isMissingAccountShows: Bool {
        accountLoad != nil && !storedItems.contains { $0.cloudSyncState == SyncState.confirmed.rawValue }
    }

    /// Reads the account's shows again after they couldn't be loaded, and sends again what couldn't
    /// be sent.
    func retryAccountLoad() {
        guard accountLoad == .unavailable else { return enqueueSync() }
        stopReading()
        startReader()
    }

    func configure(syncService: any LibrarySyncServicing) {
        self.syncService = syncService
        restartSession()
    }

    func setActiveScope(_ scopeID: String) {
        let normalized = Self.normalizeScopeID(scopeID)
        guard normalized != activeScopeID else {
            return
        }

        activeScopeID = normalized
        failedChange = nil
        hasAskedAboutGuestShows = false
        couldNotClearGuestShows = false
        // The Library may have gone from the screen with the last account, without being left.
        libraryOpenedAt = nil
        refresh()
        restartSession()
    }

    func setLiveLibraryVisible(_ visible: Bool, for source: UUID) {
        let wasVisible = !visibleSources.isEmpty
        if visible {
            visibleSources.insert(source)
        } else {
            visibleSources.remove(source)
        }
        let isVisible = !visibleSources.isEmpty
        guard wasVisible != isVisible else { return }
        stopReading()
        if isVisible || !hasRestoredSession { startReader() }
    }

    /// Reads `scopeID`'s cloud library again after its sign-in was renewed, since Firestore may
    /// have closed the listener. Keeps the rows, unsent edits and any write in progress. Does
    /// nothing if another scope is active.
    func reconnect(scopeID: String) {
        guard Self.normalizeScopeID(scopeID) == activeScopeID else { return }
        stopReading()
        startReader()
    }

    private func restartSession() {
        session = UUID()
        hasRestoredSession = false
        isSyncOnHold = false
        accountLoad = nil
        syncTask?.cancel()
        syncTask = nil
        observedWrite = nil
        stopReading()
        startReader()
    }

    private func stopReading() {
        reader = UUID()
        observation?.cancel()
        observation = nil
        bootstrapTask?.cancel()
        bootstrapTask = nil
        accountLoadTimeout?.cancel()
        accountLoadRetry?.cancel()
    }

    private func startReader() {
        let scope = activeScopeID
        guard context != nil, shouldSync(scopeID: scope), let syncService else {
            accountLoad = nil
            return
        }
        let reader = self.reader
        accountLoadDidStart()
        if visibleSources.isEmpty {
            // A window may leave before its first confirmed snapshot, with a
            // write already in flight. Start the fallback read after that write.
            let writes = syncTask
            bootstrapTask = Task { [weak self] in
                await writes?.value
                guard !Task.isCancelled else { return }
                do {
                    let rows = try await syncService.fetchLibrary(for: scope)
                    guard let self, self.reader == reader else { return }
                    self.reconcile(remote: rows, scope: scope)
                } catch {
                    guard let self, self.reader == reader else { return }
                    NSLog("Unable to fetch the cloud library: %@", error.localizedDescription)
                    self.accountLoadDidFail()
                }
                self?.bootstrapTask = nil
                self?.enqueueSync()
            }
            return
        }

        do {
            observation = try syncService.observeLibrary(for: scope) { [weak self] result in
                guard let self, self.reader == reader else { return }
                switch result {
                case let .success(snapshot):
                    guard snapshot.isServerConfirmed else { return }
                    self.reconcile(remote: snapshot.shows, scope: scope)
                    self.enqueueSync()
                case let .failure(error):
                    NSLog("Unable to observe the cloud library: %@", error.localizedDescription)
                    self.accountLoadDidFail()
                }
            }
        } catch {
            NSLog("Unable to attach the cloud library listener: %@", error.localizedDescription)
            accountLoadDidFail()
        }
        enqueueSync()
    }

    private func accountLoadDidStart() {
        guard readsAccountFirst, !hasRestoredSession else {
            // What couldn't be saved is still missing until this read has worked.
            if case .notSaved = accountLoad { return }
            accountLoad = nil
            return
        }
        accountLoad = .loading
        accountLoadTimeout = Task { [weak self, sleep] in
            guard (try? await sleep(Self.accountLoadLimit)) != nil, !Task.isCancelled else { return }
            self?.accountLoadDidFail()
        }
    }

    /// An open Library keeps listening by itself. Otherwise the account is read again from time to time.
    private func accountLoadDidFail() {
        guard accountLoad == .loading else { return }
        accountLoadTimeout?.cancel()
        accountLoad = .unavailable
        accountLoadRetry = Task { [weak self, sleep] in
            guard (try? await sleep(Self.accountLoadRetryDelay)) != nil, !Task.isCancelled else { return }
            self?.retryAccountLoad()
        }
    }

    private func accountLoadDidFinish() {
        accountLoadTimeout?.cancel()
        accountLoadRetry?.cancel()
        accountLoad = nil
    }

    func refresh() {
        guard let context else {
            storedItems = []
            storedScopeID = nil
            items = []
            return
        }
        let scopeID = activeScopeID
        let descriptor: FetchDescriptor<TrackedShowEntity>
        if scopeID == Self.guestScopeID {
            descriptor = FetchDescriptor<TrackedShowEntity>(
                predicate: #Predicate<TrackedShowEntity> { entity in
                    entity.scopeID == scopeID || entity.scopeID == ""
                },
                sortBy: [SortDescriptor(\TrackedShowEntity.updatedAt, order: .reverse)]
            )
        } else {
            descriptor = FetchDescriptor<TrackedShowEntity>(
                predicate: #Predicate<TrackedShowEntity> { entity in
                    entity.scopeID == scopeID
                },
                sortBy: [SortDescriptor(\TrackedShowEntity.updatedAt, order: .reverse)]
            )
        }

        do {
            storedItems = try writer.fetch(context, descriptor)
            storedScopeID = scopeID
            migrateLoadedItemsIfNeeded()
            items = storedItems.filter { Self.syncState(of: $0)?.isRemoval != true }
        } catch {
            NSLog("Unable to fetch tracked shows: %@", LibraryWriter.describe(error))
            // On a full device a failed save can be followed by failed reads. The shows are still
            // there, and so are the rows read before.
            guard storedScopeID != scopeID else { return }
            storedItems = []
            storedScopeID = nil
            items = []
        }
    }

    func shelf(for showID: Int) -> LibraryShelf? {
        items.first(where: { $0.showID == showID })?.shelf
    }

    func trackedShow(for showID: Int) -> TrackedShow? {
        items.first(where: { $0.showID == showID }).map(mapTrackedShow(from:))
    }

    func allTrackedShows() -> [TrackedShow] {
        items.map(mapTrackedShow(from:))
    }

    func upsert(show: Show, shelf: LibraryShelf, addedAt: Date = .now) {
        perform(.save) { context in
            upsert(show: show, shelf: shelf, addedAt: addedAt, in: context)
        }
    }

    private func upsert(show: Show, shelf: LibraryShelf, addedAt: Date, in context: ModelContext) {
        let scopeID = activeScopeID

        if let existing = storedItems.first(where: { $0.showID == show.id }) {
            if shouldSync(scopeID: scopeID) {
                if existing.cloudSyncState == SyncState.pendingRemoval.rawValue { existing.addedAt = addedAt }
                markSaved(existing)
            }
            existing.scopeID = scopeID
            existing.scopedShowID = TrackedShowEntity.makeScopedShowID(scopeID: scopeID, showID: show.id)
            existing.shelf = shelf
            existing.name = show.name
            existing.posterPath = show.posterPath
            existing.overview = show.overview
            existing.updatedAt = .now
        } else {
            let entity = TrackedShowEntity(
                showID: show.id,
                scopeID: scopeID,
                shelf: shelf,
                name: show.name,
                posterPath: show.posterPath,
                overview: show.overview,
                addedAt: addedAt
            )
            if shouldSync(scopeID: scopeID) { entity.cloudSyncState = SyncState.pendingCreate.rawValue }
            context.insert(entity)
        }
    }

    func remove(showID: Int) {
        let scopeID = activeScopeID

        guard let existing = items.first(where: { $0.showID == showID }) else {
            return
        }

        // A save made before the account's shows were read is undone here only: the account may have
        // the show already, and nobody asked to remove it there.
        let isUnread = readsAccountFirst && !hasRestoredSession
            && existing.cloudSyncState == SyncState.pendingCreate.rawValue
        perform(.remove) { context in
            if shouldSync(scopeID: scopeID), !isUnread {
                existing.cloudSyncState = (Self.syncState(of: existing) == .pendingAdd
                    ? SyncState.pendingAddRemoval : .pendingRemoval).rawValue
                existing.updatedAt = .now
            } else {
                context.delete(existing)
            }
        }
    }

    /// How soon after removing a show saving it again puts it back as it was.
    static let correctionTime: TimeInterval = 60

    /// When the Library was opened, while it is. Its removed cards stay until it is left, so until
    /// then a show removed since can be put back, however long that takes.
    var libraryOpenedAt: Date?

    /// Saves a show, or removes a saved one. Saving a show again right after removing it, or before
    /// leaving the Library, puts it back as it was, with its shelf and the time it was first saved.
    func toggleSaved(_ show: Show, at time: Date = .now) {
        if let saved = trackedShow(for: show.id) {
            remove(showID: show.id)
            removals[show.id] = Removal(show: saved, scopeID: activeScopeID, time: time)
        } else if let removal = removals[show.id], removal.scopeID == activeScopeID, isCorrection(of: removal, at: time) {
            upsert(show: removal.show.asSeedShow, shelf: removal.show.shelf, addedAt: removal.show.addedAt)
        } else {
            upsert(show: show, shelf: .waiting)
        }
    }

    private func isCorrection(of removal: Removal, at time: Date) -> Bool {
        if let libraryOpenedAt, removal.time >= libraryOpenedAt { return true }
        return abs(time.timeIntervalSince(removal.time)) < Self.correctionTime
    }

    private struct Removal {
        let show: TrackedShow
        let scopeID: String
        let time: Date
    }

    /// The last removal of each show.
    private var removals: [Int: Removal] = [:]

    func move(showID: Int, to shelf: LibraryShelf) {
        let scopeID = activeScopeID

        guard let existing = items.first(where: { $0.showID == showID }) else {
            return
        }

        perform(.move) { _ in
            existing.shelf = shelf
            existing.updatedAt = .now
            if shouldSync(scopeID: scopeID) { markSaved(existing) }
        }
    }

    // MARK: - A guest's shows

    /// Whether a guest's shows can be added to the active account or deleted now. Not before the
    /// account's own shows are known, nor while they can't be saved here or the account may be gone.
    var canClearGuestShows: Bool {
        shouldSync(scopeID: activeScopeID) && hasRestoredSession && accountLoad == nil
            && !isSyncOnHold && pausedScopeID != activeScopeID
    }

    /// The guest's shows, if the account is to be asked about them now. It is asked once, so say so
    /// when the question is on screen.
    func guestShowsToAskAbout() -> GuestShows? {
        guard canClearGuestShows, !hasAskedAboutGuestShows, let context,
              let rows = try? writer.fetch(context, FetchDescriptor<TrackedShowEntity>()).filter(LibraryMerge.isGuest),
              !rows.isEmpty else { return nil }
        return GuestShows(
            accountScopeID: activeScopeID, count: Set(rows.map(\.showID)).count,
            rowIDs: Set(rows.map(\.persistentModelID))
        )
    }

    func guestShowsQuestionWasShown() {
        hasAskedAboutGuestShows = true
    }

    /// The question went away before it was answered, so it is asked again.
    func guestShowsQuestionWasWithdrawn() {
        hasAskedAboutGuestShows = false
    }

    func appDidEnterBackground() {
        wasInBackground = true
    }

    /// Asks again when the app comes back, but only after an answer that couldn't be saved. Someone
    /// who closed the question isn't asked at every return.
    func appDidBecomeActive() {
        if wasInBackground, couldNotClearGuestShows {
            couldNotClearGuestShows = false
            hasAskedAboutGuestShows = false
        }
        wasInBackground = false
    }

    /// Adds the shows the account lacks to it. Its own copy of any other show stays as it is.
    /// Returns whether that worked.
    @discardableResult
    func addGuestShows(_ shows: GuestShows) -> Bool {
        clear(shows, kind: .addGuestShows) { context, guestRows, accountRows in
            var added: Set<Int> = []
            for rows in Dictionary(grouping: guestRows, by: \.showID).values {
                var rows = rows.sorted { $0.updatedAt > $1.updatedAt }
                let newest = rows[0]
                // The account's rules refuse a show that was changed before it was added.
                let updatedAt = max(newest.updatedAt, newest.addedAt)
                if let existing = accountRows[newest.showID] {
                    switch Self.syncState(of: existing) {
                    case .pendingRemoval, .pendingAddRemoval:
                        // The account may still have the copy that was being removed, so this has
                        // to count as newer than the removal, and keeps the save time by which that
                        // copy is recognized. The row is reused: another one with its key would be
                        // merged into it.
                        existing.cloudSyncState = SyncState.pendingAdd.rawValue
                        existing.shelfRawValue = newest.shelfRawValue
                        existing.name = newest.name
                        existing.posterPath = newest.posterPath
                        existing.overview = newest.overview
                        existing.updatedAt = max(updatedAt, existing.updatedAt)
                        added.insert(newest.showID)
                    case .confirmed, .pendingCreate, .pendingEdit, .pendingAdd, nil:
                        // The account may have lost the show, or be gone, since it was last read.
                        // Nobody is to lose it who just chose to add it.
                        existing.cloudSyncState = SyncState.pendingAdd.rawValue
                    }
                } else {
                    rows.removeFirst()
                    newest.scopeID = shows.accountScopeID
                    newest.scopedShowID = TrackedShowEntity.makeScopedShowID(
                        scopeID: shows.accountScopeID, showID: newest.showID
                    )
                    newest.cloudSyncState = SyncState.pendingAdd.rawValue
                    newest.updatedAt = updatedAt
                    added.insert(newest.showID)
                }
                for row in rows { context.delete(row) }
            }
            return added
        }
    }

    func deleteGuestShows(_ shows: GuestShows) {
        _ = clear(shows, kind: .deleteGuestShows) { context, rows, _ in
            for row in rows { context.delete(row) }
            return []
        }
    }

    /// Changes only the rows that were counted, and only while the same account is signed in. If
    /// they aren't the ones that are there now, nothing changes and the question is asked again.
    /// `change` also gets the account's own row for each show, and returns the shows it added.
    private func clear(
        _ shows: GuestShows, kind: FailedChange.Kind,
        _ change: (ModelContext, [TrackedShowEntity], [Int: TrackedShowEntity]) -> Set<Int>
    ) -> Bool {
        guard shows.accountScopeID == activeScopeID, canClearGuestShows else {
            guestShowsQuestionWasWithdrawn()
            return false
        }
        var added: Set<Int>?
        perform(kind) { context in
            let rows = try writer.fetch(context, FetchDescriptor<TrackedShowEntity>())
            let guestRows = rows.filter(LibraryMerge.isGuest)
            guard Set(guestRows.map(\.persistentModelID)) == shows.rowIDs else { return }
            let accountRows = Dictionary(
                rows.filter { $0.scopeID == shows.accountScopeID }.map { ($0.showID, $0) },
                uniquingKeysWith: { $0.updatedAt >= $1.updatedAt ? $0 : $1 }
            )
            added = change(context, guestRows, accountRows)
        }
        couldNotClearGuestShows = failedChange != nil
        guard failedChange == nil else { return false }
        guard let added else {
            guestShowsQuestionWasWithdrawn()
            return false
        }
        didClearGuestShows?(added)
        return true
    }

    func dismissFailedChange() {
        failedChange = nil
    }

    func clearAll() {
        write { context in
            for item in try context.fetch(FetchDescriptor<TrackedShowEntity>()) { context.delete(item) }
        }
    }

    /// Deletes every row of one account, unsent edits included. What was still to be added to an
    /// account that wasn't deleted from this device is a guest's again. Call it once the account is
    /// no longer the active scope. Returns whether they are gone from storage.
    @discardableResult
    func removeAllRows(ofAccount uid: String, wasDeletedHere: Bool) -> Bool {
        removeRows(ofAccount: uid) { context in
            try LibraryMerge.deleteRows(
                ofDeletedAccounts: [uid], requestedHere: wasDeletedHere ? [uid] : [], in: context
            )
        }
    }

    /// Deletes the rows the account's cloud library already has. Unsent edits stay. Returns whether
    /// it worked.
    @discardableResult
    func removeConfirmedRows(ofAccount uid: String) -> Bool {
        removeRows(ofAccount: uid) { context in
            let rows = try context.fetch(FetchDescriptor<TrackedShowEntity>(
                predicate: #Predicate<TrackedShowEntity> { $0.scopeID == uid }
            ))
            for row in rows where row.cloudSyncState == SyncState.confirmed.rawValue { context.delete(row) }
        }
    }

    private func removeRows(ofAccount uid: String, _ change: (ModelContext) throws -> Void) -> Bool {
        // Guest rows, and older rows saved without a scope, belong to no account.
        guard Self.normalizeScopeID(uid) != Self.guestScopeID else { return true }
        return write(change).error == nil
    }

    /// Holds back writes for one scope while its account may be gone, and sends them when it is
    /// released. Nil holds nothing.
    func setUploadsPaused(scopeID: String?) {
        pausedScopeID = scopeID
        enqueueSync()
    }

    private func mapTrackedShow(from entity: TrackedShowEntity) -> TrackedShow {
        TrackedShow(
            id: entity.showID,
            shelf: entity.shelf,
            addedAt: entity.addedAt,
            updatedAt: entity.updatedAt,
            name: entity.name,
            posterPath: entity.posterPath,
            overview: entity.overview
        )
    }

    /// Makes a change the person asked for, and says so if it couldn't be saved.
    private func perform(_ kind: FailedChange.Kind, _ change: (ModelContext) throws -> Void) {
        failedChange = nil
        switch write(change) {
        case let .failed(error):
            failedChange = FailedChange(kind: kind, isDeviceFull: writer.isForLackOfSpace(error))
        case .saved where isSyncOnHold:
            endSyncHold()
        case .saved, .unchanged:
            enqueueSync()
        }
    }

    private enum WriteResult {
        case saved, unchanged
        /// And undone.
        case failed(Error)

        var error: Error? {
            if case let .failed(error) = self { error } else { nil }
        }
    }

    /// Makes a change and saves it, or undoes it.
    @discardableResult
    private func write(_ change: (ModelContext) throws -> Void) -> WriteResult {
        guard let context else { return .failed(CocoaError(.fileNoSuchFile)) }
        // Without the rows that are there, a show would be added over its own row, and an unsent
        // change to it lost.
        if storedScopeID != activeScopeID { refresh() }
        guard storedScopeID == activeScopeID else { return .failed(CocoaError(.fileReadUnknown)) }
        var result = WriteResult.saved
        do {
            guard try writer.write(to: context, { try change(context) }) else { return .unchanged }
        } catch {
            NSLog("Unable to save library changes: %@", LibraryWriter.describe(error))
            result = .failed(error)
        }
        refresh()
        return result
    }

    /// Tries sync again if it is waiting for saving to work, such as when the person may have made
    /// space and come back.
    func retryAfterFailedSave() {
        if isSyncOnHold { endSyncHold() }
    }

    private func endSyncHold() {
        isSyncOnHold = false
        refresh()
        stopReading()
        startReader()
    }

    private func migrateLoadedItemsIfNeeded() {
        guard let context else { return }
        var didMutate = false
        var rows: [TrackedShowEntity] = []
        var showIDs: Set<Int> = []

        for item in storedItems {
            // Newest first. Giving a second row the same key would merge the two, and either
            // could be the one that stays.
            guard showIDs.insert(item.showID).inserted else {
                context.delete(item)
                didMutate = true
                continue
            }
            rows.append(item)
            let normalizedScopeID = Self.normalizeScopeID(item.scopeID)
            if normalizedScopeID != item.scopeID {
                item.scopeID = normalizedScopeID
                didMutate = true
            }

            let expectedScopedID = TrackedShowEntity.makeScopedShowID(scopeID: normalizedScopeID, showID: item.showID)
            if item.scopedShowID != expectedScopedID {
                item.scopedShowID = expectedScopedID
                didMutate = true
            }
        }

        guard didMutate else {
            return
        }

        do {
            try writer.save(context)
            storedItems = rows
        } catch {
            NSLog("Unable to migrate scoped library items: %@", LibraryWriter.describe(error))
            context.rollback()
        }
    }

    static func normalizeScopeID(_ scopeID: String) -> String {
        let trimmed = scopeID.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "signed_out" {
            return guestScopeID
        }
        return trimmed
    }

    private func shouldSync(scopeID: String) -> Bool {
        scopeID != Self.guestScopeID
    }

    private static func syncState(of item: TrackedShowEntity) -> SyncState? {
        item.cloudSyncState.flatMap(SyncState.init(rawValue:))
    }

    /// Notes that a show was saved again or changed.
    private func markSaved(_ item: TrackedShowEntity) {
        let state: SyncState = switch Self.syncState(of: item) {
        // The account may not have the show yet, or not any more.
        case .pendingCreate, .pendingRemoval, nil: .pendingCreate
        case .pendingAdd, .pendingAddRemoval: .pendingAdd
        case .confirmed, .pendingEdit: .pendingEdit
        }
        item.cloudSyncState = state.rawValue
    }

    // Serialize cloud work. Each task observes the latest edits on this device
    // and Firestore applies each mutation transactionally across devices.
    private func enqueueSync() {
        let scope = activeScopeID
        guard shouldSync(scopeID: scope), scope != pausedScopeID, let syncService, bootstrapTask == nil, !isSyncOnHold,
              !readsAccountFirst || hasRestoredSession,
              storedItems.contains(where: needsWrite) else { return }
        let session = self.session
        let previous = syncTask
        syncTask = Task { [weak self] in
            await previous?.value
            guard let self, self.session == session else { return }
            // By show, as the rows of the others can be deleted while one is being sent.
            for showID in self.storedItems.filter(self.needsWrite).map(\.showID) {
                guard self.session == session, scope != self.pausedScopeID, !self.isSyncOnHold, !Task.isCancelled else { return }
                guard let item = self.storedItems.first(where: { $0.showID == showID }), self.needsWrite(item) else { continue }
                do {
                    try await self.flush(item, scope: scope, session: session, service: syncService)
                } catch {
                    guard self.session == session else { return }
                    NSLog("Unable to synchronize show %d: %@", showID, error.localizedDescription)
                }
            }
        }
    }

    private func needsWrite(_ item: TrackedShowEntity) -> Bool {
        item.cloudSyncState != nil && item.cloudSyncState != SyncState.confirmed.rawValue
    }

    private func reconcile(remote: [TrackedShow], scope: String) {
        var byID: [Int: TrackedShow] = [:]
        for show in remote {
            guard show.id > 0, byID.updateValue(show, forKey: show.id) == nil else {
                NSLog("Ignoring a cloud library snapshot with invalid show identifiers.")
                return
            }
        }
        let isFirstRead = readsAccountFirst && !hasRestoredSession
        if let write = observedWrite {
            observedWrite?.observe(byID[write.showID])
        }
        switch write({ apply(remote: &byID, scope: scope, isFirstRead: isFirstRead, in: $0) }) {
        case let .failed(error):
            // Not read again from time to time: that waits for saving to work.
            isSyncOnHold = true
            accountLoadDidFinish()
            accountLoad = .notSaved(isDeviceFull: writer.isForLackOfSpace(error))
            return
        case .saved:
            isSyncOnHold = false
        case .unchanged:
            // Says nothing about whether saving works again.
            break
        }
        if !hasRestoredSession { hasRestoredSession = true }
        accountLoadDidFinish()
    }

    private func apply(remote byID: inout [Int: TrackedShow], scope: String, isFirstRead: Bool, in context: ModelContext) {
        for item in storedItems {
            let local = mapTrackedShow(from: item)
            let other = byID.removeValue(forKey: item.showID)?.preservingDates(of: local)
            if item.cloudSyncState == nil {
                // Legacy records have no acknowledgement history. Upload once
                // if missing; subsequent confirmed absences represent deletes.
                if other.map({ item.updatedAt > $0.updatedAt }) ?? true {
                    item.cloudSyncState = (other == nil ? SyncState.pendingCreate : .pendingEdit).rawValue
                    continue
                }
                item.cloudSyncState = SyncState.confirmed.rawValue
            }
            // This very show, changed here after it was sent. The change is still to be sent.
            let isOwnOlderCopy = other.map { $0.addedAt == local.addedAt && $0.updatedAt < local.updatedAt } ?? false
            if other != nil, item.cloudSyncState == SyncState.pendingAdd.rawValue && !isOwnOlderCopy
                || isFirstRead && item.cloudSyncState == SyncState.pendingCreate.rawValue {
                // Saved without the account, or again only because it hadn't loaded yet. The
                // account's copy counts.
                item.cloudSyncState = SyncState.confirmed.rawValue
            }
            guard item.cloudSyncState == SyncState.confirmed.rawValue else { continue }
            if let other {
                if local != other {
                    applyRemoteTrackedShow(other, scopeID: scope)
                }
            } else {
                context.delete(item)
            }
        }
        for other in byID.values {
            applyRemoteTrackedShow(other, scopeID: scope)
        }
    }

    private func flush(
        _ item: TrackedShowEntity, scope: String, session: UUID, service: any LibrarySyncServicing
    ) async throws {
        let state = item.cloudSyncState
        let show = mapTrackedShow(from: item)
        let mutation: LibraryMutation
        switch state.flatMap(SyncState.init(rawValue:)) {
        case .confirmed: return
        case .pendingRemoval, .pendingAddRemoval: mutation = .remove(id: show.id, date: show.updatedAt)
        case .pendingEdit: mutation = .save(show, createIfMissing: false)
        case .pendingAdd: mutation = .add(show)
        case .pendingCreate, nil: mutation = .save(show, createIfMissing: true)
        }

        observedWrite = ObservedWrite(showID: show.id)
        defer { if self.session == session { observedWrite = nil } }
        let acknowledged = try await service.apply(mutation, for: scope)
        guard self.session == session, let observedWrite,
              let current = storedItems.first(where: { $0.showID == show.id }) else { return }
        guard current.cloudSyncState == state, current.updatedAt == show.updatedAt else {
            // Changed or removed here while it was being added. It did reach the account, so from
            // now on it is one of the account's shows.
            if case .add = mutation, let acknowledged, acknowledged.preservingDates(of: show).addedAt == show.addedAt,
               write({ _ in noteReachedAccount(current) }).error != nil { isSyncOnHold = true }
            return
        }

        let result = observedWrite.resolve(acknowledged, mutationDate: show.updatedAt)
        let written = write { context in
            if let result {
                applyRemoteTrackedShow(result.preservingDates(of: show), scopeID: scope)
            } else {
                context.delete(current)
            }
        }
        if written.error != nil { isSyncOnHold = true }
    }

    private func noteReachedAccount(_ item: TrackedShowEntity) {
        switch Self.syncState(of: item) {
        case .pendingAdd: item.cloudSyncState = SyncState.pendingEdit.rawValue
        case .pendingAddRemoval: item.cloudSyncState = SyncState.pendingRemoval.rawValue
        case .confirmed, .pendingCreate, .pendingEdit, .pendingRemoval, nil: break
        }
    }

    private func applyRemoteTrackedShow(_ trackedShow: TrackedShow, scopeID: String) {
        if let existing = storedItems.first(where: { $0.showID == trackedShow.id }) {
            existing.cloudSyncState = SyncState.confirmed.rawValue
            existing.scopeID = scopeID
            existing.scopedShowID = TrackedShowEntity.makeScopedShowID(scopeID: scopeID, showID: trackedShow.id)
            existing.shelf = trackedShow.shelf
            existing.name = trackedShow.name
            existing.posterPath = trackedShow.posterPath
            existing.overview = trackedShow.overview
            existing.addedAt = trackedShow.addedAt
            existing.updatedAt = trackedShow.updatedAt
        } else {
            let entity = TrackedShowEntity(
                showID: trackedShow.id,
                scopeID: scopeID,
                shelf: trackedShow.shelf,
                name: trackedShow.name,
                posterPath: trackedShow.posterPath,
                overview: trackedShow.overview,
                addedAt: trackedShow.addedAt,
                updatedAt: trackedShow.updatedAt
            )
            entity.cloudSyncState = SyncState.confirmed.rawValue
            context?.insert(entity)
        }
    }
}

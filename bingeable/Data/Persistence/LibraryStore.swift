import Foundation
import Combine
import SwiftData

private extension Date {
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
        enum Kind { case save, move, remove }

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
    }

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
    private var isSyncOnHold = false
    private var syncService: (any LibrarySyncServicing)?
    private var syncTask: Task<Void, Never>?
    private var bootstrapTask: Task<Void, Never>?
    private var observation: LibraryObservation?
    private var visibleSources: Set<UUID> = []
    private var session = UUID()
    private var reader = UUID()
    private var hasRestoredSession = false
    private var pausedScopeID: String?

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

    /// Reads the account's shows again after they couldn't be loaded.
    func retryAccountLoad() {
        guard accountLoad == .unavailable else { return }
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
            items = storedItems.filter { $0.cloudSyncState != SyncState.pendingRemoval.rawValue }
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
                if existing.cloudSyncState == SyncState.pendingRemoval.rawValue {
                    existing.addedAt = addedAt
                    existing.cloudSyncState = SyncState.pendingCreate.rawValue
                } else {
                    markEdited(existing)
                }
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
                existing.cloudSyncState = SyncState.pendingRemoval.rawValue
                existing.updatedAt = .now
            } else {
                context.delete(existing)
            }
        }
    }

    func move(showID: Int, to shelf: LibraryShelf) {
        let scopeID = activeScopeID

        guard let existing = items.first(where: { $0.showID == showID }) else {
            return
        }

        perform(.move) { _ in
            existing.shelf = shelf
            existing.updatedAt = .now
            if shouldSync(scopeID: scopeID) { markEdited(existing) }
        }
    }

    func dismissFailedChange() {
        failedChange = nil
    }

    func clearAll() {
        write { context in
            for item in try context.fetch(FetchDescriptor<TrackedShowEntity>()) { context.delete(item) }
        }
    }

    /// Deletes every row of one account, unsent edits included. Call it once the account is no
    /// longer the active scope. Returns whether they are gone from storage.
    @discardableResult
    func removeAllRows(ofAccount uid: String) -> Bool {
        removeRows(ofAccount: uid) { _ in true }
    }

    /// Deletes the rows the account's cloud library already has. Unsent edits stay. Returns whether
    /// it worked.
    @discardableResult
    func removeConfirmedRows(ofAccount uid: String) -> Bool {
        removeRows(ofAccount: uid) { $0.cloudSyncState == SyncState.confirmed.rawValue }
    }

    @discardableResult
    private func removeRows(ofAccount uid: String, where matches: (TrackedShowEntity) -> Bool) -> Bool {
        // Guest rows, and older rows saved without a scope, belong to no account.
        guard Self.normalizeScopeID(uid) != Self.guestScopeID else { return true }
        return write { context in
            let rows = try context.fetch(FetchDescriptor<TrackedShowEntity>(
                predicate: #Predicate<TrackedShowEntity> { $0.scopeID == uid }
            ))
            for row in rows where matches(row) { context.delete(row) }
        }.error == nil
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
    private func perform(_ kind: FailedChange.Kind, _ change: (ModelContext) -> Void) {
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
        var didMutate = false

        for item in storedItems {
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

        guard let context else { return }
        do {
            try writer.save(context)
            storedItems.sort { $0.updatedAt > $1.updatedAt }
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

    private func markEdited(_ item: TrackedShowEntity) {
        if item.cloudSyncState != SyncState.pendingCreate.rawValue {
            item.cloudSyncState = item.cloudSyncState == nil
                ? SyncState.pendingCreate.rawValue : SyncState.pendingEdit.rawValue
        }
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
            for item in self.storedItems where self.needsWrite(item) {
                guard self.session == session, scope != self.pausedScopeID, !self.isSyncOnHold, !Task.isCancelled else { return }
                do {
                    try await self.flush(item, scope: scope, session: session, service: syncService)
                } catch {
                    guard self.session == session else { return }
                    NSLog("Unable to synchronize show %d: %@", item.showID, error.localizedDescription)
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
        hasRestoredSession = true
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
            if isFirstRead, other != nil, item.cloudSyncState == SyncState.pendingCreate.rawValue {
                // Saved again only because it hadn't loaded yet. The account's copy counts.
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
        case .pendingRemoval: mutation = .remove(id: show.id, date: show.updatedAt)
        case .pendingEdit: mutation = .save(show, createIfMissing: false)
        case .pendingCreate, nil: mutation = .save(show, createIfMissing: true)
        }

        observedWrite = ObservedWrite(showID: show.id)
        defer { if self.session == session { observedWrite = nil } }
        let acknowledged = try await service.apply(mutation, for: scope)
        guard self.session == session, let observedWrite,
              let current = storedItems.first(where: { $0.showID == show.id }),
              current.cloudSyncState == state, current.updatedAt == show.updatedAt else { return }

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

import Foundation
import Combine
import SwiftData

@MainActor
final class LibraryStore: ObservableObject {
    static let guestScopeID = "guest"

    @Published private(set) var items: [TrackedShowEntity] = []
    @Published private(set) var activeScopeID: String = guestScopeID

    // Nil belongs to rows saved by older builds, before sync acknowledgements
    // were persisted. Preserve those rows on their first successful sync.
    private enum SyncState: String {
        case confirmed, pendingCreate, pendingEdit, pendingRemoval
    }

    private var storedItems: [TrackedShowEntity] = []
    private let context: ModelContext
    private var syncService: (any LibrarySyncServicing)?
    private var syncTask: Task<Void, Never>?

    init(context: ModelContext) {
        self.context = context
        refresh()
    }

    deinit {
        syncTask?.cancel()
    }

    func configure(syncService: any LibrarySyncServicing) {
        self.syncService = syncService
        enqueueSync(fetchRemote: true)
    }

    func setActiveScope(_ scopeID: String) {
        let normalized = Self.normalizeScopeID(scopeID)
        guard normalized != activeScopeID else {
            return
        }

        activeScopeID = normalized
        refresh()
        enqueueSync(fetchRemote: true)
    }

    func refresh() {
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
            storedItems = try context.fetch(descriptor)
            migrateLoadedItemsIfNeeded()
            items = storedItems.filter { $0.cloudSyncState != SyncState.pendingRemoval.rawValue }
        } catch {
            NSLog("Unable to fetch tracked shows: \(error.localizedDescription)")
            storedItems = []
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

    func trackedShows(in shelf: LibraryShelf) -> [TrackedShow] {
        items
            .filter { $0.shelf == shelf }
            .map(mapTrackedShow(from:))
    }

    func upsert(show: Show, shelf: LibraryShelf, addedAt: Date = .now) {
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

        saveAndRefresh()
        enqueueSync()
    }

    func remove(showID: Int) {
        let scopeID = activeScopeID

        guard let existing = items.first(where: { $0.showID == showID }) else {
            return
        }

        if shouldSync(scopeID: scopeID) {
            existing.cloudSyncState = SyncState.pendingRemoval.rawValue
            existing.updatedAt = .now
        } else {
            context.delete(existing)
        }
        saveAndRefresh()
        enqueueSync()
    }

    func move(showID: Int, to shelf: LibraryShelf) {
        let scopeID = activeScopeID

        guard let existing = items.first(where: { $0.showID == showID }) else {
            return
        }

        existing.shelf = shelf
        existing.updatedAt = .now
        if shouldSync(scopeID: scopeID) { markEdited(existing) }
        saveAndRefresh()
        enqueueSync()
    }

    func clearAll() {
        let descriptor = FetchDescriptor<TrackedShowEntity>()
        let allItems = (try? context.fetch(descriptor)) ?? []

        for item in allItems {
            context.delete(item)
        }

        saveAndRefresh()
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

    private func saveAndRefresh() {
        do {
            try context.save()
        } catch {
            NSLog("Unable to save library changes: \(error.localizedDescription)")
        }

        refresh()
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

        do {
            try context.save()
            storedItems.sort { $0.updatedAt > $1.updatedAt }
        } catch {
            NSLog("Unable to migrate scoped library items: \(error.localizedDescription)")
        }
    }

    private static func normalizeScopeID(_ scopeID: String) -> String {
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
    private func enqueueSync(fetchRemote: Bool = false) {
        let scope = activeScopeID
        guard shouldSync(scopeID: scope), let syncService else { return }
        let previous = syncTask
        syncTask = Task { [weak self] in
            await previous?.value
            guard let self, self.activeScopeID == scope, !Task.isCancelled else { return }
            do {
                if fetchRemote {
                    let remote = try await syncService.fetchLibrary(for: scope)
                    guard self.activeScopeID == scope, !Task.isCancelled else { return }
                    self.reconcile(remote: remote, scope: scope)
                }
                for item in self.storedItems where item.cloudSyncState != SyncState.confirmed.rawValue {
                    guard self.activeScopeID == scope, !Task.isCancelled else { return }
                    do {
                        try await self.flush(item, scope: scope, service: syncService)
                    } catch {
                        NSLog("Unable to synchronize show %d: %@", item.showID, error.localizedDescription)
                    }
                }
            } catch {
                NSLog("Unable to fetch the cloud library: %@", error.localizedDescription)
            }
        }
    }

    private func reconcile(remote: [TrackedShow], scope: String) {
        var byID = Dictionary(uniqueKeysWithValues: remote.map { ($0.id, $0) })
        for item in storedItems {
            let other = byID.removeValue(forKey: item.showID)
            if item.cloudSyncState == nil {
                // Legacy records have no acknowledgement history. Upload once
                // if missing; subsequent confirmed absences represent deletes.
                if other.map({ item.updatedAt > $0.updatedAt }) ?? true {
                    item.cloudSyncState = (other == nil ? SyncState.pendingCreate : .pendingEdit).rawValue
                    continue
                }
                item.cloudSyncState = SyncState.confirmed.rawValue
            }
            guard item.cloudSyncState == SyncState.confirmed.rawValue else { continue }
            if let other {
                if mapTrackedShow(from: item) != other {
                    applyRemoteTrackedShow(other, scopeID: scope)
                }
            } else {
                context.delete(item)
            }
        }
        for other in byID.values {
            applyRemoteTrackedShow(other, scopeID: scope)
        }
        if context.hasChanges { saveAndRefresh() }
    }

    private func flush(
        _ item: TrackedShowEntity, scope: String, service: any LibrarySyncServicing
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

        let result = try await service.apply(mutation, for: scope)
        guard activeScopeID == scope, let current = storedItems.first(where: { $0.showID == show.id }),
              current.cloudSyncState == state, current.updatedAt == show.updatedAt else { return }

        if let result {
            applyRemoteTrackedShow(result, scopeID: scope)
        } else {
            context.delete(current)
        }
        saveAndRefresh()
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
            context.insert(entity)
        }
    }
}

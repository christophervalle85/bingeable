import Foundation
import SwiftData

/// Adds the shows saved while the library wouldn't open to the library.
@MainActor
enum LibraryMerge {
    /// Saves the library, and returns which of the added shows are a guest's. The newer change
    /// to a show wins. `newer` isn't changed, and its rows that `isLeftOut` matches aren't added.
    @discardableResult
    static func add(
        _ newer: ModelContext, to library: ModelContext, leavingOut isLeftOut: (TrackedShowEntity) -> Bool = { _ in false }
    ) throws -> Set<Int> {
        var rows: [String: TrackedShowEntity] = [:]
        for row in try library.fetch(FetchDescriptor<TrackedShowEntity>()) {
            if let other = rows[key(row)], other.updatedAt >= row.updatedAt { continue }
            rows[key(row)] = row
        }
        let added = try newer.fetch(FetchDescriptor<TrackedShowEntity>()).filter { !isLeftOut($0) }

        // Accounts whose shows were read from the server while the library was closed. What the
        // server no longer had by then was removed since.
        let accountsRead = Set(added.filter(isConfirmed).map(\.scopeID))
        let addedKeys = Set(added.map(key))
        for (key, row) in rows where isConfirmed(row) && accountsRead.contains(row.scopeID) && !addedKeys.contains(key) {
            library.delete(row)
        }

        for row in added {
            guard let existing = rows[key(row)] else {
                library.insert(copy(row))
                continue
            }
            // The account still has it and it was shown here since, so an older removal that was
            // never sent no longer counts.
            let outlivedRemoval = isConfirmed(row) && state(existing) == .pendingRemoval
            guard row.updatedAt > existing.updatedAt || outlivedRemoval else { continue }
            // Saved again only because the account's shows hadn't loaded yet: the shelf it was
            // already on stays. It is still sent, with its old date, so that the account gets it
            // back if it was removed there and keeps its own copy if not.
            if state(row) == .pendingCreate, !accountsRead.contains(row.scopeID),
               state(existing) != .pendingRemoval, state(existing) != .pendingCreate {
                existing.cloudSyncState = LibraryStore.SyncState.pendingCreate.rawValue
                continue
            }
            existing.shelfRawValue = row.shelfRawValue
            existing.name = row.name
            existing.posterPath = row.posterPath
            existing.overview = row.overview
            existing.addedAt = min(existing.addedAt, row.addedAt)
            existing.updatedAt = row.updatedAt
            existing.cloudSyncState = row.cloudSyncState
        }
        // Recent searches are a convenience: they never keep the shows from being added.
        try? addRecentSearches(newer, to: library)
        try library.save()
        return Set(added.filter(isGuest).map(\.showID))
    }

    /// Deletes and saves, or changes nothing. A guest's shows are never removed this way. With
    /// `onlyConfirmed`, changes that were never sent stay.
    static func removeRows(ofAccounts uids: [String], onlyConfirmed: Bool = false, from context: ModelContext) throws {
        guard !uids.isEmpty else { return }
        do {
            for row in try context.fetch(FetchDescriptor<TrackedShowEntity>())
            where isRow(row, ofAccounts: uids, onlyConfirmed: onlyConfirmed) {
                context.delete(row)
            }
            if context.hasChanges { try context.save() }
        } catch {
            context.rollback()
            throw error
        }
    }

    static func isRow(_ row: TrackedShowEntity, ofAccounts uids: [String], onlyConfirmed: Bool = false) -> Bool {
        !isGuest(row) && uids.contains { LibraryStore.normalizeScopeID($0) == row.scopeID } && (!onlyConfirmed || isConfirmed(row))
    }

    static func isGuest(_ row: TrackedShowEntity) -> Bool {
        LibraryStore.normalizeScopeID(row.scopeID) == LibraryStore.guestScopeID
    }

    private static func addRecentSearches(_ newer: ModelContext, to library: ModelContext) throws {
        var rows = try library.fetch(FetchDescriptor<RecentSearchEntity>())
        for search in try newer.fetch(FetchDescriptor<RecentSearchEntity>()) {
            if let existing = rows.first(where: { $0.showID == search.showID }) {
                existing.updatedAt = max(existing.updatedAt, search.updatedAt)
            } else {
                let row = RecentSearchEntity(
                    showID: search.showID, name: search.name, posterPath: search.posterPath,
                    overview: search.overview, updatedAt: search.updatedAt
                )
                library.insert(row)
                rows.append(row)
            }
        }
        for row in rows.sorted(by: { $0.updatedAt > $1.updatedAt }).dropFirst(RecentSearchStore.defaultMaxEntries) {
            library.delete(row)
        }
    }

    /// Older rows can lack their stored key, so it is always worked out.
    private static func key(_ row: TrackedShowEntity) -> String {
        TrackedShowEntity.makeScopedShowID(scopeID: LibraryStore.normalizeScopeID(row.scopeID), showID: row.showID)
    }

    private static func state(_ row: TrackedShowEntity) -> LibraryStore.SyncState? {
        row.cloudSyncState.flatMap(LibraryStore.SyncState.init(rawValue:))
    }

    private static func isConfirmed(_ row: TrackedShowEntity) -> Bool {
        state(row) == .confirmed
    }

    private static func copy(_ row: TrackedShowEntity) -> TrackedShowEntity {
        let copy = TrackedShowEntity(
            showID: row.showID, scopeID: row.scopeID, shelf: row.shelf, name: row.name, posterPath: row.posterPath,
            overview: row.overview, addedAt: row.addedAt, updatedAt: row.updatedAt
        )
        copy.cloudSyncState = row.cloudSyncState
        return copy
    }
}

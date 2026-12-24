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
            let wasRemoved = state(existing)?.isRemoval == true
            let outlivedRemoval = isConfirmed(row) && wasRemoved
            guard row.updatedAt > existing.updatedAt || outlivedRemoval else { continue }
            // Saved again only because the account's shows hadn't loaded yet: the shelf it was
            // already on stays. It is still sent, with its old date, so that the account gets it
            // back if it was removed there and keeps its own copy if not.
            if state(row) == .pendingCreate, !accountsRead.contains(row.scopeID),
               !wasRemoved, state(existing) != .pendingCreate, state(existing) != .pendingAdd {
                existing.cloudSyncState = LibraryStore.SyncState.pendingCreate.rawValue
                continue
            }
            existing.shelfRawValue = row.shelfRawValue
            existing.name = row.name
            existing.posterPath = row.posterPath
            existing.overview = row.overview
            existing.addedAt = min(existing.addedAt, row.addedAt)
            existing.updatedAt = row.updatedAt
            // Saved again before the account had it: still a show that was added to the account.
            let isStillToBeAdded = state(row) == .pendingCreate
                && (state(existing) == .pendingAdd || state(existing) == .pendingAddRemoval)
            existing.cloudSyncState = isStillToBeAdded ? LibraryStore.SyncState.pendingAdd.rawValue : row.cloudSyncState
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
        try save(context) {
            for row in try context.fetch(FetchDescriptor<TrackedShowEntity>())
            where isRow(row, ofAccounts: uids, onlyConfirmed: onlyConfirmed) {
                context.delete(row)
            }
        }
    }

    /// Does what `deleteRows` does and saves, or changes nothing.
    static func removeRows(
        ofDeletedAccounts uids: [String], requestedHere: [String], from context: ModelContext
    ) throws {
        guard !uids.isEmpty else { return }
        try save(context) { try deleteRows(ofDeletedAccounts: uids, requestedHere: requestedHere, in: context) }
    }

    /// Deletes everything of accounts that no longer exist. A show that was still waiting to be added
    /// to one was never in it, so it is a guest's again, unless the account was deleted from this
    /// device: then the person was told that it goes too.
    static func deleteRows(
        ofDeletedAccounts uids: [String], requestedHere: [String], in context: ModelContext
    ) throws {
        let rows = try context.fetch(FetchDescriptor<TrackedShowEntity>())
        var guestShows = Set(rows.filter(isGuest).map(\.showID))
        for row in rows.sorted(by: { $0.updatedAt > $1.updatedAt }) where isRow(row, ofAccounts: uids) {
            // A second row with the same key would be merged into the guest's own.
            if state(row) == .pendingAdd, !isRow(row, ofAccounts: requestedHere), guestShows.insert(row.showID).inserted {
                row.scopeID = LibraryStore.guestScopeID
                row.scopedShowID = key(row)
                row.cloudSyncState = nil
            } else {
                context.delete(row)
            }
        }
    }

    private static func save(_ context: ModelContext, after change: () throws -> Void) throws {
        do {
            try change()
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

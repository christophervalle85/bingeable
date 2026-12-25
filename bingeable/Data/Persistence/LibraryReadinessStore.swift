import CryptoKit
import Foundation
import os
import Synchronization

@MainActor protocol LibraryReadinessPersisting: AnyObject {
    func load(scopeID: String) -> LibraryReadinessSnapshot
    func save(_ snapshot: LibraryReadinessSnapshot, scopeID: String)
    func remove(scopeID: String)
    func removeAll(except activeScopeID: String?)
}

/// Saved Library readiness, one JSON file per user scope in Caches (the data can be refetched).
/// Loads synchronously for the first frame; writes go to one serial background queue.
@MainActor final class LibraryReadinessStore: LibraryReadinessPersisting {
    static let maxFileSize = 2_000_000
    static let maxEntries = 2_000
    /// Fixed messages only: errors here can carry file paths.
    nonisolated static let logger = Logger(subsystem: "com.bingeable.library", category: "LibraryReadiness")

    static var defaultDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return caches.appendingPathComponent("LibraryReadiness", isDirectory: true)
    }

    private let directory: URL
    private let queue = DispatchQueue(label: "LibraryReadinessStore.writes", qos: .utility)
    private let gate = WriteGate()

    init(directory: URL) {
        self.directory = directory
    }

    convenience init() {
        self.init(directory: Self.defaultDirectory)
    }

    /// Empty when there is no file or it can't be used. A file that is corrupt, too large, from
    /// another scope or another version is deleted; one that can't be read right now (for
    /// example while protected data is unavailable) is kept for a later launch.
    func load(scopeID: String) -> LibraryReadinessSnapshot {
        let empty = LibraryReadinessSnapshot(version: LibraryReadinessSnapshot.currentVersion, scopeKey: scopeID, entries: [:])
        let url = fileURL(for: scopeID)
        guard FileManager.default.fileExists(atPath: url.path) else { return empty }

        let data: Data
        do {
            // An unknown size counts as unreadable: the file is kept and nothing is read.
            guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
                Self.logger.notice("Library readiness file size unknown; kept, not read")
                return empty
            }
            guard size <= Self.maxFileSize else {
                discard(scopeID: scopeID)
                return empty
            }
            data = try Data(contentsOf: url)
        } catch {
            Self.logger.notice("Library readiness file unreadable; kept")
            return empty
        }

        guard let snapshot = try? JSONDecoder().decode(LibraryReadinessSnapshot.self, from: data),
              snapshot.version == LibraryReadinessSnapshot.currentVersion,
              snapshot.scopeKey == scopeID,
              snapshot.entries.count <= Self.maxEntries
        else {
            discard(scopeID: scopeID)
            return empty
        }

        var entries: [Int: LibraryReadinessEntry] = [:]
        for (id, entry) in snapshot.entries where entry.show.id == id {
            entries[id] = Self.withValidArtwork(entry)
        }
        return LibraryReadinessSnapshot(
            version: snapshot.version, scopeKey: scopeID, entries: entries, openedAt: snapshot.openedAt,
            newsKnownAt: snapshot.newsKnownAt, suggestions: snapshot.suggestions
        )
    }

    /// Encodes now and writes later on the background queue. The write is dropped if `remove`
    /// or `removeAll` ran for this scope in between, so a queued save can't bring a deleted file back.
    func save(_ snapshot: LibraryReadinessSnapshot, scopeID: String) {
        guard let data = Self.encode(snapshot) else { return }
        let url = fileURL(for: scopeID)
        let directory = directory
        let gate = gate
        let generation = gate.generation(of: scopeID)
        queue.async {
            gate.ifCurrent(scopeID, generation) {
                do {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                } catch {
                    LibraryReadinessStore.logger.error("Failed to save library readiness")
                }
            }
        }
    }

    func remove(scopeID: String) {
        discard(scopeID: scopeID)
    }

    /// Deletes every scope's file except the active one and the guest one (leaving guest keeps
    /// nothing private to an account, the same rule as `ArtworkCachePolicy`).
    func removeAll(except activeScopeID: String?) {
        var kept: Set<String> = [fileName(for: LibraryStore.guestScopeID)]
        if let activeScopeID { kept.insert(fileName(for: activeScopeID)) }
        let directory = directory
        gate.invalidate(allBut: [LibraryStore.guestScopeID, activeScopeID].compactMap(\.self)) {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            for name in names where name.hasPrefix("readiness-") && name.hasSuffix(".json") && !kept.contains(name) {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            }
        }
    }

    /// Blocks until every write queued so far has finished. Tests only.
    func flushForTesting() {
        queue.sync {}
    }

    private func discard(scopeID: String) {
        let url = fileURL(for: scopeID)
        gate.invalidate(scopeID) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Files

    /// The hash only makes any scope ID a safe file name.
    private func fileName(for scopeID: String) -> String {
        let digest = SHA256.hash(data: Data(scopeID.utf8))
        return "readiness-" + digest.map { String(format: "%02x", $0) }.joined() + ".json"
    }

    private func fileURL(for scopeID: String) -> URL {
        directory.appendingPathComponent(fileName(for: scopeID))
    }

    /// Saves no overviews (the library row keeps its own). When the snapshot is still over either
    /// cap, the suggestions go first, then the entries checked longest ago.
    private static func encode(_ snapshot: LibraryReadinessSnapshot) -> Data? {
        let encoder = JSONEncoder()
        var snapshot = snapshot
        snapshot.entries = snapshot.entries.mapValues { entry in
            var entry = entry
            entry.show = entry.show.with(overview: "")
            return entry
        }
        if snapshot.entries.count > maxEntries {
            snapshot.entries = newest(snapshot.entries, count: maxEntries)
        }
        while true {
            guard let data = try? encoder.encode(snapshot) else { return nil }
            if data.count <= maxFileSize { return data }
            if snapshot.suggestions != nil {
                snapshot.suggestions = nil
                continue
            }
            let target = snapshot.entries.count * maxFileSize / data.count * 9 / 10
            guard target > 0, target < snapshot.entries.count else { return nil }
            snapshot.entries = newest(snapshot.entries, count: target)
        }
    }

    private static func newest(_ entries: [Int: LibraryReadinessEntry], count: Int) -> [Int: LibraryReadinessEntry] {
        let kept = entries.sorted { $0.value.lastCheckedAt > $1.value.lastCheckedAt }.prefix(count)
        return Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }

    /// Saved artwork paths are checked again on load; an invalid one is dropped, the entry kept.
    private static func withValidArtwork(_ entry: LibraryReadinessEntry) -> LibraryReadinessEntry {
        let show = entry.show
        let poster = show.posterPath.flatMap { ArtworkURL.isValidPath($0) ? $0 : nil }
        let backdrop = show.backdropPath.flatMap { ArtworkURL.isValidPath($0) ? $0 : nil }
        guard poster != show.posterPath || backdrop != show.backdropPath else { return entry }
        var entry = entry
        entry.show = show.with(posterPath: poster, backdropPath: backdrop)
        return entry
    }
}

/// Per-scope write generations. A queued write runs only if its scope's generation is unchanged,
/// and the check and the write happen under the same lock a delete takes, so the two can't interleave.
private nonisolated final class WriteGate: Sendable {
    private let generations = Mutex<[String: Int]>([:])

    /// Also registers the scope, so `invalidate(allBut:)` reaches its pending writes.
    func generation(of scopeID: String) -> Int {
        generations.withLock { current in
            let generation = current[scopeID, default: 0]
            current[scopeID] = generation
            return generation
        }
    }

    func ifCurrent(_ scopeID: String, _ generation: Int, _ body: () -> Void) {
        generations.withLock { current in
            if current[scopeID, default: 0] == generation { body() }
        }
    }

    func invalidate(_ scopeID: String, then body: () -> Void) {
        generations.withLock { current in
            current[scopeID, default: 0] += 1
            body()
        }
    }

    /// Invalidates every scope seen so far except `kept`, then runs `body` under the lock.
    func invalidate(allBut kept: [String], then body: () -> Void) {
        generations.withLock { current in
            for scopeID in current.keys where !kept.contains(scopeID) {
                current[scopeID, default: 0] += 1
            }
            body()
        }
    }
}

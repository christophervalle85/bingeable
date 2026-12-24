import CryptoKit
import Foundation
import Testing
@testable import bingeable

/// Spec R1 and R6 (file part), acceptance criteria 5 and 11. Every test gets its own directory.
@MainActor
@Suite final class LibraryReadinessStoreTests {
    private let directory: URL
    private let base = Date(timeIntervalSince1970: 1_797_000_000)

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LibraryReadiness-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Round trip and scopes

    @Test("A saved snapshot loads back unchanged, also from a new store (relaunch)")
    func roundTrip() throws {
        let store = LibraryReadinessStore(directory: directory)
        let saved = snapshot("uid-alice", [
            entry(id: 1, poster: "/alicePoster1.jpg", status: .ended, completed: [1, 2]),
            entry(id: 2, status: .returningSeries, next: base.addingTimeInterval(3 * 86_400), completed: nil),
            entry(id: 3, status: .unknown("Rumored"), completed: [])
        ])
        store.save(saved, scopeID: "uid-alice")
        store.flushForTesting()

        let loaded = store.load(scopeID: "uid-alice")
        #expect(loaded.version == LibraryReadinessSnapshot.currentVersion)
        #expect(loaded.scopeKey == "uid-alice")
        #expect(loaded.entries == saved.entries)

        let relaunched = LibraryReadinessStore(directory: directory).load(scopeID: "uid-alice")
        #expect(relaunched.entries == saved.entries)
    }

    @Test("What New updates needs is saved, and a file from before it still loads")
    func newsFields() throws {
        let store = LibraryReadinessStore(directory: directory)
        var show = entry(id: 1)
        show.latestCompletedOn = base
        var saved = snapshot("uid-alice", [show])
        saved.openedAt = [1: base, 5: base]
        saved.newsKnownAt = [1: ["out-2": base]]
        store.save(saved, scopeID: "uid-alice")
        store.flushForTesting()
        #expect(store.load(scopeID: "uid-alice") == saved)

        let file = try #require(fileURL("uid-alice"))
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        json["openedAt"] = nil
        json["newsKnownAt"] = nil
        var entries = try #require(json["entries"] as? [String: [String: Any]])
        entries["1"]?["latestCompletedOn"] = nil
        json["entries"] = entries
        try JSONSerialization.data(withJSONObject: json).write(to: file)
        let loaded = store.load(scopeID: "uid-alice")
        #expect(loaded.entries[1] == entry(id: 1))
        #expect(loaded.openedAt == nil)
        #expect(loaded.newsKnownAt == nil)
    }

    @Test("Overviews aren't saved: the entry loads back with an empty overview and everything else intact")
    func overviewIsNotPersisted() throws {
        let store = LibraryReadinessStore(directory: directory)
        let marker = "A distinctive synopsis that must not reach the readiness file."
        let saved = entry(id: 1, poster: "/overviewPoster.jpg", completed: [1], overview: marker)
        store.save(snapshot("uid-alice", [saved]), scopeID: "uid-alice")
        store.flushForTesting()

        let file = try #require(fileURL("uid-alice"))
        let text = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        #expect(!text.contains(marker))

        let loaded = try #require(store.load(scopeID: "uid-alice").entries[1])
        #expect(loaded.show.overview.isEmpty)
        // Only the overview differs from what was saved.
        #expect(loaded == entry(id: 1, poster: "/overviewPoster.jpg", completed: [1], overview: ""))
        #expect(loaded != saved)
    }

    @Test("Each scope loads only its own entries", arguments: ["guest", "uid-alice", "uid-bob"])
    func scopesAreIsolated(scopeID: String) {
        let store = LibraryReadinessStore(directory: directory)
        let ids = ["guest": 10, "uid-alice": 20, "uid-bob": 30]
        for (scope, id) in ids {
            store.save(snapshot(scope, [entry(id: id)]), scopeID: scope)
        }
        store.flushForTesting()

        #expect(Set(store.load(scopeID: scopeID).entries.keys) == [ids[scopeID] ?? -1])
        #expect(store.load(scopeID: "uid-carol").entries.isEmpty)
    }

    @Test("No file yet loads as empty")
    func missingFileIsEmpty() {
        #expect(LibraryReadinessStore(directory: directory).load(scopeID: "uid-alice").entries.isEmpty)
    }

    @Test("The file name is readiness-<sha256 of the scope ID>.json and never contains the raw ID",
          arguments: ["9xQmT2aLpZcRuid", "../../escape/../me", "guest"])
    func fileNameIsHashed(scopeID: String) throws {
        let store = LibraryReadinessStore(directory: directory)
        store.save(snapshot(scopeID, [entry(id: 1)]), scopeID: scopeID)
        store.flushForTesting()

        let files = readinessFiles()
        #expect(files.map(\.lastPathComponent) == ["readiness-\(sha256Hex(scopeID)).json"])
        let file = try #require(files.first)
        #expect(file.deletingLastPathComponent().resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().path)
        #expect(!file.path.contains(scopeID))
    }

    // MARK: - Removal (AC 5, file part)

    @Test("remove(scopeID:) deletes that scope's file and leaves others")
    func removeDeletesOneScope() throws {
        let store = LibraryReadinessStore(directory: directory)
        store.save(snapshot("uid-alice", [entry(id: 1)]), scopeID: "uid-alice")
        store.save(snapshot("uid-bob", [entry(id: 2)]), scopeID: "uid-bob")
        store.flushForTesting()

        store.remove(scopeID: "uid-alice")
        store.flushForTesting()

        #expect(!fileExists("uid-alice"))
        #expect(store.load(scopeID: "uid-alice").entries.isEmpty)
        #expect(Set(store.load(scopeID: "uid-bob").entries.keys) == [2])
    }

    @Test("A save queued before remove doesn't bring the file back")
    func queuedSaveDoesNotResurrect() {
        let store = LibraryReadinessStore(directory: directory)
        store.save(snapshot("uid-alice", [entry(id: 1)]), scopeID: "uid-alice")
        store.remove(scopeID: "uid-alice")
        store.flushForTesting()

        #expect(!fileExists("uid-alice"))
        #expect(store.load(scopeID: "uid-alice").entries.isEmpty)
    }

    @Test("A save made after remove is written (the scope isn't blocked for good)")
    func saveAfterRemoveWrites() {
        let store = LibraryReadinessStore(directory: directory)
        store.save(snapshot("uid-alice", [entry(id: 1)]), scopeID: "uid-alice")
        store.remove(scopeID: "uid-alice")
        store.save(snapshot("uid-alice", [entry(id: 2)]), scopeID: "uid-alice")
        store.flushForTesting()

        #expect(Set(store.load(scopeID: "uid-alice").entries.keys) == [2])
    }

    @Test("Removing a scope with no file is harmless")
    func removeWithoutFile() {
        let store = LibraryReadinessStore(directory: directory)
        store.remove(scopeID: "uid-nobody")
        store.flushForTesting()
        #expect(readinessFiles().isEmpty)
    }

    @Test("Settle clean-up: removeAll(except:) keeps the active scope and guest, deletes other accounts and their queued saves")
    func removeAllKeepsActiveAndGuest() throws {
        let store = LibraryReadinessStore(directory: directory)
        for scope in ["guest", "uid-alice", "uid-bob"] {
            store.save(snapshot(scope, [entry(id: 1)]), scopeID: scope)
        }
        store.flushForTesting()
        // A leftover file from an earlier launch that this store instance never wrote.
        let leftover = LibraryReadinessStore(directory: directory)
        leftover.save(snapshot("uid-old", [entry(id: 4)]), scopeID: "uid-old")
        leftover.flushForTesting()
        // An unrelated file in the same folder.
        let unrelated = directory.appendingPathComponent("notes.txt")
        try Data("keep".utf8).write(to: unrelated)
        // A save still queued for an account that's being cleaned up.
        store.save(snapshot("uid-alice", [entry(id: 5)]), scopeID: "uid-alice")

        store.removeAll(except: "uid-bob")
        store.flushForTesting()

        #expect(fileExists("uid-bob"))
        #expect(fileExists("guest"))
        #expect(!fileExists("uid-alice"))
        #expect(!fileExists("uid-old"))
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
    }

    @Test("removeAll(except: nil) deletes every account file")
    func removeAllWithoutActiveScope() {
        let store = LibraryReadinessStore(directory: directory)
        for scope in ["uid-alice", "uid-bob"] {
            store.save(snapshot(scope, [entry(id: 1)]), scopeID: scope)
        }
        store.flushForTesting()

        store.removeAll(except: nil)
        store.flushForTesting()

        #expect(!fileExists("uid-alice"))
        #expect(!fileExists("uid-bob"))
    }

    // MARK: - Unusable files (AC 11)

    @Test("A file that doesn't decode loads as empty and is deleted", arguments: ["{not json", "", "[]", "null", #"{"version":1}"#])
    func corruptFileIsDiscarded(contents: String) throws {
        let store = LibraryReadinessStore(directory: directory)
        let url = try savedFile(store, scopeID: "uid-alice")
        try Data(contents.utf8).write(to: url)

        #expect(store.load(scopeID: "uid-alice").entries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("A file from another version loads as empty and is deleted", arguments: [1, -1])
    func otherVersionIsDiscarded(offset: Int) throws {
        let store = LibraryReadinessStore(directory: directory)
        let url = try savedFile(store, scopeID: "uid-alice")
        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect(json["version"] as? Int == LibraryReadinessSnapshot.currentVersion)
        json["version"] = LibraryReadinessSnapshot.currentVersion + offset
        try JSONSerialization.data(withJSONObject: json).write(to: url)

        #expect(store.load(scopeID: "uid-alice").entries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("Another scope's file under this scope's name loads as empty and is deleted")
    func wrongScopeKeyIsDiscarded() throws {
        let store = LibraryReadinessStore(directory: directory)
        let alice = try savedFile(store, scopeID: "uid-alice")
        let bob = try savedFile(store, scopeID: "uid-bob")
        try FileManager.default.removeItem(at: alice)
        try FileManager.default.copyItem(at: bob, to: alice)

        #expect(store.load(scopeID: "uid-alice").entries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: alice.path))
        #expect(!store.load(scopeID: "uid-bob").entries.isEmpty)
    }

    @Test("A file over 2 MB loads as empty and is deleted; a valid file under the cap loads")
    func sizeCap() throws {
        let store = LibraryReadinessStore(directory: directory)
        // Trailing whitespace keeps the JSON valid, so only the size can reject it.
        let under = try savedFile(store, scopeID: "uid-alice")
        try pad(under, toBytes: 1_900_000)
        #expect(Set(store.load(scopeID: "uid-alice").entries.keys) == [1])

        let over = try savedFile(store, scopeID: "uid-bob")
        try pad(over, toBytes: 3 * 1_024 * 1_024)
        #expect(store.load(scopeID: "uid-bob").entries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: over.path))
    }

    @Test("A file that can't be read right now loads as empty and is kept")
    func unreadableFileIsKept() throws {
        let store = LibraryReadinessStore(directory: directory)
        let url = try savedFile(store, scopeID: "uid-alice")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }

        #expect(store.load(scopeID: "uid-alice").entries.isEmpty)
        #expect(FileManager.default.fileExists(atPath: url.path))

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        #expect(Set(store.load(scopeID: "uid-alice").entries.keys) == [1])
    }

    @Test("L2: a readiness path whose size can't be read loads as empty and is kept")
    func unknownSizeIsKept() throws {
        // A directory where the file should be has no file size, the one way to get an unknown
        // size on demand. (Before L2 this also loaded as empty and was kept, because reading it
        // fails; the test guards the outcome, it can't tell the two code paths apart.)
        let url = directory.appendingPathComponent("readiness-\(sha256Hex("uid-alice")).json", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        #expect(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize == nil)

        let store = LibraryReadinessStore(directory: directory)
        #expect(store.load(scopeID: "uid-alice").entries.isEmpty)
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue)
    }

    // MARK: - Limits and validation

    @Test("2,000 entries save and load in full")
    func entryCapAllowsTwoThousand() {
        let store = LibraryReadinessStore(directory: directory)
        let entries = (1...2_000).map { entry(id: $0, checked: base.addingTimeInterval(Double($0))) }
        store.save(snapshot("uid-alice", entries), scopeID: "uid-alice")
        store.flushForTesting()
        #expect(store.load(scopeID: "uid-alice").entries.count == 2_000)
    }

    @Test("Over 2,000 entries never loads more than 2,000, and nothing loaded is invented")
    func entryCapLimitsLargerLibraries() {
        let store = LibraryReadinessStore(directory: directory)
        let entries = (1...2_001).map { entry(id: $0, checked: base.addingTimeInterval(Double($0))) }
        store.save(snapshot("uid-alice", entries), scopeID: "uid-alice")
        store.flushForTesting()

        let loaded = store.load(scopeID: "uid-alice").entries
        #expect(loaded.count <= 2_000)
        #expect(Set(loaded.keys).isSubset(of: Set(1...2_001)))
        for (id, value) in loaded {
            #expect(value.show.id == id)
        }
    }

    @Test("A poster path that fails ArtworkURL.isValidPath is dropped on load; valid entries are untouched")
    func invalidPosterDroppedOnLoad() throws {
        let store = LibraryReadinessStore(directory: directory)
        let valid = entry(id: 1, poster: "/keepMe.jpg")
        let saved = snapshot("uid-alice", [
            valid,
            entry(id: 2, poster: "/sentinelTwo.jpg"),
            entry(id: 3, poster: "/sentinelThree.jpg")
        ])
        store.save(saved, scopeID: "uid-alice")
        store.flushForTesting()

        // Edit the saved file as an attacker or a bad write could; the escaped "/" doesn't matter here.
        let url = try #require(fileURL("uid-alice"))
        var text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("sentinelTwo.jpg") && text.contains("sentinelThree.jpg"))
        text = text.replacingOccurrences(of: "sentinelTwo.jpg", with: "sentinelTwo.gif")
            .replacingOccurrences(of: "sentinelThree.jpg", with: "sentinel Three.jpg")
        try Data(text.utf8).write(to: url)
        #expect(!ArtworkURL.isValidPath("/sentinelTwo.gif"))
        #expect(!ArtworkURL.isValidPath("/sentinel Three.jpg"))

        let loaded = store.load(scopeID: "uid-alice").entries
        #expect(loaded[1] == valid)
        #expect(loaded[2]?.show.posterPath == nil)
        #expect(loaded[3]?.show.posterPath == nil)
    }

    // MARK: - Helpers

    private func entry(
        id: Int,
        poster: String? = nil,
        status: ShowStatus = .ended,
        next: Date? = nil,
        completed: Set<Int>? = [1],
        checked: Date? = nil,
        overview: String = ""
    ) -> LibraryReadinessEntry {
        let checkedAt = checked ?? base
        let show = Show(
            id: id,
            name: "Saved show \(id)",
            posterPath: poster,
            overview: overview,
            genres: [Genre(id: 18, name: "Drama")],
            status: status,
            lastAirDate: base.addingTimeInterval(-400 * 86_400),
            nextEpisodeAirDate: next,
            airedEpisodeCount: 8,
            seasons: [ShowSeason(seasonNumber: 1, name: "Season 1", airDate: base.addingTimeInterval(-500 * 86_400), episodeCount: 8, sourceSeasonID: 70_000 + id)],
            declaredSeasonCount: 1,
            declaredEpisodeCount: 8,
            nextEpisodeEvidence: next == nil ? .noneScheduled : .announced(seasonNumber: 2, episodeNumber: 1),
            evidenceFetchedAt: checkedAt
        )
        return LibraryReadinessEntry(
            show: show,
            completedSeasons: completed,
            seasonsVerifiedAt: completed == nil ? nil : checkedAt,
            lastCheckedAt: checkedAt,
            savedState: completed?.isEmpty == false ? .ready : .tbd,
            savedRelease: completed?.isEmpty == false ? "Full series" : ""
        )
    }

    private func snapshot(_ scopeID: String, _ entries: [LibraryReadinessEntry]) -> LibraryReadinessSnapshot {
        LibraryReadinessSnapshot(
            version: LibraryReadinessSnapshot.currentVersion,
            scopeKey: scopeID,
            entries: Dictionary(uniqueKeysWithValues: entries.map { ($0.show.id, $0) })
        )
    }

    /// Saves one entry for `scopeID`, waits for the write and returns the file it went to.
    private func savedFile(_ store: LibraryReadinessStore, scopeID: String) throws -> URL {
        store.save(snapshot(scopeID, [entry(id: 1)]), scopeID: scopeID)
        store.flushForTesting()
        return try #require(fileURL(scopeID))
    }

    private func sha256Hex(_ scopeID: String) -> String {
        SHA256.hash(data: Data(scopeID.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func readinessFiles() -> [URL] {
        let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)
        return (enumerator?.allObjects as? [URL] ?? []).filter {
            $0.lastPathComponent.hasPrefix("readiness-") && $0.pathExtension == "json"
        }
    }

    private func fileURL(_ scopeID: String) -> URL? {
        let name = "readiness-\(sha256Hex(scopeID)).json"
        return readinessFiles().first { $0.lastPathComponent == name }
    }

    private func fileExists(_ scopeID: String) -> Bool {
        fileURL(scopeID) != nil
    }

    private func pad(_ url: URL, toBytes total: Int) throws {
        var data = try Data(contentsOf: url)
        let missing = total - data.count
        try #require(missing > 0)
        data.append(Data(repeating: UInt8(ascii: " "), count: missing))
        try data.write(to: url)
    }
}

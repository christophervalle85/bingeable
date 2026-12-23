#if DEBUG
import Foundation
import SwiftData

/// Makes the library fail to open in UI tests, in a folder of its own so the app's real files
/// are never touched. Chosen with `UI_TEST_STORAGE`, a comma-separated list of:
/// - `unreadable`, `full`: why it won't open. With a number, as in `unreadable=2`, it opens after
///   failing that many times. A launch takes two: it is tried again once the app is active
/// - `earlier=4`: how many of a guest's shows the library has
/// - `newer=2`: how many shows were saved since, as if the person had already gone on without it
/// - `cantKeep`: new shows can't be saved either
/// - `cantSave`: changes to the library can't be saved. With a number, only that many times. With
///   `noSpace`, because the device is full. With `savesFirst=1`, after that many that work
/// - `cantMove`: files can't be moved, so starting fresh fails
/// - `account`: the signed-in account has three shows. With `accountDown`, it can't be reached the
///   first time
/// - `keep`: keep the files of the last launch, as a real relaunch does
struct LibraryStorageUITestScript {
    static let current = LibraryStorageUITestScript(environment: ProcessInfo.processInfo.environment)

    private let options: [String: Int?]

    init?(environment: [String: String]) {
        guard environment["UI_TEST_USE_FIXTURE_REPOSITORY"] == "1", let value = environment["UI_TEST_STORAGE"] else { return nil }
        var options: [String: Int?] = [:]
        for option in value.split(separator: ",") {
            let parts = option.split(separator: "=")
            options[String(parts[0])] = .some(parts.count > 1 ? Int(parts[1]) : nil)
        }
        self.options = options
    }

    func makeStorage() -> LibraryStorage {
        let directory = URL.applicationSupportDirectory.appendingPathComponent("ui-test-library", isDirectory: true)
        let suite = "ui-test-library"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        if options["keep"] == nil {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            seed("default.store", count: options["earlier"], from: 0, in: directory)
            seed("newer-shows.store", count: options["newer"], from: 4, in: directory)
        }

        var access = LibraryFileAccess(directory: directory)
        var isFull = false
        var failuresLeft = (options["full"] ?? options["unreadable"]).map { $0 ?? .max } ?? 0
        let open = access.open
        access.open = { [options] url in
            if url.lastPathComponent == "default.store" {
                isFull = options["full"] != nil && failuresLeft > 0
                if failuresLeft > 0 {
                    failuresLeft -= 1
                    throw CocoaError(.fileReadCorruptFile)
                }
            } else if isFull || options["cantKeep"] != nil {
                throw CocoaError(.fileWriteNoPermission)
            }
            return try open(url)
        }
        access.isFull = { _ in isFull }
        var failedSavesLeft = options["cantSave"].map { $0 ?? .max } ?? 0
        var savesFirst = (options["savesFirst"] ?? nil) ?? 0
        access.save = { [options] context in
            savesFirst -= 1
            guard savesFirst < 0, failedSavesLeft > 0 else { return try context.save() }
            failedSavesLeft -= 1
            throw CocoaError(options["noSpace"] != nil ? .fileWriteOutOfSpace : .fileWriteUnknown)
        }
        if options["cantMove"] != nil {
            access.move = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        }
        return LibraryStorage(access: access, defaults: defaults)
    }

    func makeSyncService() -> (any LibrarySyncServicing)? {
        guard options["account"] != nil else { return nil }
        return UITestLibrarySyncService(shows: Self.shows(count: 3, from: 0), isDown: options["accountDown"] != nil)
    }

    private func seed(_ name: String, count: Int??, from start: Int, in directory: URL) {
        guard case let count?? = count, let container = try? LibraryFileAccess().open(directory.appendingPathComponent(name)) else { return }
        for show in Self.shows(count: count, from: start) {
            container.mainContext.insert(TrackedShowEntity(
                showID: show.id, shelf: show.shelf, name: show.name, posterPath: show.posterPath, overview: show.overview
            ))
        }
        try? container.mainContext.save()
    }

    private static func shows(count: Int, from start: Int) -> [TrackedShow] {
        let names = ["Harbor Nine", "The Long Orchard", "Low Tide", "Salt Road", "Tin Comet", "Night Ferry", "Paper Lanterns"]
        return names.indices.dropFirst(start).prefix(count).map { index in
            TrackedShow(
                id: 9_900_000 + index, shelf: index == 1 ? .watching : .waiting, addedAt: .now, updatedAt: .now,
                name: names[index], posterPath: nil, overview: "A made-up show."
            )
        }
    }
}

private final class UITestLibrarySyncService: LibrarySyncServicing {
    private var shows: [TrackedShow]
    private var isDown: Bool

    init(shows: [TrackedShow], isDown: Bool) {
        self.shows = shows
        self.isDown = isDown
    }

    func fetchLibrary(for _: String) async throws -> [TrackedShow] {
        try await Task.sleep(for: .seconds(1))
        guard !isDown else { throw URLError(.notConnectedToInternet) }
        return shows
    }

    /// While the account can't be reached this says nothing, as Firestore does. It can be reached
    /// again fifteen seconds after the Library opens.
    func observeLibrary(
        for _: String, onChange: @escaping @MainActor (Result<LibrarySnapshot, Error>) -> Void
    ) throws -> LibraryObservation {
        let answer = Task { [weak self] in
            guard let self else { return }
            try await Task.sleep(for: .seconds(isDown ? 15 : 3))
            isDown = false
            onChange(.success(LibrarySnapshot(shows: shows, isFromCache: false, hasPendingWrites: false)))
        }
        return LibraryObservation { answer.cancel() }
    }

    func apply(_ mutation: LibraryMutation, for _: String) async throws -> TrackedShow? {
        guard !isDown else { throw URLError(.notConnectedToInternet) }
        let result = mutation.result(against: shows.first { $0.id == mutation.showID })
        shows.removeAll { $0.id == mutation.showID }
        if let result { shows.append(result) }
        return result
    }
}
#endif

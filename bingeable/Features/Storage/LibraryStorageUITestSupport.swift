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
///   first time. With `accountSlow`, it answers after eight seconds
/// - `details`: the shows' seasons are known. With `news`, some have just come out or are about to.
///   With `slowDetails`, they take two seconds to arrive, and those of the last show four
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
            let readiness = LibraryReadinessStore(directory: CatalogLaunch.current.readinessDirectory)
            readiness.removeAll(except: nil)
            readiness.remove(scopeID: LibraryStore.guestScopeID)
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
        return UITestLibrarySyncService(
            shows: Self.shows(count: 3, from: 0), isDown: options["accountDown"] != nil, isSlow: options["accountSlow"] != nil
        )
    }

    func makeRepository() -> (any ShowRepository)? {
        guard options["details"] != nil else { return nil }
        return UITestShowRepository(shows: Self.shows(count: .max, from: 0), hasNews: options["news"] != nil, isSlow: options["slowDetails"] != nil)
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
        let names = ["Harbor Nine", "The Long Orchard", "Low Tide", "Salt Road", "Tin Comet", "Night Ferry", "Paper Lanterns",
                     "Glass Meridian", "The Quiet Mile", "Northbound", "Ember Street", "Second Harbor"]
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
    private let isSlow: Bool

    init(shows: [TrackedShow], isDown: Bool, isSlow: Bool) {
        self.shows = shows
        self.isDown = isDown
        self.isSlow = isSlow
    }

    func fetchLibrary(for _: String) async throws -> [TrackedShow] {
        try await Task.sleep(for: .seconds(isSlow ? 8 : 1))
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
            try await Task.sleep(for: .seconds(isDown ? 15 : isSlow ? 8 : 3))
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

/// The fixtures, plus seasons for the script's shows with dates counted from today.
private actor UITestShowRepository: ShowRepository {
    private struct Season {
        /// Days from today to the first and the last episode.
        let first: Int
        let last: Int
        static let long = Season(first: -400, last: -350)
    }

    private let shows: [TrackedShow]
    private let hasNews: Bool
    private let isSlow: Bool
    private let fixtures = PreviewShowRepository()

    init(shows: [TrackedShow], hasNews: Bool, isSlow: Bool) {
        self.shows = shows
        self.hasNews = hasNews
        self.isSlow = isSlow
    }

    private func seasons(of showID: Int) -> [Season] {
        let past = [Season(first: -1200, last: -1150), Season(first: -800, last: -750), .long]
        guard hasNews else { return past }
        return switch showID - 9_900_000 {
        // Weekly, and its last episode was yesterday.
        case 1: past + [Season(first: -50, last: -1)]
        // Weekly, from in three weeks.
        case 2: [Season(first: 20, last: 69)]
        // Weekly, from tomorrow.
        case 3: [.long, Season(first: 1, last: 50)]
        // All of it today.
        case 4: [.long, Season(first: 0, last: 0)]
        case 5: past + [Season(first: 1, last: 50)]
        default: past
        }
    }

    private func date(_ days: Int) -> Date {
        let today = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: .now)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        return (utc.date(from: today) ?? .now).addingTimeInterval(Double(days) * 86_400)
    }

    func showDetail(showID: Int) async throws -> Show {
        guard let show = shows.first(where: { $0.id == showID }) else { return try await fixtures.showDetail(showID: showID) }
        if isSlow { try await Task.sleep(for: .seconds(showID == shows.last?.id ? 4 : 2)) }
        let seasons = seasons(of: showID)
        let next = seasons.firstIndex { $0.first > 0 }
        return Show(
            id: show.id, name: show.name, posterPath: show.posterPath, overview: show.overview, genres: [],
            status: .returningSeries, lastAirDate: seasons.map(\.last).filter { $0 <= 0 }.max().map(date),
            nextEpisodeAirDate: next.map { date(seasons[$0].first) }, airedEpisodeCount: nil,
            seasons: seasons.enumerated().map { index, season in
                ShowSeason(seasonNumber: index + 1, name: "Season \(index + 1)", airDate: date(season.first), episodeCount: 8)
            },
            nextEpisodeEvidence: next.map { .announced(seasonNumber: $0 + 1, episodeNumber: 1) } ?? .noneScheduled,
            evidenceFetchedAt: .now
        )
    }

    func seasonEpisodes(showID: Int, seasonNumber: Int) async throws -> [ShowEpisode] {
        guard shows.contains(where: { $0.id == showID }) else {
            return try await fixtures.seasonEpisodes(showID: showID, seasonNumber: seasonNumber)
        }
        let season = seasons(of: showID)[seasonNumber - 1]
        return (1...8).map { number in
            ShowEpisode(
                episodeNumber: number, name: "Episode \(number)",
                airDate: date(season.first + (season.last - season.first) * (number - 1) / 7), overview: "",
                runtimeMinutes: 48, seasonNumber: seasonNumber, episodeType: number == 8 ? "finale" : "standard"
            )
        }
    }

    func trendingShows() async throws -> [Show] { try await fixtures.trendingShows() }
    func popularShows() async throws -> [Show] { try await fixtures.popularShows() }
    func searchShows(query: String) async throws -> [Show] { try await fixtures.searchShows(query: query) }
    func watchProviders(showID: Int) async throws -> [WatchProvider] { try await fixtures.watchProviders(showID: showID) }
    func watchAvailability(showID: Int) async throws -> WatchAvailability { try await fixtures.watchAvailability(showID: showID) }
    func clearCache() async {}
}
#endif

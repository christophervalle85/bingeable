import Foundation
import Testing
@testable import bingeable

// Show Detail follow-ups: seasons batch
// isolation, no reload churn, Retry-After, and a pull-to-refresh that SwiftUI cancels.
// All HTTP goes through CatalogShowDetailClient's `send` seam.

private let followUpEndpoint = URL(string: "http://127.0.0.1:5001/demo-bingeable/us-central1/showDetail")!

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ start: Date = .now) { value = start }
    var now: Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
    func set(_ date: Date) { lock.withLock { value = date } }
}

/// A `showDetail` stand-in for ended shows whose seasons each have two aired episodes.
private final class FollowUpFunction: @unchecked Sendable {
    struct Call: Equatable { let kind: String; let showID: Int; let seasonNumbers: [Int]? }

    let showID: Int
    let seasonCount: Int
    private let lock = NSLock()
    /// Show ID to season count. `showID` is always present.
    private var shows: [Int: Int]
    private var status = "Ended"
    private var nextAirDate: String?
    private var detailOffline = false
    private var failAfterFirst: (status: Int, after: Int)?
    private var recordedSeasons: Int { recorded.filter { $0.kind == "seasons" }.count }
    private var recorded: [Call] = []
    private var checkedAt: Date
    /// Answers 404 to any seasons request that includes this season, as the function does for a
    /// season the detail doesn't list or one cached as not found.
    private var notFoundSeason: Int?
    private var seasonsFailure: (status: Int, headers: [String: String])?
    private var detailFailure: (status: Int, headers: [String: String])?
    private var observeDetail: (@Sendable () async -> Void)?
    private var detailHooks: [Int: @Sendable () async -> Void] = [:]

    init(showID: Int, seasons: Int, checkedAt: Date = .now, more: [Int: Int] = [:]) {
        self.showID = showID
        seasonCount = seasons
        self.checkedAt = checkedAt
        shows = more.merging([showID: seasons]) { $1 }
    }

    var calls: [Call] { lock.withLock { recorded } }
    var detailCalls: Int { calls.filter { $0.kind == "detail" }.count }
    var seasonCalls: [[Int]] { calls.compactMap(\.seasonNumbers) }
    func detailCalls(for id: Int) -> Int { calls.filter { $0.kind == "detail" && $0.showID == id }.count }
    func seasonCalls(for id: Int) -> Int { calls.filter { $0.kind == "seasons" && $0.showID == id }.count }

    /// Makes every show ongoing with the next episode on `airDate` (season 2), or ended when nil.
    func scheduleNext(airDate: String?) {
        lock.withLock {
            nextAirDate = airDate
            status = airDate == nil ? "Ended" : "Returning Series"
        }
    }
    /// The server looks at the shows again at `date`, and finds the same.
    func checkAgain(at date: Date) { lock.withLock { checkedAt = date } }
    func failDetailOffline(_ offline: Bool) { lock.withLock { detailOffline = offline } }
    /// Lets the next seasons request through unchanged, then answers every later one with `status`.
    func failSeasonsAfterFirst(_ status: Int) { lock.withLock { failAfterFirst = (status, recordedSeasons) } }

    func rejectSeasons(containing season: Int?) { lock.withLock { notFoundSeason = season } }
    func failSeasons(_ status: Int?, headers: [String: String] = [:]) {
        lock.withLock { seasonsFailure = status.map { ($0, headers) } }
    }
    func failDetail(_ status: Int?, headers: [String: String] = [:]) {
        lock.withLock { detailFailure = status.map { ($0, headers) } }
    }
    func onDetail(_ hook: (@Sendable () async -> Void)?) { lock.withLock { observeDetail = hook } }
    func onDetail(for id: Int, _ hook: (@Sendable () async -> Void)?) { lock.withLock { detailHooks[id] = hook } }

    var send: CatalogFunctionEndpoint.SendRequest {
        { [self] request in try await self.handle(request) }
    }

    private func reply(_ status: Int, _ headers: [String: String] = [:], _ body: Data = Data(#"{"error":"x"}"#.utf8))
        -> (Data, URLResponse) {
        (body, HTTPURLResponse(url: followUpEndpoint, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
    }

    private func handle(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let json = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any] ?? [:]
        let kind = json["kind"] as? String ?? "?"
        let id = json["showID"] as? Int ?? -1
        let numbers = json["seasonNumbers"] as? [Int]
        let (hook, offline) = lock.withLock { () -> ((@Sendable () async -> Void)?, Bool) in
            recorded.append(Call(kind: kind, showID: id, seasonNumbers: numbers))
            return (kind == "detail" ? (detailHooks[id] ?? observeDetail) : nil, kind == "detail" && detailOffline)
        }
        await hook?()
        if offline { throw URLError(.notConnectedToInternet) }
        return try lock.withLock {
            guard let count = shows[id] else { return reply(404) }
            if kind == "detail" {
                if let detailFailure { return reply(detailFailure.status, detailFailure.headers) }
                return reply(200, [:], try envelope(detailPayload(id: id, seasons: count)))
            }
            if let seasonsFailure { return reply(seasonsFailure.status, seasonsFailure.headers) }
            if let failAfterFirst, recordedSeasons > failAfterFirst.after + 1 { return reply(failAfterFirst.status) }
            if let notFoundSeason, numbers?.contains(notFoundSeason) == true { return reply(404) }
            return reply(200, [:], try envelope(seasonsPayload(id: id, numbers ?? [])))
        }
    }

    private func envelope(_ payload: [String: Any]) throws -> Data {
        let stamp = checkedAt.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        return try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "fetchedAt": stamp, "checkedAt": stamp, "providersFetchedAt": stamp,
            "stale": false, "payload": payload
        ])
    }

    private func detailPayload(id showID: Int, seasons seasonCount: Int) -> [String: Any] {
        let next: Any = nextAirDate.map { ["air_date": $0, "season_number": seasonCount + 1, "episode_number": 1] } ?? NSNull()
        return [
            "id": showID, "name": "Follow-up show", "overview": "", "genres": [], "status": status,
            "last_air_date": "2015-02-01", "next_episode_to_air": next,
            "number_of_seasons": seasonCount, "number_of_episodes": seasonCount * 2,
            "seasons": (1...seasonCount).map {
                ["id": showID * 100 + $0, "season_number": $0, "name": "Season \($0)", "air_date": "2015-01-01", "episode_count": 2]
            },
            "watch/providers": ["results": [String: Any]()]
        ]
    }

    private func seasonsPayload(id showID: Int, _ numbers: [Int]) -> [String: Any] {
        var payload: [String: Any] = [:]
        for number in numbers {
            payload["season/\(number)"] = [
                "id": showID * 100 + number, "season_number": number,
                "episodes": (1...2).map { episode -> [String: Any] in
                    ["id": showID * 10_000 + number * 10 + episode, "show_id": showID, "season_number": number,
                     "episode_number": episode, "episode_type": episode == 2 ? "finale" : "standard",
                     "name": "Episode \(episode)", "air_date": "2015-01-0\(episode)", "runtime": 40]
                }
            ]
        }
        return payload
    }
}

private final class IsolatedCaches: FileManager, @unchecked Sendable {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FollowUp-\(UUID().uuidString)")
    override func urls(for directory: FileManager.SearchPathDirectory, in domainMask: FileManager.SearchPathDomainMask) -> [URL] {
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        return [self.directory]
    }
}

private struct USRegion: RegionProviding {
    let regionCode = "US"
}

@MainActor
private func repository(for function: FollowUpFunction) -> TMDBShowRepository {
    let source = CatalogShowDetailClient(endpoint: followUpEndpoint, region: "US", send: function.send)
    return TMDBShowRepository(client: TMDBClient(apiKey: nil), detailSource: source,
                              detailCache: ShowDetailCache(fileManager: IsolatedCaches()), regionProvider: USRegion())
}

private func seed(_ id: Int) -> Show {
    Show(id: id, name: "Seed", posterPath: nil, overview: "", genres: [], status: nil, lastAirDate: nil,
         nextEpisodeAirDate: nil, airedEpisodeCount: nil)
}

private func tracked(_ ids: Int...) -> [TrackedShow] {
    ids.enumerated().map { index, id in
        TrackedShow(id: id, shelf: .waiting, addedAt: .distantPast,
                    updatedAt: Date(timeIntervalSince1970: 1_800_000_000 - Double(index)),
                    name: "Follow-up show", posterPath: nil, overview: "")
    }
}

// MARK: - Seasons batch isolation

@MainActor
struct SeasonBatchIsolationTests {
    @Test("A widened batch that 404s for another season's sake retries the requested season alone")
    func requestedSeasonRetriesAlone() async throws {
        let function = FollowUpFunction(showID: 8101, seasons: 10)
        let repository = repository(for: function)
        _ = try await repository.showDetail(showID: 8101)
        function.rejectSeasons(containing: 5)

        let episodes = try await repository.seasonEpisodes(showID: 8101, seasonNumber: 10)
        #expect(episodes.map(\.episodeNumber) == [1, 2])
        #expect(function.seasonCalls == [[10, 9, 8, 7, 6, 5, 4, 3], [10]])

        // Later reads of the same show stop widening, so one bad season costs one extra request.
        _ = try await repository.seasonEpisodes(showID: 8101, seasonNumber: 7)
        #expect(function.seasonCalls.last == [7])
        await #expect(throws: CatalogShowDetailError.notFound) {
            _ = try await repository.seasonEpisodes(showID: 8101, seasonNumber: 5)
        }
    }

    @Test("Show Detail marks only the bad season failed; read-ahead seasons re-request on their own")
    func showDetailOnlyFailsTheBadSeason() async throws {
        let function = FollowUpFunction(showID: 8102, seasons: 10)
        function.rejectSeasons(containing: 5)
        let model = ShowDetailViewModel(seedShow: seed(8102))
        await model.load(using: repository(for: function))

        #expect(model.failedSeasons == [5])
        #expect(Set(model.seasonEpisodesByNumber.keys) == Set(1...10).subtracting([5]))
        // Each season is fetched at most once on its own after the widened batches fail.
        let singles = function.seasonCalls.filter { $0.count == 1 }.map { $0[0] }
        #expect(singles.count == Set(singles).count)
    }

    @Test("A 503 on a widened batch is not retried and stops the season loop",
          arguments: [(503, [String: String]()), (429, ["Retry-After": "30"])])
    func refusalIsNotIsolated(_ status: Int, _ headers: [String: String]) async throws {
        let function = FollowUpFunction(showID: 8103, seasons: 10)
        function.failSeasons(status, headers: headers)
        let model = ShowDetailViewModel(seedShow: seed(8103))
        await model.load(using: repository(for: function))

        #expect(function.seasonCalls.allSatisfy { $0.count > 1 })
        #expect(function.seasonCalls.count <= 2)
        #expect(model.seasonEpisodesByNumber.isEmpty)
    }
}

// MARK: - No reload churn

@MainActor
struct ReloadChurnTests {
    @Test("Show Detail doesn't refresh again while a successful refresh left evidence old, and keeps episodes while refreshing")
    func showDetailWaitsTheWindow() async throws {
        let clock = TestClock()
        // A settled ended show checked 33 days ago: older than the closed tier's 32-day lease.
        let function = FollowUpFunction(showID: 8201, seasons: 2, checkedAt: .now.addingTimeInterval(-33 * 86400))
        let repository = repository(for: function)
        let model = ShowDetailViewModel(seedShow: seed(8201), now: { clock.now })
        await model.load(using: repository)
        #expect(function.detailCalls == 1)
        #expect(!WatchGuideRelease.hasFreshEvidence(model.show))
        #expect(model.seasonEpisodesByNumber.count == 2)

        // Activations inside the settled show's 7-day retry window don't reload.
        await model.load(using: repository)
        clock.advance(6 * 86400)
        await model.load(using: repository)
        #expect(function.detailCalls == 1)

        // Past the retry window it refreshes once, without blanking the loaded episodes first.
        clock.advance(2 * 86400)
        let shownDuringRefresh = Counter()
        function.onDetail { await MainActor.run { shownDuringRefresh.set(model.seasonEpisodesByNumber.count) } }
        await model.load(using: repository)
        #expect(function.detailCalls == 2)
        #expect(shownDuringRefresh.value == 2)
        #expect(model.seasonEpisodesByNumber.count == 2)
    }

    @Test("Library doesn't re-hydrate a show whose successful refresh left evidence old until the window passes")
    func libraryWaitsTheWindow() async throws {
        let clock = TestClock()
        // Checked 33 days ago: past the closed tier's 32-day lease, so the refresh leaves evidence old.
        let function = FollowUpFunction(showID: 8202, seasons: 2, checkedAt: .now.addingTimeInterval(-33 * 86400))
        let repository = repository(for: function)
        let model = LibraryViewModel(now: { clock.now })
        model.load(tracked: tracked(8202), repository: repository)
        await model.waitForHydrationForTesting()
        #expect(function.detailCalls == 1)

        for _ in 0..<3 {
            model.load(tracked: tracked(8202), repository: repository)
            await model.waitForHydrationForTesting()
        }
        #expect(function.detailCalls == 1)

        // Past the settled show's 7-day retry window.
        clock.advance(8 * 86400)
        model.load(tracked: tracked(8202), repository: repository)
        await model.waitForHydrationForTesting()
        #expect(function.detailCalls == 2)
    }

    @Test("Fresh evidence never counts as due, and a never-refreshed expired show is due")
    func refreshDueRule() {
        var show = TMDBShowRepository.mapDetail(
            try! JSONDecoder.snakeCase.decode(TMDBShowDetailDTO.self, from: Data(#"{"id":1,"name":"x","overview":"","genres":[],"status":"Ended","next_episode_to_air":null}"#.utf8)),
            fetchedAt: .now
        )
        #expect(!WatchGuideRelease.automaticRefreshDue(show, lastRefresh: nil))
        show = TMDBShowRepository.mapDetail(
            try! JSONDecoder.snakeCase.decode(TMDBShowDetailDTO.self, from: Data(#"{"id":1,"name":"x","overview":"","genres":[],"status":"Returning Series"}"#.utf8)),
            // Open tier (no air dates): 10 days is past its 9-day lease.
            fetchedAt: .now.addingTimeInterval(-10 * 86400)
        )
        #expect(WatchGuideRelease.automaticRefreshDue(show, lastRefresh: nil))
        #expect(!WatchGuideRelease.automaticRefreshDue(show, lastRefresh: .now.addingTimeInterval(-3600)))
        #expect(WatchGuideRelease.automaticRefreshDue(show, lastRefresh: .now.addingTimeInterval(-86401)))
    }
}

// MARK: - Retry-After

@MainActor
struct RetryAfterTests {
    @Test("After a season 429, automatic Show Detail loads wait for Retry-After; a pull-to-refresh still tries")
    func showDetailWaitsForRetryAfter() async throws {
        let clock = TestClock()
        let function = FollowUpFunction(showID: 8301, seasons: 2)
        let repository = repository(for: function)
        function.failSeasons(429, headers: ["Retry-After": "120"])
        let model = ShowDetailViewModel(seedShow: seed(8301), now: { clock.now })
        await model.load(using: repository)
        let afterFirst = function.calls.count
        #expect(!model.failedSeasons.isEmpty)

        clock.advance(119)
        await model.load(using: repository)
        #expect(function.calls.count == afterFirst)

        function.failSeasons(nil)
        await model.load(using: repository, force: true)
        #expect(function.calls.count > afterFirst)
        #expect(model.seasonEpisodesByNumber.count == 2)
    }

    @Test("A detail 429 with nothing cached also holds automatic loads until Retry-After passes")
    func showDetailDetailRateLimit() async throws {
        let clock = TestClock()
        let function = FollowUpFunction(showID: 8302, seasons: 2)
        let repository = repository(for: function)
        function.failDetail(429, headers: ["Retry-After": "90"])
        let model = ShowDetailViewModel(seedShow: seed(8302), now: { clock.now })
        await model.load(using: repository)
        #expect(model.detailLookupFailed)
        #expect(function.detailCalls == 1)

        function.failDetail(nil)
        clock.advance(60)
        await model.load(using: repository)
        #expect(function.detailCalls == 1)

        clock.advance(31)
        await model.load(using: repository)
        #expect(function.detailCalls == 2)
        #expect(!model.detailLookupFailed)
    }

    @Test("After a 429, Library retries wait for Retry-After")
    func libraryWaitsForRetryAfter() async throws {
        let clock = TestClock()
        let function = FollowUpFunction(showID: 8303, seasons: 2)
        let repository = repository(for: function)
        function.failSeasons(429, headers: ["Retry-After": "120"])
        let model = LibraryViewModel(now: { clock.now })
        model.load(tracked: tracked(8303), repository: repository)
        await model.waitForHydrationForTesting()
        let afterFirst = function.seasonCalls.count
        #expect(afterFirst == 1)
        #expect(model.hydrationErrorMessage != nil)

        function.failSeasons(nil)
        clock.advance(100)
        model.load(tracked: tracked(8303), repository: repository)
        await model.waitForHydrationForTesting()
        #expect(function.seasonCalls.count == afterFirst)

        clock.advance(21)
        model.load(tracked: tracked(8303), repository: repository)
        await model.waitForHydrationForTesting()
        #expect(function.seasonCalls.count == afterFirst + 1)
    }
}

// MARK: - Pull to refresh

@MainActor
struct PullToRefreshTests {
    @Test("A forced refresh completes even when its caller is cancelled, and never blanks loaded seasons")
    func cancelledRefreshStillCompletes() async throws {
        let function = FollowUpFunction(showID: 8401, seasons: 2)
        let repository = repository(for: function)
        let model = ShowDetailViewModel(seedShow: seed(8401))
        await model.load(using: repository)
        #expect(model.commitmentSeasons.count == 2)

        // SwiftUI cancels a `.refreshable` action when the view updates mid-refresh.
        let shownDuringRefresh = Counter()
        function.onDetail { await MainActor.run { shownDuringRefresh.set(model.commitmentSeasons.count) } }
        let refresh = Task { await model.load(using: repository, force: true) }
        refresh.cancel()
        await refresh.value

        #expect(function.detailCalls == 2)
        #expect(shownDuringRefresh.value == 2)
        #expect(model.commitmentSeasons.count == 2)
        #expect(!model.detailLookupFailed)
    }
}

// MARK: - Saved copies after a failed fetch (second review, item 1)

@MainActor
struct SavedCopyFallbackTests {
    /// A repository whose disk cache already holds the show, as if loaded in an earlier session.
    private func primed(_ function: FollowUpFunction) async throws -> TMDBShowRepository {
        let repository = repository(for: function)
        _ = try await repository.showDetail(showID: function.showID)
        return repository
    }

    @Test("Show Detail: a detail 429 served from the saved copy starts the Retry-After hold and retries after it")
    func showDetailSavedCopyRateLimited() async throws {
        let clock = TestClock()
        let function = FollowUpFunction(showID: 8501, seasons: 2)
        let repository = try await primed(function)
        function.failDetail(429, headers: ["Retry-After": "90"])
        let model = ShowDetailViewModel(seedShow: seed(8501), now: { clock.now })
        await model.load(using: repository)
        #expect(model.show.name == "Follow-up show")
        #expect(!model.detailLookupFailed)
        #expect(function.detailCalls == 2)

        clock.advance(60)
        await model.load(using: repository)
        #expect(function.detailCalls == 2)

        function.failDetail(nil)
        clock.advance(31)
        await model.load(using: repository)
        #expect(function.detailCalls == 3)

        // A real fetch counts: the next activation doesn't refetch.
        await model.load(using: repository)
        #expect(function.detailCalls == 3)
    }

    @Test("Show Detail: an offline fetch served from the saved copy retries on the next activation")
    func showDetailSavedCopyOffline() async throws {
        let function = FollowUpFunction(showID: 8502, seasons: 2)
        let repository = try await primed(function)
        function.failDetailOffline(true)
        let model = ShowDetailViewModel(seedShow: seed(8502))
        await model.load(using: repository)
        #expect(model.show.name == "Follow-up show")
        #expect(!model.detailLookupFailed)
        #expect(function.detailCalls == 2)

        function.failDetailOffline(false)
        await model.load(using: repository)
        #expect(function.detailCalls == 3)
    }

    @Test("Library: a detail 429 served from the saved copy holds retries for Retry-After, then refetches")
    func librarySavedCopyRateLimited() async throws {
        let clock = TestClock()
        let function = FollowUpFunction(showID: 8503, seasons: 2)
        let repository = try await primed(function)
        function.failDetail(429, headers: ["Retry-After": "90"])
        let model = LibraryViewModel(now: { clock.now })
        model.load(tracked: tracked(8503), repository: repository)
        await model.waitForHydrationForTesting()
        #expect(function.detailCalls == 2)
        #expect(function.seasonCalls.isEmpty)
        #expect(model.hydrationErrorMessage != nil)

        function.failDetail(nil)
        clock.advance(60)
        model.load(tracked: tracked(8503), repository: repository)
        await model.waitForHydrationForTesting()
        #expect(function.detailCalls == 2)

        clock.advance(31)
        model.load(tracked: tracked(8503), repository: repository)
        await model.waitForHydrationForTesting()
        #expect(function.detailCalls == 3)
        #expect(model.hydrationErrorMessage == nil)

        model.load(tracked: tracked(8503), repository: repository)
        await model.waitForHydrationForTesting()
        #expect(function.detailCalls == 3)
    }

    @Test("Library: an offline fetch served from the saved copy refetches on the next load")
    func librarySavedCopyOffline() async throws {
        let function = FollowUpFunction(showID: 8504, seasons: 2)
        let repository = try await primed(function)
        function.failDetailOffline(true)
        let model = LibraryViewModel()
        model.load(tracked: tracked(8504), repository: repository)
        await model.waitForHydrationForTesting()
        #expect(function.detailCalls == 2)
        #expect(model.hydrationErrorMessage != nil)

        function.failDetailOffline(false)
        model.load(tracked: tracked(8504), repository: repository)
        await model.waitForHydrationForTesting()
        #expect(function.detailCalls == 3)
        #expect(model.hydrationErrorMessage == nil)
    }
}

// MARK: - Air dates after a refresh (second review, item 2)

@MainActor
struct AirDateRefreshTests {
    @Test("An ongoing show passing its air date after a fresh refresh refreshes once, then waits 6 hours")
    func airDateTriggersOneRefresh() async throws {
        // Tomorrow (UTC), so the air date falls inside the airing tier's 2-day lease and cuts it off.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: .now)!
        let airDateText = tomorrow.formatted(Date.ISO8601FormatStyle().year().month().day())
        let airDate = try #require(DateParsing.parseTMDBDate(airDateText))

        let start = Date.now
        let clock = TestClock(start)
        let function = FollowUpFunction(showID: 8601, seasons: 1, checkedAt: start)
        function.scheduleNext(airDate: airDateText)
        let repository = repository(for: function)
        let model = ShowDetailViewModel(seedShow: seed(8601), now: { clock.now })
        await model.load(using: repository)
        #expect(function.detailCalls == 1)
        #expect(WatchGuideRelease.evidenceExpiry(model.show) == airDate)

        clock.set(airDate.addingTimeInterval(60))
        await model.load(using: repository)
        #expect(function.detailCalls == 2)

        // The server still vouches only for its earlier check, so evidence stays expired.
        clock.advance(3600)
        await model.load(using: repository)
        #expect(function.detailCalls == 2)
        clock.set(airDate.addingTimeInterval(60 + 6 * 3600 + 1))
        await model.load(using: repository)
        #expect(function.detailCalls == 3)
    }
}

// MARK: - Library season batches (second review, item 3)

@MainActor
struct LibraryBatchIsolationTests {
    @Test("Library: one season the server always 404s doesn't fail the others or bring the retry banner back")
    func librarySkipsTheBadSeason() async throws {
        // From the past up to now: the repository takes no evidence from the future.
        let clock = TestClock(.now.addingTimeInterval(-33 * 86400))
        let function = FollowUpFunction(showID: 8701, seasons: 3, checkedAt: clock.now)
        function.rejectSeasons(containing: 2)
        let repository = repository(for: function)
        let model = LibraryViewModel(now: { clock.now })
        model.load(tracked: tracked(8701), repository: repository)
        await model.waitForHydrationForTesting()
        #expect(function.seasonCalls == [[1, 2, 3], [1], [2], [3]])
        #expect(model.hydrationErrorMessage == nil)

        // Not due yet: no requests.
        model.load(tracked: tracked(8701), repository: repository)
        await model.waitForHydrationForTesting()
        #expect(function.seasonCalls.count == 4)

        // Past the closed tier's 32-day lease it re-hydrates. Seasons 1 and 3 are still cached
        // (the repository's cache follows the real clock), and season 2 is asked for once, not twice.
        clock.advance(33 * 86400)
        function.checkAgain(at: clock.now)
        model.load(tracked: tracked(8701), repository: repository)
        await model.waitForHydrationForTesting()
        #expect(function.detailCalls == 2)
        #expect(Array(function.seasonCalls.dropFirst(4)) == [[2]])
        #expect(model.hydrationErrorMessage == nil)
    }

    @Test("Library: a 429 while loading a failed batch one season at a time still stops")
    func libraryIsolationStopsOnRefusal() async throws {
        let function = FollowUpFunction(showID: 8702, seasons: 3)
        let repository = repository(for: function)
        let show = try await repository.showDetail(showID: 8702)
        // The batch 404s; then every single-season request is refused.
        function.rejectSeasons(containing: 2)
        function.failSeasonsAfterFirst(429)
        let verification = await WatchGuideRelease.verifySeasons(for: show, using: repository)
        #expect(verification.refused)
        #expect(function.seasonCalls == [[1, 2, 3], [1]])
    }
}

// MARK: - Tracked-list changes during a hold (second review, item 4)

@MainActor
struct HoldTrackedChangeTests {
    @Test("During a Retry-After hold, adding a show hydrates only that show")
    func holdHydratesOnlyNewShows() async throws {
        let clock = TestClock()
        let function = FollowUpFunction(showID: 8801, seasons: 1, more: [8802: 1, 8803: 1, 8804: 1, 8805: 1, 8806: 1])
        function.failSeasons(429, headers: ["Retry-After": "120"])
        let repository = repository(for: function)
        let model = LibraryViewModel(now: { clock.now })
        model.load(tracked: tracked(8801, 8802, 8803, 8804, 8805), repository: repository)
        await model.waitForHydrationForTesting()
        // The first chunk of four is refused; the fifth show is skipped.
        #expect(function.detailCalls(for: 8805) == 0)
        let firstRun = function.calls.count

        function.failSeasons(nil)
        clock.advance(10)
        model.load(tracked: tracked(8806, 8801, 8802, 8803, 8804, 8805), repository: repository)
        await model.waitForHydrationForTesting()
        #expect(function.detailCalls(for: 8806) == 1)
        #expect(function.seasonCalls(for: 8806) == 1)
        #expect(function.calls.count == firstRun + 2)

        clock.advance(111)
        model.load(tracked: tracked(8806, 8801, 8802, 8803, 8804, 8805), repository: repository)
        await model.waitForHydrationForTesting()
        #expect(function.detailCalls(for: 8805) == 1)
        #expect(function.seasonCalls(for: 8801) == 2)
    }
}

// MARK: - Final review (items B and C)

@MainActor
struct LibraryRefusalRaceTests {
    @Test("A tracked-list change that cancels a refused run doesn't hydrate the shows it hadn't reached")
    func cancelledRefusedRunKeepsTheRestWaiting() async throws {
        let clock = TestClock()
        let function = FollowUpFunction(showID: 8901, seasons: 1, more: [8902: 1, 8903: 1, 8904: 1, 8905: 1, 8906: 1])
        function.failSeasons(429, headers: ["Retry-After": "120"])
        // Hold 8904's detail so the refused run is still in its first chunk when it is cancelled.
        let (gate, open) = AsyncStream<Void>.makeStream()
        function.onDetail(for: 8904) { for await _ in gate {} }
        let repository = repository(for: function)
        let model = LibraryViewModel(now: { clock.now })
        model.load(tracked: tracked(8901, 8902, 8903, 8904, 8905), repository: repository)

        // Wait until the three refused results are processed (their details are on screen).
        var waited = 0
        while model.sections.flatMap(\.items).filter({ $0.hydratedShow != nil }).count < 3, waited < 400 {
            try await Task.sleep(for: .milliseconds(5))
            waited += 1
        }
        #expect(waited < 400)

        model.load(tracked: tracked(8906, 8901, 8902, 8903, 8904, 8905), repository: repository)
        open.finish()
        await model.waitForHydrationForTesting()
        #expect(function.detailCalls(for: 8906) == 1)
        #expect(function.detailCalls(for: 8905) == 0)
        #expect(function.detailCalls(for: 8904) == 1)
    }

    @Test("A show still on its saved copy is refetched when it is tracked again (remove, then Undo)")
    func savedCopyRefetchedAfterUndo() async throws {
        let function = FollowUpFunction(showID: 8951, seasons: 2)
        let repository = repository(for: function)
        _ = try await repository.showDetail(showID: 8951)
        function.failDetailOffline(true)
        let model = LibraryViewModel()
        model.load(tracked: tracked(8951), repository: repository)
        await model.waitForHydrationForTesting()
        #expect(function.detailCalls == 2)
        #expect(model.hydrationErrorMessage != nil)

        // LibraryView removes through the store, then Undo tracks the show again.
        model.load(tracked: [], repository: repository)
        await model.waitForHydrationForTesting()
        function.failDetailOffline(false)
        model.load(tracked: tracked(8951), repository: repository)
        await model.waitForHydrationForTesting()
        #expect(function.detailCalls == 3)
        #expect(model.hydrationErrorMessage == nil)
    }
}

@MainActor
private final class Counter {
    private(set) var value: Int?
    func set(_ newValue: Int) { value = newValue }
}

private extension JSONDecoder {
    static var snakeCase: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }
}

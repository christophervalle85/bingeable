import Foundation
import Testing
@testable import bingeable

@MainActor
struct CatalogEvidenceTests {
    private let reference = Date(timeIntervalSince1970: 1_800_000_000)

    private func mapped(
        status: String = "Ended", nextField: String = ",\"next_episode_to_air\":null",
        declaredSeasons: Int = 1, total: Int = 2, fetchedAt: Date? = nil
    ) throws -> Show {
        let data = Data("""
        {"id":1,"name":"Example","overview":"","genres":[],"status":"\(status)",
         "number_of_seasons":\(declaredSeasons),"number_of_episodes":\(total),
         "seasons":[{"season_number":1,"episode_count":2}]\(nextField)}
        """.utf8)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return TMDBShowRepository.mapDetail(try decoder.decode(TMDBShowDetailDTO.self, from: data),
                                            fetchedAt: fetchedAt ?? reference)
    }

    private func inventory(firstType: String = "standard", finalType: String? = "finale",
                           finalSeason: Int? = 1, finalDate: Date? = nil) -> [ShowEpisode] {
        let past = reference.addingTimeInterval(-86400 * 2)
        return [
            ShowEpisode(episodeNumber: 1, name: "One", airDate: past, overview: "", runtimeMinutes: 40,
                        seasonNumber: 1, episodeType: firstType),
            ShowEpisode(episodeNumber: 2, name: "Two", airDate: finalDate ?? past, overview: "", runtimeMinutes: 40,
                        seasonNumber: finalSeason, episodeType: finalType)
        ]
    }

    @Test func scheduledEpisodeIdentityIsIndependentOfItsAirDate() throws {
        for (field, eligible) in [
            (",\"next_episode_to_air\":null", true),
            ("", false),
            (",\"next_episode_to_air\":{}", false),
            (",\"next_episode_to_air\":{\"season_number\":1,\"episode_number\":3}", false),
            (",\"next_episode_to_air\":{\"season_number\":2,\"episode_number\":1}", true)
        ] {
            let show = try mapped(status: "Returning Series", nextField: field)
            let season = try #require(show.seasons?.first)
            #expect(WatchGuideRelease.isComplete(season, episodes: inventory(), for: show, asOf: reference) == eligible)
            #expect(!WatchGuideRelease.isFullSeries(show, completedSeasons: [1], asOf: reference))
        }
    }

    @Test func positiveSeasonAndWholeSeriesProofsRequireDifferentEvidence() throws {
        let finished = try mapped()
        let season = try #require(finished.seasons?.first)
        #expect(WatchGuideRelease.isComplete(season, episodes: inventory(), for: finished, asOf: reference))
        #expect(WatchGuideRelease.isFullSeries(finished, completedSeasons: [1], asOf: reference))

        for show in [try mapped(total: 3), try mapped(declaredSeasons: 2), try mapped(status: "Canceled")] {
            #expect(WatchGuideRelease.isComplete(season, episodes: inventory(), for: show, asOf: reference))
            #expect(!WatchGuideRelease.isFullSeries(show, completedSeasons: [1], asOf: reference))
        }

        for show in [try mapped(status: "Planned"), try mapped(status: "Pilot"),
                     // Ended with nothing scheduled is the closed tier: evidence older than its 32-day lease is stale.
                     try mapped(fetchedAt: reference.addingTimeInterval(-33 * 86400))] {
            #expect(!WatchGuideRelease.isComplete(season, episodes: inventory(), for: show, asOf: reference))
            #expect(!WatchGuideRelease.isFullSeries(show, completedSeasons: [1], asOf: reference))
        }

        for invalid in [inventory(firstType: "finale"), inventory(finalType: nil),
                        inventory(finalType: "mid_season"), inventory(finalSeason: 0),
                        inventory(finalDate: reference)] {
            #expect(!WatchGuideRelease.isComplete(season, episodes: invalid, for: finished, asOf: reference))
        }
    }

    @Test func appendedSeasonsDecodeOnlyMatchingSeasonDetails() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let json = Data("""
        {"name":"Example","season/1":{"season_number":1,"episodes":[{"season_number":1,"episode_number":1,"episode_type":"finale"}]},
         "season/2":{"season_number":3,"episodes":[]},"season/3":{"success":false}}
        """.utf8)
        let batch = try decoder.decode(TMDBSeasonBatchDTO.self, from: json)
        #expect(batch.seasons.keys.sorted() == [1])
        let dto = try #require(batch.seasons[1])
        let episode = try #require(TMDBShowRepository.mapSeasonEpisodes(dto.episodes).first)
        #expect(episode.seasonNumber == 1 && episode.episodeType == "finale")
    }
}

extension CatalogEvidenceTests {
    private actor RetriableRepository: ShowRepository {
        let show: Show
        let rows: [ShowEpisode]
        let failFirst: Bool
        private(set) var calls = 0
        init(show: Show, rows: [ShowEpisode], failFirst: Bool = true) {
            self.show = show
            self.rows = rows
            self.failFirst = failFirst
        }
        func trendingShows() async throws -> [Show] { [show] }
        func popularShows() async throws -> [Show] { [] }
        func searchShows(query: String) async throws -> [Show] { [] }
        func showDetail(showID: Int) async throws -> Show { show }
        func watchProviders(showID: Int) async throws -> [WatchProvider] { [] }
        func clearCache() async {}
        func seasonEpisodes(showID: Int, seasonNumber: Int) async throws -> [ShowEpisode] {
            calls += 1
            if failFirst && calls == 1 { throw TMDBError.invalidResponse }
            return rows
        }
    }

    @Test func discoverAndLibraryRetryMissingBatchesOnReentry() async throws {
        let show = try mapped(fetchedAt: .now)
        let rows = [1, 2].map {
            ShowEpisode(episodeNumber: $0, name: "Episode", airDate: .distantPast, overview: "", runtimeMinutes: 44,
                        seasonNumber: 1, episodeType: $0 == 2 ? "finale" : "standard")
        }
        let discover = DiscoverViewModel()
        let discoverRepo = RetriableRepository(show: show, rows: rows)
        await discover.load(using: discoverRepo)
        #expect(discover.completedSeasons[1] == [])
        await discover.load(using: discoverRepo)
        #expect(discover.completedSeasons[1] == [1])
        await discover.load(using: discoverRepo)
        #expect(await discoverRepo.calls == 2)

        let library = LibraryViewModel()
        let libraryRepo = RetriableRepository(show: show, rows: rows)
        let tracked = TrackedShow(id: 1, shelf: .waiting, addedAt: .now, updatedAt: .now,
                                  name: show.name, posterPath: nil, overview: "")
        library.load(tracked: [tracked], repository: libraryRepo)
        await library.waitForHydrationForTesting()
        #expect(library.hydrationErrorMessage != nil)
        library.load(tracked: [tracked], repository: libraryRepo)
        await library.waitForHydrationForTesting()
        #expect(library.guideSections.map(\.group).contains(.readyNow))
        #expect(library.hydrationErrorMessage == nil)
        #expect(await libraryRepo.calls == 2)

        let empty = RetriableRepository(show: show, rows: [], failFirst: false)
        let emptyModel = DiscoverViewModel()
        await emptyModel.load(using: empty)
        await emptyModel.load(using: empty)
        #expect(await empty.calls == 1)
    }
}

private final class DelayedSeasonProtocol: URLProtocol, @unchecked Sendable {
    actor Gate {
        private var first: CheckedContinuation<Void, Never>?
        private var started: CheckedContinuation<Void, Never>?
        private var calls = 0

        func waitForFirst() async {
            if calls == 0 { await withCheckedContinuation { started = $0 } }
        }

        func response() async -> String {
            calls += 1
            let firstRequest = calls == 1
            if firstRequest {
                await withCheckedContinuation { continuation in
                    first = continuation
                    started?.resume()
                    started = nil
                }
            }
            return firstRequest ? "obsolete" : "current"
        }

        func release() { first?.resume(); first = nil }
    }
    static let gate = Gate()
    static let detailGate = Gate()
    nonisolated override class func canInit(with request: URLRequest) -> Bool { true }
    nonisolated override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    nonisolated override func stopLoading() {}
    nonisolated override func startLoading() {
        Task {
            let isSeason = request.url?.path.contains("/season/") == true
            let gate = isSeason ? Self.gate : Self.detailGate
            let name = await gate.response()
            let payload = isSeason
                ? #"{"season_number":1,"episodes":[{"season_number":1,"episode_number":1,"name":"\#(name)"}]}"#
                : #"{"id":1,"name":"\#(name)","overview":"","genres":[],"next_episode_to_air":null}"#
            let body = Data(payload.utf8)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}

extension CatalogEvidenceTests {
    @Test func invalidatedSeasonRequestCannotRestoreOrReturnOldRows() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DelayedSeasonProtocol.self]
        let client = TMDBClient(apiKey: "fixture", session: URLSession(configuration: config))
        let repository = TMDBShowRepository(client: client, detailCache: ShowDetailCache(fileManager: IsolatedCacheDirectory()),
                                            regionProvider: DeviceRegionProvider())
        let old = Task { try await repository.seasonEpisodes(showID: 1, seasonNumber: 1) }
        await DelayedSeasonProtocol.gate.waitForFirst()
        await repository.clearCache()
        let current = Task { try await repository.seasonEpisodes(showID: 1, seasonNumber: 1) }
        await DelayedSeasonProtocol.gate.release()
        await #expect(throws: CancellationError.self) { try await old.value }
        let newRows = try await current.value
        #expect(newRows.first?.name == "current")
        let cached = try await repository.seasonEpisodes(showID: 1, seasonNumber: 1)
        #expect(cached.first?.name == "current")
    }
}

private final class IsolatedCacheDirectory: FileManager, @unchecked Sendable {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    override func urls(for directory: FileManager.SearchPathDirectory, in domainMask: FileManager.SearchPathDomainMask) -> [URL] {
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        return [self.directory]
    }
}

extension CatalogEvidenceTests {
    @Test func invalidatedDetailRequestCannotReplaceNewMetadata() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DelayedSeasonProtocol.self]
        let client = TMDBClient(apiKey: "fixture", session: URLSession(configuration: config))
        let cache = ShowDetailCache(fileManager: IsolatedCacheDirectory())
        let repository = TMDBShowRepository(client: client, detailCache: cache, regionProvider: DeviceRegionProvider())
        let old = Task { try await repository.showDetail(showID: 1) }
        await DelayedSeasonProtocol.detailGate.waitForFirst()
        await repository.clearCache()
        let current = try await repository.showDetail(showID: 1)
        await DelayedSeasonProtocol.detailGate.release()
        await #expect(throws: CancellationError.self) { try await old.value }
        #expect(current.name == "current")
        #expect(await cache.value(for: 1)?.name == "current")
    }
}

private final class ShowDetailIdentityProtocol: URLProtocol, @unchecked Sendable {
    nonisolated override class func canInit(with request: URLRequest) -> Bool { true }
    nonisolated override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    nonisolated override func stopLoading() {}
    nonisolated override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let identity = url.lastPathComponent == "3" ? "" : #""id":2,"#
        let payload = #"{\#(identity)"name":"Fixture show","overview":"","genres":[],"next_episode_to_air":null,"season/2":{"season_number":2,"episodes":[{"season_number":2,"episode_number":1}]}}"#
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension CatalogEvidenceTests {
    @Test func mismatchedShowDetailNeverReturnsOrCachesTheWrongShow() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ShowDetailIdentityProtocol.self]
        let origin = try #require(URL(string: "https://catalog-fixture.invalid"))
        let client = TMDBClient(apiKey: "fixture", baseURL: origin, session: URLSession(configuration: config))
        let cache = ShowDetailCache(fileManager: IsolatedCacheDirectory())
        let repository = TMDBShowRepository(client: client, detailCache: cache, regionProvider: DeviceRegionProvider())

        let error = await #expect(throws: TMDBError.self) {
            try await repository.showDetail(showID: 1)
        }
        let rejected = if case .invalidResponse? = error { true } else { false }
        #expect(rejected)
        #expect(await cache.value(for: 1) == nil)
        #expect(await cache.value(for: 2) == nil)

        let saved = try mapped()
        await cache.set(saved)
        #expect(try await repository.showDetail(showID: 1) == saved)
        #expect(await cache.value(for: 1) == saved)
        #expect(await cache.value(for: 2) == nil)
    }
}

extension CatalogEvidenceTests {
    // Fixture responses supply ID 2 for requests 1 and 2, and omit it for request 3.
    @Test(arguments: [(1, false), (2, true), (3, true)])
    func batchRejectsOnlyExplicitlyMismatchedShowIDs(_ showID: Int, _ accepted: Bool) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ShowDetailIdentityProtocol.self]
        let origin = try #require(URL(string: "https://catalog-fixture.invalid"))
        let client = TMDBClient(apiKey: "fixture", baseURL: origin, session: URLSession(configuration: config))
        let repository = TMDBShowRepository(client: client, detailCache: ShowDetailCache(fileManager: IsolatedCacheDirectory()),
                                            regionProvider: DeviceRegionProvider())

        let rows = await repository.seasonEpisodes(showID: showID, seasonNumbers: [2])
        #expect(rows[2]?.map(\.episodeNumber) == (accepted ? [1] : nil))
    }
}

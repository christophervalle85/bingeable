import Foundation
import Testing
@testable import bingeable

@MainActor
struct WatchGuideReleaseTests {
    private let past = Date(timeIntervalSince1970: 1_650_000_000)

    @Test("Ended titles with season gaps stay out of One-season stories and omit incomplete totals")
    func endedTitlesDoNotInferCountsFromIncompleteMetadata() {
        let missingStart = show(id: 1, status: .ended, seasons: [(2, 8)])
        let gapped = show(id: 2, status: .ended, seasons: [(1, 7), (3, 8)])
        let missingCount = show(id: 3, status: .ended, seasons: [(1, 7), (2, nil)])
        let oneSeason = show(id: 4, status: .ended, seasons: [(1, 6)])
        let catalog = DiscoverGuideCatalog(shows: [missingStart, gapped, missingCount, oneSeason], completedSeasons: [oneSeason.id: [1]])

        #expect(WatchGuideRelease.listedSeasonCount(for: missingStart) == nil)
        #expect(WatchGuideRelease.listedSeasonCount(for: gapped) == nil)
        #expect(catalog.fact(for: missingStart) == "Series ended · Readiness unconfirmed")
        #expect(catalog.fact(for: gapped) == "Series ended · Readiness unconfirmed")
        #expect(catalog.fact(for: missingCount) == "Series ended · Readiness unconfirmed")
        #expect(catalog.fact(for: oneSeason) == "6 episodes")
        let rows = catalog.rows(for: catalog.shows)
        #expect(rows.first(where: { $0.id == "one-season" })?.shows.map(\.id) == [oneSeason.id])
        #expect(Set(rows.first(where: { $0.id == "more" })?.shows.map(\.id) ?? []) == [1, 2, 3])
    }

    @Test("Detail omits whole-series commitments when the catalog skips a season")
    func endedCommitmentRequiresEverySeason() async {
        let ended = show(status: .ended, seasons: [(1, 2), (3, 2)])
        let repository = EpisodeRepository(show: ended, episodes: [1: airedEpisodes(season: 1), 3: airedEpisodes(season: 3)])
        let viewModel = ShowDetailViewModel(seedShow: ended)
        await viewModel.load(using: repository)

        #expect(viewModel.verifiedSeasons.map(\.number) == [1, 3])
        #expect(viewModel.commitmentSeasons.isEmpty)
    }

    @Test("Detail commitments use the verified continuous run or the latest single complete season", arguments: [true, false])
    func continuingCommitmentReflectsVerifiedSeasonSpan(continuous: Bool) async {
        let continuing = show(status: .returningSeries, seasons: [(1, 2), (2, 2), (3, 2)])
        let second = airedEpisodes(season: 2)
        let seasonTwo = continuous ? second : Array(second.prefix(1))
        let repository = EpisodeRepository(show: continuing, episodes: [1: airedEpisodes(season: 1), 2: seasonTwo, 3: airedEpisodes(season: 3)])
        let viewModel = ShowDetailViewModel(seedShow: continuing)
        await viewModel.load(using: repository)

        #expect(viewModel.commitmentSeasons.map(\.number) == (continuous ? [1, 2, 3] : [3]))
        #expect(viewModel.commitmentSeasons.map(\.episodeCount) == (continuous ? [2, 2, 2] : [2]))
        #expect(viewModel.commitmentSeasons.map(\.runtimeMinutes) == (continuous ? [90, 90, 90] : [90]))
    }

    @Test("Duplicate season metadata cannot be used for Discover or Detail totals")
    func duplicateSeasonMetadataIsAmbiguous() async {
        let duplicateFirst = show(status: .returningSeries, seasons: [(1, 2), (1, 2), (2, 2)])
        let duplicateLast = show(status: .ended, seasons: [(1, 2), (2, 2), (2, 3)])
        let repository = EpisodeRepository(show: duplicateFirst, episodes: [1: airedEpisodes(season: 1), 2: airedEpisodes(season: 2)])
        let viewModel = ShowDetailViewModel(seedShow: duplicateFirst)
        await viewModel.load(using: repository)

        #expect(WatchGuideRelease.listedSeasonCount(for: duplicateLast) == nil)
        let catalog = DiscoverGuideCatalog(shows: [duplicateLast], completedSeasons: [:])
        #expect(catalog.rows(for: catalog.shows).map(\.id) == ["more"])
        #expect(catalog.fact(for: duplicateLast) == "Series ended · Readiness unconfirmed")
        #expect(viewModel.releasedSeasons.map(\.seasonNumber) == [2])
        #expect(viewModel.verifiedSeasons.map(\.number) == [2])
        #expect(viewModel.commitmentSeasons.map(\.runtimeMinutes) == [90])
        #expect(await repository.seasonRequestCount == 1)
    }

    @Test("Returning during cancellation waits for the old request and resumes Detail verification")
    func overlappingEpisodeLoadCanResume() async {
        let continuing = show(status: .returningSeries, seasons: [(1, 2)])
        let started = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { started.continuation.finish() }
        let repository = EpisodeRepository(
            show: continuing,
            episodes: [1: airedEpisodes(season: 1)],
            firstRequestStarted: started.continuation
        )
        let viewModel = ShowDetailViewModel(seedShow: continuing)
        let initialLoad = Task { await viewModel.load(using: repository) }
        var start = started.stream.makeAsyncIterator()
        _ = await start.next()
        initialLoad.cancel()

        // Run the new caller through its first suspension before releasing the canceled request.
        let replacement = Task.immediate { @MainActor in await viewModel.load(using: repository) }
        #expect(viewModel.isLoading)
        #expect(viewModel.verifiedSeasons.isEmpty)
        await repository.finishFirstRequest()
        await initialLoad.value
        await replacement.value

        #expect(viewModel.commitmentSeasons.map(\.number) == [1])
        #expect(await repository.seasonRequestCount == 2)
    }

    private func show(id: Int = 1, status: ShowStatus, seasons: [(Int, Int?)]) -> Show {
        Show(
            id: id,
            name: "Example show \(id)",
            posterPath: nil,
            overview: "",
            genres: [],
            status: status,
            lastAirDate: past,
            nextEpisodeAirDate: nil,
            airedEpisodeCount: nil,
            seasons: seasons.map { number, count in
                ShowSeason(seasonNumber: number, name: "Season \(number)", airDate: past, episodeCount: count)
            },
            declaredSeasonCount: seasons.map(\.0).max(),
            declaredEpisodeCount: nil,
            nextEpisodeEvidence: .noneScheduled,
            evidenceFetchedAt: .now
        )
    }

    private func airedEpisodes(season: Int) -> [ShowEpisode] {
        [
            ShowEpisode(episodeNumber: 1, name: "First episode", airDate: past, overview: "", runtimeMinutes: 44, seasonNumber: season, episodeType: "standard"),
            ShowEpisode(episodeNumber: 2, name: "Finale", airDate: past.addingTimeInterval(604_800), overview: "", runtimeMinutes: 46, seasonNumber: season, episodeType: "finale")
        ]
    }

    private actor EpisodeRepository: ShowRepository {
        let show: Show
        let episodes: [Int: [ShowEpisode]]
        let firstRequestStarted: AsyncStream<Void>.Continuation?
        private var firstRequestCompletion: CheckedContinuation<Void, Never>?
        private(set) var seasonRequestCount = 0

        init(
            show: Show,
            episodes: [Int: [ShowEpisode]],
            firstRequestStarted: AsyncStream<Void>.Continuation? = nil
        ) {
            self.show = show
            self.episodes = episodes
            self.firstRequestStarted = firstRequestStarted
        }

        func trendingShows() async throws -> [Show] { [] }
        func popularShows() async throws -> [Show] { [] }
        func searchShows(query: String) async throws -> [Show] { [] }
        func showDetail(showID: Int) async throws -> Show { show }
        func watchProviders(showID: Int) async throws -> [WatchProvider] { [] }
        func clearCache() async {}

        func seasonEpisodes(showID: Int, seasonNumber: Int) async throws -> [ShowEpisode] {
            seasonRequestCount += 1
            if seasonRequestCount == 1, let firstRequestStarted {
                await withCheckedContinuation { completion in
                    firstRequestCompletion = completion
                    firstRequestStarted.yield(())
                }
                try Task.checkCancellation()
            }
            return episodes[seasonNumber] ?? []
        }

        func finishFirstRequest() {
            firstRequestCompletion?.resume()
            firstRequestCompletion = nil
        }
    }
}

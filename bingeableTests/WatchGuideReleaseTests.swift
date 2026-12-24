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

    // MARK: - Freshness follows the evidence tier leases (spec R4, decision D1)

    private static let day: TimeInterval = 86_400

    @Test("AC 4: a closed show is still Ready 29 days after its evidence")
    func closedShowReadyAtTwentyNineDays() {
        let fetched = Date.now.addingTimeInterval(-29 * Self.day)
        let closed = tierShow(status: .ended, lastAirDate: past, fetched: fetched)
        #expect(WatchGuideRelease.hasFreshEvidence(closed, asOf: fetched.addingTimeInterval(29 * Self.day)))
        #expect(BingeableEvaluator.evaluate(show: closed, completedSeasons: [1, 2]) == .ready)
    }

    @Test("AC 4: closed evidence expires 32 days after it was fetched", arguments: ["Ended", "Canceled"])
    func closedLeaseBoundary(status: String) {
        let fetched = Date(timeIntervalSince1970: 1_790_000_000)
        let closed = tierShow(status: ShowStatus(tmdbValue: status), lastAirDate: past, fetched: fetched)
        #expect(WatchGuideRelease.evidenceExpiry(closed) == fetched.addingTimeInterval(32 * Self.day))
        #expect(WatchGuideRelease.hasFreshEvidence(closed, asOf: fetched.addingTimeInterval(32 * Self.day - 1)))
        #expect(!WatchGuideRelease.hasFreshEvidence(closed, asOf: fetched.addingTimeInterval(32 * Self.day)))
        #expect(!WatchGuideRelease.hasFreshEvidence(closed, asOf: fetched.addingTimeInterval(32 * Self.day + 1)))
    }

    @Test("AC 4: a finished show with an undated announced episode, or no next-episode evidence, gets the open 9-day lease",
          arguments: [
              (ShowStatus.ended, NextEpisodeEvidence?.some(.announced(seasonNumber: 3, episodeNumber: 1))),
              (.canceled, .some(.announced(seasonNumber: 3, episodeNumber: 1))),
              (.ended, nil),
              (.canceled, nil),
          ] as [(ShowStatus, NextEpisodeEvidence?)])
    func finishedButNotSettledLease(status: ShowStatus, evidence: NextEpisodeEvidence?) {
        let fetched = Date(timeIntervalSince1970: 1_790_000_000)
        let show = tierShow(status: status, lastAirDate: past, fetched: fetched, evidence: .some(evidence))
        #expect(WatchGuideRelease.evidenceExpiry(show) == fetched.addingTimeInterval(9 * Self.day))
        #expect(WatchGuideRelease.hasFreshEvidence(show, asOf: fetched.addingTimeInterval(9 * Self.day - 1)))
        #expect(!WatchGuideRelease.hasFreshEvidence(show, asOf: fetched.addingTimeInterval(9 * Self.day)))
        // The closed lease would still have 23 days to run here.
        #expect(!WatchGuideRelease.hasFreshEvidence(show, asOf: fetched.addingTimeInterval(29 * Self.day)))
    }

    @Test("An airing show's evidence lasts 2 days, including a finished show whose finale aired this week",
          arguments: ["Returning Series", "Ended", "Canceled"])
    func airingLeaseBoundary(status: String) {
        let fetched = Date(timeIntervalSince1970: 1_790_000_000)
        let airing = tierShow(status: ShowStatus(tmdbValue: status), lastAirDate: fetched.addingTimeInterval(-3 * Self.day), fetched: fetched)
        #expect(WatchGuideRelease.evidenceExpiry(airing) == fetched.addingTimeInterval(2 * Self.day))
        #expect(WatchGuideRelease.hasFreshEvidence(airing, asOf: fetched.addingTimeInterval(2 * Self.day - 1)))
        #expect(!WatchGuideRelease.hasFreshEvidence(airing, asOf: fetched.addingTimeInterval(2 * Self.day)))
    }

    @Test("An open show's evidence lasts 9 days")
    func openLeaseBoundary() {
        let fetched = Date(timeIntervalSince1970: 1_790_000_000)
        let open = tierShow(status: .returningSeries, lastAirDate: past, fetched: fetched)
        #expect(WatchGuideRelease.evidenceExpiry(open) == fetched.addingTimeInterval(9 * Self.day))
        #expect(WatchGuideRelease.hasFreshEvidence(open, asOf: fetched.addingTimeInterval(9 * Self.day - 1)))
        #expect(!WatchGuideRelease.hasFreshEvidence(open, asOf: fetched.addingTimeInterval(9 * Self.day)))
    }

    @Test("The next air date still cuts evidence off before the lease ends")
    func nextAirDateCutOffStays() {
        let fetched = Date(timeIntervalSince1970: 1_790_000_000)
        // Airing (next episode within 7 days): the air date comes before the 2-day lease.
        let soon = fetched.addingTimeInterval(12 * 3_600)
        let airing = tierShow(status: .returningSeries, lastAirDate: past, next: soon, fetched: fetched)
        #expect(WatchGuideRelease.evidenceExpiry(airing) == soon)
        #expect(WatchGuideRelease.hasFreshEvidence(airing, asOf: soon.addingTimeInterval(-1)))
        #expect(!WatchGuideRelease.hasFreshEvidence(airing, asOf: soon))

        // Open (next episode 20 days out): the 9-day lease comes first.
        let later = fetched.addingTimeInterval(20 * Self.day)
        let open = tierShow(status: .returningSeries, lastAirDate: past, next: later, fetched: fetched)
        #expect(WatchGuideRelease.evidenceExpiry(open) == fetched.addingTimeInterval(9 * Self.day))
    }

    // MARK: - Seasons that come out in one day

    /// Midnight UTC of the release day, as every air date is stored.
    private let releaseDay = Date(timeIntervalSince1970: 1_728_000_000)
    private static let hour: TimeInterval = 3_600
    private let central = TimeZone(secondsFromGMT: -6 * 3_600)!
    private let tokyo = TimeZone(secondsFromGMT: 9 * 3_600)!

    @Test("A season that came out in one day is complete from the start of that day where the person is")
    func oneDaySeason() {
        let show = streamed(at: releaseDay)
        func isComplete(_ time: Date, _ zone: TimeZone) -> Bool {
            WatchGuideRelease.isComplete(show.seasons![1], episodes: dropped([0, 0, 0]), for: show, asOf: time, timeZone: zone)
        }
        #expect(!isComplete(releaseDay.addingTimeInterval(-1), .gmt))
        #expect(isComplete(releaseDay, .gmt))
        // The evening before in Chicago.
        #expect(!isComplete(releaseDay.addingTimeInterval(6 * Self.hour - 1), central))
        #expect(isComplete(releaseDay.addingTimeInterval(6 * Self.hour), central))
        // Already the release day in Tokyo, but not yet in UTC.
        #expect(!isComplete(releaseDay.addingTimeInterval(-Self.hour), tokyo))
        #expect(isComplete(releaseDay, tokyo))
    }

    @Test("It is complete too while its episodes are still listed as the next ones, but not with a later one scheduled")
    func oneDaySeasonStillListedAsNext() {
        let now = releaseDay.addingTimeInterval(12 * Self.hour)
        for (next, episode, isComplete) in [(0.0, 1, true), (0, 3, true), (7, 4, false)] {
            let show = streamed(
                at: now, next: releaseDay.addingTimeInterval(next * Self.day),
                evidence: .announced(seasonNumber: 2, episodeNumber: episode)
            )
            #expect(WatchGuideRelease.isComplete(
                show.seasons![1], episodes: dropped([0, 0, 0]), for: show, asOf: now, timeZone: .gmt
            ) == isComplete)
        }
    }

    @Test("Any other season is complete only from the day after its last episode", arguments: [[-14, -7, 0], [-1, -1, 0], [0, 0, 7]])
    func otherSeasons(days: [Double]) {
        let last = releaseDay.addingTimeInterval(days[2] * Self.day)
        let show = streamed(at: last)
        func isComplete(_ time: Date) -> Bool {
            WatchGuideRelease.isComplete(show.seasons![1], episodes: dropped(days), for: show, asOf: time, timeZone: .gmt)
        }
        #expect(!isComplete(last.addingTimeInterval(24 * Self.hour - 1)))
        #expect(isComplete(last.addingTimeInterval(24 * Self.hour)))
    }

    @Test("A first episode listed alone isn't a season that came out in one day")
    func onlyTheFirstEpisodeListed() {
        let show = streamed(at: releaseDay, episodeCount: 1)
        let premiere = ShowEpisode(
            episodeNumber: 1, name: "Premiere", airDate: releaseDay, overview: "", runtimeMinutes: 40,
            seasonNumber: 2, episodeType: "standard"
        )
        #expect(!WatchGuideRelease.isComplete(show.seasons![1], episodes: [premiere], for: show, asOf: releaseDay, timeZone: .gmt))
    }

    @Test("A season is looked up on its release day, and marked complete on the show's page")
    func releaseDayOnTheShowPage() async {
        // Noon UTC, when the day has begun almost everywhere.
        let show = streamed(at: releaseDay.addingTimeInterval(12 * Self.hour), isSample: true)
        let repository = EpisodeRepository(show: show, episodes: [1: airedEpisodes(season: 1), 2: dropped([0, 0, 0])])
        let viewModel = ShowDetailViewModel(seedShow: show)
        await viewModel.load(using: repository)
        #expect(viewModel.verifiedSeasons.map(\.number) == [1, 2])
        #expect(await WatchGuideRelease.verifySeasons(for: show, using: repository).completed == [1, 2])
    }

    @Test("The page tells the Library that a season is complete, once it says so")
    func pageTopics() async {
        let today = Date(timeIntervalSince1970: (Date.now.timeIntervalSince1970 / Self.day).rounded(.down) * Self.day)
        let finale = today.addingTimeInterval(-2 * Self.day)
        let show = Show(
            id: 1, name: "Weekly", posterPath: nil, overview: "", genres: [], status: .returningSeries,
            lastAirDate: finale, nextEpisodeAirDate: nil, airedEpisodeCount: nil,
            seasons: [ShowSeason(seasonNumber: 1, name: "Season 1", airDate: finale.addingTimeInterval(-40 * Self.day), episodeCount: 2)],
            nextEpisodeEvidence: .noneScheduled, evidenceFetchedAt: .now
        )
        let episodes = [finale.addingTimeInterval(-7 * Self.day), finale].enumerated().map { index, date in
            ShowEpisode(
                episodeNumber: index + 1, name: "", airDate: date, overview: "", runtimeMinutes: 40, seasonNumber: 1,
                episodeType: index == 1 ? "finale" : "standard"
            )
        }
        let viewModel = ShowDetailViewModel(seedShow: show)
        #expect(viewModel.newsTopics == [])
        await viewModel.load(using: EpisodeRepository(show: show, episodes: [1: episodes]))
        #expect(viewModel.newsTopics == ["out-1"])
    }

    private func streamed(
        at time: Date, next: Date? = nil, evidence: NextEpisodeEvidence = .noneScheduled, episodeCount: Int = 3,
        isSample: Bool = false
    ) -> Show {
        Show(
            id: 1, name: "Streamed", posterPath: nil, overview: "", genres: [], status: .returningSeries,
            lastAirDate: releaseDay, nextEpisodeAirDate: next, airedEpisodeCount: nil,
            seasons: [
                ShowSeason(seasonNumber: 1, name: "Season 1", airDate: past, episodeCount: 2),
                ShowSeason(seasonNumber: 2, name: "Season 2", airDate: releaseDay, episodeCount: episodeCount)
            ],
            declaredSeasonCount: 2, declaredEpisodeCount: nil, nextEpisodeEvidence: evidence,
            evidenceFetchedAt: time.addingTimeInterval(-11 * Self.hour), sampleSnapshotDate: isSample ? time : nil
        )
    }

    /// Season 2, each episode this many days after the release.
    private func dropped(_ days: [Double]) -> [ShowEpisode] {
        days.enumerated().map { index, day in
            ShowEpisode(
                episodeNumber: index + 1, name: "Episode \(index + 1)",
                airDate: releaseDay.addingTimeInterval(day * Self.day), overview: "", runtimeMinutes: 40,
                seasonNumber: 2, episodeType: index == days.count - 1 ? "finale" : "standard"
            )
        }
    }

    /// `evidence` defaults to `.noneScheduled` without a next date and an announced episode with one;
    /// pass `.some(nil)` for a show whose source didn't say.
    private func tierShow(status: ShowStatus, lastAirDate: Date, next: Date? = nil, fetched: Date,
                          evidence: NextEpisodeEvidence?? = nil) -> Show {
        Show(
            id: 31,
            name: "Lease example",
            posterPath: nil,
            overview: "",
            genres: [],
            status: status,
            lastAirDate: lastAirDate,
            nextEpisodeAirDate: next,
            airedEpisodeCount: 16,
            seasons: [
                ShowSeason(seasonNumber: 1, name: "Season 1", airDate: past, episodeCount: 8),
                ShowSeason(seasonNumber: 2, name: "Season 2", airDate: past, episodeCount: 8)
            ],
            declaredSeasonCount: 2,
            declaredEpisodeCount: 16,
            nextEpisodeEvidence: evidence ?? (next == nil ? .noneScheduled : .announced(seasonNumber: 3, episodeNumber: 1)),
            evidenceFetchedAt: fetched
        )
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

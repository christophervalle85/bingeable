import Foundation
import Testing
@testable import bingeable

/// The opening hold (spec §5.1): sections stay hidden until the detail and the first seasons
/// batch are in, or until the 700 ms limit, and a fresh snapshot opens fully drawn.
@MainActor
struct ShowDetailOpeningTests {
    private let past = Date(timeIntervalSince1970: 1_650_000_000)

    @Test("Sections reveal once the detail, first seasons batch and providers finish, before the limit")
    func revealsWhenReady() async {
        let sleeper = ManualSleeper()
        let providerGate = ManualSleeper()
        let repository = CountingRepository(
            show: show(), episodes: [1: episodes(season: 1), 2: episodes(season: 2)],
            availability: netflix, providerGate: providerGate
        )
        let model = ShowDetailViewModel(seedShow: show(), sleep: sleeper.sleep)
        let hold = Task { await model.holdForReveal() }
        await sleeper.waitForRequests(1)
        #expect(await sleeper.requested == [700_000_000])
        #expect(!model.isRevealed)
        #expect(model.isCheckingDetails)
        let providers = Task { await model.loadWatchAvailability(using: repository) }
        await providerGate.waitForRequests(1)

        await model.load(using: repository)

        // Detail and seasons are in, but the provider lookup is still out and the limit hasn't passed.
        #expect(!model.isRevealed)
        await providerGate.releaseAll()
        await providers.value

        #expect(model.isRevealed)
        #expect(model.whereToWatchStartsOpen)
        #expect(!model.isCheckingDetails)
        #expect(model.verifiedSeasons.map(\.number) == [1, 2])
        // The limit is still pending; it must not matter once revealed.
        #expect(await sleeper.pendingCount == 1)
        hold.cancel()
        await hold.value
        #expect(model.isRevealed)
    }

    @Test("Sections reveal at the limit with placeholders when the detail hangs, then fill in")
    func revealsAtLimitWhenDetailHangs() async {
        let sleeper = ManualSleeper()
        let gate = ManualSleeper()
        let repository = CountingRepository(show: show(), episodes: [1: episodes(season: 1), 2: episodes(season: 2)], detailGate: gate)
        let model = ShowDetailViewModel(seedShow: show(), sleep: sleeper.sleep)
        let load = Task { await model.load(using: repository) }
        await gate.waitForRequests(1)
        let hold = Task { await model.holdForReveal() }
        await sleeper.waitForRequests(1)
        #expect(!model.isRevealed)

        await sleeper.releaseAll()
        await hold.value

        #expect(model.isRevealed)
        #expect(model.isCheckingDetails)
        #expect(ShowDetailPresentation.commitment(model.commitmentSeasons, isChecking: model.isCheckingDetails) == .checking)
        #expect(ShowDetailPresentation.statusLine(
            show: model.show, verifiedSeasons: [], isFullSeries: false, isChecking: model.isCheckingDetails
        ) == "Checking seasons · Ended")

        await gate.releaseAll()
        await load.value
        #expect(!model.isCheckingDetails)
        #expect(model.isFullSeries)
    }

    @Test("Providers arriving after the reveal fill in without opening Where to watch")
    func lateProvidersKeepTheSectionClosed() async {
        let sleeper = ManualSleeper()
        let providerGate = ManualSleeper()
        let repository = CountingRepository(
            show: show(), episodes: [1: episodes(season: 1), 2: episodes(season: 2)],
            availability: netflix, providerGate: providerGate
        )
        let model = ShowDetailViewModel(seedShow: show(), sleep: sleeper.sleep)
        let hold = Task { await model.holdForReveal() }
        let providers = Task { await model.loadWatchAvailability(using: repository) }
        await providerGate.waitForRequests(1)
        await model.load(using: repository)
        #expect(!model.isRevealed)

        await sleeper.waitForRequests(1)
        await sleeper.releaseAll()
        await hold.value
        #expect(model.isRevealed)
        #expect(!model.whereToWatchStartsOpen)

        await providerGate.releaseAll()
        await providers.value
        #expect(model.watchAvailability == netflix)
        #expect(!model.whereToWatchStartsOpen)
    }

    @Test("A fresh snapshot opens fully drawn at init and makes no repository calls")
    func freshSnapshotRevealsAtInit() async {
        let store = ShowDetailSnapshotStore()
        let availability = WatchAvailability.regional(country: "US", providers: [WatchProvider(id: 8, name: "Netflix", logoPath: nil)], link: nil)
        store.store(ShowDetailSnapshot(
            show: show(),
            episodesBySeason: [1: episodes(season: 1), 2: episodes(season: 2)],
            lastRefreshAt: .now,
            watchAvailability: availability
        ))
        let repository = CountingRepository(show: show(), episodes: [:])
        let sleeper = ManualSleeper()

        let model = ShowDetailViewModel(seedShow: show(), snapshots: store, sleep: sleeper.sleep)

        #expect(model.isRevealed)
        #expect(!model.isCheckingDetails)
        #expect(model.isFullSeries)
        #expect(model.selectedSeasonNumber == 1)
        #expect(model.watchAvailability == availability)

        await model.holdForReveal()
        await model.load(using: repository)
        await model.loadWatchAvailability(using: repository)

        #expect(await sleeper.requested.isEmpty)
        #expect(await repository.calls == 0)
    }

    @Test("A stale snapshot is dropped and the show loads as usual")
    func staleSnapshotLoads() async {
        let store = ShowDetailSnapshotStore()
        // Past the longest evidence lease (32 days), whatever tier the show falls in.
        let old = Date.now.addingTimeInterval(-60 * 86_400)
        store.store(ShowDetailSnapshot(
            show: show(evidenceFetchedAt: old),
            episodesBySeason: [1: episodes(season: 1), 2: episodes(season: 2)],
            lastRefreshAt: old,
            watchAvailability: nil
        ))
        let repository = CountingRepository(show: show(), episodes: [1: episodes(season: 1), 2: episodes(season: 2)])

        let model = ShowDetailViewModel(seedShow: show(evidenceFetchedAt: old), snapshots: store, sleep: ManualSleeper().sleep)

        #expect(!model.isRevealed)
        #expect(model.seasonEpisodesByNumber.isEmpty)
        #expect(store.snapshot(for: 9201) == nil)

        await model.load(using: repository)
        await model.loadWatchAvailability(using: repository)

        #expect(model.isRevealed)
        #expect(await repository.calls > 0)
        #expect(store.snapshot(for: 9201)?.episodesBySeason.keys.sorted() == [1, 2])
    }

    @Test("A load with a failed season is not stored, and drops an earlier snapshot")
    func failedSeasonIsNotStored() async {
        let store = ShowDetailSnapshotStore()
        let repository = CountingRepository(show: show(), episodes: [1: episodes(season: 1)], failingSeasons: [2])
        let model = ShowDetailViewModel(seedShow: show(), snapshots: store, sleep: ManualSleeper().sleep)
        // Stored after init (as another open copy of the screen would), so this load still runs.
        store.store(completeSnapshot())
        #expect(store.snapshot(for: 9201) != nil)

        await model.load(using: repository)
        await model.loadWatchAvailability(using: repository)

        #expect(model.failedSeasons == [2])
        #expect(model.isRevealed)
        #expect(store.snapshot(for: 9201) == nil)
    }

    @Test("A cancelled load leaves the reveal, the checking state and the store alone")
    func cancelledLoadChangesNothing() async {
        let store = ShowDetailSnapshotStore()
        let gate = ManualSleeper()
        let repository = CountingRepository(show: show(), episodes: [1: episodes(season: 1), 2: episodes(season: 2)], detailGate: gate)
        let model = ShowDetailViewModel(seedShow: show(), snapshots: store, sleep: ManualSleeper().sleep)
        store.store(completeSnapshot())
        let providers = Task { await model.loadWatchAvailability(using: repository) }
        await providers.value

        let load = Task { await model.load(using: repository) }
        await gate.waitForRequests(1)
        load.cancel()
        await load.value

        #expect(!model.isRevealed)
        #expect(model.isCheckingDetails)
        #expect(!model.isLoading)
        #expect(model.seasonEpisodesByNumber.isEmpty)
        #expect(store.snapshot(for: 9201) != nil)
        #expect(await repository.seasonRequests.isEmpty)
    }

    @Test("Providers that arrive after the load store the snapshot again, with them")
    func lateProvidersRestoreSnapshot() async {
        let store = ShowDetailSnapshotStore()
        let providerGate = ManualSleeper()
        let repository = CountingRepository(
            show: show(), episodes: [1: episodes(season: 1), 2: episodes(season: 2)],
            availability: netflix, providerGate: providerGate
        )
        let model = ShowDetailViewModel(seedShow: show(), snapshots: store, sleep: ManualSleeper().sleep)
        let providers = Task { await model.loadWatchAvailability(using: repository) }
        await providerGate.waitForRequests(1)

        await model.load(using: repository)
        #expect(store.snapshot(for: 9201) != nil)
        #expect(store.snapshot(for: 9201)?.watchAvailability == nil)

        await providerGate.releaseAll()
        await providers.value
        #expect(store.snapshot(for: 9201)?.watchAvailability == netflix)
        #expect(store.snapshot(for: 9201)?.episodesBySeason.keys.sorted() == [1, 2])
    }

    @Test("Pull-to-refresh on a screen opened from a snapshot fetches and stores the result")
    func refreshAfterSnapshotStores() async {
        let store = ShowDetailSnapshotStore()
        store.store(completeSnapshot())
        let repository = CountingRepository(
            show: show(name: "Refreshed name"), episodes: [1: episodes(season: 1), 2: episodes(season: 2)],
            availability: netflix
        )
        let model = ShowDetailViewModel(seedShow: show(), snapshots: store, sleep: ManualSleeper().sleep)
        #expect(model.isRevealed)

        await model.load(using: repository, force: true)
        await model.loadWatchAvailability(using: repository, force: true)

        #expect(await repository.seasonRequests.sorted() == [1, 2])
        #expect(model.show.name == "Refreshed name")
        #expect(store.snapshot(for: 9201)?.show.name == "Refreshed name")
        #expect(store.snapshot(for: 9201)?.watchAvailability == netflix)
    }

    @Test("An upcoming default season loads after the reveal, and an empty one settles instead of loading forever")
    func upcomingSelectedSeasonLoads() async {
        let premiere = Date.now.addingTimeInterval(30 * 86_400)
        let upcoming = show(status: .planned, seasons: [ShowSeason(seasonNumber: 1, name: "Season 1", airDate: premiere, episodeCount: nil)])
        let repository = CountingRepository(show: upcoming, episodes: [:])
        let model = ShowDetailViewModel(seedShow: upcoming, sleep: ManualSleeper().sleep)
        #expect(model.selectedSeasonNumber == 1)
        #expect(model.releasedSeasons.isEmpty)

        await model.load(using: repository)

        #expect(await repository.seasonRequests == [1])
        // Loaded and empty, so the section shows its "not listed yet" line instead of placeholders.
        #expect(model.seasonEpisodesByNumber[1] == [])
        #expect(model.failedSeasons.isEmpty)
        #expect(!model.isCheckingDetails)
    }

    @Test("A load skipped for a 429 after a cancelled first load stops checking")
    func rateLimitedAfterCancelStopsChecking() async {
        let gate = ManualSleeper()
        let repository = CountingRepository(
            show: show(), episodes: [:], detailGate: gate,
            detailError: CatalogShowDetailError.rateLimited(retryAfter: 60)
        )
        let model = ShowDetailViewModel(seedShow: show(), sleep: ManualSleeper().sleep)
        let first = Task { await model.load(using: repository) }
        await gate.waitForRequests(1)
        first.cancel()
        await first.value
        #expect(model.isCheckingDetails)

        await model.load(using: repository)

        #expect(!model.isCheckingDetails)
        #expect(await repository.calls == 1)
    }

    @Test("A seed without a backdrop opens on the snapshot's backdrop; a seed with one keeps its own")
    func snapshotBackdropFillsPosterSeed() {
        let store = ShowDetailSnapshotStore()
        store.store(ShowDetailSnapshot(
            show: show(backdropPath: "/snapshot-backdrop.jpg"),
            episodesBySeason: [1: episodes(season: 1), 2: episodes(season: 2)],
            lastRefreshAt: .now,
            watchAvailability: nil
        ))

        let librarySeed = show(backdropPath: nil, posterPath: "/poster.jpg")
        let fromLibrary = ShowDetailViewModel(seedShow: librarySeed, snapshots: store, sleep: ManualSleeper().sleep)
        #expect(fromLibrary.isRevealed)
        #expect(fromLibrary.heroArtworkPath == "/snapshot-backdrop.jpg")
        #expect(fromLibrary.heroArtworkIsBackdrop)

        let fromDiscover = ShowDetailViewModel(seedShow: show(backdropPath: "/seed-backdrop.jpg"), snapshots: store, sleep: ManualSleeper().sleep)
        #expect(fromDiscover.heroArtworkPath == "/seed-backdrop.jpg")
    }

    @Test("The store keeps at most 24 shows and 5,000 episodes, dropping the oldest")
    func storeLimits() {
        let store = ShowDetailSnapshotStore()
        for id in 1...30 {
            store.store(ShowDetailSnapshot(show: show(id: id), episodesBySeason: [:], lastRefreshAt: .now, watchAvailability: nil))
        }
        #expect(store.count == 24)
        #expect(store.snapshot(for: 6) == nil)
        #expect(store.snapshot(for: 7) != nil)

        let big = (1...2_000).map { episode($0, season: 1) }
        store.removeAll()
        for id in 1...3 {
            store.store(ShowDetailSnapshot(show: show(id: id), episodesBySeason: [1: big], lastRefreshAt: .now, watchAvailability: nil))
        }
        #expect(store.count == 2)
        #expect(store.episodeCount == 4_000)
        #expect(store.snapshot(for: 1) == nil)
    }

    // MARK: - Fixtures

    private func completeSnapshot() -> ShowDetailSnapshot {
        ShowDetailSnapshot(
            show: show(),
            episodesBySeason: [1: episodes(season: 1), 2: episodes(season: 2)],
            lastRefreshAt: .now,
            watchAvailability: nil
        )
    }

    private let netflix = WatchAvailability.regional(country: "US", providers: [WatchProvider(id: 8, name: "Netflix", logoPath: nil)], link: nil)

    private func show(
        id: Int = 9201,
        name: String = "Opening show",
        evidenceFetchedAt: Date = .now,
        status: ShowStatus = .ended,
        seasons: [ShowSeason]? = nil,
        backdropPath: String? = "/backdrop.jpg",
        posterPath: String? = nil
    ) -> Show {
        Show(
            id: id,
            name: name,
            posterPath: posterPath,
            overview: "A show.",
            genres: [],
            status: status,
            lastAirDate: past,
            nextEpisodeAirDate: nil,
            airedEpisodeCount: nil,
            seasons: seasons ?? [
                ShowSeason(seasonNumber: 1, name: "Season 1", airDate: past, episodeCount: 2),
                ShowSeason(seasonNumber: 2, name: "Season 2", airDate: past.addingTimeInterval(86_400 * 30), episodeCount: 2)
            ],
            backdropPath: backdropPath,
            declaredSeasonCount: 2,
            declaredEpisodeCount: 4,
            nextEpisodeEvidence: .noneScheduled,
            evidenceFetchedAt: evidenceFetchedAt
        )
    }

    private func episodes(season: Int) -> [ShowEpisode] {
        [episode(1, season: season), episode(2, season: season, finale: true)]
    }

    private func episode(_ number: Int, season: Int, finale: Bool = false) -> ShowEpisode {
        ShowEpisode(
            episodeNumber: number,
            name: "Episode \(number)",
            airDate: past.addingTimeInterval(Double(season * 100 + number) * 86_400),
            overview: "",
            runtimeMinutes: 45,
            seasonNumber: season,
            episodeType: finale ? "finale" : "standard"
        )
    }
}

/// Counts every repository call. The detail can be held at a gate until the test releases it.
private actor CountingRepository: ShowRepository {
    let show: Show
    let episodes: [Int: [ShowEpisode]]
    let failingSeasons: Set<Int>
    let detailGate: ManualSleeper?
    let detailError: (any Error)?
    let availability: WatchAvailability
    let providerGate: ManualSleeper?
    private(set) var calls = 0
    private(set) var seasonRequests: [Int] = []

    init(
        show: Show,
        episodes: [Int: [ShowEpisode]],
        failingSeasons: Set<Int> = [],
        detailGate: ManualSleeper? = nil,
        detailError: (any Error)? = nil,
        availability: WatchAvailability = .unconfirmed,
        providerGate: ManualSleeper? = nil
    ) {
        self.show = show
        self.episodes = episodes
        self.failingSeasons = failingSeasons
        self.detailGate = detailGate
        self.detailError = detailError
        self.availability = availability
        self.providerGate = providerGate
    }

    func trendingShows() async throws -> [Show] { calls += 1; return [] }
    func popularShows() async throws -> [Show] { calls += 1; return [] }
    func searchShows(query: String) async throws -> [Show] { calls += 1; return [] }
    func showDetail(showID: Int) async throws -> Show {
        calls += 1
        if let detailGate {
            // With a detail error set, a cancelled wait still answers with that error.
            do {
                try await detailGate.sleep(nanoseconds: 0)
            } catch {
                if detailError == nil { throw error }
            }
        }
        if let detailError { throw detailError }
        return show
    }
    func watchProviders(showID: Int) async throws -> [WatchProvider] { calls += 1; return [] }
    func watchAvailability(showID: Int) async throws -> WatchAvailability {
        calls += 1
        if let providerGate { try await providerGate.sleep(nanoseconds: 0) }
        return availability
    }
    func clearCache() async {}
    func seasonEpisodes(showID: Int, seasonNumber: Int) async throws -> [ShowEpisode] {
        calls += 1
        seasonRequests.append(seasonNumber)
        if failingSeasons.contains(seasonNumber) { throw URLError(.timedOut) }
        return episodes[seasonNumber] ?? []
    }
}

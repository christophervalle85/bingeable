import Foundation
import Testing
@testable import bingeable

/// Show Detail with a saved snapshot and a region change while the screen is open.
@MainActor
struct ShowDetailRegionTests {
    private let past = Date(timeIntervalSince1970: 1_650_000_000)

    @Test("A snapshot stored for another region is dropped and its services are looked up again")
    func staleCountrySnapshotNotApplied() async {
        let store = ShowDetailSnapshotStore()
        store.store(snapshot(availability: availability("US"), region: "US"))
        let repository = RegionalRepository(show: show(), country: "IN")

        let model = ShowDetailViewModel(seedShow: show(), snapshots: store, region: "IN", sleep: ManualSleeper().sleep)
        #expect(model.watchAvailability == nil)
        #expect(store.snapshot(for: show().id) == nil)

        await model.loadWatchAvailability(using: repository)
        #expect(model.watchAvailability == availability("IN"))
        #expect(await repository.providerCalls == 1)
    }

    @Test("A snapshot for the current region is applied with no lookup")
    func sameCountrySnapshotApplied() async {
        let store = ShowDetailSnapshotStore()
        store.store(snapshot(availability: availability("US"), region: "US"))
        let repository = RegionalRepository(show: show(), country: "US")

        let model = ShowDetailViewModel(seedShow: show(), snapshots: store, region: "us", sleep: ManualSleeper().sleep)
        #expect(model.watchAvailability == availability("US"))

        await model.loadWatchAvailability(using: repository)
        #expect(await repository.providerCalls == 0)
    }

    @Test("Changing the region while the screen is open reloads Where to watch")
    func regionChangeReloads() async {
        let store = ShowDetailSnapshotStore()
        store.store(snapshot(availability: availability("US"), region: "US"))
        let repository = RegionalRepository(show: show(), country: "GB")
        let model = ShowDetailViewModel(seedShow: show(), snapshots: store, region: "US", sleep: ManualSleeper().sleep)

        await model.regionDidChange(to: "US", using: repository)
        #expect(await repository.providerCalls == 0)

        await model.regionDidChange(to: "GB", using: repository)
        #expect(model.watchAvailability == availability("GB"))
        #expect(await repository.providerCalls == 1)
        // The new country's services are what a reopened screen draws.
        #expect(store.snapshot(for: show().id)?.watchAvailability == availability("GB"))
        #expect(store.snapshot(for: show().id)?.region == "GB")
    }

    @Test("An unconfirmed snapshot is dropped when the region has changed since it was stored")
    func unconfirmedSnapshotFromAnotherRegionDropped() async {
        let store = ShowDetailSnapshotStore()
        store.store(snapshot(availability: .unconfirmed, region: "US"))
        let repository = RegionalRepository(show: show(), country: "IN")

        let model = ShowDetailViewModel(seedShow: show(), snapshots: store, region: "IN", sleep: ManualSleeper().sleep)
        #expect(!model.isRevealed)
        #expect(model.seasonEpisodesByNumber.isEmpty)
        #expect(model.watchAvailability == nil)
        #expect(store.snapshot(for: show().id) == nil)

        await model.loadWatchAvailability(using: repository)
        #expect(model.watchAvailability == availability("IN"))
        #expect(await repository.providerCalls == 1)
    }

    @Test("Region codes match in any case; an empty device region matches only another empty one",
          arguments: [("US", "us", true), ("US", "GB", false), ("", "", true), ("419", "", true), ("", "US", false)])
    func snapshotRegionMatching(stored: String, current: String, matches: Bool) {
        #expect(snapshot(availability: .unconfirmed, region: stored).matches(region: current) == matches)
    }

    @Test("Where to watch names a chosen country that has no listings")
    func noListingsCopyNamesChosenCountry() {
        let english = Locale(identifier: "en_US")
        #expect(WhereToWatchCopy.noListings(chosenRegion: "in", locale: english) == "No streaming data for India yet.")
        #expect(WhereToWatchCopy.noListings(chosenRegion: nil, locale: english)
            == "Streaming availability is unconfirmed for your region.")
    }

    @Test("A snapshot stored without a region is dropped once a region is tracked")
    func snapshotWithoutRegionDropped() {
        let store = ShowDetailSnapshotStore()
        store.store(snapshot(availability: .unconfirmed, region: nil))
        #expect(store.freshSnapshot(for: show().id, asOf: .now, region: "US") == nil)
        #expect(store.count == 0)
    }

    private func availability(_ country: String) -> WatchAvailability {
        .regional(country: country, providers: [WatchProvider(id: 8, name: "Netflix", logoPath: nil)], link: nil)
    }

    private func snapshot(availability: WatchAvailability, region: String?) -> ShowDetailSnapshot {
        ShowDetailSnapshot(
            show: show(),
            episodesBySeason: [1: [episode(1), episode(2, finale: true)]],
            lastRefreshAt: .now,
            watchAvailability: availability,
            region: region
        )
    }

    private func show() -> Show {
        Show(
            id: 9301,
            name: "Region show",
            posterPath: nil,
            overview: "A show.",
            genres: [],
            status: .ended,
            lastAirDate: past,
            nextEpisodeAirDate: nil,
            airedEpisodeCount: nil,
            seasons: [ShowSeason(seasonNumber: 1, name: "Season 1", airDate: past, episodeCount: 2)],
            backdropPath: "/backdrop.jpg",
            declaredSeasonCount: 1,
            declaredEpisodeCount: 2,
            nextEpisodeEvidence: .noneScheduled,
            evidenceFetchedAt: .now
        )
    }

    private func episode(_ number: Int, finale: Bool = false) -> ShowEpisode {
        ShowEpisode(
            episodeNumber: number,
            name: "Episode \(number)",
            airDate: past.addingTimeInterval(Double(100 + number) * 86_400),
            overview: "",
            runtimeMinutes: 45,
            seasonNumber: 1,
            episodeType: finale ? "finale" : "standard"
        )
    }
}

// MARK: - Fakes

/// Answers provider lookups for one country and counts them.
private actor RegionalRepository: ShowRepository {
    let show: Show
    let country: String
    private(set) var providerCalls = 0

    init(show: Show, country: String) {
        self.show = show
        self.country = country
    }

    func trendingShows() async throws -> [Show] { [] }
    func popularShows() async throws -> [Show] { [] }
    func searchShows(query: String) async throws -> [Show] { [] }
    func showDetail(showID: Int) async throws -> Show { show }
    func watchProviders(showID: Int) async throws -> [WatchProvider] { try await watchAvailability(showID: showID).providers }
    func watchAvailability(showID: Int) async throws -> WatchAvailability {
        providerCalls += 1
        return .regional(country: country, providers: [WatchProvider(id: 8, name: "Netflix", logoPath: nil)], link: nil)
    }
    func seasonEpisodes(showID: Int, seasonNumber: Int) async throws -> [ShowEpisode] { [] }
    func clearCache() async {}
}

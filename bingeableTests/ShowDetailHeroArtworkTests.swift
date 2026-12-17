import Foundation
import Testing
@testable import bingeable

@MainActor
struct ShowDetailHeroArtworkTests {
    private let past = Date(timeIntervalSince1970: 1_650_000_000)

    @Test("The hero keeps the tapped show's backdrop after episodes and a new backdrop arrive")
    func heroKeepsSeedArtwork() async {
        let seed = show(backdrop: "/seed-backdrop.jpg", poster: "/seed-poster.jpg")
        let repository = DetailRepository(
            show: show(backdrop: "/refreshed-backdrop.jpg", poster: "/refreshed-poster.jpg"),
            episodes: [1: [episode(1, still: "/pilot-still.jpg"), episode(2, still: "/second-still.jpg")]]
        )
        let model = ShowDetailViewModel(seedShow: seed)
        #expect(model.heroArtworkPath == "/seed-backdrop.jpg")
        #expect(model.heroArtworkIsBackdrop)

        await model.load(using: repository)

        #expect(model.seasonEpisodesByNumber[1]?.first?.stillPath == "/pilot-still.jpg")
        #expect(model.show.backdropPath == "/refreshed-backdrop.jpg")
        #expect(model.heroArtworkPath == "/seed-backdrop.jpg")
    }

    @Test("A seed with only a poster keeps the poster")
    func heroFallsBackToSeedPoster() async {
        let repository = DetailRepository(show: show(backdrop: "/refreshed-backdrop.jpg", poster: nil), episodes: [:])
        let model = ShowDetailViewModel(seedShow: show(backdrop: "", poster: "/seed-poster.jpg"))

        await model.load(using: repository)

        #expect(model.heroArtworkPath == "/seed-poster.jpg")
        #expect(!model.heroArtworkIsBackdrop)
    }

    @Test("An invalid backdrop path falls back to the poster")
    func invalidBackdropFallsBackToPoster() {
        let model = ShowDetailViewModel(seedShow: show(backdrop: "abc.jpg", poster: "/seed-poster.jpg"))
        #expect(model.heroArtworkPath == "/seed-poster.jpg")
        #expect(!model.heroArtworkIsBackdrop)
    }

    @Test("A seed with no image takes the first image the detail returns")
    func heroFillsMissingSeedArtwork() async {
        let repository = DetailRepository(
            show: show(backdrop: "/refreshed-backdrop.jpg", poster: nil),
            episodes: [1: [episode(1, still: "/pilot-still.jpg")]]
        )
        let model = ShowDetailViewModel(seedShow: show(backdrop: nil, poster: nil))
        #expect(model.heroArtworkPath == nil)

        await model.load(using: repository)

        #expect(model.heroArtworkPath == "/refreshed-backdrop.jpg")
        #expect(model.heroArtworkIsBackdrop)
    }

    @Test("The cover fetches w1280 for a wide backdrop, w780 otherwise, and sample art from the catalog")
    func coverSizes() {
        func size(_ source: WatchGuideArtwork.Source) -> String? {
            guard case let .remote(url) = source else { return nil }
            return url.deletingLastPathComponent().lastPathComponent
        }
        #expect(size(WatchGuideArtwork.source(path: "/b.jpg", wide: true, pixelWidth: 1206)) == "w1280")
        #expect(size(WatchGuideArtwork.source(path: "/b.jpg", wide: true, pixelWidth: 780)) == "w780")
        #expect(size(WatchGuideArtwork.source(path: "/b.jpg", wide: true, pixelWidth: 500)) == "w780")
        #expect(size(WatchGuideArtwork.source(path: "/p.jpg", wide: false, pixelWidth: 92)) == "w92")
        #expect(WatchGuideArtwork.source(path: "sample:arcane", wide: true, pixelWidth: 1206) == .asset("sample-arcane-wide"))
        #expect(WatchGuideArtwork.source(path: "", wide: true, pixelWidth: 1206) == .none)
    }

    private func show(backdrop: String?, poster: String?) -> Show {
        Show(
            id: 9101,
            name: "Hero artwork show",
            posterPath: poster,
            overview: "",
            genres: [],
            status: .ended,
            lastAirDate: past,
            nextEpisodeAirDate: nil,
            airedEpisodeCount: nil,
            seasons: [ShowSeason(seasonNumber: 1, name: "Season 1", airDate: past, episodeCount: 2)],
            backdropPath: backdrop,
            declaredSeasonCount: 1,
            declaredEpisodeCount: nil,
            nextEpisodeEvidence: .noneScheduled,
            evidenceFetchedAt: .now
        )
    }

    private func episode(_ number: Int, still: String) -> ShowEpisode {
        ShowEpisode(
            episodeNumber: number,
            name: "Episode \(number)",
            airDate: past.addingTimeInterval(Double(number) * 604_800),
            overview: "",
            runtimeMinutes: 45,
            stillPath: still,
            seasonNumber: 1,
            episodeType: number == 2 ? "finale" : "standard"
        )
    }

    private actor DetailRepository: ShowRepository {
        let show: Show
        let episodes: [Int: [ShowEpisode]]

        init(show: Show, episodes: [Int: [ShowEpisode]]) {
            self.show = show
            self.episodes = episodes
        }

        func trendingShows() async throws -> [Show] { [] }
        func popularShows() async throws -> [Show] { [] }
        func searchShows(query: String) async throws -> [Show] { [] }
        func showDetail(showID: Int) async throws -> Show { show }
        func watchProviders(showID: Int) async throws -> [WatchProvider] { [] }
        func clearCache() async {}
        func seasonEpisodes(showID: Int, seasonNumber: Int) async throws -> [ShowEpisode] {
            episodes[seasonNumber] ?? []
        }
    }
}

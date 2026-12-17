import Foundation
import Testing
@testable import bingeable

@MainActor
struct DiscoverBingeWorthyTests {
    private let capturedAt = Date(timeIntervalSince1970: 1_780_000_000)

    @Test("Binge-worthy requires a verified first season and sufficient rating evidence")
    func eligibleFromTheBeginning() {
        let shows = [
            makeShow(1, status: .returningSeries),
            makeShow(2, status: .canceled),
            makeShow(3, status: .ended),
            makeShow(4, status: .ended),
            makeShow(5, status: .planned),
            makeShow(6, average: 7.4, votes: 800_000),
            makeShow(7, average: 10, votes: 99),
            makeShow(8, average: nil),
            makeShow(9, votes: nil),
            makeShow(10, average: .nan),
            makeShow(11, average: 10.5),
            makeShow(12, stale: true)
        ]
        let catalog = DiscoverGuideCatalog(
            shows: shows,
            completedSeasons: [1: [2], 2: [1, 3], 3: [1], 5: [1], 6: [1], 7: [1], 8: [1], 9: [1], 10: [1], 11: [1], 12: [1]]
        )

        #expect(catalog.bingeWorthyShows.map(\.id) == [2, 3])
        #expect(catalog.fact(for: shows[0]) == "Season 2 complete")
        #expect(catalog.fact(for: shows[1], fromStart: true) == "Season 1 complete")
        #expect(catalog.fact(for: shows[3]) == "Series ended · Readiness unconfirmed")
        #expect(catalog.fact(for: shows[3], verifying: true) == nil)
        // Unpublished captions take the verified green only when the show has verified seasons.
        #expect(catalog.readinessFact(for: shows[0])?.isVerified == true)
        #expect(catalog.readinessFact(for: shows[3])?.isVerified == false)
        #expect(catalog.readinessFact(for: shows[3])?.status == nil)
        let rows = catalog.rows(for: shows)
        #expect(rows.first(where: { $0.id == "full-seasons" })?.shows.map(\.id) == [2, 3])
    }

    @Test("Binge-worthy ranks regularized ratings with consistent ties and unique entries")
    func ranking() {
        let uncertain = makeShow(4, average: 9.5, votes: 100)
        let established = makeShow(3, average: 9.0, votes: 1000)
        let highPopularity = makeShow(5, average: 7.8, votes: 100_000)
        let tiedHigherID = makeShow(2, average: 9.0, votes: 1000)
        let tiedLowerID = makeShow(1, average: 9.0, votes: 1000)
        let catalog = DiscoverGuideCatalog(
            shows: [uncertain, established, highPopularity, tiedHigherID, tiedLowerID, established],
            completedSeasons: [1: [1], 2: [1], 3: [1], 4: [1], 5: [1]]
        )

        #expect(catalog.bingeWorthyShows.map(\.id) == [1, 2, 3, 4, 5])
        #expect(catalog.features.first?.id == uncertain.id)
        #expect(catalog.bingeWorthyShows.contains { $0.id == uncertain.id })
    }

    @Test("A verified whole series has an explicit Binge-worthy caption")
    func wholeSeriesCaption() {
        let show = Show(
            id: 20,
            name: "Complete show",
            posterPath: nil,
            overview: "",
            genres: [],
            status: .ended,
            lastAirDate: nil,
            nextEpisodeAirDate: nil,
            airedEpisodeCount: nil,
            voteAverage: 8.7,
            voteCount: 2_000,
            seasons: (1...2).map { ShowSeason(seasonNumber: $0, name: "Season \($0)", airDate: nil, episodeCount: 8) },
            declaredSeasonCount: 2,
            declaredEpisodeCount: 16,
            nextEpisodeEvidence: .noneScheduled,
            evidenceFetchedAt: capturedAt,
            sampleSnapshotDate: capturedAt
        )
        let catalog = DiscoverGuideCatalog(shows: [show], completedSeasons: [20: [1, 2]])

        #expect(catalog.bingeWorthyShows.map(\.id) == [20])
        #expect(catalog.fact(for: show, fromStart: true) == "Full series")
        #expect(catalog.fact(for: show) == "2 seasons")
        #expect(catalog.readinessFact(for: show)?.isVerified == true)
    }

    @Test("Genre shelves include each qualifying title once per tagged genre, even without ratings")
    func genreShelvesRespectMembership() {
        let drama = Genre(id: 18, name: "Drama")
        let crime = Genre(id: 80, name: "Crime")
        let comedy = Genre(id: 35, name: "Comedy")
        let crossover = makeShow(1, genres: [drama, crime, drama], average: nil, votes: nil)
        let dramaOnly = makeShow(2, genres: [drama])
        let laterSeasonOnly = makeShow(3, genres: [comedy, drama])
        let catalog = DiscoverGuideCatalog(
            shows: [crossover, dramaOnly, laterSeasonOnly, crossover, makeShow(4)],
            completedSeasons: [1: [1, 2], 2: [1, 3], 3: [2], 4: [1]]
        )

        #expect(catalog.genreRows.map(\.title) == ["Crime", "Drama"])
        #expect(catalog.genreRows.map(\.id) == ["genre-80", "genre-18"])
        #expect(catalog.genreRows.map { $0.shows.map(\.id) } == [[1], [1, 2]])
        #expect(catalog.fact(for: crossover, fromStart: true) == "Through season 2")
        #expect(catalog.fact(for: dramaOnly, fromStart: true) == "Season 1 complete")
    }

    @Test("Genre shelves disappear when no first season has current verification")
    func genreShelvesOmitUnverifiedTitles() {
        let comedy = [Genre(id: 35, name: "Comedy")]
        let shows = [
            makeShow(1, genres: comedy, status: .ended),
            makeShow(2, genres: comedy, stale: true),
            makeShow(3, genres: comedy, status: .planned),
            makeShow(4, genres: comedy, status: .pilot)
        ]
        let catalog = DiscoverGuideCatalog(shows: shows, completedSeasons: [2: [1], 3: [1], 4: [1]])
        #expect(catalog.genreRows.isEmpty)
    }

    private func makeShow(
        _ id: Int,
        genres: [Genre] = [],
        status: ShowStatus = .returningSeries,
        average: Double? = 8.7,
        votes: Int? = 1_000,
        stale: Bool = false
    ) -> Show {
        Show(
            id: id,
            name: "Test show \(id)",
            posterPath: nil,
            overview: "",
            genres: genres,
            status: status,
            lastAirDate: nil,
            nextEpisodeAirDate: nil,
            airedEpisodeCount: nil,
            voteAverage: average,
            voteCount: votes,
            nextEpisodeEvidence: .noneScheduled,
            // Stale shows are returning (open tier): 10 days is past its 9-day lease.
            evidenceFetchedAt: stale ? capturedAt.addingTimeInterval(-86_400 * 10) : capturedAt,
            sampleSnapshotDate: capturedAt
        )
    }
}

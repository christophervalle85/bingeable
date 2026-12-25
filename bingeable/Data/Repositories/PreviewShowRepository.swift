#if DEBUG
import Foundation

actor PreviewShowRepository: ShowRepository {
    private let includeRegionalOffers: Bool

    init(includeRegionalOffers: Bool = false) {
        self.includeRegionalOffers = includeRegionalOffers
    }

    private enum PreviewRepositoryError: LocalizedError {
        case showNotFound

        var errorDescription: String? {
            switch self {
            case .showNotFound:
                return "Show not found in preview fixtures."
            }
        }
    }

    private nonisolated static let fixtureShows: [Show] = PilotCatalog.shows + [
        Show(
            id: 2316,
            name: "The Office",
            posterPath: "sample:the-office",
            overview: "A mockumentary on a group of typical office workers in Scranton, Pennsylvania.",
            genres: [Genre(id: 35, name: "Comedy")],
            status: .ended,
            lastAirDate: DateParsing.parseTMDBDate("2013-05-16"),
            nextEpisodeAirDate: nil,
            airedEpisodeCount: 201,
            voteAverage: 8.6,
            voteCount: 2900,
            seasons: [
                ShowSeason(seasonNumber: 1, name: "Season 1", airDate: DateParsing.parseTMDBDate("2005-03-24"), episodeCount: 6),
                ShowSeason(seasonNumber: 2, name: "Season 2", airDate: DateParsing.parseTMDBDate("2005-09-20"), episodeCount: 22),
                ShowSeason(seasonNumber: 3, name: "Season 3", airDate: DateParsing.parseTMDBDate("2006-09-21"), episodeCount: 25),
                ShowSeason(seasonNumber: 4, name: "Season 4", airDate: DateParsing.parseTMDBDate("2007-09-27"), episodeCount: 19),
                ShowSeason(seasonNumber: 5, name: "Season 5", airDate: DateParsing.parseTMDBDate("2008-09-25"), episodeCount: 28),
                ShowSeason(seasonNumber: 6, name: "Season 6", airDate: DateParsing.parseTMDBDate("2009-09-17"), episodeCount: 26),
                ShowSeason(seasonNumber: 7, name: "Season 7", airDate: DateParsing.parseTMDBDate("2010-09-23"), episodeCount: 26),
                ShowSeason(seasonNumber: 8, name: "Season 8", airDate: DateParsing.parseTMDBDate("2011-09-22"), episodeCount: 24),
                ShowSeason(seasonNumber: 9, name: "Season 9", airDate: DateParsing.parseTMDBDate("2012-09-20"), episodeCount: 25)
            ]
        ),
        Show(
            id: 1429,
            name: "Attack on Titan",
            posterPath: nil,
            overview: "After his hometown is destroyed, Eren Jaeger vows to wipe out the Titans.",
            genres: [Genre(id: 16, name: "Animation")],
            status: .ended,
            lastAirDate: DateParsing.parseTMDBDate("2023-11-04"),
            nextEpisodeAirDate: nil,
            airedEpisodeCount: 94,
            voteAverage: 8.7,
            voteCount: 6400,
            seasons: [
                ShowSeason(seasonNumber: 1, name: "Season 1", airDate: DateParsing.parseTMDBDate("2013-04-07"), episodeCount: 25),
                ShowSeason(seasonNumber: 2, name: "Season 2", airDate: DateParsing.parseTMDBDate("2017-04-01"), episodeCount: 12),
                ShowSeason(seasonNumber: 3, name: "Season 3", airDate: DateParsing.parseTMDBDate("2018-07-23"), episodeCount: 22),
                ShowSeason(seasonNumber: 4, name: "Season 4", airDate: DateParsing.parseTMDBDate("2020-12-07"), episodeCount: 30),
                ShowSeason(seasonNumber: 5, name: "Season 5", airDate: DateParsing.parseTMDBDate("2023-03-04"), episodeCount: 5)
            ]
        ),
        Show(
            id: 66732,
            name: "Stranger Things",
            posterPath: nil,
            overview: "A group of kids uncover supernatural mysteries in their small town.",
            genres: [Genre(id: 18, name: "Drama")],
            status: .returningSeries,
            lastAirDate: DateParsing.parseTMDBDate("2022-07-01"),
            nextEpisodeAirDate: DateParsing.parseTMDBDate("2026-10-09"),
            airedEpisodeCount: 34,
            voteAverage: 8.6,
            voteCount: 18200,
            seasons: [
                ShowSeason(seasonNumber: 1, name: "Season 1", airDate: DateParsing.parseTMDBDate("2016-07-15"), episodeCount: 8),
                ShowSeason(seasonNumber: 2, name: "Season 2", airDate: DateParsing.parseTMDBDate("2017-10-27"), episodeCount: 9),
                ShowSeason(seasonNumber: 3, name: "Season 3", airDate: DateParsing.parseTMDBDate("2019-07-04"), episodeCount: 8),
                ShowSeason(seasonNumber: 4, name: "Season 4", airDate: DateParsing.parseTMDBDate("2022-05-27"), episodeCount: 9)
            ]
        ),
    ]

    private nonisolated static let fixtureProviders: [WatchProvider] = [
        WatchProvider(id: 8, name: "Netflix", logoPath: nil),
        WatchProvider(id: 337, name: "Disney Plus", logoPath: nil),
        WatchProvider(id: 384, name: "HBO Max", logoPath: nil)
    ]

    private nonisolated static let fixtureSeasonEpisodes: [Int: [Int: [ShowEpisode]]] = [
        2316: [
            1: [
                ShowEpisode(
                    episodeNumber: 1,
                    name: "Pilot",
                    airDate: DateParsing.parseTMDBDate("2005-03-24"),
                    overview: "A documentary crew starts following the Dunder Mifflin Scranton branch.",
                    runtimeMinutes: 23
                )
            ]
        ],
        66732: [
            1: [
                ShowEpisode(
                    episodeNumber: 1,
                    name: "Chapter One: The Vanishing of Will Byers",
                    airDate: DateParsing.parseTMDBDate("2016-07-15"),
                    overview: "A young boy disappears and a strange girl appears in Hawkins.",
                    runtimeMinutes: 49
                )
            ]
        ],
    ]

    func trendingShows() async throws -> [Show] {
        Self.fixtureShows
    }

    func popularShows() async throws -> [Show] {
        Array(Self.fixtureShows.reversed())
    }

    func searchShows(query: String) async throws -> [Show] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return []
        }

        return Self.fixtureShows.filter {
            $0.name.localizedCaseInsensitiveContains(trimmed)
                || $0.overview.localizedCaseInsensitiveContains(trimmed)
        }
    }

    func showDetail(showID: Int) async throws -> Show {
        guard let show = Self.fixtureShows.first(where: { $0.id == showID }) else {
            throw PreviewRepositoryError.showNotFound
        }

        return show
    }

    func watchProviders(showID _: Int) async throws -> [WatchProvider] {
        Self.fixtureProviders
    }

    func watchAvailability(showID: Int) async throws -> WatchAvailability {
        guard includeRegionalOffers, showID == 94605 else { return .unconfirmed }
        return .regional(country: "US", providers: Self.fixtureProviders, link: nil)
    }

    func seasonEpisodes(showID: Int, seasonNumber: Int) async throws -> [ShowEpisode] {
        guard seasonNumber > 0 else {
            return []
        }

        return PilotCatalog.episodes[showID]?[seasonNumber] ?? Self.fixtureSeasonEpisodes[showID]?[seasonNumber] ?? []
    }

    func clearCache() async {}
}
#endif

import Foundation

struct Genre: Codable, Hashable, Identifiable {
    let id: Int
    let name: String
}

struct ShowSeason: Codable, Hashable, Identifiable {
    let seasonNumber: Int
    let name: String
    let airDate: Date?
    let episodeCount: Int?
    let sourceSeasonID: Int?

    nonisolated init(seasonNumber: Int, name: String, airDate: Date?, episodeCount: Int?, sourceSeasonID: Int? = nil) {
        self.seasonNumber = seasonNumber
        self.name = name
        self.airDate = airDate
        self.episodeCount = episodeCount
        self.sourceSeasonID = sourceSeasonID
    }

    var id: Int {
        seasonNumber
    }
}

struct ShowEpisode: Codable, Hashable, Identifiable {
    let episodeNumber: Int
    let name: String
    let airDate: Date?
    let overview: String
    let runtimeMinutes: Int?
    let stillPath: String?
    let seasonNumber: Int?
    let episodeType: String?
    let sourceEpisodeID: Int?
    let sourceShowID: Int?
    let sourceSeasonID: Int?

    nonisolated init(
        episodeNumber: Int, name: String, airDate: Date?, overview: String, runtimeMinutes: Int?,
        stillPath: String? = nil, seasonNumber: Int? = nil, episodeType: String? = nil,
        sourceEpisodeID: Int? = nil, sourceShowID: Int? = nil, sourceSeasonID: Int? = nil
    ) {
        self.episodeNumber = episodeNumber
        self.name = name
        self.airDate = airDate
        self.overview = overview
        self.runtimeMinutes = runtimeMinutes
        self.stillPath = stillPath
        self.seasonNumber = seasonNumber
        self.episodeType = episodeType
        self.sourceEpisodeID = sourceEpisodeID
        self.sourceShowID = sourceShowID
        self.sourceSeasonID = sourceSeasonID
    }

    var id: Int {
        episodeNumber
    }
}

enum ShowStatus: Codable, Hashable {
    case ended
    case returningSeries
    case inProduction
    case planned
    case canceled
    case pilot
    case unknown(String)

    nonisolated init(tmdbValue: String?) {
        switch tmdbValue {
        case "Ended":
            self = .ended
        case "Returning Series":
            self = .returningSeries
        case "In Production":
            self = .inProduction
        case "Planned":
            self = .planned
        case "Canceled":
            self = .canceled
        case "Pilot":
            self = .pilot
        case let value?:
            self = .unknown(value)
        case nil:
            self = .unknown("Unknown")
        }
    }

    var displayName: String {
        switch self {
        case .ended:
            return "Ended"
        case .returningSeries:
            return "Returning"
        case .inProduction:
            return "In Production"
        case .planned:
            return "Planned"
        case .canceled:
            return "Canceled"
        case .pilot:
            return "Pilot"
        case let .unknown(raw):
            return raw
        }
    }
}

struct CastMember: Codable, Hashable, Identifiable {
    let id: Int
    let name: String
    let character: String?
    let profilePath: String?
}

struct ShowNetwork: Codable, Hashable, Identifiable {
    let id: Int
    let name: String
    let logoPath: String?
}

struct ShowCreator: Codable, Hashable, Identifiable {
    let id: Int
    let name: String
}

nonisolated enum NextEpisodeEvidence: Codable, Hashable, Sendable {
    case noneScheduled
    case announced(seasonNumber: Int?, episodeNumber: Int?)
}

struct Show: Identifiable, Hashable, Codable {
    let id: Int
    let name: String
    let posterPath: String?
    let backdropPath: String?
    let overview: String
    let genres: [Genre]
    let status: ShowStatus?
    let lastAirDate: Date?
    let nextEpisodeAirDate: Date?
    let airedEpisodeCount: Int?
    let voteAverage: Double?
    let voteCount: Int?
    let seasons: [ShowSeason]?
    let declaredSeasonCount: Int?
    let declaredEpisodeCount: Int?
    let nextEpisodeEvidence: NextEpisodeEvidence?
    let evidenceFetchedAt: Date?
    let sampleSnapshotDate: Date?
    /// The first episode's air date, when the detail includes it.
    let firstAirDate: Date?
    /// Top-billed cast, in TMDB order. Nil when the detail doesn't include credits.
    let cast: [CastMember]?
    let networks: [ShowNetwork]?
    let creators: [ShowCreator]?

    nonisolated init(
        id: Int,
        name: String,
        posterPath: String?,
        overview: String,
        genres: [Genre],
        status: ShowStatus?,
        lastAirDate: Date?,
        nextEpisodeAirDate: Date?,
        airedEpisodeCount: Int?,
        voteAverage: Double? = nil,
        voteCount: Int? = nil,
        seasons: [ShowSeason]? = nil,
        backdropPath: String? = nil,
        declaredSeasonCount: Int? = nil,
        declaredEpisodeCount: Int? = nil,
        nextEpisodeEvidence: NextEpisodeEvidence? = nil,
        evidenceFetchedAt: Date? = nil,
        sampleSnapshotDate: Date? = nil,
        firstAirDate: Date? = nil,
        cast: [CastMember]? = nil,
        networks: [ShowNetwork]? = nil,
        creators: [ShowCreator]? = nil
    ) {
        self.id = id
        self.name = name
        self.posterPath = posterPath
        self.backdropPath = backdropPath
        self.overview = overview
        self.genres = genres
        self.status = status
        self.lastAirDate = lastAirDate
        self.nextEpisodeAirDate = nextEpisodeAirDate
        self.airedEpisodeCount = airedEpisodeCount
        self.voteAverage = voteAverage
        self.voteCount = voteCount
        self.seasons = seasons
        self.declaredSeasonCount = declaredSeasonCount
        self.declaredEpisodeCount = declaredEpisodeCount
        self.nextEpisodeEvidence = nextEpisodeEvidence
        self.evidenceFetchedAt = evidenceFetchedAt
        self.sampleSnapshotDate = sampleSnapshotDate
        self.firstAirDate = firstAirDate
        self.cast = cast
        self.networks = networks
        self.creators = creators
    }

    var bingeableState: BingeableState {
        BingeableEvaluator.evaluate(show: self)
    }
}

nonisolated struct WatchProvider: Identifiable, Hashable, Codable, Sendable {
    let id: Int
    let name: String
    let logoPath: String?
}

nonisolated enum WatchAvailability: Equatable, Sendable {
    case unconfirmed
    case regional(country: String, providers: [WatchProvider], link: URL?)

    var providers: [WatchProvider] {
        guard case let .regional(_, providers, _) = self else { return [] }
        return providers
    }

    func prioritizing(_ preferredIDs: Set<Int>) -> WatchAvailability {
        guard !preferredIDs.isEmpty, case let .regional(country, providers, link) = self else { return self }
        let preferred = providers.filter { preferredIDs.contains($0.id) }
        let others = providers.filter { !preferredIDs.contains($0.id) }
        return .regional(country: country, providers: preferred + others, link: link)
    }

}

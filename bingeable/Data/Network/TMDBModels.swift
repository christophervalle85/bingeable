import Foundation

nonisolated struct TMDBListResponse: Decodable {
    let results: [TMDBShowSummaryDTO]
}

nonisolated struct TMDBShowSummaryDTO: Decodable {
    let id: Int
    let name: String
    let posterPath: String?
    let backdropPath: String?
    let overview: String
    let genreIds: [Int]?
    let voteAverage: Double?
    let voteCount: Int?
}

nonisolated struct TMDBGenreDTO: Decodable {
    let id: Int
    let name: String
}

nonisolated struct TMDBGenreListResponse: Decodable {
    let genres: [TMDBGenreDTO]
}

nonisolated struct TMDBEpisodeDTO: Decodable {
    let seasonNumber: Int?
    let airDate: String?
    let episodeNumber: Int?
}

nonisolated struct TMDBSeasonDTO: Decodable {
    let id: Int?
    let seasonNumber: Int
    let name: String?
    let airDate: String?
    let episodeCount: Int?
}

nonisolated struct TMDBSeasonEpisodeDTO: Decodable {
    let id: Int?
    let showId: Int?
    let seasonNumber: Int?
    let episodeType: String?
    let episodeNumber: Int?
    let name: String?
    let airDate: String?
    let overview: String?
    let runtime: Int?
    let stillPath: String?
}

nonisolated struct TMDBSeasonDetailDTO: Decodable {
    let id: Int?
    let showId: Int?
    let seasonNumber: Int?
    let episodes: [TMDBSeasonEpisodeDTO]
}

nonisolated struct TMDBSeasonBatchDTO: Decodable {
    let showID: Int?
    let seasons: [Int: TMDBSeasonDetailDTO]

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeyString.self)
        showID = try values.decodeIfPresent(Int.self, forKey: CodingKeyString(stringValue: "id"))
        var seasons: [Int: TMDBSeasonDetailDTO] = [:]
        for key in values.allKeys where key.stringValue.hasPrefix("season/") {
            guard let number = Int(key.stringValue.dropFirst("season/".count)),
                  let season = try? values.decode(TMDBSeasonDetailDTO.self, forKey: key),
                  season.seasonNumber == number else { continue }
            seasons[number] = season
        }
        self.seasons = seasons
    }

    private struct CodingKeyString: CodingKey {
        let stringValue: String
        let intValue: Int? = nil

        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }
}

/// `credits.cast`, as the `showDetail` function projects it (at most 12, TMDB order).
nonisolated struct TMDBCreditsDTO: Decodable {
    let cast: [TMDBCastMemberDTO]?

    private enum CodingKeys: String, CodingKey { case cast }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        cast = try values.decodeIfPresent(LossyList<TMDBCastMemberDTO>.self, forKey: .cast)?.elements
    }
}

/// An array decoded one element at a time: elements that don't decode are skipped instead of
/// failing the whole list. Still throws when the value isn't an array.
nonisolated struct LossyList<Element: Decodable>: Decodable {
    let elements: [Element]

    init(from decoder: Decoder) throws {
        var list = try decoder.unkeyedContainer()
        var kept: [Element] = []
        while !list.isAtEnd {
            let index = list.currentIndex
            if let element = try? list.decode(Element.self) {
                kept.append(element)
            } else if list.currentIndex == index {
                // A failed decode doesn't move past the element; step over it.
                guard (try? list.decode(Skipped.self)) != nil else { break }
            }
        }
        elements = kept
    }

    private struct Skipped: Decodable {
        init(from decoder: Decoder) throws {}
    }
}

nonisolated struct TMDBCastMemberDTO: Decodable {
    let id: Int
    let name: String
    let character: String?
    let profilePath: String?
}

nonisolated struct TMDBNetworkDTO: Decodable {
    let id: Int
    let name: String
    let logoPath: String?
}

nonisolated struct TMDBCreatorDTO: Decodable {
    let id: Int
    let name: String
}

nonisolated struct TMDBShowDetailDTO: Decodable {
    let id: Int
    let name: String
    let posterPath: String?
    let backdropPath: String?
    let overview: String
    let genres: [TMDBGenreDTO]
    let status: String?
    let lastAirDate: String?
    let nextEpisodeToAir: TMDBEpisodeDTO?
    let lastEpisodeToAir: TMDBEpisodeDTO?
    let numberOfSeasons: Int?
    let numberOfEpisodes: Int?
    let nextEpisodeFieldPresent: Bool
    let voteAverage: Double?
    let voteCount: Int?
    let seasons: [TMDBSeasonDTO]?
    /// Optional extras from the `showDetail` function. Older cache entries lack them, and a
    /// malformed one is dropped rather than failing the whole detail.
    let firstAirDate: String?
    let credits: TMDBCreditsDTO?
    let networks: [TMDBNetworkDTO]?
    let createdBy: [TMDBCreatorDTO]?

    private enum CodingKeys: String, CodingKey {
        case id, name, posterPath, backdropPath, overview, genres, status, lastAirDate
        case nextEpisodeToAir, lastEpisodeToAir, numberOfSeasons, numberOfEpisodes, voteAverage, voteCount, seasons
        case firstAirDate, credits, networks, createdBy
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        nextEpisodeFieldPresent = values.contains(.nextEpisodeToAir)
        id = try values.decode(Int.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        posterPath = try values.decodeIfPresent(String.self, forKey: .posterPath)
        backdropPath = try values.decodeIfPresent(String.self, forKey: .backdropPath)
        overview = try values.decode(String.self, forKey: .overview)
        genres = try values.decode([TMDBGenreDTO].self, forKey: .genres)
        status = try values.decodeIfPresent(String.self, forKey: .status)
        lastAirDate = try values.decodeIfPresent(String.self, forKey: .lastAirDate)
        nextEpisodeToAir = try values.decodeIfPresent(TMDBEpisodeDTO.self, forKey: .nextEpisodeToAir)
        lastEpisodeToAir = try values.decodeIfPresent(TMDBEpisodeDTO.self, forKey: .lastEpisodeToAir)
        numberOfSeasons = try values.decodeIfPresent(Int.self, forKey: .numberOfSeasons)
        numberOfEpisodes = try values.decodeIfPresent(Int.self, forKey: .numberOfEpisodes)
        voteAverage = try values.decodeIfPresent(Double.self, forKey: .voteAverage)
        voteCount = try values.decodeIfPresent(Int.self, forKey: .voteCount)
        seasons = try values.decodeIfPresent([TMDBSeasonDTO].self, forKey: .seasons)
        firstAirDate = try? values.decodeIfPresent(String.self, forKey: .firstAirDate)
        credits = try? values.decodeIfPresent(TMDBCreditsDTO.self, forKey: .credits)
        networks = (try? values.decodeIfPresent(LossyList<TMDBNetworkDTO>.self, forKey: .networks))?.elements
        createdBy = (try? values.decodeIfPresent(LossyList<TMDBCreatorDTO>.self, forKey: .createdBy))?.elements
    }
}

nonisolated struct TMDBWatchProviderResponse: Decodable {
    let results: [String: TMDBRegionProviders]
}

nonisolated struct TMDBRegionProviders: Decodable {
    let flatrate: [TMDBProviderDTO]?
    let link: URL?
}

nonisolated struct TMDBProviderDTO: Decodable {
    let providerId: Int
    let providerName: String
    let logoPath: String?
}

import Foundation

/// What the Library last knew about one tracked show, saved so the next launch can show the
/// right group before any network call.
struct LibraryReadinessEntry: Codable, Equatable, Sendable {
    /// The hydrated show (status, dates, seasons, evidence time). `Show` holds no episode lists.
    var show: Show
    /// Seasons verified complete, or nil when they were never checked.
    var completedSeasons: Set<Int>?
    /// The day the latest of them became complete, as an air date. Nil in older files.
    var latestCompletedOn: Date?
    var seasonsVerifiedAt: Date?
    var lastCheckedAt: Date
    var savedState: BingeableState
    var savedRelease: String
}

/// One user scope's saved entries, keyed by show ID.
struct LibraryReadinessSnapshot: Equatable, Sendable {
    static let currentVersion = 1

    var version: Int
    /// The scope ID the file belongs to; a file whose key doesn't match is discarded.
    var scopeKey: String
    var entries: [Int: LibraryReadinessEntry]
    /// When each show's page was last opened, for "New updates". Nil in older files.
    var openedAt: [Int: Date]?
    /// By show, when each of its `LibraryNews.topics` was first known. Nil in older files.
    var newsKnownAt: [Int: [String: Date]]?
    /// For the row "Because you saved …" on Discover. Nil in older files.
    var suggestions: SavedSuggestions?
}

extension LibraryReadinessSnapshot: Codable {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        scopeKey = try values.decode(String.self, forKey: .scopeKey)
        entries = try values.decode([Int: LibraryReadinessEntry].self, forKey: .entries)
        openedAt = try values.decodeIfPresent([Int: Date].self, forKey: .openedAt)
        newsKnownAt = try values.decodeIfPresent([Int: [String: Date]].self, forKey: .newsKnownAt)
        // Bad ones are dropped. They mustn't take the rest of the file with them.
        suggestions = try? values.decodeIfPresent(SavedSuggestions.self, forKey: .suggestions)
    }
}

extension Show {
    /// A copy with the given fields replaced; `.some(nil)` clears an artwork path.
    func with(overview: String? = nil, posterPath: String?? = nil, backdropPath: String?? = nil) -> Show {
        Show(
            id: id, name: name, posterPath: posterPath ?? self.posterPath, overview: overview ?? self.overview,
            genres: genres, status: status, lastAirDate: lastAirDate, nextEpisodeAirDate: nextEpisodeAirDate,
            airedEpisodeCount: airedEpisodeCount, voteAverage: voteAverage, voteCount: voteCount, seasons: seasons,
            backdropPath: backdropPath ?? self.backdropPath, declaredSeasonCount: declaredSeasonCount,
            declaredEpisodeCount: declaredEpisodeCount, nextEpisodeEvidence: nextEpisodeEvidence,
            evidenceFetchedAt: evidenceFetchedAt, sampleSnapshotDate: sampleSnapshotDate
        )
    }
}

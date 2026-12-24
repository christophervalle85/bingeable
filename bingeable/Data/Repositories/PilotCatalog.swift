import Foundation

/// A dated TMDB capture for the explicitly labeled sample catalog. Debug builds only: Release has
/// neither the capture nor its pictures, so there it is empty.
nonisolated enum PilotCatalog {
#if DEBUG
    private struct Snapshot: Decodable {
        let capturedAt: Date
        let titles: [Title]
    }

    private struct Title: Decodable {
        let show: TMDBShowDetailDTO
        let seasons: [Season]
    }

    private struct Season: Decodable {
        let seasonNumber: Int
        let episodes: [TMDBSeasonEpisodeDTO]
    }

    private static let snapshot: Snapshot? = {
        guard let url = Bundle.main.url(forResource: "pilot-catalog", withExtension: "json") else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(Snapshot.self, from: Data(contentsOf: url))
        } catch {
            NSLog("Could not load the sample catalog: %@", error.localizedDescription)
            return nil
        }
    }()

    static var capturedAt: Date? { snapshot?.capturedAt }

    static let shows: [Show] = {
        guard let snapshot else { return [] }
        return snapshot.titles.map {
            TMDBShowRepository.mapDetail($0.show, fetchedAt: snapshot.capturedAt, sampleSnapshotDate: snapshot.capturedAt)
        }
    }()

    static let episodes: [Int: [Int: [ShowEpisode]]] = {
        var result: [Int: [Int: [ShowEpisode]]] = [:]
        for title in snapshot?.titles ?? [] {
            for season in title.seasons {
                result[title.show.id, default: [:]][season.seasonNumber] =
                    TMDBShowRepository.mapSeasonEpisodes(season.episodes)
            }
        }
        return result
    }()
#else
    static let shows: [Show] = []
    static let episodes: [Int: [Int: [ShowEpisode]]] = [:]
#endif
}

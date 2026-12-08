import Foundation

/// Where `TMDBShowRepository` gets show detail, streaming providers and season episodes.
/// `TMDBClient` calls TMDB directly with a key; `CatalogShowDetailClient` calls the
/// `showDetail` function, which holds the key on the server.
nonisolated protocol ShowDetailSource: Sendable {
    /// The detail, and the time its evidence is vouched for. The repository clamps that time
    /// so it is never later than the device's current time.
    func showDetail(id: Int) async throws -> (TMDBShowDetailDTO, Date)
    /// Streaming providers. `region` is an ISO 3166-1 alpha-2 code the caller already validated.
    func watchProviders(id: Int, region: String) async throws -> TMDBWatchProviderResponse
    func seasonDetail(showID: Int, seasonNumber: Int) async throws -> TMDBSeasonDetailDTO
    func seasonDetails(showID: Int, seasonNumbers: [Int]) async throws -> TMDBSeasonBatchDTO

    /// The most seasons one `seasonDetails` call may carry.
    var maxSeasonsPerBatch: Int { get }
    /// Whether single-season reads should be widened into batches of the show's other
    /// released seasons, so a cold Show Detail open costs a few requests instead of one per season.
    var prefersSeasonBatches: Bool { get }
    /// True when `seasonDetail(showID:seasonNumber:)` sends the same request as a one-season
    /// `seasonDetails`, so a failed one-season batch is not worth sending again on its own.
    var singleSeasonReadIsBatch: Bool { get }
}

nonisolated extension ShowDetailSource {
    var maxSeasonsPerBatch: Int { 8 }
    var prefersSeasonBatches: Bool { false }
    var singleSeasonReadIsBatch: Bool { false }
}

/// Errors that mean the source refused or could not serve the request right now.
/// Season loops stop on these instead of spending more of the allowance.
nonisolated enum ShowDetailRefusal {
    static func stopsSeasonLoop(_ error: any Error) -> Bool {
        switch error {
        case CatalogShowDetailError.rateLimited, CatalogShowDetailError.unavailable:
            return true
        case let TMDBError.requestFailed(status):
            return status == 429 || status == 503
        default:
            return false
        }
    }

    /// How long automatic reloads wait after a 429: the response's `Retry-After`, or 60 s
    /// (the function's own default) when it's missing. nil for every other error.
    static func automaticRetryDelay(after error: any Error) -> TimeInterval? {
        switch error {
        case let CatalogShowDetailError.rateLimited(retryAfter):
            return retryAfter ?? 60
        case TMDBError.requestFailed(429):
            return 60
        default:
            return nil
        }
    }

    /// Whole-request failures of a widened season batch that one bad season can cause
    /// (the function answers 404 for the whole request if any season is unlisted or cached
    /// not-found). The requested season is retried alone; read-ahead seasons drop quietly.
    static func isolatesSeasonBatch(_ error: any Error) -> Bool {
        switch error {
        case CatalogShowDetailError.notFound, CatalogShowDetailError.invalidResponse, TMDBError.invalidResponse:
            return true
        default:
            return false
        }
    }

    /// A region the `showDetail` function and TMDB accept: exactly two ASCII capital letters
    /// (after trimming and uppercasing, as the repository always did). `419` and `""` give nil.
    static func validRegion(_ code: String) -> String? {
        let region = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard region.utf8.count == 2, region.utf8.allSatisfy({ (65...90).contains($0) }) else { return nil }
        return region
    }
}

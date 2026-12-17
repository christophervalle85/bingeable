import Foundation

/// Spaces out requests with a token bucket so a burst stays under the server's per-install
/// limit. Callers wait their turn in arrival order.
actor RequestPacer {
    /// The Library's background passes. The server allows each install a burst of 10 and 2
    /// requests a second (`INSTALL` in functions/request-guard.js); these stay under both so a
    /// Show Detail the user opens meanwhile still has room.
    static let libraryBurst = 8
    static let libraryRatePerSecond = 1.5

    private let burst: Int
    private let interval: TimeInterval
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (UInt64) async throws -> Void
    /// GCRA's theoretical arrival time: the bucket is full again once the clock passes it.
    private var fullAt: Date?

    init(
        burst: Int = RequestPacer.libraryBurst,
        perSecond: Double = RequestPacer.libraryRatePerSecond,
        now: @escaping @Sendable () -> Date = { .now },
        sleep: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }
    ) {
        self.burst = max(1, burst)
        interval = 1 / max(perSecond, 0.001)
        self.now = now
        self.sleep = sleep
    }

    /// Waits until a request may be sent. The slot is reserved before waiting, so concurrent
    /// callers queue in order; a cancelled wait throws `CancellationError` and its slot is spent.
    func acquire() async throws {
        let current = now()
        let base = max(fullAt ?? current, current)
        let allowedAt = base.addingTimeInterval(-Double(burst - 1) * interval)
        fullAt = base.addingTimeInterval(interval)
        let wait = allowedAt.timeIntervalSince(current)
        if wait > 0 {
            try await sleep(UInt64(wait * 1_000_000_000))
        }
        try Task.checkCancellation()
    }
}

/// A repository whose detail and season calls wait for a `RequestPacer`. The Library's
/// background passes use it; Show Detail uses the repository directly, so a show the user
/// opens isn't paced. Each call takes one turn: a season batch is one request, and the rare
/// one-season-at-a-time fallback for a failing batch can send more, which the margin under
/// the server's limit absorbs. A call answered from cache still takes its turn.
nonisolated struct PacedShowRepository: ShowRepository {
    let base: any ShowRepository
    let pacer: RequestPacer

    func trendingShows() async throws -> [Show] { try await base.trendingShows() }
    func popularShows() async throws -> [Show] { try await base.popularShows() }
    func searchShows(query: String) async throws -> [Show] { try await base.searchShows(query: query) }

    func showDetail(showID: Int) async throws -> Show {
        try await pacer.acquire()
        return try await base.showDetail(showID: showID)
    }

    func refreshShowDetail(showID: Int) async throws -> ShowDetailRefresh {
        try await pacer.acquire()
        return try await base.refreshShowDetail(showID: showID)
    }

    func watchProviders(showID: Int) async throws -> [WatchProvider] { try await base.watchProviders(showID: showID) }
    func watchAvailability(showID: Int) async throws -> WatchAvailability { try await base.watchAvailability(showID: showID) }

    func seasonEpisodes(showID: Int, seasonNumber: Int) async throws -> [ShowEpisode] {
        try await pacer.acquire()
        return try await base.seasonEpisodes(showID: showID, seasonNumber: seasonNumber)
    }

    func seasonEpisodes(showID: Int, seasonNumbers: [Int]) async -> [Int: [ShowEpisode]] {
        do { try await pacer.acquire() } catch { return [:] }
        return await base.seasonEpisodes(showID: showID, seasonNumbers: seasonNumbers)
    }

    func seasonEpisodesUnlessRefused(showID: Int, seasonNumbers: [Int]) async throws -> [Int: [ShowEpisode]] {
        try await pacer.acquire()
        return try await base.seasonEpisodesUnlessRefused(showID: showID, seasonNumbers: seasonNumbers)
    }

    func clearCache() async { await base.clearCache() }
}

import Foundation

/// Season start dates and a missing next episode do not establish that a season is complete.
enum WatchGuideRelease {
    struct SeasonVerification: Sendable {
        var completed = Set<Int>()
        var needsRetry = false
    }

    static func completeSeasons(for show: Show, using repository: any ShowRepository) async -> Set<Int> {
        await verifySeasons(for: show, using: repository).completed
    }

    static func verifySeasons(for show: Show, using repository: any ShowRepository) async -> SeasonVerification {
        var result = SeasonVerification()
        let reference = show.sampleSnapshotDate ?? .now
        guard canVerify(show, asOf: reference) else { return result }
        let cutoff = startOfUTCDay(reference)
        let candidates = regularSeasons(for: show).filter { season in
            (season.episodeCount ?? 0) > 0 && season.airDate.map { $0 < cutoff } != false
                && canVerifySchedule(for: season.seasonNumber, show: show)
        }
        // Bound each response and keep only one request in flight per title.
        let batchSize = 8
        for start in stride(from: 0, to: candidates.count, by: batchSize) {
            guard !Task.isCancelled else { return SeasonVerification(needsRetry: true) }
            let batch = candidates[start..<min(start + batchSize, candidates.count)]
            let rows = await repository.seasonEpisodes(showID: show.id, seasonNumbers: batch.map(\.seasonNumber))
            for season in batch {
                guard let episodes = rows[season.seasonNumber] else {
                    result.needsRetry = true
                    continue
                }
                if isComplete(season, episodes: episodes, for: show, asOf: reference) {
                    result.completed.insert(season.seasonNumber)
                }
            }
        }
        return result
    }

    static func isComplete(
        _ season: ShowSeason, episodes: [ShowEpisode], for show: Show, asOf: Date = .now
    ) -> Bool {
        let reference = show.sampleSnapshotDate ?? asOf
        let cutoff = startOfUTCDay(reference)
        guard season.seasonNumber > 0, canVerify(show, asOf: reference),
              canVerifySchedule(for: season.seasonNumber, show: show),
              let count = season.episodeCount, count > 0, episodes.count == count else { return false }

        var numbers = Set<Int>()
        for episode in episodes {
            guard episode.seasonNumber == season.seasonNumber,
                  (1...count).contains(episode.episodeNumber),
                  numbers.insert(episode.episodeNumber).inserted,
                  let date = episode.airDate, date < cutoff,
                  (episode.episodeType == "finale") == (episode.episodeNumber == count)
            else { return false }
        }
        return true
    }

    static func isFullSeries(_ show: Show, completedSeasons: Set<Int>, asOf: Date = .now) -> Bool {
        guard canVerify(show, asOf: show.sampleSnapshotDate ?? asOf), show.status == .ended,
              show.nextEpisodeEvidence == .noneScheduled, show.nextEpisodeAirDate == nil,
              let count = show.declaredSeasonCount, count > 0, listedSeasonCount(for: show) == count,
              completedSeasons.count == count, contiguousSeasons(completedSeasons)
        else { return false }

        let regular = regularSeasonRows(for: show)
        var total = 0
        for season in regular {
            guard let expected = season.episodeCount, expected > 0 else { return false }
            let (sum, overflow) = total.addingReportingOverflow(expected)
            guard !overflow else { return false }
            total = sum
        }
        return show.declaredEpisodeCount.map { $0 == total } ?? true
    }

    static func hasFreshEvidence(_ show: Show, asOf: Date = .now) -> Bool {
        let reference = show.sampleSnapshotDate ?? asOf
        guard let fetched = show.evidenceFetchedAt, fetched <= reference else { return false }
        return reference < freshnessDeadline(show, fetched: fetched)
    }

    static func evidenceExpiry(_ show: Show) -> Date? {
        guard show.sampleSnapshotDate == nil, let fetched = show.evidenceFetchedAt else { return nil }
        return freshnessDeadline(show, fetched: fetched)
    }

    private static func freshnessDeadline(_ show: Show, fetched: Date) -> Date {
        let settled = show.status == .ended && show.nextEpisodeEvidence == .noneScheduled && show.nextEpisodeAirDate == nil
        let expiry = fetched.addingTimeInterval(settled ? 7 * 86400 : 86400)
        if let next = show.nextEpisodeAirDate, next > fetched { return min(next, expiry) }
        return expiry
    }

    private static func canVerify(_ show: Show, asOf reference: Date) -> Bool {
        show.status != .planned && show.status != .pilot && hasFreshEvidence(show, asOf: reference)
    }

    private static func canVerifySchedule(for season: Int, show: Show) -> Bool {
        switch show.nextEpisodeEvidence {
        case .noneScheduled:
            return show.nextEpisodeAirDate == nil
        case let .announced(nextSeason, _):
            guard let nextSeason, nextSeason > 0 else { return false }
            return nextSeason != season
        case nil:
            return false
        }
    }

    private static func startOfUTCDay(_ date: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar.startOfDay(for: date)
    }

    static func description(for show: Show, completedSeasons: Set<Int>) -> String? {
        guard hasFreshEvidence(show) else { return nil }
        if isFullSeries(show, completedSeasons: completedSeasons) { return "Full series" }
        guard let latest = completedSeasons.max() else { return nil }
        if contiguousSeasons(completedSeasons), latest > 1 {
            return "\(latest) full seasons"
        }
        return "Season \(latest) complete"
    }

    static func isContinuing(_ show: Show) -> Bool {
        show.status == .returningSeries || show.status == .inProduction
    }

    static func regularSeasons(for show: Show) -> [ShowSeason] {
        let byNumber = Dictionary(grouping: regularSeasonRows(for: show), by: \.seasonNumber)
        return byNumber.values
            .compactMap { rows in rows.count == 1 ? rows.first : nil }
            .sorted { $0.seasonNumber < $1.seasonNumber }
    }

    static func listedSeasonCount(for show: Show) -> Int? {
        let numbers = regularSeasonRows(for: show).map(\.seasonNumber).sorted()
        guard !numbers.isEmpty, numbers == Array(1...numbers.count) else { return nil }
        return numbers.count
    }

    private static func regularSeasonRows(for show: Show) -> [ShowSeason] {
        (show.seasons ?? []).filter { $0.seasonNumber > 0 }
    }

    static func contiguousSeasons(_ numbers: Set<Int>) -> Bool {
        numbers.min() == 1 && numbers.max() == numbers.count
    }
}

struct DiscoverGuideCatalog {
    struct Row: Identifiable {
        let id: String
        let title: String
        let shows: [Show]
    }

    let shows: [Show]
    private let completedSeasons: [Int: Set<Int>]
    private let publishedCardsByID: [Int: DiscoverCatalogCard]?
    private let evaluatedAt: Date

    init(shows: [Show], completedSeasons: [Int: Set<Int>]) {
        self.shows = shows
        self.completedSeasons = completedSeasons
        publishedCardsByID = nil
        evaluatedAt = .now
    }

    init(publishedCards: [DiscoverCatalogCard], asOf date: Date) {
        shows = publishedCards.map(\.show)
        completedSeasons = [:]
        publishedCardsByID = Dictionary(
            publishedCards.map { ($0.show.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        evaluatedAt = date
    }

    var features: [Show] {
        let ended = shows.filter { isFullSeries($0) && listedSeasonCount(for: $0) != 1 }
            .max { ($0.lastAirDate ?? .distantPast) < ($1.lastAirDate ?? .distantPast) }
        let continuing = shows.first { isContinuing($0) && !verifiedSeasons(for: $0).isEmpty }
        return [ended, continuing].compactMap { $0 }
    }

    var bingeWorthyShows: [Show] {
        var seen = Set<Int>()
        let rated = shows.compactMap { show -> (show: Show, score: Double, votes: Int)? in
            guard isReadyFromStart(show),
                  let mean = show.voteAverage, (7.5...10).contains(mean),
                  let votes = show.voteCount, votes >= 100,
                  seen.insert(show.id).inserted
            else { return nil }

            // Anchor a small sample with 100 prior votes at 7.0.
            let score = (mean * Double(votes) + 7.0 * 100) / (Double(votes) + 100)
            return (show, score, votes)
        }
        return rated.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.votes != $1.votes { return $0.votes > $1.votes }
            return $0.show.id < $1.show.id
        }.map(\.show)
    }

    var genreRows: [Row] {
        var seenShows = Set<Int>()
        let eligible = shows.filter { isReadyFromStart($0) && seenShows.insert($0.id).inserted }
        var seenGenres = Set<Int>()
        let genres = eligible.flatMap(\.genres)
            .filter { !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && seenGenres.insert($0.id).inserted }
            .sorted {
                let order = $0.name.localizedStandardCompare($1.name)
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            }
        return genres.map { genre in
            let members = eligible.filter { show in show.genres.contains { $0.id == genre.id } }
            return Row(id: "genre-\(genre.id)", title: genre.name, shows: members)
        }
    }

    private func isReadyFromStart(_ show: Show) -> Bool {
        verifiedSeasons(for: show).contains(1)
    }

    var remainingShows: [Show] {
        let featuredIDs = Set(features.map(\.id))
        return shows.filter { !featuredIDs.contains($0.id) }
    }

    func rows(for entries: [Show]) -> [Row] {
        var running: [Show] = []
        var oneSeason: [Show] = []
        var complete: [Show] = []
        var partial: [Show] = []
        var other: [Show] = []

        for show in entries {
            if isFullSeries(show) {
                if listedSeasonCount(for: show) == 1 {
                    oneSeason.append(show)
                } else {
                    complete.append(show)
                }
            } else if verifiedSeasons(for: show).isEmpty {
                other.append(show)
            } else if isContinuing(show) {
                running.append(show)
            } else {
                partial.append(show)
            }
        }

        return [
            Row(id: "running", title: "Still running", shows: running),
            Row(id: "one-season", title: "One-season stories", shows: oneSeason),
            Row(id: "complete-series", title: "Complete series", shows: complete),
            Row(id: "full-seasons", title: "Full seasons available", shows: partial),
            Row(id: "more", title: "More to explore", shows: other)
        ].filter { !$0.shows.isEmpty }
    }

    func fact(
        for show: Show,
        featured: Bool = false,
        fromStart: Bool = false,
        verifying: Bool = false
    ) -> String? {
        if let publishedCardsByID {
            return publishedCardsByID[show.id]?.readinessLabel(asOf: evaluatedAt) ?? "Readiness unconfirmed"
        }

        if isFullSeries(show) {
            if featured { return "Watch the whole series" }
            if fromStart { return "Full series" }
            let seasonCount = WatchGuideRelease.listedSeasonCount(for: show) ?? 0
            if seasonCount == 1, let count = episodeCount(for: show) {
                return "\(count) \(count == 1 ? "episode" : "episodes")"
            }
            if seasonCount > 0 { return "\(seasonCount) \(seasonCount == 1 ? "season" : "seasons")" }
            return "Full series"
        }

        let verified = verifiedSeasons(for: show)
        let through = (1...max(verified.count, 1)).prefix(while: verified.contains).count
        if through > 1 {
            return featured ? "Watch through season \(through)" : "Through season \(through)"
        }
        if let season = fromStart && through == 1 ? 1 : verified.max() {
            return featured ? "Watch season \(season)" : "Season \(season) complete"
        }

        if verifying { return nil }
        if show.status == .ended { return "Series ended · Readiness unconfirmed" }
        if show.status == .canceled { return "Series canceled · Readiness unconfirmed" }
        return "Readiness unconfirmed"
    }

    func verifiedSeasons(for show: Show) -> Set<Int> {
        if let publishedCardsByID {
            return publishedCardsByID[show.id]?.verifiedSeasons(asOf: evaluatedAt) ?? []
        }
        guard show.status != .planned, show.status != .pilot,
              WatchGuideRelease.hasFreshEvidence(show) else { return [] }
        return (completedSeasons[show.id] ?? []).filter { $0 > 0 }
    }

    private func isFullSeries(_ show: Show) -> Bool {
        if let publishedCardsByID {
            return publishedCardsByID[show.id]?.isFullSeries(asOf: evaluatedAt) == true
        }
        return WatchGuideRelease.isFullSeries(show, completedSeasons: verifiedSeasons(for: show))
    }

    private func listedSeasonCount(for show: Show) -> Int? {
        if publishedCardsByID != nil {
            return show.declaredSeasonCount ?? verifiedSeasons(for: show).count
        }
        return WatchGuideRelease.listedSeasonCount(for: show)
    }

    private func isContinuing(_ show: Show) -> Bool {
        show.status == .returningSeries || show.status == .inProduction
    }

    private func episodeCount(for show: Show) -> Int? {
        let seasons = WatchGuideRelease.regularSeasons(for: show)
        let counts = seasons.compactMap(\.episodeCount)
        guard WatchGuideRelease.listedSeasonCount(for: show) != nil, counts.count == seasons.count, counts.allSatisfy({ $0 > 0 }) else { return nil }
        return counts.reduce(0, +)
    }
}

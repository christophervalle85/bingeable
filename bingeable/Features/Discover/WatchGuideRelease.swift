import Foundation

/// Season start dates and a missing next episode do not establish that a season is complete.
enum WatchGuideRelease {
    struct SeasonVerification: Sendable {
        var completed = Set<Int>()
        /// The day the latest of them became complete, as an air date.
        var latestCompletedOn: Date?
        var needsRetry = false
        /// The source refused (429 or 503), so verification stopped early.
        var refused = false
        /// After a 429, how long automatic reloads should wait (`Retry-After`).
        var retryAfter: TimeInterval?
    }

    static func completeSeasons(for show: Show, using repository: any ShowRepository) async -> Set<Int> {
        await verifySeasons(for: show, using: repository).completed
    }

    static func verifySeasons(
        for show: Show, using repository: any ShowRepository, asOf: Date = .now
    ) async -> SeasonVerification {
        var result = SeasonVerification()
        let reference = show.sampleSnapshotDate ?? asOf
        guard canVerify(show, asOf: reference) else { return result }
        let cutoff = startOfUTCDay(reference)
        let candidates = regularSeasons(for: show).filter { season in
            (season.episodeCount ?? 0) > 0
                && season.airDate.map { $0 < cutoff || AirDay.isOut($0, asOf: reference) } != false
                && canVerifySchedule(for: season.seasonNumber, show: show, releasedOn: season.airDate)
        }
        // Bound each response and keep only one request in flight per title.
        let batchSize = 8
        for start in stride(from: 0, to: candidates.count, by: batchSize) {
            guard !Task.isCancelled else { return SeasonVerification(needsRetry: true) }
            let batch = candidates[start..<min(start + batchSize, candidates.count)]
            let rows: [Int: [ShowEpisode]]
            do {
                rows = try await repository.seasonEpisodesUnlessRefused(showID: show.id, seasonNumbers: batch.map(\.seasonNumber))
            } catch {
                // Stop instead of spending more of the allowance on the remaining batches.
                result.needsRetry = true
                result.refused = true
                result.retryAfter = ShowDetailRefusal.automaticRetryDelay(after: error)
                return result
            }
            for season in batch {
                guard let episodes = rows[season.seasonNumber] else {
                    result.needsRetry = true
                    continue
                }
                if isComplete(season, episodes: episodes, for: show, asOf: reference) {
                    result.completed.insert(season.seasonNumber)
                    if season.seasonNumber == result.completed.max() {
                        result.latestCompletedOn = completionDay(of: episodes)
                    }
                }
            }
        }
        return result
    }

    /// A season that came out in one day is complete on that day. Any other is from the day after
    /// its last episode, which may only air in the evening.
    static func isComplete(
        _ season: ShowSeason, episodes: [ShowEpisode], for show: Show, asOf: Date = .now, timeZone: TimeZone = .current
    ) -> Bool {
        let reference = show.sampleSnapshotDate ?? asOf
        let cutoff = startOfUTCDay(reference)
        let releaseDay = singleAirDate(of: episodes).flatMap { AirDay.isOut($0, asOf: reference, in: timeZone) ? $0 : nil }
        guard season.seasonNumber > 0, canVerify(show, asOf: reference),
              canVerifySchedule(for: season.seasonNumber, show: show, releasedOn: releaseDay),
              let count = season.episodeCount, count > 0, episodes.count == count else { return false }

        let numbers = Set(episodes.map(\.episodeNumber))
        guard numbers.count == count, let first = numbers.min(), let last = numbers.max(),
              first > 0, last <= largestSourceInteger else { return false }

        if first != 1 || last != count {
            guard let sourceSeasonID = season.sourceSeasonID,
                  let range = seriesEpisodeRange(for: season, in: show), first == range.lowerBound, last == range.upperBound
            else { return false }

            var episodeIDs = Set<Int>()
            for episode in episodes {
                guard episode.sourceSeasonID == sourceSeasonID, episode.sourceShowID == show.id,
                      let episodeID = episode.sourceEpisodeID, (1...largestSourceInteger).contains(episodeID),
                      episodeIDs.insert(episodeID).inserted else { return false }
            }
        }

        return episodes.allSatisfy { episode in
            guard episode.seasonNumber == season.seasonNumber,
                  episode.sourceShowID == nil || episode.sourceShowID == show.id,
                  episode.sourceSeasonID == nil || season.sourceSeasonID == nil || episode.sourceSeasonID == season.sourceSeasonID,
                  let date = episode.airDate, date < cutoff || releaseDay != nil else { return false }
            return (episode.episodeType == "finale") == (episode.episodeNumber == last)
        }
    }

    /// The day a complete season became complete, as `isComplete` goes by it.
    static func completionDay(of episodes: [ShowEpisode]) -> Date? {
        singleAirDate(of: episodes) ?? episodes.compactMap(\.airDate).max()?.addingTimeInterval(86_400)
    }

    /// The latest season that has started, if it may have come out in full so recently that it is
    /// still news. Its episodes decide.
    static func seasonThatMayHaveJustFinished(
        _ show: Show, asOf now: Date = .now, timeZone: TimeZone = .current
    ) -> Int? {
        guard show.sampleSnapshotDate == nil,
              let latest = regularSeasons(for: show).last(where: { $0.airDate.map { AirDay.isOut($0, asOf: now, in: timeZone) } == true }),
              let started = latest.airDate, canVerifySchedule(for: latest.seasonNumber, show: show, releasedOn: started)
        else { return nil }
        let last = max(started, show.lastAirDate ?? started)
        return (0...LibraryNews.days).contains(-AirDay.days(from: now, to: last, in: timeZone)) ? latest.seasonNumber : nil
    }

    /// The day of the next episode, until it is out.
    static func upcomingEpisode(of show: Show, asOf now: Date = .now, timeZone: TimeZone = .current) -> Date? {
        show.nextEpisodeAirDate.flatMap { AirDay.isOut($0, asOf: now, in: timeZone) ? nil : $0 }
    }

    /// The date all the episodes share, if they do.
    private static func singleAirDate(of episodes: [ShowEpisode]) -> Date? {
        guard let date = episodes.first?.airDate, episodes.allSatisfy({ $0.airDate == date }) else { return nil }
        return date
    }

    // Source identifiers and counts must fit the same integer range used by the catalog worker.
    private static let largestSourceInteger = 9_007_199_254_740_991

    private static func seriesEpisodeRange(for season: ShowSeason, in show: Show) -> ClosedRange<Int>? {
        guard season.seasonNumber > 1, (1...largestSourceInteger).contains(show.id),
              let seasonID = season.sourceSeasonID, (1...largestSourceInteger).contains(seasonID),
              let episodeCount = season.episodeCount, episodeCount > 0,
              let inventory = show.seasons else { return nil }
        var seasonNumbers = Set<Int>()
        var precedingIDs = Set<Int>()
        var followingIDs = Set<Int>()
        var matchedSeason = false
        var offset = 0

        // Earlier regular seasons must account for every number before this season.
        for row in inventory {
            guard (0...largestSourceInteger).contains(row.seasonNumber),
                  seasonNumbers.insert(row.seasonNumber).inserted else { return nil }
            if row.seasonNumber == 0 { continue }
            if row.seasonNumber == season.seasonNumber {
                guard row.sourceSeasonID == seasonID, row.episodeCount == episodeCount else { return nil }
                matchedSeason = true
            } else {
                guard row.sourceSeasonID != seasonID else { return nil }
                if row.seasonNumber > season.seasonNumber {
                    if let id = row.sourceSeasonID { followingIDs.insert(id) }
                    continue
                }

                guard let id = row.sourceSeasonID, (1...largestSourceInteger).contains(id),
                      let count = row.episodeCount, (1...largestSourceInteger).contains(count),
                      precedingIDs.insert(id).inserted
                else { return nil }
                let (total, overflow) = offset.addingReportingOverflow(count)
                guard !overflow, total <= largestSourceInteger else { return nil }
                offset = total
            }
        }

        let (terminal, overflow) = offset.addingReportingOverflow(episodeCount)
        guard matchedSeason, precedingIDs.count == season.seasonNumber - 1,
              precedingIDs.isDisjoint(with: followingIDs), !overflow, terminal <= largestSourceInteger else { return nil }
        return (offset + 1)...terminal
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

    /// Whether the evidence is recent enough, also when the next episode has aired since.
    static func isWithinLease(_ show: Show, asOf now: Date) -> Bool {
        guard let fetched = show.evidenceFetchedAt, fetched <= now else { return false }
        return now < fetched.addingTimeInterval(freshnessWindow(show))
    }

    static func evidenceExpiry(_ show: Show) -> Date? {
        guard show.sampleSnapshotDate == nil, let fetched = show.evidenceFetchedAt else { return nil }
        return freshnessDeadline(show, fetched: fetched)
    }

    /// Whether an automatic reload should refresh this show's evidence now. Evidence can stay old
    /// after a successful refresh (the server's change feed is off or behind, or it served a stale
    /// entry), so a show whose last real refresh already returned old evidence is due again only
    /// when its evidence expired after that refresh (an air date passed) or after
    /// `refreshRetryWindow`. `lastRefresh` is the last fetch that actually succeeded.
    static func automaticRefreshDue(_ show: Show, lastRefresh: Date?, asOf: Date = .now) -> Bool {
        guard show.evidenceFetchedAt != nil, !hasFreshEvidence(show, asOf: asOf) else { return false }
        guard let lastRefresh, lastRefresh <= asOf else { return true }
        if let expiry = evidenceExpiry(show), expiry > lastRefresh { return true }
        return asOf >= lastRefresh.addingTimeInterval(refreshRetryWindow(show))
    }

    /// How long to wait before refreshing again when a refresh returned evidence that was already
    /// expired: 7 days for a settled finished show; otherwise 6 hours, the server's cache time for
    /// an ongoing show's detail.
    static func refreshRetryWindow(_ show: Show) -> TimeInterval {
        isSettled(show) ? 7 * 86400 : 6 * 3600
    }

    /// The lease of the show's evidence tier as of its evidence time (2, 9 or 32 days), the same
    /// window the catalog job gives a caption. Without an evidence time the shortest applies.
    static func freshnessWindow(_ show: Show) -> TimeInterval {
        guard let fetched = show.evidenceFetchedAt else { return EvidenceTier.airing.lease }
        return EvidenceTier.of(show, observedAt: fetched).lease
    }

    private static func isSettled(_ show: Show) -> Bool {
        let finished = show.status == .ended || show.status == .canceled
        return finished && show.nextEpisodeEvidence == .noneScheduled && show.nextEpisodeAirDate == nil
    }

    private static func freshnessDeadline(_ show: Show, fetched: Date) -> Date {
        let expiry = fetched.addingTimeInterval(freshnessWindow(show))
        if let next = show.nextEpisodeAirDate, next > fetched { return min(next, expiry) }
        return expiry
    }

    private static func canVerify(_ show: Show, asOf reference: Date) -> Bool {
        show.status != .planned && show.status != .pilot && hasFreshEvidence(show, asOf: reference)
    }

    /// `releaseDay` is the one day the season came out, if it did. Its episodes can still be listed
    /// as the next ones on that day.
    private static func canVerifySchedule(for season: Int, show: Show, releasedOn releaseDay: Date?) -> Bool {
        switch show.nextEpisodeEvidence {
        case .noneScheduled:
            return show.nextEpisodeAirDate == nil
        case let .announced(nextSeason, _):
            guard let nextSeason, nextSeason > 0 else { return false }
            return nextSeason != season || (releaseDay != nil && show.nextEpisodeAirDate == releaseDay)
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

    /// The caption for a card: a published card's label and status come from one summary
    /// evaluation; unpublished shows get the release label with no status.
    func readinessFact(
        for show: Show,
        featured: Bool = false,
        fromStart: Bool = false,
        verifying: Bool = false
    ) -> DiscoverCatalogCard.ReadinessFact? {
        if let publishedCardsByID {
            return publishedCardsByID[show.id]?.readinessFact(asOf: evaluatedAt) ?? .unconfirmed
        }
        return unpublishedLabel(for: show, featured: featured, fromStart: fromStart, verifying: verifying)
            .map { .init(label: $0, isVerified: !verifiedSeasons(for: show).isEmpty) }
    }

    /// The caption label alone.
    func fact(
        for show: Show,
        featured: Bool = false,
        fromStart: Bool = false,
        verifying: Bool = false
    ) -> String? {
        readinessFact(for: show, featured: featured, fromStart: fromStart, verifying: verifying)?.label
    }

    private func unpublishedLabel(for show: Show, featured: Bool, fromStart: Bool, verifying: Bool) -> String? {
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

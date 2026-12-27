import Foundation

/// When a saved Library show is due for a background refresh, and when its saved season
/// checks can be reused after one.
nonisolated enum LibraryRefreshPolicy {
    /// Saved season checks older than this are redone (the server's `SEASON_COPY_MAX_AGE`).
    static let seasonReuseMaxAge: TimeInterval = 14 * 86_400

    /// `now` for a show with no saved entry, unverified seasons (unless they aren't needed), or a
    /// `lastCheckedAt` in the future; otherwise the earliest of its tier's next refresh, its next
    /// air date after the last check, and its evidence expiry if that is after the last check. A
    /// season that hadn't started here yet makes the show due when it does.
    static func dueAt(
        _ entry: LibraryReadinessEntry?, needsSeasons: Bool = true, now: Date, timeZone: TimeZone = .current
    ) -> Date {
        guard let entry else { return now }
        let seasonsVerified = entry.completedSeasons != nil && entry.seasonsVerifiedAt != nil
        if !seasonsVerified, needsSeasons { return now }
        let checked = entry.lastCheckedAt
        guard checked <= now else { return now }

        let show = entry.show
        var interval = EvidenceTier.of(show, observedAt: checked).refreshInterval
        var expiry = evidenceExpiry(show)
        if let deadline = expiry, deadline <= checked {
            // Already expired when checked (server behind, or a show that keeps failing): wait the
            // retry window instead of coming due on every pass.
            interval = refreshRetryWindow(show)
            expiry = nil
        }
        var due = checked.addingTimeInterval(interval)
        if let next = show.nextEpisodeAirDate, next > checked { due = min(due, next) }
        if let expiry { due = min(due, expiry) }
        if let release = releaseAhead(show, checked: checked, timeZone: timeZone) { due = min(due, release) }
        return due
    }

    /// Whether `refreshed` describes the same seasons and schedule as the saved show, and the
    /// saved season checks are recent enough to keep instead of fetching the seasons again.
    /// - Parameter justFinished: The season that may have come out in full in the last few days, if
    ///   any. Its last episode can be marked as the finale later than that, with nothing else
    ///   changed, so it is looked at again until it is known to be complete, and since when.
    static func canReuseSeasons(
        saved: LibraryReadinessEntry, refreshed: Show, justFinished: Int?, asOf: Date, timeZone: TimeZone = .current
    ) -> Bool {
        guard let completed = saved.completedSeasons, let verified = saved.seasonsVerifiedAt else { return false }
        if let justFinished, !completed.contains(justFinished) || saved.latestCompletedOn == nil { return false }
        // Seasons can't be checked against evidence that had expired already.
        if let expiry = evidenceExpiry(saved.show), expiry <= saved.lastCheckedAt { return false }
        let age = asOf.timeIntervalSince(verified)
        guard age >= 0, age <= seasonReuseMaxAge else { return false }
        if let release = releaseAhead(saved.show, checked: verified, timeZone: timeZone), release <= asOf { return false }

        let old = saved.show
        return sameStatus(old.status, refreshed.status)
            && old.seasons == refreshed.seasons
            && old.nextEpisodeAirDate == refreshed.nextEpisodeAirDate
            && old.nextEpisodeEvidence == refreshed.nextEpisodeEvidence
            && old.declaredSeasonCount == refreshed.declaredSeasonCount
            && old.declaredEpisodeCount == refreshed.declaredEpisodeCount
    }

    /// When the first season that hadn't started here at the time of the check does. It may come
    /// out in one day, which only its episodes tell. Not one with later episodes scheduled.
    private static func releaseAhead(_ show: Show, checked: Date, timeZone: TimeZone) -> Date? {
        (show.seasons ?? []).compactMap { season -> Date? in
            guard season.seasonNumber > 0, let date = season.airDate,
                  show.nextEpisodeAirDate.map({ $0 <= date }) ?? true else { return nil }
            let release = AirDay.release(of: date, in: timeZone)
            return release > checked ? release : nil
        }.min()
    }

    /// `ShowStatus`'s own `==` is main-actor isolated, so this policy compares cases itself.
    private static func sameStatus(_ lhs: ShowStatus?, _ rhs: ShowStatus?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil), (.ended?, .ended?), (.returningSeries?, .returningSeries?), (.inProduction?, .inProduction?),
             (.planned?, .planned?), (.canceled?, .canceled?), (.pilot?, .pilot?):
            return true
        case let (.unknown(left)?, .unknown(right)?):
            return left == right
        default:
            return false
        }
    }

    /// Same rule as `WatchGuideRelease.refreshRetryWindow` (main-actor isolated): 7 days for a
    /// settled finished show, otherwise 6 hours.
    private static func refreshRetryWindow(_ show: Show) -> TimeInterval {
        let finished: Bool
        switch show.status {
        case .ended?, .canceled?: finished = true
        default: finished = false
        }
        let settled = finished && show.nextEpisodeEvidence == .noneScheduled && show.nextEpisodeAirDate == nil
        return settled ? 7 * 86_400 : 6 * 3_600
    }

    /// Same deadline as `WatchGuideRelease.evidenceExpiry`: the tier lease from the evidence time,
    /// cut off at the next air date.
    private static func evidenceExpiry(_ show: Show) -> Date? {
        guard show.sampleSnapshotDate == nil, let fetched = show.evidenceFetchedAt else { return nil }
        let expiry = fetched.addingTimeInterval(EvidenceTier.of(show, observedAt: fetched).lease)
        if let next = show.nextEpisodeAirDate, next > fetched { return min(next, expiry) }
        return expiry
    }
}

import Foundation
import Testing
@testable import bingeable

/// Spec R3: when a saved Library show is due, and when saved season checks can be reused.
@MainActor
struct LibraryRefreshPolicyTests {
    fileprivate static let day: TimeInterval = 86_400
    private static let hour: TimeInterval = 3_600
    /// The last check, `T` in the spec's acceptance criteria. Mid-day UTC.
    private let checked = Date(timeIntervalSince1970: 1_797_000_000)
    private let longAgo = Date(timeIntervalSince1970: 1_600_000_000)

    // MARK: - dueAt

    @Test("A show with no saved entry is due now, on every shelf", arguments: LibraryShelf.allCases)
    func missingEntryIsDue(shelf: LibraryShelf) {
        let now = checked
        #expect(LibraryRefreshPolicy.dueAt(nil, shelf: shelf, now: now) <= now)
    }

    @Test("Unverified seasons outside Finished are due now, even right after a check", arguments: [LibraryShelf.waiting, .watching])
    func unverifiedSeasonsAreDue(shelf: LibraryShelf) {
        let saved = entry(closedShow(fetched: checked), checked: checked, seasonsVerified: false)
        let now = checked.addingTimeInterval(60)
        #expect(LibraryRefreshPolicy.dueAt(saved, shelf: shelf, now: now) <= now)
    }

    @Test("On the Finished shelf, unverified seasons don't make a show due; it waits for its tier")
    func finishedShelfIgnoresUnverifiedSeasons() {
        let saved = entry(closedShow(fetched: checked), checked: checked, seasonsVerified: false)
        let now = checked.addingTimeInterval(60)
        let due = LibraryRefreshPolicy.dueAt(saved, shelf: .finished, now: now)
        #expect(due > now)
        #expect(due == checked.addingTimeInterval(30 * Self.day))
    }

    @Test("AC 3: a closed show checked with current evidence isn't due at +29 d 23 h and is due at +30 d",
          arguments: LibraryShelf.allCases)
    func closedShowWaitsThirtyDays(shelf: LibraryShelf) {
        let saved = entry(closedShow(fetched: checked), checked: checked)
        let almost = checked.addingTimeInterval(29 * Self.day + 23 * Self.hour)
        let thirty = checked.addingTimeInterval(30 * Self.day)

        let dueBefore = LibraryRefreshPolicy.dueAt(saved, shelf: shelf, now: almost)
        #expect(dueBefore > almost)
        #expect(dueBefore == thirty)
        #expect(LibraryRefreshPolicy.dueAt(saved, shelf: shelf, now: thirty) <= thirty)
    }

    @Test("Each tier is due one refresh interval after the last check", arguments: [
        ("airing", 1.0), ("open", 7), ("closed", 30)
    ] as [(String, Double)])
    func tierIntervals(tier: String, days: Double) {
        let show: Show
        switch tier {
        case "airing": show = airingShow(fetched: checked, lastAired: checked.addingTimeInterval(-Self.day))
        case "open": show = openShow(fetched: checked)
        default: show = closedShow(fetched: checked)
        }
        #expect(EvidenceTier.of(show, observedAt: checked).rawValue == tier)
        let due = LibraryRefreshPolicy.dueAt(entry(show, checked: checked), shelf: .waiting, now: checked)
        #expect(due == checked.addingTimeInterval(days * Self.day))
    }

    @Test("A finished show with an undated announced episode, or no next-episode evidence, is open: due after 7 days, not 30",
          arguments: [NextEpisodeEvidence?.some(.announced(seasonNumber: 3, episodeNumber: 1)), nil])
    func finishedButNotSettledIsWeekly(evidence: NextEpisodeEvidence?) {
        let show = copy(closedShow(fetched: checked), evidence: .some(evidence), fetched: checked)
        #expect(EvidenceTier.of(show, observedAt: checked) == .open)
        let saved = entry(show, checked: checked)
        #expect(LibraryRefreshPolicy.dueAt(saved, shelf: .finished, now: checked) == checked.addingTimeInterval(7 * Self.day))
        // Evidence observed 5 days before the check lasts the open tier's 9 days: due 4 days after the check.
        let olderEvidence = entry(copy(show, fetched: checked.addingTimeInterval(-5 * Self.day)), checked: checked)
        #expect(LibraryRefreshPolicy.dueAt(olderEvidence, shelf: .finished, now: checked) == checked.addingTimeInterval(4 * Self.day))
    }

    @Test("A next air date before the tier interval wins")
    func nextAirDateWins() {
        let airDate = checked.addingTimeInterval(12 * Self.hour)
        let show = airingShow(fetched: checked, lastAired: longAgo, next: airDate)
        let due = LibraryRefreshPolicy.dueAt(entry(show, checked: checked), shelf: .watching, now: checked)
        #expect(due == airDate)
    }

    @Test("A next air date already before the last check doesn't make the show due")
    func pastNextAirDateIgnored() {
        // A stale copy can still list an episode that already aired as "next".
        let show = airingShow(fetched: checked, lastAired: longAgo, next: checked.addingTimeInterval(-Self.hour))
        let now = checked.addingTimeInterval(Self.hour)
        let due = LibraryRefreshPolicy.dueAt(entry(show, checked: checked), shelf: .waiting, now: now)
        #expect(due > now)
        #expect(due == checked.addingTimeInterval(Self.day))
    }

    @Test("Evidence expiry wins when it comes before the tier interval")
    func evidenceExpiryWins() {
        // The last check returned evidence the server observed 10 days earlier: it expires at +32 d from then.
        let fetched = checked.addingTimeInterval(-10 * Self.day)
        let saved = entry(closedShow(fetched: fetched), checked: checked)
        let due = LibraryRefreshPolicy.dueAt(saved, shelf: .waiting, now: checked)
        #expect(due == fetched.addingTimeInterval(32 * Self.day))
        #expect(due < checked.addingTimeInterval(30 * Self.day))
    }

    @Test("A lastCheckedAt in the future counts as due (clock moved back)", arguments: LibraryShelf.allCases)
    func futureCheckIsDue(shelf: LibraryShelf) {
        let now = checked
        let saved = entry(closedShow(fetched: now), checked: now.addingTimeInterval(Self.hour))
        #expect(LibraryRefreshPolicy.dueAt(saved, shelf: shelf, now: now) <= now)
    }

    @Test("A season checked in the evening before its release day here is due once that day begins", arguments: [
        // Nothing scheduled, still listed as next, and more episodes to come.
        (NextListed.nothing, LibraryShelf.waiting, true), (.sameDay, .watching, true), (.nextWeek, .waiting, false),
        (.nothing, .finished, true)
    ])
    func releaseDayBeginsLater(next: NextListed, shelf: LibraryShelf, checksAtMidnight: Bool) {
        // 7 p.m. in Chicago is already the release day in UTC.
        let central = TimeZone(secondsFromGMT: -6 * 3_600)!
        let releaseDay = Date(timeIntervalSince1970: 1_797_120_000)
        let evening = releaseDay.addingTimeInterval(Self.hour)
        let midnight = releaseDay.addingTimeInterval(6 * Self.hour)
        let base = airingShow(fetched: evening, lastAired: longAgo)
        let show = copy(
            base, seasons: (base.seasons ?? []) + [ShowSeason(seasonNumber: 3, name: "Season 3", airDate: releaseDay, episodeCount: 8)],
            next: .some(next.date(from: releaseDay)),
            evidence: .some(next == .nothing ? .noneScheduled : .announced(seasonNumber: 3, episodeNumber: next == .sameDay ? 1 : 2)),
            fetched: evening
        )
        let saved = entry(show, checked: evening)
        let due = LibraryRefreshPolicy.dueAt(saved, shelf: shelf, now: evening, timeZone: central)
        #expect((due == midnight) == checksAtMidnight)
        #expect(LibraryRefreshPolicy.dueAt(saved, shelf: shelf, now: evening, timeZone: .gmt) > midnight)

        // The unchanged detail doesn't stand in for looking at the season again.
        func canReuse(at time: Date) -> Bool {
            LibraryRefreshPolicy.canReuseSeasons(saved: saved, refreshed: copy(show, fetched: time), justFinished: nil, asOf: time, timeZone: central)
        }
        #expect(canReuse(at: midnight.addingTimeInterval(-1)))
        #expect(canReuse(at: midnight) != checksAtMidnight)
    }

    enum NextListed {
        case nothing, sameDay, nextWeek

        func date(from releaseDay: Date) -> Date? {
            switch self {
            case .nothing: nil
            case .sameDay: releaseDay
            case .nextWeek: releaseDay.addingTimeInterval(7 * LibraryRefreshPolicyTests.day)
            }
        }
    }

    @Test("dueAt doesn't move as time passes before it")
    func dueIsStable() {
        let saved = entry(openShow(fetched: checked), checked: checked)
        let first = LibraryRefreshPolicy.dueAt(saved, shelf: .waiting, now: checked)
        let later = LibraryRefreshPolicy.dueAt(saved, shelf: .waiting, now: checked.addingTimeInterval(3 * Self.day))
        #expect(first == later)
    }

    // MARK: - canReuseSeasons

    @Test("AC 10: unchanged detail verified within 14 days reuses the saved seasons, whatever the tier", arguments: [
        "airing", "open", "closed"
    ])
    func unchangedDetailReusesSeasons(tier: String) {
        let saved: Show
        switch tier {
        case "airing": saved = airingShow(fetched: checked, lastAired: checked.addingTimeInterval(-Self.day))
        case "open": saved = openShow(fetched: checked)
        default: saved = closedShow(fetched: checked)
        }
        let asOf = checked.addingTimeInterval(Self.day)
        // A refresh brings a new evidence time and may change text and artwork; none of that touches seasons.
        let refreshed = copy(saved, name: "Renamed", posterPath: "/newPoster.jpg", fetched: asOf)
        #expect(LibraryRefreshPolicy.canReuseSeasons(saved: entry(saved, checked: checked), refreshed: refreshed, justFinished: nil, asOf: asOf))
    }

    @Test("Seasons verified 13 days ago are reused; 15 days ago they aren't", arguments: [
        (13.0, true), (15, false)
    ] as [(Double, Bool)])
    func seasonAgeLimit(days: Double, reusable: Bool) {
        let verifiedAt = checked.addingTimeInterval(-days * Self.day)
        let saved = entry(openShow(fetched: checked), checked: checked, seasonsVerifiedAt: verifiedAt)
        let refreshed = copy(saved.show, fetched: checked)
        #expect(LibraryRefreshPolicy.canReuseSeasons(saved: saved, refreshed: refreshed, justFinished: nil, asOf: checked) == reusable)
    }

    @Test("Never-verified or future-dated season checks aren't reused")
    func missingOrFutureVerification() {
        let show = openShow(fetched: checked)
        let never = entry(show, checked: checked, seasonsVerified: false)
        #expect(!LibraryRefreshPolicy.canReuseSeasons(saved: never, refreshed: show, justFinished: nil, asOf: checked))

        let future = entry(show, checked: checked, seasonsVerifiedAt: checked.addingTimeInterval(Self.hour))
        #expect(!LibraryRefreshPolicy.canReuseSeasons(saved: future, refreshed: show, justFinished: nil, asOf: checked))
    }

    @Test("A season that may have just finished is looked at again until it is known to be complete, and since when")
    func justFinishedSeason() {
        let show = airingShow(fetched: checked, lastAired: checked.addingTimeInterval(-Self.day))
        let asOf = checked.addingTimeInterval(Self.day)
        func canReuse(_ season: Int?, completed: Set<Int>, on day: Date?) -> Bool {
            var saved = entry(show, checked: checked)
            saved.completedSeasons = completed
            saved.latestCompletedOn = day
            return LibraryRefreshPolicy.canReuseSeasons(
                saved: saved, refreshed: copy(show, fetched: asOf), justFinished: season, asOf: asOf
            )
        }
        #expect(!canReuse(2, completed: [1], on: longAgo))
        #expect(!canReuse(2, completed: [1, 2], on: nil))
        #expect(canReuse(2, completed: [1, 2], on: checked))
        #expect(canReuse(nil, completed: [1], on: nil))
    }

    @Test("What was checked with evidence that had expired already isn't reused", arguments: [(-1.0, false), (1, true)])
    func expiredEvidence(hoursLeft: Double, isReusable: Bool) {
        // Its evidence ends when the next episode airs.
        let next = checked.addingTimeInterval(hoursLeft * Self.hour)
        let show = airingShow(fetched: checked.addingTimeInterval(-2 * Self.hour), lastAired: longAgo, next: next)
        let asOf = checked.addingTimeInterval(6 * Self.hour)
        #expect(LibraryRefreshPolicy.canReuseSeasons(
            saved: entry(show, checked: checked), refreshed: copy(show, fetched: asOf), justFinished: nil, asOf: asOf
        ) == isReusable)
    }

    enum DetailChange: String, CaseIterable, Sendable {
        case status, addedSeason, seasonEpisodeCount, nextAirDate, nextEpisodeEvidence, declaredSeasonCount, declaredEpisodeCount
    }

    @Test("AC 10: a change to status, seasons, the next episode or declared counts refetches seasons",
          arguments: DetailChange.allCases)
    func changedDetailRefetchesSeasons(change: DetailChange) {
        let saved = openShow(fetched: checked)
        let asOf = checked.addingTimeInterval(Self.day)
        let seasons = saved.seasons ?? []
        let refreshed: Show
        switch change {
        case .status:
            refreshed = copy(saved, status: .ended, fetched: asOf)
        case .addedSeason:
            refreshed = copy(saved, seasons: seasons + [ShowSeason(seasonNumber: 3, name: "Season 3", airDate: nil, episodeCount: 8)],
                             fetched: asOf)
        case .seasonEpisodeCount:
            refreshed = copy(saved, seasons: [seasons[0], ShowSeason(seasonNumber: 2, name: "Season 2", airDate: longAgo, episodeCount: 9)],
                             fetched: asOf)
        case .nextAirDate:
            refreshed = copy(saved, next: .some(checked.addingTimeInterval(60 * Self.day)), fetched: asOf)
        case .nextEpisodeEvidence:
            refreshed = copy(saved, evidence: .announced(seasonNumber: 3, episodeNumber: 1), fetched: asOf)
        case .declaredSeasonCount:
            refreshed = copy(saved, declaredSeasons: .some(3), fetched: asOf)
        case .declaredEpisodeCount:
            refreshed = copy(saved, declaredEpisodes: .some(17), fetched: asOf)
        }
        #expect(!LibraryRefreshPolicy.canReuseSeasons(saved: entry(saved, checked: checked), refreshed: refreshed, justFinished: nil, asOf: asOf))
    }

    // MARK: - Helpers

    private func entry(_ show: Show, checked: Date, seasonsVerified: Bool = true, seasonsVerifiedAt: Date? = nil) -> LibraryReadinessEntry {
        LibraryReadinessEntry(
            show: show,
            completedSeasons: seasonsVerified ? [1, 2] : nil,
            seasonsVerifiedAt: seasonsVerified ? (seasonsVerifiedAt ?? checked) : nil,
            lastCheckedAt: checked,
            savedState: .ready,
            savedRelease: "2 full seasons"
        )
    }

    /// Ended long ago, nothing scheduled.
    private func closedShow(fetched: Date) -> Show {
        makeShow(status: .ended, lastAired: longAgo, next: nil, fetched: fetched)
    }

    /// Returning, last aired long ago, nothing scheduled.
    private func openShow(fetched: Date) -> Show {
        makeShow(status: .returningSeries, lastAired: longAgo, next: nil, fetched: fetched)
    }

    private func airingShow(fetched: Date, lastAired: Date, next: Date? = nil) -> Show {
        makeShow(status: .returningSeries, lastAired: lastAired, next: next, fetched: fetched)
    }

    private func makeShow(status: ShowStatus, lastAired: Date, next: Date?, fetched: Date) -> Show {
        Show(
            id: 9101,
            name: "Policy example",
            posterPath: "/policyPoster.jpg",
            overview: "",
            genres: [],
            status: status,
            lastAirDate: lastAired,
            nextEpisodeAirDate: next,
            airedEpisodeCount: 16,
            seasons: [
                ShowSeason(seasonNumber: 1, name: "Season 1", airDate: longAgo, episodeCount: 8),
                ShowSeason(seasonNumber: 2, name: "Season 2", airDate: longAgo, episodeCount: 8)
            ],
            declaredSeasonCount: 2,
            declaredEpisodeCount: 16,
            nextEpisodeEvidence: next == nil ? .noneScheduled : .announced(seasonNumber: 3, episodeNumber: 1),
            evidenceFetchedAt: fetched
        )
    }

    /// `show` with some fields replaced. A double optional replaces an optional field, including with nil.
    private func copy(
        _ show: Show,
        name: String? = nil,
        posterPath: String? = nil,
        status: ShowStatus? = nil,
        seasons: [ShowSeason]? = nil,
        next: Date?? = nil,
        evidence: NextEpisodeEvidence?? = nil,
        declaredSeasons: Int?? = nil,
        declaredEpisodes: Int?? = nil,
        fetched: Date
    ) -> Show {
        Show(
            id: show.id,
            name: name ?? show.name,
            posterPath: posterPath ?? show.posterPath,
            overview: show.overview,
            genres: show.genres,
            status: status ?? show.status,
            lastAirDate: show.lastAirDate,
            nextEpisodeAirDate: next ?? show.nextEpisodeAirDate,
            airedEpisodeCount: show.airedEpisodeCount,
            voteAverage: show.voteAverage,
            voteCount: show.voteCount,
            seasons: seasons ?? show.seasons,
            backdropPath: show.backdropPath,
            declaredSeasonCount: declaredSeasons ?? show.declaredSeasonCount,
            declaredEpisodeCount: declaredEpisodes ?? show.declaredEpisodeCount,
            nextEpisodeEvidence: evidence ?? show.nextEpisodeEvidence,
            evidenceFetchedAt: fetched,
            sampleSnapshotDate: show.sampleSnapshotDate
        )
    }
}

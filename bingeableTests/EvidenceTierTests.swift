import Foundation
import Testing
@testable import bingeable

/// `EvidenceTier` mirrors the catalog job's `refreshTier` (`functions/catalog-schedule.js`, PR #15):
/// air dates compare by UTC day against the day the evidence was observed. One deliberate
/// difference (spec R3): closed also needs next-episode evidence `.noneScheduled`.
@MainActor
struct EvidenceTierTests {
    private static let day: TimeInterval = 86_400
    /// Observed mid-afternoon UTC, so a local-time or 24-hour-window reading would give a different answer.
    private static let observed = "2026-03-10T15:00:00Z"

    struct TierCase: Sendable, CustomTestStringConvertible {
        let label: String
        /// TMDB status text, mapped with `ShowStatus(tmdbValue:)`.
        let status: String
        let lastAirDate: String?
        let nextAirDate: String?
        let expected: EvidenceTier
        var testDescription: String { label }
    }

    @Test("Refresh intervals are 1, 7 and 30 days; leases are 2, 9 and 32 days", arguments: [
        (EvidenceTier.airing, 1.0, 2.0), (.open, 7, 9), (.closed, 30, 32)
    ] as [(EvidenceTier, Double, Double)])
    func intervalsAndLeases(tier: EvidenceTier, intervalDays: Double, leaseDays: Double) {
        #expect(tier.refreshInterval == intervalDays * Self.day)
        #expect(tier.lease == leaseDays * Self.day)
        #expect(tier.lease > tier.refreshInterval)
    }

    @Test("Tiers have the catalog job's names and are all listed")
    func tierNames() {
        #expect(Set(EvidenceTier.allCases) == [.airing, .open, .closed])
        #expect(EvidenceTier(rawValue: "airing") == .airing)
        #expect(EvidenceTier(rawValue: "open") == .open)
        #expect(EvidenceTier(rawValue: "closed") == .closed)
    }

    @Test("Shows are classified by status and air dates, compared by UTC day", arguments: [
        // Next episode within 7 UTC days of the observed day.
        TierCase(label: "next episode tomorrow", status: "Returning Series", lastAirDate: "2025-01-01T00:00:00Z",
                 nextAirDate: "2026-03-11T00:00:00Z", expected: .airing),
        TierCase(label: "next episode on observed day + 7, last second", status: "Returning Series", lastAirDate: "2025-01-01T00:00:00Z",
                 nextAirDate: "2026-03-17T23:59:59Z", expected: .airing),
        TierCase(label: "next episode on observed day + 8, first second", status: "Returning Series", lastAirDate: "2025-01-01T00:00:00Z",
                 nextAirDate: "2026-03-18T00:00:00Z", expected: .open),
        // Last episode within the past 7 UTC days.
        TierCase(label: "last episode on observed day - 7, first second", status: "Returning Series", lastAirDate: "2026-03-03T00:00:00Z",
                 nextAirDate: nil, expected: .airing),
        TierCase(label: "last episode on observed day - 8, last second", status: "Returning Series", lastAirDate: "2026-03-02T23:59:59Z",
                 nextAirDate: nil, expected: .open),
        // Airing wins over closed.
        TierCase(label: "ended, finale aired 5 days ago", status: "Ended", lastAirDate: "2026-03-05T00:00:00Z",
                 nextAirDate: nil, expected: .airing),
        TierCase(label: "canceled, last episode on observed day - 7", status: "Canceled", lastAirDate: "2026-03-03T00:00:00Z",
                 nextAirDate: nil, expected: .airing),
        // Closed: ended or canceled, nothing scheduled (no next date and evidence .noneScheduled).
        TierCase(label: "ended, finale on observed day - 8", status: "Ended", lastAirDate: "2026-03-02T23:59:59Z",
                 nextAirDate: nil, expected: .closed),
        TierCase(label: "ended long ago", status: "Ended", lastAirDate: "2019-05-19T00:00:00Z",
                 nextAirDate: nil, expected: .closed),
        TierCase(label: "canceled long ago", status: "Canceled", lastAirDate: "2021-11-01T00:00:00Z",
                 nextAirDate: nil, expected: .closed),
        TierCase(label: "ended with no air dates at all", status: "Ended", lastAirDate: nil,
                 nextAirDate: nil, expected: .closed),
        // The server's lifecycleOf also accepts these spellings.
        TierCase(label: "British spelling 'Cancelled'", status: "Cancelled", lastAirDate: "2021-11-01T00:00:00Z",
                 nextAirDate: nil, expected: .closed),
        TierCase(label: "lower-case 'ended' with spaces", status: " ended ", lastAirDate: "2021-11-01T00:00:00Z",
                 nextAirDate: nil, expected: .closed),
        // Finished but something is scheduled beyond the airing span: open.
        TierCase(label: "ended with an episode scheduled in 2 months", status: "Ended", lastAirDate: "2024-01-01T00:00:00Z",
                 nextAirDate: "2026-05-10T00:00:00Z", expected: .open),
        TierCase(label: "canceled with an episode scheduled in 2 months", status: "Canceled", lastAirDate: "2024-01-01T00:00:00Z",
                 nextAirDate: "2026-05-10T00:00:00Z", expected: .open),
        // Everything else: open.
        TierCase(label: "returning, nothing scheduled", status: "Returning Series", lastAirDate: "2025-01-01T00:00:00Z",
                 nextAirDate: nil, expected: .open),
        TierCase(label: "returning, no air dates", status: "Returning Series", lastAirDate: nil,
                 nextAirDate: nil, expected: .open),
        TierCase(label: "in production", status: "In Production", lastAirDate: "2025-01-01T00:00:00Z",
                 nextAirDate: nil, expected: .open),
        TierCase(label: "planned", status: "Planned", lastAirDate: nil, nextAirDate: nil, expected: .open),
        TierCase(label: "pilot", status: "Pilot", lastAirDate: "2025-01-01T00:00:00Z", nextAirDate: nil, expected: .open),
        TierCase(label: "unrecognized status", status: "Rumored", lastAirDate: "2025-01-01T00:00:00Z",
                 nextAirDate: nil, expected: .open),
    ])
    func classification(_ tierCase: TierCase) throws {
        let show = try show(status: ShowStatus(tmdbValue: tierCase.status), last: tierCase.lastAirDate, next: tierCase.nextAirDate)
        #expect(EvidenceTier.of(show, observedAt: try utc(Self.observed)) == tierCase.expected)
    }

    @Test("Closed needs next-episode evidence .noneScheduled: a finished show with an undated announced episode, or no evidence, is open",
          arguments: [
              ("Ended", NextEpisodeEvidence?.some(.announced(seasonNumber: 3, episodeNumber: 1)), EvidenceTier.open),
              ("Canceled", .some(.announced(seasonNumber: 3, episodeNumber: 1)), .open),
              ("Ended", .some(.announced(seasonNumber: nil, episodeNumber: nil)), .open),
              ("Ended", nil, .open),
              ("Canceled", nil, .open),
              ("Ended", .some(.noneScheduled), .closed),
              ("Cancelled", .some(.noneScheduled), .closed),
          ] as [(String, NextEpisodeEvidence?, EvidenceTier)])
    func closedNeedsNoneScheduled(status: String, evidence: NextEpisodeEvidence?, expected: EvidenceTier) throws {
        // Last aired long ago and no next air date: only the evidence field decides closed vs open.
        let show = try show(status: ShowStatus(tmdbValue: status), last: "2021-11-01T00:00:00Z", next: nil, evidence: .some(evidence))
        #expect(EvidenceTier.of(show, observedAt: try utc(Self.observed)) == expected)
    }

    @Test("An undated announced episode doesn't stop a finished show near its finale from being airing")
    func announcedFinishedShowNearFinaleIsAiring() throws {
        let show = try show(status: .ended, last: "2026-03-08T00:00:00Z", next: nil,
                            evidence: .some(.announced(seasonNumber: 3, episodeNumber: 1)))
        #expect(EvidenceTier.of(show, observedAt: try utc(Self.observed)) == .airing)
    }

    @Test("A show without a status is open, or airing when an episode is near")
    func missingStatus() throws {
        let observed = try utc(Self.observed)
        #expect(EvidenceTier.of(try show(status: nil, last: "2025-01-01T00:00:00Z", next: nil), observedAt: observed) == .open)
        #expect(EvidenceTier.of(try show(status: nil, last: "2025-01-01T00:00:00Z", next: "2026-03-12T00:00:00Z"), observedAt: observed) == .airing)
    }

    @Test("Air dates compare by UTC day, not by a 7 × 24 hour window", arguments: [
        // Observed at the first second of its UTC day: the next episode is 7 d 23 h 59 m 59 s later.
        ("2026-03-10T00:00:00Z", nil, "2026-03-17T23:59:59Z", EvidenceTier.airing),
        // Observed at the last second of its UTC day: the last episode was 7 d 23 h 59 m 59 s earlier.
        ("2026-03-10T23:59:59Z", "2026-03-03T00:00:00Z", nil, .airing),
        // One second past the span in each direction.
        ("2026-03-10T00:00:00Z", nil, "2026-03-18T00:00:00Z", .open),
        ("2026-03-10T23:59:59Z", "2026-03-02T23:59:59Z", nil, .open),
    ] as [(String, String?, String?, EvidenceTier)])
    func utcDayBoundaries(observed: String, last: String?, next: String?, expected: EvidenceTier) throws {
        let show = try show(status: .returningSeries, last: last, next: next)
        #expect(EvidenceTier.of(show, observedAt: try utc(observed)) == expected)
    }

    @Test("The tier depends on when the evidence was observed: a closed show near its finale is airing")
    func observationTimeMatters() throws {
        let finale = try show(status: .ended, last: "2026-03-05T00:00:00Z", next: nil)
        #expect(EvidenceTier.of(finale, observedAt: try utc("2026-03-06T12:00:00Z")) == .airing)
        #expect(EvidenceTier.of(finale, observedAt: try utc("2026-03-12T23:59:59Z")) == .airing)
        #expect(EvidenceTier.of(finale, observedAt: try utc("2026-03-13T00:00:00Z")) == .closed)
    }

    /// The server rule has no lower bound on the next date and no upper bound on the last date:
    /// a stale next date already in the past, or a last date after the observation, both read as airing.
    @Test("Server parity: a past next date or a future last date both count as airing", arguments: [
        (nil, "2026-02-01T00:00:00Z"),
        ("2026-03-12T00:00:00Z", nil),
    ] as [(String?, String?)])
    func serverParityOpenEndedDates(last: String?, next: String?) throws {
        let show = try show(status: .returningSeries, last: last, next: next)
        #expect(EvidenceTier.of(show, observedAt: try utc(Self.observed)) == .airing)
    }

    // MARK: - Helpers

    private func utc(_ text: String) throws -> Date {
        try Date(text, strategy: .iso8601)
    }

    /// `evidence` defaults to `.noneScheduled` without a next date and an announced episode with one;
    /// pass `.some(nil)` for a show whose source didn't say.
    private func show(status: ShowStatus?, last: String?, next: String?, evidence: NextEpisodeEvidence?? = nil) throws -> Show {
        let nextDate = try next.map(utc)
        let nextEvidence: NextEpisodeEvidence? = evidence ?? (nextDate == nil ? .noneScheduled : .announced(seasonNumber: 2, episodeNumber: 1))
        return Show(
            id: 7001,
            name: "Tier example",
            posterPath: nil,
            overview: "",
            genres: [],
            status: status,
            lastAirDate: try last.map(utc),
            nextEpisodeAirDate: nextDate,
            airedEpisodeCount: nil,
            seasons: [ShowSeason(seasonNumber: 1, name: "Season 1", airDate: nil, episodeCount: 8)],
            declaredSeasonCount: 1,
            nextEpisodeEvidence: nextEvidence,
            evidenceFetchedAt: try utc(Self.observed)
        )
    }
}

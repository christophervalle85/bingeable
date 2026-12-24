import Foundation
import Testing
@testable import bingeable

/// What puts a saved show under "New updates", and for how long.
@MainActor
struct LibraryNewsTests {
    private static let day: TimeInterval = 86_400
    /// Midnight UTC, as every air date is stored.
    private let airDate = Date(timeIntervalSince1970: 1_797_120_000)
    private let central = TimeZone(secondsFromGMT: -6 * 3_600)!

    // MARK: - A season is out

    @Test("A complete season is news from the day it became complete, for seven days", arguments: [
        (-1, nil), (0, "Season 2 is out"), (6, "Season 2 is out"), (7, nil)
    ] as [(Int, String?)])
    func seasonIsOut(daysLater: Int, caption: String?) {
        let news = LibraryNews.latest(
            for: show(seasons: [1: -900, 2: -60]), latestComplete: 2, completedOn: airDate, openedAt: nil,
            asOf: noon(daysLater), timeZone: central
        )
        #expect(news?.caption == caption)
        #expect(news.map { $0.kind == .isOut } ?? true)
    }

    @Test("Days are the person's: the evening before in Chicago is still the day before")
    func daysAreLocal() {
        func caption(_ time: Date) -> String? {
            LibraryNews.latest(
                for: show(seasons: [2: 0]), latestComplete: nil, completedOn: nil, openedAt: nil, asOf: time, timeZone: central
            )?.caption
        }
        #expect(caption(airDate.addingTimeInterval(6 * 3_600 - 1)) == "Season 2 starts tomorrow")
        #expect(caption(airDate.addingTimeInterval(6 * 3_600)) == "Season 2 starts today")
        #expect(AirDay.days(from: airDate, to: airDate, in: central) == 1)
        #expect(AirDay.start(of: airDate, in: central) == airDate.addingTimeInterval(6 * 3_600))
        let tokyo = TimeZone(secondsFromGMT: 9 * 3_600)!
        #expect(AirDay.start(of: airDate, in: tokyo) == airDate.addingTimeInterval(-9 * 3_600))
        #expect(AirDay.release(of: airDate, in: tokyo) == airDate)
    }

    @Test("Tomorrow is a day away also where the clocks go forward at midnight", arguments: [
        ("America/Havana", "2026-03-08"), ("Africa/Cairo", "2026-04-24"), ("Asia/Beirut", "2026-03-29"),
        ("America/Santiago", "2026-09-06")
    ])
    func daysWithoutMidnight(zone: String, change: String) throws {
        let zone = try #require(TimeZone(identifier: zone))
        let changeDay = try Date("\(change)T00:00:00Z", strategy: .iso8601)
        // The change is real: that day has no midnight.
        var local = Calendar(identifier: .gregorian)
        local.timeZone = zone
        #expect(local.component(.hour, from: AirDay.start(of: changeDay, in: zone)) == 1)
        for today in -8...8 {
            let start = AirDay.start(of: changeDay.addingTimeInterval(Double(today) * Self.day), in: zone)
            for day in -8...8 {
                let airDate = changeDay.addingTimeInterval(Double(day) * Self.day)
                #expect(AirDay.days(from: start, to: airDate, in: zone) == day - today)
                #expect(AirDay.days(from: start.addingTimeInterval(22 * 3_600), to: airDate, in: zone) == day - today)
            }
        }
    }

    // MARK: - A season starts

    @Test("A season is news from the day before it starts, for seven days", arguments: [
        (-2, nil), (-1, "Season 3 starts tomorrow"), (0, "Season 3 starts today"), (1, "Season 3 has started"),
        (5, "Season 3 has started"), (6, nil)
    ] as [(Int, String?)])
    func seasonStarts(daysLater: Int, caption: String?) {
        let news = LibraryNews.latest(
            for: show(seasons: [1: -900, 2: -400, 3: 0]), latestComplete: 2, completedOn: airDate.addingTimeInterval(-350 * Self.day),
            openedAt: nil, asOf: noon(daysLater), timeZone: central
        )
        #expect(news?.caption == caption)
        #expect(news.map { $0.kind == .starts } ?? true)
    }

    @Test("A first episode listed as next says when its season starts; later episodes and specials don't", arguments: [
        (3, 1, "Season 3 starts tomorrow"), (1, 1, "Season 1 starts tomorrow"), (3, 5, nil), (0, 1, nil)
    ] as [(Int, Int, String?)])
    func nextEpisode(season: Int, episode: Int, caption: String?) {
        let show = show(
            seasons: [0: 0], next: airDate, evidence: .announced(seasonNumber: season, episodeNumber: episode)
        )
        let news = LibraryNews.latest(
            for: show, latestComplete: nil, completedOn: nil, openedAt: nil, asOf: noon(-1), timeZone: central
        )
        #expect(news?.caption == caption)
    }

    @Test("A season that came out in one day is out, not started")
    func outInOneDay() {
        for daysLater in 0...4 {
            let news = LibraryNews.latest(
                for: show(seasons: [1: -900, 2: 0]), latestComplete: 2, completedOn: airDate, openedAt: nil,
                asOf: noon(daysLater), timeZone: central
            )
            #expect(news?.caption == "Season 2 is out")
        }
    }

    @Test("Of two seasons, the newer news is told")
    func newerNews() {
        func caption(_ daysLater: Int) -> String? {
            LibraryNews.latest(
                for: show(seasons: [2: -40, 3: 3]), latestComplete: 2, completedOn: airDate, openedAt: nil,
                asOf: noon(daysLater), timeZone: central
            )?.caption
        }
        #expect(caption(1) == "Season 2 is out")
        #expect(caption(2) == "Season 3 starts tomorrow")
    }

    @Test("Of seasons that start on the same day, the first is told")
    func sameDay() {
        for _ in 0..<20 {
            let news = LibraryNews.latest(
                for: show(seasons: [2: 0, 3: 0, 4: 0, 5: 0]), latestComplete: 1, completedOn: nil, openedAt: nil,
                asOf: noon(0), timeZone: central
            )
            #expect(news?.caption == "Season 2 starts today")
        }
    }

    // MARK: - Opened

    @Test("Opening the show's page ends the news there was, not the news that comes later")
    func opened() {
        let show = show(seasons: [1: -900, 2: 0])
        func caption(openedAt: Date, complete: Int, on time: Date) -> String? {
            LibraryNews.latest(
                for: show, latestComplete: complete, completedOn: complete == 2 ? airDate : nil, openedAt: openedAt,
                asOf: time, timeZone: central
            )?.caption
        }
        #expect(caption(openedAt: noon(-1), complete: 1, on: noon(-1)) == nil)
        #expect(caption(openedAt: noon(-1), complete: 1, on: noon(0)) == nil)
        #expect(caption(openedAt: noon(-1), complete: 2, on: noon(0)) == "Season 2 is out")
        #expect(caption(openedAt: noon(0), complete: 2, on: noon(0)) == nil)
        #expect(caption(openedAt: noon(0), complete: 2, on: noon(3)) == nil)
        #expect(caption(openedAt: noon(-2), complete: 1, on: noon(-1)) == "Season 2 starts tomorrow")
    }

    @Test("The page only ends news that was known when it was opened", arguments: [
        // Known at noon, opened an hour before and an hour after.
        (0, -1.0, "Season 2 is out"), (0, 1, nil),
        // The page already said "Complete" the evening before.
        (-1, 1, nil), (-1, -1, "Season 2 is out")
    ] as [(Int, Double, String?)])
    func openedBeforeItWasKnown(knownOn day: Int, hoursLater: Double, caption: String?) {
        let known = noon(day)
        let news = LibraryNews.latest(
            for: show(seasons: [1: -900, 2: -60]), latestComplete: 2, completedOn: airDate,
            openedAt: known.addingTimeInterval(hoursLater * 3_600), knownAt: ["out-2": known], asOf: noon(1), timeZone: central
        )
        #expect(news?.caption == caption)
    }

    @Test("A start date that is announced late is news, also if the page was opened that day", arguments: [
        (-1.0, "Season 2 starts tomorrow"), (1, nil)
    ] as [(Double, String?)])
    func lateStartDate(openedHoursLater: Double, caption: String?) {
        let known = noon(-1)
        let news = LibraryNews.latest(
            for: show(seasons: [1: -900, 2: 0]), latestComplete: 1, completedOn: nil,
            openedAt: known.addingTimeInterval(openedHoursLater * 3_600), knownAt: ["starts-2": known],
            asOf: known.addingTimeInterval(2 * 3_600), timeZone: central
        )
        #expect(news?.caption == caption)
    }

    @Test("A page opened long after the date was known, and before it is news, doesn't end it")
    func openedBeforeItIsNews() {
        let news = LibraryNews.latest(
            for: show(seasons: [1: -900, 2: 0]), latestComplete: 1, completedOn: nil,
            openedAt: noon(-5), knownAt: ["starts-2": noon(-60)], asOf: noon(-1), timeZone: central
        )
        #expect(news?.caption == "Season 2 starts tomorrow")
    }

    @Test("What there is to know about a show leaves out what is long past")
    func topics() {
        func topics(_ show: Show, completedOn: Date?) -> Set<String> {
            LibraryNews.topics(for: show, latestComplete: 2, completedOn: completedOn, asOf: noon(0), timeZone: central)
        }
        let show = show(seasons: [1: -900, 2: -60, 3: 90])
        #expect(topics(show, completedOn: airDate) == ["out-2", "starts-3"])
        #expect(topics(show, completedOn: airDate.addingTimeInterval(-7 * Self.day)) == ["out-2", "starts-3"])
        #expect(topics(show, completedOn: airDate.addingTimeInterval(-8 * Self.day)) == ["starts-3"])
        #expect(topics(self.show(seasons: [2: 0], isSample: true), completedOn: airDate) == [])
    }

    @Test("A saved sample has no news")
    func sample() {
        let show = show(seasons: [2: 0], isSample: true)
        #expect(LibraryNews.latest(for: show, latestComplete: 2, completedOn: airDate, openedAt: nil, asOf: noon(0)) == nil)
    }

    // MARK: - Checking a finished show

    @Test("A finished show's seasons are looked up only while the last one may have just come out", arguments: [
        (0, true), (7, true), (8, false), (200, false)
    ])
    func recentlyEnded(daysSinceLastEpisode: Int, isChecked: Bool) {
        let now = noon(0)
        let last = airDate.addingTimeInterval(-Double(daysSinceLastEpisode) * Self.day)
        let show = show(seasons: [1: -900, 2: -230], lastAired: last)
        #expect(WatchGuideRelease.seasonThatMayHaveJustFinished(show, asOf: now, timeZone: central) == (isChecked ? 2 : nil))
    }

    @Test("Nor while its season has later episodes, or hasn't started")
    func stillAiring() {
        let airing = show(
            seasons: [1: -900, 2: -14], lastAired: airDate, next: airDate.addingTimeInterval(7 * Self.day),
            evidence: .announced(seasonNumber: 2, episodeNumber: 4)
        )
        #expect(WatchGuideRelease.seasonThatMayHaveJustFinished(airing, asOf: noon(0), timeZone: central) == nil)
        #expect(WatchGuideRelease.seasonThatMayHaveJustFinished(show(seasons: [1: 5]), asOf: noon(0), timeZone: central) == nil)
        // The next season is known already.
        let between = show(
            seasons: [1: -30, 2: 100], lastAired: airDate, next: airDate.addingTimeInterval(100 * Self.day),
            evidence: .announced(seasonNumber: 2, episodeNumber: 1)
        )
        #expect(WatchGuideRelease.seasonThatMayHaveJustFinished(between, asOf: noon(1), timeZone: central) == 1)
    }

    // MARK: - Helpers

    /// Noon in Chicago, this many days after the day of `airDate`.
    private func noon(_ days: Int) -> Date { airDate.addingTimeInterval(18 * 3_600 + Double(days) * Self.day) }

    /// `seasons` maps numbers to first days, counted from `airDate`.
    private func show(
        seasons: [Int: Double], lastAired: Date? = nil, next: Date? = nil, evidence: NextEpisodeEvidence = .noneScheduled,
        isSample: Bool = false
    ) -> Show {
        Show(
            id: 1, name: "Harbor Nine", posterPath: nil, overview: "", genres: [], status: .returningSeries,
            lastAirDate: lastAired, nextEpisodeAirDate: next, airedEpisodeCount: nil,
            seasons: seasons.sorted { $0.key < $1.key }.map { number, days in
                ShowSeason(seasonNumber: number, name: "Season \(number)", airDate: airDate.addingTimeInterval(days * Self.day), episodeCount: 8)
            },
            nextEpisodeEvidence: evidence, evidenceFetchedAt: airDate, sampleSnapshotDate: isSample ? airDate : nil
        )
    }
}

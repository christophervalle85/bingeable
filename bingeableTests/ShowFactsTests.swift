import Foundation
import Testing
@testable import bingeable

/// Key facts, the rating line and the section order on Show Detail (spec §4, §5.4).
@MainActor
struct ShowFactsTests {
    private let now = date("2026-12-16")
    private let english = Locale(identifier: "en_US")

    @Test("Years aired read as a range for finished shows and open-ended for running ones")
    func yearsAired() {
        let finished = show(status: .ended, seasons: ["2008-01-20", "2009-03-08", "2013-08-11"], lastAirDate: "2013-09-29")
        #expect(ShowFacts.yearsAired(for: finished, now: now) == "2008–2013")

        let running = show(status: .returningSeries, seasons: ["2022-08-21", "2024-06-16"], lastAirDate: "2024-08-04")
        #expect(ShowFacts.yearsAired(for: running, now: now) == "2022–Present")

        let oneYear = show(status: .canceled, seasons: ["2019-03-01"], lastAirDate: "2019-05-01")
        #expect(ShowFacts.yearsAired(for: oneYear, now: now) == "2019")

        let noLastDate = show(status: .ended, seasons: ["2010-01-01", "2012-01-01"], lastAirDate: nil)
        #expect(ShowFacts.yearsAired(for: noLastDate, now: now) == "2010–2012")

        let upcoming = show(status: .planned, seasons: ["2027-04-01"], lastAirDate: nil)
        #expect(ShowFacts.yearsAired(for: upcoming, now: now) == "Upcoming")

        #expect(ShowFacts.yearsAired(for: show(status: .ended, seasons: [], lastAirDate: nil), now: now) == nil)

        // A finished show with a start date but no end date names only its start.
        let startedOnly = Show(
            id: 2, name: "E", posterPath: nil, overview: "", genres: [], status: .ended,
            lastAirDate: nil, nextEpisodeAirDate: nil, airedEpisodeCount: nil, seasons: [],
            firstAirDate: date("2010-04-01")
        )
        #expect(ShowFacts.yearsAired(for: startedOnly, now: now) == "From 2010")

        // Specials (season 0) don't move the start year.
        let specials = Show(
            id: 1, name: "S", posterPath: nil, overview: "", genres: [], status: .returningSeries,
            lastAirDate: nil, nextEpisodeAirDate: nil, airedEpisodeCount: nil,
            seasons: [ShowSeason(seasonNumber: 0, name: "Specials", airDate: date("2001-01-01"), episodeCount: 1),
                      ShowSeason(seasonNumber: 1, name: "Season 1", airDate: date("2005-03-24"), episodeCount: 6)]
        )
        #expect(ShowFacts.yearsAired(for: specials, now: now) == "2005–Present")
    }

    @Test("The rating reads score, source and a compact count")
    func ratingFormat() throws {
        let breakingBad = try #require(RatingSummary(voteAverage: 8.96, voteCount: 19_338))
        #expect(breakingBad.text(locale: english) == "9.0 · TMDB user score · 19.3K ratings")
        #expect(breakingBad.accessibilityText(locale: english) == "TMDB user score 9.0 out of 10, from 19,338 ratings")

        let small = try #require(RatingSummary(voteAverage: 7.26, voteCount: 25))
        #expect(small.text(locale: english) == "7.3 · TMDB user score · 25 ratings")

        let huge = try #require(RatingSummary(voteAverage: 8.4, voteCount: 1_260_000))
        #expect(huge.compactCount(locale: english) == "1.3M")
    }

    @Test("The rating is hidden below 25 votes or without a usable score",
          arguments: [(8.0, 24), (8.0, 0), (Double.nan, 100), (11.0, 100), (-1.0, 100)])
    func ratingHidden(average: Double, count: Int) {
        #expect(RatingSummary(voteAverage: average, voteCount: count) == nil)
    }

    @Test("A missing score or count hides the rating")
    func ratingMissing() {
        #expect(RatingSummary(voteAverage: nil, voteCount: 500) == nil)
        #expect(RatingSummary(voteAverage: 8, voteCount: nil) == nil)
    }

    @Test("Facts start as checking and end as unknown when nothing arrives")
    func factSlots() {
        let empty = show(status: .ended, seasons: [], lastAirDate: nil)
        let checking = ShowFacts(show: empty, releasedSeasons: [], commitmentSeasons: [], isChecking: true, now: now)
        #expect(checking.yearsAired == .checking)
        #expect(checking.seasonCount == .checking)
        #expect(checking.commitment == .checking)

        let unknown = ShowFacts(show: empty, releasedSeasons: [], commitmentSeasons: [], isChecking: false, now: now)
        #expect(unknown.yearsAired == .unknown)
        #expect(unknown.seasonCount == .unknown)
        #expect(unknown.commitment == .unknown)
        #expect(unknown.rating == nil)
    }

    @Test("Sections follow the spec order: facts, synopsis, where to watch, seasons, footer")
    func sectionOrder() {
        #expect(ShowDetailPresentation.sectionOrder(hasFooter: true) == [.facts, .synopsis, .whereToWatch, .seasons, .footer])
        #expect(ShowDetailPresentation.sectionOrder(hasFooter: false) == [.facts, .synopsis, .whereToWatch, .seasons])
    }

    // MARK: - Fixtures

    private func show(status: ShowStatus, seasons: [String], lastAirDate: String?) -> Show {
        Show(
            id: 9401, name: "Facts show", posterPath: nil, overview: "", genres: [], status: status,
            lastAirDate: lastAirDate.map(date), nextEpisodeAirDate: nil, airedEpisodeCount: nil,
            seasons: seasons.enumerated().map { index, value in
                ShowSeason(seasonNumber: index + 1, name: "Season \(index + 1)", airDate: date(value), episodeCount: 8)
            }
        )
    }
}

private func date(_ value: String) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    let parts = value.split(separator: "-").compactMap { Int($0) }
    return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))!
}

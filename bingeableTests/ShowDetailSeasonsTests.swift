import Foundation
import Testing
@testable import bingeable

/// Season chips, episode rows and the season retry on Show Detail (spec §5.2).
@MainActor
struct ShowDetailSeasonsTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var day: TimeInterval { 86_400 }

    @Test("Chips show complete, airing, upcoming, failed and unclaimed seasons; undated seasons aren't upcoming")
    func chipStates() {
        let show = show(seasons: [
            season(1, airDate: now.addingTimeInterval(-400 * day)),
            season(2, airDate: now.addingTimeInterval(-300 * day)),
            season(3, airDate: now.addingTimeInterval(-20 * day)),
            season(4, airDate: now.addingTimeInterval(-10 * day)),
            season(5, airDate: now.addingTimeInterval(90 * day)),
            season(6, airDate: nil),
            season(7, airDate: nil)
        ])
        let airing = [
            episode(1, aired: now.addingTimeInterval(-20 * day)),
            episode(2, aired: now.addingTimeInterval(7 * day))
        ]
        let chips = ShowDetailPresentation.seasonChips(
            show: show,
            episodesBySeason: [3: airing, 6: airing],
            verifiedSeasons: [1],
            failedSeasons: [4],
            now: now
        )

        // Undated seasons count as released, like `releasedSeasons`: their episodes decide the state.
        #expect(chips.map(\.state) == [.complete, .released, .airing, .failed, .upcoming, .airing, .released])
        #expect(chips.map(\.title) == ["Season 1", "Season 2", "Season 3", "Season 4", "Season 5", "Season 6", "Season 7"])
        #expect(chips.first?.stateDescription == "Complete")
        #expect(chips[1].stateDescription == nil)
    }

    @Test("A season announced as next is airing before its episodes load")
    func announcedSeasonIsAiring() {
        let base = show(seasons: [season(1, airDate: now.addingTimeInterval(-30 * day))])
        let announced = Show(
            id: base.id, name: base.name, posterPath: nil, overview: "", genres: [], status: .returningSeries,
            lastAirDate: nil, nextEpisodeAirDate: now.addingTimeInterval(day), airedEpisodeCount: nil,
            seasons: base.seasons, nextEpisodeEvidence: .announced(seasonNumber: 1, episodeNumber: 4)
        )
        let chips = ShowDetailPresentation.seasonChips(show: announced, episodesBySeason: [:], verifiedSeasons: [], failedSeasons: [], now: now)
        #expect(chips.map(\.state) == [.airing])
    }

    @Test("Season 1 is selected by default, even when a later season is the newest")
    func defaultSeasonIsOne() {
        let listed = show(seasons: [season(2, airDate: now), season(1, airDate: now), season(0, airDate: now)])
        #expect(ShowDetailPresentation.defaultSeason(for: listed, now: now) == 1)
        let noFirst = show(seasons: [season(3, airDate: now.addingTimeInterval(day)), season(2, airDate: now.addingTimeInterval(-day))])
        #expect(ShowDetailPresentation.defaultSeason(for: noFirst, now: now) == 2)
        #expect(ShowDetailPresentation.defaultSeason(for: show(seasons: []), now: now) == nil)
    }

    @Test("Aired rows show date, runtime and still; unaired rows are muted with no still or summary")
    func episodeRows() {
        let aired = ShowDetailPresentation.episodeRow(
            ShowEpisode(episodeNumber: 3, name: "The Long Night", airDate: now.addingTimeInterval(-day), overview: " A battle. ",
                        runtimeMinutes: 58, stillPath: "/still.jpg"),
            now: now
        )
        #expect(aired.title == "E3 · The Long Night")
        #expect(aired.detail == "\(DateParsing.mediumDateFormatter.string(from: now.addingTimeInterval(-day))) · 58 min")
        #expect(aired.isAired)
        #expect(aired.stillPath == "/still.jpg")
        #expect(aired.overview == "A battle.")
        #expect(aired.upcomingDate == nil)

        let scheduled = ShowDetailPresentation.episodeRow(
            ShowEpisode(episodeNumber: 4, name: "TBA", airDate: now.addingTimeInterval(7 * day), overview: "Spoiler", runtimeMinutes: nil, stillPath: "/s.jpg"),
            now: now
        )
        #expect(scheduled.detail == "Airs \(DateParsing.mediumDateFormatter.string(from: now.addingTimeInterval(7 * day)))")
        #expect(!scheduled.isAired)
        #expect(scheduled.stillPath == nil)
        #expect(scheduled.overview.isEmpty)
        #expect(scheduled.upcomingDate == DateParsing.numericDateFormatter.string(from: now.addingTimeInterval(7 * day)))

        let undated = ShowDetailPresentation.episodeRow(
            ShowEpisode(episodeNumber: 5, name: "", airDate: nil, overview: "", runtimeMinutes: nil),
            now: now
        )
        #expect(undated.title == "E5")
        #expect(undated.detail == "Date not announced")
        #expect(undated.upcomingDate == nil)
        #expect(!undated.isAired)
    }

    @Test("Upcoming dates read numeric with a four-digit year, in UTC like the other air dates")
    func upcomingDateFormat() throws {
        let formatter = DateParsing.numericDateFormatter
        formatter.locale = Locale(identifier: "en_US")
        formatter.setLocalizedDateFormatFromTemplate("Mdyyyy")
        defer { formatter.locale = .current; formatter.setLocalizedDateFormatFromTemplate("Mdyyyy") }
        let date = try #require(ISO8601DateFormatter().date(from: "2026-12-22T00:00:00Z"))
        #expect(formatter.string(from: date) == "12/22/2026")
    }

    @Test("Long seasons show 20 rows, then Show all", arguments: [(5, false, 5, 0), (20, false, 20, 0), (21, false, 20, 1), (60, false, 20, 40), (60, true, 60, 0)])
    func rowCutOff(count: Int, showAll: Bool, visible: Int, hidden: Int) {
        let result = ShowDetailPresentation.visibleRows(Array(1...count), showAll: showAll)
        #expect(result.rows.count == visible)
        #expect(result.hiddenCount == hidden)
    }

    @Test("A loading season reserves up to six rows")
    func reservedRows() {
        #expect(ShowDetailPresentation.reservedRows(for: season(1, airDate: now, episodes: 3)) == 3)
        #expect(ShowDetailPresentation.reservedRows(for: season(1, airDate: now, episodes: 22)) == 6)
        #expect(ShowDetailPresentation.reservedRows(for: season(1, airDate: now, episodes: nil)) == 6)
    }

    @Test("Only upcoming seasons show a word on the chip")
    func chipBadges() {
        typealias Chip = ShowDetailPresentation.SeasonChip
        #expect(Chip(number: 1, state: .airing).badge == nil)
        #expect(Chip(number: 2, state: .upcoming).badge == "Upcoming")
        #expect(Chip(number: 3, state: .complete).badge == nil)
        #expect(Chip(number: 4, state: .released).badge == nil)
        #expect(Chip(number: 5, state: .failed).badge == nil)
    }

    @Test("The season summary gives the count, not the season name or the finale date")
    func seasonSummary() {
        let episodes = [episode(1, aired: now.addingTimeInterval(-8 * day)), episode(2, aired: now.addingTimeInterval(-day))]
        #expect(ShowDetailPresentation.seasonSummary(season(3, airDate: now, episodes: 2), episodes: episodes, now: now) == "2 episodes")

        let one = [episode(1, aired: now.addingTimeInterval(-day))]
        #expect(ShowDetailPresentation.seasonSummary(season(5, airDate: now, episodes: 1), episodes: one, now: now) == "1 episode")

        let premiere = now.addingTimeInterval(30 * day)
        let upcoming = ShowDetailPresentation.seasonSummary(season(4, airDate: premiere, episodes: nil), episodes: nil, now: now)
        #expect(upcoming == "Premieres \(DateParsing.mediumDateFormatter.string(from: premiere))")

        #expect(ShowDetailPresentation.seasonSummary(season(6, airDate: nil, episodes: nil), episodes: nil, now: now) == nil)
    }

    @Test("Retrying a failed season loads it and clears the failure")
    func retryClearsFailure() async {
        let past = Date(timeIntervalSince1970: 1_650_000_000)
        let detail = Show(
            id: 9301, name: "Retry show", posterPath: nil, overview: "", genres: [], status: .ended,
            lastAirDate: past, nextEpisodeAirDate: nil, airedEpisodeCount: nil,
            seasons: [ShowSeason(seasonNumber: 1, name: "Season 1", airDate: past, episodeCount: 1)],
            declaredSeasonCount: 1, nextEpisodeEvidence: .noneScheduled, evidenceFetchedAt: .now
        )
        let repository = FlakySeasonRepository(show: detail, episode: ShowEpisode(
            episodeNumber: 1, name: "Pilot", airDate: past, overview: "", runtimeMinutes: 40, seasonNumber: 1, episodeType: "finale"
        ))
        let model = ShowDetailViewModel(seedShow: detail)

        await model.load(using: repository)
        #expect(model.failedSeasons == [1])
        #expect(model.selectedSeasonNumber == 1)

        await model.selectSeason(1, using: repository)

        #expect(model.failedSeasons.isEmpty)
        #expect(model.seasonEpisodesByNumber[1]?.map(\.name) == ["Pilot"])
    }

    // MARK: - From an alert

    /// Six seasons out and a seventh from tomorrow, as the details list them.
    private var listed: Show {
        let today = Date.now
        return show(seasons: (1...7).map { number in
            season(number, airDate: today.addingTimeInterval(number == 7 ? 2 * day : Double(number - 7) * 100 * day))
        })
    }

    @Test("A tapped alert opens its season, whether the details come first or later", arguments: [3, 6, 7], [true, false])
    func alertSeason(number: Int, isKnown: Bool) async {
        let repository = SeasonsRepository(show: listed)
        let model = ShowDetailViewModel(seedShow: isKnown ? listed : show(seasons: []))
        await model.openAlertSeason(number, using: repository)
        #expect(model.selectedSeasonNumber == (isKnown ? number : nil))
        #expect((model.seasonEpisodesByNumber[number] != nil) == isKnown)
        await model.load(using: repository)
        #expect(model.selectedSeasonNumber == number)
        #expect(model.alertSeason == number)
        #expect(model.seasonEpisodesByNumber[number] != nil)
    }

    @Test("The season of an alert is among the first to load")
    func alertSeasonLoadsFirst() async {
        let repository = SeasonsRepository(show: listed)
        let model = ShowDetailViewModel(seedShow: show(seasons: []))
        await model.openAlertSeason(2, using: repository)
        await model.load(using: repository)
        #expect(Set(await repository.requests.prefix(5)) == [1, 2, 4, 5, 6])
    }

    @Test("A season that the show doesn't list changes nothing", arguments: [0, 8, 999_999_999])
    func alertSeasonNotListed(number: Int) async {
        let repository = SeasonsRepository(show: listed)
        let model = ShowDetailViewModel(seedShow: listed)
        await model.openAlertSeason(number, using: repository)
        #expect(model.selectedSeasonNumber == 1)
        #expect(await repository.requests.isEmpty)
        await model.load(using: repository)
        #expect(model.selectedSeasonNumber == 1)
        #expect(await !repository.requests.contains(number))
    }

    @Test("With the show already open, the next alert changes its season")
    func alertWhileOpen() async {
        let repository = SeasonsRepository(show: listed)
        let model = ShowDetailViewModel(seedShow: listed)
        await model.load(using: repository)
        model.pageWasScrolled()
        #expect(model.selectedSeasonNumber == 1)
        await model.openAlertSeason(7, using: repository)
        #expect(model.selectedSeasonNumber == 7)
        #expect(model.seasonEpisodesByNumber[7] != nil)
    }

    @Test("The episodes of an alert's season still arrive after leaving the page or tapping the alert again", arguments: [false, true])
    func alertSeasonAfterLeaving(tapsAgain: Bool) async {
        let repository = SeasonsRepository(show: listed)
        let model = ShowDetailViewModel(seedShow: listed)
        await model.load(using: repository)
        await repository.hold(true)
        // The page cancels its own work in both cases.
        let first = Task { await model.openAlertSeason(7, using: repository) }
        #expect(await ProfileTestSupport.waitUntil { model.selectedSeasonNumber == 7 })
        while await !repository.requests.contains(7) { await Task.yield() }
        first.cancel()
        let second = tapsAgain ? Task { await model.openAlertSeason(7, using: repository) } : nil
        try? await Task.sleep(for: .milliseconds(20))
        await repository.hold(false)
        await first.value
        await second?.value
        #expect(model.seasonEpisodesByNumber[7] != nil)
        #expect(await repository.requests.filter { $0 == 7 }.count == 1)
    }

    @Test("Someone who picked a season, or is reading one, keeps it when the details arrive", arguments: [true, false])
    func alertAfterMoving(picks: Bool) async {
        let older = show(seasons: [season(1, airDate: now.addingTimeInterval(-900 * day)), season(2, airDate: now.addingTimeInterval(-800 * day))])
        let repository = SeasonsRepository(show: listed)
        let model = ShowDetailViewModel(seedShow: older)
        await model.openAlertSeason(6, using: repository)
        if picks { await model.selectSeason(2, using: repository) } else { model.pageWasScrolled() }
        await model.load(using: repository)
        #expect(model.selectedSeasonNumber == (picks ? 2 : 1))
        #expect(model.alertSeason == nil)
    }

    @Test("Someone who scrolled before any season was listed still gets the alert's")
    func alertAfterScrollingAnEmptyPage() async {
        let repository = SeasonsRepository(show: listed)
        let model = ShowDetailViewModel(seedShow: show(seasons: []))
        await model.openAlertSeason(6, using: repository)
        model.pageWasScrolled()
        await model.load(using: repository)
        #expect(model.selectedSeasonNumber == 6)
    }

    // MARK: - Fixtures

    private func show(seasons: [ShowSeason]) -> Show {
        Show(
            id: 9300, name: "Seasons show", posterPath: nil, overview: "", genres: [], status: .returningSeries,
            lastAirDate: nil, nextEpisodeAirDate: nil, airedEpisodeCount: nil, seasons: seasons
        )
    }

    @Test("The evening before a release in Chicago, the page says it is still to come, as the Library does")
    func eveningBefore() {
        let central = TimeZone(secondsFromGMT: -6 * 3_600)!
        let releaseDay = Date(timeIntervalSince1970: 1_797_120_000)
        let midnight = releaseDay.addingTimeInterval(6 * 3_600)
        let show = Show(
            id: 1, name: "Harbor Nine", posterPath: nil, overview: "", genres: [], status: .returningSeries,
            lastAirDate: nil, nextEpisodeAirDate: releaseDay, airedEpisodeCount: nil,
            seasons: [season(2, airDate: releaseDay), season(3, airDate: releaseDay.addingTimeInterval(-90 * day))],
            nextEpisodeEvidence: .announced(seasonNumber: 2, episodeNumber: 1), evidenceFetchedAt: nil
        )
        let first = ShowEpisode(episodeNumber: 1, name: "", airDate: releaseDay, overview: "", runtimeMinutes: nil)
        for (now, isOut) in [(midnight.addingTimeInterval(-1), false), (midnight, true)] {
            let chips = ShowDetailPresentation.seasonChips(
                show: show, episodesBySeason: [:], verifiedSeasons: [], failedSeasons: [], now: now, timeZone: central
            )
            #expect((chips.first?.state == .upcoming) == !isOut)
            #expect(ShowDetailPresentation.defaultSeason(for: show, now: now, timeZone: central) == (isOut ? 2 : 3))
            #expect(ShowDetailPresentation.episodeRow(first, now: now, timeZone: central).isAired == isOut)
            let summary = ShowDetailPresentation.seasonSummary(show.seasons![0], episodes: nil, now: now, timeZone: central)
            #expect(summary?.contains("Premieres") == !isOut)
            let line = ShowDetailPresentation.statusLine(
                show: show, verifiedSeasons: [], isFullSeries: false, isChecking: false, now: now, timeZone: central
            )
            #expect(line.hasPrefix("Next episode") == !isOut)
            #expect(WatchGuideRelease.upcomingEpisode(of: show, asOf: now, timeZone: central) == (isOut ? nil : releaseDay))
            let onlyNew = self.show(seasons: [season(1, airDate: releaseDay)])
            #expect((ShowFacts.yearsAired(for: onlyNew, now: now, timeZone: central) == "Upcoming") == !isOut)
        }
    }

    private func season(_ number: Int, airDate: Date?, episodes: Int? = 2) -> ShowSeason {
        ShowSeason(seasonNumber: number, name: "Season \(number)", airDate: airDate, episodeCount: episodes)
    }

    private func episode(_ number: Int, aired date: Date?) -> ShowEpisode {
        ShowEpisode(episodeNumber: number, name: "Episode \(number)", airDate: date, overview: "", runtimeMinutes: 45)
    }
}

private actor SeasonsRepository: ShowRepository {
    let show: Show
    private(set) var requests: [Int] = []
    private var isHeld = false

    init(show: Show) { self.show = show }

    /// While held, episodes don't arrive.
    func hold(_ isHeld: Bool) { self.isHeld = isHeld }

    func trendingShows() async throws -> [Show] { [] }
    func popularShows() async throws -> [Show] { [] }
    func searchShows(query: String) async throws -> [Show] { [] }
    func showDetail(showID: Int) async throws -> Show { show }
    func watchProviders(showID: Int) async throws -> [WatchProvider] { [] }
    func clearCache() async {}
    func seasonEpisodes(showID: Int, seasonNumber: Int) async throws -> [ShowEpisode] {
        requests.append(seasonNumber)
        while isHeld { await Task.yield() }
        return [ShowEpisode(episodeNumber: 1, name: "One", airDate: nil, overview: "", runtimeMinutes: nil)]
    }
}

/// Fails the first season request, then succeeds.
private actor FlakySeasonRepository: ShowRepository {
    let show: Show
    let episode: ShowEpisode
    private var seasonRequests = 0

    init(show: Show, episode: ShowEpisode) {
        self.show = show
        self.episode = episode
    }

    func trendingShows() async throws -> [Show] { [] }
    func popularShows() async throws -> [Show] { [] }
    func searchShows(query: String) async throws -> [Show] { [] }
    func showDetail(showID: Int) async throws -> Show { show }
    func watchProviders(showID: Int) async throws -> [WatchProvider] { [] }
    func clearCache() async {}
    func seasonEpisodes(showID: Int, seasonNumber: Int) async throws -> [ShowEpisode] {
        seasonRequests += 1
        if seasonRequests == 1 { throw URLError(.timedOut) }
        return [episode]
    }
}

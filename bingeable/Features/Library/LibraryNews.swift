import Foundation

/// Why a saved show is under "New updates": a season has just come out in full, or one starts.
struct LibraryNews: Equatable {
    /// In the order they are listed.
    enum Kind: Int { case isOut, starts }

    let kind: Kind
    let caption: String

    /// It stays for this many days, unless the show's page is opened first.
    static let days = 7

    /// The latest news about a show, or nil when there is none, it is too old, or the show's page
    /// was opened since.
    /// - Parameters:
    ///   - latestComplete: The latest season with every episode out.
    ///   - completedOn: The day that season became complete, as an air date.
    ///   - openedAt: When the show's page was last opened.
    ///   - knownAt: When each of the show's `topics` was first known here. The page can't have
    ///     shown it before.
    static func latest(
        for show: Show, latestComplete: Int?, completedOn: Date?, openedAt: Date?, knownAt: [String: Date] = [:],
        asOf now: Date, timeZone: TimeZone = .current
    ) -> LibraryNews? {
        // A saved sample isn't about today.
        guard show.sampleSnapshotDate == nil else { return nil }
        var candidates: [(age: Int, news: LibraryNews)] = []

        /// It becomes news `offset` days after `airDate`.
        func add(_ kind: Kind, season: Int, _ airDate: Date, offset: Int = 0, caption: (_ age: Int) -> String) {
            func age(at time: Date) -> Int { -AirDay.days(from: time, to: airDate, in: timeZone) - offset }
            let today = age(at: now)
            guard (0..<days).contains(today) else { return }
            if let openedAt {
                let known = knownAt[topic(kind, season)]
                // The page says that a season is complete as soon as it is known, which can be the
                // evening before. It doesn't say that one starts tomorrow.
                let wasNews = kind == .isOut && known != nil || age(at: openedAt) >= 0
                if wasNews, openedAt >= known ?? .distantPast { return }
            }
            candidates.append((today, LibraryNews(kind: kind, caption: caption(today))))
        }

        if let latestComplete, let completedOn {
            add(.isOut, season: latestComplete, completedOn) { _ in "Season \(latestComplete) is out" }
        }
        for (season, firstDay) in firstDays(of: show).sorted(by: { $0.key < $1.key }) where season > latestComplete ?? 0 {
            // Said from the day before.
            add(.starts, season: season, firstDay, offset: -1) { age in
                switch age {
                case 0: "Season \(season) starts tomorrow"
                case 1: "Season \(season) starts today"
                default: "Season \(season) has started"
                }
            }
        }
        return candidates.min { ($0.age, $0.news.kind.rawValue) < ($1.age, $1.news.kind.rawValue) }?.news
    }

    /// What there is to know about a show that is news now or may still become it.
    static func topics(
        for show: Show, latestComplete: Int?, completedOn: Date?, asOf now: Date, timeZone: TimeZone = .current
    ) -> Set<String> {
        guard show.sampleSnapshotDate == nil else { return [] }
        func isOld(_ airDate: Date) -> Bool { -AirDay.days(from: now, to: airDate, in: timeZone) > days }
        var topics = Set(firstDays(of: show).filter { !isOld($0.value) }.map { topic(.starts, $0.key) })
        if let latestComplete, let completedOn, !isOld(completedOn) { topics.insert(topic(.isOut, latestComplete)) }
        return topics
    }

    private static func topic(_ kind: Kind, _ season: Int) -> String {
        "\(kind == .isOut ? "out" : "starts")-\(season)"
    }

    /// What an alert that arrived says about a show the news above says nothing about. The alert
    /// has no date, only the day it came. `show` can say that a season was moved since.
    static func arrived(
        _ alert: ArrivedSeasonAlert?, about show: Show, openedAt: Date?, asOf now: Date, timeZone: TimeZone = .current
    ) -> LibraryNews? {
        guard let alert, openedAt.map({ $0 < alert.arrivedAt }) ?? true else { return nil }
        if alert.kind == .starts, let season = alert.season, let checked = show.evidenceFetchedAt, checked >= alert.arrivedAt {
            // An alert comes on the day before at the earliest.
            guard let firstDay = firstDays(of: show)[season], AirDay.days(from: now, to: firstDay, in: timeZone) <= 1 else { return nil }
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let age = calendar.dateComponents(
            [.day], from: calendar.startOfDay(for: alert.arrivedAt), to: calendar.startOfDay(for: now)
        ).day ?? days
        guard age < days else { return nil }
        return switch (alert.kind, alert.season) {
        case let (.ready, season?): LibraryNews(kind: .isOut, caption: "Season \(season) is out")
        case let (.starts, season?):
            LibraryNews(kind: .starts, caption: "Season \(season) \(age < 1 ? "starts soon" : "has started")")
        default: LibraryNews(kind: .starts, caption: "Has an update")
        }
    }

    /// When each regular season starts. A first episode listed as the next one is the best source.
    private static func firstDays(of show: Show) -> [Int: Date] {
        var days: [Int: Date] = [:]
        for season in WatchGuideRelease.regularSeasons(for: show) { days[season.seasonNumber] = season.airDate }
        if case let .announced(season?, 1) = show.nextEpisodeEvidence, season > 0, let date = show.nextEpisodeAirDate {
            days[season] = date
        }
        return days
    }
}

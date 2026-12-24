import Foundation

/// TMDB's user score, shown only when enough people have rated the show.
struct RatingSummary: Equatable {
    /// Fewer votes than this and the average says little, so nothing is shown.
    static let minimumVotes = 25

    let average: Double
    let count: Int

    init?(voteAverage: Double?, voteCount: Int?) {
        guard let voteAverage, let voteCount, voteCount >= Self.minimumVotes,
              voteAverage.isFinite, (0...10).contains(voteAverage) else { return nil }
        average = voteAverage
        count = voteCount
    }

    /// "9.0 · TMDB user score · 19.3K ratings".
    func text(locale: Locale = .current) -> String {
        "\(score(locale: locale)) · TMDB user score · \(compactCount(locale: locale)) \(count == 1 ? "rating" : "ratings")"
    }

    /// "TMDB user score 9.0 out of 10, from 19,338 ratings".
    func accessibilityText(locale: Locale = .current) -> String {
        "TMDB user score \(score(locale: locale)) out of 10, from \(count.formatted(.number.locale(locale))) ratings"
    }

    func score(locale: Locale = .current) -> String {
        average.formatted(.number.precision(.fractionLength(1)).locale(locale))
    }

    func compactCount(locale: Locale = .current) -> String {
        count.formatted(.number.notation(.compactName).precision(.fractionLength(0...1)).locale(locale))
    }
}

/// The key facts under the cover: years aired, seasons, verified episodes, listed runtime and
/// the rating.
struct ShowFacts: Equatable {
    let yearsAired: ShowDetailSlot<String>
    let seasonCount: ShowDetailSlot<Int>
    let commitment: ShowDetailSlot<ShowDetailPresentation.Commitment>
    let rating: RatingSummary?

    init(
        show: Show,
        releasedSeasons: [ShowSeason],
        commitmentSeasons: [ShowDetailViewModel.AiredSeason],
        isChecking: Bool,
        now: Date = .now
    ) {
        let checkingOrUnknown: ShowDetailSlot<String> = isChecking ? .checking : .unknown
        yearsAired = Self.yearsAired(for: show, now: now).map { .known($0) } ?? checkingOrUnknown
        let count = releasedSeasons.count
        seasonCount = count > 0 ? .known(count) : (isChecking ? .checking : .unknown)
        commitment = ShowDetailPresentation.commitment(commitmentSeasons, isChecking: isChecking)
        rating = RatingSummary(voteAverage: show.voteAverage, voteCount: show.voteCount)
    }

    /// The start is the detail's first air date when it has one, otherwise the earliest regular
    /// season's. "2008–2013" for a finished show, "2022–Present" for one still running, "2019" when it began
    /// and ended in one year, "From 2010" for a finished show with no end date, "Upcoming" before the
    /// first air date. Nil without any date.
    static func yearsAired(for show: Show, now: Date = .now, timeZone: TimeZone = .current) -> String? {
        let regular = (show.seasons ?? []).filter { $0.seasonNumber > 0 }
        guard let start = show.firstAirDate ?? regular.compactMap(\.airDate).min() else { return nil }
        if !AirDay.isOut(start, asOf: now, in: timeZone) { return "Upcoming" }
        let startYear = year(of: start)
        let finished = show.status == .ended || show.status == .canceled
        guard finished else { return "\(startYear)–Present" }
        let airedSeasonDates = regular.compactMap(\.airDate).filter { AirDay.isOut($0, asOf: now, in: timeZone) }
        guard let end = show.lastAirDate ?? airedSeasonDates.max() else { return "From \(startYear)" }
        let endYear = year(of: max(end, start))
        return endYear == startYear ? "\(startYear)" : "\(startYear)–\(endYear)"
    }

    private static func year(of date: Date) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar.component(.year, from: date)
    }
}

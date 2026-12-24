import Foundation

/// A value on Show Detail that may still be loading or may never arrive.
enum ShowDetailSlot<Value: Equatable>: Equatable {
    /// The first load is still running.
    case checking
    case known(Value)
    /// The load finished without a value.
    case unknown

    var value: Value? {
        if case let .known(value) = self { return value }
        return nil
    }
}

/// Pure text and state mapping for Show Detail, kept out of the views so it can be tested.
enum ShowDetailPresentation {
    static func lifecycle(for status: ShowStatus?) -> String? {
        switch status {
        case .ended: "Ended"
        case .canceled: "Canceled"
        case .returningSeries, .inProduction: "Ongoing"
        case .planned, .pilot: "Upcoming"
        default: nil
        }
    }

    /// The hero's one-line release status.
    static func statusLine(
        show: Show,
        verifiedSeasons: Set<Int>,
        isFullSeries: Bool,
        isChecking: Bool,
        now: Date = .now,
        timeZone: TimeZone = .current
    ) -> String {
        if isFullSeries { return "The whole series is out." }
        let lifecycle = lifecycle(for: show.status)
        if !verifiedSeasons.isEmpty, let seasonFact = WatchGuideRelease.description(for: show, completedSeasons: verifiedSeasons) {
            return [seasonFact, lifecycle].compactMap { $0 }.joined(separator: " · ")
        }
        if isChecking {
            return ["Checking seasons", lifecycle].compactMap { $0 }.joined(separator: " · ")
        }
        if let next = WatchGuideRelease.upcomingEpisode(of: show, asOf: now, timeZone: timeZone) {
            return "Next episode \(DateParsing.mediumDateFormatter.string(from: next))"
        }
        return [lifecycle, "Season readiness unconfirmed"].compactMap { $0 }.joined(separator: " · ")
    }
}

extension ShowDetailPresentation {
    /// Episodes and listed runtime for the seasons the status line describes.
    struct Commitment: Equatable {
        /// "Seasons 1–3" or "Season 3".
        let header: String
        let episodes: Int
        /// Nil unless every episode in the span lists a runtime.
        let runtimeMinutes: Int?
    }

    static func commitment(_ seasons: [ShowDetailViewModel.AiredSeason], isChecking: Bool) -> ShowDetailSlot<Commitment> {
        guard let last = seasons.last else { return isChecking ? .checking : .unknown }
        let runtimes = seasons.compactMap(\.runtimeMinutes)
        return .known(Commitment(
            header: seasons.count > 1 ? "Seasons 1–\(last.number)" : "Season \(last.number)",
            episodes: seasons.reduce(0) { $0 + $1.episodeCount },
            runtimeMinutes: runtimes.count == seasons.count ? runtimes.reduce(0, +) : nil
        ))
    }

    static func runtime(minutes: Int) -> String {
        Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
    }
}

// MARK: - Seasons and episodes

extension ShowDetailPresentation {
    /// Rows shown before "Show all N".
    static let episodeRowLimit = 20
    /// Most placeholder rows reserved while a season loads.
    static let reservedRowLimit = 6

    struct SeasonChip: Equatable, Identifiable {
        enum State: Equatable {
            /// Every episode verified as aired.
            case complete
            /// Some episodes have aired and more are scheduled.
            case airing
            /// Not out yet, or no air date listed.
            case upcoming
            /// Episodes couldn't load.
            case failed
            /// Out, but not verified either way; no claim is made.
            case released
        }

        let number: Int
        let state: State

        var id: Int { number }
        var title: String { "Season \(number)" }

        /// The word shown on the chip after the title: only an upcoming season gets one. Airing,
        /// complete and released seasons show none (VoiceOver still reads their state); a failed
        /// season keeps its warning icon.
        var badge: String? {
            switch state {
            case .upcoming: "Upcoming"
            case .airing, .complete, .released, .failed: nil
            }
        }

        /// What VoiceOver reads after the title.
        var stateDescription: String? {
            switch state {
            case .complete: "Complete"
            case .airing: "Airing"
            case .upcoming: "Upcoming"
            case .failed: "Couldn’t load"
            case .released: nil
            }
        }
    }

    /// One chip per regular season, in order.
    static func seasonChips(
        show: Show,
        episodesBySeason: [Int: [ShowEpisode]],
        verifiedSeasons: Set<Int>,
        failedSeasons: Set<Int>,
        now: Date = .now,
        timeZone: TimeZone = .current
    ) -> [SeasonChip] {
        WatchGuideRelease.regularSeasons(for: show).map { season in
            let number = season.seasonNumber
            let state: SeasonChip.State
            if failedSeasons.contains(number) {
                state = .failed
            } else if verifiedSeasons.contains(number) {
                state = .complete
            } else if let premiere = season.airDate, !AirDay.isOut(premiere, asOf: now, in: timeZone) {
                // A season with no date counts as released, as in `releasedSeasons`; its
                // episodes decide whether it's airing.
                state = .upcoming
            } else if let episodes = episodesBySeason[number] {
                let aired = episodes.filter { isAired($0, now: now, timeZone: timeZone) }
                state = !aired.isEmpty && aired.count < episodes.count ? .airing : .released
            } else if case let .announced(next, _)? = show.nextEpisodeEvidence, next == number {
                state = .airing
            } else {
                state = .released
            }
            return SeasonChip(number: number, state: state)
        }
    }

    /// Season 1 when it's listed, otherwise the first released season, otherwise the first one.
    static func defaultSeason(for show: Show, now: Date = .now, timeZone: TimeZone = .current) -> Int? {
        let regular = WatchGuideRelease.regularSeasons(for: show)
        if regular.contains(where: { $0.seasonNumber == 1 }) { return 1 }
        return (regular.first { $0.airDate.map { AirDay.isOut($0, asOf: now, in: timeZone) } != false } ?? regular.first)?.seasonNumber
    }

    /// "10 episodes", "Premieres Mar 1" before an upcoming season's episodes are loaded, or both.
    /// The season itself isn't named: its chip is selected right above. Nil when there's nothing
    /// to say.
    static func seasonSummary(
        _ season: ShowSeason, episodes: [ShowEpisode]?, now: Date = .now, timeZone: TimeZone = .current
    ) -> String? {
        var parts: [String] = []
        if let count = episodes?.count ?? season.episodeCount, count > 0 {
            parts.append(count == 1 ? "1 episode" : "\(count) episodes")
        }
        if episodes == nil, let premiere = season.airDate, !AirDay.isOut(premiere, asOf: now, in: timeZone) {
            parts.append("Premieres \(DateParsing.mediumDateFormatter.string(from: premiere))")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    struct EpisodeRow: Equatable, Identifiable {
        let id: Int
        /// "E3 · Title".
        let title: String
        /// "Dec 1, 2024 · 58 min", "Airs Dec 8, 2026" or "Date not announced".
        let detail: String
        let isAired: Bool
        /// Nil for unaired episodes, which show no still.
        let stillPath: String?
        /// "12/22/2026" under "Upcoming" in an unaired episode's empty frame. Nil once aired or
        /// with no date.
        let upcomingDate: String?
        /// Hidden until the row is tapped. Empty when none is listed.
        let overview: String
    }

    static func episodeRow(_ episode: ShowEpisode, now: Date = .now, timeZone: TimeZone = .current) -> EpisodeRow {
        let aired = isAired(episode, now: now, timeZone: timeZone)
        let name = episode.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = name.isEmpty ? "E\(episode.episodeNumber)" : "E\(episode.episodeNumber) · \(name)"
        let detail: String
        if let date = episode.airDate {
            let formatted = DateParsing.mediumDateFormatter.string(from: date)
            if aired {
                let runtime = episode.runtimeMinutes.flatMap { $0 > 0 ? "\($0) min" : nil }
                detail = [formatted, runtime].compactMap { $0 }.joined(separator: " · ")
            } else {
                detail = "Airs \(formatted)"
            }
        } else {
            detail = "Date not announced"
        }
        return EpisodeRow(
            id: episode.episodeNumber,
            title: title,
            detail: detail,
            isAired: aired,
            stillPath: aired ? episode.stillPath.flatMap { $0.isEmpty ? nil : $0 } : nil,
            upcomingDate: aired ? nil : episode.airDate.map(DateParsing.numericDateFormatter.string(from:)),
            overview: aired ? episode.overview.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        )
    }

    /// The rows to draw: the first `episodeRowLimit` unless everything was asked for.
    static func visibleRows<Row>(_ rows: [Row], showAll: Bool) -> (rows: [Row], hiddenCount: Int) {
        guard !showAll, rows.count > episodeRowLimit else { return (rows, 0) }
        return (Array(rows.prefix(episodeRowLimit)), rows.count - episodeRowLimit)
    }

    /// Placeholder rows to reserve while a season loads, so the list doesn't jump.
    static func reservedRows(for season: ShowSeason) -> Int {
        min(season.episodeCount ?? reservedRowLimit, reservedRowLimit)
    }

    static func isAired(_ episode: ShowEpisode, now: Date, timeZone: TimeZone = .current) -> Bool {
        episode.airDate.map { AirDay.isOut($0, asOf: now, in: timeZone) } == true
    }
}

// MARK: - Section order

/// The sections below the cover.
enum ShowDetailSection: Hashable {
    case facts, synopsis, whereToWatch, seasons, cast, footer
}

extension ShowDetailPresentation {
    /// Spec §4: key facts, synopsis, where to watch, seasons, cast when the detail lists it, then
    /// the footer when it has something to say.
    static func sectionOrder(hasCast: Bool = false, hasFooter: Bool) -> [ShowDetailSection] {
        [.facts, .synopsis, .whereToWatch, .seasons] + (hasCast ? [.cast] : []) + (hasFooter ? [.footer] : [])
    }

    /// "Ryan Condal and George R. R. Martin".
    static func names(_ names: [String], locale: Locale = .current) -> String {
        names.formatted(.list(type: .and).locale(locale))
    }
}

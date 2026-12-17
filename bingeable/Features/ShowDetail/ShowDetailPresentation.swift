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
        now: Date = .now
    ) -> String {
        if isFullSeries { return "The whole series is out." }
        let lifecycle = lifecycle(for: show.status)
        if !verifiedSeasons.isEmpty, let seasonFact = WatchGuideRelease.description(for: show, completedSeasons: verifiedSeasons) {
            return [seasonFact, lifecycle].compactMap { $0 }.joined(separator: " · ")
        }
        if isChecking {
            return ["Checking seasons", lifecycle].compactMap { $0 }.joined(separator: " · ")
        }
        if let next = show.nextEpisodeAirDate, next > now {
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

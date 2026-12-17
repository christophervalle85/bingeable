import Foundation

/// How often a show's evidence is refreshed and how long it may be shown after the refresh that
/// produced it. Mirrors `refreshTier`, `REFRESH_INTERVAL`, `CAPTION_LEASE` and `AIRING_SPAN` in
/// `functions/catalog-schedule.js` (PR #15, ca39972), except for the closed rule noted below;
/// keep the two in step.
nonisolated enum EvidenceTier: String, Codable, Sendable, CaseIterable {
    case airing, open, closed

    private static let day: TimeInterval = 86_400
    /// A next episode this many days after the observation, or a last one this many days before it, is airing.
    private static let airingSpanDays = 7

    var refreshInterval: TimeInterval {
        switch self {
        case .airing: Self.day
        case .open: 7 * Self.day
        case .closed: 30 * Self.day
        }
    }

    /// The interval plus slack (a day for airing, two otherwise), as on the server.
    var lease: TimeInterval {
        switch self {
        case .airing: 2 * Self.day
        case .open: 9 * Self.day
        case .closed: 32 * Self.day
        }
    }

    /// The tier of `show` as of `observedAt`. Air dates compare by UTC day, like the server.
    static func of(_ show: Show, observedAt: Date) -> EvidenceTier {
        let observed = utcDay(observedAt)
        if let next = show.nextEpisodeAirDate, utcDay(next) <= observed + airingSpanDays { return .airing }
        if let last = show.lastAirDate, utcDay(last) >= observed - airingSpanDays { return .airing }
        // Deliberately stricter than refreshTier, which needs only a missing next air date: like
        // show-detail.js isFinished and WatchGuideRelease.isSettled, an announced but undated
        // episode keeps a finished show open.
        let settled = isFinished(show.status) && show.nextEpisodeAirDate == nil
            && show.nextEpisodeEvidence == .noneScheduled
        return settled ? .closed : .open
    }

    private static func utcDay(_ date: Date) -> Int {
        Int((date.timeIntervalSince1970 / day).rounded(.down))
    }

    /// The server's `lifecycleOf` "ended" or "canceled", including its spelling variants.
    private static func isFinished(_ status: ShowStatus?) -> Bool {
        switch status {
        case .ended?, .canceled?:
            return true
        case let .unknown(raw)?:
            let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                .replacingOccurrences(of: "_", with: " ")
            return ["ended", "canceled", "cancelled"].contains(normalized)
        default:
            return false
        }
    }
}

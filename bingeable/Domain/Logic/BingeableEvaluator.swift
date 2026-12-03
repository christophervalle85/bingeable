import Foundation

enum BingeableEvaluator {
    static func evaluate(show: Show, completedSeasons: Set<Int> = []) -> BingeableState {
        if !completedSeasons.isEmpty && WatchGuideRelease.hasFreshEvidence(show)
            && show.status != .planned && show.status != .pilot {
            return .ready
        }
        let reference = show.sampleSnapshotDate ?? .now
        if let scheduled = show.nextEpisodeAirDate, scheduled >= reference {
            return .notYet
        }
        return .tbd
    }
}

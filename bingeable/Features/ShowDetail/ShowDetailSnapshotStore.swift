import Foundation

/// A fully loaded Show Detail screen, kept so reopening the show draws it at once.
struct ShowDetailSnapshot {
    let show: Show
    let episodesBySeason: [Int: [ShowEpisode]]
    /// When the detail last refreshed successfully; drives `WatchGuideRelease.automaticRefreshDue`.
    let lastRefreshAt: Date?
    let watchAvailability: WatchAvailability?
    /// The region Where to watch was looked up for when the snapshot was stored. Recorded even
    /// when availability is unconfirmed, which carries no country of its own.
    var region: String? = nil

    var episodeCount: Int {
        episodesBySeason.values.reduce(0) { $0 + $1.count }
    }

    /// Fresh while the show's evidence doesn't call for an automatic refresh. Snapshots are only
    /// stored after a load with no failed season, so that half of the rule holds by construction.
    func isFresh(asOf now: Date) -> Bool {
        !WatchGuideRelease.automaticRefreshDue(show, lastRefresh: lastRefreshAt, asOf: now)
    }

    /// Whether the snapshot was stored for `region`. Codes are compared in their validated form,
    /// so `us` matches `US`, and an empty or non-country device region matches only another one.
    func matches(region other: String) -> Bool {
        Self.regionKey(region) == Self.regionKey(other)
    }

    private static func regionKey(_ code: String?) -> String {
        code.flatMap(ShowDetailRefusal.validRegion) ?? ""
    }
}

/// Recently opened shows, in memory only, so reopening one skips the opening hold and makes no
/// requests. Owned by `AppContainer` and cleared with the app cache.
@MainActor
final class ShowDetailSnapshotStore {
    static let maxShows = 24
    static let maxEpisodes = 5_000

    private var snapshots: [Int: ShowDetailSnapshot] = [:]
    /// Show IDs, least recently stored first.
    private var order: [Int] = []

    var count: Int { snapshots.count }

    var episodeCount: Int {
        snapshots.values.reduce(0) { $0 + $1.episodeCount }
    }

    func snapshot(for showID: Int) -> ShowDetailSnapshot? {
        snapshots[showID]
    }

    /// The stored snapshot when it is still fresh and, when `region` is given, was stored for that
    /// region. A stale snapshot, or one from another region, is dropped.
    func freshSnapshot(for showID: Int, asOf now: Date, region: String? = nil) -> ShowDetailSnapshot? {
        guard let snapshot = snapshots[showID] else { return nil }
        guard snapshot.isFresh(asOf: now), region.map(snapshot.matches(region:)) ?? true else {
            remove(showID: showID)
            return nil
        }
        return snapshot
    }

    func store(_ snapshot: ShowDetailSnapshot) {
        let id = snapshot.show.id
        order.removeAll { $0 == id }
        // A single show over the episode limit isn't kept at all.
        guard snapshot.episodeCount <= Self.maxEpisodes else {
            snapshots[id] = nil
            return
        }
        snapshots[id] = snapshot
        order.append(id)
        while snapshots.count > Self.maxShows || episodeCount > Self.maxEpisodes, let oldest = order.first {
            order.removeFirst()
            snapshots[oldest] = nil
        }
    }

    func remove(showID: Int) {
        snapshots[showID] = nil
        order.removeAll { $0 == showID }
    }

    func removeAll() {
        snapshots.removeAll()
        order.removeAll()
    }
}

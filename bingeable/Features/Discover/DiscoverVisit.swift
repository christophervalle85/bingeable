import SwiftUI

/// One visit to Discover, and what is personal on the page during it. That is decided when the
/// visit starts and stays as it is until the next one, so no personal row moves while someone is
/// looking. The other rows follow the order they are published in.
struct DiscoverVisit: Equatable {
    /// Goes up with every visit.
    var number = 0
    /// Whose visit it is.
    var scopeID: String?
    var genres = PersonalGenres()
    /// The row "Because you saved …". Nil if there is none.
    var suggestions: DiscoverSuggestions?

    /// The row, if it is still theirs. The account can change a moment before the next visit starts.
    func suggestions(for scopeID: String) -> DiscoverSuggestions? {
        scopeID == self.scopeID ? suggestions : nil
    }
}

/// Tells when a visit starts: when the app does, when the person comes from another tab or back
/// after a long time away, and when the account changes. Closing a show's page isn't one.
struct DiscoverVisits {
    /// Being away from the app for less than this goes on with the same visit.
    static let longBreak: Duration = {
#if DEBUG
        if let testBreak = DiscoverRowsUITestScript.longBreak { return testBreak }
#endif
        return .seconds(30 * 60)
    }()

    private(set) var current = DiscoverVisit()
    private var leftAt: ContinuousClock.Instant?

    mutating func start(for scopeID: String, genres: PersonalGenres, suggestions: DiscoverSuggestions? = nil) {
        current = DiscoverVisit(number: current.number + 1, scopeID: scopeID, genres: genres, suggestions: suggestions)
    }

    /// Call with every scene phase. True when the person is back after a long time away.
    mutating func isBackAfterLongBreak(_ phase: ScenePhase, at now: ContinuousClock.Instant = .now) -> Bool {
        switch phase {
        case .background:
            leftAt = leftAt ?? now
        case .active:
            defer { leftAt = nil }
            return leftAt.map { now - $0 >= Self.longBreak } ?? false
        default:
            // On the way in or out, or under something like Control Center.
            break
        }
        return false
    }
}

/// Keeps the rows that come first the same for a whole visit, also when new rows are published
/// during it. Counts and ties could pick other ones from those.
struct DiscoverRowOrder {
    private var visit: DiscoverVisit?
    private var first: [String] = []

    /// Call when a visit starts and when the rows change. Only the first rows of a visit decide.
    mutating func keep(for visit: DiscoverVisit, rows: [DiscoverBrowseManifest.Row]) {
        guard visit != self.visit, !rows.isEmpty else { return }
        first = visit.genres.firstRows(in: rows)
        self.visit = visit
    }

    /// The same rows, with the personal ones right after Ready to binge. Another person's order is
    /// never used, not even until the next visit starts.
    func ordering(
        _ rows: [DiscoverBrowseManifest.Row], for visit: DiscoverVisit, scopeID: String
    ) -> [DiscoverBrowseManifest.Row] {
        guard visit.scopeID == scopeID else { return rows }
        let ids = visit == self.visit ? first : visit.genres.firstRows(in: rows)
        let moved = ids.compactMap { id in rows.first { $0.id == id } }
        var ordered = rows.filter { !ids.contains($0.id) }
        ordered.insert(contentsOf: moved, at: ordered.firstIndex(where: \.isReady).map { $0 + 1 } ?? 0)
        return ordered
    }
}

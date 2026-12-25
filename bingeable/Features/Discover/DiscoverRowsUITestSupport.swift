#if DEBUG
import Foundation

/// Stands in for the published Discover rows during UI tests: the fixture shows in the server's
/// format, one row per genre and Comedy and Drama first, as the server orders them. Turned on with
/// `UI_TEST_DISCOVER_ROWS=1`. `UI_TEST_DISCOVER_LONG_BREAK` is how many seconds away from the app
/// start a new visit. `UI_TEST_DISCOVER_NEW_ROWS` is the path of a file a test can add and remove
/// while the app runs: while it is there, the rows after Comedy and Drama are published the other
/// way round.
///
/// `UI_TEST_DISCOVER_SUGGESTIONS` stands in for the server's suggestions: `answers` gives made-up
/// shows, `slow` the same after 8 seconds, `offline` no answer and `few` only two shows. The row
/// "Because you saved …" needs `UI_TEST_DISCOVER_ROWS` too.
struct DiscoverRowsUITestScript {
    static var longBreak: Duration? {
        let environment = ProcessInfo.processInfo.environment
        guard Self(environment: environment) != nil else { return nil }
        return environment["UI_TEST_DISCOVER_LONG_BREAK"].flatMap(Double.init).map { .seconds($0) }
    }

    private let newRowsFile: String?

    init?(environment: [String: String]) {
        guard environment["UI_TEST_USE_FIXTURE_REPOSITORY"] == "1", environment["UI_TEST_DISCOVER_ROWS"] == "1" else { return nil }
        newRowsFile = environment["UI_TEST_DISCOVER_NEW_ROWS"]
    }

    @MainActor
    static func makeSuggestionsClient(environment: [String: String]) -> (any ShowSuggestionsServing)? {
        guard environment["UI_TEST_USE_FIXTURE_REPOSITORY"] == "1",
              let suggestions = environment["UI_TEST_DISCOVER_SUGGESTIONS"] else { return nil }
        let date = Date.now.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        let shows = Self.suggestedNames.enumerated().map { index, name in
            Show(id: 9_800_001 + index, name: name, posterPath: nil, overview: "", genres: [], status: nil,
                 lastAirDate: nil, nextEpisodeAirDate: nil, airedEpisodeCount: nil)
        }
        // The server puts its own shows first. Only those have captions.
        let cards = shows.enumerated().map { index, show in
            index < 3 ? Self.card(show, date) : ["showID": show.id, "name": show.name]
        }
        let answer = try? JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "publishedAt": date, "stale": false, "cards": suggestions == "few" ? Array(cards.prefix(2)) : cards
        ] as [String: Any])
        return UITestSuggestions(answer: suggestions == "offline" ? nil : answer, delay: suggestions == "slow" ? .seconds(8) : .zero)
    }

    private static let suggestedNames = [
        "Small Hours", "Glass Alibi", "The Remarkable Afterlife of Miss Adelaide Fairweather and Her Seven Brothers",
        "Low Tide", "Salt Road", "Paper Suns"
    ]

    @MainActor
    func makeRepository() -> any DiscoverBrowseServing {
        let directory = URL.temporaryDirectory.appendingPathComponent("ui-test-discover", isDirectory: true)
        try? FileManager.default.removeItem(at: directory)
        let publishedAt = Date.now
        return FirestoreDiscoverBrowseRepository(directory: directory) { document in
            let shows = try await PreviewShowRepository().trendingShows()
            let hasNewRows = newRowsFile.map(FileManager.default.fileExists(atPath:)) ?? false
            return try Self.document(document, shows: shows, publishedAt: publishedAt, hasNewRows: hasNewRows)
        }
    }

    private static func document(_ name: String, shows: [Show], publishedAt: Date, hasNewRows: Bool) throws -> Data {
        let digest = String(repeating: "a", count: 64)
        let date = publishedAt.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        var members: [Int: [Show]] = [:]
        for show in shows {
            for genre in show.genres { members[genre.id, default: []].append(show) }
        }
        var rows = [(id: "ready", title: "Ready to binge", shows: shows)]
        var ids = members.keys.sorted { rank($0, members) < rank($1, members) }
        if hasNewRows { ids = ids.prefix(2) + ids.dropFirst(2).reversed() }
        for id in ids {
            let title = shows.lazy.flatMap(\.genres).first { $0.id == id }?.name ?? ""
            rows.append((id: "genre-\(id)", title: title, shows: members[id] ?? []))
        }

        if name == DiscoverBrowseManifest.documentID {
            return try JSONSerialization.data(withJSONObject: [
                "schemaVersion": 2, "publishedAt": date, "featured": shows.prefix(2).map { card($0, date) },
                "rows": rows.map { ["id": $0.id, "title": $0.title, "count": $0.shows.count, "pages": [digest]] as [String: Any] }
            ])
        }
        guard let row = rows.first(where: { "browse-v2-\($0.id)-0" == name }) else { throw DiscoverCatalogError.unpublished }
        return try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "digest": digest, "publishedAt": date, "cards": row.shows.map { card($0, date) }
        ])
    }

    /// Comedy, Drama, then the largest genres.
    private static func rank(_ id: Int, _ members: [Int: [Show]]) -> (Int, Int, Int) {
        (id == 35 ? 0 : id == 18 ? 1 : 2, -(members[id]?.count ?? 0), id)
    }

    private static func card(_ show: Show, _ date: String) -> [String: Any] {
        [
            "showID": show.id, "name": show.name, "posterPath": show.posterPath ?? NSNull(),
            "genres": show.genres.map { ["id": $0.id, "name": $0.name] as [String: Any] },
            "readiness": [
                "ruleVersion": 1, "lifecycle": "ended", "verifiedSeasonCount": 1, "fullSeasons": [1],
                "watchThroughSeason": 1, "fullSeries": true, "fullSeasonCount": 1,
                "sourceObservedAt": date, "verifiedAt": date, "expiresAt": NSNull()
            ] as [String: Any]
        ]
    }
}

private nonisolated struct UITestSuggestions: ShowSuggestionsServing {
    let answer: Data?
    let delay: Duration

    func suggestions(
        for _: Int, scopeID _: String, if isCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async throws -> Data {
        guard await isCurrent() else { throw CancellationError() }
        try await Task.sleep(for: delay)
        guard let answer else { throw CatalogShowDetailError.offline }
        return answer
    }
}
#endif

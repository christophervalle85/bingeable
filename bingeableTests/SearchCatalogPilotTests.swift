import Foundation
import Testing
@testable import bingeable

@MainActor
struct SearchCatalogPilotTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("Search pilot sends only title, language and page in a JSON POST and preserves match order", .timeLimit(.minutes(1)))
    func transport() async throws {
        let endpoint = try #require(SearchCatalogRepository.endpoint(projectID: "demo-bingeable", emulatorPort: 45562))
        #expect(endpoint.absoluteString == "http://127.0.0.1:45562/demo-bingeable/us-central1/searchCatalog")
        #expect(SearchCatalogRepository.endpoint(projectID: "demo-bingeable", emulatorPort: nil)?.absoluteString
                == "https://us-central1-demo-bingeable.cloudfunctions.net/searchCatalog")
        #expect(SearchCatalogRepository.endpoint(projectID: "example.com/other", emulatorPort: 45562) == nil)
        #expect(SearchCatalogRepository.endpoint(projectID: nil, emulatorPort: 45562) == nil)
        #expect(SearchCatalogRepository.endpoint(projectID: "demo-bingeable", emulatorPort: 65_536) == nil)

        let query = "¿Quién? Q's"
        let body = try page([card(id: 2, name: "Second"), card(id: 1, name: "First")])
        let repository = SearchCatalogRepository(endpoint: endpoint) { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url == endpoint)
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            let encoded = try #require(request.httpBody)
            let json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            #expect(Set(json.keys) == ["query", "language", "page"])
            #expect(json["query"] as? String == query)
            #expect(json["language"] as? String == "en-US")
            #expect(json["page"] as? Int == 1)
            return (body, response(200, at: endpoint))
        }

        let cards = try await repository.search(query: query)
        #expect(cards.map(\.show.id) == [2, 1])
    }

    @Test("Search distinguishes rate limits, service errors, invalid responses, and successful empty matches", .timeLimit(.minutes(1)))
    func responseHandling() async throws {
        let endpoint = try #require(SearchCatalogRepository.endpoint(projectID: "demo-bingeable", emulatorPort: 45562))
        let body = try page([])
        let oversized = try page((1...21).map { card(id: $0, name: "Show \($0)") })
        var status = 429
        var returnedBody = body
        let repository = SearchCatalogRepository(endpoint: endpoint) { _ in
            (returnedBody, response(status, at: endpoint))
        }

        await #expect(throws: SearchCatalogError.rateLimited(retryAfterSeconds: nil)) { try await repository.search(query: "Q") }
        status = 503
        await #expect(throws: SearchCatalogError.unavailable) { try await repository.search(query: "Q") }
        status = 400
        await #expect(throws: SearchCatalogError.invalidQuery) { try await repository.search(query: "Q") }
        status = 200
        #expect(try await repository.search(query: "Q").isEmpty)
        returnedBody = oversized
        await #expect(throws: SearchCatalogError.invalidResponse) { try await repository.search(query: "Q") }

        let offline = SearchCatalogRepository(endpoint: endpoint) { _ in throw URLError(.notConnectedToInternet) }
        await #expect(throws: SearchCatalogError.offline) { try await offline.search(query: "Q") }
    }

    @Test("AC6: a 429 carries Retry-After as delta-seconds; no header gives nil", .timeLimit(.minutes(1)))
    func rateLimitRetryAfter() async throws {
        let endpoint = try #require(SearchCatalogRepository.endpoint(projectID: "demo-bingeable", emulatorPort: 45562))
        var headers: [String: String]? = ["Retry-After": "30"]
        let repository = SearchCatalogRepository(endpoint: endpoint) { _ in
            (Data(#"{"error":"Search limit reached"}"#.utf8), response(429, at: endpoint, headers: headers))
        }

        await #expect(throws: SearchCatalogError.rateLimited(retryAfterSeconds: 30)) { try await repository.search(query: "q") }
        headers = nil
        await #expect(throws: SearchCatalogError.rateLimited(retryAfterSeconds: nil)) { try await repository.search(query: "q") }
    }

    @Test(
        "Retry-After is read as delta-seconds from 0 to 86,400, otherwise nil",
        arguments: [
            ("30", 30), ("0", 0), (" 12 ", 12), ("86400", 86_400), ("86401", nil), ("999999", nil),
            ("-1", nil), ("+5", nil), ("1.5", nil), ("", nil), ("soon", nil),
            ("Wed, 09 Dec 2026 07:28:00 GMT", nil),
        ] as [(String, Int?)]
    )
    func retryAfterParsing(header: String, expected: Int?) {
        #expect(SearchCatalogRepository.retryAfterSeconds(header) == expected)
    }

    @Test("Pilot keeps single-character relevance, normal query order, and never falls back to legacy Search", .timeLimit(.minutes(1)))
    func readinessAndNoFallback() async throws {
        let endpoint = try #require(SearchCatalogRepository.endpoint(projectID: "demo-bingeable", emulatorPort: 45562))
        let expiry = now.addingTimeInterval(60)
        var clock = now
        let positive = card(id: 2, name: "The Q Files", expiry: expiry)
        let unknown = card(id: 1, name: "Q")
        let unrelated = card(id: 3, name: "Featured Show")
        let result = try page([positive, unknown, unrelated])
        var status = 200
        let repository = SearchCatalogRepository(endpoint: endpoint) { _ in (result, response(status, at: endpoint)) }

        let legacy = LegacyProbe()
        let recents = RecentProbe()
        let model = SearchViewModel(now: { clock })
        model.query = "Q"
        model.handleQueryChange(using: legacy, catalogRepository: repository, recentSearchStore: recents, trigger: .submit)
        try await finish(model)
        #expect(model.displayedResults.map(\.id) == [1, 2])
        #expect(model.totalResultCount == 3)
        #expect(model.readiness(for: 2)?.label == "2 full seasons")
        #expect(model.readiness(for: 2)?.status == "Ongoing")
        #expect(model.readiness(for: 2)?.isVerified == true)
        #expect(model.readiness(for: 1) == .unconfirmed)
        #expect(model.catalogReadinessDeadlines == [expiry])
        clock = expiry
        model.reevaluateCatalogReadiness()
        #expect(model.readiness(for: 2) == .unconfirmed)
        #expect(model.displayedResults.map(\.id) == [1, 2])

        model.query = "Files"
        model.handleQueryChange(using: legacy, catalogRepository: repository, recentSearchStore: recents, trigger: .submit)
        try await finish(model)
        #expect(model.displayedResults.map(\.id) == [2, 1, 3])

        let selected = try #require(model.displayedResults.first)
        model.recordViewedShow(selected, using: recents)
        model.query = ""
        model.handleQueryChange(using: legacy, catalogRepository: repository, recentSearchStore: recents)
        #expect(model.shouldShowRecents)
        #expect(model.readiness(for: 2) == nil)
        #expect(model.catalogReadinessDeadlines.isEmpty)

        status = 429
        model.query = "Next title"
        model.handleQueryChange(using: legacy, catalogRepository: repository, recentSearchStore: recents, trigger: .submit)
        try await finish(model)
        #expect(model.errorMessage == SearchCatalogError.rateLimited(retryAfterSeconds: nil).errorDescription)
        #expect(model.notice == .limited(until: clock.addingTimeInterval(10)))
        #expect(!model.shouldShowNoResultsState)
        #expect(await legacy.searchCount == 0)
    }

    // Waits for the search started with trigger .submit to apply its results
    // or error. The test's time limit catches a hang.
    private func finish(_ model: SearchViewModel) async throws {
        await model.pendingSearch?.value
        #expect(!model.isSearching)
    }

    private func response(_ status: Int, at url: URL, headers: [String: String]? = nil) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
    }

    private func page(_ cards: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "publishedAt": now.ISO8601Format(), "cards": cards])
    }

    private func card(id: Int, name: String, expiry: Date? = nil) -> [String: Any] {
        var row: [String: Any] = ["showID": id, "name": name]
        if let expiry {
            row["readiness"] = [
                "ruleVersion": 1, "lifecycle": "ongoing", "fullSeasons": [1, 2], "verifiedSeasonCount": 2,
                "watchThroughSeason": 2, "fullSeries": false, "sourceObservedAt": now.ISO8601Format(),
                "verifiedAt": now.ISO8601Format(), "expiresAt": expiry.addingTimeInterval(3_600).ISO8601Format()
            ] as [String: Any]
            row["readinessV2"] = [
                "ruleVersion": 2, "lifecycle": "ongoing", "fullSeasons": [1, 2], "verifiedSeasonCount": 2,
                "watchThroughSeason": 2, "fullSeries": false, "label": "2 full seasons",
                "sourceObservedAt": now.ISO8601Format(), "verifiedAt": now.ISO8601Format(), "expiresAt": expiry.ISO8601Format(),
                "seasonProofs": [1, 2].map { ["seasonNumber": $0, "observedAt": now.ISO8601Format()] as [String: Any] }
            ] as [String: Any]
        }
        return row
    }

    private actor LegacyProbe: ShowRepository {
        private(set) var searchCount = 0
        func searchShows(query: String) async throws -> [Show] { searchCount += 1; return [] }
        func trendingShows() async throws -> [Show] { [] }
        func popularShows() async throws -> [Show] { [] }
        func watchProviders(showID: Int) async throws -> [WatchProvider] { [] }
        func showDetail(showID: Int) async throws -> Show { throw SearchCatalogError.unavailable }
        func clearCache() async {}
    }

    private final class RecentProbe: RecentSearchPersisting {
        var results: [Show] = []
        func recentShows() -> [Show] { results }
        func record(show: Show) { results.append(show) }
        func clearAll() { results = [] }
    }
}

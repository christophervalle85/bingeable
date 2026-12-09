import Foundation
import Testing
@testable import bingeable

@MainActor
struct SearchResultCacheTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("Results last 5 minutes and empty results 2 minutes, on the injected clock", .timeLimit(.minutes(1)))
    func lifetimes() throws {
        var clock = start
        let cache = SearchResultCache(now: { clock })
        cache.store([try card(1)], for: "bre")
        cache.store([], for: "zzzz")

        clock = start.addingTimeInterval(119)
        #expect(cache.cards(for: "zzzz")?.isEmpty == true)
        clock = start.addingTimeInterval(120)
        #expect(cache.cards(for: "zzzz") == nil)

        clock = start.addingTimeInterval(299)
        #expect(cache.cards(for: "bre")?.map(\.show.id) == [1])
        clock = start.addingTimeInterval(300)
        #expect(cache.cards(for: "bre") == nil)
        #expect(cache.count == 0)
    }

    @Test("Holds 50 entries and drops the least recently used first", .timeLimit(.minutes(1)))
    func leastRecentlyUsedEviction() throws {
        let cache = SearchResultCache(now: { start })
        for index in 1...50 {
            cache.store([try card(index)], for: "q\(index)")
        }
        // Reading q1 makes q2 the least recently used.
        #expect(cache.cards(for: "q1") != nil)
        cache.store([try card(51)], for: "q51")

        #expect(cache.count == 50)
        #expect(cache.cards(for: "q2") == nil)
        #expect(cache.cards(for: "q1")?.map(\.show.id) == [1])
        #expect(cache.cards(for: "q51")?.map(\.show.id) == [51])
    }

    @Test("Storing a key again replaces it and restarts its lifetime", .timeLimit(.minutes(1)))
    func restore() throws {
        var clock = start
        let cache = SearchResultCache(now: { clock })
        cache.store([try card(1)], for: "br")
        clock = start.addingTimeInterval(200)
        cache.store([try card(2)], for: "br")
        clock = start.addingTimeInterval(400)
        #expect(cache.cards(for: "br")?.map(\.show.id) == [2])
        #expect(cache.count == 1)
    }

    private func card(_ id: Int) throws -> DiscoverCatalogCard {
        let data = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "publishedAt": start.ISO8601Format(),
            "cards": [["showID": id, "name": "Show \(id)"]]
        ])
        return try #require(DiscoverCatalogPage.decode(data).cards.first)
    }
}

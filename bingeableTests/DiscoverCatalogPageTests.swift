import Foundation
import Testing
@testable import bingeable

@MainActor
struct DiscoverCatalogPageTests {
    // The wire shape and fractional publication timestamp are from the recorded
    // December 4 page. Inject the clock so its verdicts can be replayed later.
    private let verified = Date(timeIntervalSince1970: 1_796_356_800)
    private let expiryInterval: TimeInterval = 3_600
    private let refreshInterval: TimeInterval = 6 * 3_600

    private func card(
        _ id: Int, _ title: String, lifecycle: String, seasons: [Int], whole: Bool = false,
        declared: Int = 3, exactCount: Int? = nil
    ) -> [String: Any] {
        let expires: String? = whole ? nil : verified.addingTimeInterval(expiryInterval).ISO8601Format()
        let label = whole ? "Full series" : "\(seasons.count) full season\(seasons.count == 1 ? "" : "s")"
        return [
            "showID": id, "name": title, "overview": "", "posterPath": NSNull(), "backdropPath": NSNull(),
            "genres": [["id": 18, "name": "Drama"]], "lastAirDate": "2026-08-20T00:00:00Z",
            "seasonCount": declared, "episodeCount": 50, "voteAverage": 8.1, "voteCount": 1_312,
            "readiness": [
                "ruleVersion": 1, "lifecycle": lifecycle, "verifiedSeasonCount": seasons.count,
                "fullSeasons": seasons, "watchThroughSeason": seasons.count, "fullSeries": whole,
                "fullSeasonCount": exactCount as Any, "label": label,
                "sourceObservedAt": verified.ISO8601Format(), "verifiedAt": verified.ISO8601Format(), "expiresAt": expires as Any
            ] as [String: Any]
        ]
    }

    private func encodedPage(_ cards: [[String: Any]], publishedAt: String = "2026-12-04T04:04:33.048395Z") throws -> Data {
        let body: [String: Any] = [
            "schemaVersion": 1, "publishedAt": publishedAt, "cards": cards
        ]
        return try JSONSerialization.data(withJSONObject: body)
    }

    private func page(_ cards: [[String: Any]]) throws -> DiscoverCatalogPage {
        try DiscoverCatalogPage.decode(encodedPage(cards))
    }

    @Test("The catalog preserves its order, lifecycle, and verified season labels")
    func pageContract() throws {
        var unknown = card(101172, "Swallowed Star", lifecycle: "ongoing", seasons: [])
        unknown["readiness"] = NSNull()
        let decoded = try page([
            card(100757, "Outer Banks", lifecycle: "ended", seasons: [1, 2, 3, 4, 5], whole: true, declared: 5, exactCount: 5),
            unknown,
            card(101352, "Panchayat", lifecycle: "ongoing", seasons: [1, 2, 3, 4, 5], declared: 5, exactCount: 5),
            card(34, "Canceled fixture", lifecycle: "canceled", seasons: [1]),
            card(35, "Zero fixture", lifecycle: "ongoing", seasons: [], exactCount: 0)
        ])
        #expect(decoded.cards.map(\.show.id) == [100757, 101172, 101352, 34, 35])
        #expect(decoded.cards.map { $0.readinessLabel(asOf: verified) } ==
            ["Full series", nil, "5 full seasons", "1 full season", "No full seasons yet"])
        #expect(decoded.cards[3].show.status == .canceled)
        #expect(!decoded.cards[3].isFullSeries(asOf: verified))
        let boundary = verified.addingTimeInterval(expiryInterval)
        #expect(decoded.cards[2].verifiedSeasons(asOf: boundary.addingTimeInterval(-1)).count == 5)
        #expect(decoded.cards[2].verifiedSeasons(asOf: boundary).isEmpty)
        #expect(decoded.cards[2].readinessLabel(asOf: boundary) == nil)
        #expect(decoded.cards[0].isFullSeries(asOf: boundary.addingTimeInterval(60 * 86_400)))
    }

    @Test("Cold Discover checks once, a fresh reopen uses the cache, and manual refresh applies corrections")
    func coldCacheAndCorrection() async throws {
        let published = try page([card(1396, "Breaking Bad", lifecycle: "ended", seasons: [1], whole: true, declared: 1, exactCount: 1)])
        let entry = CachedDiscoverPage(page: published, lastCheckedAt: verified)
        let store = PageSource(next: entry)
        let model = DiscoverViewModel(now: { verified })
        await model.loadCatalog(using: store)
        #expect(store.checks == 1)
        #expect(model.guideCatalog.shows.map(\.id) == [1396])
        let reopened = DiscoverViewModel(now: { verified.addingTimeInterval(refreshInterval - 1) })
        await reopened.loadCatalog(using: store)
        #expect(store.checks == 1)
        #expect(reopened.guideCatalog.shows.map(\.id) == [1396])

        store.next = CachedDiscoverPage(page: try page([]), lastCheckedAt: verified.addingTimeInterval(refreshInterval))
        await reopened.loadCatalog(using: store, force: true)
        #expect(store.checks == 2)
        #expect(reopened.cachedDiscoverPage != nil)
        #expect(reopened.guideCatalog.shows.isEmpty)
        #expect(reopened.errorMessage == nil)
    }

    @Test("Separate verified seasons retain their count and withheld verdicts retain only the card")
    func sparseAndWithheldEvidence() throws {
        var sparse = card(41, "Sparse", lifecycle: "ongoing", seasons: [1, 3])
        var evidence = try #require(sparse["readiness"] as? [String: Any])
        evidence["watchThroughSeason"] = 1
        sparse["readiness"] = evidence
        var invalidated = sparse
        invalidated["showID"] = 42
        invalidated["readiness"] = evidence.merging(["invalidatedAt": verified.ISO8601Format()]) { _, new in new }
        var unsupported = sparse
        unsupported["showID"] = 43
        unsupported["readiness"] = evidence.merging(["ruleVersion": 2]) { _, new in new }
        let decoded = try page([sparse, invalidated, unsupported])
        #expect(decoded.cards.map(\.show.id) == [41, 42, 43])
        #expect(decoded.cards[0].verifiedSeasons(asOf: verified) == [1, 3])
        #expect(decoded.cards[0].readinessLabel(asOf: verified) == "2 full seasons")
        #expect(!decoded.cards[0].isFullSeries(asOf: verified))
        #expect(decoded.cards.dropFirst().allSatisfy { $0.readinessLabel(asOf: verified) == nil })
        #expect(decoded.cards.dropFirst().allSatisfy { $0.verifiedSeasons(asOf: verified).isEmpty })
    }

    @Test("Stale pages revalidate at six hours and survive failure; a failed cold open offers a retry")
    func staleCacheAndColdFailure() async throws {
        let entry = CachedDiscoverPage(page: try page([card(1396, "Breaking Bad", lifecycle: "ended", seasons: [1], whole: true,
                                                            declared: 1, exactCount: 1)]), lastCheckedAt: verified)
        let store = PageSource(next: entry)
        store.cached = entry
        store.failure = URLError(.notConnectedToInternet)
        let model = DiscoverViewModel(now: { verified.addingTimeInterval(refreshInterval) })
        await model.loadCatalog(using: store)
        #expect(store.checks == 1)
        #expect(model.errorMessage != nil)
        #expect(model.catalogIsOffline)
        #expect(model.guideCatalog.shows.map(\.id) == [1396])
        #expect(model.cachedDiscoverPage?.lastCheckedAt == verified)

        store.cached = nil
        let cold = DiscoverViewModel(now: { verified })
        await cold.loadCatalog(using: store)
        #expect(cold.cachedDiscoverPage == nil)
        #expect(cold.errorMessage != nil)
        store.failure = nil
        await cold.loadCatalog(using: store, force: true)
        #expect(cold.errorMessage == nil)
        #expect(cold.guideCatalog.shows.map(\.id) == [1396])
    }

    @Test("Device connectivity updates the fresh cache indication without contacting the catalog")
    func freshOfflineCache() async throws {
        let entry = CachedDiscoverPage(page: try page([card(101352, "Panchayat", lifecycle: "ongoing", seasons: [1])]),
                                       lastCheckedAt: verified)
        let store = PageSource(next: entry)
        store.cached = entry
        let model = DiscoverViewModel(now: { verified })
        model.updateCatalogNetworkPath(isOffline: true)
        await model.loadCatalog(using: store)
        #expect(model.showsOfflineCatalogStatus)
        #expect(model.errorMessage == nil)
        #expect(model.guideCatalog.shows.map(\.id) == [101352])
        model.updateCatalogNetworkPath(isOffline: false)
        #expect(!model.showsOfflineCatalogStatus)
        model.updateCatalogNetworkPath(isOffline: nil)
        #expect(!model.showsOfflineCatalogStatus)
        #expect(store.checks == 0)
    }

    @Test("A denied page read offers recovery and retries automatically after the next six-hour interval")
    func failedRevalidationDeadline() async throws {
        let entry = CachedDiscoverPage(page: try page([card(1396, "Breaking Bad", lifecycle: "ended", seasons: [1],
                                                            whole: true, declared: 1, exactCount: 1)]), lastCheckedAt: verified)
        let store = PageSource(next: entry)
        store.cached = entry
        store.failure = NSError(domain: "FIRFirestoreErrorDomain", code: 7,
                                userInfo: [NSLocalizedDescriptionKey: "Missing or insufficient permissions."])
        let clock = CatalogClock(now: verified.addingTimeInterval(refreshInterval))
        let model = DiscoverViewModel(now: { clock.now })
        model.updateCatalogNetworkPath(isOffline: false)
        await model.loadCatalog(using: store)
        #expect(model.errorMessage?.contains("permissions") == true)
        #expect(!model.catalogIsOffline)
        #expect(model.guideCatalog.shows.map(\.id) == [1396])
        #expect(store.checks == 1)
        store.failure = nil
        clock.now = clock.now.addingTimeInterval(refreshInterval - 1)
        await model.catalogDeadlineReached(using: store)
        #expect(store.checks == 1)
        clock.now = clock.now.addingTimeInterval(1)
        store.next = CachedDiscoverPage(page: try page([]), lastCheckedAt: clock.now)
        await model.catalogDeadlineReached(using: store)
        #expect(store.checks == 2)
        #expect(model.errorMessage == nil)
        #expect(model.guideCatalog.shows.isEmpty)
    }

    @Test("A fresh process reads its saved page locally and rejects an older publication or malformed replacement")
    func diskCacheAndPublicationOrder() async throws {
        let key = "test-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        let cards = [card(100757, "Outer Banks", lifecycle: "ended", seasons: [1], whole: true, declared: 1, exactCount: 1)]
        let clock = CatalogClock(now: verified)
        var payload = try encodedPage(cards)
        var reads = 0
        let makeRepository = {
            FirestoreDiscoverCatalogRepository(cacheKey: key, defaults: defaults, now: { clock.now }) {
                reads += 1
                return payload
            }
        }
        await DiscoverViewModel(now: { clock.now }).loadCatalog(using: makeRepository())
        #expect(reads == 1)
        let reopened = DiscoverViewModel(now: { clock.now })
        let store = makeRepository()
        await reopened.loadCatalog(using: store)
        #expect(reads == 1)
        #expect(reopened.guideCatalog.shows.map(\.id) == [100757])

        for replacement in [try encodedPage([], publishedAt: "2026-12-03T00:00:00Z"), Data("invalid".utf8)] {
            payload = replacement
            await reopened.loadCatalog(using: store, force: true)
            #expect(reopened.errorMessage != nil)
            #expect(reopened.guideCatalog.shows.map(\.id) == [100757])
            #expect(makeRepository().cachedPage()?.lastCheckedAt == verified)
        }
        #expect(reads == 3)
    }

    @Test("An on-screen expiry removes a running show from its shelves without another page read")
    func displayExpiry() async throws {
        let published = try page([
            card(1396, "Breaking Bad", lifecycle: "ended", seasons: [1, 2], whole: true, declared: 2, exactCount: 2),
            card(95396, "Severance", lifecycle: "ongoing", seasons: [1, 2])
        ])
        let store = PageSource(next: CachedDiscoverPage(page: published, lastCheckedAt: verified))
        let clock = CatalogClock(now: verified)
        let model = DiscoverViewModel(now: { clock.now })
        await model.loadCatalog(using: store)
        let expectedExpiry = verified.addingTimeInterval(expiryInterval)
        #expect(model.catalogDeadlines.contains(expectedExpiry))
        #expect(model.guideCatalog.genreRows.first?.shows.map(\.id) == [1396, 95396])
        clock.now = expectedExpiry
        await model.catalogDeadlineReached(using: store)
        #expect(store.checks == 1)
        #expect(model.guideCatalog.genreRows.first?.shows.map(\.id) == [1396])
        #expect(model.guideCatalog.shows.map(\.id) == [1396, 95396])
        #expect(model.guideCatalog.bingeWorthyShows.map(\.id) == [1396])
    }

    private final class CatalogClock {
        var now: Date
        init(now: Date) { self.now = now }
    }

    private final class PageSource: DiscoverCatalogServing {
        var cached: CachedDiscoverPage?
        var next: CachedDiscoverPage
        var failure: Error?
        var checks = 0

        init(next: CachedDiscoverPage) { self.next = next }
        func cachedPage() -> CachedDiscoverPage? { cached }
        func refreshPage() async throws -> CachedDiscoverPage {
            checks += 1
            if let failure { throw failure }
            cached = next
            return next
        }
    }
}

import Foundation
import Synchronization
import Testing
@testable import bingeable

/// The catalog path's request rules: minimum length, debounce, client cache,
/// dedupe, keeping results while loading, and the 429 cooldown. The debounce
/// runs on a ManualSleeper, requests wait at gates and the clock is injected,
/// so nothing here depends on wall-clock time.
@MainActor
struct SearchRequestPolicyTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let debounce: UInt64 = 500_000_000

    // MARK: AC1, AC2

    @Test("AC1: typing 1 character sends nothing; typing 2 sends after the debounce", .timeLimit(.minutes(1)))
    func typingMinimumLength() async throws {
        let harness = Harness(now: { start })
        let catalog = harness.catalog

        harness.type("b")
        #expect(harness.model.pendingSearch == nil)
        #expect(harness.model.notice == .keepTyping)
        #expect(harness.model.errorMessage == nil)
        #expect(await harness.sleeper.requested.isEmpty)

        harness.type("br")
        await harness.sleeper.waitForRequests(1)
        #expect(catalog.queries.isEmpty)
        #expect(harness.model.notice == nil)
        await harness.sleeper.releaseAll()
        await harness.model.pendingSearch?.value
        #expect(catalog.queries == ["br"])
    }

    @Test("AC1: Return with 1 character sends one request at once, with no sleep", .timeLimit(.minutes(1)))
    func submitSingleCharacter() async throws {
        let harness = Harness(now: { start })
        harness.catalog.results["q"] = [try card(99_001, "Q")]

        harness.type("Q")
        #expect(harness.model.notice == .keepTyping)
        harness.submit()
        await harness.model.pendingSearch?.value

        #expect(harness.catalog.queries == ["q"])
        #expect(await harness.sleeper.requested.isEmpty)
        #expect(harness.model.displayedResults.map(\.id) == [99_001])
        #expect(harness.model.notice == nil)
    }

    @Test("AC2: typing waits 500 ms; Return and Retry don't wait", .timeLimit(.minutes(1)))
    func debounceDuration() async throws {
        let typing = Harness(now: { start })
        typing.type("br")
        await typing.sleeper.waitForRequests(1)
        await typing.sleeper.releaseAll()
        await typing.model.pendingSearch?.value
        #expect(await typing.sleeper.requested == [debounce])

        let submit = Harness(now: { start })
        submit.type("br", trigger: .submit)
        await submit.model.pendingSearch?.value
        #expect(submit.catalog.queries == ["br"])
        #expect(await submit.sleeper.requested == [])

        let retry = Harness(now: { start })
        retry.catalog.errors["br"] = .unavailable
        retry.type("br", trigger: .submit)
        await retry.model.pendingSearch?.value
        retry.catalog.errors["br"] = nil
        retry.retry()
        await retry.model.pendingSearch?.value
        #expect(retry.catalog.queries == ["br", "br"])
        #expect(await retry.sleeper.requested == [])
    }

    @Test("Return during the debounce sends at once and drops the debounce", .timeLimit(.minutes(1)))
    func submitDuringDebounce() async throws {
        let harness = Harness(now: { start })
        harness.type("bre")
        await harness.sleeper.waitForRequests(1)

        harness.submit()
        await harness.model.pendingSearch?.value
        await harness.sleeper.waitUntilNoneSleeping()

        #expect(harness.catalog.queries == ["bre"])
        #expect(await harness.sleeper.requested == [debounce])
    }

    // MARK: AC3, AC4

    @Test("AC3: going back to an earlier query is free until its cache entry expires", .timeLimit(.minutes(1)))
    func backToEarlierQuery() async throws {
        var clock = start
        let harness = Harness(now: { clock })
        harness.catalog.results = ["br": [try card(1, "Breaking Bad")], "bre": [try card(2, "Breeders")]]

        await harness.typeAndFinish("br", sleeps: 1)
        await harness.typeAndFinish("bre", sleeps: 2)

        harness.type("br")
        #expect(harness.model.pendingSearch == nil)
        #expect(harness.model.displayedResults.map(\.id) == [1])
        #expect(harness.model.resultsQuery == "br")
        #expect(harness.catalog.queries == ["br", "bre"])
        #expect(await harness.sleeper.requested.count == 2)

        harness.type("bre")
        clock = start.addingTimeInterval(5 * 60 + 1)
        await harness.typeAndFinish("br", sleeps: 3)
        #expect(harness.catalog.queries == ["br", "bre", "br"])
    }

    @Test("AC4: a whitespace-only change doesn't send again", .timeLimit(.minutes(1)))
    func whitespaceOnlyChange() async throws {
        let harness = Harness(now: { start })
        harness.catalog.results["bre"] = [try card(2, "Breeders")]

        harness.type("bre")
        await harness.sleeper.waitForRequests(1)
        harness.type("bre ")
        #expect(await harness.sleeper.requested.count == 1)
        await harness.sleeper.releaseAll()
        await harness.model.pendingSearch?.value
        #expect(harness.catalog.queries == ["bre"])

        harness.type("  BRE\t")
        #expect(harness.model.pendingSearch == nil)
        #expect(harness.catalog.queries == ["bre"])
        #expect(harness.model.displayedResults.map(\.id) == [2])
    }

    @Test("The results on screen already answer the query, so it sends nothing", .timeLimit(.minutes(1)))
    func sameKeyAsResults() async throws {
        var clock = start
        let harness = Harness(now: { clock })
        await harness.typeAndFinish("bre", sleeps: 1)

        // Past the cache lifetime, but "bre" is still what the screen shows.
        clock = start.addingTimeInterval(10 * 60)
        harness.submit()
        #expect(harness.model.pendingSearch == nil)
        #expect(harness.catalog.queries == ["bre"])
    }

    // MARK: AC5

    @Test("AC5: results and readiness stay visible while the next query loads", .timeLimit(.minutes(1)))
    func keepResultsWhileLoading() async throws {
        let harness = Harness(now: { start })
        let gate = ManualSleeper()
        harness.catalog.results = ["br": [try card(1, "Breaking Bad")], "bre": [try card(2, "Breeders")]]
        harness.catalog.gates["bre"] = gate

        await harness.typeAndFinish("br", sleeps: 1)
        harness.type("bre")
        await harness.sleeper.waitForRequests(2)
        await harness.sleeper.releaseAll()
        await gate.waitForRequests(1)

        #expect(harness.model.isSearching)
        #expect(harness.model.displayedResults.map(\.id) == [1])
        #expect(harness.model.readiness(for: 1) != nil)
        #expect(harness.model.resultsQuery == "br")
        #expect(!harness.model.shouldShowNoResultsState)

        await gate.releaseAll()
        await harness.model.pendingSearch?.value
        #expect(harness.model.displayedResults.map(\.id) == [2])
        #expect(harness.model.readiness(for: 2) != nil)
        #expect(harness.model.readiness(for: 1) == nil)
    }

    @Test("A too-short or empty query cancels the pending search and clears the results", .timeLimit(.minutes(1)))
    func shortQueryClears() async throws {
        let harness = Harness(now: { start })
        harness.catalog.results["br"] = [try card(1, "Breaking Bad")]
        await harness.typeAndFinish("br", sleeps: 1)

        harness.type("bre")
        await harness.sleeper.waitForRequests(2)
        harness.type("b")
        await harness.sleeper.waitUntilNoneSleeping()
        #expect(harness.model.pendingSearch == nil)
        #expect(!harness.model.isSearching)
        #expect(harness.model.displayedResults.isEmpty)
        #expect(harness.model.resultsQuery == nil)
        #expect(harness.model.readiness(for: 1) == nil)
        #expect(harness.model.notice == .keepTyping)
        #expect(!harness.model.shouldShowNoResultsState)

        harness.type("")
        #expect(harness.model.notice == nil)
        #expect(harness.catalog.queries == ["br"])
    }

    @Test("An empty 200 shows the no-results state only once it answers the query", .timeLimit(.minutes(1)))
    func noResultsState() async throws {
        let harness = Harness(now: { start })
        harness.type("zzzz", trigger: .submit)
        #expect(!harness.model.shouldShowNoResultsState)
        await harness.model.pendingSearch?.value
        #expect(harness.model.shouldShowNoResultsState)

        harness.type("zzzzz")
        #expect(!harness.model.shouldShowNoResultsState)
    }

    // MARK: AC6

    @Test("AC6: a 429 keeps the results, honors Retry-After and sends nothing uncached until it ends", .timeLimit(.minutes(1)))
    func rateLimitCooldown() async throws {
        var clock = start
        let cache = SearchResultCache(now: { clock })
        let harness = Harness(now: { clock }, cache: cache)
        harness.catalog.results["br"] = [try card(1, "Breaking Bad")]
        harness.catalog.errors["bre"] = .rateLimited(retryAfterSeconds: 30)
        await harness.typeAndFinish("br", sleeps: 1)

        harness.type("bre", trigger: .submit)
        await harness.model.pendingSearch?.value
        #expect(harness.model.notice == .limited(until: start.addingTimeInterval(30)))
        #expect(harness.model.errorMessage == "Too many searches right now.")
        #expect(harness.model.limitedDetailMessage == "Showing results for “br”.")
        #expect(harness.model.displayedResults.map(\.id) == [1])
        #expect(harness.model.isCoolingDown)
        #expect(cache.cards(for: "bre") == nil)

        // Uncached keys send nothing, whatever started them.
        harness.catalog.errors["bre"] = nil
        harness.type("brea")
        harness.submit()
        harness.retry()
        #expect(harness.model.pendingSearch == nil)
        #expect(harness.model.notice == .limited(until: start.addingTimeInterval(30)))
        #expect(harness.model.displayedResults.map(\.id) == [1])
        #expect(await harness.sleeper.requested.count == 1)

        // A cached key still shows its results.
        harness.type("br")
        #expect(harness.model.notice == nil)
        #expect(harness.model.displayedResults.map(\.id) == [1])

        clock = start.addingTimeInterval(29)
        harness.type("brea", trigger: .submit)
        #expect(harness.model.pendingSearch == nil)
        #expect(harness.catalog.queries == ["br", "bre"])

        // Nothing retries on its own when the cooldown ends.
        clock = start.addingTimeInterval(30)
        #expect(!harness.model.isCoolingDown)
        #expect(harness.catalog.queries == ["br", "bre"])
        harness.retry()
        await harness.model.pendingSearch?.value
        #expect(harness.catalog.queries == ["br", "bre", "brea"])
        #expect(harness.model.notice == nil)
    }

    @Test(
        "AC6: the cooldown is Retry-After clamped to 1…300 seconds, 10 when absent",
        .timeLimit(.minutes(1)),
        arguments: [(nil, 10), (0, 1), (1, 1), (30, 30), (300, 300), (301, 300), (86_400, 300)] as [(Int?, Int)]
    )
    func cooldownClamp(retryAfter: Int?, expected: Int) async throws {
        let harness = Harness(now: { start })
        harness.catalog.errors["q"] = .rateLimited(retryAfterSeconds: retryAfter)
        harness.type("q", trigger: .submit)
        await harness.model.pendingSearch?.value
        #expect(harness.model.notice == .limited(until: start.addingTimeInterval(TimeInterval(expected))))
        #expect(harness.model.limitedDetailMessage == "Try again in a moment.")
    }

    @Test("Unavailable keeps the results; each Retry press sends at most one request", .timeLimit(.minutes(1)))
    func unavailableRetry() async throws {
        let cache = SearchResultCache(now: { start })
        let harness = Harness(now: { start }, cache: cache)
        let gate = ManualSleeper()
        harness.catalog.results = ["br": [try card(1, "Breaking Bad")], "bre": [try card(2, "Breeders")]]
        await harness.typeAndFinish("br", sleeps: 1)

        harness.catalog.errors["bre"] = .unavailable
        harness.type("bre", trigger: .submit)
        await harness.model.pendingSearch?.value
        #expect(harness.model.notice == .unavailable)
        #expect(harness.model.errorMessage == "Search is temporarily unavailable.")
        #expect(harness.model.limitedDetailMessage == nil)
        #expect(harness.model.displayedResults.map(\.id) == [1])
        #expect(!harness.model.isCoolingDown)
        #expect(cache.cards(for: "bre") == nil)

        harness.catalog.errors["bre"] = nil
        harness.catalog.gates["bre"] = gate
        harness.retry()
        harness.retry()
        await gate.waitForRequests(1)
        harness.retry()
        await gate.releaseAll()
        await harness.model.pendingSearch?.value
        #expect(harness.catalog.queries == ["br", "bre", "bre"])
        #expect(harness.model.displayedResults.map(\.id) == [2])
        #expect(cache.cards(for: "bre")?.map(\.show.id) == [2])
    }

    @Test(
        "Other catalog errors map to their notices",
        .timeLimit(.minutes(1)),
        arguments: [
            (SearchCatalogError.offline, SearchNotice.offline),
            (.invalidQuery, .invalidQuery),
            (.invalidResponse, .invalidResponse),
            (.notConfigured, .notConfigured),
            (.unavailable, .unavailable),
        ]
    )
    func errorNotices(error: SearchCatalogError, notice: SearchNotice) async throws {
        let harness = Harness(now: { start })
        harness.catalog.errors["q"] = error
        harness.type("q", trigger: .submit)
        await harness.model.pendingSearch?.value
        #expect(harness.model.notice == notice)
        #expect(harness.model.errorMessage == error.errorDescription)
    }

    // MARK: Key and legacy path

    @Test(
        "The key is NFC, trimmed, whitespace-collapsed and lowercased with en_US",
        arguments: [
            ("  Breaking   Bad ", "breaking bad"),
            ("Breaking\t\nBad", "breaking bad"),
            ("Cafe\u{301}", "caf\u{E9}"),
            ("CAFÉ", "caf\u{E9}"),
            ("¿Quién? Q's", "¿quién? q's"),
        ]
    )
    func normalizedKey(input: String, expected: String) {
        let key = SearchViewModel.normalizedKey(input)
        #expect(key == expected)
        #expect(Array(key.unicodeScalars) == Array(expected.unicodeScalars))
    }

    @Test("The legacy path keeps its rules: 1 character, 350 ms, Return does nothing", .timeLimit(.minutes(1)))
    func legacyPathUnchanged() async throws {
        let sleeper = ManualSleeper()
        let legacy = LegacyRepository()
        legacy.script("b", results: [legacyShow(1, "Breaking Bad")])
        let recents = Recents()
        let model = SearchViewModel(sleeper: sleeper.sleep, now: { start })

        model.query = "b"
        model.handleQueryChange(using: legacy, recentSearchStore: recents)
        await sleeper.waitForRequests(1)
        model.handleQueryChange(using: legacy, recentSearchStore: recents, trigger: .submit)
        #expect(await sleeper.pendingCount == 1)
        #expect(!model.isCatalogPath)
        #expect(model.notice == nil)
        await sleeper.releaseAll()
        await model.pendingSearch?.value

        #expect(legacy.queries == ["b"])
        #expect(await sleeper.requested == [350_000_000])
        #expect(model.displayedResults.map(\.id) == [1])
        #expect(model.showsResults)
    }

    @Test("The legacy path hides results while loading and after an error, as before", .timeLimit(.minutes(1)))
    func legacyPathHidesResultsAndShowsErrors() async throws {
        let sleeper = ManualSleeper()
        let legacy = LegacyRepository()
        legacy.script("br", results: [legacyShow(1, "Breaking Bad")])
        legacy.fail("bre")
        let recents = Recents()
        let model = SearchViewModel(sleeper: sleeper.sleep, now: { start })

        model.query = "br"
        model.handleQueryChange(using: legacy, recentSearchStore: recents)
        await sleeper.waitForRequests(1)
        await sleeper.releaseAll()
        await model.pendingSearch?.value
        #expect(model.showsResults)

        // A new query replaces the results with the spinner.
        model.query = "bre"
        model.handleQueryChange(using: legacy, recentSearchStore: recents)
        #expect(model.isSearching)
        #expect(!model.showsResults)
        #expect(!model.shouldShowNoResultsState)
        await sleeper.waitForRequests(2)
        await sleeper.releaseAll()
        await model.pendingSearch?.value

        // The error replaces them too, with the repository's own text and no notice.
        #expect(model.errorMessage == LegacyFailure().localizedDescription)
        #expect(model.notice == nil)
        #expect(!model.showsResults)
        #expect(!model.shouldShowNoResultsState)

        // The next change clears the error at once.
        model.query = "brea"
        model.handleQueryChange(using: legacy, recentSearchStore: recents)
        #expect(model.errorMessage == nil)
        #expect(model.isSearching)
        #expect(!model.showsResults)

        model.query = ""
        model.handleQueryChange(using: legacy, recentSearchStore: recents)
        #expect(!model.isSearching)
        #expect(model.displayedResults.isEmpty)
        #expect(model.showsResults)
        #expect(legacy.queries == ["br", "bre"])
    }

    // MARK: Superseded requests

    @Test("A 200 for a superseded request is cached under its own key but not shown", .timeLimit(.minutes(1)))
    func supersededSuccessIsCached() async throws {
        let cache = SearchResultCache(now: { start })
        let harness = Harness(now: { start }, cache: cache)
        let brGate = ManualSleeper()
        harness.catalog.results = ["br": [try card(1, "Breaking Bad")], "bre": [try card(2, "Breeders")]]
        harness.catalog.detachedGates["br"] = brGate

        harness.type("br")
        await harness.sleeper.waitForRequests(1)
        await harness.sleeper.releaseAll()
        await brGate.waitForRequests(1)

        // "bre" replaces "br" while "br" is still on its way back.
        await harness.typeAndFinish("bre", sleeps: 2)
        #expect(harness.model.displayedResults.map(\.id) == [2])

        await brGate.releaseAll()
        await harness.waitForReturn(of: "br")
        #expect(harness.model.displayedResults.map(\.id) == [2])
        #expect(harness.model.resultsQuery == "bre")
        #expect(cache.cards(for: "br")?.map(\.show.id) == [1])

        harness.type("br")
        #expect(harness.model.pendingSearch == nil)
        #expect(harness.model.displayedResults.map(\.id) == [1])
        #expect(harness.catalog.queries == ["br", "bre"])
    }

    @Test("A 429 for a superseded request still starts the cooldown without changing the screen", .timeLimit(.minutes(1)))
    func supersededRateLimitStartsCooldown() async throws {
        let harness = Harness(now: { start })
        let brGate = ManualSleeper()
        harness.catalog.results["bre"] = [try card(2, "Breeders")]
        harness.catalog.errors["br"] = .rateLimited(retryAfterSeconds: 30)
        harness.catalog.detachedGates["br"] = brGate

        harness.type("br")
        await harness.sleeper.waitForRequests(1)
        await harness.sleeper.releaseAll()
        await brGate.waitForRequests(1)
        await harness.typeAndFinish("bre", sleeps: 2)

        await brGate.releaseAll()
        await harness.waitForReturn(of: "br")
        #expect(harness.model.notice == nil)
        #expect(harness.model.displayedResults.map(\.id) == [2])
        #expect(harness.model.isCoolingDown)

        harness.type("brea")
        #expect(harness.model.pendingSearch == nil)
        #expect(harness.model.notice == .limited(until: start.addingTimeInterval(30)))
        #expect(harness.model.displayedResults.map(\.id) == [2])
        #expect(harness.catalog.queries == ["br", "bre"])
    }

    @Test("A request still debouncing when a superseded 429 arrives sends nothing", .timeLimit(.minutes(1)))
    func cooldownCheckedAfterDebounce() async throws {
        let harness = Harness(now: { start })
        let brGate = ManualSleeper()
        harness.catalog.results["ar"] = [try card(3, "Arcane")]
        harness.catalog.errors["br"] = .rateLimited(retryAfterSeconds: 30)
        harness.catalog.detachedGates["br"] = brGate
        await harness.typeAndFinish("ar", sleeps: 1)

        // "br" is in flight; "bre" replaces it and starts its debounce.
        harness.type("br")
        await harness.sleeper.waitForRequests(2)
        await harness.sleeper.releaseAll()
        await brGate.waitForRequests(1)
        harness.type("bre")
        await harness.sleeper.waitForRequests(3)

        // "br" comes back 429 while "bre" is still debouncing.
        await brGate.releaseAll()
        await harness.waitForReturn(of: "br")
        #expect(harness.model.isCoolingDown)
        #expect(harness.model.notice == nil)

        await harness.sleeper.releaseAll()
        await harness.model.pendingSearch?.value
        #expect(harness.catalog.queries == ["ar", "br"])
        #expect(harness.model.notice == .limited(until: start.addingTimeInterval(30)))
        #expect(harness.model.displayedResults.map(\.id) == [3])
        #expect(harness.model.resultsQuery == "ar")
        #expect(!harness.model.isSearching)
        #expect(harness.model.pendingSearch == nil)
    }

    // MARK: Helpers

    private func legacyShow(_ id: Int, _ name: String) -> Show {
        Show(
            id: id, name: name, posterPath: nil, overview: "", genres: [], status: .ended,
            lastAirDate: nil, nextEpisodeAirDate: nil, airedEpisodeCount: 10, voteAverage: 8, voteCount: 100
        )
    }

    private func card(_ id: Int, _ name: String) throws -> DiscoverCatalogCard {
        let data = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "publishedAt": start.ISO8601Format(),
            "cards": [["showID": id, "name": name]]
        ])
        return try #require(DiscoverCatalogPage.decode(data).cards.first)
    }
}

@MainActor
fileprivate final class Harness {
    let sleeper = ManualSleeper()
    let catalog = ScriptedCatalog()
    let legacy = LegacyRepository()
    let recents = Recents()
    let model: SearchViewModel

    init(now: @escaping () -> Date, cache: SearchResultCache? = nil) {
        model = SearchViewModel(sleeper: sleeper.sleep, now: now, resultCache: cache)
    }

    func type(_ text: String, trigger: SearchTrigger = .typing) {
        model.query = text
        handle(trigger)
    }

    func submit() { handle(.submit) }
    func retry() { handle(.retry) }

    /// Types `text`, lets the debounce that makes `sleeps` in total finish,
    /// and waits for the response.
    func typeAndFinish(_ text: String, sleeps: Int) async {
        type(text)
        await sleeper.waitForRequests(sleeps)
        await sleeper.releaseAll()
        await model.pendingSearch?.value
        #expect(model.resultsQuery == SearchViewModel.normalizedKey(text))
    }

    /// Returns once the catalog mock has answered `query`. The view model handles that
    /// answer in the same main-actor turn, before this returns.
    func waitForReturn(of query: String) async {
        for await answered in catalog.answered where answered == query { return }
    }

    private func handle(_ trigger: SearchTrigger) {
        model.handleQueryChange(using: legacy, catalogRepository: catalog, recentSearchStore: recents, trigger: trigger)
    }
}

@MainActor
fileprivate final class ScriptedCatalog: SearchCatalogServing {
    var results: [String: [DiscoverCatalogCard]] = [:]
    var errors: [String: SearchCatalogError] = [:]
    /// Holds a query's request until the test releases the gate.
    var gates: [String: ManualSleeper] = [:]
    /// Like `gates`, but cancelling the caller doesn't end the wait: the response is
    /// already on its way, as when a superseded request still gets an answer.
    var detachedGates: [String: ManualSleeper] = [:]
    private(set) var queries: [String] = []
    /// Each query as it is answered.
    let answered: AsyncStream<String>
    private let answeredContinuation: AsyncStream<String>.Continuation

    init() {
        (answered, answeredContinuation) = AsyncStream.makeStream(of: String.self)
    }

    func search(query: String) async throws -> [DiscoverCatalogCard] {
        queries.append(query)
        if let gate = gates[query] {
            try await gate.sleep(nanoseconds: 0)
        }
        if let gate = detachedGates[query] {
            await Task { try? await gate.sleep(nanoseconds: 0) }.value
        }
        defer { answeredContinuation.yield(query) }
        if let error = errors[query] { throw error }
        return results[query] ?? []
    }
}

fileprivate struct LegacyFailure: LocalizedError {
    var errorDescription: String? { "Legacy search failed." }
}

fileprivate final class LegacyRepository: ShowRepository {
    private struct State {
        var queries: [String] = []
        var results: [String: [Show]] = [:]
        var failing: Set<String> = []
    }

    private let state = Mutex(State())
    var queries: [String] { state.withLock { $0.queries } }

    func script(_ query: String, results: [Show]) { state.withLock { $0.results[query] = results } }
    func fail(_ query: String) { _ = state.withLock { $0.failing.insert(query) } }

    func searchShows(query: String) async throws -> [Show] {
        let (results, fails) = state.withLock { state in
            state.queries.append(query)
            return (state.results[query] ?? [], state.failing.contains(query))
        }
        if fails { throw LegacyFailure() }
        return results
    }
    func trendingShows() async throws -> [Show] { [] }
    func popularShows() async throws -> [Show] { [] }
    func watchProviders(showID: Int) async throws -> [WatchProvider] { [] }
    func showDetail(showID: Int) async throws -> Show { throw SearchCatalogError.unavailable }
    func clearCache() async {}
}

@MainActor
fileprivate final class Recents: RecentSearchPersisting {
    func recentShows() -> [Show] { [] }
    func record(show: Show) {}
    func clearAll() {}
}

import Foundation
import Testing
@testable import bingeable

struct SearchViewModelTests {

    // These cover the legacy ShowRepository path (no catalog repository); the
    // catalog rules are in SearchRequestPolicyTests. The debounce runs on a
    // ManualSleeper and requests are held at gates, so no test depends on
    // wall-clock timing. A stuck test fails at the limit.

    @Test("Search debounce only sends latest request", .timeLimit(.minutes(1)))
    @MainActor
    func debounceSendsOnlyLatestRequest() async throws {
        let repository = MockSearchRepository(
            resultsByQuery: [
                "bre": [makeShow(id: 1, name: "Breaking Bad", genres: [Genre(id: 18, name: "Drama")])]
            ]
        )
        let sleeper = ManualSleeper()
        let viewModel = SearchViewModel(legacyDebounceMilliseconds: 80, sleeper: sleeper.sleep)
        let recentStore = MockRecentSearchStore()

        viewModel.query = "br"
        viewModel.handleQueryChange(using: repository, recentSearchStore: recentStore)
        await sleeper.waitForRequests(1)

        // "bre" arrives while "br" is still in its debounce, which cancels it.
        viewModel.query = "bre"
        viewModel.handleQueryChange(using: repository, recentSearchStore: recentStore)
        await sleeper.waitForRequests(2)
        await sleeper.releaseAll()
        await viewModel.pendingSearch?.value

        let searchedQueries = await repository.searchedQueries()
        #expect(searchedQueries == ["bre"])
        #expect(await sleeper.requested == [80_000_000, 80_000_000])
        #expect(viewModel.displayedResults.map(\.name) == ["Breaking Bad"])
    }

    @Test("Single-character queries trigger suggestions", .timeLimit(.minutes(1)))
    @MainActor
    func singleCharacterQueriesTriggerSearch() async throws {
        let repository = MockSearchRepository(
            resultsByQuery: [
                "b": [makeShow(id: 1, name: "Breaking Bad", genres: [Genre(id: 18, name: "Drama")])]
            ]
        )
        let sleeper = ManualSleeper()
        let viewModel = SearchViewModel(legacyDebounceMilliseconds: 30, sleeper: sleeper.sleep)
        let recentStore = MockRecentSearchStore()

        viewModel.query = "b"
        viewModel.handleQueryChange(using: repository, recentSearchStore: recentStore)
        await sleeper.waitForRequests(1)
        await sleeper.releaseAll()
        await viewModel.pendingSearch?.value

        let searchedQueries = await repository.searchedQueries()
        #expect(searchedQueries == ["b"])
        #expect(viewModel.displayedResults.map(\.name) == ["Breaking Bad"])
    }

    @Test("Latest completed search wins when earlier request is slower", .timeLimit(.minutes(1)))
    @MainActor
    func staleResultsAreIgnored() async throws {
        let breGate = ManualSleeper()
        let arcGate = ManualSleeper()
        let repository = MockSearchRepository(
            resultsByQuery: [
                "bre": [makeShow(id: 1, name: "Breaking Bad", genres: [Genre(id: 18, name: "Drama")])],
                "arc": [makeShow(id: 2, name: "Arcane", genres: [Genre(id: 16, name: "Animation")])]
            ],
            gatesByQuery: [
                "bre": breGate,
                "arc": arcGate
            ]
        )
        let sleeper = ManualSleeper()
        let viewModel = SearchViewModel(legacyDebounceMilliseconds: 20, sleeper: sleeper.sleep)
        let recentStore = MockRecentSearchStore()

        // "bre" passes its debounce and is held inside the repository.
        viewModel.query = "bre"
        viewModel.handleQueryChange(using: repository, recentSearchStore: recentStore)
        await sleeper.waitForRequests(1)
        await sleeper.releaseAll()
        await breGate.waitForRequests(1)

        // "arc" cancels the slow "bre" request, then reaches the repository.
        viewModel.query = "arc"
        viewModel.handleQueryChange(using: repository, recentSearchStore: recentStore)
        await breGate.waitUntilNoneSleeping()
        await sleeper.waitForRequests(2)
        await sleeper.releaseAll()
        await arcGate.waitForRequests(1)

        // "bre" ended before "arc" was let through, so "arc" settles last.
        await arcGate.releaseAll()
        await viewModel.pendingSearch?.value

        #expect(await repository.searchedQueries() == ["bre", "arc"])
        #expect(viewModel.displayedResults.map(\.name) == ["Arcane"])
    }

    @Test("Multi-character queries preserve repository relevance order", .timeLimit(.minutes(1)))
    @MainActor
    func multiCharacterQueriesPreserveRepositoryOrder() async throws {
        let alpha = makeShow(id: 1, name: "Alpha", rating: 8.1, votes: 100, genres: [Genre(id: 18, name: "Drama")])
        let beta = makeShow(id: 2, name: "Beta", rating: 9.0, votes: 50, genres: [Genre(id: 35, name: "Comedy")])
        let gamma = makeShow(id: 3, name: "Gamma", rating: 9.0, votes: 400, genres: [Genre(id: 16, name: "Animation")])

        let repository = MockSearchRepository(
            resultsByQuery: [
                "show": [beta, alpha, gamma]
            ]
        )
        let sleeper = ManualSleeper()
        let viewModel = SearchViewModel(legacyDebounceMilliseconds: 1, sleeper: sleeper.sleep)
        let recentStore = MockRecentSearchStore()

        viewModel.query = "show"
        viewModel.handleQueryChange(using: repository, recentSearchStore: recentStore)
        await sleeper.waitForRequests(1)
        await sleeper.releaseAll()
        await viewModel.pendingSearch?.value

        #expect(viewModel.displayedResults.map(\.name) == ["Beta", "Alpha", "Gamma"])
    }

    @Test("Single-character relevance prefers popular title-prefix matches", .timeLimit(.minutes(1)))
    @MainActor
    func singleCharacterRelevanceRankingUsesPrefixAndPopularity() async throws {
        let breaking = makeShow(id: 1, name: "Breaking Bad", rating: 9.4, votes: 14_000, genres: [Genre(id: 18, name: "Drama")])
        let better = makeShow(id: 2, name: "Better Call Saul", rating: 9.0, votes: 8_000, genres: [Genre(id: 18, name: "Drama")])
        let beta = makeShow(id: 3, name: "Beta Test", rating: 7.3, votes: 600, genres: [Genre(id: 18, name: "Drama")])
        let boys = makeShow(id: 4, name: "The Boys", rating: 8.7, votes: 5_000, genres: [Genre(id: 10765, name: "Sci-Fi & Fantasy")])
        let cobra = makeShow(id: 5, name: "Cobra Kai", rating: 8.1, votes: 20_000, genres: [Genre(id: 18, name: "Drama")])

        let repository = MockSearchRepository(
            resultsByQuery: [
                "b": [cobra, better, boys, beta, breaking]
            ]
        )
        let sleeper = ManualSleeper()
        let viewModel = SearchViewModel(legacyDebounceMilliseconds: 1, sleeper: sleeper.sleep)
        let recentStore = MockRecentSearchStore()

        viewModel.query = "b"
        viewModel.handleQueryChange(using: repository, recentSearchStore: recentStore)
        await sleeper.waitForRequests(1)
        await sleeper.releaseAll()
        await viewModel.pendingSearch?.value

        #expect(viewModel.displayedResults.map(\.name) == ["Breaking Bad", "Better Call Saul", "Beta Test", "The Boys"])
    }

    @Test("Recently viewed shows are deduped capped and clearable", .timeLimit(.minutes(1)))
    @MainActor
    func recentlyViewedPersistWithCapAndDedupe() async throws {
        let viewModel = SearchViewModel(legacyDebounceMilliseconds: 1)
        let recentStore = MockRecentSearchStore()

        for index in 0..<10 {
            let show = makeShow(
                id: index,
                name: "show\(index)",
                genres: [Genre(id: 18, name: "Drama")]
            )
            viewModel.recordViewedShow(show, using: recentStore)
        }

        let latestSelection = makeShow(
            id: 9,
            name: "SHOW9",
            genres: [Genre(id: 18, name: "Drama")]
        )
        viewModel.recordViewedShow(latestSelection, using: recentStore)

        viewModel.loadRecentShows(from: recentStore)

        #expect(viewModel.recentShows.count == 8)
        #expect(viewModel.recentShows.first?.id == 9)
        #expect(viewModel.recentShows.first?.name == "SHOW9")
        #expect(viewModel.recentShows.contains(where: { $0.id == 2 }))
        #expect(!viewModel.recentShows.contains(where: { $0.id == 1 }))
        #expect(Set(viewModel.recentShows.map(\.id)).count == viewModel.recentShows.count)

        viewModel.clearRecentShows(using: recentStore)
        #expect(viewModel.recentShows.isEmpty)
    }

    @Test("Incremental typing does not auto-save recents until a show is viewed", .timeLimit(.minutes(1)))
    @MainActor
    func incrementalTypingDoesNotAutoSaveRecents() async throws {
        let repository = MockSearchRepository(
            resultsByQuery: [
                "br": [makeShow(id: 1, name: "Breaking Bad", genres: [Genre(id: 18, name: "Drama")])],
                "bre": [makeShow(id: 1, name: "Breaking Bad", genres: [Genre(id: 18, name: "Drama")])],
                "break": [makeShow(id: 1, name: "Breaking Bad", genres: [Genre(id: 18, name: "Drama")])]
            ]
        )
        let sleeper = ManualSleeper()
        let viewModel = SearchViewModel(legacyDebounceMilliseconds: 1, sleeper: sleeper.sleep)
        let recentStore = MockRecentSearchStore()

        for (index, query) in ["br", "bre", "break"].enumerated() {
            viewModel.query = query
            viewModel.handleQueryChange(using: repository, recentSearchStore: recentStore)
            await sleeper.waitForRequests(index + 1)
            await sleeper.releaseAll()
            await viewModel.pendingSearch?.value
        }

        viewModel.loadRecentShows(from: recentStore)
        #expect(viewModel.recentShows.isEmpty)

        let selectedShow = try #require(viewModel.displayedResults.first)
        viewModel.recordViewedShow(selectedShow, using: recentStore)
        #expect(viewModel.recentShows.map(\.name) == ["Breaking Bad"])
    }

    private func makeShow(
        id: Int,
        name: String,
        rating: Double = 8.0,
        votes: Int = 100,
        genres: [Genre]
    ) -> Show {
        Show(
            id: id,
            name: name,
            posterPath: nil,
            overview: "Overview for \(name)",
            genres: genres,
            status: .ended,
            lastAirDate: nil,
            nextEpisodeAirDate: nil,
            airedEpisodeCount: 10,
            voteAverage: rating,
            voteCount: votes
        )
    }

    private actor MockSearchRepository: ShowRepository {
        let resultsByQuery: [String: [Show]]
        /// Holds a query's request until the test releases its gate. A
        /// cancelled request ends at once, as it would with a real sleep.
        let gatesByQuery: [String: ManualSleeper]
        let defaultResult: [Show]
        var queries: [String] = []

        init(
            resultsByQuery: [String: [Show]],
            gatesByQuery: [String: ManualSleeper] = [:],
            defaultResult: [Show] = []
        ) {
            self.resultsByQuery = resultsByQuery
            self.gatesByQuery = gatesByQuery
            self.defaultResult = defaultResult
        }

        func trendingShows() async throws -> [Show] {
            []
        }

        func popularShows() async throws -> [Show] {
            []
        }

        func searchShows(query: String) async throws -> [Show] {
            queries.append(query)

            if let gate = gatesByQuery[query] {
                try await gate.sleep(nanoseconds: 0)
            }

            return resultsByQuery[query] ?? defaultResult
        }

        func showDetail(showID _: Int) async throws -> Show {
            throw MockError.unimplemented
        }

        func watchProviders(showID _: Int) async throws -> [WatchProvider] {
            []
        }

        func clearCache() async {}

        func searchedQueries() -> [String] {
            queries
        }
    }

    private enum MockError: Error {
        case unimplemented
    }

    @MainActor
    private final class MockRecentSearchStore: RecentSearchPersisting {
        private struct Entry {
            var show: Show
            var updatedAt: Date
        }

        private var entries: [Entry] = []
        private let maxEntries = 8

        func recentShows() -> [Show] {
            entries
                .sorted { $0.updatedAt > $1.updatedAt }
                .map(\.show)
        }

        func record(show: Show) {
            if let existingIndex = entries.firstIndex(where: { $0.show.id == show.id }) {
                entries[existingIndex].show = show
                entries[existingIndex].updatedAt = .now
            } else {
                entries.append(
                    Entry(
                        show: show,
                        updatedAt: .now
                    )
                )
            }

            entries.sort { $0.updatedAt > $1.updatedAt }
            if entries.count > maxEntries {
                entries.removeLast(entries.count - maxEntries)
            }
        }

        func clearAll() {
            entries.removeAll()
        }
    }
}

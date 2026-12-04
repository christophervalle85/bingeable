import Foundation
import Combine

@MainActor
final class SearchViewModel: ObservableObject {
    @Published var query = ""
    @Published private(set) var displayedResults: [Show] = []
    @Published private(set) var totalResultCount = 0
    @Published var isSearching = false
    @Published var errorMessage: String?
    @Published private(set) var recentShows: [Show] = []
    @Published private var catalogReadinessDate: Date

    struct ResultReadiness {
        let label: String
        let hasFullSeasons: Bool
    }

    private let minimumQueryLength: Int
    private let debounceNanoseconds: UInt64
    private let sleeper: @Sendable (UInt64) async throws -> Void
    private let now: () -> Date

    private var rawResults: [Show] = []
    private var catalogCardsByID: [Int: DiscoverCatalogCard] = [:]
    private var searchTask: Task<Void, Never>?
    private var searchRequestSequence = 0

    init(
        minimumQueryLength: Int = 1,
        debounceMilliseconds: UInt64 = 350,
        sleeper: @escaping @Sendable (UInt64) async throws -> Void = { nanoseconds in
            try await Task.sleep(nanoseconds: nanoseconds)
        },
        now: @escaping () -> Date = { .now }
    ) {
        self.minimumQueryLength = minimumQueryLength
        self.debounceNanoseconds = debounceMilliseconds * 1_000_000
        self.sleeper = sleeper
        self.now = now
        catalogReadinessDate = now()
    }

    deinit {
        searchTask?.cancel()
    }

    var trimmedQuery: String {
        normalizeQuery(query)
    }

    var isQueryEmpty: Bool {
        trimmedQuery.isEmpty
    }

    var shouldShowRecents: Bool {
        isQueryEmpty && !recentShows.isEmpty
    }

    var shouldShowInitialPrompt: Bool {
        isQueryEmpty && recentShows.isEmpty
    }

    var shouldShowNoResultsState: Bool {
        !isSearching && errorMessage == nil && !isQueryEmpty && rawResults.isEmpty
    }

    func loadRecentShows(from store: any RecentSearchPersisting) {
        recentShows = store.recentShows()
    }

    func clearRecentShows(using store: any RecentSearchPersisting) {
        store.clearAll()
        loadRecentShows(from: store)
    }

    func recordViewedShow(_ show: Show, using store: any RecentSearchPersisting) {
        store.record(show: show)
        loadRecentShows(from: store)
    }

    var catalogReadinessDeadlines: Set<Date> {
        Set(catalogCardsByID.values.compactMap(\.expiresAt))
    }

    func reevaluateCatalogReadiness() {
        if !catalogCardsByID.isEmpty {
            catalogReadinessDate = now()
        }
    }

    func readiness(for showID: Int) -> ResultReadiness? {
        guard !isQueryEmpty, let card = catalogCardsByID[showID] else { return nil }
        let date = max(catalogReadinessDate, now())
        return ResultReadiness(
            label: card.readinessLabel(asOf: date) ?? String(localized: "Readiness unconfirmed"),
            hasFullSeasons: !card.verifiedSeasons(asOf: date).isEmpty
        )
    }

    func handleQueryChange(
        using repository: any ShowRepository,
        catalogRepository: (any SearchCatalogServing)? = nil,
        recentSearchStore: any RecentSearchPersisting,
        debounce: Bool = true
    ) {
        let trimmed = trimmedQuery

        searchTask?.cancel()
        searchRequestSequence += 1
        let requestSequence = searchRequestSequence
        errorMessage = nil
        catalogCardsByID.removeAll()

        guard !trimmed.isEmpty else {
            isSearching = false
            applySearchResults([])
            loadRecentShows(from: recentSearchStore)
            return
        }

        guard trimmed.count >= minimumQueryLength else {
            isSearching = false
            applySearchResults([])
            loadRecentShows(from: recentSearchStore)
            return
        }

        isSearching = true
        let debounceNanoseconds = self.debounceNanoseconds
        let sleeper = self.sleeper

        searchTask = Task { [weak self] in
            do {
                if debounce {
                    try await sleeper(debounceNanoseconds)
                }

                try Task.checkCancellation()
                let cards: [DiscoverCatalogCard]?
                let fetched: [Show]
                if let catalogRepository {
                    let matches = try await catalogRepository.search(query: trimmed)
                    cards = matches
                    fetched = matches.map(\.show)
                } else {
                    cards = nil
                    fetched = try await repository.searchShows(query: trimmed)
                }
                try Task.checkCancellation()

                guard let self, requestSequence == searchRequestSequence else { return }
                applySearchResults(fetched, catalogCards: cards)
                isSearching = false
            } catch is CancellationError {
                guard let self, requestSequence == searchRequestSequence else { return }
                isSearching = false
            } catch {
                guard let self, requestSequence == searchRequestSequence else { return }
                errorMessage = error.localizedDescription
                isSearching = false
            }
        }
    }

    private func applySearchResults(_ results: [Show], catalogCards: [DiscoverCatalogCard]? = nil) {
        rawResults = results
        totalResultCount = results.count
        if let catalogCards {
            catalogCardsByID = Dictionary(catalogCards.map { ($0.show.id, $0) }, uniquingKeysWith: { first, _ in first })
            catalogReadinessDate = now()
        }

        if isSingleCharacterQuery {
            displayedResults = filteredSingleCharacterResults(from: results).sorted(by: singleCharacterRelevanceComparator)
        } else {
            displayedResults = results
        }
    }

    private func normalizeQuery(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var normalizedQueryForMatching: String {
        trimmedQuery
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .lowercased()
    }

    private var isSingleCharacterQuery: Bool {
        normalizedQueryForMatching.count == 1
    }

    private func filteredSingleCharacterResults(from shows: [Show]) -> [Show] {
        let tokenPrefixMatches = shows.filter { singleCharacterPrefixRank(for: $0.name) < 2 }
        return tokenPrefixMatches.isEmpty ? shows : tokenPrefixMatches
    }

    private func singleCharacterRelevanceComparator(lhs: Show, rhs: Show) -> Bool {
        let lhsRank = singleCharacterPrefixRank(for: lhs.name)
        let rhsRank = singleCharacterPrefixRank(for: rhs.name)
        if lhsRank != rhsRank {
            return lhsRank < rhsRank
        }

        let lhsVotes = lhs.voteCount ?? 0
        let rhsVotes = rhs.voteCount ?? 0
        if lhsVotes != rhsVotes {
            return lhsVotes > rhsVotes
        }

        let lhsRating = lhs.voteAverage ?? 0
        let rhsRating = rhs.voteAverage ?? 0
        if lhsRating != rhsRating {
            return lhsRating > rhsRating
        }

        return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
    }

    private func singleCharacterPrefixRank(for name: String) -> Int {
        let normalizedName = name
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .lowercased()
        let query = normalizedQueryForMatching

        if normalizedName.hasPrefix(query) {
            return 0
        }

        let tokenStarts = normalizedName
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .contains(where: { $0.hasPrefix(query) })
        if tokenStarts {
            return 1
        }

        return 2
    }
}

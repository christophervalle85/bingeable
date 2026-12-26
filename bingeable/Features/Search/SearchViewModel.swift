import Foundation
import Combine

/// What started a search. Typing is debounced and needs a longer query on the
/// catalog path; Return (`submit`) and Retry search at once.
enum SearchTrigger { case typing, submit, retry }

/// A short message shown above the results. The results stay on screen under it.
enum SearchNotice: Equatable {
    /// The query is too short to search while typing.
    case keepTyping
    /// The server refused with 429. Uncached queries send nothing until `until`.
    case limited(until: Date)
    case unavailable
    case offline
    case invalidQuery
    case invalidResponse
    case notConfigured
}

@MainActor
final class SearchViewModel: ObservableObject {
    @Published var query = ""
    @Published private(set) var displayedResults: [Show] = []
    @Published private(set) var totalResultCount = 0
    @Published var isSearching = false
    @Published private(set) var notice: SearchNotice?
    /// The normalized key of `displayedResults`, or nil when nothing was searched.
    @Published private(set) var resultsQuery: String?
    @Published private(set) var recentShows: [Show] = []
    @Published private var catalogReadinessDate: Date
    /// Errors from the legacy `ShowRepository` path, shown as they are.
    @Published private var legacyErrorMessage: String?
    /// Whether the last query went to the catalog. The legacy path keeps main's layout.
    @Published private(set) var isCatalogPath = false

    private let minimumQueryLength: Int
    private let catalogTypingMinimumLength: Int
    private let debounceNanoseconds: UInt64
    private let legacyDebounceNanoseconds: UInt64
    private let sleeper: @Sendable (UInt64) async throws -> Void
    private let now: () -> Date
    private let resultCache: SearchResultCache

    private var rawResults: [Show] = []
    private var catalogCardsByID: [Int: DiscoverCatalogCard] = [:]
    private var searchTask: Task<Void, Never>?
    private var searchRequestSequence = 0
    /// The catalog key of `searchTask`, whose search it is and whether it is still in its debounce.
    private var inFlight: (key: String, scopeID: String?, debouncing: Bool)?
    /// After a 429, uncached catalog searches wait until this time.
    private var cooldownUntil: Date?

    /// - Parameters:
    ///   - minimumQueryLength: Legacy path only, unchanged.
    ///   - catalogTypingMinimumLength: Graphemes needed to search while typing on the
    ///     catalog path. Return and Retry need 1.
    ///   - debounceMilliseconds: Catalog path typing debounce.
    ///   - legacyDebounceMilliseconds: Legacy path debounce, kept at its old value.
    ///   - resultCache: nil creates one that uses `now`.
    init(
        minimumQueryLength: Int = 1,
        catalogTypingMinimumLength: Int = 2,
        debounceMilliseconds: UInt64 = 500,
        legacyDebounceMilliseconds: UInt64 = 350,
        sleeper: @escaping @Sendable (UInt64) async throws -> Void = { nanoseconds in
            try await Task.sleep(nanoseconds: nanoseconds)
        },
        now: @escaping () -> Date = { .now },
        resultCache: SearchResultCache? = nil
    ) {
        self.minimumQueryLength = minimumQueryLength
        self.catalogTypingMinimumLength = catalogTypingMinimumLength
        self.debounceNanoseconds = debounceMilliseconds * 1_000_000
        self.legacyDebounceNanoseconds = legacyDebounceMilliseconds * 1_000_000
        self.sleeper = sleeper
        self.now = now
        self.resultCache = resultCache ?? SearchResultCache(now: now)
        catalogReadinessDate = now()
    }

    deinit {
        searchTask?.cancel()
    }

    /// The search task that is debouncing or waiting for a response, if any.
    /// Tests await `pendingSearch?.value` to let it finish.
    var pendingSearch: Task<Void, Never>? { searchTask }

    var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The catalog cache and dedupe key: NFC, trimmed, whitespace runs collapsed to one
    /// space, then lowercased with `en_US`. Mirrors `searchCatalog`'s own normalization.
    nonisolated static func normalizedKey(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .lowercased(with: Locale(identifier: "en_US"))
    }

    var currentKey: String {
        Self.normalizedKey(query)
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
        guard isCatalogPath else {
            return !isSearching && errorMessage == nil && !isQueryEmpty && rawResults.isEmpty
        }
        return notice == nil && !isSearching && resultsQuery == currentKey && rawResults.isEmpty
    }

    /// Whether the results area is shown. On the catalog path it stays under notices and
    /// while loading. On the legacy path, as before, the spinner or the error replaces it.
    var showsResults: Bool {
        isCatalogPath || (!isSearching && errorMessage == nil)
    }

    /// The error line for the current notice. Nil for `keepTyping`, which is a hint.
    var errorMessage: String? {
        switch notice {
        case nil: legacyErrorMessage
        case .keepTyping: nil
        case .limited: SearchCatalogError.rateLimited(retryAfterSeconds: nil).errorDescription
        case .unavailable: SearchCatalogError.unavailable.errorDescription
        case .offline: SearchCatalogError.offline.errorDescription
        case .invalidQuery: SearchCatalogError.invalidQuery.errorDescription
        case .invalidResponse: SearchCatalogError.invalidResponse.errorDescription
        case .notConfigured: SearchCatalogError.notConfigured.errorDescription
        }
    }

    /// The second line of the Limited notice.
    var limitedDetailMessage: String? {
        guard case .limited = notice else { return nil }
        if let resultsQuery, !displayedResults.isEmpty {
            return String(localized: "Showing results for “\(resultsQuery)”.")
        }
        return String(localized: "Try again in a moment.")
    }

    /// True while a 429 cooldown is running. Retry is disabled until it ends.
    var isCoolingDown: Bool {
        guard let cooldownUntil else { return false }
        return now() < cooldownUntil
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

    func readiness(for showID: Int) -> DiscoverCatalogCard.ReadinessFact? {
        guard !isQueryEmpty, let card = catalogCardsByID[showID] else { return nil }
        return card.readinessFact(asOf: max(catalogReadinessDate, now())) ?? .unconfirmed
    }

    func handleQueryChange(
        using repository: any ShowRepository,
        catalogRepository: (any SearchCatalogServing)? = nil,
        recentSearchStore: any RecentSearchPersisting,
        trigger: SearchTrigger = .typing
    ) {
        isCatalogPath = catalogRepository != nil
        if let catalogRepository {
            handleCatalogQuery(trigger: trigger, catalogRepository: catalogRepository, recentSearchStore: recentSearchStore)
        } else {
            handleLegacyQuery(trigger: trigger, repository: repository, recentSearchStore: recentSearchStore)
        }
    }

    // MARK: Catalog path

    private func handleCatalogQuery(
        trigger: SearchTrigger,
        catalogRepository: any SearchCatalogServing,
        recentSearchStore: any RecentSearchPersisting
    ) {
        let key = currentKey

        guard !key.isEmpty else {
            cancelPendingSearch()
            clearResults()
            notice = nil
            loadRecentShows(from: recentSearchStore)
            return
        }

        let minimumLength = trigger == .typing ? catalogTypingMinimumLength : 1
        guard key.count >= minimumLength else {
            cancelPendingSearch()
            clearResults()
            notice = .keepTyping
            return
        }

        if let cards = resultCache.cards(for: key) {
            cancelPendingSearch()
            applyCatalogResults(cards, key: key)
            notice = nil
            return
        }

        // Someone else's request may end without being sent, so it doesn't stand in for this one.
        if let inFlight, inFlight.key == key, inFlight.scopeID == catalogRepository.scopeID {
            // Return during the debounce sends at once; otherwise keep the request.
            guard trigger == .submit, inFlight.debouncing else { return }
        } else if notice == nil, resultsQuery == key {
            // The results on screen already answer this query.
            cancelPendingSearch()
            return
        }

        if let cooldownUntil, now() < cooldownUntil {
            cancelPendingSearch()
            notice = .limited(until: cooldownUntil)
            return
        }

        startCatalogSearch(key: key, debounce: trigger == .typing, catalogRepository: catalogRepository)
    }

    private func startCatalogSearch(key: String, debounce: Bool, catalogRepository: any SearchCatalogServing) {
        cancelPendingSearch()
        searchRequestSequence += 1
        let requestSequence = searchRequestSequence
        notice = nil
        isSearching = true
        inFlight = (key, catalogRepository.scopeID, debounce)
        let debounceNanoseconds = self.debounceNanoseconds
        let sleeper = self.sleeper

        searchTask = Task { [weak self] in
            do {
                if debounce {
                    try await sleeper(debounceNanoseconds)
                    try Task.checkCancellation()
                    guard let self, requestSequence == searchRequestSequence else { return }
                    // A superseded request's 429 may have started a cooldown meanwhile.
                    if let cooldownUntil, now() < cooldownUntil {
                        notice = .limited(until: cooldownUntil)
                        finishSearch()
                        return
                    }
                    inFlight = (key, catalogRepository.scopeID, false)
                }
                let cards = try await catalogRepository.search(query: key)
                guard let self else { return }
                // A 200 is worth keeping even if a newer query replaced this one.
                resultCache.store(cards, for: key)
                try Task.checkCancellation()
                guard requestSequence == searchRequestSequence else { return }
                applyCatalogResults(cards, key: key)
                notice = nil
                finishSearch()
            } catch is CancellationError {
                guard let self, requestSequence == searchRequestSequence else { return }
                finishSearch()
            } catch {
                guard let self else { return }
                // The server's limit applies even when a newer query replaced this one.
                if case let .rateLimited(retryAfterSeconds)? = error as? SearchCatalogError {
                    startCooldown(retryAfterSeconds: retryAfterSeconds)
                }
                guard requestSequence == searchRequestSequence else { return }
                notice = catalogNotice(for: error)
                finishSearch()
            }
        }
    }

    private func catalogNotice(for error: any Error) -> SearchNotice {
        switch error as? SearchCatalogError {
        case .rateLimited:
            return .limited(until: cooldownUntil ?? now())
        case .offline: return .offline
        case .invalidQuery: return .invalidQuery
        case .invalidResponse: return .invalidResponse
        case .notConfigured: return .notConfigured
        case .unavailable, nil: return .unavailable
        }
    }

    /// `Retry-After` clamped to 1…300 seconds, 10 when absent. Never shortens a cooldown.
    private func startCooldown(retryAfterSeconds: Int?) {
        let seconds = min(max(retryAfterSeconds ?? 10, 1), 300)
        let until = now().addingTimeInterval(TimeInterval(seconds))
        cooldownUntil = max(cooldownUntil ?? until, until)
    }

    private func applyCatalogResults(_ cards: [DiscoverCatalogCard], key: String) {
        applySearchResults(cards.map(\.show), catalogCards: cards)
        resultsQuery = key
    }

    private func clearResults() {
        catalogCardsByID.removeAll()
        applySearchResults([])
        resultsQuery = nil
    }

    private func cancelPendingSearch() {
        searchTask?.cancel()
        searchTask = nil
        inFlight = nil
        searchRequestSequence += 1
        isSearching = false
    }

    private func finishSearch() {
        searchTask = nil
        inFlight = nil
        isSearching = false
    }

    // MARK: Legacy path (behavior as on main; the view hides results while loading or failed)

    private func handleLegacyQuery(
        trigger: SearchTrigger,
        repository: any ShowRepository,
        recentSearchStore: any RecentSearchPersisting
    ) {
        // Return only dismissed the keyboard on this path; typing already searched.
        guard trigger != .submit else { return }
        let trimmed = trimmedQuery

        cancelPendingSearch()
        let requestSequence = searchRequestSequence
        legacyErrorMessage = nil
        notice = nil
        catalogCardsByID.removeAll()

        guard !trimmed.isEmpty, trimmed.count >= minimumQueryLength else {
            applySearchResults([])
            resultsQuery = nil
            loadRecentShows(from: recentSearchStore)
            return
        }

        isSearching = true
        let debounce = trigger == .typing
        let debounceNanoseconds = self.legacyDebounceNanoseconds
        let sleeper = self.sleeper
        let key = Self.normalizedKey(trimmed)

        searchTask = Task { [weak self] in
            do {
                if debounce {
                    try await sleeper(debounceNanoseconds)
                }

                try Task.checkCancellation()
                let fetched = try await repository.searchShows(query: trimmed)
                try Task.checkCancellation()

                guard let self, requestSequence == searchRequestSequence else { return }
                applySearchResults(fetched)
                resultsQuery = key
                finishSearch()
            } catch is CancellationError {
                guard let self, requestSequence == searchRequestSequence else { return }
                finishSearch()
            } catch {
                guard let self, requestSequence == searchRequestSequence else { return }
                legacyErrorMessage = error.localizedDescription
                finishSearch()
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

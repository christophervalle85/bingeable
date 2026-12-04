import Foundation
import Combine

@MainActor
final class DiscoverViewModel: ObservableObject {
    enum DiscoverActiveSection: String, CaseIterable, Identifiable {
        case trending
        case popular

        var id: String { rawValue }

        var title: String {
            switch self {
            case .trending:
                return "Trending"
            case .popular:
                return "Popular"
            }
        }

        var subtitle: String {
            switch self {
            case .trending:
                return "What everyone is watching right now"
            case .popular:
                return "Series with momentum this week"
            }
        }
    }

    enum DiscoverSortMode: String, CaseIterable, Identifiable {
        case apiOrder
        case alphabetical

        var id: String { rawValue }

        var title: String {
            switch self {
            case .apiOrder:
                return "Default"
            case .alphabetical:
                return "A to Z"
            }
        }

        var shortTitle: String {
            switch self {
            case .apiOrder:
                return "Default"
            case .alphabetical:
                return "A-Z"
            }
        }
    }

    struct DiscoverCategorySection: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let shows: [Show]
        let emptyMessage: String
    }

    @Published var trending: [Show] = []
    @Published var popular: [Show] = []
    @Published var isLoading = false
    @Published var readyToBingeOnly = false
    @Published var inLibraryOnly = false
    @Published var sortMode: DiscoverSortMode = .apiOrder
    @Published var activeSection: DiscoverActiveSection = .trending
    @Published private(set) var isHydratingDetails = false
    @Published var errorMessage: String?
    @Published private(set) var completedSeasons: [Int: Set<Int>] = [:]
    @Published private(set) var cachedDiscoverPage: CachedDiscoverPage?
    @Published private var catalogPathIsOffline: Bool?
    @Published private var catalogEvaluatedAt: Date

    private let now: () -> Date
    private let catalogCheckInterval: TimeInterval = 6 * 60 * 60
    private var usesPublishedCatalog = false
    private var catalogRetryAt: Date?
    private var refreshReportedOffline = false
    private var catalogRefreshTask: Task<Void, Never>?

    private var hasLoaded = false
    private var incompleteHydrationIDs = Set<Int>()
    private var enrichedShowsByID: [Int: Show] = [:]
    private var detailHydrationTask: Task<Void, Never>?
    private var hydrationGeneration = 0

    init(now: @escaping () -> Date = { .now }) {
        self.now = now
        catalogEvaluatedAt = now()
    }

    var catalogShows: [Show] {
        usesPublishedCatalog ? cachedDiscoverPage?.page.cards.map(\.show) ?? [] : allResolvedUniqueShows
    }

    var guideCatalog: DiscoverGuideCatalog {
        if usesPublishedCatalog {
            return DiscoverGuideCatalog(
                publishedCards: cachedDiscoverPage?.page.cards ?? [],
                asOf: max(catalogEvaluatedAt, now())
            )
        }
        return DiscoverGuideCatalog(shows: catalogShows, completedSeasons: completedSeasons)
    }

    var catalogIsOffline: Bool {
        catalogPathIsOffline ?? refreshReportedOffline
    }

    var showsOfflineCatalogStatus: Bool {
        cachedDiscoverPage != nil && catalogIsOffline && errorMessage == nil
    }

    func updateCatalogNetworkPath(isOffline: Bool?) {
        guard catalogPathIsOffline != isOffline else { return }
        catalogPathIsOffline = isOffline
    }

    var catalogDeadlines: Set<Date> {
        var deadlines = Set(cachedDiscoverPage?.page.cards.compactMap(\.expiresAt) ?? [])
        if let catalogCheckDeadline {
            deadlines.insert(catalogCheckDeadline)
        }
        return deadlines
    }

    private var catalogCheckDeadline: Date? {
        catalogRetryAt ?? cachedDiscoverPage?.lastCheckedAt.addingTimeInterval(catalogCheckInterval)
    }

    var visibleTrending: [Show] {
        processed(resolvedTrending, inLibraryIDs: [])
    }

    var visiblePopular: [Show] {
        processed(resolvedPopular, inLibraryIDs: [])
    }

    var readyToBingeShows: [Show] {
        let catalog = guideCatalog
        return catalog.shows.filter { !catalog.verifiedSeasons(for: $0).isEmpty }
    }

    var readySoonShows: [Show] {
        allResolvedUniqueShows
            .filter(isReadySoon)
            .sorted { lhs, rhs in
                switch (lhs.nextEpisodeAirDate, rhs.nextEpisodeAirDate) {
                case let (left?, right?):
                    return left < right
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                default:
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                }
            }
    }

    var heroShows: [Show] {
        let prioritized = readyToBingeShows + readySoonShows + resolvedTrending + resolvedPopular
        return Array(uniqueShowsPreservingOrder(prioritized).prefix(8))
    }

    var heroShow: Show? {
        heroShows.first
    }

    var categorySections: [DiscoverCategorySection] {
        [
            DiscoverCategorySection(
                id: "trending",
                title: "Trending",
                subtitle: "What everyone is watching right now",
                shows: resolvedTrending,
                emptyMessage: "No trending shows available right now."
            ),
            DiscoverCategorySection(
                id: "popular",
                title: "Popular",
                subtitle: "Series with momentum this week",
                shows: resolvedPopular,
                emptyMessage: "No popular shows available right now."
            ),
            DiscoverCategorySection(
                id: "ready",
                title: "Ready to Binge",
                subtitle: "Shows that are ready to watch now",
                shows: readyToBingeShows,
                emptyMessage: isHydratingDetails ? "Checking what's ready right now..." : "No shows are ready to binge yet."
            ),
            DiscoverCategorySection(
                id: "soon",
                title: "Upcoming episodes",
                subtitle: "Shows with an announced upcoming episode",
                shows: readySoonShows,
                emptyMessage: isHydratingDetails ? "Checking announced air dates…" : "No upcoming episodes have been confirmed."
            )
        ]
    }

    func loadCatalog(using repository: any DiscoverCatalogServing, force: Bool = false) async {
        usesPublishedCatalog = true
        catalogEvaluatedAt = now()
        if let catalogRefreshTask {
            await catalogRefreshTask.value
            return
        }
        if cachedDiscoverPage == nil {
            cachedDiscoverPage = repository.cachedPage()
        }
        if !force, let catalogCheckDeadline, catalogEvaluatedAt < catalogCheckDeadline {
            return
        }

        isLoading = true
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                isLoading = false
                catalogRefreshTask = nil
            }

            do {
                cachedDiscoverPage = try await repository.refreshPage()
                catalogEvaluatedAt = now()
                catalogRetryAt = nil
                refreshReportedOffline = false
                errorMessage = nil
            } catch {
                catalogEvaluatedAt = now()
                catalogRetryAt = catalogEvaluatedAt.addingTimeInterval(catalogCheckInterval)
                let failure = error as NSError
                refreshReportedOffline = failure.domain == NSURLErrorDomain
                    && failure.code == NSURLErrorNotConnectedToInternet
                errorMessage = error.localizedDescription
            }
        }
        catalogRefreshTask = task
        await task.value
    }

    func catalogDeadlineReached(using repository: any DiscoverCatalogServing) async {
        catalogEvaluatedAt = now()
        // Expiring verdicts redraw locally; only a due page check needs the server.
        if let catalogCheckDeadline, catalogEvaluatedAt >= catalogCheckDeadline {
            await loadCatalog(using: repository)
        }
    }

    func load(using repository: ShowRepository, force: Bool = false) async {
        if !hasLoaded || force {
            await refresh(using: repository)
            await detailHydrationTask?.value
            return
        }
        let expired = Set(enrichedShowsByID.values.compactMap { show -> Int? in
            guard let expiry = WatchGuideRelease.evidenceExpiry(show), expiry <= .now else { return nil }
            return show.id
        })
        if !expired.isDisjoint(with: completedSeasons.keys) {
            completedSeasons = completedSeasons.filter { !expired.contains($0.key) }
        }
        if isHydratingDetails {
            await detailHydrationTask?.value
            guard !expired.isEmpty, !Task.isCancelled else { return }
        }
        if !isLoading, !isHydratingDetails {
            let ids = uniqueIDs(from: trending + popular).prefix(24).filter { id in
                guard let show = enrichedShowsByID[id] else { return true }
                return incompleteHydrationIDs.contains(id) || !WatchGuideRelease.hasFreshEvidence(show)
            }
            startHydratingDetails(using: repository, generation: hydrationGeneration, ids: ids)
        }
        await detailHydrationTask?.value
    }

    func refresh(using repository: ShowRepository) async {
        isLoading = true
        errorMessage = nil
        detailHydrationTask?.cancel()
        hydrationGeneration += 1
        let generation = hydrationGeneration
        isHydratingDetails = false
        completedSeasons.removeAll()

        do {
            async let trendingTask = repository.trendingShows()
            async let popularTask = repository.popularShows()
            let (trending, popular) = try await (trendingTask, popularTask)

            guard generation == hydrationGeneration else { return }
            self.trending = trending
            self.popular = popular
            self.pruneEnrichedShowsToCurrentIDs()
            hasLoaded = true

            incompleteHydrationIDs.removeAll()
            startHydratingDetails(using: repository, generation: generation, ids: Array(uniqueIDs(from: trending + popular).prefix(24)))
        } catch {
            guard generation == hydrationGeneration else { return }
            if !Task.isCancelled {
                errorMessage = error.localizedDescription
            }
        }

        isLoading = false
    }

    func visibleShows(inLibraryIDs: Set<Int>) -> [Show] {
        processed(shows(for: activeSection), inLibraryIDs: inLibraryIDs)
    }

    func shows(for section: DiscoverActiveSection) -> [Show] {
        switch section {
        case .trending:
            return resolvedTrending
        case .popular:
            return resolvedPopular
        }
    }

    private var resolvedTrending: [Show] {
        resolve(trending)
    }

    private var resolvedPopular: [Show] {
        resolve(popular)
    }

    private var allResolvedUniqueShows: [Show] {
        uniqueShowsPreservingOrder(resolve(trending + popular))
    }

    private func processed(_ shows: [Show], inLibraryIDs: Set<Int>) -> [Show] {
        var result = shows

        if readyToBingeOnly {
            let catalog = guideCatalog
            result = result.filter { !catalog.verifiedSeasons(for: $0).isEmpty }
        }

        if inLibraryOnly {
            result = result.filter { inLibraryIDs.contains($0.id) }
        }

        if sortMode == .alphabetical {
            result.sort {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        }

        return result
    }

    private func resolve(_ shows: [Show]) -> [Show] {
        shows.map { enrichedShowsByID[$0.id] ?? $0 }
    }

    private func isReadySoon(_ show: Show) -> Bool {
        guard let nextEpisodeAirDate = show.nextEpisodeAirDate else {
            return false
        }

        let calendar = Calendar.current
        let startOfToday = calendar.startOfDay(for: .now)
        let startOfNextEpisodeDay = calendar.startOfDay(for: nextEpisodeAirDate)
        let daysUntil = calendar.dateComponents([.day], from: startOfToday, to: startOfNextEpisodeDay).day ?? Int.max
        return daysUntil >= 0 && daysUntil <= 28
    }

    private func uniqueShowsPreservingOrder(_ shows: [Show]) -> [Show] {
        var seen = Set<Int>()
        return shows.filter { seen.insert($0.id).inserted }
    }

    private func startHydratingDetails(using repository: ShowRepository, generation: Int, ids: [Int]) {
        guard !AppConfiguration.isRunningInPreviewHost || AppConfiguration.discoverPreviewDetailHydrationEnabled else {
            isHydratingDetails = false
            return
        }

        guard !ids.isEmpty else {
            isHydratingDetails = false
            return
        }

        isHydratingDetails = true
        detailHydrationTask = Task { [weak self] in
            await self?.hydrateDetails(ids: ids, using: repository, generation: generation)
        }
    }

    private func hydrateDetails(ids: [Int], using repository: ShowRepository, generation: Int) async {
        await withTaskGroup(of: (Int, Show?, WatchGuideRelease.SeasonVerification).self) { group in
            var pendingIDs = ids.makeIterator()

            func enqueue(_ id: Int) {
                group.addTask {
                    let show = try? await repository.showDetail(showID: id)
                    let completed = if let show {
                        await WatchGuideRelease.verifySeasons(for: show, using: repository)
                    } else {
                        WatchGuideRelease.SeasonVerification(needsRetry: true)
                    }
                    return (id, show, completed)
                }
            }

            for _ in 0..<min(6, ids.count) {
                if let id = pendingIDs.next() { enqueue(id) }
            }

            while let (id, show, verification) = await group.next() {
                guard !Task.isCancelled, generation == hydrationGeneration else {
                    group.cancelAll()
                    break
                }

                if verification.needsRetry {
                    incompleteHydrationIDs.insert(id)
                } else {
                    incompleteHydrationIDs.remove(id)
                }
                if let show {
                    enrichedShowsByID[id] = show
                    completedSeasons[id] = verification.completed
                }
                if let id = pendingIDs.next() { enqueue(id) }
            }
        }

        if generation == hydrationGeneration {
            isHydratingDetails = false
        }
    }

    private func uniqueIDs(from shows: [Show]) -> [Int] {
        var seen = Set<Int>()
        var ids: [Int] = []

        for show in shows where seen.insert(show.id).inserted {
            ids.append(show.id)
        }

        return ids
    }

    private func pruneEnrichedShowsToCurrentIDs() {
        let currentIDs = Set((trending + popular).map(\.id))
        enrichedShowsByID = enrichedShowsByID.filter { currentIDs.contains($0.key) }
        completedSeasons = completedSeasons.filter { currentIDs.contains($0.key) }
    }
}

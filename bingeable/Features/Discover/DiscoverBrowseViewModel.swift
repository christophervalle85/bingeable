import Combine
import Foundation

@MainActor
final class DiscoverBrowseViewModel: ObservableObject {
    struct RowProgress {
        fileprivate var pages: [DiscoverBrowsePage] = []
        fileprivate var seenIDs: Set<Int> = []
        private(set) var isLoading = false
        private(set) var errorMessage: String?
        fileprivate var shouldRefreshManifest = false

        var nextPageIndex: Int { pages.count }

        fileprivate mutating func beginLoading() {
            isLoading = true
            errorMessage = nil
            shouldRefreshManifest = false
        }

        fileprivate mutating func finishLoading(error: Error? = nil) {
            isLoading = false
            errorMessage = error?.localizedDescription
            switch error as? DiscoverCatalogError {
            case .changedPage, .olderPage, .unpublished: shouldRefreshManifest = true
            default: shouldRefreshManifest = false
            }
        }

        fileprivate mutating func append(_ page: DiscoverBrowsePage) throws {
            let IDs = Set(page.cards.map(\.show.id))
            guard seenIDs.isDisjoint(with: IDs) else { throw DiscoverCatalogError.invalidPage }
            pages.append(page)
            seenIDs.formUnion(IDs)
        }
    }

    @Published private(set) var entry: CachedDiscoverBrowseManifest?
    @Published private(set) var fallsBackToLegacy = false
    @Published private(set) var errorMessage: String?
    @Published private var progress: [String: RowProgress] = [:]
    @Published private var evaluatedAt: Date
    @Published private var nextManifestCheck: Date?

    private(set) var generation = UUID()
    private let now: () -> Date
    private let manifestInterval: TimeInterval = 6 * 60 * 60
    private var manifestTask: Task<Void, Never>?

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
        evaluatedAt = now()
    }

    var hasCurrentLease: Bool {
        guard let manifest = entry?.manifest else { return false }
        let date = max(now(), evaluatedAt)
        return manifest.publishedAt <= date && date < manifest.expiresAt
    }

    var deadlines: Set<Date> {
        var values = Set<Date>()
        if let nextManifestCheck { values.insert(nextManifestCheck) }
        if let manifest = entry?.manifest {
            values.insert(manifest.expiresAt)
            values.formUnion(manifest.featured.compactMap(\.expiresAt))
        }
        for row in progress.values {
            for page in row.pages { values.formUnion(page.cards.compactMap(\.expiresAt)) }
        }
        return values
    }

    func rowProgress(_ id: String) -> RowProgress { progress[id] ?? RowProgress() }

    func shouldShow(_ row: DiscoverBrowseManifest.Row) -> Bool {
        guard row.isReady else { return true }
        guard hasCurrentLease else { return false }
        return rowProgress(row.id).nextPageIndex < row.pages.count || !cards(in: row).isEmpty
    }

    func cards(in row: DiscoverBrowseManifest.Row) -> [DiscoverCatalogCard] {
        let cards = rowProgress(row.id).pages.flatMap(\.cards)
        guard row.isReady else { return cards }
        guard hasCurrentLease else { return [] }
        let date = max(now(), evaluatedAt)
        return cards.filter { $0.verifiedSeasons(asOf: date).contains(1) }
    }

    func fact(for card: DiscoverCatalogCard) -> DiscoverCatalogCard.ReadinessFact? {
        guard hasCurrentLease else { return nil }
        return card.readinessFact(asOf: max(now(), evaluatedAt))
    }

    func loadManifest(using repository: any DiscoverBrowseServing, force: Bool = false) async {
        evaluatedAt = now()
        if let manifestTask {
            await manifestTask.value
            return
        }
        if entry == nil, !fallsBackToLegacy, let cached = repository.cachedManifest() {
            adopt(cached)
            nextManifestCheck = cached.lastCheckedAt.addingTimeInterval(manifestInterval)
        }
        if !force, let nextManifestCheck, evaluatedAt < nextManifestCheck { return }

        let task = Task { [weak self] in
            guard let self else { return }
            defer { manifestTask = nil }
            do {
                let refreshed = try await repository.refreshManifest()
                adopt(refreshed)
                nextManifestCheck = refreshed.lastCheckedAt.addingTimeInterval(manifestInterval)
                errorMessage = nil
            } catch DiscoverCatalogError.unpublished {
                generation = UUID()
                entry = nil
                progress = [:]
                fallsBackToLegacy = true
                errorMessage = nil
                nextManifestCheck = now().addingTimeInterval(manifestInterval)
            } catch {
                errorMessage = error.localizedDescription
                nextManifestCheck = now().addingTimeInterval(manifestInterval)
            }
            evaluatedAt = now()
        }
        manifestTask = task
        await task.value
    }

    func deadlineReached(using repository: any DiscoverBrowseServing) async {
        evaluatedAt = now()
        if let nextManifestCheck, evaluatedAt >= nextManifestCheck { await loadManifest(using: repository) }
    }

    func loadNextPage(in id: String, using repository: any DiscoverBrowseServing, retry: Bool = false) async {
        if retry, rowProgress(id).shouldRefreshManifest {
            await loadManifest(using: repository, force: true)
        }
        guard let manifest = entry?.manifest, let row = manifest.rows.first(where: { $0.id == id }),
              !row.isReady || hasCurrentLease else { return }
        var state = rowProgress(id)
        let pageIndex = state.nextPageIndex
        guard row.pages.indices.contains(pageIndex), !state.isLoading, state.errorMessage == nil || retry else { return }

        let requestGeneration = generation
        state.beginLoading()
        progress[id] = state

        do {
            if let page = repository.cachedBrowsePage(for: row, index: pageIndex, publishedAt: manifest.publishedAt),
               state.seenIDs.isDisjoint(with: page.cards.map(\.show.id)) {
                try state.append(page)
            } else {
                let page = try await repository.fetchBrowsePage(for: row, index: pageIndex, publishedAt: manifest.publishedAt)
                guard requestGeneration == generation else { return }
                try state.append(page)
            }
            state.finishLoading()
        } catch {
            guard requestGeneration == generation else { return }
            state.finishLoading(error: error)
        }
        progress[id] = state
    }

    private func adopt(_ cached: CachedDiscoverBrowseManifest) {
        let manifest = cached.manifest
        if entry?.manifest.publishedAt != manifest.publishedAt || entry?.manifest.rows != manifest.rows {
            generation = UUID()
            // Keep only the validated prefix that still belongs to the active manifest.
            var retained: [String: RowProgress] = [:]
            for row in manifest.rows {
                var state = RowProgress()
                for (index, page) in rowProgress(row.id).pages.enumerated() {
                    guard page.matches(row: row, index: index, publishedAt: manifest.publishedAt),
                          (try? state.append(page)) != nil else { break }
                }
                if !state.pages.isEmpty { retained[row.id] = state }
            }
            progress = retained
        }
        entry = cached
        fallsBackToLegacy = false
    }
}

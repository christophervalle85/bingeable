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
            case .changedPage, .unpublished: shouldRefreshManifest = true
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
    private var manifestTask: Task<ManifestOutcome, Never>?
    private var wave = UUID()
    private var active = true
    private var visibleRows = Set<String>()
    private var pending = Set<String>()
    // Demand arriving before activation is a first read, not a replacement.
    private var pausedDemand: [String: Int] = [:]
    private var unreachableRows = Set<String>()
    private var indexUnreachable = false
    private var attempts = 0
    private var retrying = false
    private let delays: [TimeInterval] = [15, 60, 300]
    private let jitter: () -> TimeInterval
    @Published private var retryAt: Date?

    init(jitter: @escaping () -> TimeInterval = { .random(in: 0...3) }, now: @escaping () -> Date = Date.init) {
        self.jitter = jitter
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
        if let retryAt { values.insert(retryAt) }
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

    enum ManifestOutcome { case current, legacy, failed, cancelled }

    func setVisible(_ visible: Bool, in id: String) {
        if visible {
            visibleRows.insert(id)
        } else {
            visibleRows.remove(id)
            pausedDemand[id] = nil
        }
        scheduleRetry()
    }

    func suspend() {
        active = false
        retryAt = nil
    }

    func setActive(_ active: Bool, using repository: any DiscoverBrowseServing) async {
        guard active else { suspend(); return }
        guard !Task.isCancelled, !self.active else { return }
        self.active = true
        // SwiftUI replaces the activation task when a deadline fires. Keep the
        // queue alive across that handoff, but stop when the view suspends.
        await Task { await resumeDemand(using: repository) }.value
    }

    private func resumeDemand(using repository: any DiscoverBrowseServing) async {
        guard active else { return }
        scheduleRetry()
        if let nextManifestCheck, now() >= nextManifestCheck {
            await loadManifest(using: repository, trigger: "foreground")
        } else if retryAt != nil {
            await retryFailures(using: repository, trigger: "foreground")
        }
        guard active else { return }
        if errorMessage == nil {
            if pending.intersection(visibleRows).contains(where: { rowProgress($0).shouldRefreshManifest }) {
                await loadManifest(using: repository, force: true, trigger: "foreground")
            } else {
                await reload(pending, using: repository, trigger: "foreground")
            }
        }
        for (id, index) in pausedDemand {
            guard active else { return }
            guard pausedDemand.removeValue(forKey: id) != nil, visibleRows.contains(id),
                  rowProgress(id).nextPageIndex == index else { continue }
            await loadNextPage(in: id, using: repository)
        }
    }

    // The visible view can receive a pending deadline instead of its activation callback.
    func visibleDeadlineReached(using repository: any DiscoverBrowseServing) async {
        guard !Task.isCancelled else { return }
        await setActive(true, using: repository)
        guard !Task.isCancelled else { return }
        await deadlineReached(using: repository)
    }

    func reconnected(using repository: any DiscoverBrowseServing) async {
        await retryFailures(using: repository, trigger: "reconnect")
    }

    private func scheduleRetry() {
        guard !retrying else { return }
        if !indexUnreachable && unreachableRows.isEmpty { attempts = 0 }
        guard active, attempts < delays.count,
              indexUnreachable || (errorMessage == nil && !unreachableRows.isDisjoint(with: visibleRows)) else {
            retryAt = nil
            return
        }
        if retryAt == nil { retryAt = now().addingTimeInterval(delays[attempts] + jitter()) }
    }

    private func retryFailures(using repository: any DiscoverBrowseServing, trigger: String) async {
        guard active, retryAt != nil, !retrying else { return }
        if let manifestTask {
            retryAt = nil
            _ = await manifestTask.value
            return
        }
        retrying = true
        retryAt = nil
        attempts += 1
        defer {
            retrying = false
            scheduleRetry()
        }
        if indexUnreachable {
            await loadManifest(using: repository, force: true, trigger: trigger)
        } else {
            await reload(unreachableRows, using: repository, trigger: trigger)
        }
    }

    @discardableResult
    func loadManifest(using repository: any DiscoverBrowseServing, force: Bool = false,
                      trigger: String = "check") async -> ManifestOutcome {
        evaluatedAt = now()
        if let manifestTask { return await manifestTask.value }
        if entry == nil, !fallsBackToLegacy, let cached = repository.cachedManifest() {
            adopt(cached)
            nextManifestCheck = cached.lastCheckedAt.addingTimeInterval(manifestInterval)
            let operation = DiscoverBrowseOperation(trigger: trigger, attempt: attempts)
            operation.finish(publishedAt: cached.manifest.publishedAt, cacheHit: true)
        }
        if !force, let nextManifestCheck, evaluatedAt < nextManifestCheck {
            if errorMessage != nil { return .failed }
            return fallsBackToLegacy ? .legacy : .current
        }
        let task = Task {
            defer {
                manifestTask = nil
                // The timer ignores past dates, including a retry that elapsed during this check.
                if let retryAt, retryAt <= now() { self.retryAt = nil }
                scheduleRetry()
            }
            return await refresh(using: repository, trigger: trigger)
        }
        manifestTask = task
        return await task.value
    }

    private func refresh(using repository: any DiscoverBrowseServing, trigger: String) async -> ManifestOutcome {
        let operation = DiscoverBrowseOperation(trigger: trigger, attempt: attempts)
        do {
            let refreshed = try await repository.refreshManifest()
            operation.finish(publishedAt: refreshed.manifest.publishedAt, cacheHit: false)
            adopt(refreshed)
            nextManifestCheck = refreshed.lastCheckedAt.addingTimeInterval(manifestInterval)
            errorMessage = nil
            indexUnreachable = false
            evaluatedAt = now()
            await reload(pending.union(unreachableRows), using: repository, trigger: trigger)
            return .current
        } catch {
            let cancelled = error is CancellationError
            operation.finish(publishedAt: entry?.manifest.publishedAt, cacheHit: false, error: error, ignored: cancelled)
            if cancelled { return .cancelled }
            evaluatedAt = now()
            nextManifestCheck = evaluatedAt.addingTimeInterval(manifestInterval)
            indexUnreachable = error as? DiscoverCatalogError == .unreachable
            if case DiscoverCatalogError.unpublished = error {
                generation = UUID()
                wave = UUID()
                entry = nil
                progress = [:]
                pending.removeAll()
                unreachableRows.removeAll()
                visibleRows.removeAll()
                pausedDemand.removeAll()
                fallsBackToLegacy = true
                errorMessage = nil
                return .legacy
            }
            errorMessage = (error as? DiscoverCatalogError ?? .invalidPage).localizedDescription
            return .failed
        }
    }

    func deadlineReached(using repository: any DiscoverBrowseServing) async {
        evaluatedAt = now()
        guard active else { return }
        if let nextManifestCheck, evaluatedAt >= nextManifestCheck {
            await loadManifest(using: repository)
        } else if let retryAt, evaluatedAt >= retryAt {
            await retryFailures(using: repository, trigger: "timer")
        }
    }

    private func reload(_ ids: Set<String>, using repository: any DiscoverBrowseServing, trigger: String) async {
        let current = generation
        for id in ids where visibleRows.contains(id) {
            guard active, generation == current, errorMessage == nil else { return }
            guard pending.contains(id) || unreachableRows.contains(id) else { continue }
            // A row-only network retry can be the first request to see a new
            // publication. Only reads following an index check are replacements.
            let replacement = manifestTask != nil || pending.contains(id)
            await readPage(in: id, using: repository, replacement: replacement, trigger: trigger)
        }
    }

    func loadNextPage(in id: String, using repository: any DiscoverBrowseServing, retry: Bool = false) async {
        guard !Task.isCancelled else { return }
        setVisible(true, in: id)
        let state = rowProgress(id)
        guard !state.isLoading else { return }
        guard active else {
            if state.errorMessage == nil { pausedDemand[id] = state.nextPageIndex }
            return
        }
        pausedDemand[id] = nil
        let deferredMismatch = pending.contains(id) && state.shouldRefreshManifest && errorMessage == nil
        if deferredMismatch || (retry && (state.shouldRefreshManifest || errorMessage != nil)) {
            pending.insert(id)
            let requestedWave = wave
            let outcome = await loadManifest(using: repository, force: true, trigger: retry ? "retry" : "mismatch")
            // A tap during another row's replacement can join a check that
            // already adopted its index and passed this row. Honor that tap once.
            if retry, outcome == .current, requestedWave == wave, pending.contains(id),
               active, visibleRows.contains(id), !Task.isCancelled,
               rowProgress(id).nextPageIndex == state.nextPageIndex, rowProgress(id).shouldRefreshManifest {
                await loadManifest(using: repository, force: true, trigger: "retry")
            }
            return
        }
        guard retry || state.errorMessage == nil || pending.contains(id) else { return }
        if let manifestTask {
            // The rail's demand won't change when an identical index returns.
            // Remember it even if this check fails and a later retry succeeds.
            pending.insert(id)
            let outcome = await manifestTask.value
            guard outcome == .current, visibleRows.contains(id), active, !Task.isCancelled,
                  rowProgress(id).nextPageIndex == state.nextPageIndex,
                  rowProgress(id).errorMessage == nil || (retry && pending.contains(id)) else { return }
        }
        await readPage(in: id, using: repository, replacement: pending.contains(id), trigger: retry ? "retry" : "scroll")
    }

    private func readPage(in id: String, using repository: any DiscoverBrowseServing,
                          replacement: Bool, trigger: String) async {
        guard let manifest = entry?.manifest, let row = manifest.rows.first(where: { $0.id == id }),
              !row.isReady || hasCurrentLease else { return }
        var state = rowProgress(id)
        let pageIndex = state.nextPageIndex
        guard row.pages.indices.contains(pageIndex), !state.isLoading else { return }
        let requestWave = wave
        let operation = DiscoverBrowseOperation(trigger: trigger, attempt: attempts, row: id, page: pageIndex)
        let cached = repository.cachedBrowsePage(for: row, index: pageIndex, publishedAt: manifest.publishedAt)
        let hit = cached.map { state.seenIDs.isDisjoint(with: $0.cards.map(\.show.id)) } ?? false
        if !hit && errorMessage != nil {
            pending.insert(id)
            operation.finish(publishedAt: manifest.publishedAt, cacheHit: false, ignored: true)
            return
        }
        pending.remove(id)
        state.beginLoading()
        progress[id] = state
        defer { scheduleRetry() }
        do {
            if let cached, hit {
                try state.append(cached)
            } else {
                let page = try await repository.fetchBrowsePage(for: row, index: pageIndex, publishedAt: manifest.publishedAt)
                guard requestWave == wave else {
                    operation.finish(publishedAt: manifest.publishedAt, cacheHit: false, ignored: true)
                    return
                }
                try state.append(page)
            }
            operation.finish(publishedAt: manifest.publishedAt, cacheHit: hit)
            unreachableRows.remove(id)
            state.finishLoading()
            progress[id] = state
        } catch {
            let cancelled = error is CancellationError
            operation.finish(publishedAt: manifest.publishedAt, cacheHit: hit, error: error,
                             ignored: cancelled || requestWave != wave)
            guard requestWave == wave else { return }
            state.finishLoading(error: cancelled ? nil : error)
            progress[id] = state
            guard !cancelled else { return }
            if error as? DiscoverCatalogError == .unreachable {
                unreachableRows.insert(id)
            } else {
                unreachableRows.remove(id)
            }
            if state.shouldRefreshManifest && !replacement {
                pending.insert(id)
                guard active, visibleRows.contains(id), errorMessage == nil else { return }
                await loadManifest(using: repository, force: true, trigger: "mismatch")
            }
        }
    }

    private func adopt(_ cached: CachedDiscoverBrowseManifest) {
        let manifest = cached.manifest
        // A refresh supersedes the outstanding page reads even if the index
        // hasn't changed. Their late errors must not trigger another refresh.
        wave = UUID()
        for (id, var state) in progress where state.isLoading || pending.contains(id) {
            pending.insert(id)
            state.finishLoading()
            progress[id] = state
        }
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
                if state.nextPageIndex < rowProgress(row.id).nextPageIndex {
                    pending.insert(row.id)
                }
                if !state.pages.isEmpty { retained[row.id] = state }
            }
            progress = retained
            let remaining = Set(manifest.rows.filter { $0.pages.count > rowProgress($0.id).nextPageIndex }.map(\.id))
            pending.formIntersection(remaining)
            unreachableRows.formIntersection(remaining)
            visibleRows.formIntersection(manifest.rows.map(\.id))
        }
        entry = cached
        fallsBackToLegacy = false
    }
}

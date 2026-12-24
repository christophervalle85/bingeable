import Foundation
import Combine

@MainActor
final class LibraryViewModel: ObservableObject {
    enum LibraryShelfFilter: String, CaseIterable, Identifiable {
        case all
        case waiting
        case watching
        case finished

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all:
                return "All"
            case .waiting:
                return "Waiting"
            case .watching:
                return "Watching"
            case .finished:
                return "Finished"
            }
        }

        var systemImage: String {
            switch self {
            case .all:
                return "square.grid.2x2"
            case .waiting:
                return "clock"
            case .watching:
                return "play.circle"
            case .finished:
                return "checkmark.circle"
            }
        }

        func includes(_ shelf: LibraryShelf) -> Bool {
            switch self {
            case .all:
                return true
            case .waiting:
                return shelf == .waiting
            case .watching:
                return shelf == .watching
            case .finished:
                return shelf == .finished
            }
        }
    }

    enum LibraryStatusBucket: String, CaseIterable, Identifiable {
        case readyNow
        case notYet
        case unknown

        var id: String { rawValue }

        var title: String {
            switch self {
            case .readyNow:
                return "Ready Now"
            case .notYet:
                return "Up Next"
            case .unknown:
                return "Unknown"
            }
        }

        var subtitle: String {
            switch self {
            case .readyNow:
                return "Shows that are ready to binge"
            case .notYet:
                return "Still airing or waiting on episodes"
            case .unknown:
                return "Need more metadata to classify"
            }
        }

        var systemImage: String {
            switch self {
            case .readyNow:
                return "sparkles.tv"
            case .notYet:
                return "calendar.badge.clock"
            case .unknown:
                return "questionmark.circle"
            }
        }
    }

    struct LibraryDisplayItem: Identifiable, Hashable {
        let tracked: TrackedShow
        let hydratedShow: Show?
        let bucket: LibraryStatusBucket

        var id: Int { tracked.id }
        var shelf: LibraryShelf { tracked.shelf }

        var displayName: String {
            hydratedShow?.name ?? tracked.name
        }

        var overview: String {
            let source = hydratedShow?.overview ?? tracked.overview
            return source.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var statusLabel: String {
            if let status = hydratedShow?.status {
                return status.displayName
            }

            return shelf.title
        }

        var seedShow: Show {
            hydratedShow ?? tracked.asSeedShow
        }

        var nextEpisodeAirDate: Date? {
            hydratedShow?.nextEpisodeAirDate
        }
    }

    struct LibrarySection: Identifiable, Hashable {
        let bucket: LibraryStatusBucket
        let items: [LibraryDisplayItem]

        var id: String { bucket.rawValue }
        var title: String { bucket.title }
        var subtitle: String { bucket.subtitle }
        var systemImage: String { bucket.systemImage }
    }

    enum GuideGroup: String, CaseIterable {
        /// Display order. Finished stays last: the view shows it as a collapsed section at the end.
        case newUpdates, readyNow, watching, unknown, notYet, finished

        var title: String {
            switch self {
            case .newUpdates: "New updates"
            case .readyNow: "Ready to watch"
            case .watching: "In progress"
            case .unknown: "Awaiting updates"
            case .notYet: "Coming up"
            case .finished: "Finished"
            }
        }
    }

    struct GuideItem: Identifiable, Equatable {
        let show: Show
        let shelf: LibraryShelf
        /// Nil for finished shows, which carry no release caption outside New updates.
        let release: String?
        let isReady: Bool
        let nextDate: Date?

        var id: Int { show.id }

        /// Compares what a card shows, so a refresh that only renews the evidence time publishes nothing.
        static func == (lhs: GuideItem, rhs: GuideItem) -> Bool {
            lhs.show.id == rhs.show.id && lhs.show.name == rhs.show.name && lhs.show.posterPath == rhs.show.posterPath
                && lhs.show.sampleSnapshotDate == rhs.show.sampleSnapshotDate && lhs.shelf == rhs.shelf
                && lhs.release == rhs.release && lhs.isReady == rhs.isReady && lhs.nextDate == rhs.nextDate
        }
    }

    struct GuideSection: Identifiable, Equatable {
        let group: GuideGroup
        let items: [GuideItem]

        var id: String { group.rawValue }
    }

    struct LibrarySummary: Equatable {
        var totalCount: Int = 0
        var readyCount: Int = 0
        var watchingCount: Int = 0
        var waitingCount: Int = 0
    }

    @Published var searchQuery: String = "" {
        didSet {
            guard oldValue != searchQuery else { return }
            rebuildSections()
        }
    }
    @Published var shelfFilter: LibraryShelfFilter = .all {
        didSet {
            guard oldValue != shelfFilter else { return }
            rebuildSections()
        }
    }
    @Published private(set) var sections: [LibrarySection] = []
    @Published private(set) var guideSections: [GuideSection] = []
    /// True when any group other than Finished has shows; the Library shows its empty state otherwise.
    var hasQueueSections: Bool {
        guideSections.contains { $0.group != .finished }
    }
    @Published private(set) var summary = LibrarySummary()
    @Published private(set) var isHydrating = false
    @Published private(set) var hydrationErrorMessage: String?
    /// Bumped when a refresh (not seeding, a scope change or a filter) changes `guideSections`.
    @Published private(set) var refreshRevision = 0

    /// Called on the main actor after each successful refresh of one show, for saving.
    var onEntryRefreshed: ((Int, LibraryReadinessEntry) -> Void)?

    /// Called when a saved show's page is opened. The flag says whether the show was under New updates.
    var onOpened: ((_ wasNew: Bool) -> Void)?

    private var trackedShows: [TrackedShow] = []
    private var hydratedShowsByID: [Int: Show] = [:]
    private var completedSeasonsByID: [Int: Set<Int>] = [:]
    /// The day the latest of those became complete.
    private var latestCompletedOnByID: [Int: Date] = [:]
    /// When each show's page was last opened.
    private(set) var openedAt: [Int: Date] = [:]
    /// By show, when each of its `LibraryNews.topics` was first known.
    private(set) var newsKnownAt: [Int: [String: Date]] = [:]
    /// By show, the latest season alert that reached this device.
    var arrivedAlerts: [Int: ArrivedSeasonAlert] = [:] {
        didSet { if oldValue != arrivedAlerts { dayMayHaveChanged() } }
    }
    private var failedHydrationIDs: Set<Int> = []
    private var expiriesDuringHydration = Set<Int>()
    private var hydrationTask: Task<Void, Never>?
    /// When each show's detail was last fetched successfully. Evidence can stay old after a
    /// successful fetch, so this gates the next automatic re-hydration of that show.
    private var lastHydratedAt: [Int: Date] = [:]
    /// After a 429, automatic retries and expiry refreshes wait for this app-wide hold.
    private let retryHold: RetryAfterHold
    /// When each show's last attempted refresh failed. It isn't retried before its
    /// `refreshRetryWindow` has passed (a 429 is governed by the Retry-After hold instead).
    private var failedAt: [Int: Date] = [:]
    /// Shows a 429 left unfetched (the refused show and the rest of its run). Every 429 sets a hold
    /// (`automaticRetryDelay` defaults a missing Retry-After to 60 s), and these shows are retried
    /// when it ends. Refusals without a hold, such as a 503, don't count, so the pass gap applies.
    private var waitingForHoldIDs: Set<Int> = []
    /// Shows queued in the running refresh and not yet processed.
    private var queuedInRun: Set<Int> = []
    /// Saved shows with expired evidence, seeded before this scope's first refresh run. They
    /// keep their saved group until that run ends (the coordinator starts it on activation), so
    /// the first frame matches the last session. Shows the run didn't refresh then fall back.
    private var awaitingFirstRun: Set<Int> = []
    private var firstRunEnded = false
    /// Shows displayed from the saved copy because their detail fetch failed. Retries refetch them.
    private var savedCopyIDs: Set<Int> = []
    /// When each show's completed seasons were last verified (or reused from a verification).
    private var seasonsVerifiedAt: [Int: Date] = [:]
    /// The group and caption from the last successful refresh. They are shown while the show's
    /// evidence is fresh, or while it is queued in a running refresh after its evidence expired;
    /// otherwise the current data decides (`guideDisplay`).
    private var savedDisplay: [Int: SavedDisplay] = [:]
    /// Shows whose saved detail is due again; they are refetched instead of reused.
    private var dueIDs: Set<Int> = []
    /// Bumped by `reset()`, so results from a run that started before it are dropped.
    private var generation = 0
    private let now: () -> Date

    private struct SavedDisplay {
        let state: BingeableState
        let release: String
    }

    /// Results of one show's refresh within a hydration run.
    private struct HydrationResult: Sendable {
        let showID: Int
        let show: Show?
        let seasons: WatchGuideRelease.SeasonVerification?
        let refresh: ShowDetailRefresh?
        /// The saved completed seasons were kept, and are as old as they were.
        var reusedSeasons = false
    }

    init(now: @escaping () -> Date = { .now }, retryHold: RetryAfterHold = RetryAfterHold()) {
        self.now = now
        self.retryHold = retryHold
    }

    deinit {
        hydrationTask?.cancel()
    }

    /// Shows the tracked list and refreshes what needs it: shows never loaded, failed ones, ones
    /// missing season checks, and saved shows whose detail is due (`LibraryRefreshPolicy`). Due
    /// shows keep their saved group while they are queued. `limit` caps how many saved shows one
    /// run refreshes; shows with nothing saved are always included. `skipFreshDue` (Low Power or
    /// Low Data Mode) leaves out saved shows that are due by age but still have fresh evidence.
    /// `respectingBackoff` (automatic passes) retries a failed show only once its
    /// `refreshRetryWindow` has passed; otherwise every failed show is retried.
    func load(
        tracked: [TrackedShow], repository: any ShowRepository, limit: Int? = nil,
        skipFreshDue: Bool = false, respectingBackoff: Bool = false, priority: TaskPriority? = nil
    ) {
        let sorted = tracked.sorted { $0.updatedAt > $1.updatedAt }
        let start = now()
        let retryAllowed = !retryHold.isHeld(at: start)
        let newlyDue = !retryAllowed ? [] : sorted.compactMap { tracked -> Int? in
            isDetailDue(tracked.id, at: start) && !dueIDs.contains(tracked.id) ? tracked.id : nil
        }
        if sorted == trackedShows && isHydrating {
            let waiting = Set(newlyDue).subtracting(expiriesDuringHydration)
            expiriesDuringHydration.formUnion(waiting)
            return
        }
        dueIDs.formUnion(newlyDue)
        let hasPendingWork = sorted.contains { !failedHydrationIDs.contains($0.id) && needsMetadata($0) }
        // Failed shows are retried outside a Retry-After hold; an automatic pass also waits
        // for each one's back-off.
        let retryIDs: Set<Int> = !retryAllowed ? []
            : respectingBackoff ? failedHydrationIDs.filter { backoffEnded($0, at: start) }
            : failedHydrationIDs
        guard sorted != trackedShows || hasPendingWork || (!retryIDs.isEmpty && !isHydrating) else {
            // No run starts (and none is running: that case returned above).
            if endFirstRun(), rebuildGuideSections() { refreshRevision += 1 }
            return
        }
        trackedShows = sorted
        let wasAwaitingFirstRun = !awaitingFirstRun.isEmpty
        startHydration(using: repository, retryIDs: retryIDs, holding: !retryAllowed, limit: limit,
                       skipFreshDue: skipFreshDue, priority: priority)
        // After the queue is set, so queued shows keep their saved group.
        let changed = rebuildSections()
        // A run with nothing to fetch ended the first-run wait at once; animate the fallback.
        if changed, wasAwaitingFirstRun, awaitingFirstRun.isEmpty { refreshRevision += 1 }
    }

    /// Replaces the shown library with saved entries, without network calls or animation.
    /// Entries for shows that aren't tracked are ignored.
    func seed(_ entries: [Int: LibraryReadinessEntry], tracked: [TrackedShow]) {
        trackedShows = tracked.sorted { $0.updatedAt > $1.updatedAt }
        for show in trackedShows {
            guard let entry = entries[show.id] else { continue }
            // Saved entries carry no overview; the library row has it.
            hydratedShowsByID[show.id] = entry.show.overview.isEmpty ? entry.show.with(overview: show.overview) : entry.show
            completedSeasonsByID[show.id] = entry.completedSeasons
            latestCompletedOnByID[show.id] = entry.latestCompletedOn
            seasonsVerifiedAt[show.id] = entry.seasonsVerifiedAt
            lastHydratedAt[show.id] = entry.lastCheckedAt
            savedDisplay[show.id] = SavedDisplay(state: entry.savedState, release: entry.savedRelease)
            if !firstRunEnded, !WatchGuideRelease.hasFreshEvidence(entry.show, asOf: now()) {
                awaitingFirstRun.insert(show.id)
            }
            failedHydrationIDs.remove(show.id)
            failedAt[show.id] = nil
            waitingForHoldIDs.remove(show.id)
            savedCopyIDs.remove(show.id)
        }
        rebuildSections()
    }

    /// Adds what was saved about opened pages to what is known already. It shows with the next `seed`.
    func restore(openedAt: [Int: Date], newsKnownAt: [Int: [String: Date]]) {
        self.openedAt.merge(openedAt, uniquingKeysWith: max)
        for (id, known) in newsKnownAt { self.newsKnownAt[id, default: [:]].merge(known, uniquingKeysWith: min) }
    }

    /// Forgets everything shown and stops any refresh (sign-out or account switch). A Retry-After
    /// hold is kept: it applies to the install, not the account.
    func reset() {
        generation += 1
        hydrationTask?.cancel()
        hydrationTask = nil
        isHydrating = false
        hydrationErrorMessage = nil
        trackedShows = []
        hydratedShowsByID = [:]
        completedSeasonsByID = [:]
        latestCompletedOnByID = [:]
        openedAt = [:]
        newsKnownAt = [:]
        failedHydrationIDs = []
        expiriesDuringHydration = []
        lastHydratedAt = [:]
        savedCopyIDs = []
        seasonsVerifiedAt = [:]
        savedDisplay = [:]
        dueIDs = []
        failedAt = [:]
        waitingForHoldIDs = []
        queuedInRun = []
        awaitingFirstRun = []
        firstRunEnded = false
        rebuildSections()
    }

    /// Stops the current refresh run. Shows it didn't reach stay queued for the next one.
    func pauseHydration() {
        hydrationTask?.cancel()
        hydrationTask = nil
        isHydrating = false
        for id in expiriesDuringHydration { dueIDs.insert(id) }
        expiriesDuringHydration.removeAll()
        // Not rebuilt here: a resumed pass re-queues the shows before the next publish.
        // `awaitingFirstRun` is kept, so a quick background and return doesn't flash.
        queuedInRun.removeAll()
    }

    /// Ends the seeded shows' wait for the scope's first run. Returns whether any were waiting.
    private func endFirstRun() -> Bool {
        firstRunEnded = true
        guard !awaitingFirstRun.isEmpty else { return false }
        awaitingFirstRun.removeAll()
        return true
    }

    /// The earliest time a tracked show needs a refresh, or nil with no tracked shows. A failed
    /// show is due when its back-off ends.
    func nextDueDate() -> Date? {
        let current = now()
        return trackedShows.map { tracked in
            if failedHydrationIDs.contains(tracked.id) { return backoffEnd(tracked.id) ?? current }
            guard !needsMetadata(tracked), let entry = entry(for: tracked.id) else { return current }
            return LibraryRefreshPolicy.dueAt(entry, shelf: tracked.shelf, now: current)
        }.min()
    }

    /// After a 429, automatic refreshes wait until this time.
    var retryNotBefore: Date? { retryHold.notBefore }

    /// Whether a Retry-After hold is in place, or a 429 with a Retry-After left shows unfetched
    /// (the hold may already have ended). Refusals without a hold don't count.
    var isWaitingForRetryAfter: Bool {
        retryHold.isHeld(at: now())
            || trackedShows.contains { failedHydrationIDs.contains($0.id) && waitingForHoldIDs.contains($0.id) }
    }

    private func backoffEnd(_ showID: Int) -> Date? {
        guard let failed = failedAt[showID] else { return nil }
        let show = hydratedShowsByID[showID] ?? trackedShows.first { $0.id == showID }?.asSeedShow
        return failed.addingTimeInterval(show.map(WatchGuideRelease.refreshRetryWindow) ?? 6 * 3_600)
    }

    private func backoffEnded(_ showID: Int, at time: Date) -> Bool {
        backoffEnd(showID).map { time >= $0 } ?? true
    }

    /// Whether a refresh run is in progress.
    var isRefreshing: Bool { isHydrating && hydrationTask != nil }

    func waitForHydration() async {
        await hydrationTask?.value
    }

    /// What is known about a show, in the saved-entry shape the refresh policy reads.
    private func entry(for showID: Int) -> LibraryReadinessEntry? {
        guard let show = hydratedShowsByID[showID], let checked = lastHydratedAt[showID] else { return nil }
        let seasons = completedSeasonsByID[showID]
        let display = savedDisplay[showID] ?? liveDisplay(for: showID)
        return LibraryReadinessEntry(
            show: show, completedSeasons: seasons, latestCompletedOn: latestCompletedOnByID[showID],
            seasonsVerifiedAt: seasonsVerifiedAt[showID], lastCheckedAt: checked, savedState: display.state, savedRelease: display.release
        )
    }

    /// Whether a show's saved detail should be fetched again. Missing season checks alone don't
    /// count here: those reuse the saved detail (see `needsMetadata`).
    private func isDetailDue(_ showID: Int, at time: Date) -> Bool {
        guard !savedCopyIDs.contains(showID), let entry = entry(for: showID) else { return false }
        return LibraryRefreshPolicy.dueAt(entry, shelf: .finished, now: time) <= time
    }

    /// Whether a show in `tracked` lacks data it needs now (nothing saved, only a saved copy, or
    /// seasons for an active shelf) and isn't waiting out a failure's back-off or a Retry-After
    /// hold. Such a library change is refreshed without waiting for the pass gap.
    func needsPromptRefresh(_ tracked: [TrackedShow]) -> Bool {
        let time = now()
        return tracked.contains { show in
            let missing = hydratedShowsByID[show.id] == nil || savedCopyIDs.contains(show.id)
                || (show.shelf != .finished && completedSeasonsByID[show.id] == nil)
            guard missing else { return false }
            guard failedHydrationIDs.contains(show.id) else { return true }
            return backoffEnded(show.id, at: time) && !retryHold.isHeld(at: time)
        }
    }

    private func needsMetadata(_ tracked: TrackedShow) -> Bool {
        savedCopyIDs.contains(tracked.id) || dueIDs.contains(tracked.id) || hydratedShowsByID[tracked.id] == nil
            || (tracked.shelf != .finished && completedSeasonsByID[tracked.id] == nil)
    }

    func move(showID: Int, to shelf: LibraryShelf, using store: LibraryStore, repository: any ShowRepository) {
        store.move(showID: showID, to: shelf)
        load(tracked: store.allTrackedShows(), repository: repository)
    }

    func remove(showID: Int, using store: LibraryStore, repository: any ShowRepository) {
        store.remove(showID: showID)
        hydratedShowsByID[showID] = nil
        completedSeasonsByID[showID] = nil
        latestCompletedOnByID[showID] = nil
        failedHydrationIDs.remove(showID)
        failedAt[showID] = nil
        waitingForHoldIDs.remove(showID)
        lastHydratedAt[showID] = nil
        savedCopyIDs.remove(showID)
        seasonsVerifiedAt[showID] = nil
        savedDisplay[showID] = nil
        dueIDs.remove(showID)
        load(tracked: store.allTrackedShows(), repository: repository)
    }

    func waitForHydrationForTesting() async {
        await hydrationTask?.value
    }

    private func startHydration(
        using repository: any ShowRepository, retryIDs: Set<Int>, holding: Bool, limit: Int?,
        skipFreshDue: Bool, priority: TaskPriority?
    ) {
        hydrationTask?.cancel()
        hydrationTask = nil
        queuedInRun.removeAll()

        var needingMetadata: [TrackedShow]
        if holding {
            // During a Retry-After hold, a tracked-list change hydrates only shows never tried;
            // the ones the refused run failed or skipped wait for the hold to end.
            needingMetadata = trackedShows.filter { hydratedShowsByID[$0.id] == nil && !failedHydrationIDs.contains($0.id) }
        } else {
            // A show still on its saved copy is refetched, including after a remove and Undo.
            // The error banner stays until this run ends and replaces it.
            needingMetadata = trackedShows.filter {
                retryIDs.contains($0.id) || (!failedHydrationIDs.contains($0.id) && needsMetadata($0))
            }
            if skipFreshDue {
                let time = now()
                needingMetadata.removeAll { tracked in
                    isOnlyDueByAge(tracked, retryIDs: retryIDs)
                        && hydratedShowsByID[tracked.id].map { WatchGuideRelease.hasFreshEvidence($0, asOf: time) } == true
                }
            }
        }
        needingMetadata = prioritized(needingMetadata, limit: limit)
        // Only shows this run fetches lose their failed mark; ones the cap left out keep it and
        // their back-off.
        failedHydrationIDs.subtract(needingMetadata.lazy.map(\.id).filter(retryIDs.contains))

        guard !needingMetadata.isEmpty else {
            isHydrating = false
            // Nothing to fetch: this counts as the run ending. The caller rebuilds.
            _ = endFirstRun()
            return
        }

        isHydrating = true
        queuedInRun = Set(needingMetadata.map(\.id))

        hydrationTask = Task(priority: priority) { [weak self] in
            await self?.hydrate(tracked: needingMetadata, repository: repository)
        }
    }

    /// Queued only because its saved detail is due by age, not to fill in missing data.
    private func isOnlyDueByAge(_ tracked: TrackedShow, retryIDs: Set<Int>) -> Bool {
        dueIDs.contains(tracked.id) && !retryIDs.contains(tracked.id) && !savedCopyIDs.contains(tracked.id)
            && hydratedShowsByID[tracked.id] != nil
            && (tracked.shelf == .finished || completedSeasonsByID[tracked.id] != nil)
    }

    /// Unsaved shows first, then expired ones, then by due time; the Finished shelf last.
    /// `limit` applies to saved shows only.
    private func prioritized(_ shows: [TrackedShow], limit: Int?) -> [TrackedShow] {
        let time = now()
        let keyed = shows.map { tracked -> (show: TrackedShow, saved: Bool, expired: Bool, due: Date) in
            let entry = entry(for: tracked.id)
            let expired = entry.map { !WatchGuideRelease.hasFreshEvidence($0.show, asOf: time) } ?? true
            let due = entry.map { LibraryRefreshPolicy.dueAt($0, shelf: tracked.shelf, now: time) } ?? time
            return (tracked, entry != nil, expired, due)
        }
        let ordered = keyed.enumerated().sorted { lhs, rhs in
            let left = lhs.element, right = rhs.element
            let leftFinished = left.show.shelf == .finished, rightFinished = right.show.shelf == .finished
            if leftFinished != rightFinished { return !leftFinished }
            if left.saved != right.saved { return !left.saved }
            if left.expired != right.expired { return left.expired }
            if left.due != right.due { return left.due < right.due }
            return lhs.offset < rhs.offset
        }.map(\.element)
        guard let limit else { return ordered.map(\.show) }
        var savedCount = 0
        return ordered.compactMap { item in
            guard item.saved else { return item.show }
            savedCount += 1
            return savedCount <= limit ? item.show : nil
        }
    }

    private func hydrate(tracked: [TrackedShow], repository: any ShowRepository) async {
        var failureCount = 0
        var refused = false
        var unprocessedIDs = Set(tracked.map(\.id))
        let runGeneration = generation

        for chunk in tracked.chunked(into: 4) {
            guard !Task.isCancelled else { return }
            // After a 429 or 503, leave the rest for the next retry instead of spending more allowance.
            if refused {
                for entry in chunk {
                    failedHydrationIDs.insert(entry.id)
                    queuedInRun.remove(entry.id)
                    failureCount += 1
                }
                continue
            }

            await withTaskGroup(of: HydrationResult.self) { group in
                for entry in chunk {
                    let showID = entry.id
                    let isFinished = entry.shelf == .finished
                    // A saved copy shown after a failed fetch, or a due show, is refetched, not reused.
                    let cached = savedCopyIDs.contains(showID) || dueIDs.contains(showID) ? nil : hydratedShowsByID[showID]
                    let saved = self.entry(for: showID)
                    group.addTask {
                        do {
                            let detail: Show
                            var refresh: ShowDetailRefresh?
                            if let cached {
                                detail = cached
                            } else {
                                refresh = try await repository.refreshShowDetail(showID: showID)
                                detail = refresh!.show
                            }
                            // After the fetch: evidence from later than this would count as not valid.
                            let time = await self.now()
                            // A finished show only needs it for news.
                            let justFinished = await WatchGuideRelease.seasonThatMayHaveJustFinished(detail, asOf: time)
                            let shouldCheckSeasons = !isFinished || justFinished != nil
                            if let fallbackError = refresh?.fallbackError {
                                // Not a refresh: retry next time, and honor a 429's Retry-After.
                                let refused = ShowDetailRefusal.stopsSeasonLoop(fallbackError)
                                var seasons = shouldCheckSeasons && !refused
                                    ? await WatchGuideRelease.verifySeasons(for: detail, using: repository, asOf: time)
                                    : WatchGuideRelease.SeasonVerification(completed: [], needsRetry: true, refused: false, retryAfter: nil)
                                seasons.needsRetry = true
                                seasons.refused = seasons.refused || refused
                                if let delay = ShowDetailRefusal.automaticRetryDelay(after: fallbackError) {
                                    seasons.retryAfter = max(seasons.retryAfter ?? delay, delay)
                                }
                                return HydrationResult(showID: showID, show: detail, seasons: seasons, refresh: refresh)
                            }
                            guard shouldCheckSeasons else {
                                return HydrationResult(showID: showID, show: detail, seasons: nil, refresh: refresh)
                            }
                            // An unchanged detail keeps recently verified seasons without season calls. So
                            // does one with evidence that has expired, which says nothing about them.
                            let isFresh = await WatchGuideRelease.hasFreshEvidence(detail, asOf: time)
                            if refresh != nil, let saved, let completed = saved.completedSeasons,
                               !isFresh || LibraryRefreshPolicy.canReuseSeasons(
                                   saved: saved, refreshed: detail, justFinished: justFinished, asOf: time
                               ) {
                                return HydrationResult(
                                    showID: showID, show: detail,
                                    seasons: .init(completed: completed, latestCompletedOn: saved.latestCompletedOn),
                                    refresh: refresh, reusedSeasons: true
                                )
                            }
                            let seasons = await WatchGuideRelease.verifySeasons(for: detail, using: repository, asOf: time)
                            return HydrationResult(showID: showID, show: detail, seasons: seasons, refresh: refresh)
                        } catch {
                            let refusal = WatchGuideRelease.SeasonVerification(
                                needsRetry: true,
                                refused: ShowDetailRefusal.stopsSeasonLoop(error),
                                retryAfter: ShowDetailRefusal.automaticRetryDelay(after: error)
                            )
                            return HydrationResult(showID: showID, show: nil, seasons: refusal, refresh: nil)
                        }
                    }
                }

                for await result in group {
                    guard !Task.isCancelled, generation == runGeneration else { return }
                    if apply(result, unprocessedIDs: &unprocessedIDs, refused: &refused) {
                        failureCount += 1
                    }
                    rebuildListSections()
                }
            }

            // The guide publishes once per chunk at most, and not when nothing visible changed.
            guard !Task.isCancelled, generation == runGeneration else { return }
            if rebuildGuideSections() { refreshRevision += 1 }
        }

        if Task.isCancelled || generation != runGeneration {
            return
        }

        isHydrating = false
        queuedInRun.removeAll()
        _ = endFirstRun()
        if rebuildGuideSections() { refreshRevision += 1 }

        // Replaced, not cleared at the start, so the banner doesn't blink during a pass.
        let hasFailures = failureCount > 0 || trackedShows.contains { failedHydrationIDs.contains($0.id) }
        hydrationErrorMessage = hasFailures
            ? "Some statuses could not be refreshed right now. Showing saved library data."
            : nil
        if !expiriesDuringHydration.isEmpty {
            expiriesDuringHydration.removeAll()
            load(tracked: trackedShows, repository: repository)
        }
    }

    /// Records one show's result. Returns true when it counts as a failure.
    private func apply(_ result: HydrationResult, unprocessedIDs: inout Set<Int>, refused: inout Bool) -> Bool {
        let showID = result.showID
        let seasons = result.seasons
        unprocessedIDs.remove(showID)
        queuedInRun.remove(showID)
        if seasons?.refused == true {
            refused = true
            // Mark the rest now: a tracked-list change can cancel this run before it
            // reaches them, and the Retry-After hold must keep them waiting too.
            failedHydrationIDs.formUnion(unprocessedIDs)
        }
        if let delay = seasons?.retryAfter {
            retryHold.extend(until: now().addingTimeInterval(delay))
            if seasons?.refused == true { waitingForHoldIDs.formUnion(unprocessedIDs.union([showID])) }
        }

        guard result.show != nil, seasons?.needsRetry != true else {
            failedHydrationIDs.insert(showID)
            if seasons?.retryAfter == nil { waitingForHoldIDs.remove(showID) }
            // A 429 waits for the Retry-After hold; other failures back off.
            failedAt[showID] = seasons?.refused == true ? nil : now()
            // While the show's saved evidence is still within its lease, keep it as it was.
            if let previous = hydratedShowsByID[showID], WatchGuideRelease.hasFreshEvidence(previous, asOf: now()) {
                return true
            }
            // A detail fetched before its seasons failed is kept as checked, so the retry
            // checks only the seasons instead of fetching the detail again.
            if let refresh = result.refresh { noteRefresh(refresh, for: showID) }
            if let hydratedShow = result.show { keep(hydratedShow, seasons) }
            // The current data decides from now on, as before saved state.
            savedDisplay[showID] = nil
            return true
        }

        if let refresh = result.refresh { noteRefresh(refresh, for: showID) }
        if let hydratedShow = result.show { keep(hydratedShow, seasons) }
        // It may have been marked by an earlier refusal in this run while in flight.
        failedHydrationIDs.remove(showID)
        failedAt[showID] = nil
        waitingForHoldIDs.remove(showID)
        if seasons != nil, !result.reusedSeasons { seasonsVerifiedAt[showID] = now() }
        if seasons == nil { seasonsVerifiedAt[showID] = nil }

        let display = liveDisplay(for: showID)
        savedDisplay[showID] = display
        if let entry = entry(for: showID) { onEntryRefreshed?(showID, entry) }
        return false
    }

    private func keep(_ show: Show, _ seasons: WatchGuideRelease.SeasonVerification?) {
        hydratedShowsByID[show.id] = show
        completedSeasonsByID[show.id] = seasons?.completed
        latestCompletedOnByID[show.id] = seasons?.latestCompletedOn
        noteTopics(of: show.id)
    }

    /// Notes what is known about a show from now on. `shown` is what its own page says, which can
    /// be more than was known here.
    private func noteTopics(of showID: Int, shown: Set<String> = []) {
        let time = now()
        var topics = shown
        if let show = hydratedShowsByID[showID] {
            topics.formUnion(LibraryNews.topics(
                for: show, latestComplete: completedSeasonsByID[showID]?.max(), completedOn: latestCompletedOnByID[showID],
                asOf: time
            ))
        }
        // One that is gone for a moment, as when a check failed, is no news when it is back.
        let oldest = time.addingTimeInterval(-Double(LibraryNews.days + 1) * 86_400)
        var known = (newsKnownAt[showID] ?? [:]).filter { topics.contains($0.key) || $0.value > oldest }
        for topic in topics where known[topic] == nil { known[topic] = time }
        newsKnownAt[showID] = known.isEmpty ? nil : known
    }

    private func noteRefresh(_ refresh: ShowDetailRefresh, for showID: Int) {
        if refresh.isFetched {
            lastHydratedAt[showID] = now()
            savedCopyIDs.remove(showID)
            dueIDs.remove(showID)
        } else {
            savedCopyIDs.insert(showID)
        }
    }

    /// Returns true when `guideSections` changed. Unchanged values aren't republished.
    @discardableResult
    private func rebuildSections() -> Bool {
        rebuildListSections()
        return rebuildGuideSections()
    }

    /// `sections` and `summary`, the status-bucket list.
    private func rebuildListSections() {
        let normalizedQuery = searchQuery
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let filteredTrackedShows = trackedShows.filter { tracked in
            guard shelfFilter.includes(tracked.shelf) else {
                return false
            }

            if normalizedQuery.isEmpty {
                return true
            }

            let displayName = hydratedShowsByID[tracked.id]?.name ?? tracked.name
            return displayName.localizedCaseInsensitiveContains(normalizedQuery)
        }

        let items = filteredTrackedShows.map { tracked in
            LibraryDisplayItem(
                tracked: tracked,
                hydratedShow: hydratedShowsByID[tracked.id],
                bucket: bucket(for: tracked)
            )
        }

        let grouped = Dictionary(grouping: items, by: \.bucket)

        let orderedSections = LibraryStatusBucket.allCases.compactMap { bucket -> LibrarySection? in
            guard let bucketItems = grouped[bucket], !bucketItems.isEmpty else {
                return nil
            }

            return LibrarySection(
                bucket: bucket,
                items: sortedItems(bucketItems, for: bucket)
            )
        }

        if !Self.sameDisplay(sections, orderedSections) { sections = orderedSections }
        let newSummary = makeSummary()
        if newSummary != summary { summary = newSummary }
    }

    /// `LibrarySection` equality includes the whole hydrated show; this compares what is listed.
    private static func sameDisplay(_ lhs: [LibrarySection], _ rhs: [LibrarySection]) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { left, right in
            left.bucket == right.bucket && left.items.count == right.items.count
                && zip(left.items, right.items).allSatisfy { $0.tracked == $1.tracked && $0.displayName == $1.displayName && $0.statusLabel == $1.statusLabel }
        }
    }

    private func rebuildGuideSections() -> Bool {
        var groups: [GuideGroup: [GuideItem]] = [:]
        var newsKinds: [Int: LibraryNews.Kind] = [:]
        let now = Date.now

        for tracked in trackedShows {
            let show = hydratedShowsByID[tracked.id] ?? tracked.asSeedShow
            if let news = news(for: tracked.id, show: show) {
                newsKinds[tracked.id] = news.kind
                groups[.newUpdates, default: []].append(GuideItem(
                    show: show, shelf: tracked.shelf, release: news.caption, isReady: news.kind == .isOut, nextDate: nil
                ))
                continue
            }
            // Finished shows skip the readiness lookup: their group doesn't depend on it.
            if tracked.shelf == .finished {
                groups[.finished, default: []].append(GuideItem(
                    show: show, shelf: .finished, release: nil, isReady: false, nextDate: nil
                ))
                continue
            }
            let upcoming = WatchGuideRelease.upcomingEpisode(of: show, asOf: now)
            let display = guideDisplay(for: tracked.id, show: show, now: now)

            let group: GuideGroup
            if tracked.shelf == .watching {
                group = .watching
            } else {
                switch display.state {
                case .ready: group = .readyNow
                case .notYet: group = .notYet
                case .tbd: group = .unknown
                }
            }

            groups[group, default: []].append(GuideItem(
                show: show, shelf: tracked.shelf, release: display.release, isReady: display.state == .ready, nextDate: upcoming
            ))
        }

        let rebuilt = GuideGroup.allCases.compactMap { group -> GuideSection? in
            guard let items = groups[group] else { return nil }
            let ordered = switch group {
            case .newUpdates:
                items.sorted {
                    let left = newsKinds[$0.id]?.rawValue ?? 0, right = newsKinds[$1.id]?.rawValue ?? 0
                    return left != right ? left < right : $0.show.name.localizedStandardCompare($1.show.name) == .orderedAscending
                }
            case .notYet:
                items.sorted { ($0.nextDate ?? .distantFuture) < ($1.nextDate ?? .distantFuture) }
            case .readyNow, .watching, .unknown, .finished:
                items
            }
            return GuideSection(group: group, items: ordered)
        }
        guard rebuilt != guideSections else { return false }
        guideSections = rebuilt
        return true
    }

    /// What puts a show under New updates, or nil. The one place that decides it.
    private func news(for showID: Int, show: Show) -> LibraryNews? {
        // Not `hasFreshEvidence`, which ends when the next episode airs: a season that starts then
        // is just the news here.
        if keepsSavedState(showID) || WatchGuideRelease.isWithinLease(show, asOf: now()), let latest = LibraryNews.latest(
            for: show, latestComplete: completedSeasonsByID[showID]?.max(), completedOn: latestCompletedOnByID[showID],
            openedAt: openedAt[showID], knownAt: newsKnownAt[showID] ?? [:], asOf: now()
        ) { return latest }
        return LibraryNews.arrived(arrivedAlerts[showID], about: show, openedAt: openedAt[showID], asOf: now())
    }

    func isTracking(_ showID: Int) -> Bool {
        trackedShows.contains { $0.id == showID }
    }

    /// Notes that a saved show's page was opened, or shows more than when it was, which takes the
    /// show out of New updates. `shown` is what the page says, by `LibraryNews.topics`.
    func showWasOpened(_ showID: Int, shown: Set<String> = []) {
        guard isTracking(showID) else { return }
        let wasNew = guideSections.first { $0.group == .newUpdates }?.items.contains { $0.id == showID } == true
        noteTopics(of: showID, shown: shown)
        openedAt[showID] = now()
        if rebuildGuideSections() { refreshRevision += 1 }
        onOpened?(wasNew)
    }

    /// Captions such as "starts tomorrow" depend on the day. Needs no network.
    func dayMayHaveChanged() {
        if rebuildGuideSections() { refreshRevision += 1 }
    }

    /// Whether a show is queued in a running refresh or waiting for the scope's first run.
    private func keepsSavedState(_ showID: Int) -> Bool {
        queuedInRun.contains(showID) || awaitingFirstRun.contains(showID)
    }

    /// The saved group and caption while the evidence is fresh, or the show `keepsSavedState`;
    /// otherwise what the current data supports.
    private func guideDisplay(for showID: Int, show: Show, now: Date) -> SavedDisplay {
        if let saved = savedDisplay[showID],
           keepsSavedState(showID) || WatchGuideRelease.hasFreshEvidence(show, asOf: self.now()) {
            return saved
        }
        return liveDisplay(for: show, completedSeasons: completedSeasonsByID[showID] ?? [], now: now)
    }

    private func liveDisplay(for showID: Int) -> SavedDisplay {
        let show = hydratedShowsByID[showID] ?? trackedShows.first { $0.id == showID }?.asSeedShow
        guard let show else { return SavedDisplay(state: .tbd, release: "Schedule unconfirmed") }
        return liveDisplay(for: show, completedSeasons: completedSeasonsByID[showID] ?? [], now: .now)
    }

    /// The group (as a `BingeableState`) and caption the current data supports.
    private func liveDisplay(for show: Show, completedSeasons: Set<Int>, now: Date) -> SavedDisplay {
        let ready = BingeableEvaluator.evaluate(show: show, completedSeasons: completedSeasons) == .ready
        let upcoming = WatchGuideRelease.upcomingEpisode(of: show, asOf: now)
        let release = WatchGuideRelease.description(for: show, completedSeasons: completedSeasons)
            ?? upcoming.map { "Next episode \(DateParsing.mediumDateFormatter.string(from: $0))" }
            ?? "Schedule unconfirmed"
        let state: BingeableState = ready ? .ready : upcoming != nil ? .notYet : .tbd
        return SavedDisplay(state: state, release: release)
    }

    private func bucket(for tracked: TrackedShow) -> LibraryStatusBucket {
        guard let hydratedShow = hydratedShowsByID[tracked.id] else {
            return .unknown
        }

        switch BingeableEvaluator.evaluate(show: hydratedShow, completedSeasons: completedSeasonsByID[tracked.id] ?? []) {
        case .ready:
            return .readyNow
        case .notYet:
            return .notYet
        case .tbd:
            return .unknown
        }
    }

    private func sortedItems(_ items: [LibraryDisplayItem], for bucket: LibraryStatusBucket) -> [LibraryDisplayItem] {
        switch bucket {
        case .readyNow, .unknown:
            return items.sorted { lhs, rhs in
                lhs.tracked.updatedAt > rhs.tracked.updatedAt
            }
        case .notYet:
            return items.sorted { lhs, rhs in
                switch (lhs.nextEpisodeAirDate, rhs.nextEpisodeAirDate) {
                case let (leftDate?, rightDate?):
                    if leftDate != rightDate {
                        return leftDate < rightDate
                    }
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                case (nil, nil):
                    break
                }

                let nameOrder = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
                if nameOrder != .orderedSame {
                    return nameOrder == .orderedAscending
                }

                return lhs.tracked.updatedAt > rhs.tracked.updatedAt
            }
        }
    }

    private func makeSummary() -> LibrarySummary {
        var summary = LibrarySummary()
        summary.totalCount = trackedShows.count
        summary.readyCount = trackedShows.filter { bucket(for: $0) == .readyNow }.count
        summary.watchingCount = trackedShows.filter { $0.shelf == .watching }.count
        summary.waitingCount = trackedShows.filter { $0.shelf == .waiting }.count
        return summary
    }
}

private extension Array {
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0, !isEmpty else {
            return []
        }

        var result: [[Element]] = []
        var index = startIndex

        while index < endIndex {
            let end = self.index(index, offsetBy: size, limitedBy: endIndex) ?? endIndex
            result.append(Array(self[index..<end]))
            index = end
        }

        return result
    }
}

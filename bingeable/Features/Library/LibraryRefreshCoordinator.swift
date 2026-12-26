import Combine
import Foundation
import Network
import os
import SwiftUI
import UIKit

/// Keeps the app-level Library current without the Library being open: loads the saved
/// readiness for the active scope on the first frame, refreshes due shows while the app is
/// active, saves the results, and clears an account's saved state when it signs out.
@MainActor final class LibraryRefreshCoordinator {
    /// Saved shows refreshed per pass. With the pass gap, saved-show refreshes stay at about 40
    /// detail calls an hour, under the server's 60 per install. Unsaved shows aren't capped: the
    /// first launch after the update fetches the whole library once, as the Library always has.
    static let maxSavedRefreshesPerPass = 20
    /// Activation and timer passes are at least this far apart.
    static let minimumPassGap: TimeInterval = 30 * 60
    static let maxJitter: TimeInterval = 30

    private static let signposter = OSSignposter(subsystem: "com.bingeable.library", category: "LibraryReadiness")

    private let viewModel: LibraryViewModel
    private let libraryStore: LibraryStore
    private let repository: any ShowRepository
    /// What passes fetch through, as the person whose library it is (see `startLoad`):
    /// `repository` behind the pacer when one is given. Show Detail and cache clearing don't
    /// wait for the pacer.
    private let pacedRepository: any ShowRepository
    private let persistence: any LibraryReadinessPersisting
    private let isEnabled: Bool
    /// For the row "Because you saved …" on Discover.
    let suggestions: NewestSaveSuggestions
    private let now: () -> Date
    private let sleep: @Sendable (UInt64) async throws -> Void

    /// Device conditions, replaceable in tests. In Low Power Mode or on a constrained network,
    /// shows that are due by age but still have fresh evidence wait.
    var isLowPowerMode: () -> Bool = { ProcessInfo.processInfo.isLowPowerModeEnabled }
    var isNetworkConstrained: () -> Bool
    /// Guest is only confirmed once protected data is readable (before first unlock Firebase
    /// can't see a signed-in account), so guest clean-up waits for it.
    var isProtectedDataAvailable: () -> Bool = { SessionManager.deviceProtectedDataAvailable() }

    private var scopeID: String?
    private var generation = 0
    private var entries: [Int: LibraryReadinessEntry] = [:]
    private var hasUnsavedEntries = false
    private var knownIDs: Set<Int> = []
    private var lastTracked: [TrackedShow] = []
    private var phase: ScenePhase = .inactive
    private var lastPassAt: Date?
    private var passTask: Task<Void, Never>?
    /// A pass stopped by `.background`; the next `.active` resumes it without waiting for the gap.
    private var passWasInterrupted = false
    /// The last pass ended under a Retry-After hold or with refused shows unfetched. It doesn't
    /// count toward the pass gap: the next pass runs when the hold ends.
    private var passWaitsForHold = false
    /// Clearing the previous account's detail cache; the new scope's first pass waits for it.
    private var cacheClearTask: Task<Void, Never>?
    private var timerTask: Task<Void, Never>?
    private var libraryChangeTask: Task<Void, Never>?
    private var itemsSubscription: AnyCancellable?
    private var dayChangeSubscription: AnyCancellable?
    private let pathMonitor = NWPathMonitor()
    private let constrainedFlag = OSAllocatedUnfairLock(initialState: false)

    init(
        viewModel: LibraryViewModel, libraryStore: LibraryStore, repository: any ShowRepository,
        persistence: any LibraryReadinessPersisting, isEnabled: Bool,
        now: @escaping () -> Date, sleep: @escaping @Sendable (UInt64) async throws -> Void,
        pacer: RequestPacer? = nil, suggestionsClient: (any ShowSuggestionsServing)? = nil
    ) {
        self.viewModel = viewModel
        self.libraryStore = libraryStore
        self.repository = repository
        // The app passes a pacer; without one (tests that don't exercise pacing) passes aren't paced.
        pacedRepository = pacer.map { PacedShowRepository(base: repository, pacer: $0) } ?? repository
        self.persistence = persistence
        self.isEnabled = isEnabled
        suggestions = NewestSaveSuggestions(
            client: suggestionsClient, libraryStore: libraryStore, pacer: pacer, hold: viewModel.retryHold,
            now: now, sleep: sleep
        )
        self.now = now
        self.sleep = sleep
        let constrainedFlag = constrainedFlag
        isNetworkConstrained = { constrainedFlag.withLock { $0 } }
        guard isEnabled else { return }

        viewModel.onEntryRefreshed = { [weak self] showID, entry in
            self?.entries[showID] = entry
            self?.hasUnsavedEntries = true
        }
        viewModel.onOpened = { [weak self] wasNew in
            self?.hasUnsavedEntries = true
            // Otherwise it would be listed again if the app was stopped before the next save.
            if wasNew { self?.saveIfNeeded() }
        }
        suggestions.onChange = { [weak self] in
            self?.hasUnsavedEntries = true
            self?.saveIfNeeded(cleansUp: false)
        }
        dayChangeSubscription = NotificationCenter.default
            .publisher(for: UIApplication.significantTimeChangeNotification)
            .sink { [weak viewModel] _ in MainActor.assumeIsolated { viewModel?.dayMayHaveChanged() } }
        libraryStore.didClearGuestShows = { [weak self] added in self?.moveGuestEntries(of: added) }
        // @Published fires before the new items are set, so read them on the next turn.
        itemsSubscription = libraryStore.$items.dropFirst().sink { [weak self] _ in
            self?.libraryChangeTask = Task { @MainActor [weak self] in self?.libraryDidChange() }
        }
        pathMonitor.pathUpdateHandler = { path in
            constrainedFlag.withLock { $0 = path.isConstrained }
        }
        pathMonitor.start(queue: DispatchQueue(label: "LibraryRefreshCoordinator.path", qos: .utility))
    }

    deinit {
        pathMonitor.cancel()
        passTask?.cancel()
        timerTask?.cancel()
        libraryChangeTask?.cancel()
    }

    /// Called with the auth scope (uid or guest) whenever it changes, including at launch.
    func scopeDidChange(to scopeID: String) {
        guard isEnabled, scopeID != self.scopeID else { return }
        let previous = self.scopeID
        generation += 1
        passTask?.cancel()
        passTask = nil
        timerTask?.cancel()
        viewModel.pauseHydration()

        // Leaving an account (sign-out or switch) forgets what it saved. guest→uid keeps guest.
        if let previous, previous != LibraryStore.guestScopeID {
            persistence.remove(scopeID: previous)
            let repository = repository
            let earlier = cacheClearTask
            cacheClearTask = Task {
                await earlier?.value
                await repository.clearCache()
            }
        }

        self.scopeID = scopeID
        viewModel.reset()
        let state = Self.signposter.beginInterval("First-frame readiness load")
        let snapshot = persistence.load(scopeID: scopeID)
        let tracked = libraryStore.allTrackedShows()
        entries = snapshot.entries
        hasUnsavedEntries = false
        lastTracked = tracked
        knownIDs = Set(tracked.map(\.id))
        // Only shows in this scope's library are shown.
        viewModel.restore(openedAt: snapshot.openedAt ?? [:], newsKnownAt: snapshot.newsKnownAt ?? [:])
        viewModel.seed(entries.filter { knownIDs.contains($0.key) }, tracked: tracked)
        suggestions.personDidChange(to: scopeID, saved: snapshot.suggestions)
        Self.signposter.endInterval("First-frame readiness load", state)

        // Settle clean-up: also removes files left by an app killed mid-sign-out.
        if scopeID != LibraryStore.guestScopeID {
            persistence.removeAll(except: scopeID)
        } else if isProtectedDataAvailable() {
            persistence.removeAll(except: nil)
        }

        lastPassAt = nil
        passWasInterrupted = false
        passWaitsForHold = false
        if phase == .active { runPass() }
    }

    func scenePhaseDidChange(_ phase: ScenePhase) {
        self.phase = phase
        guard isEnabled, scopeID != nil else { return }
        switch phase {
        case .active:
            suggestions.appDidBecomeActive()
            viewModel.dayMayHaveChanged()
            guard passTask == nil else { return }
            if !passWasInterrupted, !passWaitsForHold, let lastPassAt,
               now() < lastPassAt.addingTimeInterval(Self.minimumPassGap) {
                scheduleTimer()
            } else {
                runPass()
            }
        case .background:
            timerTask?.cancel()
            if passTask != nil { passWasInterrupted = true }
            passTask?.cancel()
            passTask = nil
            viewModel.pauseHydration()
            suggestions.appDidEnterBackground()
            saveIfNeeded()
        default:
            timerTask?.cancel()
        }
    }

    /// The genre IDs of each saved show, on any shelf. A show is left out until its first complete
    /// check, its seasons included.
    func savedShowGenres() -> [Set<Int>] {
        guard scopeID == libraryStore.activeScopeID else { return [] }
        return libraryStore.allTrackedShows().compactMap { tracked in
            entries[tracked.id].map { Set($0.show.genres.map(\.id)) }
        }
    }

    /// Waits until no refresh pass is running (pending tracked-list changes included). A timer
    /// waiting for the next due show doesn't count.
    func waitForIdleForTesting() async {
        while true {
            if let task = libraryChangeTask {
                libraryChangeTask = nil
                await task.value
                continue
            }
            guard let task = passTask else { return }
            await task.value
            // Keep waiting if a newer pass or a tracked-list change started meanwhile.
            if let current = passTask, current != task { continue }
            if libraryChangeTask != nil { continue }
            return
        }
    }

    /// What was saved about a guest's shows goes with them: to the account for the ones added to
    /// it, so that they aren't all fetched again, and away for the rest.
    private func moveGuestEntries(of added: Set<Int>) {
        if !added.isEmpty, scopeID != nil {
            let guest = persistence.load(scopeID: LibraryStore.guestScopeID)
            // Shown once the change to the library is, right after this.
            entries.merge(guest.entries.filter { added.contains($0.key) }) { own, _ in own }
            viewModel.restore(
                openedAt: (guest.openedAt ?? [:]).filter { added.contains($0.key) },
                newsKnownAt: (guest.newsKnownAt ?? [:]).filter { added.contains($0.key) }
            )
            hasUnsavedEntries = true
            saveIfNeeded()
        }
        persistence.remove(scopeID: LibraryStore.guestScopeID)
    }

    // MARK: - Passes

    private func libraryDidChange() {
        libraryChangeTask = nil
        guard scopeID != nil else { return }
        let tracked = libraryStore.allTrackedShows()
        guard tracked != lastTracked else { return }
        lastTracked = tracked
        suggestions.libraryDidChange()

        // Shows that joined the library show their saved state, if there is one, at once.
        let newIDs = Set(tracked.map(\.id)).subtracting(knownIDs)
        knownIDs.formUnion(newIDs)
        let newEntries = entries.filter { newIDs.contains($0.key) }
        viewModel.seed(newEntries, tracked: tracked)
        // A show missing data it needs now (newly added with nothing saved, or moved back to an
        // active shelf without seasons) skips the pass gap, unless it is backing off after a failure.
        guard phase == .active, newIDs.count > newEntries.count || viewModel.needsPromptRefresh(tracked) else {
            if phase == .active, passTask == nil { scheduleTimer() }
            return
        }
        // The run in progress has the old list; restart it with the new one.
        viewModel.pauseHydration()
        runPass()
    }

    private func runPass() {
        guard phase == .active else { return }
        timerTask?.cancel()
        passTask?.cancel()
        passWasInterrupted = false
        let generation = generation
        // The first pass after leaving an account waits for its detail cache to be cleared.
        let pendingClear = cacheClearTask
        if pendingClear == nil { startLoad() }
        passTask = Task(priority: .utility) { [weak self] in
            if let pendingClear {
                await pendingClear.value
                guard let self, !Task.isCancelled, generation == self.generation, self.phase == .active else { return }
                self.cacheClearTask = nil
                self.startLoad()
            }
            // A tracked-list change can restart the run, so wait until none is left.
            while let viewModel = self?.viewModel, viewModel.isRefreshing {
                await viewModel.waitForHydration()
                if Task.isCancelled { return }
            }
            self?.passDidFinish(generation)
        }
    }

    private func startLoad() {
        guard let scopeID else { return }
        viewModel.load(
            tracked: libraryStore.allTrackedShows(),
            repository: PersonalShowRepository(base: pacedRepository, scopeID: scopeID), limit: Self.maxSavedRefreshesPerPass,
            skipFreshDue: isLowPowerMode() || isNetworkConstrained(), respectingBackoff: true, priority: .utility
        )
    }

    private func passDidFinish(_ generation: Int) {
        guard generation == self.generation else { return }
        passTask = nil
        // A pass cut short by a 429 isn't a completed pass; the timer waits for the hold instead.
        passWaitsForHold = viewModel.isWaitingForRetryAfter
        if !passWaitsForHold { lastPassAt = now() }
        saveIfNeeded()
        scheduleTimer()
    }

    /// Sleeps until the next show is due (not before the pass gap or a Retry-After hold ends),
    /// plus a little jitter, then runs a pass.
    private func scheduleTimer() {
        timerTask?.cancel()
        timerTask = nil
        guard phase == .active, let due = viewModel.nextDueDate() else { return }
        var target = due
        if let lastPassAt, !passWaitsForHold { target = max(target, lastPassAt.addingTimeInterval(Self.minimumPassGap)) }
        if let hold = viewModel.retryNotBefore { target = max(target, hold) }
        let delay = max(0, target.timeIntervalSince(now())) + Double.random(in: 0...Self.maxJitter)
        let sleep = sleep
        let generation = generation
        timerTask = Task { [weak self] in
            do { try await sleep(UInt64(delay * 1_000_000_000)) } catch { return }
            guard let self, !Task.isCancelled, generation == self.generation, self.phase == .active else { return }
            // Woken early: leave it to the next activation or change instead of looping.
            guard self.now() >= target else { return }
            self.timerTask = nil
            self.runPass()
        }
    }

    /// Cleaning up leaves out what is known about shows that aren't in the library. A change of the
    /// suggestions alone doesn't: the library can be missing shows while its file can't be opened.
    private func saveIfNeeded(cleansUp: Bool = true) {
        guard hasUnsavedEntries, let scopeID else { return }
        hasUnsavedEntries = false
        let tracked = Set(libraryStore.allTrackedShows().map(\.id))
        let isKept = { (id: Int) in !cleansUp || tracked.contains(id) }
        entries = entries.filter { isKept($0.key) }
        // Older ones no longer hide anything.
        let oldest = now().addingTimeInterval(-Double(LibraryNews.days + 1) * 86_400)
        persistence.save(
            LibraryReadinessSnapshot(
                version: LibraryReadinessSnapshot.currentVersion, scopeKey: scopeID, entries: entries,
                openedAt: viewModel.openedAt.filter { $0.value > oldest && isKept($0.key) },
                newsKnownAt: viewModel.newsKnownAt.filter { isKept($0.key) },
                suggestions: suggestions.toKeep
            ),
            scopeID: scopeID
        )
    }
}

extension EnvironmentValues {
    /// The app's own. Nil in previews.
    @Entry var libraryRefreshCoordinator: LibraryRefreshCoordinator?
}

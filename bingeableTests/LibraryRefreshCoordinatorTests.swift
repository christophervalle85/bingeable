import Combine
import CryptoKit
import Foundation
import SwiftData
import SwiftUI
import Testing
@testable import bingeable

// The app-level refresh owner. Every test has its own SwiftData container,
// readiness directory, clock, sleeper and repository; nothing touches the network.

private let day: TimeInterval = 86_400
private let hour: TimeInterval = 3_600

/// A clock the coordinator and view model read. Starts at the real time, because the view model
/// still evaluates readiness against `Date.now`.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ start: Date) { value = start }
    var now: Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
}

/// How long any wait in these tests may take before it counts as a failure. Generous for a
/// loaded simulator; a regression fails here instead of hanging the run.
private let waitDeadline: Duration = .seconds(5)

/// A `ShowRepository` that records every call, can hold detail calls at a gate, and can fail
/// one show's detail with a chosen error or answer it with a saved copy and a fallback error.
/// Seasons answer with complete, already-aired episodes for every season whose air date has passed.
///
/// A call held at the gate never waits past `waitDeadline` (it is let through and an issue is
/// recorded), and, unless the gate was closed with `honoringCancellation: false`, ends with
/// `CancellationError` as soon as its task is cancelled.
private actor FakeRepository: ShowRepository {
    private var details: [Int: Show]
    /// Show ID to its aired seasons' episode counts, worked out on the main actor (`Show` is main-actor isolated).
    private let airedSeasons: [Int: [Int: Int]]
    private var detailFailures: [Int: any Error] = [:]
    private var fallbackErrors: [Int: any Error] = [:]
    private(set) var detailCalls: [Int] = []
    private(set) var seasonCalls: [Int] = []
    private(set) var clearCacheCalls = 0
    /// When every episode of a show's seasons aired, if not long ago.
    private var airDates: [Int: Date] = [:]
    func air(_ showID: Int, on date: Date) { airDates[showID] = date }
    /// Shows whose last episodes aren't marked as finales, or whose others aired a week earlier.
    private var unmarked: Set<Int> = []
    private var weekly: Set<Int> = []
    func markFinale(_ showID: Int, _ isMarked: Bool) { if isMarked { unmarked.remove(showID) } else { unmarked.insert(showID) } }
    func airWeekly(_ showID: Int, endingOn date: Date) {
        airDates[showID] = date
        weekly.insert(showID)
    }
    /// What the source says about a show from now on. Its seasons stay as they were.
    func update(_ show: Show, id: Int) { details[id] = show }
    /// Gated calls that went on to return (or throw their configured failure) after the gate opened.
    private(set) var gatedReturns = 0
    /// Gated calls that had to be let through by the deadline.
    private(set) var deadlineExpiries = 0
    private var gateOpen = true
    private var gateHonorsCancellation = true
    private var gated: [UUID: CheckedContinuation<Void, Never>] = [:]

    @MainActor init(_ shows: [Show]) {
        details = Dictionary(uniqueKeysWithValues: shows.map { ($0.id, $0) })
        airedSeasons = Dictionary(uniqueKeysWithValues: shows.map { show in
            let aired = (show.seasons ?? []).filter { ($0.episodeCount ?? 0) > 0 && $0.airDate.map { $0 < .now } != false }
            return (show.id, Dictionary(uniqueKeysWithValues: aired.map { ($0.seasonNumber, $0.episodeCount ?? 0) }))
        })
    }

    func fail(_ showID: Int, with error: (any Error)?) { detailFailures[showID] = error }
    /// Calls to `refreshShowDetail` in the order they arrived, with the test clock's time when a
    /// clock was given.
    private(set) var detailCallTimes: [Date] = []
    private var callClock: TestClock?
    private var nthCallFailures: [Int: any Error] = [:]
    private var everyCallFailure: (any Error)?
    private var seasonFailures: [Int: any Error] = [:]
    func record(with clock: TestClock) { callClock = clock }
    /// Fails the `number`th detail call (1-based, in arrival order), whichever show it is for.
    func failCall(_ number: Int, with error: any Error) { nthCallFailures[number] = error }
    /// Fails every detail call, like a server that keeps refusing.
    func failEveryCall(with error: (any Error)?) { everyCallFailure = error }
    func failSeasons(_ showID: Int, with error: (any Error)?) { seasonFailures[showID] = error }
    private var seasonFailureOnCall: (number: Int, error: any Error)?
    /// Fails the season calls of whichever show gets the `number`th detail call.
    func failSeasonsAfterCall(_ number: Int, with error: any Error) { seasonFailureOnCall = (number, error) }
    func clearFailures() {
        detailFailures.removeAll()
        nthCallFailures.removeAll()
        everyCallFailure = nil
        seasonFailures.removeAll()
        seasonFailureOnCall = nil
    }
    /// Answers `refreshShowDetail` with the show and this fallback error, as the real repository
    /// does when a fetch fails and it serves its saved copy.
    func serveSavedCopy(_ showID: Int, fallbackError: (any Error)?) { fallbackErrors[showID] = fallbackError }
    func detailCalls(for showID: Int) -> Int { detailCalls.filter { $0 == showID }.count }

    /// `honoringCancellation: false` lets a held call return its answer after its task was
    /// cancelled, like a response that arrives after the caller gave up.
    func closeGate(honoringCancellation: Bool = true) {
        gateOpen = false
        gateHonorsCancellation = honoringCancellation
    }

    func openGate() {
        gateOpen = true
        let waiting = gated
        gated.removeAll()
        waiting.values.forEach { $0.resume() }
    }

    private func release(_ id: UUID, expired: Bool) {
        guard let continuation = gated.removeValue(forKey: id) else { return }
        if expired {
            deadlineExpiries += 1
            Issue.record("A detail call was held at the gate past the deadline")
        }
        continuation.resume()
    }

    func trendingShows() async throws -> [Show] { [] }
    func popularShows() async throws -> [Show] { [] }
    func searchShows(query _: String) async throws -> [Show] { [] }
    func watchProviders(showID _: Int) async throws -> [WatchProvider] { [] }
    func clearCache() async { clearCacheCalls += 1 }

    func showDetail(showID: Int) async throws -> Show {
        try await detail(showID).show
    }

    func refreshShowDetail(showID: Int) async throws -> ShowDetailRefresh {
        try await detail(showID)
    }

    private func detail(_ showID: Int) async throws -> ShowDetailRefresh {
        detailCalls.append(showID)
        if let callClock { detailCallTimes.append(callClock.now) }
        let number = detailCalls.count
        if let failure = seasonFailureOnCall, failure.number == number { seasonFailures[showID] = failure.error }
        if !gateOpen {
            try await holdAtGate()
            gatedReturns += 1
        }
        if let failure = nthCallFailures[number] ?? everyCallFailure ?? detailFailures[showID] { throw failure }
        guard let show = details[showID] else { throw CatalogShowDetailError.notFound }
        return ShowDetailRefresh(show: show, fallbackError: fallbackErrors[showID])
    }

    private func holdAtGate() async throws {
        let id = UUID()
        let honorsCancellation = gateHonorsCancellation
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if honorsCancellation && Task.isCancelled {
                    continuation.resume()
                    return
                }
                gated[id] = continuation
                Task { [weak self] in
                    try? await Task.sleep(for: waitDeadline)
                    await self?.release(id, expired: true)
                }
            }
        } onCancel: {
            if honorsCancellation { Task { await self.release(id, expired: false) } }
        }
        if honorsCancellation { try Task.checkCancellation() }
    }

    func seasonEpisodes(showID: Int, seasonNumber: Int) async throws -> [ShowEpisode] {
        seasonCalls.append(showID)
        if let failure = seasonFailures[showID] { throw failure }
        guard let count = airedSeasons[showID]?[seasonNumber] else { return [] }
        return (1...count).map { number in
            var date = airDates[showID] ?? .distantPast
            if weekly.contains(showID), number < count { date -= 7 * day }
            return ShowEpisode(episodeNumber: number, name: "Episode \(number)", airDate: date, overview: "",
                               runtimeMinutes: 40, seasonNumber: seasonNumber,
                               episodeType: number == count && !unmarked.contains(showID) ? "finale" : "standard")
        }
    }
}

/// The real file store in a temporary directory, with every call recorded.
@MainActor
private final class RecordingPersistence: LibraryReadinessPersisting {
    let store: LibraryReadinessStore
    private(set) var loads: [String] = []
    private(set) var saves: [String] = []
    private(set) var removes: [String] = []
    private(set) var removeAlls: [String?] = []

    init(directory: URL) { store = LibraryReadinessStore(directory: directory) }

    func load(scopeID: String) -> LibraryReadinessSnapshot {
        loads.append(scopeID)
        return store.load(scopeID: scopeID)
    }
    func save(_ snapshot: LibraryReadinessSnapshot, scopeID: String) {
        saves.append(scopeID)
        store.save(snapshot, scopeID: scopeID)
    }
    func remove(scopeID: String) {
        removes.append(scopeID)
        store.remove(scopeID: scopeID)
    }
    func removeAll(except activeScopeID: String?) {
        removeAlls.append(activeScopeID)
        store.removeAll(except: activeScopeID)
    }
}

@MainActor
private final class Flag {
    var isSet = false
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
final class LibraryRefreshCoordinatorTests {
    private let directory: URL
    private let container: ModelContainer
    private let libraryStore: LibraryStore
    private let start: Date
    private let clock: TestClock
    private let sleeper = ManualSleeper()

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LibraryRefreshCoordinator-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        container = try ModelContainer(for: TrackedShowEntity.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        libraryStore = LibraryStore(context: container.mainContext)
        start = Date(timeIntervalSince1970: Date.now.timeIntervalSince1970.rounded(.down))
        clock = TestClock(start)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - AC 1: the first frame is final

    @Test("AC 1: right after scopeDidChange the groups are final, nothing awaits updates, and shows that aren't due make no calls")
    func firstFrameIsFinal() async throws {
        let ready = endedShow(1, fetched: start - hour)
        let comingUp = comingUpShow(2, fetched: start - hour)
        let watching = endedShow(3, fetched: start - hour)
        let persistence = persisted("uid-alice", [
            entry(ready, checked: start - hour, completed: [1]),
            entry(comingUp, checked: start - hour, completed: []),
            entry(watching, checked: start - hour, completed: [1])
        ])
        track("uid-alice", [ready, comingUp], shelf: .waiting)
        track("uid-alice", [watching], shelf: .watching)
        let repository = FakeRepository([ready, comingUp, watching])
        await repository.closeGate()
        let (viewModel, coordinator) = make(repository: repository, persistence: persistence)

        coordinator.scopeDidChange(to: "uid-alice")

        // Synchronously, before any network: every saved show is in its final group.
        #expect(groups(viewModel) == [.readyNow: [3, 1], .notYet: [2]])
        #expect(groups(viewModel)[.unknown] == nil)

        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.detailCalls.isEmpty)
        #expect(await repository.seasonCalls.isEmpty)
        #expect(groups(viewModel) == [.readyNow: [3, 1], .notYet: [2]])
    }

    @Test("AC 1: while a due show's refresh is held, the saved groups stay on screen and the shows that aren't due make no calls")
    func firstFrameHoldsWhileDueShowIsBlocked() async throws {
        let fresh = endedShow(1, fetched: start - hour)
        let due = airingShow(2, fetched: start - 25 * hour)
        let persistence = persisted("uid-alice", [
            entry(fresh, checked: start - hour, completed: [1]),
            entry(due, checked: start - 25 * hour, completed: [1])
        ])
        track("uid-alice", [fresh, due], shelf: .waiting)
        let repository = FakeRepository([fresh, due])
        await repository.closeGate()
        let (viewModel, coordinator) = make(repository: repository, persistence: persistence)

        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        try await waitUntil("1 detail call(s)") { await repository.detailCalls.count >= 1 }

        #expect(await repository.detailCalls == [2])
        #expect(Set(groups(viewModel)[.readyNow] ?? []) == [1, 2])
        #expect(groups(viewModel)[.unknown] == nil)

        await repository.openGate()
        await idle(coordinator)
        #expect(await repository.detailCalls(for: 1) == 0)
    }

    // MARK: - AC 2: refresh without opening the Library

    @Test("AC 2: an airing show checked 25 h ago is refreshed on .active without the Library shown, and its saved entry is updated")
    func airingShowRefreshedOnActivation() async throws {
        let checked = start - 25 * hour
        let airing = airingShow(7, fetched: checked)
        var known = entry(airing, checked: checked, completed: [1])
        known.latestCompletedOn = start - day
        let persistence = persisted("uid-alice", [known])
        track("uid-alice", [airing], shelf: .waiting)
        let refreshed = airingShow(7, fetched: start - 60)
        let repository = FakeRepository([refreshed])
        let (_, coordinator) = make(repository: repository, persistence: persistence)

        coordinator.scopeDidChange(to: "uid-alice")
        #expect(await repository.detailCalls.isEmpty)

        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        persistence.store.flushForTesting()

        #expect(await repository.detailCalls == [7])
        // Only the evidence time changed, so the seasons verified 25 h ago are reused (AC 10).
        #expect(await repository.seasonCalls.isEmpty)
        let saved = try #require(LibraryReadinessStore(directory: directory).load(scopeID: "uid-alice").entries[7])
        #expect(saved.lastCheckedAt > checked)
        #expect(saved.lastCheckedAt >= start)
        #expect(saved.show.evidenceFetchedAt == refreshed.evidenceFetchedAt)
        #expect(saved.completedSeasons == [1])
    }

    @Test("AC 2: nothing runs until the scene is active, and a background scene starts nothing")
    func passesOnlyWhileActive() async throws {
        let checked = start - 25 * hour
        let airing = airingShow(7, fetched: checked)
        let persistence = persisted("uid-alice", [entry(airing, checked: checked, completed: [1])])
        track("uid-alice", [airing], shelf: .waiting)
        let repository = FakeRepository([airing])
        let (_, coordinator) = make(repository: repository, persistence: persistence)

        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.inactive)
        coordinator.scenePhaseDidChange(.background)
        await idle(coordinator)
        #expect(await repository.detailCalls.isEmpty)

        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.detailCalls == [7])
    }

    // MARK: - Saved shows' genres

    @Test("Saved shows' genres are known at launch, on every shelf, and follow saves and removals once fetched")
    func savedShowGenresFollowTheLibrary() async throws {
        let waiting = endedShow(1, fetched: start - hour, genres: [80, 18])
        let finished = endedShow(2, fetched: start - hour, genres: [80])
        let removedBefore = endedShow(3, fetched: start - hour, genres: [35])
        let persistence = persisted("guest", [waiting, finished, removedBefore].map { entry($0, checked: start - hour, completed: [1]) })
        track("guest", [waiting], shelf: .waiting)
        track("guest", [finished], shelf: .finished)
        let new = endedShow(4, fetched: start, genres: [9648])
        let (_, coordinator) = make(repository: FakeRepository([waiting, finished, new]), persistence: persistence)
        #expect(coordinator.savedShowGenres() == [])

        coordinator.scopeDidChange(to: "guest")
        #expect(Set(coordinator.savedShowGenres()) == [[80, 18], [80]])

        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        track("guest", [new], shelf: .waiting)
        #expect(coordinator.savedShowGenres().count == 2, "Its details aren't here yet")
        try await waitUntil("the new show's genres") { coordinator.savedShowGenres().contains([9648]) }

        libraryStore.remove(showID: 1)
        #expect(Set(coordinator.savedShowGenres()) == [[80], [9648]])
    }

    @Test("Another account, or a guest after signing out, never gets the old account's genres", arguments: ["guest", "uid-bob"])
    func savedShowGenresLeaveWithTheAccount(next: String) async throws {
        let alice = endedShow(1, fetched: start - hour, genres: [80])
        let persistence = persisted("uid-alice", [entry(alice, checked: start - hour, completed: [1])])
        track("uid-alice", [alice], shelf: .waiting)
        // The next person saved the same show, but nothing is known about it for them yet.
        track(next, [alice], shelf: .waiting)
        libraryStore.setActiveScope("uid-alice")
        let (_, coordinator) = make(repository: FakeRepository([alice]), persistence: persistence)
        coordinator.scopeDidChange(to: "uid-alice")
        #expect(coordinator.savedShowGenres() == [[80]])

        libraryStore.setActiveScope(next)
        #expect(coordinator.savedShowGenres() == [], "Also in the moment before the coordinator is told")
        coordinator.scopeDidChange(to: next)
        #expect(coordinator.savedShowGenres() == [])
    }

    // MARK: - AC 5: clearing on account change (coordinator part)

    @Test("AC 5: uid → guest and A → B delete the old file and in-memory state; a save queued just before can't bring it back",
          arguments: ["guest", "uid-bob"])
    func leavingUIDClearsItsState(next: String) async throws {
        let alice = endedShow(1, fetched: start - hour)
        let bob = endedShow(2, fetched: start - hour)
        let persistence = RecordingPersistence(directory: directory)
        persistence.store.save(snapshot("uid-alice", [entry(alice, checked: start - hour, completed: [1])]), scopeID: "uid-alice")
        // Guest keeps a file across accounts. Another account's file can't exist here: settling on
        // Alice deletes it (see settleCleanUpRemovesLeftoverUIDFile), so Bob starts with nothing saved.
        if next == LibraryStore.guestScopeID {
            persistence.store.save(snapshot(next, [entry(bob, checked: start - hour, completed: [1])]), scopeID: next)
        }
        persistence.store.flushForTesting()
        track("uid-alice", [alice], shelf: .waiting)
        track(next, [bob], shelf: .waiting)
        let repository = FakeRepository([alice, bob])
        let (viewModel, coordinator) = make(repository: repository, persistence: persistence)

        libraryStore.setActiveScope("uid-alice")
        coordinator.scopeDidChange(to: "uid-alice")
        #expect(groups(viewModel) == [.readyNow: [1]])

        // A write for Alice still queued when the scope changes.
        persistence.store.save(snapshot("uid-alice", [entry(alice, checked: start, completed: [1])]), scopeID: "uid-alice")
        libraryStore.setActiveScope(next)
        coordinator.scopeDidChange(to: next)
        persistence.store.flushForTesting()

        #expect(persistence.removes.contains("uid-alice"))
        #expect(!fileExists("uid-alice"))
        #expect(fileExists(next) == (next == LibraryStore.guestScopeID))
        // Alice's shows are gone from memory; only the next scope's show is on screen, in its saved
        // group for guest and awaiting its first check for Bob.
        #expect(groups(viewModel) == (next == LibraryStore.guestScopeID ? [.readyNow: [2]] : [.unknown: [2]]))
        #expect(!viewModel.guideSections.flatMap(\.items).contains { $0.id == 1 })
        // Leaving an account also clears the shared show-detail cache (spec R6, D2).
        try await waitUntil("the shared cache to be cleared") { await repository.clearCacheCalls == 1 }
    }

    @Test("AC 5: guest → uid deletes nothing")
    func guestToUIDKeepsEverything() async throws {
        let guestShow = endedShow(1, fetched: start - hour)
        let aliceShow = endedShow(2, fetched: start - hour)
        // Only guest has a file: a uid file left over while guest is confirmed is clean-up's to delete.
        let persistence = persisted("guest", [entry(guestShow, checked: start - hour, completed: [1])])
        track("guest", [guestShow], shelf: .waiting)
        track("uid-alice", [aliceShow], shelf: .waiting)
        let repository = FakeRepository([guestShow, aliceShow])
        let (viewModel, coordinator) = make(repository: repository, persistence: persistence)

        libraryStore.setActiveScope("guest")
        coordinator.scopeDidChange(to: "guest")
        #expect(groups(viewModel) == [.readyNow: [1]])

        libraryStore.setActiveScope("uid-alice")
        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        persistence.store.flushForTesting()

        #expect(persistence.removes.isEmpty)
        #expect(fileExists("guest"))
        #expect(LibraryReadinessStore(directory: directory).load(scopeID: "guest").entries[1] != nil)
        // Alice's show had nothing saved, so it was fetched and saved under her scope.
        #expect(await repository.detailCalls == [2])
        #expect(fileExists("uid-alice"))
        #expect(groups(viewModel) == [.readyNow: [2]])
        #expect(await repository.clearCacheCalls == 0)
    }

    @Test("AC 5: once the scope settles on a uid, a leftover file from another account is deleted; guest and the active one stay")
    func settleCleanUpRemovesLeftoverUIDFile() async throws {
        let persistence = RecordingPersistence(directory: directory)
        for scope in ["guest", "uid-alice", "uid-killed-mid-sign-out"] {
            persistence.store.save(snapshot(scope, [entry(endedShow(1, fetched: start - hour), checked: start - hour, completed: [1])]),
                                   scopeID: scope)
        }
        persistence.store.flushForTesting()
        let repository = FakeRepository([])
        let (_, coordinator) = make(repository: repository, persistence: persistence)

        libraryStore.setActiveScope("uid-alice")
        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        persistence.store.flushForTesting()

        #expect(persistence.removeAlls.contains("uid-alice"))
        #expect(!fileExists("uid-killed-mid-sign-out"))
        #expect(fileExists("uid-alice"))
        #expect(fileExists("guest"))
    }

    @Test("AC 5: settling on guest cleans up leftover account files only once protected data is readable",
          arguments: [true, false])
    func guestSettleCleanUpWaitsForProtectedData(available: Bool) async throws {
        let persistence = RecordingPersistence(directory: directory)
        for scope in ["guest", "uid-leftover"] {
            persistence.store.save(snapshot(scope, [entry(endedShow(1, fetched: start - hour), checked: start - hour, completed: [1])]),
                                   scopeID: scope)
        }
        persistence.store.flushForTesting()
        let (_, coordinator) = make(repository: FakeRepository([]), persistence: persistence, protectedDataAvailable: available)

        libraryStore.setActiveScope("guest")
        coordinator.scopeDidChange(to: "guest")
        persistence.store.flushForTesting()

        #expect(fileExists("guest"))
        #expect(fileExists("uid-leftover") == !available)
        #expect(persistence.removes.isEmpty)
    }

    @Test("AC 5: a refresh result that finishes after the scope changed is dropped", arguments: ["guest", "uid-bob"])
    func lateResultForOldScopeIsDropped(next: String) async throws {
        let checked = start - 25 * hour
        let alice = airingShow(1, fetched: checked)
        let persistence = persisted("uid-alice", [entry(alice, checked: checked, completed: [1])])
        track("uid-alice", [alice], shelf: .waiting)
        // Guest tracks the same show, saved as awaiting updates and not due, so a result that leaked
        // across scopes would change what it shows. (Bob can't have a file: Alice's settle removes it.)
        let guestEntry = entry(endedShow(1, fetched: start - hour), checked: start - hour, completed: [],
                               state: .tbd, release: "Schedule unconfirmed")
        if next == LibraryStore.guestScopeID {
            persistence.store.save(snapshot(next, [guestEntry]), scopeID: next)
            persistence.store.flushForTesting()
            track(next, [endedShow(1, fetched: start - hour)], shelf: .waiting)
        }
        let repository = FakeRepository([airingShow(1, fetched: start - 60)])
        // Alice's answer arrives after her run was cancelled, as a slow response would.
        await repository.closeGate(honoringCancellation: false)
        let (viewModel, coordinator) = make(repository: repository, persistence: persistence)
        var refreshedAfterSwitch: [Int] = []
        var switched = false
        let forward = viewModel.onEntryRefreshed
        viewModel.onEntryRefreshed = { showID, entry in
            if switched { refreshedAfterSwitch.append(showID) }
            forward?(showID, entry)
        }

        libraryStore.setActiveScope("uid-alice")
        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        try await waitUntil("Alice's call to reach the gate") { await repository.detailCalls.count >= 1 }

        // Hold on to Alice's run before the switch replaces it, to await its end below.
        let (started, signal) = AsyncStream<Void>.makeStream()
        let aliceRun = Task { @MainActor in
            signal.yield()
            await viewModel.waitForHydration()
        }
        await bounded("the wait on Alice's run to start") { for await _ in started { break } }

        libraryStore.setActiveScope(next)
        coordinator.scopeDidChange(to: next)
        switched = true
        await repository.openGate()
        await bounded("Alice's run") { await aliceRun.value }
        await idle(coordinator)
        persistence.store.flushForTesting()

        // The late answer really arrived, and nothing took it in.
        #expect(await repository.gatedReturns == 1)
        #expect(refreshedAfterSwitch.isEmpty)
        #expect(await repository.detailCalls == [1])
        #expect(!fileExists("uid-alice"))
        #expect(persistence.saves.allSatisfy { $0 == next })
        if next == LibraryStore.guestScopeID {
            #expect(groups(viewModel) == [.unknown: [1]])
            #expect(item(1, in: viewModel)?.release == "Schedule unconfirmed")
            let kept = try #require(LibraryReadinessStore(directory: directory).load(scopeID: next).entries[1])
            #expect(kept.lastCheckedAt == guestEntry.lastCheckedAt)
            #expect(kept.savedState == .tbd)
            #expect(kept.show.evidenceFetchedAt == guestEntry.show.evidenceFetchedAt)
        } else {
            #expect(viewModel.guideSections.isEmpty)
            #expect(LibraryReadinessStore(directory: directory).load(scopeID: next).entries.isEmpty)
        }
    }

    // MARK: - AC 6: no flash while pending

    @Test("AC 6: a saved Ready show with expired evidence stays Ready while pending; after a failed refresh it awaits updates and the banner shows")
    func expiredReadyShowHoldsThenDropsOnFailure() async throws {
        // Airing tier, evidence 3 days old: past the 2-day lease.
        let checked = start - 3 * day
        let expired = airingShow(4, fetched: checked)
        #expect(!WatchGuideRelease.hasFreshEvidence(expired))
        let savedEntry = entry(expired, checked: checked, completed: [1], state: .ready, release: "Season 1 complete")
        let persistence = persisted("uid-alice", [savedEntry])
        track("uid-alice", [expired], shelf: .waiting)
        let repository = FakeRepository([expired])
        await repository.fail(4, with: URLError(.notConnectedToInternet))
        await repository.closeGate()
        let (viewModel, coordinator) = make(repository: repository, persistence: persistence)

        // As at launch with the scene already active: the scope and the activation arrive in one
        // turn, so the show is queued in the pass before anything is drawn (fix F1).
        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        #expect(groups(viewModel) == [.readyNow: [4]])
        #expect(item(4, in: viewModel)?.release == "Season 1 complete")

        try await waitUntil("1 detail call(s)") { await repository.detailCalls.count >= 1 }
        #expect(groups(viewModel) == [.readyNow: [4]])
        #expect(item(4, in: viewModel)?.release == "Season 1 complete")
        #expect(viewModel.hydrationErrorMessage == nil)

        await repository.openGate()
        await idle(coordinator)
        #expect(groups(viewModel) == [.unknown: [4]])
        #expect(viewModel.hydrationErrorMessage != nil)
    }

    // MARK: - AC 7 and 8: minimal motion

    @Test("AC 7: a show with no saved state awaits updates, then moves once: one publish and refreshRevision + 1")
    func unsavedShowMovesOnce() async throws {
        let saved = endedShow(1, fetched: start - hour)
        let newShow = endedShow(2, fetched: start - 60)
        let persistence = persisted("uid-alice", [entry(saved, checked: start - hour, completed: [1])])
        track("uid-alice", [saved, newShow], shelf: .waiting)
        let repository = FakeRepository([saved, newShow])
        let (viewModel, coordinator) = make(repository: repository, persistence: persistence)

        coordinator.scopeDidChange(to: "uid-alice")
        #expect(groups(viewModel) == [.readyNow: [1], .unknown: [2]])

        let revision = viewModel.refreshRevision
        var publishes = 0
        let subscription = viewModel.$guideSections.dropFirst().sink { _ in publishes += 1 }
        defer { subscription.cancel() }

        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)

        #expect(await repository.detailCalls == [2])
        #expect(Set(groups(viewModel)[.readyNow] ?? []) == [1, 2])
        #expect(groups(viewModel)[.unknown] == nil)
        #expect(publishes == 1)
        #expect(viewModel.refreshRevision == revision + 1)
    }

    @Test("AC 7: shows with no saved state are fetched before expired ones")
    func unsavedShowsAreFetchedFirst() async throws {
        // Five expired saved shows (more than one chunk of four), then one never seen before,
        // tracked last so the library order alone would put it at the end.
        let expired = (11...15).map { airingShow($0, fetched: start - 3 * day) }
        let newShow = endedShow(20, fetched: start - 60)
        let persistence = persisted("uid-alice", expired.map { entry($0, checked: start - 3 * day, completed: [1]) })
        track("uid-alice", [newShow], shelf: .waiting)
        track("uid-alice", expired, shelf: .waiting)
        let repository = FakeRepository(expired + [newShow])
        let (_, coordinator) = make(repository: repository, persistence: persistence)

        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)

        let calls = await repository.detailCalls
        #expect(Set(calls) == Set(expired.map(\.id) + [20]))
        let position = try #require(calls.firstIndex(of: 20))
        #expect(position < 4)
    }

    @Test("AC 8: a refresh that changes nothing publishes nothing")
    func unchangedRefreshPublishesNothing() async throws {
        // Due (airing, checked 25 h ago); the server answers with the same detail and evidence time.
        let checked = start - 25 * hour
        let airing = airingShow(5, fetched: checked)
        let persistence = persisted("uid-alice", [entry(airing, checked: checked, completed: [1])])
        track("uid-alice", [airing], shelf: .waiting)
        let repository = FakeRepository([airing])
        let (viewModel, coordinator) = make(repository: repository, persistence: persistence)

        coordinator.scopeDidChange(to: "uid-alice")
        let before = viewModel.guideSections.map { ($0.group, $0.items.map(\.id)) }
        let revision = viewModel.refreshRevision
        var publishes = 0
        let subscription = viewModel.$guideSections.dropFirst().sink { _ in publishes += 1 }
        defer { subscription.cancel() }

        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)

        #expect(await repository.detailCalls == [5])
        #expect(publishes == 0)
        #expect(viewModel.refreshRevision == revision)
        #expect(viewModel.guideSections.map { ($0.group, $0.items.map(\.id)) }.elementsEqual(before) { $0 == $1 })
    }

    // MARK: - AC 9: Retry-After

    @Test("AC 9: after a 429, neither the timer nor an activation refreshes until Retry-After passes")
    func retryAfterBlocksTimerAndActivation() async throws {
        let checked = start - 25 * hour
        let airing = airingShow(9, fetched: checked)
        let persistence = persisted("uid-alice", [entry(airing, checked: checked, completed: [1])])
        track("uid-alice", [airing], shelf: .waiting)
        let repository = FakeRepository([airing])
        // A hold longer than the 30-minute pass gap, so the gap alone can't explain a skipped pass.
        await repository.fail(9, with: CatalogShowDetailError.rateLimited(retryAfter: 3_600))
        let (_, coordinator) = make(repository: repository, persistence: persistence)

        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.detailCalls == [9])
        await repository.fail(9, with: nil)

        // The timer for the still-due show is set no earlier than the end of the hold.
        try await waitUntil("the timer to sleep") { await sleeper.requested.count >= 1 }
        let timer = try #require(await sleeper.requested.last)
        #expect(Double(timer) >= 3_600 * 1e9)

        // Woken past the pass gap but inside the hold, the timer starts nothing.
        clock.advance(31 * 60)
        await sleeper.releaseAll()
        for _ in 0..<20 { await Task.yield() }
        await idle(coordinator)
        #expect(await repository.detailCalls == [9])

        // An activation past the pass gap but inside the hold starts nothing either.
        coordinator.scenePhaseDidChange(.background)
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.detailCalls == [9])

        // Past Retry-After (and another pass gap) an activation refreshes.
        clock.advance(31 * 60)
        coordinator.scenePhaseDidChange(.background)
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.detailCalls == [9, 9])
    }

    // MARK: - Pass limits (spec R2)

    @Test("A second activation within 30 minutes of a pass doesn't start another")
    func activationsRespectThePassGap() async throws {
        // Fresh and not due at the first pass; due by its air date 20 minutes later.
        let airsSoon = makeShow(1, status: .returningSeries, lastAired: start - 400 * day, next: start + 20 * 60,
                                seasonAired: start - 500 * day, fetched: start - hour)
        let persistence = persisted("uid-alice", [entry(airsSoon, checked: start - hour, completed: [1])])
        track("uid-alice", [airsSoon], shelf: .waiting)
        let repository = FakeRepository([airsSoon])
        let (_, coordinator) = make(repository: repository, persistence: persistence)

        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.detailCalls.isEmpty)

        // Due now, but the last pass ended 25 minutes ago.
        clock.advance(25 * 60)
        coordinator.scenePhaseDidChange(.background)
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.detailCalls.isEmpty)

        clock.advance(6 * 60)
        coordinator.scenePhaseDidChange(.background)
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.detailCalls == [1])
    }

    // MARK: - Burst limit: a pass cut short by a Retry-After hold

    enum CutPoint: String, CaseIterable, CustomTestStringConvertible {
        case detailCall, seasonCall
        var testDescription: String { rawValue }
    }

    @Test(
        "First launch: a pass cut short by a 1-second Retry-After resumes at the hold's end, not 30 minutes later, and saves every show",
        arguments: CutPoint.allCases
    )
    func cutShortPassResumesAtHoldEnd(cutPoint: CutPoint) async throws {
        let shows = (1...7).map { endedShow($0, fetched: start - 60) }
        let persistence = persisted("uid-alice", [])
        track("uid-alice", shows, shelf: .waiting)
        let repository = FakeRepository(shows)
        let refusal = CatalogShowDetailError.rateLimited(retryAfter: 1)
        switch cutPoint {
        case .detailCall: await repository.failCall(3, with: refusal)
        case .seasonCall: await repository.failSeasonsAfterCall(3, with: refusal)
        }
        let (viewModel, coordinator) = make(repository: repository, persistence: persistence)

        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        // The first chunk of four went out together; the 429 stopped the rest.
        #expect(await repository.detailCalls.count == 4)
        #expect(viewModel.retryNotBefore == start + 1)
        #expect(groups(viewModel)[.unknown]?.isEmpty == false)

        // The timer waits for the hold plus jitter, not the 30-minute pass gap.
        try await waitUntil("the timer to sleep") { await sleeper.requested.count >= 1 }
        let timer = Double(try #require(await sleeper.requested.last)) / 1e9
        #expect(timer >= 1 && timer <= 1 + LibraryRefreshCoordinator.maxJitter)

        await repository.clearFailures()
        clock.advance(timer)
        await sleeper.releaseAll()
        try await waitUntil("the resumed pass to fetch the rest") {
            Set(await repository.detailCalls) == Set(1...7)
        }
        await idle(coordinator)

        // Shows already fetched aren't fetched again.
        let calls = await repository.detailCalls
        let repeated = Set(calls.filter { id in calls.filter { $0 == id }.count > 1 })
        #expect(repeated.isSubset(of: [calls[2]]))
        #expect(groups(viewModel)[.unknown] == nil)
        #expect(viewModel.hydrationErrorMessage == nil)
        persistence.store.flushForTesting()
        #expect(Set(persistence.store.load(scopeID: "uid-alice").entries.keys) == Set(1...7))
    }

    @Test("A cut-short pass doesn't hold back an activation after its Retry-After ends")
    func activationAfterAShortHoldResumes() async throws {
        let shows = (1...7).map { endedShow($0, fetched: start - 60) }
        track("uid-alice", shows, shelf: .waiting)
        let repository = FakeRepository(shows)
        await repository.failCall(3, with: CatalogShowDetailError.rateLimited(retryAfter: 1))
        let (_, coordinator) = make(repository: repository, persistence: persisted("uid-alice", []))

        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.detailCalls.count == 4)
        await repository.clearFailures()

        // Back in the app 10 seconds later: the hold is over, the pass gap isn't.
        clock.advance(10)
        coordinator.scenePhaseDidChange(.background)
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(Set(await repository.detailCalls) == Set(1...7))
    }

    @Test("A completed pass keeps the 30-minute gap, also when it finishes the work of a cut-short one")
    func completedPassKeepsTheGap() async throws {
        // Fresh and not due until its next episode airs 5 minutes in.
        let airsSoon = makeShow(1, status: .returningSeries, lastAired: start - 400 * day, next: start + 5 * 60,
                                seasonAired: start - 500 * day, fetched: start - hour)
        let unsaved = endedShow(2, fetched: start - 60)
        let persistence = persisted("uid-alice", [entry(airsSoon, checked: start - hour, completed: [1])])
        track("uid-alice", [airsSoon, unsaved], shelf: .waiting)
        let repository = FakeRepository([airsSoon, unsaved])
        await repository.fail(2, with: CatalogShowDetailError.rateLimited(retryAfter: 1))
        let (_, coordinator) = make(repository: repository, persistence: persistence)

        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.detailCalls == [2])
        await repository.clearFailures()

        // Cut short: the timer is set for the hold's end.
        try await waitUntil("the first timer") { await sleeper.requested.count >= 1 }
        let first = Double(try #require(await sleeper.requested.last)) / 1e9
        #expect(first <= 1 + LibraryRefreshCoordinator.maxJitter)
        clock.advance(first)
        await sleeper.releaseAll()
        try await waitUntil("the resumed pass") { await repository.detailCalls == [2, 2] }
        await idle(coordinator)

        // That pass completed: show 1, due 5 minutes in, waits for the 30-minute gap.
        try await waitUntil("the next timer") { await sleeper.requested.count >= 2 }
        let second = Double(try #require(await sleeper.requested.last)) / 1e9
        #expect(second >= LibraryRefreshCoordinator.minimumPassGap)
        #expect(second <= LibraryRefreshCoordinator.minimumPassGap + LibraryRefreshCoordinator.maxJitter)

        // An activation inside the gap starts nothing, though show 1 is due by then.
        clock.advance(10 * 60)
        coordinator.scenePhaseDidChange(.background)
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.detailCalls == [2, 2])
    }

    @Test("A server that keeps answering 429 gets no call before each hold ends")
    func repeated429sAreNeverCalledInsideAHold() async throws {
        let shows = (1...7).map { endedShow($0, fetched: start - 60) }
        track("uid-alice", shows, shelf: .waiting)
        let repository = FakeRepository(shows)
        await repository.record(with: clock)
        await repository.failEveryCall(with: CatalogShowDetailError.rateLimited(retryAfter: 60))
        let (viewModel, coordinator) = make(repository: repository, persistence: persisted("uid-alice", []))

        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        var calls = await repository.detailCalls.count
        var sleepsBefore = 0
        #expect(calls == 4)

        for round in 1...3 {
            let holdEnd = try #require(viewModel.retryNotBefore)
            try await waitUntil("timer \(round)") { await sleeper.requested.count > sleepsBefore }
            let timer = Double(try #require(await sleeper.requested.last)) / 1e9
            #expect(timer <= 60 + LibraryRefreshCoordinator.maxJitter, "round \(round)")

            // Woken a second early: nothing.
            clock.advance(holdEnd.timeIntervalSince(clock.now) - 1)
            await sleeper.releaseAll()
            for _ in 0..<20 { await Task.yield() }
            await idle(coordinator)
            #expect(await repository.detailCalls.count == calls, "round \(round)")

            // An activation inside the hold: nothing either.
            coordinator.scenePhaseDidChange(.background)
            coordinator.scenePhaseDidChange(.active)
            await idle(coordinator)
            #expect(await repository.detailCalls.count == calls, "round \(round)")

            // Past the hold an activation retries, and is refused again.
            clock.advance(2)
            sleepsBefore = await sleeper.requested.count
            coordinator.scenePhaseDidChange(.background)
            coordinator.scenePhaseDidChange(.active)
            await idle(coordinator)
            let total = await repository.detailCalls.count
            #expect(total > calls && total - calls <= 4, "round \(round)")
            let times = await repository.detailCallTimes
            #expect(times.suffix(total - calls).allSatisfy { $0 >= holdEnd }, "round \(round)")
            calls = total
        }
    }

    @Test("A refusal without a Retry-After (503) doesn't cut a pass short: the 30-minute gap still applies")
    func unavailableKeepsThePassGap() async throws {
        let shows = (1...7).map { endedShow($0, fetched: start - 60) }
        track("uid-alice", shows, shelf: .waiting)
        let repository = FakeRepository(shows)
        await repository.failEveryCall(with: CatalogShowDetailError.unavailable)
        let (viewModel, coordinator) = make(repository: repository, persistence: persisted("uid-alice", []))

        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        // The 503 stopped the pass after the first chunk, and set no hold.
        #expect(await repository.detailCalls.count == 4)
        #expect(viewModel.retryNotBefore == nil)

        try await waitUntil("the timer to sleep") { await sleeper.requested.count >= 1 }
        let timer = Double(try #require(await sleeper.requested.last)) / 1e9
        #expect(timer >= LibraryRefreshCoordinator.minimumPassGap)
        #expect(timer <= LibraryRefreshCoordinator.minimumPassGap + LibraryRefreshCoordinator.maxJitter)

        // Activations inside the gap make no calls.
        for elapsed: TimeInterval in [10, 29 * 60] {
            clock.advance(elapsed - (clock.now.timeIntervalSince(start)))
            coordinator.scenePhaseDidChange(.background)
            coordinator.scenePhaseDidChange(.active)
            await idle(coordinator)
            #expect(await repository.detailCalls.count == 4, "\(Int(elapsed)) s after the pass")
        }

        // Past the gap an activation tries again.
        clock.advance(2 * 60)
        coordinator.scenePhaseDidChange(.background)
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.detailCalls.count == 8)
    }

    @Test("A pass with a pacer waits its turn for detail and season calls; a Show Detail load on the unpaced repository doesn't")
    func passIsPacedShowDetailIsNot() async throws {
        let shows = (1...7).map { endedShow($0, fetched: start - 60) }
        track("uid-alice", shows, shelf: .waiting)
        let repository = FakeRepository(shows + [endedShow(99, fetched: start - 60)])
        // The pacer's own sleeper, separate from the timer's, so its waits can be held.
        let pacerSleeper = ManualSleeper()
        let testClock = clock
        let pacer = RequestPacer(burst: 2, perSecond: 1, now: { testClock.now }, sleep: pacerSleeper.sleep)
        let (_, coordinator) = make(repository: repository, persistence: persisted("uid-alice", []), pacer: pacer)

        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        // Two requests go out; the other two detail calls of the first chunk wait for the pacer.
        try await waitUntil("the pass to queue behind the pacer") { await pacerSleeper.pendingCount >= 2 }
        for _ in 0..<20 { await Task.yield() }
        let sent = await repository.detailCalls.count + repository.seasonCalls.count
        #expect(sent == 2)

        // Show Detail uses the repository directly: it goes out while the pass is waiting.
        let detail = ShowDetailViewModel(seedShow: endedShow(99, fetched: start - 60), now: { testClock.now })
        await bounded("the Show Detail load") { await detail.load(using: repository) }
        #expect(await repository.detailCalls.contains(99))
        #expect(await pacerSleeper.requested.count == (await pacerSleeper.pendingCount))

        // Let the pacer go and the pass finishes every show, each call having taken a turn.
        let releaser = Task {
            while !Task.isCancelled {
                await pacerSleeper.releaseAll()
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        await idle(coordinator)
        releaser.cancel()
        let passDetails = await repository.detailCalls.filter { $0 != 99 }
        #expect(Set(passDetails) == Set(1...7))
        let passRequests = passDetails.count + (await repository.seasonCalls.filter { $0 != 99 }.count)
        // The first two were free; every later pass request waited.
        #expect(await pacerSleeper.requested.count == passRequests - 2)
    }

    // MARK: - Review fix F1: saved groups are kept only while queued

    @Test("F1 at launch: before the scene is active, an expired saved Ready show keeps its saved group (the first frame)")
    func expiredSavedShowKeepsItsGroupBeforeTheFirstPass() async throws {
        let checked = start - 3 * day
        let expired = airingShow(4, fetched: checked)
        let fresh = endedShow(5, fetched: start - hour)
        let persistence = persisted("uid-alice", [
            entry(expired, checked: checked, completed: [1], state: .ready, release: "Season 1 complete"),
            entry(fresh, checked: start - hour, completed: [1])
        ])
        track("uid-alice", [expired, fresh], shelf: .waiting)
        let repository = FakeRepository([expired, fresh])
        let (viewModel, coordinator) = make(repository: repository, persistence: persistence)

        coordinator.scopeDidChange(to: "uid-alice")
        #expect(Set(groups(viewModel)[.readyNow] ?? []) == [4, 5])
        #expect(groups(viewModel)[.unknown] == nil)
        #expect(item(4, in: viewModel)?.release == "Season 1 complete")
        #expect(await repository.detailCalls.isEmpty)
    }

    @Test("F1 at launch: a quick background and return during the first run keeps expired saved shows in their group")
    func quickBackgroundDuringFirstRunKeepsSavedGroup() async throws {
        let checked = start - 3 * day
        let expired = airingShow(4, fetched: checked)
        let persistence = persisted("uid-alice", [
            entry(expired, checked: checked, completed: [1], state: .ready, release: "Season 1 complete")
        ])
        track("uid-alice", [expired], shelf: .waiting)
        let repository = FakeRepository([airingShow(4, fetched: start - 60)])
        await repository.closeGate()
        let (viewModel, coordinator) = make(repository: repository, persistence: persistence)

        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        try await waitUntil("the first call to reach the gate") { await repository.detailCalls.count >= 1 }
        #expect(groups(viewModel) == [.readyNow: [4]])

        coordinator.scenePhaseDidChange(.background)
        await idle(coordinator)
        #expect(groups(viewModel) == [.readyNow: [4]])
        #expect(item(4, in: viewModel)?.release == "Season 1 complete")

        clock.advance(5)
        coordinator.scenePhaseDidChange(.active)
        try await waitUntil("the resumed call to reach the gate") { await repository.detailCalls.count >= 2 }
        #expect(groups(viewModel) == [.readyNow: [4]])

        await repository.openGate()
        await idle(coordinator)
        #expect(groups(viewModel) == [.readyNow: [4]])
        #expect(viewModel.hydrationErrorMessage == nil)
    }

    @Test("F1 at launch: when the first pass's refresh of that show fails outside its lease, it falls back to Awaiting updates")
    func expiredSavedShowFallsBackAfterFailedFirstPass() async throws {
        let checked = start - 3 * day
        let expired = airingShow(4, fetched: checked)
        let persistence = persisted("uid-alice", [
            entry(expired, checked: checked, completed: [1], state: .ready, release: "Season 1 complete")
        ])
        track("uid-alice", [expired], shelf: .waiting)
        let repository = FakeRepository([expired])
        await repository.fail(4, with: URLError(.notConnectedToInternet))
        let (viewModel, coordinator) = make(repository: repository, persistence: persistence)

        coordinator.scopeDidChange(to: "uid-alice")
        #expect(groups(viewModel) == [.readyNow: [4]])

        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.detailCalls == [4])
        #expect(groups(viewModel) == [.unknown: [4]])
        #expect(viewModel.hydrationErrorMessage != nil)
    }

    @Test("F1 at launch: a successful first refresh that changes the show's status moves it once")
    func expiredSavedShowMovesOnceOnNewData() async throws {
        let checked = start - 3 * day
        let expired = airingShow(4, fetched: checked)
        let persistence = persisted("uid-alice", [
            entry(expired, checked: checked, completed: [1], state: .ready, release: "Season 1 complete")
        ])
        track("uid-alice", [expired], shelf: .waiting)
        // The new data: a next episode in 20 days and its season not aired yet, so Coming up.
        let repository = FakeRepository([comingUpShow(4, fetched: start - 60)])
        let (viewModel, coordinator) = make(repository: repository, persistence: persistence)

        coordinator.scopeDidChange(to: "uid-alice")
        #expect(groups(viewModel) == [.readyNow: [4]])
        let revision = viewModel.refreshRevision
        var publishes = 0
        let subscription = viewModel.$guideSections.dropFirst().sink { _ in publishes += 1 }
        defer { subscription.cancel() }

        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(groups(viewModel) == [.notYet: [4]])
        #expect(publishes == 1)
        #expect(viewModel.refreshRevision == revision + 1)
    }

    @Test("F1 at launch: a successful first refresh that confirms the saved group publishes nothing")
    func expiredSavedShowStaysWithoutPublishOnSameData() async throws {
        let checked = start - 3 * day
        let expired = airingShow(4, fetched: checked)
        // Saved when the evidence was current: the group and caption the same data gives today.
        var savedEntry = entry(airingShow(4, fetched: start - 60), checked: checked, completed: [1])
        savedEntry.show = expired
        #expect(savedEntry.savedState == .ready)
        let persistence = persisted("uid-alice", [savedEntry])
        track("uid-alice", [expired], shelf: .waiting)
        // Same detail, new evidence time: Ready again with the same caption.
        let repository = FakeRepository([airingShow(4, fetched: start - 60)])
        let (viewModel, coordinator) = make(repository: repository, persistence: persistence)

        coordinator.scopeDidChange(to: "uid-alice")
        #expect(groups(viewModel) == [.readyNow: [4]])
        let revision = viewModel.refreshRevision
        var publishes = 0
        let subscription = viewModel.$guideSections.dropFirst().sink { _ in publishes += 1 }
        defer { subscription.cancel() }

        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.detailCalls == [4])
        #expect(groups(viewModel) == [.readyNow: [4]])
        #expect(publishes == 0)
        #expect(viewModel.refreshRevision == revision)
    }

    @Test("F1: an expired saved show the pass doesn't reach (over the per-pass cap) awaits updates once the pass ends")
    func expiredShowBeyondThePassCapAwaitsUpdates() async throws {
        let cap = LibraryRefreshCoordinator.maxSavedRefreshesPerPass
        let checked = start - 3 * day
        let shows = (1...(cap + 1)).map { airingShow(100 + $0, fetched: checked) }
        let persistence = persisted("uid-alice", shows.map {
            entry($0, checked: checked, completed: [1], state: .ready, release: "Season 1 complete")
        })
        track("uid-alice", shows, shelf: .waiting)
        let refreshed = shows.map { airingShow($0.id, fetched: start - 60) }
        let repository = FakeRepository(refreshed)
        let (viewModel, coordinator) = make(repository: repository, persistence: persistence)

        coordinator.scopeDidChange(to: "uid-alice")
        // First frame: every expired show keeps its saved group until the first pass ends.
        #expect(Set(groups(viewModel)[.readyNow] ?? []) == Set(shows.map(\.id)))
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)

        let called = Set(await repository.detailCalls)
        #expect(called.count == cap)
        let skipped = Set(shows.map(\.id)).subtracting(called)
        #expect(skipped.count == 1)
        #expect(groups(viewModel)[.unknown] == Array(skipped))
        #expect(Set(groups(viewModel)[.readyNow] ?? []) == called)
    }

    @Test("A failed show the per-pass cap leaves out keeps its failed mark and back-off, and is retried on the next pass")
    func failedShowCutByTheCapKeepsItsBackoff() async throws {
        let cap = LibraryRefreshCoordinator.maxSavedRefreshesPerPass
        // X: due at the first pass (airing, checked 25 h ago) and failing; its evidence stays fresh.
        let failing = airingShow(500, fetched: start - 25 * hour)
        // Others: fresh and not due until their next episode airs 3 h in; then due and expired.
        let others = (1...cap).map {
            makeShow(600 + $0, status: .returningSeries, lastAired: start - 400 * day, next: start + 3 * hour,
                     seasonAired: start - 500 * day, fetched: start - hour)
        }
        var saved = others.map { entry($0, checked: start - hour, completed: [1]) }
        saved.append(entry(failing, checked: start - 25 * hour, completed: [1]))
        let persistence = persisted("uid-alice", saved)
        track("uid-alice", others, shelf: .waiting)
        track("uid-alice", [failing], shelf: .waiting)
        let refreshedOthers = others.map {
            makeShow($0.id, status: .returningSeries, lastAired: start - 400 * day, next: start + 10 * day,
                     seasonAired: start - 500 * day, fetched: start + 6 * hour)
        }
        let repository = FakeRepository(refreshedOthers + [failing])
        await repository.fail(500, with: URLError(.notConnectedToInternet))
        let (viewModel, coordinator) = make(repository: repository, persistence: persistence)

        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.detailCalls == [500])
        #expect(viewModel.hydrationErrorMessage != nil)
        await repository.fail(500, with: nil)

        // X's 6-hour back-off has ended, but the 20 expired shows fill the pass ahead of it.
        clock.advance(6 * hour + 60)
        coordinator.scenePhaseDidChange(.background)
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.detailCalls.count == 1 + cap)
        #expect(await repository.detailCalls(for: 500) == 1)
        // Still a failed show: the banner stays.
        #expect(viewModel.hydrationErrorMessage != nil)

        // The next pass retries it and clears the banner.
        clock.advance(31 * 60)
        coordinator.scenePhaseDidChange(.background)
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.detailCalls(for: 500) == 2)
        #expect(viewModel.hydrationErrorMessage == nil)
    }

    @Test("F1: in Low Power Mode a pass fetches unsaved shows and expired ones, not fresh shows due by age")
    func lowPowerModeSkipsOnlyFreshDueShows() async throws {
        let dueButFresh = airingShow(1, fetched: start - 25 * hour)
        let expired = airingShow(3, fetched: start - 3 * day)
        let newShow = endedShow(2, fetched: start - 60)
        let persistence = persisted("uid-alice", [
            entry(dueButFresh, checked: start - 25 * hour, completed: [1]),
            entry(expired, checked: start - 3 * day, completed: [1])
        ])
        track("uid-alice", [dueButFresh, expired, newShow], shelf: .waiting)
        let repository = FakeRepository([dueButFresh, expired, newShow])
        let (_, coordinator) = make(repository: repository, persistence: persistence, lowPowerMode: true)

        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(Set(await repository.detailCalls) == [2, 3])
    }

    // MARK: - Review fix F2: a paused pass resumes at once

    @Test("F2: going to the background mid first load and back 5 s later resumes the pass at once")
    func backgroundMidPassResumesImmediately() async throws {
        let newShow = endedShow(7, fetched: start - 60)
        track("uid-alice", [newShow], shelf: .waiting)
        let repository = FakeRepository([newShow])
        await repository.closeGate()
        let (viewModel, coordinator) = make(repository: repository, persistence: RecordingPersistence(directory: directory))

        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        try await waitUntil("the first call to reach the gate") { await repository.detailCalls.count >= 1 }

        coordinator.scenePhaseDidChange(.background)
        await idle(coordinator)
        clock.advance(5)
        await repository.openGate()
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)

        #expect(await repository.detailCalls == [7, 7])
        #expect(groups(viewModel) == [.readyNow: [7]])
        // The interrupted call was not counted as a failure.
        #expect(viewModel.hydrationErrorMessage == nil)
    }

    // MARK: - Review fix F3: a failed refresh keeps evidence that is still within its lease

    enum FailureKind: String, CaseIterable, Sendable {
        case rateLimited, offlineSavedCopy, thrownOffline
    }

    @Test("F3: a failed refresh of a show whose saved evidence is within its lease keeps it Ready with its seasons",
          arguments: FailureKind.allCases)
    func failedRefreshKeepsFreshSavedShow(kind: FailureKind) async throws {
        // Airing, checked 25 h ago: due by interval, evidence still within the 2-day lease.
        let checked = start - 25 * hour
        let show = airingShow(6, fetched: checked)
        let persistence = persisted("uid-alice", [entry(show, checked: checked, completed: [1])])
        track("uid-alice", [show], shelf: .waiting)
        let repository = FakeRepository([show])
        switch kind {
        case .rateLimited: await repository.fail(6, with: CatalogShowDetailError.rateLimited(retryAfter: 60))
        case .offlineSavedCopy: await repository.serveSavedCopy(6, fallbackError: URLError(.notConnectedToInternet))
        case .thrownOffline: await repository.fail(6, with: URLError(.notConnectedToInternet))
        }
        let (viewModel, coordinator) = make(repository: repository, persistence: persistence)

        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        persistence.store.flushForTesting()

        #expect(await repository.detailCalls == [6])
        #expect(groups(viewModel) == [.readyNow: [6]])
        #expect(item(6, in: viewModel)?.isReady == true)
        #expect(viewModel.hydrationErrorMessage != nil)
        // Nothing new was learned, so the saved entry is unchanged.
        let saved = try #require(LibraryReadinessStore(directory: directory).load(scopeID: "uid-alice").entries[6])
        #expect(saved.lastCheckedAt == checked)
        #expect(saved.completedSeasons == [1])
    }

    // MARK: - Review fix F4: one Retry-After hold, and the gap for library changes

    @Test("F4: a Retry-After from a Show Detail load holds the Library's pass until it passes")
    func showDetailHoldBlocksLibraryPass() async throws {
        let hold = RetryAfterHold()
        let checked = start - 25 * hour
        let due = airingShow(8, fetched: checked)
        let persistence = persisted("uid-alice", [entry(due, checked: checked, completed: [1])])
        track("uid-alice", [due], shelf: .waiting)
        let repository = FakeRepository([due])
        let (_, coordinator) = make(repository: repository, persistence: persistence, retryHold: hold)

        let detailSource = FakeRepository([])
        await detailSource.fail(99, with: CatalogShowDetailError.rateLimited(retryAfter: 3_600))
        let testClock = clock
        let detail = ShowDetailViewModel(seedShow: endedShow(99, fetched: start - day), now: { testClock.now })
        detail.retryHold = hold
        await detail.load(using: detailSource)
        #expect(hold.isHeld(at: clock.now))

        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.detailCalls.isEmpty)

        clock.advance(3_601)
        coordinator.scenePhaseDidChange(.background)
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.detailCalls == [8])
    }

    /// A Library pass whose 429 starts a one-hour shared hold.
    private func libraryPassStartsHold(_ hold: RetryAfterHold) async throws {
        let checked = start - 25 * hour
        let due = airingShow(8, fetched: checked)
        let persistence = persisted("uid-alice", [entry(due, checked: checked, completed: [1])])
        track("uid-alice", [due], shelf: .waiting)
        let repository = FakeRepository([due])
        await repository.fail(8, with: CatalogShowDetailError.rateLimited(retryAfter: 3_600))
        let (_, coordinator) = make(repository: repository, persistence: persistence, retryHold: hold)
        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.detailCalls == [8])
        #expect(hold.notBefore == start + 3_600)
    }

    @Test("R2: during a Library Retry-After hold, a Show Detail the user opens still loads on its first load")
    func openedShowDetailLoadsDuringHold() async throws {
        let hold = RetryAfterHold()
        try await libraryPassStartsHold(hold)

        let other = endedShow(99, fetched: start - 60)
        let detailSource = FakeRepository([other])
        let testClock = clock
        let detail = ShowDetailViewModel(seedShow: other, now: { testClock.now })
        detail.retryHold = hold
        await detail.load(using: detailSource)
        #expect(await detailSource.detailCalls == [99])
        #expect(!detail.detailLookupFailed)
        // The hold is unchanged by a successful load.
        #expect(hold.notBefore == start + 3_600)
    }

    @Test("R2: a 429 on that first load extends the shared hold and shows the failure; automatic re-loads wait, Retry still tries")
    func openedShowDetail429ExtendsHold() async throws {
        let hold = RetryAfterHold()
        try await libraryPassStartsHold(hold)

        let detailSource = FakeRepository([endedShow(99, fetched: start - 60)])
        await detailSource.fail(99, with: CatalogShowDetailError.rateLimited(retryAfter: 7_200))
        let testClock = clock
        let detail = ShowDetailViewModel(seedShow: endedShow(99, fetched: start - 60), now: { testClock.now })
        detail.retryHold = hold
        await detail.load(using: detailSource)
        #expect(await detailSource.detailCalls == [99])
        #expect(detail.detailLookupFailed)
        #expect(hold.notBefore == start + 7_200)

        // An automatic re-load (the screen re-appearing) respects the hold.
        await detailSource.fail(99, with: nil)
        clock.advance(3_601)
        await detail.load(using: detailSource)
        #expect(await detailSource.detailCalls == [99])

        // The user's Retry still tries.
        await detail.load(using: detailSource, force: true)
        #expect(await detailSource.detailCalls == [99, 99])
        #expect(!detail.detailLookupFailed)
    }

    @Test("R2: a second Show Detail opened during the hold also gets its first load")
    func everyOpenedShowDetailGetsAFirstLoad() async throws {
        let hold = RetryAfterHold()
        try await libraryPassStartsHold(hold)
        let testClock = clock
        let source = FakeRepository([endedShow(98, fetched: start - 60), endedShow(99, fetched: start - 60)])
        for id in [98, 99] {
            let detail = ShowDetailViewModel(seedShow: endedShow(id, fetched: start - 60), now: { testClock.now })
            detail.retryHold = hold
            await detail.load(using: source)
        }
        #expect(await source.detailCalls == [98, 99])
    }

    @Test("A show whose seasons were never verified gets them checked, also on the Finished shelf")
    func unverifiedSeasonsAreCheckedOnEveryShelf() async throws {
        // Saved by a version that didn't look up the seasons of finished shows.
        let finished = endedShow(1, fetched: start - hour)
        let persistence = persisted("uid-alice", [entry(finished, checked: start - hour, completed: nil)])
        track("uid-alice", [finished], shelf: .finished)
        let repository = FakeRepository([finished])
        let (viewModel, coordinator) = make(repository: repository, persistence: persistence)

        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.seasonCalls == [1])
        #expect(groups(viewModel) == [.readyNow: [1]])
    }

    @Test("F4: a library change within the pass gap starts a pass only when it adds a show with nothing saved")
    func libraryChangeRespectsTheGap() async throws {
        // Due by its air date 10 minutes after the first pass.
        let airsSoon = makeShow(1, status: .returningSeries, lastAired: start - 400 * day, next: start + 10 * 60,
                                seasonAired: start - 500 * day, fetched: start - hour)
        let other = endedShow(2, fetched: start - hour)
        let persistence = persisted("uid-alice", [
            entry(airsSoon, checked: start - hour, completed: [1]),
            entry(other, checked: start - hour, completed: [1])
        ])
        track("uid-alice", [airsSoon, other], shelf: .waiting)
        let newShow = endedShow(3, fetched: start - 60)
        let repository = FakeRepository([airsSoon, other, newShow])
        let (_, coordinator) = make(repository: repository, persistence: persistence)

        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.detailCalls.isEmpty)

        // 15 minutes later show 1 is due; moving another show isn't reason enough to pass early.
        clock.advance(15 * 60)
        libraryStore.move(showID: 2, to: .watching)
        await idle(coordinator)
        #expect(await repository.detailCalls.isEmpty)

        // Adding a show with nothing saved is: it has nothing to show yet.
        libraryStore.upsert(show: newShow, shelf: .waiting)
        await idle(coordinator)
        #expect(await repository.detailCalls.contains(3))
    }

    // MARK: - Review fix F5: failed shows back off; the banner lasts until the next pass ends

    /// A saved, due airing show whose refresh fails offline in the first pass.
    private func failedFirstPass() async throws -> (FakeRepository, LibraryViewModel, LibraryRefreshCoordinator) {
        let checked = start - 25 * hour
        let show = airingShow(9, fetched: checked)
        let persistence = persisted("uid-alice", [entry(show, checked: checked, completed: [1])])
        track("uid-alice", [show], shelf: .waiting)
        let repository = FakeRepository([show])
        await repository.fail(9, with: URLError(.notConnectedToInternet))
        let (viewModel, coordinator) = make(repository: repository, persistence: persistence)

        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.detailCalls == [9])
        #expect(viewModel.hydrationErrorMessage != nil)
        await repository.fail(9, with: nil)
        return (repository, viewModel, coordinator)
    }

    @Test("F5: after a failure the timer waits out the show's 6-hour retry window")
    func failedShowTimerWaitsTheRetryWindow() async throws {
        _ = try await failedFirstPass()
        try await waitUntil("the timer to sleep") { await sleeper.requested.count >= 1 }
        let timer = try #require(await sleeper.requested.last)
        #expect(Double(timer) >= 6 * 3_600 * 1e9)
    }

    @Test("F5: an activation inside the retry window doesn't refetch a failing show")
    func failedShowActivationWaitsTheRetryWindow() async throws {
        let (repository, _, coordinator) = try await failedFirstPass()

        // Past the 30-minute pass gap, inside the 6-hour retry window of an ongoing show.
        clock.advance(31 * 60)
        coordinator.scenePhaseDidChange(.background)
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        // Coordinator passes respect the back-off; a direct `load` still retries (legacy behaviour).
        #expect(await repository.detailCalls == [9])
    }

    @Test("F5: the error banner stays while the next pass runs and is replaced when it ends")
    func bannerIsReplacedAtPassEnd() async throws {
        let (repository, viewModel, coordinator) = try await failedFirstPass()

        // Past both the pass gap and the retry window.
        clock.advance(6 * hour + 60)
        await repository.closeGate()
        coordinator.scenePhaseDidChange(.background)
        coordinator.scenePhaseDidChange(.active)
        try await waitUntil("the retry to reach the gate") { await repository.detailCalls.count >= 2 }
        #expect(viewModel.hydrationErrorMessage != nil)

        await repository.openGate()
        await idle(coordinator)
        #expect(await repository.detailCalls == [9, 9])
        #expect(viewModel.hydrationErrorMessage == nil)
    }

    // MARK: - New updates

    /// Midnight UTC of a day counted from the person's today, as air dates are stored.
    private func airDate(_ days: Int) -> Date {
        let local = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: start)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        return utc.date(from: local)!.addingTimeInterval(Double(days) * day)
    }

    /// Its only season came out in one day, three days ago.
    private func justOut(_ id: Int, fetched: Date) -> Show {
        makeShow(id, status: .returningSeries, lastAired: airDate(-3), next: nil, seasonAired: airDate(-3), fetched: fetched)
    }

    /// Its first season starts in `days` days.
    private func starting(_ id: Int, in days: Int, fetched: Date) -> Show {
        makeShow(id, status: .returningSeries, lastAired: start - 400 * day, next: airDate(days), seasonAired: airDate(days), fetched: fetched)
    }

    @Test("Shows with news come first and nowhere else, whatever their shelf: seasons that are out, then ones that start, then by name")
    func newUpdatesComeFirst() async throws {
        let shows = [
            starting(1, in: 1, fetched: start - 60), justOut(2, fetched: start - 60), justOut(3, fetched: start - 60),
            // Not today, which hasn't begun everywhere yet.
            starting(4, in: -1, fetched: start - 60), endedShow(5, fetched: start - 60), endedShow(6, fetched: start - 60)
        ]
        let repository = FakeRepository(shows)
        for id in [2, 3] { await repository.air(id, on: airDate(-3)) }
        track("uid-alice", [shows[1], shows[5]], shelf: .finished)
        track("uid-alice", [shows[2]], shelf: .watching)
        track("uid-alice", [shows[0], shows[3], shows[4]], shelf: .waiting)
        let (viewModel, coordinator) = make(repository: repository, persistence: persisted("uid-alice", []))
        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)

        #expect(groups(viewModel) == [.newUpdates: [2, 3, 1, 4], .readyNow: [5, 6]])
        #expect(viewModel.guideSections.first?.group == .newUpdates)
        #expect(item(3, in: viewModel)?.release == "Season 1 is out")
        #expect(item(3, in: viewModel)?.isReady == true)
        #expect(item(1, in: viewModel)?.release == "Season 1 starts tomorrow")
        #expect(item(1, in: viewModel)?.isReady == false)
        // Nothing to look up for a season that starts tomorrow.
        #expect(await repository.seasonCalls.sorted() == [2, 3, 4, 5, 6])
    }

    @Test("A finished show's season is looked up once, not at each refresh")
    func finishedShowIsCheckedOnce() async throws {
        let show = justOut(1, fetched: start - 60)
        let repository = FakeRepository([show])
        await repository.air(1, on: airDate(-3))
        track("uid-alice", [show], shelf: .finished)
        let (viewModel, coordinator) = make(repository: repository, persistence: persisted("uid-alice", []))
        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        clock.advance(25 * hour)
        coordinator.scenePhaseDidChange(.background)
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.detailCalls == [1, 1])
        #expect(await repository.seasonCalls == [1])
        #expect(groups(viewModel) == [.newUpdates: [1]])
    }

    @Test("Opening a show's page takes it out of New updates, also after the app was stopped right then, and only for that account")
    func openingEndsTheNews() async throws {
        let show = justOut(1, fetched: start - 60)
        var saved = entry(show, checked: start - 60, completed: [1])
        saved.latestCompletedOn = airDate(-3)
        let persistence = persisted("uid-alice", [saved])
        track("uid-alice", [show], shelf: .waiting)
        let repository = FakeRepository([show])
        let (viewModel, coordinator) = make(repository: repository, persistence: persistence)
        coordinator.scopeDidChange(to: "uid-alice")
        #expect(groups(viewModel) == [.newUpdates: [1]])
        #expect(await repository.detailCalls.isEmpty)

        viewModel.showWasOpened(1)
        #expect(groups(viewModel) == [.readyNow: [1]])
        persistence.store.flushForTesting()

        let relaunched = RecordingPersistence(directory: directory)
        #expect(relaunched.store.load(scopeID: "uid-alice").openedAt == [1: start])
        let (nextModel, next) = make(repository: repository, persistence: relaunched)
        next.scopeDidChange(to: "uid-alice")
        #expect(groups(nextModel) == [.readyNow: [1]])

        // Leaving the account forgets it.
        track("uid-bob", [show], shelf: .waiting)
        next.scopeDidChange(to: "uid-bob")
        #expect(nextModel.openedAt.isEmpty)
        #expect(!fileExists("uid-alice"))
    }

    @Test("A finished show opened from New updates goes to Ready to watch")
    func finishedShowOpened() async throws {
        let show = justOut(1, fetched: start - 60)
        var saved = entry(show, checked: start - 60, completed: [1])
        saved.latestCompletedOn = airDate(-3)
        track("uid-alice", [show], shelf: .finished)
        let (viewModel, coordinator) = make(repository: FakeRepository([show]), persistence: persisted("uid-alice", [saved]))
        coordinator.scopeDidChange(to: "uid-alice")
        #expect(groups(viewModel) == [.newUpdates: [1]])
        viewModel.showWasOpened(1)
        #expect(groups(viewModel) == [.readyNow: [1]])
    }

    @Test("News leaves by itself after seven days")
    func newsLeaves() async throws {
        let show = justOut(1, fetched: start - 60)
        var saved = entry(show, checked: start - 60, completed: [1])
        saved.latestCompletedOn = airDate(-6)
        track("uid-alice", [show], shelf: .waiting)
        let (viewModel, coordinator) = make(repository: FakeRepository([show]), persistence: persisted("uid-alice", [saved]))
        coordinator.scopeDidChange(to: "uid-alice")
        #expect(groups(viewModel) == [.newUpdates: [1]])
        clock.advance(day)
        viewModel.dayMayHaveChanged()
        #expect(groups(viewModel) == [.readyNow: [1]])
    }

    @Test("With the app open at midnight, the captions change then")
    func midnight() async throws {
        let show = starting(1, in: 2, fetched: start - 60)
        track("uid-alice", [show], shelf: .waiting)
        let (viewModel, coordinator) = make(
            repository: FakeRepository([show]), persistence: persisted("uid-alice", [entry(show, checked: start - 60, completed: [])])
        )
        coordinator.scopeDidChange(to: "uid-alice")
        #expect(groups(viewModel) == [.notYet: [1]])
        clock.advance(day)
        NotificationCenter.default.post(name: UIApplication.significantTimeChangeNotification, object: nil)
        #expect(item(1, in: viewModel)?.release == "Season 1 starts tomorrow")
    }

    @Test("A page opened before the news was known doesn't hide it, also after a relaunch; one that said it already does", arguments: [true, false])
    func openedTooEarly(pageSaidIt: Bool) async throws {
        let show = justOut(1, fetched: start - 60)
        let persistence = persisted("uid-alice", [entry(show, checked: start - 25 * hour, completed: [])])
        track("uid-alice", [show], shelf: .waiting)
        let repository = FakeRepository([show])
        await repository.air(1, on: airDate(-3))
        let (viewModel, coordinator) = make(repository: repository, persistence: persistence)
        coordinator.scopeDidChange(to: "uid-alice")
        viewModel.showWasOpened(1, shown: pageSaidIt ? ["out-1"] : [])
        #expect(viewModel.openedAt == [1: start])

        clock.advance(60)
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(groups(viewModel) == (pageSaidIt ? [.readyNow: [1]] : [.newUpdates: [1]]))
        persistence.store.flushForTesting()
        let (nextModel, next) = make(repository: repository, persistence: RecordingPersistence(directory: directory))
        next.scopeDidChange(to: "uid-alice")
        #expect(groups(nextModel) == groups(viewModel))

        clock.advance(60)
        nextModel.showWasOpened(1)
        #expect(groups(nextModel) == [.readyNow: [1]])
    }

    @Test("Opened in the evening when it already said the season is complete, a show isn't news the next day", arguments: [true, false])
    func openedTheEveningBefore(isOpened: Bool) async throws {
        let show = justOut(1, fetched: start - 60)
        var saved = entry(show, checked: start - 60, completed: [1])
        saved.latestCompletedOn = airDate(1)
        track("uid-alice", [show], shelf: .waiting)
        let (viewModel, coordinator) = make(repository: FakeRepository([show]), persistence: persisted("uid-alice", [saved]))
        coordinator.scopeDidChange(to: "uid-alice")
        #expect(groups(viewModel) == [.readyNow: [1]])
        if isOpened { viewModel.showWasOpened(1) }
        clock.advance(day)
        viewModel.dayMayHaveChanged()
        #expect(groups(viewModel) == (isOpened ? [.readyNow: [1]] : [.newUpdates: [1]]))
    }

    @Test("Only a saved show's page is noted, or one that is saved while it is open")
    func openedWithoutSaving() async throws {
        let show = justOut(1, fetched: start - 60)
        let persistence = persisted("uid-alice", [])
        libraryStore.setActiveScope("uid-alice")
        let repository = FakeRepository([show])
        await repository.air(1, on: airDate(-3))
        let (viewModel, coordinator) = make(repository: repository, persistence: persistence)
        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.rootViewController = UIHostingController(
            rootView: Text(verbatim: "Page").modifier(OpenedShowRecorder(showID: 1, shown: ["out-1"])).environmentObject(viewModel)
        )
        window.isHidden = false
        try await Task.sleep(for: .milliseconds(200))
        viewModel.showWasOpened(1, shown: ["out-1"])
        #expect(viewModel.openedAt.isEmpty)
        #expect(viewModel.newsKnownAt.isEmpty)

        libraryStore.upsert(show: show, shelf: .waiting)
        try await waitUntil("the page to be noted") { !viewModel.openedAt.isEmpty }
        await idle(coordinator)
        #expect(await repository.seasonCalls == [1])
        #expect(groups(viewModel) == [.readyNow: [1]])
    }

    /// Its second season comes out on `airDate(-1)`, all at once, and is still listed as next.
    private func secondSeason(_ id: Int, fetched: Date) -> Show {
        Show(
            id: id, name: "Show \(id)", posterPath: nil, overview: "", genres: [], status: .returningSeries,
            lastAirDate: start - 400 * day, nextEpisodeAirDate: airDate(-1), airedEpisodeCount: 16,
            seasons: [
                ShowSeason(seasonNumber: 1, name: "Season 1", airDate: start - 500 * day, episodeCount: 8),
                ShowSeason(seasonNumber: 2, name: "Season 2", airDate: airDate(-1), episodeCount: 8)
            ],
            declaredSeasonCount: 2, declaredEpisodeCount: 16,
            nextEpisodeEvidence: .announced(seasonNumber: 2, episodeNumber: 1), evidenceFetchedAt: fetched
        )
    }

    @Test("Evidence from the evening before the release says nothing about it, and the next refresh looks again")
    func releaseDayWithOldEvidence() async throws {
        let evening = airDate(-1) - 30 * 60
        let show = secondSeason(1, fetched: evening)
        let persistence = persisted("uid-alice", [entry(show, checked: evening + 60, completed: [1])])
        track("uid-alice", [show], shelf: .watching)
        let repository = FakeRepository([show])
        await repository.air(1, on: airDate(-1))
        let (viewModel, coordinator) = make(repository: repository, persistence: persistence)
        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.detailCalls == [1])
        #expect(await repository.seasonCalls.isEmpty)
        persistence.store.flushForTesting()
        let kept = try #require(persistence.store.load(scopeID: "uid-alice").entries[1])
        #expect(kept.completedSeasons == [1])
        #expect(kept.seasonsVerifiedAt == evening + 60)
        #expect(kept.lastCheckedAt == start)

        clock.advance(7 * hour)
        await repository.update(secondSeason(1, fetched: clock.now), id: 1)
        coordinator.scenePhaseDidChange(.background)
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.detailCalls == [1, 1])
        #expect(groups(viewModel) == [.newUpdates: [1]])
        #expect(item(1, in: viewModel)?.release == "Season 2 is out")
    }

    @Test("Seasons are looked up with a detail that was fetched while the refresh ran", arguments: [true, false])
    func evidenceFromDuringTheRefresh(isSaved: Bool) async throws {
        let show = secondSeason(1, fetched: start - 25 * hour)
        let saved = entry(show, checked: start - 25 * hour, completed: [1])
        track("uid-alice", [show], shelf: .waiting)
        let repository = FakeRepository([show])
        await repository.air(1, on: airDate(-1))
        await repository.closeGate()
        let (viewModel, coordinator) = make(
            repository: repository, persistence: persisted("uid-alice", isSaved ? [saved] : [])
        )
        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        try await waitUntil("the detail call") { await repository.detailCalls == [1] }
        clock.advance(2)
        await repository.update(secondSeason(1, fetched: clock.now - 1), id: 1)
        await repository.openGate()
        await idle(coordinator)
        #expect(item(1, in: viewModel)?.release == "Season 2 is out")
    }

    enum LateNews: CaseIterable { case finaleMarkedLater, weeklyFinale, savedByAnOlderVersion }

    @Test("A season that turns out to be complete later is news, with nothing else about the show changed",
          arguments: LateNews.allCases, [LibraryShelf.waiting, .finished])
    func completeLater(why: LateNews, shelf: LibraryShelf) async throws {
        // The weekly one ends tomorrow.
        let last = airDate(why == .weeklyFinale ? 1 : -3)
        func show(fetched: Date) -> Show {
            makeShow(1, status: .returningSeries, lastAired: last, next: nil, seasonAired: airDate(-3), fetched: fetched)
        }
        let persistence = persisted("uid-alice", why == .savedByAnOlderVersion
            ? [entry(show(fetched: start - 60), checked: start - 60, completed: [1])] : [])
        track("uid-alice", [show(fetched: start - 60)], shelf: shelf)
        let repository = FakeRepository([show(fetched: start - 60)])
        if why == .weeklyFinale { await repository.airWeekly(1, endingOn: last) } else { await repository.air(1, on: last) }
        await repository.markFinale(1, why != .finaleMarkedLater)
        let (viewModel, coordinator) = make(repository: repository, persistence: persistence)
        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(item(1, in: viewModel)?.release != "Season 1 is out")

        clock.advance((why == .weeklyFinale ? 3 : 1) * day + hour)
        await repository.markFinale(1, true)
        await repository.update(show(fetched: clock.now), id: 1)
        coordinator.scenePhaseDidChange(.background)
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(item(1, in: viewModel)?.release == "Season 1 is out")
        #expect(groups(viewModel) == [.newUpdates: [1]])

        // Known now, so it isn't looked up again.
        let calls = await repository.seasonCalls.count
        clock.advance(day + hour)
        await repository.update(show(fetched: clock.now), id: 1)
        coordinator.scenePhaseDidChange(.background)
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(await repository.seasonCalls.count == calls)
        #expect(groups(viewModel) == [.newUpdates: [1]])
    }

    @Test("In a month, a hundred finished shows are each checked once, and the season that just came out is looked up until its finale is known")
    func requestsForFinishedShows() async throws {
        let ids = Array(1...100)
        func show(_ id: Int, fetched: Date) -> Show { id == 1 ? justOut(id, fetched: fetched) : endedShow(id, fetched: fetched) }
        // Last checked over the past month.
        let saved = ids.map { id in
            let checked = start - Double(id % 30) * day
            return entry(show(id, fetched: checked), checked: checked, completed: id == 1 ? nil : [1])
        }
        track("uid-alice", saved.map(\.show), shelf: .finished)
        let repository = FakeRepository(saved.map(\.show))
        await repository.air(1, on: airDate(-3))
        await repository.markFinale(1, false)
        let (_, coordinator) = make(repository: repository, persistence: persisted("uid-alice", saved))
        coordinator.scopeDidChange(to: "uid-alice")
        for _ in 1...30 {
            clock.advance(day)
            for id in ids { await repository.update(show(id, fetched: clock.now), id: id) }
            coordinator.scenePhaseDidChange(.active)
            await idle(coordinator)
            coordinator.scenePhaseDidChange(.background)
        }
        let details = await repository.detailCalls, seasons = await repository.seasonCalls
        #expect(details.filter { $0 != 1 }.count <= 99)
        // With their details, and only if they were last looked up more than two weeks before.
        #expect(Dictionary(grouping: seasons.filter { $0 != 1 }, by: { $0 }).values.allSatisfy { $0.count == 1 })
        #expect(seasons.filter { $0 == 1 }.count <= LibraryNews.days)
    }

    @Test("Shows marked finished before their seasons were checked wait for the next pass, also when the library changes")
    func uncheckedFinishedShowsKeepTheGap() async throws {
        let saved = (1...60).map { entry(endedShow($0, fetched: start - day), checked: start - day, completed: nil) }
        track("uid-alice", saved.map(\.show), shelf: .finished)
        let repository = FakeRepository(saved.map(\.show))
        let (_, coordinator) = make(repository: repository, persistence: persisted("uid-alice", saved))
        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        let checked = await repository.seasonCalls.count
        #expect(checked > 0 && checked < 60)

        for id in 1...3 {
            libraryStore.remove(showID: id)
            await idle(coordinator)
        }
        #expect(await repository.seasonCalls.count == checked)
    }

    @Test("What was opened is kept a little longer than any news lasts")
    func openedDatesAreDropped() async throws {
        let persistence = persisted("uid-alice", [])
        track("uid-alice", [endedShow(1, fetched: start), endedShow(2, fetched: start)], shelf: .waiting)
        let (viewModel, coordinator) = make(repository: FakeRepository([]), persistence: persistence)
        coordinator.scopeDidChange(to: "uid-alice")
        viewModel.showWasOpened(1)
        clock.advance(8 * day + 60)
        viewModel.showWasOpened(2)
        coordinator.scenePhaseDidChange(.background)
        persistence.store.flushForTesting()
        #expect(persistence.store.load(scopeID: "uid-alice").openedAt?.keys.sorted() == [2])
    }

    @Test("Coming back to the app on another day updates the captions without the network")
    func anotherDay() async throws {
        let show = starting(1, in: 2, fetched: start - 60)
        let persistence = persisted("uid-alice", [entry(show, checked: start - 60, completed: [])])
        track("uid-alice", [show], shelf: .waiting)
        let repository = FakeRepository([show])
        await repository.failEveryCall(with: URLError(.notConnectedToInternet))
        let (viewModel, coordinator) = make(repository: repository, persistence: persistence)
        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        #expect(groups(viewModel) == [.notYet: [1]])

        clock.advance(day)
        coordinator.scenePhaseDidChange(.active)
        #expect(item(1, in: viewModel)?.release == "Season 1 starts tomorrow")
        #expect(await repository.detailCalls.isEmpty)
        await idle(coordinator)
    }

    @Test("What was saved about a guest's shows goes with them to the account, or away", arguments: [true, false])
    func guestShowsCleared(adds: Bool) async throws {
        let shows = [endedShow(1, fetched: start - hour), justOut(2, fetched: start - hour), justOut(3, fetched: start - hour)]
        var saved = shows.map { entry($0, checked: start - hour, completed: [1]) }
        for index in [1, 2] { saved[index].latestCompletedOn = airDate(-3) }
        let persistence = RecordingPersistence(directory: directory)
        var guest = snapshot("guest", saved)
        guest.openedAt = [2: start - 60]
        guest.newsKnownAt = [2: ["out-1": start - hour], 3: ["out-1": start - hour]]
        persistence.store.save(guest, scopeID: "guest")
        persistence.store.flushForTesting()
        track("guest", shows, shelf: .waiting)
        let sync = MockLibrarySyncService()
        // The account's own copy of this one stays, and nothing is known about it here.
        sync.seedRemote([TrackedShow(id: 3, shelf: .finished, addedAt: start, updatedAt: start, name: "Show 3", posterPath: nil, overview: "")],
                        for: "uid-alice")
        libraryStore.configure(syncService: sync)
        libraryStore.setActiveScope("uid-alice")
        let repository = FakeRepository(shows)
        let (viewModel, coordinator) = make(repository: repository, persistence: persistence)
        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        try await waitUntil("the account's shows") { libraryStore.canClearGuestShows }
        await idle(coordinator)
        #expect(fileExists("guest"))
        #expect(await repository.detailCalls == [3])

        let question = try #require(libraryStore.guestShowsToAskAbout())
        if adds { libraryStore.addGuestShows(question) } else { libraryStore.deleteGuestShows(question) }
        #expect(!fileExists("guest"))
        await idle(coordinator)
        #expect(await repository.detailCalls == [3], "Nothing is fetched that was known already.")
        #expect(groups(viewModel)[.readyNow]?.sorted() == (adds ? [1, 2, 3] : [3]))
        persistence.store.flushForTesting()
        let account = persistence.store.load(scopeID: "uid-alice")
        #expect(account.entries.keys.sorted() == (adds ? [1, 2, 3] : [3]))
        #expect(account.openedAt == (adds ? [2: start - 60] : [:]))
    }

    // MARK: - AC 12: off under XCTest

    @Test("AC 12: a disabled coordinator makes no calls and writes or deletes no files")
    func disabledCoordinatorDoesNothing() async throws {
        let checked = start - 25 * hour
        let airing = airingShow(12, fetched: checked)
        let persistence = persisted("uid-alice", [entry(airing, checked: checked, completed: [1])])
        persistence.store.save(snapshot("uid-other", [entry(airing, checked: checked, completed: [1])]), scopeID: "uid-other")
        persistence.store.flushForTesting()
        track("uid-alice", [airing], shelf: .waiting)
        let repository = FakeRepository([airing])
        let (_, coordinator) = make(repository: repository, persistence: persistence, isEnabled: false)

        libraryStore.setActiveScope("uid-alice")
        coordinator.scopeDidChange(to: "uid-alice")
        coordinator.scenePhaseDidChange(.active)
        await idle(coordinator)
        persistence.store.flushForTesting()

        #expect(await repository.detailCalls.isEmpty)
        #expect(persistence.saves.isEmpty)
        #expect(persistence.removes.isEmpty)
        #expect(persistence.removeAlls.isEmpty)
        #expect(fileExists("uid-other"))
    }

    @Test("AC 12: the flag the app passes as isEnabled is off in this test run")
    func appDisablesTheCoordinatorUnderXCTest() {
        // bingeableApp passes !isRunningUnderXCTest && !isRunningInPreviewHost.
        #expect(AppConfiguration.isRunningUnderXCTest)
    }

    // MARK: - Helpers

    private func make(
        repository: FakeRepository, persistence: RecordingPersistence, isEnabled: Bool = true,
        lowPowerMode: Bool = false, protectedDataAvailable: Bool = true, retryHold: RetryAfterHold = RetryAfterHold(),
        pacer: RequestPacer? = nil
    ) -> (LibraryViewModel, LibraryRefreshCoordinator) {
        let clock = clock
        let viewModel = LibraryViewModel(now: { clock.now }, retryHold: retryHold)
        let coordinator = LibraryRefreshCoordinator(
            viewModel: viewModel, libraryStore: libraryStore, repository: repository, persistence: persistence,
            isEnabled: isEnabled, now: { clock.now }, sleep: sleeper.sleep, pacer: pacer
        )
        // Pin device conditions so the simulator's state can't change a pass.
        coordinator.isLowPowerMode = { lowPowerMode }
        coordinator.isNetworkConstrained = { false }
        coordinator.isProtectedDataAvailable = { protectedDataAvailable }
        return (viewModel, coordinator)
    }

    /// A store with `entries` already saved for `scopeID`, as if from an earlier launch.
    private func persisted(_ scopeID: String, _ entries: [LibraryReadinessEntry]) -> RecordingPersistence {
        let persistence = RecordingPersistence(directory: directory)
        persistence.store.save(snapshot(scopeID, entries), scopeID: scopeID)
        persistence.store.flushForTesting()
        return persistence
    }

    /// Tracks `shows` in `scopeID` and leaves that scope active.
    private func track(_ scopeID: String, _ shows: [Show], shelf: LibraryShelf) {
        libraryStore.setActiveScope(scopeID)
        for show in shows { libraryStore.upsert(show: show, shelf: shelf) }
    }

    private func groups(_ viewModel: LibraryViewModel) -> [LibraryViewModel.GuideGroup: [Int]] {
        Dictionary(uniqueKeysWithValues: viewModel.guideSections.map { ($0.group, $0.items.map(\.id)) })
    }

    private func item(_ id: Int, in viewModel: LibraryViewModel) -> LibraryViewModel.GuideItem? {
        viewModel.guideSections.flatMap(\.items).first { $0.id == id }
    }

    /// A saved entry whose group and caption are what the app itself would have saved after
    /// checking `show` (same rule as the Library's guide), unless `state`/`release` override them.
    private func entry(
        _ show: Show, checked: Date, completed: Set<Int>?, state: BingeableState? = nil, release: String? = nil
    ) -> LibraryReadinessEntry {
        let seasons = completed ?? []
        let upcoming = show.nextEpisodeAirDate.flatMap { $0 > .now ? $0 : nil }
        let ready = BingeableEvaluator.evaluate(show: show, completedSeasons: seasons) == .ready
        return LibraryReadinessEntry(
            show: show,
            completedSeasons: completed,
            seasonsVerifiedAt: completed == nil ? nil : checked,
            lastCheckedAt: checked,
            savedState: state ?? (ready ? .ready : upcoming != nil ? .notYet : .tbd),
            savedRelease: release ?? WatchGuideRelease.description(for: show, completedSeasons: seasons)
                ?? upcoming.map { "Next episode \(DateParsing.mediumDateFormatter.string(from: $0))" }
                ?? "Schedule unconfirmed"
        )
    }

    /// Waits for the coordinator to go idle, failing (not hanging) after `waitDeadline`.
    private func idle(_ coordinator: LibraryRefreshCoordinator) async {
        await bounded("waitForIdleForTesting") { await coordinator.waitForIdleForTesting() }
    }

    /// Runs `operation` and waits for it to finish, recording an issue and cancelling it if it is
    /// still running after `waitDeadline`. Polling keeps this test's task cancellable throughout.
    private func bounded(_ what: String, _ operation: @escaping @MainActor () async -> Void) async {
        let done = Flag()
        let task = Task { @MainActor in
            await operation()
            done.isSet = true
        }
        let deadline = ContinuousClock.now + waitDeadline
        while !done.isSet, ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(2))
        }
        if !done.isSet {
            Issue.record("\(what) didn't finish within \(waitDeadline)")
            task.cancel()
        }
    }

    /// Polls `condition` until it holds; throws (failing the test) after `waitDeadline` or on cancellation.
    private func waitUntil(_ what: String, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + waitDeadline
        while await !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for \(what)")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private func snapshot(_ scopeID: String, _ entries: [LibraryReadinessEntry]) -> LibraryReadinessSnapshot {
        LibraryReadinessSnapshot(
            version: LibraryReadinessSnapshot.currentVersion, scopeKey: scopeID,
            entries: Dictionary(uniqueKeysWithValues: entries.map { ($0.show.id, $0) })
        )
    }

    private func fileExists(_ scopeID: String) -> Bool {
        let hash = SHA256.hash(data: Data(scopeID.utf8)).map { String(format: "%02x", $0) }.joined()
        return FileManager.default.fileExists(atPath: directory.appendingPathComponent("readiness-\(hash).json").path)
    }

    /// Ended long ago, one complete season: closed tier, Ready once its season is verified.
    private func endedShow(_ id: Int, fetched: Date, genres: [Int] = []) -> Show {
        makeShow(id, status: .ended, lastAired: start - 400 * day, next: nil, seasonAired: start - 500 * day, fetched: fetched,
                 genres: genres)
    }

    /// Returning, last episode two days ago, nothing scheduled: airing tier (refresh daily, 2-day lease).
    private func airingShow(_ id: Int, fetched: Date) -> Show {
        makeShow(id, status: .returningSeries, lastAired: start - 2 * day, next: nil, seasonAired: start - 30 * day, fetched: fetched)
    }

    /// Returning, next episode in 20 days, its only season not aired yet: Coming up, open tier.
    private func comingUpShow(_ id: Int, fetched: Date) -> Show {
        makeShow(id, status: .returningSeries, lastAired: start - 400 * day, next: start + 20 * day,
                 seasonAired: start + 20 * day, fetched: fetched)
    }

    private func makeShow(
        _ id: Int, status: ShowStatus, lastAired: Date, next: Date?, seasonAired: Date, fetched: Date, genres: [Int] = []
    ) -> Show {
        Show(
            id: id,
            name: "Show \(id)",
            posterPath: nil,
            overview: "Overview \(id)",
            genres: genres.map { Genre(id: $0, name: "Genre \($0)") },
            status: status,
            lastAirDate: lastAired,
            nextEpisodeAirDate: next,
            airedEpisodeCount: 8,
            seasons: [ShowSeason(seasonNumber: 1, name: "Season 1", airDate: seasonAired, episodeCount: 8)],
            declaredSeasonCount: 1,
            declaredEpisodeCount: 8,
            nextEpisodeEvidence: next == nil ? .noneScheduled : .announced(seasonNumber: 2, episodeNumber: 1),
            evidenceFetchedAt: fetched
        )
    }
}

import Combine
import Foundation
@testable import bingeable

/// A sleeper that never looks at the clock. Each call records the requested
/// duration and suspends until the test releases it. Cancelling the sleeping
/// task ends the sleep with `CancellationError`, as `Task.sleep` does.
///
/// Pass `sleep` to `SearchViewModel(sleeper:)` to control the debounce, or
/// call `sleep(nanoseconds: 0)` inside a mock to hold a request at a gate.
actor ManualSleeper {
    private struct Sleeper {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private enum Goal {
        case requests(Int)
        case noneSleeping
    }

    private struct Condition {
        let goal: Goal
        let continuation: CheckedContinuation<Void, Never>
    }

    /// Every duration requested so far, in call order, including sleeps that
    /// were later cancelled.
    private(set) var requested: [UInt64] = []
    /// Sleeps that are suspended right now, oldest first.
    private var sleeping: [Sleeper] = []
    /// Sleeps whose task was cancelled before the sleep was registered.
    private var cancelledEarly: Set<UUID> = []
    private var conditions: [Condition] = []

    var pendingCount: Int { sleeping.count }

    /// The view model's sleeper signature.
    nonisolated var sleep: @Sendable (UInt64) async throws -> Void {
        { [self] nanoseconds in try await self.sleep(nanoseconds: nanoseconds) }
    }

    func sleep(nanoseconds: UInt64) async throws {
        requested.append(nanoseconds)
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if cancelledEarly.remove(id) != nil || Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    sleeping.append(Sleeper(id: id, continuation: continuation))
                }
                checkConditions()
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    /// Wakes every sleep that is suspended now. Later sleeps still wait.
    func releaseAll() {
        let woken = sleeping
        sleeping.removeAll()
        woken.forEach { $0.continuation.resume() }
        checkConditions()
    }

    /// Returns once at least `count` sleeps have been requested in total.
    func waitForRequests(_ count: Int) async {
        await waitUntil(.requests(count))
    }

    /// Returns once no sleep is suspended (all released or cancelled).
    func waitUntilNoneSleeping() async {
        await waitUntil(.noneSleeping)
    }

    private func cancel(_ id: UUID) {
        if let index = sleeping.firstIndex(where: { $0.id == id }) {
            sleeping.remove(at: index).continuation.resume(throwing: CancellationError())
        } else {
            // The cancellation handler ran before the sleep was registered,
            // or after it was released (then this entry is never read).
            cancelledEarly.insert(id)
        }
        checkConditions()
    }

    private func isMet(_ goal: Goal) -> Bool {
        switch goal {
        case .requests(let count): requested.count >= count
        case .noneSleeping: sleeping.isEmpty
        }
    }

    private func waitUntil(_ goal: Goal) async {
        if isMet(goal) { return }
        await withCheckedContinuation { continuation in
            conditions.append(Condition(goal: goal, continuation: continuation))
        }
    }

    private func checkConditions() {
        var waiting: [Condition] = []
        for condition in conditions {
            if isMet(condition.goal) {
                condition.continuation.resume()
            } else {
                waiting.append(condition)
            }
        }
        conditions = waiting
    }
}

@MainActor
extension SearchViewModel {
    /// Returns once `isSearching` is false. `handleQueryChange` sets it to
    /// true synchronously and the search task clears it only after it has
    /// applied its results or error, so this waits for the latest search to
    /// finish. The Combine sink has unlimited demand, so no change is missed;
    /// a stuck search hangs here until the test's time limit fails it.
    func waitUntilSearchFinishes() async {
        var subscription: AnyCancellable?
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            subscription = $isSearching
                .first(where: { !$0 })
                .sink { _ in continuation.resume() }
        }
        subscription?.cancel()
    }
}

import Combine
import Foundation
import Network
import SwiftUI

/// Decides when the app checks a session that a password reset may have ended, or an account
/// that may have been deleted: when the app becomes active, which includes launch, when the
/// connection returns, and a few times in between. Idle, with no network monitor running, while
/// `SessionManager.sessionCheckNeed` is `.none`.
@MainActor
final class SessionCheckScheduler {
    /// Waits between checks while the app stays active. After the last one, only the next
    /// activation or a returning connection starts another round.
    static let retryDelays: [Duration] = [.seconds(30), .seconds(60), .seconds(120), .seconds(300), .seconds(600)]

    /// Waits that come first when the account may have been deleted. The server removes the
    /// sign-in moments after the document whose absence started the check.
    static let urgentDelays: [Duration] = [.seconds(5), .seconds(10), .seconds(15)]

    private let session: SessionManager
    private let connection: @MainActor () -> AsyncStream<Bool>
    private let sleep: @Sendable (Duration) async throws -> Void
    private var isActive = false
    private var need = SessionManager.SessionCheckNeed.none
    private var checksTask: Task<Void, Never>?
    private var connectionTask: Task<Void, Never>?
    private var subscription: AnyCancellable?

    /// `connection` gives whether the device is online, first as it is and then on each change.
    init(
        session: SessionManager,
        connection: @escaping @MainActor () -> AsyncStream<Bool> = SessionCheckScheduler.networkPath,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.session = session
        self.connection = connection
        self.sleep = sleep
        subscription = session.sessionCheckNeed.sink { [weak self] in self?.neededDidChange($0) }
    }

    deinit {
        checksTask?.cancel()
        connectionTask?.cancel()
    }

    func scenePhaseDidChange(_ phase: ScenePhase) {
        let active = phase == .active
        guard active != isActive else { return }
        isActive = active
        if active { start(checkingNow: true) } else { stop() }
    }

    private func neededDidChange(_ need: SessionManager.SessionCheckNeed) {
        self.need = need
        switch need {
        case .none: stop()
        // The reset or deletion that was just left has already checked once.
        case .routine: start(checkingNow: false)
        case .urgent: start(checkingNow: true)
        }
    }

    private func start(checkingNow: Bool) {
        guard isActive, need != .none else { return }
        runChecks(startingNow: checkingNow)
        connectionTask?.cancel()
        connectionTask = Task { [weak self, connection] in
            var wasOnline = true
            for await online in connection() {
                guard !Task.isCancelled else { return }
                if online, !wasOnline { self?.runChecks(startingNow: true) }
                wasOnline = online
            }
        }
    }

    private func stop() {
        checksTask?.cancel()
        checksTask = nil
        connectionTask?.cancel()
        connectionTask = nil
    }

    private func runChecks(startingNow: Bool) {
        checksTask?.cancel()
        let delays = need == .urgent ? Self.urgentDelays + Self.retryDelays : Self.retryDelays
        checksTask = Task { [session, sleep] in
            if startingNow { await session.recheckSessionIfNeeded() }
            for delay in delays {
                guard !Task.isCancelled else { return }
                do { try await sleep(delay) } catch { return }
                await session.recheckSessionIfNeeded()
            }
        }
    }

    static func networkPath() -> AsyncStream<Bool> {
        AsyncStream { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { continuation.yield($0.status == .satisfied) }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "SessionCheckScheduler.path", qos: .utility))
        }
    }
}

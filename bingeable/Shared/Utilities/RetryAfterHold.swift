import Foundation

/// After a 429, automatic show-detail loads wait until the server's Retry-After has passed.
/// The server's allowance is per install, so the app keeps one hold (`AppContainer.retryAfterHold`)
/// that the Library and Show Detail both read and extend. A user's pull-to-refresh still tries.
@MainActor final class RetryAfterHold {
    private(set) var notBefore: Date?

    nonisolated init() {}

    func isHeld(at time: Date) -> Bool {
        notBefore.map { time < $0 } ?? false
    }

    /// Extends the hold to `until`; never shortens it.
    func extend(until: Date) {
        notBefore = max(notBefore ?? until, until)
    }
}

import Foundation

/// The password of an account that has just signed up or in, so that a change of email, which ends
/// the account's sessions, can sign it in again without asking. Only `SessionManager` has one, in
/// memory. It isn't `Codable`, and printing it shows nothing.
struct RecentPassword {
    /// How long it is kept, and how long after the sign-in a change of email can start with it.
    static let lifetime: Duration = .seconds(5 * 60)
    /// The most a change of email can extend that to.
    static let longestLifetime: Duration = .seconds(15 * 60)

    let uid: String
    private let password: String
    private let signedInAt: ContinuousClock.Instant
    private(set) var deadline: ContinuousClock.Instant

    init(_ password: String, uid: String, signedInAt: ContinuousClock.Instant) {
        self.uid = uid
        self.password = password
        self.signedInAt = signedInAt
        deadline = signedInAt + Self.lifetime
    }

    /// Whether the sign-in was recent enough for a change of email to start.
    func canStartChange(at time: ContinuousClock.Instant) -> Bool { time < signedInAt + Self.lifetime }

    func isOver(at time: ContinuousClock.Instant) -> Bool { time >= deadline }

    /// Keeps it until a change's code expires. Never shortens the time.
    mutating func keep(untilCodeExpires expiry: ContinuousClock.Instant) {
        deadline = max(deadline, min(expiry, signedInAt + Self.longestLifetime))
    }

    /// Nil for another account, or once its time is over.
    func value(for uid: String, at time: ContinuousClock.Instant) -> String? {
        uid == self.uid && !isOver(at: time) ? password : nil
    }
}

extension RecentPassword: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "RecentPassword(redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

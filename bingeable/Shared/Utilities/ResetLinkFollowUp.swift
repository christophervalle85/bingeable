import Combine
import CryptoKit
import Foundation

/// The accounts a password reset link was asked for on this device. Changes of email that were
/// asked for before the reset are ended after each sign-in to such an account, because the link can
/// still be used after the first one. The sign-in that comes a day or more after it was asked for
/// is the last.
///
/// Kept in the app's settings, so it survives a relaunch. The address is stored as a salted hash.
struct ResetLinkRecords {
    /// How long a record is kept at most.
    static let lifetime: TimeInterval = 30 * 24 * 60 * 60
    /// How long a link counts as usable after it was asked for.
    static let linkLifetime: TimeInterval = 24 * 60 * 60
    static let shortestWait: TimeInterval = 60
    static let longestWait: TimeInterval = 6 * 60 * 60
    private static let key = "session.resetLinks"

    private struct Records: Codable {
        var links: [Link] = []
        var signIns: [SignIn] = []
    }

    private struct Link: Codable {
        let salt: Data
        let hash: Data
        let askedAt: Date
        /// The account, once it has signed in.
        var uid: String?

        init(email: String, askedAt: Date) {
            salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
            hash = Self.hash(email, salt: salt)
            self.askedAt = askedAt
        }

        func isFor(email: String) -> Bool { hash == Self.hash(email, salt: salt) }

        private static func hash(_ email: String, salt: Data) -> Data {
            Data(SHA256.hash(data: salt + Data(email.lowercased().utf8)))
        }
    }

    /// A sign-in after which the server hasn't confirmed yet that changes were ended.
    private struct SignIn: Codable {
        let uid: String
        let date: Date
        var nextTry: Date
    }

    private let defaults: UserDefaults
    private let date: @MainActor () -> Date

    init(defaults: UserDefaults, date: @escaping @MainActor () -> Date) {
        self.defaults = defaults
        self.date = date
    }

    /// Read each time: before the first unlock the settings look empty.
    private var records: Records {
        get {
            var records = defaults.data(forKey: Self.key)
                .flatMap { try? JSONDecoder().decode(Records.self, from: $0) } ?? Records()
            records.links.removeAll { age(of: $0.askedAt) >= Self.lifetime }
            records.signIns.removeAll { age(of: $0.date) >= Self.lifetime }
            return records
        }
        nonmutating set {
            let isEmpty = newValue.links.isEmpty && newValue.signIns.isEmpty
            defaults.set(isEmpty ? nil : try? JSONEncoder().encode(newValue), forKey: Self.key)
        }
    }

    /// Either way, because the clock can be set back.
    private func age(of past: Date) -> TimeInterval { abs(date().timeIntervalSince(past)) }

    /// Reading only skips them. Call once the settings can be read.
    func removeExpired() {
        guard defaults.object(forKey: Self.key) != nil else { return }
        records = records
    }

    func linkWasRequested(for email: String) {
        records.links.removeAll { $0.isFor(email: email) }
        records.links.append(Link(email: email, askedAt: date()))
    }

    /// Returns whether a link was asked for before.
    func didSignIn(uid: String, email: String) -> Bool {
        var records = records
        // The account can have another address since.
        let matches = records.links.indices.filter { records.links[$0].uid == uid || records.links[$0].isFor(email: email) }
        guard !matches.isEmpty else { return false }
        matches.forEach { records.links[$0].uid = uid }
        records.links.removeAll { $0.uid == uid && age(of: $0.askedAt) >= Self.linkLifetime }
        records.signIns.removeAll { $0.uid == uid }
        records.signIns.append(SignIn(uid: uid, date: date(), nextTry: date()))
        self.records = records
        return true
    }

    /// How long to wait before the server is asked for this account, or nil if it needn't be.
    func wait(for uid: String) -> TimeInterval? {
        records.signIns.first { $0.uid == uid }.map {
            min(max(0, $0.nextTry.timeIntervalSince(date())), Self.longestWait)
        }
    }

    /// Call before each try, so that closing the app in between can't make the next one early.
    /// Waits as long as it has been trying already, so the tries thin out.
    func willTry(for uid: String) {
        guard let signIn = records.signIns.first(where: { $0.uid == uid }) else { return }
        tryAgain(for: uid, after: min(age(of: signIn.date), Self.longestWait))
    }

    func tryAgain(for uid: String, after wait: TimeInterval) {
        guard let index = records.signIns.firstIndex(where: { $0.uid == uid }) else { return }
        records.signIns[index].nextTry = date().addingTimeInterval(max(wait, Self.shortestWait))
    }

    /// The server confirmed it for the latest sign-in.
    func isDone(for uid: String) {
        records.signIns.removeAll { $0.uid == uid }
    }

    func accountWasDeleted(uid: String, email: String?) {
        records.links.removeAll { link in link.uid == uid || email.map(link.isFor(email:)) == true }
        records.signIns.removeAll { $0.uid == uid }
    }
}

/// Repeats `SessionManager.endEmailChanges` for the signed-in account until nothing is left to do.
/// Runs beside everything else and shows nothing.
@MainActor
final class ResetLinkFollowUp {
    private var task: Task<Void, Never>?
    private var subscription: AnyCancellable?

    init(
        session: SessionManager,
        service: any EmailConfirming,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        subscription = session.emailChangesToEnd.sink { [weak self, weak session] uid in
            self?.task?.cancel()
            guard uid != nil else { return }
            self?.task = Task {
                while !Task.isCancelled, let wait = await session?.endEmailChanges(using: service) {
                    do { try await sleep(wait) } catch { return }
                }
            }
        }
    }

    deinit {
        task?.cancel()
    }
}

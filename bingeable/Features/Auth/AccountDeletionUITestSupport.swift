#if DEBUG
import Foundation
import UIKit

/// Stands in for the deletion function and Firebase sign-in during UI tests, so no request
/// leaves the device. The app's own client reads the replies. Chosen with
/// `UI_TEST_ACCOUNT_DELETION`, a comma-separated list of:
/// - `offline`: the first attempt can't refresh the sign-in
/// - `unavailable`, `notDeployed`, `rateLimited`, `incomplete`: a reply, one for each attempt in
///   the order given. After the last one, attempts succeed
/// - `slow`: every reply takes 15 seconds
/// - `noUsername`: the account hasn't chosen a username
/// - `usernames`: usernames can be checked and claimed, and the account has no display name
///   unless `profile` says so. `sam` is taken, `late` turns out to be when it is claimed, and
///   `stuck` can't be claimed though it stays free. The answer to claiming `lost` gets lost, and
///   the account shows that name ten seconds later
/// - `profile`: the account has a display name and, without `noUsername`, the username `sam_99`;
///   with `photo`, a picture and a bio too
/// - `expired`: a deletion was left unfinished here more than two hours ago
/// - `holdNotice`: the message about that stays for two minutes
/// - `signedOut`: start without an account
/// - `keepSession`: keep what the last launch saved about its session, as a real relaunch does
struct AccountDeletionUITestScript {
    static let environmentKey = "UI_TEST_ACCOUNT_DELETION"

    let options: [String]

    init?(environment: [String: String]) {
        guard environment["UI_TEST_USE_FIXTURE_REPOSITORY"] == "1",
              let value = environment[Self.environmentKey] else { return nil }
        options = value.split(separator: ",").map(String.init)
    }

    /// Keeps its settings apart from the app's, so a deletion left unfinished here doesn't show
    /// up in other tests.
    @MainActor
    func makeSessionManager() -> SessionManager {
        let suite = "ui-test-account-deletion"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        if !options.contains("keepSession") { defaults.removePersistentDomain(forName: suite) }
        if options.contains("expired") {
            let startedAt = Date(timeIntervalSinceNow: -SessionManager.deletionRequestLifetime - 60)
            defaults.set(["uid": "ui-test", "savedAt": startedAt], forKey: "session.deletionRequested")
        }
        return SessionManager(defaults: defaults, authAdapter: UITestAuthAdapter(
            startsSignedIn: !options.contains("signedOut"), failsFirstTokenRefresh: options.contains("offline")
        ))
    }

    func makeClient() -> any AccountDeleting {
        let replies = UITestDeletionReplies(
            options.compactMap(UITestDeletionReplies.Reply.init), delay: options.contains("slow") ? .seconds(15) : .zero
        )
        return AccountDeletionClient(
            endpoint: { URL(string: "https://ui-test.invalid/deleteAccount") },
            send: { try await replies.next(for: $0) },
            appCheckToken: { nil }
        )
    }

    @MainActor
    func makeProfileSyncService() -> (any ProfileSyncServicing)? {
        // An empty list of services makes it a saved profile even without a name, so it replaces
        // whatever an earlier test left on the device.
        var profile = RemoteProfile(providerIDs: [])
        if options.contains("profile") {
            profile.displayName = "Sam Rivera"
        } else if options.contains("noUsername") {
            profile.displayName = options.contains("usernames") ? nil : "Viewer"
        } else {
            return nil
        }
        if !options.contains("noUsername") { profile.username = "sam_99" }
        if options.contains("photo") {
            profile.photoUpdatedAt = Date(timeIntervalSince1970: 1_700_000_000)
            profile.bio = "Slow-burn thrillers, comfort sitcoms and anything with a heist."
        }
        return UITestProfileService(profile: profile)
    }

    func makeUsernameService() -> (any UsernameServicing)? {
        options.contains("usernames") ? UITestUsernameService() : nil
    }
}

private actor UITestDeletionReplies {
    struct Reply {
        var status = 200
        var body = #"{"status":"deleted"}"#

        init() {}

        init?(option: String) {
            switch option {
            case "unavailable": (status, body) = (503, #"{"error":"unavailable"}"#)
            case "notDeployed": (status, body) = (404, "<html>Not found</html>")
            case "rateLimited": (status, body) = (429, #"{"error":"rate_limited","retryAfter":40}"#)
            case "incomplete": (status, body) = (500, #"{"error":"incomplete"}"#)
            default: return nil
            }
        }
    }

    private var replies: [Reply]
    private let delay: Duration

    init(_ replies: [Reply], delay: Duration) {
        self.replies = replies
        self.delay = delay
    }

    func next(for request: URLRequest) async throws -> (Data, URLResponse) {
        let reply = replies.isEmpty ? Reply() : replies.removeFirst()
        try await Task.sleep(for: delay)
        guard let url = request.url, let response = HTTPURLResponse(
            url: url, statusCode: reply.status, httpVersion: nil, headerFields: nil
        ) else { throw URLError(.badURL) }
        return (Data(reply.body.utf8), response)
    }
}

@MainActor
private enum UITestLateUsername {
    /// Makes the account show a username, as another copy from the server would.
    static var report: (String) -> Void = { _ in }
}

private final class UITestUsernameService: UsernameServicing {
    private var taken: Set = ["sam"]

    func availability(of name: String, for _: String) async throws(UsernameServiceError) -> UsernameAvailability {
        taken.contains(name) ? .taken : .available
    }

    func claim(_ name: String, for _: String) async throws(UsernameServiceError) {
        if name == "lost" {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(10))
                UITestLateUsername.report(name)
            }
            throw .offline
        }
        if name == "late" { taken.insert(name) }
        if taken.contains(name) || name == "stuck" { throw .taken }
    }
}

/// An account the server knows.
private final class UITestProfileService: ProfileSyncServicing {
    private let profile: RemoteProfile

    init(profile: RemoteProfile) { self.profile = profile }

    func observeProfile(
        for _: String, onChange: @escaping @MainActor (Result<ProfileDocumentSnapshot, Error>) -> Void
    ) throws -> ProfileObservation {
        let report = Task { @MainActor [profile] in
            onChange(.success(ProfileDocumentSnapshot(profile: profile, isFromCache: false, hasPendingWrites: false)))
        }
        UITestLateUsername.report = { [profile] username in
            var profile = profile
            profile.username = username
            onChange(.success(ProfileDocumentSnapshot(profile: profile, isFromCache: false, hasPendingWrites: false)))
        }
        return ProfileObservation { report.cancel() }
    }

    func write(_: ProfileUpload, for _: String, documentExists _: Bool) async throws {}
    func uploadIfAbsent(_: ProfileUpload, for _: String) async throws -> Bool { false }

    /// A sunset.
    func fetchPhoto(for _: String) async throws -> Data? {
        guard profile.photoUpdatedAt != nil else { return nil }
        let size = CGSize(width: 512, height: 512)
        return UIGraphicsImageRenderer(size: size).jpegData(withCompressionQuality: 0.9) { context in
            UIColor(red: 0.86, green: 0.52, blue: 0.37, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor(red: 0.99, green: 0.87, blue: 0.63, alpha: 1).setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 240, y: 130, width: 150, height: 150))
            UIColor(red: 0.17, green: 0.18, blue: 0.25, alpha: 1).setFill()
            context.cgContext.fillEllipse(in: CGRect(x: -120, y: 330, width: 760, height: 400))
        }
    }
}
#endif

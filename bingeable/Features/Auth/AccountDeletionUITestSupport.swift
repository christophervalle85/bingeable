#if DEBUG
import Foundation

/// Stands in for the deletion function and Firebase sign-in during UI tests, so no request
/// leaves the device. The app's own client reads the replies. Chosen with
/// `UI_TEST_ACCOUNT_DELETION`, a comma-separated list of:
/// - `offline`: the first attempt can't refresh the sign-in
/// - `unavailable`, `notDeployed`, `rateLimited`, `incomplete`: a reply, one for each attempt in
///   the order given. After the last one, attempts succeed
/// - `slow`: every reply takes 15 seconds
/// - `noUsername`: the account hasn't chosen a username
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
        options.contains("noUsername") ? UITestProfileWithoutUsername() : nil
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

/// An account the server knows, with a name but no username.
private final class UITestProfileWithoutUsername: ProfileSyncServicing {
    func observeProfile(
        for _: String, onChange: @escaping @MainActor (Result<ProfileDocumentSnapshot, Error>) -> Void
    ) throws -> ProfileObservation {
        let report = Task { @MainActor in
            onChange(.success(ProfileDocumentSnapshot(
                profile: RemoteProfile(displayName: "Viewer"), isFromCache: false, hasPendingWrites: false
            )))
        }
        return ProfileObservation { report.cancel() }
    }

    func write(_: ProfileUpload, for _: String, documentExists _: Bool) async throws {}
    func uploadIfAbsent(_: ProfileUpload, for _: String) async throws -> Bool { false }
    func fetchPhoto(for _: String) async throws -> Data? { nil }
}
#endif

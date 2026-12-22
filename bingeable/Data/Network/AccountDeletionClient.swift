import Foundation

/// Deletes the account an ID token belongs to, with everything stored for it on the server.
nonisolated protocol AccountDeleting: Sendable {
    /// Returns once the account is gone. Throws `AccountDeletionError` otherwise. Safe to repeat.
    /// Screens call `SessionManager.deleteAccount` instead, which also cleans up this device.
    func deleteAccount(idToken: String) async throws
}

nonisolated enum AccountDeletionError: LocalizedError, Equatable {
    // This request was refused or never sent, so it deleted nothing. An earlier one may have.
    case offline
    /// The signed-in session wasn't accepted.
    case unauthorized
    case notAllowed
    case invalidRequest
    case rateLimited(retryAfter: TimeInterval?)
    /// The service is off or not deployed.
    case unavailable

    // Some or all of the account may be gone.
    /// The server started and couldn't finish.
    case incomplete
    /// No usable reply, so how far it got isn't known.
    case unconfirmed

    /// Whether this request, whatever an earlier one did, deleted nothing.
    var nothingWasDeleted: Bool {
        switch self {
        case .offline, .unauthorized, .notAllowed, .invalidRequest, .rateLimited, .unavailable: true
        case .incomplete, .unconfirmed: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .offline:
            return "You\u{2019}re offline. Check your connection and try again."
        case .unauthorized:
            return "Sign in again to delete your account."
        case let .rateLimited(retryAfter):
            return PasswordResetError.rateLimited(retryAfter: retryAfter).errorDescription
        case .unavailable:
            return "We can\u{2019}t delete accounts right now. Try again later."
        case .notAllowed, .invalidRequest:
            return "Something went wrong. Try again."
        case .incomplete, .unconfirmed:
            return "Couldn\u{2019}t finish deleting your account. Try again."
        }
    }
}

/// Calls the account deletion function. The request carries an App Check token when one is at
/// hand and goes out without it otherwise. Nothing sent or received is stored or logged.
nonisolated struct AccountDeletionClient: AccountDeleting {
    /// Longer than the server's own 120 s limit, so a slow success isn't cut off.
    static let timeout: TimeInterval = 130

    private let endpoint: @Sendable () -> URL?
    private let send: CatalogFunctionEndpoint.SendRequest
    private let appCheckToken: PasswordResetClient.AppCheckToken
    private let appCheckTimeout: Duration

    init(
        endpoint: @escaping @Sendable () -> URL? = { CatalogFunctionEndpoint.configuredURL(function: "deleteAccount") },
        send: @escaping CatalogFunctionEndpoint.SendRequest = CatalogFunctionEndpoint.send,
        appCheckToken: @escaping PasswordResetClient.AppCheckToken = {
            try await FirebaseCatalogCredentialProvider.firebaseAppCheckToken(false)
        },
        appCheckTimeout: Duration = .seconds(3)
    ) {
        self.endpoint = endpoint
        self.send = send
        self.appCheckToken = appCheckToken
        self.appCheckTimeout = appCheckTimeout
    }

    func deleteAccount(idToken: String) async throws {
        guard let url = endpoint() else { throw AccountDeletionError.unavailable }
        // Nil when App Check fails or takes too long; the request is sent either way.
        let checkToken = (try? await CatalogTokenDeadline.value(within: appCheckTimeout, appCheckToken)) ?? nil
        let request = CatalogCredentials(idToken: idToken, appCheckToken: checkToken).applied(
            to: CatalogFunctionEndpoint.jsonRequest(
                to: url, body: Data(#"{"confirm":"delete-account"}"#.utf8), timeout: Self.timeout
            )
        )

        // Any failure from here on can follow a request that reached the server.
        guard let (data, response) = try? await send(request), let http = response as? HTTPURLResponse else {
            throw AccountDeletionError.unconfirmed
        }
        let reply = try? JSONDecoder().decode(Reply.self, from: data)
        guard http.statusCode != 200 || reply?.status != "deleted" else { return }
        throw Self.error(status: http.statusCode, reply: reply,
                         retryAfterHeader: http.value(forHTTPHeaderField: "Retry-After"))
    }

    private struct Reply: Decodable {
        let status: String?
        let error: String?
        let retryAfter: TimeInterval?
    }

    private static func error(status: Int, reply: Reply?, retryAfterHeader: String?) -> AccountDeletionError {
        switch status {
        case 400, 405, 413, 415:
            return .invalidRequest
        case 401:
            return .unauthorized
        case 403 where reply?.error == "not_allowed":
            return .notAllowed
        case 403, 404:
            // From the platform, when the function isn't deployed or public.
            return .unavailable
        case 429:
            return .rateLimited(
                retryAfter: CatalogShowDetailError.retryAfterSeconds(retryAfterHeader) ?? reply?.retryAfter
            )
        case 503 where reply?.error == "unavailable":
            return .unavailable
        case 500 where reply?.error == "incomplete":
            return .incomplete
        default:
            // Includes a 5xx from the platform, which can end a deletion that was running.
            return .unconfirmed
        }
    }
}

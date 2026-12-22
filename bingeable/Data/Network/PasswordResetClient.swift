import Foundation

/// Who a reset code goes to.
nonisolated enum PasswordResetRecipient: Equatable, Sendable {
    /// An address typed while signed out or in guest mode.
    case email(String)
    /// The signed-in account's own address, which the server reads from the account.
    case signedInAccount
}

/// One reset in progress. Keep it in memory only.
nonisolated struct PasswordResetChallenge: Equatable, Sendable {
    let id: String
    /// Seconds until the code stops working.
    let expiresIn: TimeInterval
    /// Seconds until another code can be requested.
    let resendIn: TimeInterval
}

/// Proof that the code was right, good for one new password. Keep it in memory only.
nonisolated struct PasswordResetTicket: Equatable, Sendable {
    let value: String
    /// Seconds until the ticket stops working.
    let expiresIn: TimeInterval
}

/// The three calls behind a password reset by emailed code. Every method throws
/// `PasswordResetError`, or `CancellationError` when its task is cancelled.
nonisolated protocol PasswordResetServing: Sendable {
    /// Asks for a code. Succeeds the same way whether or not an account uses the address.
    func requestCode(for recipient: PasswordResetRecipient) async throws -> PasswordResetChallenge
    /// Sends a new code for the same reset. The earlier code stops working.
    func resendCode(challengeID: String) async throws -> PasswordResetChallenge
    /// Checks a code. Safe to repeat right after a lost reply.
    func verifyCode(_ code: String, challengeID: String) async throws -> PasswordResetTicket
    /// Sets the new password. Screens call `SessionManager.finishPasswordReset` instead, which
    /// also signs in.
    func complete(challengeID: String, ticket: String, newPassword: String) async throws
}

nonisolated enum PasswordResetError: LocalizedError, Equatable {
    case invalidRequest
    case invalidEmail
    case weakPassword
    /// The signed-in session is no longer accepted.
    case unauthorized
    case wrongCode(attemptsLeft: Int?)
    case expired
    case startAgain
    case tooManyTries
    case rateLimited(retryAfter: TimeInterval?)
    /// The service is off, failing or not deployed. Screens offer the emailed link instead.
    case unavailable
    case offline
    /// The request got no reply (timeout, dropped connection, refused redirect).
    case network
    /// A reply that isn't in the expected shape.
    case invalidResponse

    /// Whether a new password may have been saved even though the call failed.
    var leavesOutcomeUnknown: Bool {
        switch self {
        case .unavailable, .offline, .network, .invalidResponse: true
        default: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidEmail:
            return "Enter a valid email address."
        case .weakPassword:
            return "That password is too easy to guess. Try a longer one."
        case .unauthorized:
            return "Sign in again to reset your password."
        case let .wrongCode(attemptsLeft):
            guard let attemptsLeft else { return "That code isn\u{2019}t right." }
            return "That code isn\u{2019}t right. \(attemptsLeft) \(attemptsLeft == 1 ? "try" : "tries") left."
        case .expired:
            return "That code has expired. Send a new one."
        case .startAgain:
            return "This took too long. Send a new code."
        case .tooManyTries:
            return "Too many tries. Start again to get a new code."
        case let .rateLimited(retryAfter):
            guard let retryAfter else { return "Too many tries. Wait a few minutes, then try again." }
            if retryAfter < 60 {
                let seconds = max(1, Int(retryAfter.rounded(.up)))
                return "Try again in \(seconds) \(seconds == 1 ? "second" : "seconds")."
            }
            let minutes = Int((retryAfter / 60).rounded(.up))
            if minutes >= 60 {
                // The server reports an hour at most, and the real wait can be longer.
                let hours = Int((retryAfter / 3600).rounded(.up))
                return "Wait at least \(hours) \(hours == 1 ? "hour" : "hours"), then try again."
            }
            return "Try again in \(minutes) \(minutes == 1 ? "minute" : "minutes")."
        case .unavailable:
            return "We can\u{2019}t reset passwords right now."
        case .offline:
            return "You\u{2019}re offline. Check your connection and try again."
        case .invalidRequest, .network, .invalidResponse:
            return "Something went wrong. Try again."
        }
    }
}

/// Calls the password reset functions. Requests carry an App Check token when one is at hand
/// and go out without it otherwise. Nothing sent or received is stored or logged.
nonisolated struct PasswordResetClient: PasswordResetServing {
    typealias AppCheckToken = @Sendable () async throws -> String?
    /// The signed-in account's ID token, or nil when no real account is signed in.
    typealias AccountToken = @Sendable () async throws -> String?

    enum Function: String, CaseIterable {
        case request = "requestPasswordReset"
        case verify = "verifyPasswordResetCode"
        case complete = "completePasswordReset"
    }

    private let endpoint: @Sendable (Function) -> URL?
    private let send: CatalogFunctionEndpoint.SendRequest
    private let accountToken: AccountToken
    private let appCheckToken: AppCheckToken
    private let appCheckTimeout: Duration

    init(
        endpoint: @escaping @Sendable (Function) -> URL? = {
            CatalogFunctionEndpoint.configuredURL(function: $0.rawValue)
        },
        send: @escaping CatalogFunctionEndpoint.SendRequest = CatalogFunctionEndpoint.send,
        appCheckToken: @escaping AppCheckToken = { try await FirebaseCatalogCredentialProvider.firebaseAppCheckToken(false) },
        appCheckTimeout: Duration = .seconds(3),
        accountToken: @escaping AccountToken
    ) {
        self.endpoint = endpoint
        self.send = send
        self.appCheckToken = appCheckToken
        self.appCheckTimeout = appCheckTimeout
        self.accountToken = accountToken
    }

    func requestCode(for recipient: PasswordResetRecipient) async throws -> PasswordResetChallenge {
        switch recipient {
        case let .email(email):
            return try await challenge(body: ["email": email])
        case .signedInAccount:
            let token: String?
            do {
                token = try await accountToken()
            } catch {
                throw Self.tokenError(error)
            }
            guard let token else { throw PasswordResetError.unauthorized }
            return try await challenge(body: [:], idToken: token)
        }
    }

    func resendCode(challengeID: String) async throws -> PasswordResetChallenge {
        try await challenge(body: ["challengeId": challengeID])
    }

    func verifyCode(_ code: String, challengeID: String) async throws -> PasswordResetTicket {
        let reply: TicketReply = try await post(
            .verify, body: ["challengeId": challengeID, "code": code], expectedStatus: 200
        )
        guard !reply.ticket.isEmpty else { throw PasswordResetError.invalidResponse }
        return PasswordResetTicket(value: reply.ticket, expiresIn: reply.expiresIn)
    }

    func complete(challengeID: String, ticket: String, newPassword: String) async throws {
        let reply: CompletionReply = try await post(
            .complete,
            body: ["challengeId": challengeID, "ticket": ticket, "newPassword": newPassword],
            expectedStatus: 200,
            // Longer than the server's own 20 s limit, so a slow success isn't cut off.
            timeout: 30
        )
        guard reply.status == "changed" else { throw PasswordResetError.invalidResponse }
    }

    // MARK: - Transport

    private struct ChallengeReply: Decodable {
        let challengeId: String
        let expiresIn: TimeInterval
        let resendIn: TimeInterval
    }

    private struct TicketReply: Decodable {
        let ticket: String
        let expiresIn: TimeInterval
    }

    private struct CompletionReply: Decodable {
        let status: String
    }

    private struct ErrorReply: Decodable {
        let error: String?
        let attemptsLeft: Int?
        let retryAfter: TimeInterval?
    }

    private func challenge(body: [String: String], idToken: String? = nil) async throws -> PasswordResetChallenge {
        let reply: ChallengeReply = try await post(.request, body: body, idToken: idToken, expectedStatus: 202)
        guard !reply.challengeId.isEmpty else { throw PasswordResetError.invalidResponse }
        return PasswordResetChallenge(id: reply.challengeId, expiresIn: reply.expiresIn, resendIn: reply.resendIn)
    }

    private func post<Reply: Decodable>(
        _ function: Function,
        body: [String: String],
        idToken: String? = nil,
        expectedStatus: Int,
        timeout: TimeInterval = 20
    ) async throws -> Reply {
        guard let url = endpoint(function) else { throw PasswordResetError.unavailable }
        let tokens = CatalogCredentials(idToken: idToken, appCheckToken: await availableAppCheckToken())
        try Task.checkCancellation()
        let request = tokens.applied(to: CatalogFunctionEndpoint.jsonRequest(
            to: url, body: try JSONEncoder().encode(body), timeout: timeout
        ))

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await send(request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw CatalogCredentialFailure.isOffline(error) ? PasswordResetError.offline : .network
        }

        guard let http = response as? HTTPURLResponse else { throw PasswordResetError.invalidResponse }
        guard http.statusCode == expectedStatus else {
            throw Self.error(
                status: http.statusCode, body: data, retryAfterHeader: http.value(forHTTPHeaderField: "Retry-After")
            )
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
            throw PasswordResetError.invalidResponse
        }
        return reply
    }

    /// Nil when App Check fails or takes too long; the request is sent either way.
    private func availableAppCheckToken() async -> String? {
        let token = try? await CatalogTokenDeadline.value(within: appCheckTimeout, appCheckToken)
        return token ?? nil
    }

    private static func tokenError(_ error: any Error) -> any Error {
        if error is CancellationError { return error }
        if CatalogCredentialFailure.isOffline(error) { return PasswordResetError.offline }
        return CatalogCredentialFailure.isStaleUser(error) ? PasswordResetError.unauthorized : PasswordResetError.network
    }

    static func error(status: Int, body: Data, retryAfterHeader: String?) -> PasswordResetError {
        let reply = try? JSONDecoder().decode(ErrorReply.self, from: body)
        switch status {
        case 400:
            switch reply?.error {
            case "invalid_email": return .invalidEmail
            case "weak_password": return .weakPassword
            default: return .invalidRequest
            }
        case 401:
            return .unauthorized
        case 405, 413, 415:
            return .invalidRequest
        case 403, 404, 500...599:
            // 403 and 404 come from the platform when the functions aren't deployed or public.
            return .unavailable
        case 410:
            return reply?.error == "expired" ? .expired : .startAgain
        case 422:
            return .wrongCode(attemptsLeft: reply?.attemptsLeft)
        case 429:
            if reply?.error == "too_many_tries" { return .tooManyTries }
            return .rateLimited(
                retryAfter: CatalogShowDetailError.retryAfterSeconds(retryAfterHeader) ?? reply?.retryAfter
            )
        default:
            return .invalidResponse
        }
    }
}

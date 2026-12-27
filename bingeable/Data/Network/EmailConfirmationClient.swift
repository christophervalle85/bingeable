import Foundation

/// What a code sent by email is for.
nonisolated enum EmailCodePurpose: Equatable, Sendable {
    /// The account's own address, which the server reads from the account.
    case confirm
    /// A new address for the account.
    case change(to: String)
}

/// One request for a code. Keep it in memory only.
nonisolated struct EmailChallenge: Equatable, Sendable {
    let id: String
    let purpose: EmailCodePurpose
    /// Seconds until the code stops working.
    let expiresIn: TimeInterval
    /// Seconds until another code can be requested.
    let resendIn: TimeInterval
}

nonisolated enum EmailCodeSending: Equatable, Sendable {
    case sent(EmailChallenge)
    /// There is nothing to confirm any more.
    case alreadyConfirmed
}

/// The calls behind confirming and changing an account's email. Every method throws
/// `EmailConfirmationError`, or `CancellationError` when its task is cancelled. Screens call
/// `SessionManager` instead, which also keeps the account signed in and up to date.
nonisolated protocol EmailConfirming: Sendable {
    /// Sends a code. With `replacing`, a new one for the same request; the earlier code then
    /// stops working.
    func sendCode(for purpose: EmailCodePurpose, replacing challengeID: String?, idToken: String) async throws -> EmailCodeSending
    /// Checks a code, then confirms or changes the address. Returns the address the account has now.
    func confirm(_ code: String, for challenge: EmailChallenge, idToken: String) async throws -> String
    /// Ends changes of the account's address that were asked for and not confirmed. Safe to repeat.
    func endEmailChanges(idToken: String) async throws
}

/// How a change stopped after the account's sessions had ended, so that it has to sign in again.
nonisolated enum EmailChangeStop: Equatable, Sendable {
    /// Another account has the new address. The old one is still in use.
    case emailInUse
    /// The old address is still in use.
    case failed
    /// The account may have either address.
    case unclear
}

nonisolated enum EmailConfirmationError: LocalizedError, Equatable {
    enum DomainProblem: String, Sendable {
        case missing
        case takesNoMail = "no_mail"
    }

    /// Sent along when the wait is longer than `retryAfter` can say.
    enum LongWait: String, Sendable {
        /// Up to a day.
        case tomorrow
        /// More than a day.
        case later
    }

    case invalidRequest
    /// Malformed, or the address the account has already.
    case invalidEmail
    /// The signed-in session isn't accepted.
    case unauthorized
    case notAllowed
    /// The password has to be entered before the change can go on. See `SessionManager.signInAgain`.
    case signInAgain
    /// Another account has the new address. Nothing was changed, and the code is used up.
    case emailInUse
    case expired
    /// The code can't be used any more.
    case startAgain
    case wrongCode(attemptsLeft: Int?)
    case undeliverableDomain(DomainProblem)
    case rateLimited(retryAfter: TimeInterval?, longWait: LongWait?)
    case tooManyTries
    /// The day's emails are used up.
    case dailyLimit
    /// After sending a code again, the earlier one doesn't work any more either.
    case sendFailed
    /// The service is off, failing or not deployed.
    case unavailable
    case changeStopped(EmailChangeStop)
    case offline
    /// The request got no reply (timeout, dropped connection, refused redirect).
    case network
    /// A reply that isn't in the expected shape, for example from the platform.
    case invalidResponse

    /// Whether the server may have done what was asked although no usable reply came.
    var leavesOutcomeUnknown: Bool {
        switch self {
        case .offline, .network, .invalidResponse: true
        default: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidEmail:
            return "Enter a different email address."
        case .unauthorized, .invalidRequest, .notAllowed, .network, .invalidResponse:
            return "Something went wrong. Try again."
        case .signInAgain:
            return "Enter your password to change your email."
        case .emailInUse, .changeStopped(.emailInUse):
            return "Another account already uses that email."
        case .expired:
            return "That code has expired. Send a new one."
        case .startAgain:
            return "That code no longer works. Send a new one."
        case let .wrongCode(attemptsLeft):
            return PasswordResetError.wrongCode(attemptsLeft: attemptsLeft).errorDescription
        case .undeliverableDomain(.missing):
            return "We can\u{2019}t find that email\u{2019}s domain. Check it for a typo."
        case .undeliverableDomain(.takesNoMail):
            return "That email\u{2019}s domain can\u{2019}t receive email. Check it for a typo."
        case .rateLimited(_, .tomorrow):
            return "We can\u{2019}t do that right now. Try again tomorrow."
        case .rateLimited(_, .later):
            return "We can\u{2019}t do that right now. Try again in a few days."
        case let .rateLimited(retryAfter, nil):
            guard retryAfter != nil else { return "Wait a few minutes, then try again." }
            return PasswordResetError.rateLimited(retryAfter: retryAfter).errorDescription
        case .tooManyTries:
            return "Too many tries. Send a new code."
        case .dailyLimit:
            return "We can\u{2019}t send codes right now. Try again tomorrow."
        case .sendFailed:
            return "We couldn\u{2019}t send the code. Try again."
        case .unavailable:
            return "We can\u{2019}t do that right now. Try again in a moment."
        case .changeStopped(.failed):
            return "We couldn\u{2019}t change your email. Try again."
        case .changeStopped(.unclear):
            return "We couldn\u{2019}t confirm the change."
        case .offline:
            return "You\u{2019}re offline. Check your connection and try again."
        }
    }
}

/// Calls the email confirmation functions. Requests carry the account's ID token, and an App Check
/// token when one is at hand. Nothing sent or received is stored or logged.
nonisolated struct EmailConfirmationClient: EmailConfirming {
    enum Function: String, CaseIterable {
        case send = "sendEmailConfirmation"
        case confirm = "confirmEmail"
        case endChanges = "endEmailChanges"

        /// Longer than the server's own limits of 45, 60 and 20 s, so a slow success isn't cut off.
        var timeout: TimeInterval {
            switch self {
            case .send: 60
            case .confirm: 75
            case .endChanges: 30
            }
        }
    }

    private let endpoint: @Sendable (Function) -> URL?
    private let send: CatalogFunctionEndpoint.SendRequest
    private let appCheckToken: PasswordResetClient.AppCheckToken
    private let appCheckTimeout: Duration

    init(
        endpoint: @escaping @Sendable (Function) -> URL? = {
            CatalogFunctionEndpoint.configuredURL(function: $0.rawValue)
        },
        send: @escaping CatalogFunctionEndpoint.SendRequest = CatalogFunctionEndpoint.send,
        appCheckToken: @escaping PasswordResetClient.AppCheckToken = {
            try await FirebaseCatalogCredentialProvider.firebaseAppCheckToken(false)
        },
        // The server insists on this token, so it gets longer than where it's optional.
        appCheckTimeout: Duration = .seconds(10)
    ) {
        self.endpoint = endpoint
        self.send = send
        self.appCheckToken = appCheckToken
        self.appCheckTimeout = appCheckTimeout
    }

    func sendCode(
        for purpose: EmailCodePurpose, replacing challengeID: String?, idToken: String
    ) async throws -> EmailCodeSending {
        var body: [String: String] = [:]
        if case let .change(address) = purpose { body["email"] = address }
        if let challengeID {
            body["challengeId"] = challengeID
        } else {
            body["purpose"] = purpose == .confirm ? "confirm" : "change"
        }

        let (status, data) = try await post(.send, body: body, idToken: idToken)
        if status == 200, let reply = Self.decode(StatusReply.self, data), reply.status == "already_confirmed" {
            return .alreadyConfirmed
        }
        guard status == 202, let reply = Self.decode(ChallengeReply.self, data), !reply.challengeId.isEmpty else {
            throw EmailConfirmationError.invalidResponse
        }
        return .sent(EmailChallenge(
            id: reply.challengeId, purpose: purpose, expiresIn: reply.expiresIn, resendIn: reply.resendIn
        ))
    }

    func confirm(_ code: String, for challenge: EmailChallenge, idToken: String) async throws -> String {
        var body = ["challengeId": challenge.id, "code": code]
        if case let .change(address) = challenge.purpose { body["email"] = address }

        let (status, data) = try await post(.confirm, body: body, idToken: idToken)
        let expected = challenge.purpose == .confirm ? "confirmed" : "changed"
        guard status == 200, let reply = Self.decode(StatusReply.self, data), reply.status == expected,
              let email = reply.email, !email.isEmpty else { throw EmailConfirmationError.invalidResponse }
        return email
    }

    func endEmailChanges(idToken: String) async throws {
        let (status, data) = try await post(.endChanges, body: [:], idToken: idToken)
        guard status == 200, Self.decode(StatusReply.self, data)?.status == "ended" else {
            throw EmailConfirmationError.invalidResponse
        }
    }

    // MARK: - Transport

    private struct ChallengeReply: Decodable {
        let challengeId: String
        let expiresIn: TimeInterval
        let resendIn: TimeInterval
    }

    private struct StatusReply: Decodable {
        let status: String
        let email: String?
    }

    private struct ErrorReply: Decodable {
        let error: String?
        let attemptsLeft: Int?
        let retryAfter: TimeInterval?
        let tryAgain: String?
        let reason: String?
        let signInWith: String?
    }

    private static func decode<Reply: Decodable>(_ type: Reply.Type, _ data: Data) -> Reply? {
        try? JSONDecoder().decode(type, from: data)
    }

    /// The status and body of a reply that reports success.
    private func post(_ function: Function, body: [String: String], idToken: String) async throws -> (Int, Data) {
        guard let url = endpoint(function) else { throw EmailConfirmationError.unavailable }
        // Nil when App Check fails or takes too long; the request is sent either way.
        let checkToken = (try? await CatalogTokenDeadline.value(within: appCheckTimeout, appCheckToken)) ?? nil
        try Task.checkCancellation()
        let request = CatalogCredentials(idToken: idToken, appCheckToken: checkToken).applied(
            to: CatalogFunctionEndpoint.jsonRequest(to: url, body: try JSONEncoder().encode(body), timeout: function.timeout)
        )

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await send(request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw CatalogCredentialFailure.isOffline(error) ? EmailConfirmationError.offline : .network
        }
        guard let http = response as? HTTPURLResponse else { throw EmailConfirmationError.invalidResponse }
        guard !(200...299).contains(http.statusCode) else { return (http.statusCode, data) }
        throw Self.error(
            status: http.statusCode, body: data, retryAfterHeader: http.value(forHTTPHeaderField: "Retry-After")
        )
    }

    static func error(status: Int, body: Data, retryAfterHeader: String?) -> EmailConfirmationError {
        let reply = decode(ErrorReply.self, body)
        if status == 409 || status == 503, let address = reply?.signInWith {
            guard address == "old" else { return .changeStopped(.unclear) }
            return .changeStopped(status == 409 ? .emailInUse : .failed)
        }
        switch (status, reply?.error) {
        case (400, "invalid_email"):
            return .invalidEmail
        case (400, _), (405, _), (413, _), (415, _):
            return .invalidRequest
        case (401, _):
            return .unauthorized
        case (403, "not_allowed"):
            return .notAllowed
        case (403, "sign_in_again"):
            return .signInAgain
        case (403, _), (404, _):
            // From the platform, when the functions aren't deployed or public.
            return .unavailable
        case (409, "email_in_use"):
            return .emailInUse
        case (410, "expired"):
            return .expired
        case (410, _):
            return .startAgain
        case (422, "wrong_code"):
            return .wrongCode(attemptsLeft: reply?.attemptsLeft)
        case (422, "undeliverable_domain"):
            return .undeliverableDomain(reply?.reason.flatMap(EmailConfirmationError.DomainProblem.init) ?? .takesNoMail)
        case (429, "too_many_tries"):
            return .tooManyTries
        case (429, _):
            return .rateLimited(
                retryAfter: CatalogShowDetailError.retryAfterSeconds(retryAfterHeader) ?? reply?.retryAfter,
                longWait: reply?.tryAgain.flatMap(EmailConfirmationError.LongWait.init)
            )
        case (503, "daily_limit"):
            return .dailyLimit
        case (503, "send_failed"):
            return .sendFailed
        case (503, "unavailable"):
            return .unavailable
        default:
            // Includes a 5xx from the platform, which can end a change that was running.
            return .invalidResponse
        }
    }
}

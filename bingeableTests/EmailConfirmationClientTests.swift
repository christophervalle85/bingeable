import Foundation
import Testing
@testable import bingeable

/// Requests, replies and errors of the email confirmation functions, over a stubbed transport.
struct EmailConfirmationClientTests {

    // MARK: - Requests

    @Test("Each request for a code sends the agreed fields", arguments: [
        (EmailCodePurpose.confirm, nil, ["purpose": "confirm"]),
        (.change(to: "new@example.com"), nil, ["purpose": "change", "email": "new@example.com"]),
        (.confirm, "ch-1", ["challengeId": "ch-1"]),
        (.change(to: "new@example.com"), "ch-1", ["challengeId": "ch-1", "email": "new@example.com"])
    ] as [(EmailCodePurpose, String?, [String: String])])
    func sendRequests(purpose: EmailCodePurpose, replacing: String?, fields: [String: String]) async throws {
        let transport = StubTransport(status: 202, body: #"{"challengeId":"ch-2","expiresIn":600,"resendIn":60}"#)
        let sending = try await makeClient(transport).sendCode(for: purpose, replacing: replacing, idToken: "id-1")

        #expect(sending == .sent(EmailChallenge(id: "ch-2", purpose: purpose, expiresIn: 600, resendIn: 60)))
        let request = try #require(await transport.requests.first)
        #expect(request.url?.absoluteString == "https://email.example/sendEmailConfirmation")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer id-1")
        #expect(request.value(forHTTPHeaderField: "X-Firebase-AppCheck") == "check-1")
        #expect(try body(of: request) == fields)
    }

    @Test("Checking a code sends the new address only for a change", arguments: [
        (EmailCodePurpose.confirm, "confirmed", ["challengeId": "ch-1", "code": "12345678"]),
        (.change(to: "new@example.com"), "changed", ["challengeId": "ch-1", "code": "12345678", "email": "new@example.com"])
    ])
    func confirmRequests(purpose: EmailCodePurpose, status: String, fields: [String: String]) async throws {
        let transport = StubTransport(status: 200, body: #"{"status":"\#(status)","email":"server@example.com"}"#)
        let address = try await makeClient(transport).confirm("12345678", for: Self.challenge(purpose), idToken: "id-1")

        #expect(address == "server@example.com")
        let request = try #require(await transport.requests.first)
        #expect(request.url?.lastPathComponent == "confirmEmail")
        #expect(try body(of: request) == fields)
    }

    @Test("Ending open changes sends an empty body")
    func endRequest() async throws {
        let transport = StubTransport(status: 200, body: #"{"status":"ended"}"#)
        try await makeClient(transport).endEmailChanges(idToken: "id-1")
        let request = try #require(await transport.requests.first)
        #expect(request.url?.lastPathComponent == "endEmailChanges")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer id-1")
        #expect(try body(of: request) == [:])
    }

    @Test("An address that is confirmed already needs no code")
    func alreadyConfirmed() async throws {
        let transport = StubTransport(status: 200, body: #"{"status":"already_confirmed"}"#)
        #expect(try await makeClient(transport).sendCode(for: .confirm, replacing: nil, idToken: "id-1") == .alreadyConfirmed)
    }

    @Test("Each request waits longer than the server may take", arguments: [
        (EmailConfirmationClient.Function.send, 45.0), (.confirm, 60), (.endChanges, 20)
    ])
    func timeouts(function: EmailConfirmationClient.Function, serverLimit: TimeInterval) async throws {
        let transport = StubTransport(status: 500)
        let client = makeClient(transport)
        switch function {
        case .send: _ = try? await client.sendCode(for: .confirm, replacing: nil, idToken: "id-1")
        case .confirm: _ = try? await client.confirm("12345678", for: Self.challenge(.confirm), idToken: "id-1")
        case .endChanges: try? await client.endEmailChanges(idToken: "id-1")
        }
        let request = try #require(await transport.requests.first)
        #expect(request.url?.lastPathComponent == function.rawValue)
        #expect(request.timeoutInterval > serverLimit)
    }

    @Test("A failing or slow App Check token doesn't hold the request up for good", arguments: [true, false])
    func appCheckToken(fails: Bool) async throws {
        let transport = StubTransport(status: 200, body: #"{"status":"ended"}"#)
        let client = EmailConfirmationClient(
            endpoint: Self.endpoint,
            send: transport.send,
            appCheckToken: {
                if fails { throw URLError(.notConnectedToInternet) }
                try await Task.sleep(for: .seconds(60))
                return "late"
            },
            appCheckTimeout: .milliseconds(20)
        )
        try await client.endEmailChanges(idToken: "id-1")
        let request = try #require(await transport.requests.first)
        #expect(request.value(forHTTPHeaderField: "X-Firebase-AppCheck") == nil)
    }

    // MARK: - Errors

    @Test("Every error reply maps to its own case", arguments: [
        (400, #"{"error":"invalid_request"}"#, EmailConfirmationError.invalidRequest),
        (400, #"{"error":"invalid_email"}"#, .invalidEmail),
        (401, #"{"error":"unauthorized"}"#, .unauthorized),
        (403, #"{"error":"not_allowed"}"#, .notAllowed),
        (403, #"{"error":"sign_in_again"}"#, .signInAgain),
        (405, #"{"error":"method_not_allowed"}"#, .invalidRequest),
        (409, #"{"error":"email_in_use"}"#, .emailInUse),
        (409, #"{"error":"email_in_use","signInWith":"old"}"#, .changeStopped(.emailInUse)),
        (410, #"{"error":"expired"}"#, .expired),
        (410, #"{"error":"start_again"}"#, .startAgain),
        (413, "", .invalidRequest),
        (415, #"{"error":"unsupported_media_type"}"#, .invalidRequest),
        (422, #"{"error":"wrong_code","attemptsLeft":3}"#, .wrongCode(attemptsLeft: 3)),
        (422, #"{"error":"undeliverable_domain","reason":"missing"}"#, .undeliverableDomain(.missing)),
        (422, #"{"error":"undeliverable_domain","reason":"no_mail"}"#, .undeliverableDomain(.takesNoMail)),
        (429, #"{"error":"rate_limited","retryAfter":720}"#, .rateLimited(retryAfter: 720, longWait: nil)),
        (429, #"{"error":"rate_limited","retryAfter":3600,"tryAgain":"tomorrow"}"#,
         .rateLimited(retryAfter: 3_600, longWait: .tomorrow)),
        (429, #"{"error":"rate_limited","retryAfter":3600,"tryAgain":"later"}"#,
         .rateLimited(retryAfter: 3_600, longWait: .later)),
        (429, "", .rateLimited(retryAfter: nil, longWait: nil)),
        (429, #"{"error":"too_many_tries"}"#, .tooManyTries),
        (503, #"{"error":"daily_limit"}"#, .dailyLimit),
        (503, #"{"error":"send_failed"}"#, .sendFailed),
        (503, #"{"error":"unavailable"}"#, .unavailable),
        (503, #"{"error":"unavailable","signInWith":"old"}"#, .changeStopped(.failed)),
        (503, #"{"error":"unavailable","signInWith":"either"}"#, .changeStopped(.unclear)),
        (503, #"{"error":"unavailable","signInWith":"other"}"#, .changeStopped(.unclear)),
        // From the platform: not deployed, or stopped with an unknown result.
        (403, "<html>", .unavailable),
        (404, "<html>", .unavailable),
        (500, "", .invalidResponse),
        (503, "<html>", .invalidResponse),
        (504, "", .invalidResponse),
        (302, "", .invalidResponse),
        (200, #"{"status":"changed","email":"new@example.com"}"#, .invalidResponse),
        (200, #"{"status":"confirmed"}"#, .invalidResponse),
        (200, "not json", .invalidResponse)
    ])
    func errorMapping(status: Int, body: String, expected: EmailConfirmationError) async {
        let client = makeClient(StubTransport(status: status, body: body))
        await #expect(throws: expected) {
            _ = try await client.confirm("12345678", for: Self.challenge(.confirm), idToken: "id-1")
        }
    }

    @Test("Success replies in the wrong shape are refused")
    func malformedReplies() async {
        for (status, body) in [(202, "{}"), (202, #"{"challengeId":"","expiresIn":600,"resendIn":60}"#),
                               (200, #"{"status":"changed"}"#)] {
            await #expect(throws: EmailConfirmationError.invalidResponse) {
                _ = try await makeClient(StubTransport(status: status, body: body))
                    .sendCode(for: .confirm, replacing: nil, idToken: "id-1")
            }
        }
        await #expect(throws: EmailConfirmationError.invalidResponse) {
            try await makeClient(StubTransport(status: 200, body: "{}")).endEmailChanges(idToken: "id-1")
        }
    }

    @Test("The Retry-After header wins over the body")
    func retryAfterHeader() async {
        let transport = StubTransport(
            status: 429, body: #"{"error":"rate_limited","retryAfter":5}"#, headers: ["Retry-After": "90"]
        )
        await #expect(throws: EmailConfirmationError.rateLimited(retryAfter: 90, longWait: nil)) {
            try await makeClient(transport).endEmailChanges(idToken: "id-1")
        }
    }

    @Test("Transport failures map to offline, network or cancelled")
    func transportFailures() async {
        for (code, expected) in [(URLError.Code.notConnectedToInternet, EmailConfirmationError.offline), (.timedOut, .network)] {
            await #expect(throws: expected) {
                try await makeClient(StubTransport(failure: code)).endEmailChanges(idToken: "id-1")
            }
        }
        await #expect(throws: CancellationError.self) {
            try await makeClient(StubTransport(failure: .cancelled)).endEmailChanges(idToken: "id-1")
        }
    }

    @Test("Without an endpoint the service is unavailable")
    func missingEndpoint() async {
        let client = EmailConfirmationClient(endpoint: { _ in nil }, appCheckToken: { nil })
        await #expect(throws: EmailConfirmationError.unavailable) { try await client.endEmailChanges(idToken: "id-1") }
    }

    @Test("Messages count tries, and name the wait", arguments: [
        (EmailConfirmationError.wrongCode(attemptsLeft: 1), "That code isn\u{2019}t right. 1 try left."),
        (.rateLimited(retryAfter: 42, longWait: nil), "Try again in 42 seconds."),
        (.rateLimited(retryAfter: 700, longWait: nil), "Try again in 12 minutes."),
        (.rateLimited(retryAfter: nil, longWait: nil), "Wait a few minutes, then try again."),
        (.rateLimited(retryAfter: 3_600, longWait: .tomorrow), "We can\u{2019}t do that right now. Try again tomorrow."),
        (.rateLimited(retryAfter: 3_600, longWait: .later), "We can\u{2019}t do that right now. Try again in a few days."),
        (.dailyLimit, "We can\u{2019}t send codes right now. Try again tomorrow.")
    ])
    func messages(error: EmailConfirmationError, text: String) {
        #expect(error.localizedDescription == text)
    }

    // MARK: - Helpers

    private static let endpoint: @Sendable (EmailConfirmationClient.Function) -> URL? = {
        URL(string: "https://email.example/\($0.rawValue)")
    }

    private static func challenge(_ purpose: EmailCodePurpose) -> EmailChallenge {
        EmailChallenge(id: "ch-1", purpose: purpose, expiresIn: 600, resendIn: 60)
    }

    private func makeClient(_ transport: StubTransport) -> EmailConfirmationClient {
        EmailConfirmationClient(endpoint: Self.endpoint, send: transport.send, appCheckToken: { "check-1" })
    }

    private func body(of request: URLRequest) throws -> [String: String] {
        try JSONDecoder().decode([String: String].self, from: try #require(request.httpBody))
    }
}

private actor StubTransport {
    private(set) var requests: [URLRequest] = []
    private let status: Int
    private let body: String
    private let headers: [String: String]
    private let failure: URLError.Code?

    init(status: Int = 200, body: String = "", headers: [String: String] = [:], failure: URLError.Code? = nil) {
        self.status = status
        self.body = body
        self.headers = headers
        self.failure = failure
    }

    nonisolated var send: CatalogFunctionEndpoint.SendRequest {
        { try await self.respond(to: $0) }
    }

    private func respond(to request: URLRequest) throws -> (Data, URLResponse) {
        requests.append(request)
        if let failure { throw URLError(failure) }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers
        )!
        return (Data(body.utf8), response)
    }
}

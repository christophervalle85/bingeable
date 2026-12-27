import Foundation
import Testing
@testable import bingeable

/// Requests, replies and errors of the password reset functions, over a stubbed transport.
struct PasswordResetClientTests {

    // MARK: - Requests

    @Test("A typed address is sent on its own, with no Authorization header")
    func requestWithEmail() async throws {
        let transport = StubTransport(status: 202, body: Self.challengeBody)
        let client = makeClient(transport, idToken: "id-1", appCheck: "check-1")

        let challenge = try await client.requestCode(for: .email("viewer@example.com"))

        #expect(challenge == PasswordResetChallenge(id: "ch-1", expiresIn: 600, resendIn: 60))
        let request = try #require(await transport.requests.first)
        #expect(request.url?.absoluteString == "https://reset.example/requestPasswordReset")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "X-Firebase-AppCheck") == "check-1")
        #expect(try body(of: request) == ["email": "viewer@example.com"])
    }

    @Test("A signed-in request sends the ID token and an empty body")
    func requestForAccount() async throws {
        let transport = StubTransport(status: 202, body: Self.challengeBody)
        _ = try await makeClient(transport, idToken: "id-1").requestCode(for: .signedInAccount)

        let request = try #require(await transport.requests.first)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer id-1")
        #expect(try body(of: request) == [:])
    }

    @Test("Without a signed-in account, a signed-in request is never sent")
    func requestForAccountWithoutToken() async {
        let transport = StubTransport(status: 202, body: Self.challengeBody)
        await #expect(throws: PasswordResetError.unauthorized) {
            _ = try await makeClient(transport).requestCode(for: .signedInAccount)
        }
        #expect(await transport.requests.isEmpty)
    }

    @Test("A failed ID token fetch says whether the device is offline or the session ended", arguments: [
        (NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet), PasswordResetError.offline),
        (NSError(domain: "FIRAuthErrorDomain", code: 17021), .unauthorized),
        (NSError(domain: "FIRAuthErrorDomain", code: 17020), .network)
    ])
    func accountTokenFailures(failure: NSError, expected: PasswordResetError) async {
        let transport = StubTransport(status: 202, body: Self.challengeBody)
        let client = PasswordResetClient(
            endpoint: Self.endpoint, send: transport.send, appCheckToken: { nil }, accountToken: { throw failure }
        )
        await #expect(throws: expected) { _ = try await client.requestCode(for: .signedInAccount) }
        #expect(await transport.requests.isEmpty)
    }

    @Test("Resend, verify and complete send the agreed fields")
    func otherRequestShapes() async throws {
        let resend = StubTransport(status: 202, body: Self.challengeBody)
        _ = try await makeClient(resend, idToken: "id-1").resendCode(challengeID: "ch-1")
        let resendRequest = try #require(await resend.requests.first)
        #expect(resendRequest.url?.lastPathComponent == "requestPasswordReset")
        #expect(resendRequest.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(try body(of: resendRequest) == ["challengeId": "ch-1"])

        let verify = StubTransport(status: 200, body: #"{"ticket":"t-1","expiresIn":300}"#)
        let ticket = try await makeClient(verify).verifyCode("12345678", challengeID: "ch-1")
        #expect(ticket == PasswordResetTicket(value: "t-1", expiresIn: 300))
        let verifyRequest = try #require(await verify.requests.first)
        #expect(verifyRequest.url?.lastPathComponent == "verifyPasswordResetCode")
        #expect(try body(of: verifyRequest) == ["challengeId": "ch-1", "code": "12345678"])

        let complete = StubTransport(status: 200, body: #"{"status":"changed"}"#)
        try await makeClient(complete).complete(challengeID: "ch-1", ticket: "t-1", newPassword: " pass word ")
        let completeRequest = try #require(await complete.requests.first)
        #expect(completeRequest.timeoutInterval > 45, "The server can take that long and still succeed.")
        #expect(completeRequest.url?.lastPathComponent == "completePasswordReset")
        #expect(try body(of: completeRequest) == ["challengeId": "ch-1", "ticket": "t-1", "newPassword": " pass word "])
    }

    @Test("The request goes out without App Check when its token fails or takes too long", arguments: [true, false])
    func appCheckIsOptional(fails: Bool) async throws {
        let transport = StubTransport(status: 202, body: Self.challengeBody)
        let client = PasswordResetClient(
            endpoint: Self.endpoint,
            send: transport.send,
            appCheckToken: {
                if fails { throw URLError(.notConnectedToInternet) }
                try await Task.sleep(for: .seconds(60))
                return "late"
            },
            appCheckTimeout: .milliseconds(20),
            accountToken: { nil }
        )
        _ = try await client.requestCode(for: .email("viewer@example.com"))
        let request = try #require(await transport.requests.first)
        #expect(request.value(forHTTPHeaderField: "X-Firebase-AppCheck") == nil)
    }

    // MARK: - Errors

    @Test("Every error reply maps to its own case", arguments: [
        (400, #"{"error":"invalid_request"}"#, PasswordResetError.invalidRequest),
        (400, #"{"error":"invalid_email"}"#, .invalidEmail),
        (400, #"{"error":"weak_password"}"#, .weakPassword),
        (401, #"{"error":"unauthorized"}"#, .unauthorized),
        (403, "<html>", .unavailable),
        (404, "<html>", .unavailable),
        (405, "", .invalidRequest),
        (410, #"{"error":"expired"}"#, .expired),
        (410, #"{"error":"start_again"}"#, .startAgain),
        (415, "", .invalidRequest),
        (422, #"{"error":"wrong_code","attemptsLeft":3}"#, .wrongCode(attemptsLeft: 3)),
        (429, #"{"error":"too_many_tries"}"#, .tooManyTries),
        (429, #"{"error":"rate_limited","retryAfter":720}"#, .rateLimited(retryAfter: 720)),
        (429, "", .rateLimited(retryAfter: nil)),
        (500, "", .unavailable),
        (503, #"{"error":"unavailable"}"#, .unavailable),
        (302, "", .invalidResponse),
        (200, #"{"ticket":"","expiresIn":300}"#, .invalidResponse),
        (200, "not json", .invalidResponse)
    ])
    func errorMapping(status: Int, body: String, expected: PasswordResetError) async {
        let client = makeClient(StubTransport(status: status, body: body))
        await #expect(throws: expected) { _ = try await client.verifyCode("12345678", challengeID: "ch-1") }
    }

    @Test("The Retry-After header wins over the body")
    func retryAfterHeader() async {
        let transport = StubTransport(
            status: 429, body: #"{"error":"rate_limited","retryAfter":5}"#, headers: ["Retry-After": "90"]
        )
        await #expect(throws: PasswordResetError.rateLimited(retryAfter: 90)) {
            _ = try await makeClient(transport).requestCode(for: .email("viewer@example.com"))
        }
    }

    @Test("Transport failures map to offline, network or cancelled")
    func transportFailures() async {
        await #expect(throws: PasswordResetError.offline) {
            _ = try await makeClient(StubTransport(failure: .notConnectedToInternet)).resendCode(challengeID: "ch-1")
        }
        await #expect(throws: PasswordResetError.network) {
            _ = try await makeClient(StubTransport(failure: .timedOut)).resendCode(challengeID: "ch-1")
        }
        await #expect(throws: CancellationError.self) {
            _ = try await makeClient(StubTransport(failure: .cancelled)).resendCode(challengeID: "ch-1")
        }
    }

    @Test("Without an endpoint the service is unavailable")
    func missingEndpoint() async {
        let client = PasswordResetClient(endpoint: { _ in nil }, appCheckToken: { nil }, accountToken: { nil })
        await #expect(throws: PasswordResetError.unavailable) {
            _ = try await client.requestCode(for: .email("viewer@example.com"))
        }
    }

    @Test("Messages count tries and round the wait up", arguments: [
        (PasswordResetError.wrongCode(attemptsLeft: 3), "That code isn\u{2019}t right. 3 tries left."),
        (.wrongCode(attemptsLeft: 1), "That code isn\u{2019}t right. 1 try left."),
        (.rateLimited(retryAfter: 700), "Try again in 12 minutes."),
        (.rateLimited(retryAfter: 60), "Try again in 1 minute."),
        (.rateLimited(retryAfter: 3_600), "Wait at least 1 hour, then try again."),
        (.rateLimited(retryAfter: 3_540), "Try again in 59 minutes."),
        (.rateLimited(retryAfter: 86_000), "Wait at least 24 hours, then try again."),
        (.rateLimited(retryAfter: 42), "Try again in 42 seconds.")
    ])
    func messages(error: PasswordResetError, text: String) {
        #expect(error.localizedDescription == text)
    }

    // MARK: - Helpers

    private static let challengeBody = #"{"challengeId":"ch-1","expiresIn":600,"resendIn":60}"#
    private static let endpoint: @Sendable (PasswordResetClient.Function) -> URL? = {
        URL(string: "https://reset.example/\($0.rawValue)")
    }

    private func makeClient(
        _ transport: StubTransport, idToken: String? = nil, appCheck: String? = nil
    ) -> PasswordResetClient {
        PasswordResetClient(
            endpoint: Self.endpoint, send: transport.send, appCheckToken: { appCheck }, accountToken: { idToken }
        )
    }

    private func body(of request: URLRequest) throws -> [String: String] {
        try JSONDecoder().decode([String: String].self, from: try #require(request.httpBody))
    }
}

/// Answers every request the same way and keeps what it was sent.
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

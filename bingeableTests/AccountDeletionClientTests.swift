import Foundation
import Testing
@testable import bingeable

/// The account deletion request, its replies and its errors, over a stubbed transport.
struct AccountDeletionClientTests {
    @Test("Sends the agreed request, with tokens in headers and no account details")
    func request() async throws {
        let transport = Transport(status: 200, body: #"{"status":"deleted"}"#)
        try await client(transport, appCheck: "check-1").deleteAccount(idToken: "id-1")

        let request = try #require(await transport.requests.first)
        #expect(await transport.requests.count == 1)
        #expect(request.url?.absoluteString == "https://delete.example/deleteAccount")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer id-1")
        #expect(request.value(forHTTPHeaderField: "X-Firebase-AppCheck") == "check-1")
        #expect(request.httpBody == Data(#"{"confirm":"delete-account"}"#.utf8))
        #expect(request.timeoutInterval > 120, "The server can take that long and still succeed.")
    }

    @Test("Without an App Check token the request still goes out")
    func withoutAppCheck() async throws {
        let transport = Transport(status: 200, body: #"{"status":"deleted"}"#)
        try await AccountDeletionClient(
            endpoint: { URL(string: "https://delete.example/deleteAccount") }, send: transport.send,
            appCheckToken: { throw URLError(.timedOut) }
        ).deleteAccount(idToken: "id-1")
        #expect(await transport.requests.first?.value(forHTTPHeaderField: "X-Firebase-AppCheck") == nil)
    }

    @Test("Replies that mean nothing was deleted", arguments: [
        (400, #"{"error":"invalid_request"}"#, AccountDeletionError.invalidRequest),
        (401, #"{"error":"unauthorized"}"#, .unauthorized),
        (403, #"{"error":"not_allowed"}"#, .notAllowed),
        (403, "<html>Forbidden</html>", .unavailable),
        (404, "<html>Not found</html>", .unavailable),
        (405, "", .invalidRequest),
        (415, "", .invalidRequest),
        (429, #"{"error":"rate_limited","retryAfter":40}"#, .rateLimited(retryAfter: 40)),
        (503, #"{"error":"unavailable"}"#, .unavailable)
    ])
    func refusals(status: Int, body: String, expected: AccountDeletionError) async {
        await #expect(throws: expected) {
            try await client(Transport(status: status, body: body)).deleteAccount(idToken: "id-1")
        }
        #expect(expected.nothingWasDeleted)
    }

    @Test("Replies after which some of the account may be gone", arguments: [
        (500, #"{"error":"incomplete"}"#, AccountDeletionError.incomplete),
        (500, "", .unconfirmed),
        (502, "", .unconfirmed),
        // The platform's own 503 and 504 can end a deletion that was running.
        (503, "<html>Service unavailable</html>", .unconfirmed),
        (504, "", .unconfirmed),
        (200, #"{"status":"working"}"#, .unconfirmed),
        (200, "not json", .unconfirmed),
        (302, "", .unconfirmed)
    ])
    func unfinished(status: Int, body: String, expected: AccountDeletionError) async {
        await #expect(throws: expected) {
            try await client(Transport(status: status, body: body)).deleteAccount(idToken: "id-1")
        }
        #expect(!expected.nothingWasDeleted)
    }

    @Test("No reply never counts as nothing deleted", arguments: [
        URLError.Code.notConnectedToInternet, .timedOut, .networkConnectionLost, .cancelled
    ])
    func noReply(code: URLError.Code) async {
        await #expect(throws: AccountDeletionError.unconfirmed) {
            try await client(Transport(failure: code)).deleteAccount(idToken: "id-1")
        }
    }

    @Test("Retry-After wins over the wait in the body")
    func retryAfterHeader() async {
        let transport = Transport(status: 429, body: #"{"error":"rate_limited","retryAfter":40}"#, headers: ["Retry-After": "90"])
        await #expect(throws: AccountDeletionError.rateLimited(retryAfter: 90)) {
            try await client(transport).deleteAccount(idToken: "id-1")
        }
    }

    @Test("Without an endpoint nothing is sent")
    func missingEndpoint() async {
        let transport = Transport(status: 200)
        await #expect(throws: AccountDeletionError.unavailable) {
            try await AccountDeletionClient(endpoint: { nil }, send: transport.send, appCheckToken: { nil })
                .deleteAccount(idToken: "id-1")
        }
        #expect(await transport.requests.isEmpty)
    }

    private func client(_ transport: Transport, appCheck: String? = nil) -> AccountDeletionClient {
        AccountDeletionClient(
            endpoint: { URL(string: "https://delete.example/deleteAccount") }, send: transport.send,
            appCheckToken: { appCheck }
        )
    }
}

private actor Transport {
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

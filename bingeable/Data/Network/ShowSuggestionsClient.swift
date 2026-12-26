import Foundation

/// Gets the shows TMDB suggests to someone who saved a show, from the `showDetail` function.
nonisolated protocol ShowSuggestionsServing: Sendable {
    /// The server's answer, unread. The show was saved by whoever `scopeID` is, so nothing leaves
    /// under someone else's sign-in, nor once `isCurrent` says no. That goes for a request that is
    /// sent again after a 401 too. Throws `CancellationError` then, and `CatalogShowDetailError`
    /// when there is no usable answer.
    func suggestions(
        for showID: Int, scopeID: String, if isCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async throws -> Data
}

nonisolated struct ShowSuggestionsClient: ShowSuggestionsServing {
    private struct Body: Encodable {
        let kind = "recommendations"
        let showID: Int
        let language = CatalogShowDetailClient.language
    }

    private let endpoint: URL?
    private let credentials: CatalogRequestCredentials
    private let send: CatalogFunctionEndpoint.SendRequest

    init(
        endpoint: URL? = CatalogFunctionEndpoint.configuredURL(function: CatalogShowDetailClient.functionName),
        credentials: CatalogRequestCredentials,
        send: @escaping CatalogFunctionEndpoint.SendRequest = CatalogFunctionEndpoint.send
    ) {
        self.endpoint = endpoint
        self.credentials = credentials
        self.send = send
    }

    func suggestions(
        for showID: Int, scopeID: String, if isCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async throws -> Data {
        guard let endpoint else { throw CatalogShowDetailError.notConfigured }
        let request = CatalogFunctionEndpoint.jsonRequest(to: endpoint, body: try JSONEncoder().encode(Body(showID: showID)))
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await CatalogFunctionEndpoint.sendAuthorized(request, credentials: credentials) { request in
                // Fetching the tokens can take a while, and someone else may be signed in by now.
                guard CatalogTokenOwner.isOwner(scopeID, of: request), await isCurrent() else { throw CancellationError() }
                return try await send(request)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw error.code == .notConnectedToInternet ? CatalogShowDetailError.offline : .network
        } catch {
            throw CatalogShowDetailError.network
        }
        guard let http = response as? HTTPURLResponse else { throw CatalogShowDetailError.invalidResponse }
        if let error = CatalogShowDetailError.forStatus(http.statusCode, retryAfter: http.value(forHTTPHeaderField: "Retry-After")) {
            throw error
        }
        return data
    }
}

/// Reads from an ID token whose it is. That is what the server goes by, while the app can hear a
/// moment later that someone signed in or out. The server checks the token, so this doesn't.
nonisolated enum CatalogTokenOwner {
    private struct Claims: Decodable {
        struct Firebase: Decodable {
            let provider: String?
            enum CodingKeys: String, CodingKey { case provider = "sign_in_provider" }
        }

        let sub: String
        let firebase: Firebase?
    }

    /// Whether `request` carries the sign-in of `scopeID`, which for a guest is an anonymous one. A
    /// request without a sign-in is nobody's, so anyone can send it. A token that can't be read isn't theirs.
    static func isOwner(_ scopeID: String, of request: URLRequest) -> Bool {
        isOwner(scopeID, of: request.value(forHTTPHeaderField: "Authorization"))
    }

    /// The same for an ID token on its own.
    static func isOwner(_ scopeID: String, of idToken: String?) -> Bool {
        guard let idToken else { return true }
        let parts = idToken.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return false }
        var payload = parts[1].replacing("-", with: "+").replacing("_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: String(payload)),
              let claims = try? JSONDecoder().decode(Claims.self, from: data) else { return false }
        let isAnonymous = claims.firebase?.provider == "anonymous"
        return scopeID == LibraryStore.guestScopeID ? isAnonymous : !isAnonymous && claims.sub == scopeID
    }
}

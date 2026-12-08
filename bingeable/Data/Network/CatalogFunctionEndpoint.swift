import Foundation
#if canImport(FirebaseCore)
import FirebaseCore
#endif

/// Shared plumbing for the app's catalog HTTPS functions (`searchCatalog`, `showDetail`):
/// the endpoint URL, a cookie-free, cache-free session that never follows redirects, and the
/// step that attaches caller tokens.
nonisolated enum CatalogFunctionEndpoint {
    typealias SendRequest = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    /// The function's URL in `us-central1`, or the local Functions emulator when a port is given.
    /// Returns nil for a missing or malformed project ID, or an out-of-range port.
    static func url(function: String, projectID: String?, emulatorPort: Int?) -> URL? {
        guard let projectID, !projectID.isEmpty, projectID.utf8.count <= 50,
              projectID.first != "-", projectID.last != "-",
              projectID.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
              !function.isEmpty,
              function.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) })
        else { return nil }

        var components = URLComponents()
        if let emulatorPort {
            guard (1...65_535).contains(emulatorPort) else { return nil }
            components.scheme = "http"
            components.host = "127.0.0.1"
            components.port = emulatorPort
            components.path = "/\(projectID)/us-central1/\(function)"
        } else {
            components.scheme = "https"
            components.host = "us-central1-\(projectID).cloudfunctions.net"
            components.path = "/\(function)"
        }
        return components.url
    }

    /// The endpoint for the configured Firebase project, honoring the Functions emulator flags.
    static func configuredURL(function: String) -> URL? {
#if canImport(FirebaseCore)
        let projectID = FirebaseApp.app()?.options.projectID
#else
        let projectID: String? = nil
#endif
        let port = AppConfiguration.functionsUseEmulator ? AppConfiguration.functionsEmulatorPort : nil
        return url(function: function, projectID: projectID, emulatorPort: port)
    }

    /// A JSON POST with no local caching.
    static func jsonRequest(to endpoint: URL, body: Data, timeout: TimeInterval = 20) -> URLRequest {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body
        return request
    }

    @Sendable static func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request, delegate: CatalogRedirectPolicy())
    }

    /// Attaches the caller's tokens just before `send`. On a 401 it retries at most once with
    /// force-refreshed tokens (one refresh shared by concurrent requests). It skips the retry
    /// when the refresh changes nothing or a refused retry is still cooling down, so a 401 in
    /// the returned response is final.
    ///
    /// Throws `URLError(.notConnectedToInternet)` when the tokens can't be fetched because the
    /// device is offline, `CancellationError`, or whatever `send` throws.
    static func sendAuthorized(
        _ request: URLRequest,
        credentials: CatalogRequestCredentials,
        send: (URLRequest) async throws -> (Data, URLResponse)
    ) async throws -> (Data, URLResponse) {
        let issued = try await credentials.current()
        try Task.checkCancellation()
        let first = try await send(issued.credentials.applied(to: request))
        guard (first.1 as? HTTPURLResponse)?.statusCode == 401 else { return first }

        guard let refreshed = try await credentials.refreshed(after: issued) else { return first }
        try Task.checkCancellation()
        let second = try await send(refreshed.applied(to: request))
        if (second.1 as? HTTPURLResponse)?.statusCode == 401 {
            await credentials.retryWasRejected()
        }
        return second
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()
}

/// Refuses every redirect, so a request never leaves the function's origin.
private nonisolated final class CatalogRedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

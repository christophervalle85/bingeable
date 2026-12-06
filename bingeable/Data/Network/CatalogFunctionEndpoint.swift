import Foundation
#if canImport(FirebaseCore)
import FirebaseCore
#endif

/// Shared plumbing for the app's catalog HTTPS functions (`searchCatalog`, `showDetail`):
/// the endpoint URL, and a cookie-free, cache-free session that never follows redirects.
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

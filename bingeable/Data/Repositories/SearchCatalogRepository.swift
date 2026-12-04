import Foundation
#if canImport(FirebaseCore)
import FirebaseCore
#endif

@MainActor
protocol SearchCatalogServing {
    func search(query: String) async throws -> [DiscoverCatalogCard]
}

enum SearchCatalogError: LocalizedError, Equatable {
    case notConfigured
    case invalidQuery
    case rateLimited
    case offline
    case unavailable
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            String(localized: "Search is unavailable in this build.")
        case .invalidQuery:
            String(localized: "Try a shorter show title.")
        case .rateLimited:
            String(localized: "Too many searches. Wait a moment, then try again.")
        case .offline:
            String(localized: "You’re offline. Connect to the internet and try again.")
        case .unavailable:
            String(localized: "Search is temporarily unavailable. Try again in a moment.")
        case .invalidResponse:
            String(localized: "Search returned an unreadable response. Try again.")
        }
    }
}

@MainActor
final class SearchCatalogRepository: SearchCatalogServing {
    private struct SearchBody: Encodable {
        let query: String
        let language = "en-US"
        let page = 1
    }

    typealias SendRequest = (URLRequest) async throws -> (Data, URLResponse)

    private let endpoint: URL?
    private let send: SendRequest

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    init(endpoint: URL?, send: @escaping SendRequest = SearchCatalogRepository.sendRequest) {
        self.endpoint = endpoint
        self.send = send
    }

    convenience init() {
#if canImport(FirebaseCore)
        let projectID = FirebaseApp.app()?.options.projectID
#else
        let projectID: String? = nil
#endif
        let port = AppConfiguration.functionsUseEmulator ? AppConfiguration.functionsEmulatorPort : nil
        self.init(endpoint: Self.endpoint(projectID: projectID, emulatorPort: port))
    }

    static func endpoint(projectID: String?, emulatorPort: Int?) -> URL? {
        guard let projectID, !projectID.isEmpty, projectID.utf8.count <= 50,
              projectID.first != "-", projectID.last != "-",
              projectID.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 })
        else { return nil }

        var components = URLComponents()
        if let emulatorPort {
            guard (1...65_535).contains(emulatorPort) else { return nil }
            components.scheme = "http"
            components.host = "127.0.0.1"
            components.port = emulatorPort
            components.path = "/\(projectID)/us-central1/searchCatalog"
        } else {
            components.scheme = "https"
            components.host = "us-central1-\(projectID).cloudfunctions.net"
            components.path = "/searchCatalog"
        }
        return components.url
    }

    func search(query: String) async throws -> [DiscoverCatalogCard] {
        guard let endpoint else { throw SearchCatalogError.notConfigured }

        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(SearchBody(query: query))

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await send(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            if error.code == .notConnectedToInternet { throw SearchCatalogError.offline }
            throw SearchCatalogError.unavailable
        } catch {
            throw SearchCatalogError.unavailable
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw SearchCatalogError.invalidResponse }

        switch http.statusCode {
        case 200:
            guard let page = try? DiscoverCatalogPage.decode(data), page.cards.count <= 20 else {
                throw SearchCatalogError.invalidResponse
            }
            return page.cards
        case 400, 413:
            throw SearchCatalogError.invalidQuery
        case 429:
            throw SearchCatalogError.rateLimited
        default:
            throw SearchCatalogError.unavailable
        }
    }

    private static func sendRequest(_ request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request, delegate: SearchRedirectPolicy())
    }
}

private final class SearchRedirectPolicy: NSObject, URLSessionTaskDelegate {
    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

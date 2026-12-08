import Foundation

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
    private let credentials: CatalogRequestCredentials
    private let send: SendRequest

    init(
        endpoint: URL?,
        credentials: CatalogRequestCredentials = CatalogRequestCredentials(),
        send: @escaping SendRequest = CatalogFunctionEndpoint.send
    ) {
        self.endpoint = endpoint
        self.credentials = credentials
        self.send = send
    }

    convenience init(credentials: CatalogRequestCredentials) {
        self.init(endpoint: CatalogFunctionEndpoint.configuredURL(function: "searchCatalog"), credentials: credentials)
    }

    static func endpoint(projectID: String?, emulatorPort: Int?) -> URL? {
        CatalogFunctionEndpoint.url(function: "searchCatalog", projectID: projectID, emulatorPort: emulatorPort)
    }

    func search(query: String) async throws -> [DiscoverCatalogCard] {
        guard let endpoint else { throw SearchCatalogError.notConfigured }

        let request = CatalogFunctionEndpoint.jsonRequest(
            to: endpoint, body: try JSONEncoder().encode(SearchBody(query: query))
        )

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await CatalogFunctionEndpoint.sendAuthorized(request, credentials: credentials, send: send)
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
        case 401:
            // sendAuthorized already retried once with refreshed tokens.
            throw SearchCatalogError.unavailable
        case 429:
            throw SearchCatalogError.rateLimited
        default:
            throw SearchCatalogError.unavailable
        }
    }
}

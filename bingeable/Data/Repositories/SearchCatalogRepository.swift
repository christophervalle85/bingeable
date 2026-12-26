import Foundation

@MainActor
protocol SearchCatalogServing {
    /// Whose searches these are, if they are one person's. Declare it as `String?`: a plain `String`
    /// compiles too, but then the nil below is used instead.
    var scopeID: String? { get }
    func search(query: String) async throws -> [DiscoverCatalogCard]
}

extension SearchCatalogServing {
    var scopeID: String? { nil }
}

enum SearchCatalogError: LocalizedError, Equatable {
    case notConfigured
    case invalidQuery
    /// 429. `retryAfterSeconds` is the `Retry-After` delta-seconds (0–86,400), or nil when
    /// the header is missing (Cloud Run sends its own 429 without one) or unreadable.
    case rateLimited(retryAfterSeconds: Int?)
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
            String(localized: "Too many searches right now.")
        case .offline:
            String(localized: "You’re offline. Connect to the internet and try again.")
        case .unavailable:
            String(localized: "Search is temporarily unavailable.")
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
            (data, response) = try await CatalogFunctionEndpoint.sendAuthorized(request, credentials: credentials) { request in
                // Fetching the tokens can take a while, and someone else may be signed in by now.
                if let owner = CatalogRequestOwner.scopeID, !CatalogTokenOwner.isOwner(owner, of: request) {
                    throw CancellationError()
                }
                return try await send(request)
            }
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
            throw SearchCatalogError.rateLimited(
                retryAfterSeconds: Self.retryAfterSeconds(http.value(forHTTPHeaderField: "Retry-After"))
            )
        default:
            throw SearchCatalogError.unavailable
        }
    }

    /// `Retry-After` as whole delta-seconds from 0 to 86,400. HTTP dates, signs, fractions
    /// and larger values give nil, and the caller falls back to its default cooldown.
    nonisolated static func retryAfterSeconds(_ value: String?) -> Int? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespaces),
              !trimmed.isEmpty, trimmed.utf8.count <= 6,
              trimmed.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }),
              let seconds = Int(trimmed), seconds <= 86_400
        else { return nil }
        return seconds
    }
}

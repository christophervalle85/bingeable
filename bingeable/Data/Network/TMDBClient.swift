import Foundation

enum TMDBError: LocalizedError {
    case missingAPIKey
    case invalidResponse
    case requestFailed(Int)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            #if DEBUG
            return "TMDB API key is missing. Set TMDB_API_KEY in your scheme environment or TMDBApiKey in Info.plist."
            #else
            return "TMDB isn't available."
            #endif
        case .invalidResponse:
            return "Invalid response from TMDB."
        case let .requestFailed(statusCode):
            return "TMDB request failed with status code \(statusCode)."
        }
    }
}

actor TMDBClient: ShowDetailSource {
    private let apiKey: String?
    private let baseURL: URL
    private let decoder: JSONDecoder
    private let session: URLSession

    init(apiKey: String?, baseURL: URL = AppConfiguration.tmdbBaseURL, session: URLSession? = nil) {
        self.apiKey = apiKey
        self.baseURL = baseURL

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        self.decoder = decoder

        let configuration = URLSessionConfiguration.default
        configuration.requestCachePolicy = .useProtocolCachePolicy
        configuration.urlCache = AppConfiguration.makeURLCache()
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        self.session = session ?? URLSession(configuration: configuration)
    }

    func trendingTV() async throws -> [TMDBShowSummaryDTO] {
        let response: TMDBListResponse = try await request(path: "/trending/tv/week")
        return response.results
    }

    func popularTV() async throws -> [TMDBShowSummaryDTO] {
        let response: TMDBListResponse = try await request(path: "/tv/popular")
        return response.results
    }

    func searchTV(query: String) async throws -> [TMDBShowSummaryDTO] {
        let response: TMDBListResponse = try await request(path: "/search/tv", queryItems: [
            URLQueryItem(name: "query", value: query)
        ])
        return response.results
    }

    func tvGenres() async throws -> [TMDBGenreDTO] {
        let response: TMDBGenreListResponse = try await request(path: "/genre/tv/list")
        return response.genres
    }

    /// The detail and the device's own fetch time.
    func showDetail(id: Int) async throws -> (TMDBShowDetailDTO, Date) {
        let dto: TMDBShowDetailDTO = try await request(path: "/tv/\(id)")
        return (dto, .now)
    }

    /// TMDB returns every region; the repository picks `region` from the results.
    func watchProviders(id: Int, region _: String) async throws -> TMDBWatchProviderResponse {
        try await request(path: "/tv/\(id)/watch/providers")
    }

    func seasonDetail(showID: Int, seasonNumber: Int) async throws -> TMDBSeasonDetailDTO {
        try await request(path: "/tv/\(showID)/season/\(seasonNumber)")
    }

    func seasonDetails(showID: Int, seasonNumbers: [Int]) async throws -> TMDBSeasonBatchDTO {
        let resources = seasonNumbers.map { "season/\($0)" }.joined(separator: ",")
        return try await request(path: "/tv/\(showID)", queryItems: [URLQueryItem(name: "append_to_response", value: resources)])
    }

    func clearURLCache() {
        session.configuration.urlCache?.removeAllCachedResponses()
    }

    private func request<T: Decodable>(path: String, queryItems: [URLQueryItem] = []) async throws -> T {
        guard let apiKey, !apiKey.isEmpty else {
            throw TMDBError.missingAPIKey
        }

        let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let endpointURL = baseURL.appendingPathComponent(normalizedPath)

        var components = URLComponents(url: endpointURL, resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "api_key", value: apiKey)] + queryItems

        guard let url = components?.url else {
            throw TMDBError.invalidResponse
        }

        let (data, response) = try await session.data(from: url)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw TMDBError.invalidResponse
        }

        guard 200..<300 ~= httpResponse.statusCode else {
            throw TMDBError.requestFailed(httpResponse.statusCode)
        }

        return try decoder.decode(T.self, from: data)
    }
}

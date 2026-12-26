import Foundation

/// Failures from the `showDetail` function. 429 and 503 stop season loops
/// (see `ShowDetailRefusal`); a 401 is retried once with refreshed tokens; the others are
/// not retried automatically.
nonisolated enum CatalogShowDetailError: LocalizedError, Equatable {
    /// No Firebase project, so no endpoint.
    case notConfigured
    /// 400: the function rejected the request body.
    case badRequest
    /// 401: the App Check or ID token was missing or rejected (enforce mode), also after one
    /// retry with refreshed tokens. For show details the client reports that as `unavailable`.
    case unauthorized
    /// 404: TMDB has no such show, or the detail doesn't list the season.
    case notFound
    /// 413: the request body was too large.
    case requestTooLarge
    /// 415: the request wasn't JSON.
    case unsupportedMediaType
    /// 429: a limit, the circuit breaker or the worker window refused a miss.
    case rateLimited(retryAfter: TimeInterval?)
    /// 503 (or another 5xx): TMDB failed with nothing cached, or the function failed closed.
    case unavailable
    case offline
    /// The request never got an HTTP response (timeout, connection loss, refused redirect).
    case network
    /// An unexpected status, or a body that didn't decode into the expected shape.
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            String(localized: "Show details are unavailable in this build.")
        case .badRequest, .requestTooLarge, .unsupportedMediaType, .invalidResponse:
            String(localized: "Show details returned an unreadable response.")
        case .notFound:
            String(localized: "This show couldn’t be found.")
        case .rateLimited:
            String(localized: "Too many requests. Wait a moment, then try again.")
        case .unauthorized, .unavailable, .network:
            String(localized: "Show details are temporarily unavailable. Try again in a moment.")
        case .offline:
            String(localized: "You’re offline. Connect to the internet and try again.")
        }
    }

    /// Maps a `showDetail` HTTP status. `nil` for 200.
    static func forStatus(_ status: Int, retryAfter: String?) -> CatalogShowDetailError? {
        switch status {
        case 200: nil
        case 400: .badRequest
        case 401: .unauthorized
        case 404: .notFound
        case 413: .requestTooLarge
        case 415: .unsupportedMediaType
        case 429: .rateLimited(retryAfter: retryAfterSeconds(retryAfter))
        case 500...599: .unavailable
        default: .invalidResponse
        }
    }

    /// `Retry-After` as delta-seconds. The function sends whole seconds; HTTP dates are ignored.
    /// At most a day: waits are counted in nanoseconds, which a huge value would overflow.
    static func retryAfterSeconds(_ value: String?) -> TimeInterval? {
        guard let value, let seconds = Int(value.trimmingCharacters(in: .whitespaces)), seconds >= 0 else { return nil }
        return TimeInterval(min(seconds, 86_400))
    }
}

/// Fetches show detail, providers and seasons through the `showDetail` HTTPS function,
/// so the app holds no TMDB credential. Payloads are TMDB-shaped and decode into the
/// existing DTOs.
nonisolated struct CatalogShowDetailClient: ShowDetailSource {
    static let functionName = "showDetail"
    static let language = "en-US"
    static let schemaVersion = 1

    struct DetailRequest: Encodable, Equatable {
        let kind = "detail"
        let showID: Int
        let region: String
        let language = CatalogShowDetailClient.language
    }

    struct SeasonsRequest: Encodable, Equatable {
        let kind = "seasons"
        let showID: Int
        let seasonNumbers: [Int]
        let language = CatalogShowDetailClient.language
    }

    /// `{schemaVersion, fetchedAt, checkedAt, providersFetchedAt?, stale, payload}`.
    struct Envelope<Payload: Decodable>: Decodable {
        let schemaVersion: Int
        let fetchedAt: String
        let checkedAt: String
        let providersFetchedAt: String?
        let stale: Bool?
        let payload: Payload
    }

    /// A detail payload: TMDB's detail fields plus `"watch/providers"` for the requested region.
    struct DetailPayload: Decodable {
        let detail: TMDBShowDetailDTO
        let providers: TMDBWatchProviderResponse

        private struct Key: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue _: Int) { nil }
        }

        init(from decoder: Decoder) throws {
            detail = try TMDBShowDetailDTO(from: decoder)
            let values = try decoder.container(keyedBy: Key.self)
            providers = try values.decodeIfPresent(TMDBWatchProviderResponse.self, forKey: Key(stringValue: "watch/providers"))
                ?? TMDBWatchProviderResponse(results: [:])
        }
    }

    /// A decoded detail response.
    struct DetailResponse: Sendable {
        let detail: TMDBShowDetailDTO
        let providers: TMDBWatchProviderResponse
        /// The server's `checkedAt`, clamped to the device's time when it was received.
        let checkedAt: Date
    }

    let endpoint: URL?
    /// Where the region sent with detail requests comes from. Read at request time, so a region
    /// change applies to the next request without a relaunch.
    private let regionProvider: any RegionProviding
    private let send: CatalogFunctionEndpoint.SendRequest
    private let credentials: CatalogRequestCredentials
    private let now: @Sendable () -> Date
    private let exchange: DetailExchange

    init(
        endpoint: URL?,
        regionProvider: any RegionProviding,
        send: @escaping CatalogFunctionEndpoint.SendRequest = CatalogFunctionEndpoint.send,
        credentials: CatalogRequestCredentials = CatalogRequestCredentials(),
        now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.endpoint = endpoint
        self.regionProvider = regionProvider
        self.send = send
        self.credentials = credentials
        self.now = now
        exchange = DetailExchange()
    }

    /// A client for one region that never changes.
    init(
        endpoint: URL?,
        region: String,
        send: @escaping CatalogFunctionEndpoint.SendRequest = CatalogFunctionEndpoint.send,
        credentials: CatalogRequestCredentials = CatalogRequestCredentials(),
        now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.init(endpoint: endpoint, regionProvider: FixedRegionProvider(regionCode: region),
                  send: send, credentials: credentials, now: now)
    }

    init(regionProvider: any RegionProviding, credentials: CatalogRequestCredentials) {
        self.init(
            endpoint: CatalogFunctionEndpoint.configuredURL(function: Self.functionName),
            regionProvider: regionProvider,
            credentials: credentials
        )
    }

    /// The region a detail request would send now. The function requires a valid alpha-2 code
    /// even when the caller only wants detail, so an invalid region sends `US`; the repository
    /// never asks for providers in that case.
    var detailRegion: String {
        ShowDetailRefusal.validRegion(regionProvider.regionCode) ?? "US"
    }

    var prefersSeasonBatches: Bool { true }
    var singleSeasonReadIsBatch: Bool { true }

    func showDetail(id: Int) async throws -> (TMDBShowDetailDTO, Date) {
        // Read once, so the exchange key and the request body always name the same region.
        let region = detailRegion
        let response = try await exchange.detail(id: id, region: region, retainForProviders: true) {
            try await fetchDetail(id: id, region: region)
        }
        return (response.detail, response.checkedAt)
    }

    /// Reuses a detail request that is in flight or just finished for the same show and region,
    /// so opening Show Detail costs one request for both detail and providers.
    func watchProviders(id: Int, region: String) async throws -> TMDBWatchProviderResponse {
        guard let region = ShowDetailRefusal.validRegion(region) else { return TMDBWatchProviderResponse(results: [:]) }
        let response = try await exchange.providers(id: id, region: region) {
            try await fetchDetail(id: id, region: region)
        }
        return response.providers
    }

    func seasonDetail(showID: Int, seasonNumber: Int) async throws -> TMDBSeasonDetailDTO {
        let batch = try await seasonDetails(showID: showID, seasonNumbers: [seasonNumber])
        guard let season = batch.seasons[seasonNumber] else { throw CatalogShowDetailError.invalidResponse }
        return season
    }

    func seasonDetails(showID: Int, seasonNumbers: [Int]) async throws -> TMDBSeasonBatchDTO {
        guard !seasonNumbers.isEmpty, seasonNumbers.count <= maxSeasonsPerBatch,
              Set(seasonNumbers).count == seasonNumbers.count else { throw CatalogShowDetailError.badRequest }
        let body = try JSONEncoder().encode(SeasonsRequest(showID: showID, seasonNumbers: seasonNumbers))
        let envelope: Envelope<TMDBSeasonBatchDTO> = try await post(body)
        return envelope.payload
    }

    // MARK: - Transport

    private func fetchDetail(id: Int, region: String) async throws -> DetailResponse {
        let body = try JSONEncoder().encode(DetailRequest(showID: id, region: region))
        let envelope: Envelope<DetailPayload> = try await post(body)
        // Only the requested region may come back.
        guard envelope.payload.providers.results.keys.allSatisfy({ $0 == region }) else {
            throw CatalogShowDetailError.invalidResponse
        }
        let checkedAt = try Self.parseTimestamp(envelope.checkedAt)
        return DetailResponse(
            detail: envelope.payload.detail,
            providers: envelope.payload.providers,
            checkedAt: min(checkedAt, now())
        )
    }

    private func post<Payload: Decodable>(_ body: Data) async throws -> Envelope<Payload> {
        guard let endpoint else { throw CatalogShowDetailError.notConfigured }
        let request = CatalogFunctionEndpoint.jsonRequest(to: endpoint, body: body)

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
            if error.code == .notConnectedToInternet { throw CatalogShowDetailError.offline }
            throw CatalogShowDetailError.network
        } catch {
            throw CatalogShowDetailError.network
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw CatalogShowDetailError.invalidResponse }
        if let error = CatalogShowDetailError.forStatus(http.statusCode, retryAfter: http.value(forHTTPHeaderField: "Retry-After")) {
            // sendAuthorized already retried once with refreshed tokens. Reporting the second
            // 401 as unavailable also stops season loops (ShowDetailRefusal).
            throw error == .unauthorized ? CatalogShowDetailError.unavailable : error
        }
        let envelope: Envelope<Payload>
        do {
            envelope = try Self.decoder.decode(Envelope<Payload>.self, from: data)
        } catch {
            throw CatalogShowDetailError.invalidResponse
        }
        guard envelope.schemaVersion == Self.schemaVersion else { throw CatalogShowDetailError.invalidResponse }
        return envelope
    }

    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }

    /// The function sends `Date.toISOString()` values, which carry milliseconds.
    static func parseTimestamp(_ value: String) throws -> Date {
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value) { return date }
        if let date = try? Date.ISO8601FormatStyle().parse(value) { return date }
        throw CatalogShowDetailError.invalidResponse
    }
}

/// Coalesces one person's detail requests per show and region, and keeps each finished response briefly
/// so the providers lookup that follows a detail load doesn't make a second request.
private actor DetailExchange {
    private struct Key: Hashable {
        let id: Int
        let region: String
        /// Someone else's request can end without being sent.
        let owner = CatalogRequestOwner.scopeID
    }

    private struct Retained {
        let response: CatalogShowDetailClient.DetailResponse
        let receivedAt: Date
    }

    private static let retention: TimeInterval = 30
    private static let maxRetained = 16

    private var inFlight: [Key: Task<CatalogShowDetailClient.DetailResponse, Error>] = [:]
    private var retained: [Key: Retained] = [:]

    /// Always reaches the function (or joins a request in flight), so a detail refresh is never
    /// served from the short-lived providers copy.
    func detail(
        id: Int,
        region: String,
        retainForProviders: Bool,
        fetch: @escaping @Sendable () async throws -> CatalogShowDetailClient.DetailResponse
    ) async throws -> CatalogShowDetailClient.DetailResponse {
        let key = Key(id: id, region: region)
        if let task = inFlight[key] { return try await task.value }
        let task = Task { try await fetch() }
        inFlight[key] = task
        defer { inFlight[key] = nil }
        let response = try await task.value
        if retainForProviders { retain(response, for: key) }
        return response
    }

    /// Joins a request in flight, or takes the copy a detail load just retained (once), or fetches.
    func providers(
        id: Int,
        region: String,
        fetch: @escaping @Sendable () async throws -> CatalogShowDetailClient.DetailResponse
    ) async throws -> CatalogShowDetailClient.DetailResponse {
        let key = Key(id: id, region: region)
        if let task = inFlight[key] { return try await task.value }
        if let copy = retained.removeValue(forKey: key), Date.now.timeIntervalSince(copy.receivedAt) < Self.retention {
            return copy.response
        }
        return try await detail(id: id, region: region, retainForProviders: false, fetch: fetch)
    }

    private func retain(_ response: CatalogShowDetailClient.DetailResponse, for key: Key) {
        let now = Date.now
        retained = retained.filter { now.timeIntervalSince($0.value.receivedAt) < Self.retention }
        if retained.count >= Self.maxRetained, retained[key] == nil,
           let oldest = retained.min(by: { $0.value.receivedAt < $1.value.receivedAt })?.key {
            retained.removeValue(forKey: oldest)
        }
        retained[key] = Retained(response: response, receivedAt: now)
    }
}

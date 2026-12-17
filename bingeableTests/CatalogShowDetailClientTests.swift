import Foundation
import Testing
@testable import bingeable

// Phase 3 of docs/specs/show-detail-backend.md: the app's `showDetail` transport, its wiring into
// TMDBShowRepository, and the callers that must stop on 429/503. All HTTP goes through the
// `send` seam; nothing here touches the network or the shared on-disk detail cache.

// MARK: - Fixtures

private let functionEndpoint = URL(string: "http://127.0.0.1:5001/demo-bingeable/us-central1/showDetail")!

private func timestamp(_ date: Date) -> String {
    date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
}

/// A whole-second date, so it survives the millisecond ISO round trip exactly.
private func wholeSecond(_ date: Date) -> Date {
    Date(timeIntervalSince1970: floor(date.timeIntervalSince1970))
}

private struct FixtureSeason: Sendable {
    var number: Int
    var episodeCount: Int
    var airDate: String? = "2015-01-01"
    var id: Int?
    /// 1 for per-season numbering; a later value for absolute numbering.
    var firstEpisodeNumber = 1
    /// Whether the seasons payload carries the season-level `id`.
    var sendsSeasonID = true
}

private struct FixtureProvider: Sendable {
    var id: Int
    var name: String
}

private struct FixtureRegion: Sendable {
    /// nil omits `flatrate`.
    var flatrate: [FixtureProvider]?
    var link: String? = "https://www.themoviedb.org/tv/1/watch?locale=US"
}

enum CatalogNextEpisodeField: Sendable {
    case absent
    case null
    case scheduled(season: Int, episode: Int, airDate: String)
}

private struct FixtureShow: Sendable {
    var id: Int
    var name = "Fixture Show"
    var status = "Ended"
    var next: CatalogNextEpisodeField = .null
    var seasons: [FixtureSeason]
    /// Region code to provider entry. Only the requested region is returned, as the function does.
    var providers: [String: FixtureRegion] = ["US": FixtureRegion(flatrate: [FixtureProvider(id: 8, name: "Netflix")])]

    static func regular(id: Int, seasons count: Int, episodes: Int = 3, status: String = "Ended") -> FixtureShow {
        FixtureShow(id: id, status: status, seasons: (1...count).map {
            FixtureSeason(number: $0, episodeCount: episodes, id: id * 100 + $0)
        })
    }

    func detailPayload(region: String) -> [String: Any] {
        var payload: [String: Any] = [
            "id": id,
            "name": name,
            "overview": "An overview.",
            "poster_path": "/poster.jpg",
            "backdrop_path": "/backdrop.jpg",
            "genres": [["id": 18, "name": "Drama"]],
            "status": status,
            "last_air_date": "2020-05-01",
            "number_of_seasons": seasons.filter { $0.number > 0 }.count,
            "number_of_episodes": seasons.filter { $0.number > 0 }.reduce(0) { $0 + $1.episodeCount },
            "vote_average": 8.4,
            "vote_count": 1200,
            "seasons": seasons.map { season -> [String: Any] in
                var row: [String: Any] = [
                    "season_number": season.number, "name": "Season \(season.number)",
                    "episode_count": season.episodeCount
                ]
                if let id = season.id { row["id"] = id }
                row["air_date"] = season.airDate ?? NSNull()
                return row
            }
        ]
        switch next {
        case .absent: break
        case .null: payload["next_episode_to_air"] = NSNull()
        case let .scheduled(season, episode, airDate):
            payload["next_episode_to_air"] = ["season_number": season, "episode_number": episode, "air_date": airDate]
        }
        var results: [String: Any] = [:]
        if let entry = providers[region] {
            var row: [String: Any] = [:]
            if let flatrate = entry.flatrate {
                row["flatrate"] = flatrate.map { ["provider_id": $0.id, "provider_name": $0.name, "logo_path": "/logo\($0.id).png"] }
            }
            if let link = entry.link { row["link"] = link }
            results[region] = row
        }
        payload["watch/providers"] = ["results": results]
        return payload
    }

    func seasonsPayload(_ numbers: [Int]) -> [String: Any] {
        var payload: [String: Any] = [:]
        for number in numbers {
            guard let season = seasons.first(where: { $0.number == number }) else { continue }
            let episodes = (0..<season.episodeCount).map { offset -> [String: Any] in
                let episode = season.firstEpisodeNumber + offset
                return [
                    "id": id * 10_000 + number * 100 + offset + 1,
                    "show_id": id,
                    "season_number": number,
                    "episode_number": episode,
                    "episode_type": offset == season.episodeCount - 1 ? "finale" : "standard",
                    "name": "Episode \(episode)",
                    "overview": "",
                    "air_date": "2015-02-0\(min(offset, 8) + 1)",
                    "runtime": 42,
                    "still_path": "/still\(episode).jpg"
                ]
            }
            var row: [String: Any] = ["season_number": number, "episodes": episodes]
            if season.sendsSeasonID, let seasonID = season.id { row["id"] = seasonID }
            payload["season/\(number)"] = row
        }
        return payload
    }
}

private func envelope(
    _ payload: Any, fetchedAt: Date, checkedAt: Date, schemaVersion: Int? = 1, detail: Bool
) throws -> Data {
    var body: [String: Any] = [
        "fetchedAt": timestamp(fetchedAt), "checkedAt": timestamp(checkedAt), "stale": false, "payload": payload
    ]
    if let schemaVersion { body["schemaVersion"] = schemaVersion }
    if detail { body["providersFetchedAt"] = timestamp(fetchedAt) }
    return try JSONSerialization.data(withJSONObject: body)
}

private func httpResponse(_ status: Int, headers: [String: String]? = nil) -> HTTPURLResponse {
    HTTPURLResponse(url: functionEndpoint, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
}

/// A stand-in for the `showDetail` function, injected through `CatalogShowDetailClient`'s `send` seam.
private final class FakeShowDetailFunction: @unchecked Sendable {
    struct Call: Equatable, Sendable {
        let kind: String
        let showID: Int
        let region: String?
        let seasonNumbers: [Int]?
        let language: String?
        let keys: Set<String>
    }

    struct Reply: Sendable {
        var status: Int
        var headers: [String: String]? = nil
        var body = Data()
    }

    private let lock = NSLock()
    private var shows: [Int: FixtureShow]
    private var recorded: [Call] = []
    private var recordedRequests: [URLRequest] = []
    private var detailOverride: Reply?
    private var seasonsOverride: Reply?
    private var fetchedAt: Date
    private var checkedAt: Date
    private var schemaVersion: Int? = 1
    private var regionOverride: String?
    private var acceptedAuthorization: String??

    init(_ shows: [FixtureShow], fetchedAt: Date = wholeSecond(.now), checkedAt: Date? = nil) {
        self.shows = Dictionary(uniqueKeysWithValues: shows.map { ($0.id, $0) })
        self.fetchedAt = fetchedAt
        self.checkedAt = checkedAt ?? fetchedAt
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    var calls: [Call] { locked { recorded } }
    var requests: [URLRequest] { locked { recordedRequests } }
    var detailCalls: [Call] { calls.filter { $0.kind == "detail" } }
    var seasonCalls: [Call] { calls.filter { $0.kind == "seasons" } }

    func failDetail(_ reply: Reply?) { locked { detailOverride = reply } }
    func failSeasons(_ reply: Reply?) { locked { seasonsOverride = reply } }
    func setTimes(fetchedAt: Date, checkedAt: Date) { locked { self.fetchedAt = fetchedAt; self.checkedAt = checkedAt } }
    func setSchemaVersion(_ value: Int?) { locked { schemaVersion = value } }
    /// Answers detail requests with providers keyed under this region instead of the requested one.
    func answerProviders(as region: String) { locked { regionOverride = region } }
    /// Answers 401 to every request whose `Authorization` header isn't `value`.
    func requireAuthorization(_ value: String?) { locked { acceptedAuthorization = .some(value) } }

    var send: CatalogFunctionEndpoint.SendRequest {
        { [self] request in try self.handle(request) }
    }

    private func handle(_ request: URLRequest) throws -> (Data, URLResponse) {
        let json = try #require(request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        let call = Call(
            kind: json["kind"] as? String ?? "?",
            showID: json["showID"] as? Int ?? -1,
            region: json["region"] as? String,
            seasonNumbers: json["seasonNumbers"] as? [Int],
            language: json["language"] as? String,
            keys: Set(json.keys)
        )
        return try locked {
            recorded.append(call)
            recordedRequests.append(request)
            if let acceptedAuthorization, request.value(forHTTPHeaderField: "Authorization") != acceptedAuthorization {
                return (Data(#"{"error":"Unauthorized"}"#.utf8), httpResponse(401))
            }
            if call.kind == "detail", let detailOverride {
                return (detailOverride.body, httpResponse(detailOverride.status, headers: detailOverride.headers))
            }
            if call.kind == "seasons", let seasonsOverride {
                return (seasonsOverride.body, httpResponse(seasonsOverride.status, headers: seasonsOverride.headers))
            }
            guard let show = shows[call.showID] else { return (Data(#"{"error":"not found"}"#.utf8), httpResponse(404)) }
            let payload: [String: Any]
            if call.kind == "detail" {
                let region = call.region ?? "US"
                var detail = show.detailPayload(region: region)
                if let regionOverride, let entry = (detail["watch/providers"] as? [String: Any])?["results"] as? [String: Any],
                   let row = entry[region] {
                    detail["watch/providers"] = ["results": [regionOverride: row]]
                }
                payload = detail
            } else {
                payload = show.seasonsPayload(call.seasonNumbers ?? [])
            }
            let body = try envelope(payload, fetchedAt: fetchedAt, checkedAt: checkedAt,
                                    schemaVersion: schemaVersion, detail: call.kind == "detail")
            return (body, httpResponse(200))
        }
    }
}

/// Points ShowDetailCache at a fresh temporary directory, so tests never read or write the
/// app's real `show_detail_cache.json`.
private final class TemporaryCaches: FileManager, @unchecked Sendable {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CatalogShowDetail-\(UUID().uuidString)")
    override func urls(for directory: FileManager.SearchPathDirectory, in domainMask: FileManager.SearchPathDomainMask) -> [URL] {
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        return [self.directory]
    }
}

private struct FixedRegion: RegionProviding {
    let regionCode: String
}

@MainActor
private func catalogRepository(
    _ function: FakeShowDetailFunction,
    region: String = "US",
    now: @escaping @Sendable () -> Date = { .now },
    cache: ShowDetailCache = ShowDetailCache(fileManager: TemporaryCaches())
) -> TMDBShowRepository {
    let source = CatalogShowDetailClient(endpoint: functionEndpoint, region: region, send: function.send, now: now)
    return TMDBShowRepository(
        client: TMDBClient(apiKey: nil), detailSource: source, detailCache: cache, regionProvider: FixedRegion(regionCode: region)
    )
}

// MARK: - Transport: request encoding and envelope decoding

@MainActor
struct CatalogShowDetailTransportTests {
    @Test("Detail requests are a JSON POST of exactly kind, showID, region and language")
    func detailRequestEncoding() async throws {
        let function = FakeShowDetailFunction([.regular(id: 1399, seasons: 2)])
        let client = CatalogShowDetailClient(endpoint: functionEndpoint, region: " gb ", send: function.send)
        _ = try await client.showDetail(id: 1399)

        let request = try #require(function.requests.first)
        #expect(request.url == functionEndpoint)
        #expect(request.url?.query == nil)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(request.timeoutInterval == 20)
        let call = try #require(function.calls.first)
        #expect(call.keys == ["kind", "showID", "region", "language"])
        #expect(call == .init(kind: "detail", showID: 1399, region: "GB", seasonNumbers: nil, language: "en-US", keys: call.keys))
    }

    @Test("Seasons requests carry exactly kind, showID, seasonNumbers and language, in the order given")
    func seasonsRequestEncoding() async throws {
        let function = FakeShowDetailFunction([.regular(id: 7, seasons: 4)])
        let client = CatalogShowDetailClient(endpoint: functionEndpoint, region: "US", send: function.send)
        let batch = try await client.seasonDetails(showID: 7, seasonNumbers: [3, 1, 4])

        let call = try #require(function.calls.first)
        #expect(call.keys == ["kind", "showID", "seasonNumbers", "language"])
        #expect(call.kind == "seasons")
        #expect(call.seasonNumbers == [3, 1, 4])
        #expect(call.language == "en-US")
        #expect(call.region == nil)
        #expect(Set(batch.seasons.keys) == [1, 3, 4])
    }

    @Test("Season batches outside 1...8 unique numbers are refused locally with no call",
          arguments: [[Int](), Array(1...9), [2, 2]])
    func seasonBatchBounds(_ numbers: [Int]) async throws {
        let function = FakeShowDetailFunction([.regular(id: 7, seasons: 9)])
        let client = CatalogShowDetailClient(endpoint: functionEndpoint, region: "US", send: function.send)
        await #expect(throws: CatalogShowDetailError.badRequest) {
            _ = try await client.seasonDetails(showID: 7, seasonNumbers: numbers)
        }
        #expect(function.calls.isEmpty)
    }

    @Test("A single-season read through the client asks for that season alone")
    func singleSeasonRead() async throws {
        let function = FakeShowDetailFunction([.regular(id: 7, seasons: 3)])
        let client = CatalogShowDetailClient(endpoint: functionEndpoint, region: "US", send: function.send)
        let season = try await client.seasonDetail(showID: 7, seasonNumber: 2)
        #expect(season.seasonNumber == 2)
        #expect(function.calls.map(\.seasonNumbers) == [[2]])
        // A season the payload doesn't carry is an invalid response, not an empty season.
        await #expect(throws: CatalogShowDetailError.invalidResponse) {
            _ = try await client.seasonDetail(showID: 7, seasonNumber: 5)
        }
    }

    @Test("No endpoint means notConfigured and no call")
    func notConfigured() async throws {
        let function = FakeShowDetailFunction([.regular(id: 1, seasons: 1)])
        let client = CatalogShowDetailClient(endpoint: nil, region: "US", send: function.send)
        await #expect(throws: CatalogShowDetailError.notConfigured) { _ = try await client.showDetail(id: 1) }
        await #expect(throws: CatalogShowDetailError.notConfigured) { _ = try await client.seasonDetails(showID: 1, seasonNumbers: [1]) }
        #expect(function.calls.isEmpty)
    }

    @Test("Detail, providers and seasons payloads decode into the existing DTOs")
    func payloadsDecodeIntoDTOs() async throws {
        var show = FixtureShow.regular(id: 66732, seasons: 2, episodes: 2, status: "Returning Series")
        show.next = .scheduled(season: 3, episode: 1, airDate: "2030-07-01")
        let function = FakeShowDetailFunction([show])
        let client = CatalogShowDetailClient(endpoint: functionEndpoint, region: "US", send: function.send)

        let (dto, _) = try await client.showDetail(id: 66732)
        #expect(dto.id == 66732)
        #expect(dto.name == "Fixture Show")
        #expect(dto.posterPath == "/poster.jpg")
        #expect(dto.backdropPath == "/backdrop.jpg")
        #expect(dto.genres.map(\.name) == ["Drama"])
        #expect(dto.status == "Returning Series")
        #expect(dto.numberOfSeasons == 2)
        #expect(dto.numberOfEpisodes == 4)
        #expect(dto.voteCount == 1200)
        #expect(dto.nextEpisodeFieldPresent)
        #expect(dto.nextEpisodeToAir?.seasonNumber == 3)
        #expect(dto.seasons?.map(\.id) == [66732 * 100 + 1, 66732 * 100 + 2])

        let providers = try await client.watchProviders(id: 66732, region: "US")
        let us = try #require(providers.results["US"])
        #expect(us.flatrate?.map(\.providerId) == [8])
        #expect(us.flatrate?.first?.providerName == "Netflix")
        #expect(us.flatrate?.first?.logoPath == "/logo8.png")

        let batch = try await client.seasonDetails(showID: 66732, seasonNumbers: [1, 2])
        let season = try #require(batch.seasons[2])
        #expect(season.id == 66732 * 100 + 2)
        #expect(season.episodes.map(\.episodeNumber) == [1, 2])
        #expect(season.episodes.first?.showId == 66732)
        #expect(season.episodes.last?.episodeType == "finale")
        #expect(season.episodes.first?.stillPath == "/still1.jpg")
        #expect(season.episodes.first?.runtime == 42)
    }

    @Test("Providers for a region other than the requested one are rejected")
    func foreignRegionProvidersRejected() async throws {
        let function = FakeShowDetailFunction([.regular(id: 5, seasons: 1)])
        function.answerProviders(as: "GB")
        let client = CatalogShowDetailClient(endpoint: functionEndpoint, region: "US", send: function.send)
        await #expect(throws: CatalogShowDetailError.invalidResponse) { _ = try await client.showDetail(id: 5) }
    }

    @Test("A schemaVersion other than 1, or none, is rejected", arguments: [0, 2, nil] as [Int?])
    func schemaVersionRejected(_ version: Int?) async throws {
        let function = FakeShowDetailFunction([.regular(id: 5, seasons: 2)])
        function.setSchemaVersion(version)
        let client = CatalogShowDetailClient(endpoint: functionEndpoint, region: "US", send: function.send)
        await #expect(throws: CatalogShowDetailError.invalidResponse) { _ = try await client.showDetail(id: 5) }
        await #expect(throws: CatalogShowDetailError.invalidResponse) { _ = try await client.seasonDetails(showID: 5, seasonNumbers: [1]) }
    }

    @Test("A 200 whose body isn't an envelope, or a non-HTTP response, is invalidResponse")
    func malformedBodies() async throws {
        for body in [Data("not json".utf8), Data(#"{"schemaVersion":1}"#.utf8),
                     Data(#"{"schemaVersion":1,"fetchedAt":"x","checkedAt":"yesterday","payload":{"id":1,"name":"A","overview":"","genres":[]}}"#.utf8)] {
            let client = CatalogShowDetailClient(endpoint: functionEndpoint, region: "US", send: { _ in (body, httpResponse(200)) })
            await #expect(throws: CatalogShowDetailError.invalidResponse) { _ = try await client.showDetail(id: 1) }
        }
        let plain = CatalogShowDetailClient(endpoint: functionEndpoint, region: "US", send: { _ in
            (Data(), URLResponse(url: functionEndpoint, mimeType: nil, expectedContentLength: 0, textEncodingName: nil))
        })
        await #expect(throws: CatalogShowDetailError.invalidResponse) { _ = try await plain.showDetail(id: 1) }
    }
}

// MARK: - Error mapping

@MainActor
struct CatalogShowDetailErrorTests {
    @Test("HTTP statuses map to CatalogShowDetailError", arguments: [
        (200, nil), (400, .badRequest), (404, .notFound), (413, .requestTooLarge), (415, .unsupportedMediaType),
        (429, .rateLimited(retryAfter: nil)), (500, .unavailable), (503, .unavailable), (599, .unavailable),
        (401, .unauthorized), (201, .invalidResponse), (302, .invalidResponse), (405, .invalidResponse)
    ] as [(Int, CatalogShowDetailError?)])
    func statusMapping(_ status: Int, _ expected: CatalogShowDetailError?) {
        #expect(CatalogShowDetailError.forStatus(status, retryAfter: nil) == expected)
    }

    @Test("Retry-After is read as whole delta-seconds only", arguments: [
        ("120", 120), (" 7 ", 7), ("0", 0), ("-1", nil), ("1.5", nil), ("", nil),
        ("Wed, 21 Oct 2026 07:28:00 GMT", nil), (nil, nil)
    ] as [(String?, TimeInterval?)])
    func retryAfter(_ header: String?, _ seconds: TimeInterval?) {
        #expect(CatalogShowDetailError.forStatus(429, retryAfter: header) == .rateLimited(retryAfter: seconds))
    }

    @Test("A 429 response surfaces its Retry-After header through the client")
    func retryAfterThroughTransport() async throws {
        let function = FakeShowDetailFunction([.regular(id: 1, seasons: 1)])
        function.failDetail(.init(status: 429, headers: ["Retry-After": "17"]))
        function.failSeasons(.init(status: 503))
        let client = CatalogShowDetailClient(endpoint: functionEndpoint, region: "US", send: function.send)
        await #expect(throws: CatalogShowDetailError.rateLimited(retryAfter: 17)) { _ = try await client.showDetail(id: 1) }
        await #expect(throws: CatalogShowDetailError.unavailable) { _ = try await client.seasonDetails(showID: 1, seasonNumbers: [1]) }
    }

    @Test("Transport failures map to offline, network or cancellation")
    func transportFailures() async throws {
        func client(throwing error: any Error) -> CatalogShowDetailClient {
            CatalogShowDetailClient(endpoint: functionEndpoint, region: "US", send: { _ in throw error })
        }
        await #expect(throws: CatalogShowDetailError.offline) { _ = try await client(throwing: URLError(.notConnectedToInternet)).showDetail(id: 1) }
        await #expect(throws: CatalogShowDetailError.network) { _ = try await client(throwing: URLError(.timedOut)).showDetail(id: 1) }
        await #expect(throws: CatalogShowDetailError.network) { _ = try await client(throwing: URLError(.badServerResponse)).showDetail(id: 1) }
        await #expect(throws: CatalogShowDetailError.network) { _ = try await client(throwing: CocoaError(.fileNoSuchFile)).showDetail(id: 1) }
        await #expect(throws: CancellationError.self) { _ = try await client(throwing: URLError(.cancelled)).showDetail(id: 1) }
        await #expect(throws: CancellationError.self) { _ = try await client(throwing: CancellationError()).showDetail(id: 1) }
    }

    @Test("Only 429 and 503 (and TMDB's) stop a season loop")
    func refusalClassification() {
        #expect(ShowDetailRefusal.stopsSeasonLoop(CatalogShowDetailError.rateLimited(retryAfter: 3)))
        #expect(ShowDetailRefusal.stopsSeasonLoop(CatalogShowDetailError.rateLimited(retryAfter: nil)))
        #expect(ShowDetailRefusal.stopsSeasonLoop(CatalogShowDetailError.unavailable))
        #expect(ShowDetailRefusal.stopsSeasonLoop(TMDBError.requestFailed(429)))
        #expect(ShowDetailRefusal.stopsSeasonLoop(TMDBError.requestFailed(503)))
        let others: [any Error] = [
            CatalogShowDetailError.notFound, CatalogShowDetailError.badRequest, CatalogShowDetailError.network,
            CatalogShowDetailError.offline, CatalogShowDetailError.invalidResponse,
            TMDBError.requestFailed(500), TMDBError.requestFailed(404), TMDBError.invalidResponse, CancellationError()
        ]
        for error in others {
            #expect(!ShowDetailRefusal.stopsSeasonLoop(error))
        }
    }

    @Test("Every case has user-facing text")
    func descriptions() {
        let cases: [CatalogShowDetailError] = [.notConfigured, .badRequest, .unauthorized, .notFound, .requestTooLarge,
                                               .unsupportedMediaType, .rateLimited(retryAfter: 1), .unavailable, .offline,
                                               .network, .invalidResponse]
        for error in cases { #expect(error.errorDescription?.isEmpty == false) }
        #expect(CatalogShowDetailError.unauthorized.errorDescription == CatalogShowDetailError.unavailable.errorDescription)
    }
}

// MARK: - Caller tokens and 401 (AC15)

@MainActor
struct CatalogShowDetailAuthorizationTests {
    @Test("Requests carry both tokens when they exist")
    func headersAttached() async throws {
        let function = FakeShowDetailFunction([.regular(id: 1, seasons: 1)])
        let provider = ScriptedCredentialProvider()
        let client = CatalogShowDetailClient(endpoint: functionEndpoint, region: "US", send: function.send,
                                             credentials: CatalogRequestCredentials(provider: provider))
        _ = try await client.showDetail(id: 1)
        let request = try #require(function.requests.first)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer id-0")
        #expect(request.value(forHTTPHeaderField: "X-Firebase-AppCheck") == "check-0")
    }

    @Test("Without tokens the request still goes out, with neither header")
    func headersOmitted() async throws {
        let function = FakeShowDetailFunction([.regular(id: 1, seasons: 1)])
        let client = CatalogShowDetailClient(endpoint: functionEndpoint, region: "US", send: function.send)
        _ = try await client.showDetail(id: 1)
        let request = try #require(function.requests.first)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "X-Firebase-AppCheck") == nil)

        let partial = FakeShowDetailFunction([.regular(id: 1, seasons: 1)])
        let appCheckOnly = CatalogShowDetailClient(
            endpoint: functionEndpoint, region: "US", send: partial.send,
            credentials: CatalogRequestCredentials(provider: ScriptedCredentialProvider(idTokens: false))
        )
        _ = try await appCheckOnly.showDetail(id: 1)
        let sent = try #require(partial.requests.first)
        #expect(sent.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(sent.value(forHTTPHeaderField: "X-Firebase-AppCheck") == "check-0")
    }

    @Test("A 401 is retried once with force-refreshed tokens")
    func retriedOnce() async throws {
        let function = FakeShowDetailFunction([.regular(id: 1, seasons: 2)])
        function.requireAuthorization("Bearer id-1")
        let provider = ScriptedCredentialProvider()
        let client = CatalogShowDetailClient(endpoint: functionEndpoint, region: "US", send: function.send,
                                             credentials: CatalogRequestCredentials(provider: provider))

        let batch = try await client.seasonDetails(showID: 1, seasonNumbers: [1, 2])

        #expect(batch.seasons.keys.sorted() == [1, 2])
        #expect(function.calls.count == 2)
        #expect(function.requests.map { $0.value(forHTTPHeaderField: "Authorization") } == ["Bearer id-0", "Bearer id-1"])
        #expect(function.requests.last?.value(forHTTPHeaderField: "X-Firebase-AppCheck") == "check-1")
        #expect(await provider.requests == [false, true])
    }

    @Test("A second 401 is shown as unavailable, with no third request")
    func secondUnauthorizedIsUnavailable() async throws {
        let function = FakeShowDetailFunction([.regular(id: 1, seasons: 1)])
        function.requireAuthorization("Bearer never")
        let provider = ScriptedCredentialProvider()
        let client = CatalogShowDetailClient(endpoint: functionEndpoint, region: "US", send: function.send,
                                             credentials: CatalogRequestCredentials(provider: provider))

        await #expect(throws: CatalogShowDetailError.unavailable) { _ = try await client.showDetail(id: 1) }
        #expect(function.calls.count == 2)
        #expect(await provider.forcedCount == 1)
        // Within the cooldown a later request goes out once and isn't retried.
        await #expect(throws: CatalogShowDetailError.unavailable) { _ = try await client.seasonDetails(showID: 1, seasonNumbers: [1]) }
        #expect(function.calls.count == 3)
        #expect(await provider.forcedCount == 1)
    }

    @Test("Concurrent season requests that all get a 401 share one forced refresh")
    func concurrentUnauthorizedShareOneRefresh() async throws {
        let function = FakeShowDetailFunction([.regular(id: 1, seasons: 3)])
        function.requireAuthorization("Bearer id-1")
        let provider = ScriptedCredentialProvider()
        let gate = ArrivalGate(expected: 3)
        let send: CatalogFunctionEndpoint.SendRequest = { request in
            // Hold the first round until all three have their 401 coming, so they overlap.
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer id-0" { await gate.arrive() }
            return try await function.send(request)
        }
        let client = CatalogShowDetailClient(endpoint: functionEndpoint, region: "US", send: send,
                                             credentials: CatalogRequestCredentials(provider: provider))

        async let first = client.seasonDetails(showID: 1, seasonNumbers: [1])
        async let second = client.seasonDetails(showID: 1, seasonNumbers: [2])
        async let third = client.seasonDetails(showID: 1, seasonNumbers: [3])
        let batches = try await [first, second, third]

        #expect(batches.map { $0.seasons.keys.sorted() } == [[1], [2], [3]])
        #expect(await provider.forcedCount == 1)
        #expect(function.calls.count == 6)
        #expect(function.requests.filter { $0.value(forHTTPHeaderField: "Authorization") == "Bearer id-1" }.count == 3)
    }

    @Test("Offline while fetching tokens is offline, with no request")
    func offlineCredentials() async throws {
        let function = FakeShowDetailFunction([.regular(id: 1, seasons: 1)])
        let provider = ScriptedCredentialProvider(offline: true)
        let client = CatalogShowDetailClient(endpoint: functionEndpoint, region: "US", send: function.send,
                                             credentials: CatalogRequestCredentials(provider: provider))
        await #expect(throws: CatalogShowDetailError.offline) { _ = try await client.showDetail(id: 1) }
        #expect(function.calls.isEmpty)
    }
}

// MARK: - Repository mapping through the catalog source

@MainActor
struct CatalogShowDetailRepositoryTests {
    @Test("A detail response becomes the same Show that mapDetail produces")
    func detailMapsLikeMapDetail() async throws {
        var fixture = FixtureShow.regular(id: 4001, seasons: 2, episodes: 4)
        fixture.seasons.insert(FixtureSeason(number: 0, episodeCount: 1, airDate: nil, id: 400_100), at: 0)
        let checkedAt = wholeSecond(.now.addingTimeInterval(-60))
        let function = FakeShowDetailFunction([fixture], fetchedAt: checkedAt, checkedAt: checkedAt)
        let show = try await catalogRepository(function).showDetail(showID: 4001)

        let raw = try JSONSerialization.data(withJSONObject: fixture.detailPayload(region: "US"))
        let expected = TMDBShowRepository.mapDetail(
            try CatalogShowDetailClient.decoder.decode(TMDBShowDetailDTO.self, from: raw), fetchedAt: checkedAt
        )
        #expect(show == expected)
        #expect(show.status == .ended)
        #expect(show.declaredSeasonCount == 2)
        #expect(show.seasons?.map(\.seasonNumber) == [0, 1, 2])
        #expect(show.seasons?.map(\.sourceSeasonID) == [400_100, 400_101, 400_102])
        #expect(show.evidenceFetchedAt == checkedAt)
    }

    @Test("next_episode_to_air: absent gives nil evidence, null gives noneScheduled, an object gives announced",
          arguments: [
              (CatalogNextEpisodeField.absent, nil),
              (.null, .noneScheduled),
              (.scheduled(season: 2, episode: 5, airDate: "2031-01-01"), .announced(seasonNumber: 2, episodeNumber: 5))
          ] as [(CatalogNextEpisodeField, NextEpisodeEvidence?)])
    func nextEpisodeEvidence(_ field: CatalogNextEpisodeField, _ expected: NextEpisodeEvidence?) async throws {
        var fixture = FixtureShow.regular(id: 4002, seasons: 1, status: "Returning Series")
        fixture.next = field
        let show = try await catalogRepository(FakeShowDetailFunction([fixture])).showDetail(showID: 4002)
        #expect(show.nextEpisodeEvidence == expected)
    }

    @Test("No entry for the region gives unconfirmed; an entry without subscription providers gives regional([])")
    func providerShapes() async throws {
        var noEntry = FixtureShow.regular(id: 4010, seasons: 1)
        noEntry.providers = ["GB": FixtureRegion(flatrate: [FixtureProvider(id: 9, name: "Prime")])]
        var emptyFlatrate = FixtureShow.regular(id: 4011, seasons: 1)
        emptyFlatrate.providers = ["US": FixtureRegion(flatrate: [])]
        var noFlatrate = FixtureShow.regular(id: 4012, seasons: 1)
        noFlatrate.providers = ["US": FixtureRegion(flatrate: nil, link: "https://evil.example/tv/1")]
        var duplicates = FixtureShow.regular(id: 4013, seasons: 1)
        duplicates.providers = ["US": FixtureRegion(flatrate: [FixtureProvider(id: 8, name: "Netflix"),
                                                               FixtureProvider(id: 337, name: "Disney Plus"),
                                                               FixtureProvider(id: 8, name: "Netflix")])]
        let repository = catalogRepository(FakeShowDetailFunction([noEntry, emptyFlatrate, noFlatrate, duplicates]))

        #expect(try await repository.watchAvailability(showID: 4010) == .unconfirmed)
        let link = URL(string: "https://www.themoviedb.org/tv/1/watch?locale=US")
        #expect(try await repository.watchAvailability(showID: 4011) == .regional(country: "US", providers: [], link: link))
        // The app's own link check still drops a non-TMDB link.
        #expect(try await repository.watchAvailability(showID: 4012) == .regional(country: "US", providers: [], link: nil))
        let deduplicated = try await repository.watchAvailability(showID: 4013)
        #expect(deduplicated.providers.map(\.id) == [8, 337])
    }

    @Test("A season's id becomes sourceSeasonID on its episodes")
    func seasonIDBecomesSourceSeasonID() async throws {
        let function = FakeShowDetailFunction([.regular(id: 4020, seasons: 2, episodes: 3)])
        let repository = catalogRepository(function)
        let rows = await repository.seasonEpisodes(showID: 4020, seasonNumbers: [1, 2])
        #expect(rows[2]?.map(\.sourceSeasonID) == [402_002, 402_002, 402_002])
        #expect(rows[2]?.map(\.sourceShowID) == [4020, 4020, 4020])
        #expect(rows[1]?.map(\.episodeNumber) == [1, 2, 3])
        #expect(function.seasonCalls.count == 1)
    }

    @Test("Absolute-numbered seasons verify through the catalog source only when the season id is present",
          arguments: [true, false])
    func absoluteNumberingVerifies(_ sendsSeasonID: Bool) async throws {
        let fixture = FixtureShow(id: 4021, seasons: [
            FixtureSeason(number: 1, episodeCount: 10, id: 90_001),
            FixtureSeason(number: 2, episodeCount: 10, id: 90_002, firstEpisodeNumber: 11, sendsSeasonID: sendsSeasonID)
        ])
        let repository = catalogRepository(FakeShowDetailFunction([fixture]))
        let show = try await repository.showDetail(showID: 4021)
        let verification = await WatchGuideRelease.verifySeasons(for: show, using: repository)
        #expect(verification.completed == (sendsSeasonID ? [1, 2] : [1]))
        #expect(!verification.refused)
    }

    @Test("Freshness follows checkedAt: old checks aren't fresh, a recent check of old data is")
    func freshnessFollowsCheckedAt() async throws {
        let now = wholeSecond(.now)
        let day: TimeInterval = 86_400
        var ongoing = FixtureShow.regular(id: 4030, seasons: 1, status: "Returning Series")
        ongoing.next = .scheduled(season: 2, episode: 1, airDate: "2031-01-01")

        // Ongoing (open tier, next episode years away), fetched and checked 10 days ago: past
        // the open tier's 9-day lease, so no fresh evidence.
        let stale = FakeShowDetailFunction([ongoing], fetchedAt: now - 10 * day, checkedAt: now - 10 * day)
        let staleShow = try await catalogRepository(stale).showDetail(showID: 4030)
        #expect(staleShow.evidenceFetchedAt == now - 10 * day)
        #expect(!WatchGuideRelease.hasFreshEvidence(staleShow))

        // Finished, fetched 120 days ago but vouched for an hour ago by the changes feed: fresh.
        let vouched = FakeShowDetailFunction([.regular(id: 4031, seasons: 1)], fetchedAt: now - 120 * day, checkedAt: now - 3600)
        let vouchedShow = try await catalogRepository(vouched).showDetail(showID: 4031)
        #expect(vouchedShow.evidenceFetchedAt == now - 3600)
        #expect(WatchGuideRelease.hasFreshEvidence(vouchedShow))

        // Finished, last vouched 33 days ago: past the closed tier's 32-day lease.
        let lapsed = FakeShowDetailFunction([.regular(id: 4032, seasons: 1)], fetchedAt: now - 120 * day, checkedAt: now - 33 * day)
        #expect(!WatchGuideRelease.hasFreshEvidence(try await catalogRepository(lapsed).showDetail(showID: 4032)))
    }

    @Test("A checkedAt later than the device clock is clamped to now, in the client and in the repository")
    func futureCheckedAtClamped() async throws {
        // The client clamps to its own clock.
        let deviceNow = wholeSecond(.now.addingTimeInterval(-120))
        let ahead = FakeShowDetailFunction([.regular(id: 4040, seasons: 1)], fetchedAt: deviceNow, checkedAt: deviceNow + 86_400)
        let clamped = try await catalogRepository(ahead, now: { deviceNow }).showDetail(showID: 4040)
        #expect(clamped.evidenceFetchedAt == deviceNow)

        // The repository clamps again, even if the source vouches for the future.
        let future = FakeShowDetailFunction([.regular(id: 4041, seasons: 1)], fetchedAt: .now, checkedAt: .now + 86_400)
        let show = try await catalogRepository(future, now: { .distantFuture }).showDetail(showID: 4041)
        let fetched = try #require(show.evidenceFetchedAt)
        #expect(fetched <= .now)
        #expect(fetched > .now - 60)
    }

    @Test("A failed refresh keeps a previously loaded show; a never-loaded show fails")
    func cachedCopyOnFailure() async throws {
        let function = FakeShowDetailFunction([.regular(id: 4050, seasons: 1)])
        let cache = ShowDetailCache(fileManager: TemporaryCaches())
        let first = try await catalogRepository(function, cache: cache).showDetail(showID: 4050)
        function.failDetail(.init(status: 503))
        // A new repository (as after relaunch) on the same disk cache.
        let relaunched = catalogRepository(function, cache: cache)
        #expect(try await relaunched.showDetail(showID: 4050) == first)
        await #expect(throws: CatalogShowDetailError.unavailable) { _ = try await relaunched.showDetail(showID: 4051) }
    }
}

// MARK: - Region handling and request sharing

@MainActor
struct CatalogShowDetailRequestSharingTests {
    @Test("An invalid device region gives unconfirmed with no call, and detail requests send US",
          arguments: ["419", "", "USA", "u1", "ÜS"])
    func invalidRegion(_ region: String) async throws {
        let function = FakeShowDetailFunction([.regular(id: 5001, seasons: 1)])
        let repository = catalogRepository(function, region: region)
        #expect(try await repository.watchAvailability(showID: 5001) == .unconfirmed)
        #expect(function.calls.isEmpty)

        _ = try await repository.showDetail(showID: 5001)
        #expect(function.detailCalls.map(\.region) == ["US"])
        #expect(try await repository.watchAvailability(showID: 5001) == .unconfirmed)
        #expect(function.calls.count == 1)

        let client = CatalogShowDetailClient(endpoint: functionEndpoint, region: region, send: function.send)
        #expect(client.detailRegion == "US")
        #expect(try await client.watchProviders(id: 5001, region: region).results.isEmpty)
        #expect(function.calls.count == 1)
    }

    @Test("The repository itself skips providers for an invalid region, whatever the source",
          arguments: ["419", "", "USA"])
    func repositoryRegionGuard(_ region: String) async throws {
        let source = FailingLegacySource(status: 500)
        let repository = TMDBShowRepository(client: TMDBClient(apiKey: nil), detailSource: source,
                                            detailCache: ShowDetailCache(fileManager: TemporaryCaches()),
                                            regionProvider: FixedRegion(regionCode: region))
        #expect(try await repository.watchAvailability(showID: 5002) == .unconfirmed)
        #expect(await source.providerCalls == 0)
    }

    @Test("Detail then providers costs one request")
    func sequentialSharing() async throws {
        let function = FakeShowDetailFunction([.regular(id: 5010, seasons: 1)])
        let repository = catalogRepository(function, region: "us")
        _ = try await repository.showDetail(showID: 5010)
        let availability = try await repository.watchAvailability(showID: 5010)
        #expect(availability.providers.map(\.id) == [8])
        #expect(function.calls.count == 1)
        #expect(function.calls.first?.region == "US")

        // The retained copy serves one providers lookup; the next asks again.
        _ = try await repository.watchAvailability(showID: 5010)
        #expect(function.detailCalls.count == 2)
        // A detail refresh never reuses the providers copy.
        _ = try await repository.showDetail(showID: 5010)
        #expect(function.detailCalls.count == 3)
    }

    @Test("Concurrent detail and providers loads share one request")
    func concurrentSharing() async throws {
        for id in 5020..<5030 {
            let function = FakeShowDetailFunction([.regular(id: id, seasons: 1)])
            let repository = catalogRepository(function)
            async let detail = repository.showDetail(showID: id)
            async let availability = repository.watchAvailability(showID: id)
            let (show, providers) = try await (detail, availability)
            #expect(show.id == id)
            #expect(providers.providers.map(\.id) == [8])
            #expect(function.calls.count == 1, "show \(id)")
        }
    }

    @Test("Providers alone fetch once, and the detail that follows asks again")
    func providersFirst() async throws {
        let function = FakeShowDetailFunction([.regular(id: 5031, seasons: 1)])
        let repository = catalogRepository(function)
        _ = try await repository.watchAvailability(showID: 5031)
        #expect(function.calls.count == 1)
        _ = try await repository.showDetail(showID: 5031)
        #expect(function.calls.count == 2)
    }
}

// MARK: - Season batching

@MainActor
struct CatalogShowDetailSeasonBatchTests {
    @Test("A cold Show Detail open of a 10-season show costs 1 detail and 2 seasons requests")
    func coldOpenOfTenSeasons() async throws {
        let function = FakeShowDetailFunction([.regular(id: 6001, seasons: 10)])
        let repository = catalogRepository(function)
        let model = ShowDetailViewModel(seedShow: Show(id: 6001, name: "Seed", posterPath: nil, overview: "", genres: [],
                                                       status: nil, lastAirDate: nil, nextEpisodeAirDate: nil, airedEpisodeCount: nil))
        async let load: Void = model.load(using: repository)
        async let providers: Void = model.loadWatchAvailability(using: repository)
        _ = await (load, providers)

        #expect(function.detailCalls.count == 1)
        let batches = function.seasonCalls.compactMap(\.seasonNumbers)
        #expect(batches.count == 2)
        #expect(batches.allSatisfy { $0.count <= 8 })
        #expect(batches.flatMap { $0 }.sorted() == Array(1...10))
        #expect(model.seasonEpisodesByNumber.keys.sorted() == Array(1...10))
        #expect(model.failedSeasons.isEmpty)
        #expect(model.verifiedSeasons.map(\.number) == Array(1...10))
        #expect(model.watchAvailability?.providers.map(\.id) == [8])
    }

    @Test("A single-season read widens to the nearest uncached released seasons, up to 8")
    func readAheadOrder() async throws {
        let function = FakeShowDetailFunction([.regular(id: 6002, seasons: 12)])
        let repository = catalogRepository(function)
        _ = try await repository.showDetail(showID: 6002)
        _ = try await repository.seasonEpisodes(showID: 6002, seasonNumber: 6)
        #expect(function.seasonCalls.compactMap(\.seasonNumbers) == [[6, 7, 5, 8, 4, 9, 3, 10]])

        // Read-ahead seasons are cached; a cached season costs nothing; the rest form the next batch.
        _ = try await repository.seasonEpisodes(showID: 6002, seasonNumber: 9)
        #expect(function.seasonCalls.count == 1)
        _ = try await repository.seasonEpisodes(showID: 6002, seasonNumber: 1)
        #expect(function.seasonCalls.compactMap(\.seasonNumbers).last == [1, 2, 11, 12])
    }

    @Test("Read-ahead skips specials and unreleased seasons")
    func readAheadSkipsSpecialsAndFuture() async throws {
        var fixture = FixtureShow.regular(id: 6003, seasons: 3, status: "Returning Series")
        fixture.seasons.insert(FixtureSeason(number: 0, episodeCount: 2, id: 600_300), at: 0)
        fixture.seasons.append(FixtureSeason(number: 4, episodeCount: 8, airDate: "2099-01-01", id: 600_304))
        let function = FakeShowDetailFunction([fixture])
        let repository = catalogRepository(function)
        _ = try await repository.showDetail(showID: 6003)
        _ = try await repository.seasonEpisodes(showID: 6003, seasonNumber: 1)
        #expect(function.seasonCalls.compactMap(\.seasonNumbers) == [[1, 2, 3]])
    }

    @Test("Without a loaded detail, a single-season read asks for that season only")
    func noReadAheadWithoutListing() async throws {
        let function = FakeShowDetailFunction([.regular(id: 6004, seasons: 5)])
        _ = try await catalogRepository(function).seasonEpisodes(showID: 6004, seasonNumber: 3)
        #expect(function.seasonCalls.compactMap(\.seasonNumbers) == [[3]])
    }

    @Test("The batch API sends one seasons request per 8 missing seasons")
    func batchAPISplits() async throws {
        let function = FakeShowDetailFunction([.regular(id: 6005, seasons: 18)])
        let rows = await catalogRepository(function).seasonEpisodes(showID: 6005, seasonNumbers: Array(1...18))
        #expect(rows.keys.sorted() == Array(1...18))
        #expect(function.seasonCalls.compactMap(\.seasonNumbers) == [Array(1...8), Array(9...16), [17, 18]])
    }
}

// MARK: - Stopping on 429 and 503

/// A ShowRepository whose seasons fail on demand, to count exactly what callers ask for.
private actor ScriptedShowRepository: ShowRepository {
    private let details: [Int: Show]
    private let detailError: (any Error)?
    private let seasonError: @Sendable (Int, Int) -> (any Error)?
    private(set) var detailRequests: [Int] = []
    private(set) var seasonRequests: [Int] = []

    init(details: [Int: Show], detailError: (any Error)? = nil, seasonError: @escaping @Sendable (Int, Int) -> (any Error)? = { _, _ in nil }) {
        self.details = details
        self.detailError = detailError
        self.seasonError = seasonError
    }

    func trendingShows() async throws -> [Show] { [] }
    func popularShows() async throws -> [Show] { [] }
    func searchShows(query _: String) async throws -> [Show] { [] }
    func watchProviders(showID _: Int) async throws -> [WatchProvider] { [] }
    func clearCache() async {}

    func showDetail(showID: Int) async throws -> Show {
        detailRequests.append(showID)
        if let detailError { throw detailError }
        guard let show = details[showID] else { throw CatalogShowDetailError.notFound }
        return show
    }

    func seasonEpisodes(showID: Int, seasonNumber: Int) async throws -> [ShowEpisode] {
        seasonRequests.append(seasonNumber)
        if let error = seasonError(showID, seasonNumber) { throw error }
        // verifiableShow lists two episodes per season.
        let count = 2
        return (1...count).map {
            ShowEpisode(episodeNumber: $0, name: "Episode \($0)", airDate: .distantPast, overview: "", runtimeMinutes: 40,
                        seasonNumber: seasonNumber, episodeType: $0 == count ? "finale" : "standard")
        }
    }
}

@MainActor
private func byID(_ shows: [Show]) -> [Int: Show] {
    Dictionary(uniqueKeysWithValues: shows.map { ($0.id, $0) })
}

private func verifiableShow(id: Int, seasons: Int) -> Show {
    Show(id: id, name: "Show \(id)", posterPath: nil, overview: "", genres: [], status: .ended, lastAirDate: nil,
         nextEpisodeAirDate: nil, airedEpisodeCount: nil,
         seasons: (1...seasons).map { ShowSeason(seasonNumber: $0, name: "Season \($0)", airDate: .distantPast, episodeCount: 2) },
         declaredSeasonCount: seasons, declaredEpisodeCount: seasons * 2,
         nextEpisodeEvidence: .noneScheduled, evidenceFetchedAt: .now)
}

struct CatalogStopCase: Sendable, CustomTestStringConvertible {
    let error: any Error & Sendable
    let stops: Bool
    var testDescription: String { "\(error) stops=\(stops)" }
}

private let stopCases: [CatalogStopCase] = [
    CatalogStopCase(error: CatalogShowDetailError.rateLimited(retryAfter: 30), stops: true),
    CatalogStopCase(error: CatalogShowDetailError.unavailable, stops: true),
    CatalogStopCase(error: TMDBError.requestFailed(429), stops: true),
    CatalogStopCase(error: TMDBError.requestFailed(503), stops: true),
    CatalogStopCase(error: CatalogShowDetailError.notFound, stops: false),
    CatalogStopCase(error: TMDBError.requestFailed(500), stops: false)
]

@MainActor
struct CatalogShowDetailRefusalTests {
    @Test("Show Detail stops loading seasons after a refusal", arguments: stopCases)
    func showDetailStops(_ scenario: CatalogStopCase) async throws {
        // Seasons 10, 9, 8 and 1 load first; then 7 fails and 6...2 would follow.
        let show = verifiableShow(id: 7001, seasons: 10)
        let error = scenario.error
        let repository = ScriptedShowRepository(details: byID([show])) { _, season in season == 7 ? error : nil }
        let model = ShowDetailViewModel(seedShow: show)
        await model.load(using: repository)

        let requested = await repository.seasonRequests
        #expect(requested.count == (scenario.stops ? 5 : 10))
        #expect(Set(requested).isSuperset(of: [10, 9, 8, 1, 7]))
        #expect(model.failedSeasons == [7])
    }

    @Test("A refusal on every prioritized season loads nothing else")
    func showDetailStopsAfterPrioritizedRefusal() async throws {
        let show = verifiableShow(id: 7002, seasons: 10)
        let repository = ScriptedShowRepository(details: byID([show])) { _, _ in CatalogShowDetailError.rateLimited(retryAfter: nil) }
        let model = ShowDetailViewModel(seedShow: show)
        await model.load(using: repository)
        #expect(await repository.seasonRequests.sorted() == [1, 8, 9, 10])
    }

    @Test("Library hydration stops at the chunk that was refused", arguments: stopCases)
    func libraryStopsOnSeasonRefusal(_ scenario: CatalogStopCase) async throws {
        let shows = (1...8).map { verifiableShow(id: 7100 + $0, seasons: 1) }
        let error = scenario.error
        let repository = ScriptedShowRepository(details: byID(shows)) { _, _ in error }
        let model = LibraryViewModel()
        model.load(tracked: tracked(shows), repository: repository)
        await model.waitForHydrationForTesting()

        // Four shows per chunk: a refusal in the first chunk leaves the second for the next retry.
        #expect(await repository.detailRequests.count == (scenario.stops ? 4 : 8))
        #expect(await repository.seasonRequests.count == (scenario.stops ? 4 : 8))
        #expect(model.hydrationErrorMessage != nil)
    }

    @Test("Library hydration also stops when the detail itself is refused")
    func libraryStopsOnDetailRefusal() async throws {
        let shows = (1...8).map { verifiableShow(id: 7200 + $0, seasons: 1) }
        let repository = ScriptedShowRepository(details: byID(shows), detailError: CatalogShowDetailError.unavailable)
        let model = LibraryViewModel()
        model.load(tracked: tracked(shows), repository: repository)
        await model.waitForHydrationForTesting()
        #expect(await repository.detailRequests.count == 4)
        #expect(await repository.seasonRequests.isEmpty)
    }

    @Test("Library season verification of a 10-season show stops after the refused batch")
    func libraryVerificationStopsBetweenBatches() async throws {
        let function = FakeShowDetailFunction([.regular(id: 7301, seasons: 10)])
        let repository = catalogRepository(function)
        let show = try await repository.showDetail(showID: 7301)
        function.failSeasons(.init(status: 429, headers: ["Retry-After": "60"]))
        let verification = await WatchGuideRelease.verifySeasons(for: show, using: repository)
        #expect(verification.refused)
        #expect(verification.needsRetry)
        #expect(verification.completed.isEmpty)
        #expect(function.seasonCalls.count == 1)

        function.failSeasons(nil)
        let retried = await WatchGuideRelease.verifySeasons(for: show, using: repository)
        #expect(retried.completed == Set(1...10))
        #expect(!retried.refused)
        #expect(function.seasonCalls.compactMap(\.seasonNumbers).dropFirst().elementsEqual([Array(1...8), [9, 10]]))
    }

    @Test("A refused Show Detail open through the catalog makes no requests past the first batches")
    func catalogShowDetailRefusal() async throws {
        let function = FakeShowDetailFunction([.regular(id: 7302, seasons: 10)])
        function.failSeasons(.init(status: 429, headers: ["Retry-After": "60"]))
        let repository = catalogRepository(function)
        let model = ShowDetailViewModel(seedShow: verifiableShow(id: 7302, seasons: 10))
        await model.load(using: repository)
        #expect(function.detailCalls.count == 1)
        #expect(function.seasonCalls.count == 2)
        #expect(!model.failedSeasons.isEmpty)
    }

    @Test("The legacy source stops the batch loop on TMDB 429 and 503 but not 500",
          arguments: [(429, 1), (503, 1), (500, 2)])
    func legacyBatchLoop(_ status: Int, _ expectedCalls: Int) async throws {
        let source = FailingLegacySource(status: status)
        let repository = TMDBShowRepository(client: TMDBClient(apiKey: nil), detailSource: source,
                                            detailCache: ShowDetailCache(fileManager: TemporaryCaches()),
                                            regionProvider: FixedRegion(regionCode: "US"))
        _ = await repository.seasonEpisodes(showID: 7400, seasonNumbers: Array(1...10))
        #expect(await source.batchCalls == expectedCalls)
        if expectedCalls == 1 {
            await #expect(throws: TMDBError.self) {
                _ = try await repository.seasonEpisodesUnlessRefused(showID: 7400, seasonNumbers: [1])
            }
        }
    }

    private func tracked(_ shows: [Show]) -> [TrackedShow] {
        shows.enumerated().map { index, show in
            TrackedShow(id: show.id, shelf: .waiting, addedAt: .distantPast,
                        updatedAt: Date(timeIntervalSince1970: 1_800_000_000 - Double(index)),
                        name: show.name, posterPath: nil, overview: "")
        }
    }
}

/// A TMDB-like source (no batching preference) whose seasons fail with a fixed HTTP status.
private actor FailingLegacySource: ShowDetailSource {
    let status: Int
    private(set) var batchCalls = 0
    init(status: Int) { self.status = status }

    func showDetail(id _: Int) async throws -> (TMDBShowDetailDTO, Date) { throw TMDBError.requestFailed(status) }
    private(set) var providerCalls = 0
    func watchProviders(id _: Int, region _: String) async throws -> TMDBWatchProviderResponse {
        providerCalls += 1
        throw TMDBError.requestFailed(status)
    }
    func seasonDetail(showID _: Int, seasonNumber _: Int) async throws -> TMDBSeasonDetailDTO { throw TMDBError.requestFailed(status) }
    func seasonDetails(showID _: Int, seasonNumbers _: [Int]) async throws -> TMDBSeasonBatchDTO {
        batchCalls += 1
        throw TMDBError.requestFailed(status)
    }
}

// MARK: - Settled shows

@MainActor
struct CatalogShowDetailSettledTests {
    @Test("Canceled counts as settled like Ended when nothing is scheduled", arguments: [
        (ShowStatus.ended, true), (.canceled, true), (.returningSeries, false), (.inProduction, false)
    ])
    func settledWindow(_ status: ShowStatus, _ settled: Bool) {
        // 10 days: inside the closed tier's 32-day lease, past the open tier's 9-day lease.
        let fetched = Date.now.addingTimeInterval(-10 * 86_400)
        let show = Show(id: 8001, name: "Settled", posterPath: nil, overview: "", genres: [], status: status, lastAirDate: nil,
                        nextEpisodeAirDate: nil, airedEpisodeCount: nil, nextEpisodeEvidence: .noneScheduled, evidenceFetchedAt: fetched)
        #expect(WatchGuideRelease.hasFreshEvidence(show) == settled)
        #expect(WatchGuideRelease.evidenceExpiry(show) == fetched.addingTimeInterval((settled ? 32 : 9) * 86_400))
    }

    @Test("A canceled show with an announced episode is not settled: it gets the open tier's 9-day lease")
    func canceledWithAnnouncedEpisode() {
        let fetched = Date.now.addingTimeInterval(-10 * 86_400)
        let show = Show(id: 8002, name: "Revived", posterPath: nil, overview: "", genres: [], status: .canceled, lastAirDate: nil,
                        nextEpisodeAirDate: nil, airedEpisodeCount: nil,
                        nextEpisodeEvidence: .announced(seasonNumber: 3, episodeNumber: 1), evidenceFetchedAt: fetched)
        #expect(!WatchGuideRelease.hasFreshEvidence(show))
        #expect(WatchGuideRelease.evidenceExpiry(show) == fetched.addingTimeInterval(9 * 86_400))
    }
}

// MARK: - Flag, source selection and endpoints

@MainActor
struct CatalogShowDetailConfigurationTests {
    @Test("DETAIL_USE_CATALOG selects the catalog source in Debug and is ignored in Release", arguments: [
        ("1", true), ("true", true), (" YES ", true), ("on", true),
        ("0", false), ("false", false), ("no", false), ("OFF", false)
    ])
    func flagValues(_ raw: String, _ enabled: Bool) {
        let resolved = AppConfiguration.resolveShowDetailUsesCatalog(environment: ["DETAIL_USE_CATALOG": raw])
#if DEBUG
        #expect(resolved == enabled)
#else
        #expect(resolved == false)
#endif
    }

    @Test("Unset or unreadable DETAIL_USE_CATALOG falls back to the build's default")
    func flagDefault() {
        let unset = AppConfiguration.resolveShowDetailUsesCatalog(environment: [:])
        #expect(AppConfiguration.resolveShowDetailUsesCatalog(environment: ["DETAIL_USE_CATALOG": "maybe"]) == unset)
        #expect(AppConfiguration.resolveShowDetailUsesCatalog(environment: ["DETAIL_USE_CATALOG": "  "]) == unset)
        #expect(AppConfiguration.resolveShowDetailUsesCatalog(environment: ["OTHER": "1"]) == unset)
#if DEBUG && targetEnvironment(simulator) && BINGEABLE_DEVICE_HUB
        #expect(unset)
#else
        #expect(!unset)
#endif
    }

    @Test("The container builds the catalog source only when the flag is on")
    func containerSource() throws {
        #expect(AppContainer.makeDetailSource(usesCatalog: false, regionCode: "GB") == nil)
        let source = try #require(AppContainer.makeDetailSource(usesCatalog: true, regionCode: "gb") as? CatalogShowDetailClient)
        #expect(source.detailRegion == "GB")
        #expect(source.prefersSeasonBatches)
        #expect(source.maxSeasonsPerBatch == 8)
        let latin = try #require(AppContainer.makeDetailSource(usesCatalog: true, regionCode: "419") as? CatalogShowDetailClient)
        #expect(latin.detailRegion == "US")
    }

    @Test("Without a detail source the repository stays on its TMDB client; with one it uses the function")
    func repositoryUsesInjectedSource() async throws {
        let pilot = try #require(PilotCatalog.shows.first)
        let legacy = TMDBShowRepository(client: TMDBClient(apiKey: nil), detailCache: ShowDetailCache(fileManager: TemporaryCaches()),
                                        regionProvider: FixedRegion(regionCode: "US"))
        // No key: the TMDB path falls back to the pilot fixture.
        #expect(try await legacy.showDetail(showID: pilot.id).id == pilot.id)
        #expect(try await legacy.watchAvailability(showID: pilot.id) == .unconfirmed)

        var fixture = FixtureShow.regular(id: pilot.id, seasons: 1)
        fixture.name = "From the function"
        let function = FakeShowDetailFunction([fixture])
        let catalog = catalogRepository(function)
        #expect(try await catalog.showDetail(showID: pilot.id).name == "From the function")
        #expect(function.calls.count == 1)
    }

    @Test("Catalog function URLs: Search's are unchanged by the shared helper, and showDetail follows the same shape")
    func endpointURLs() throws {
        #expect(SearchCatalogRepository.endpoint(projectID: "demo-bingeable", emulatorPort: 5001)?.absoluteString
                == "http://127.0.0.1:5001/demo-bingeable/us-central1/searchCatalog")
        #expect(SearchCatalogRepository.endpoint(projectID: "bingeable-dev", emulatorPort: nil)?.absoluteString
                == "https://us-central1-bingeable-dev.cloudfunctions.net/searchCatalog")
        #expect(CatalogFunctionEndpoint.url(function: "showDetail", projectID: "demo-bingeable", emulatorPort: 5001) == functionEndpoint)
        #expect(CatalogFunctionEndpoint.url(function: "showDetail", projectID: "bingeable-dev", emulatorPort: nil)?.absoluteString
                == "https://us-central1-bingeable-dev.cloudfunctions.net/showDetail")

        for (function, project, port) in [
            ("showDetail", nil, 5001), ("showDetail", "", 5001), ("showDetail", "Demo", 5001), ("showDetail", "-demo", nil),
            ("showDetail", "demo-", nil), ("showDetail", "example.com/x", nil), ("showDetail", String(repeating: "a", count: 51), nil),
            ("showDetail", "demo", 0), ("showDetail", "demo", 65_536), ("", "demo", nil), ("show/detail", "demo", nil),
            ("show-detail", "demo", nil), ("showDetail?x=1", "demo", nil)
        ] as [(String, String?, Int?)] {
            #expect(CatalogFunctionEndpoint.url(function: function, projectID: project, emulatorPort: port) == nil,
                    "\(function) \(project ?? "nil") \(port.map(String.init) ?? "nil")")
            if function == "showDetail" {
                #expect(SearchCatalogRepository.endpoint(projectID: project, emulatorPort: port) == nil)
            }
        }
    }

    @Test("The shared JSON request matches what Search sent before the move")
    func sharedJSONRequest() throws {
        let body = Data(#"{"query":"Q"}"#.utf8)
        let request = CatalogFunctionEndpoint.jsonRequest(to: functionEndpoint, body: body)
        #expect(request.httpMethod == "POST")
        #expect(request.httpBody == body)
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(request.timeoutInterval == 20)
        #expect(request.allHTTPHeaderFields?.count == 2)
    }
}

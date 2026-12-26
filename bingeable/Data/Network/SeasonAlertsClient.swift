import Foundation

/// Tells the server which shows to send season alerts about, and when to stop.
nonisolated protocol SeasonAlertsServing: Sendable {
    /// Replaces everything the server has from this device. The list is that of whoever `scopeID`
    /// is, so it leaves under their sign-in only, and only if `isCurrent` still says so by then. That
    /// goes for a list that is sent again after a 401 too. Throws `SeasonAlertsError`.
    func set(
        _ registration: SeasonAlertsRegistration, for scopeID: String, if isCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async throws
    /// Deletes what the server keeps under `deviceKey`. Works signed out. Throws `SeasonAlertsError`.
    func remove(deviceKey: String) async throws
}

nonisolated struct SeasonAlertsRegistration: Equatable, Sendable {
    /// The server takes no more than this.
    static let mostShows = 1_000
    /// The largest number it reads without losing precision.
    static let largestNumber = 9_007_199_254_740_991

    struct SavedShow: Equatable, Sendable {
        let id: Int
        let savedAt: Date

        /// Within what the server takes. One date it doesn't would make it refuse the whole list.
        var savedAtMilliseconds: Int64 {
            Int64(min(max(0, (savedAt.timeIntervalSince1970 * 1_000).rounded(.down)), Double(largestNumber)))
        }
    }

    var deviceKey: String
    /// An earlier key whose record this one takes the place of.
    var replaces: String?
    let registration: String
    let timeZone: String
    let shows: [SavedShow]

    /// Newest first, and each show once: a library from an older version can hold one twice. One
    /// without a real ID is left out, or the server would refuse the whole list.
    init(deviceKey: String, replaces: String?, registration: String, timeZone: String, shows: [SavedShow]) {
        self.deviceKey = deviceKey
        self.replaces = replaces
        self.registration = registration
        self.timeZone = timeZone
        let earliest = Dictionary(shows.filter { (1...Self.largestNumber).contains($0.id) }.map { ($0.id, $0) }) { $0.savedAt <= $1.savedAt ? $0 : $1 }
        self.shows = Array(
            earliest.values.sorted { ($0.savedAt, $0.id) > ($1.savedAt, $1.id) }.prefix(Self.mostShows)
        )
    }
}

nonisolated enum SeasonAlertsError: Error, Equatable {
    /// No answer, so it isn't known whether the server did it.
    case noAnswer
    /// Somebody signed in or out before the list left, so it wasn't sent.
    case outdated
    case invalid
    case unauthenticated
    /// The account is being deleted, or can't have alerts.
    case refused
    /// The server doesn't take this device key any more.
    case keyUsed
    case busy(retryAfter: TimeInterval?)
    /// Off, not deployed, or failing.
    case unavailable

    /// Whether the list in the call can't still be saved.
    var leavesNothingBehind: Bool {
        switch self {
        case .noAnswer, .unavailable: false
        case .outdated, .invalid, .unauthenticated, .refused, .keyUsed, .busy: true
        }
    }
}

nonisolated struct SeasonAlertsClient: SeasonAlertsServing {
    /// For one call in all, tokens included. The server saves nothing after 12 seconds and has
    /// answered after 17.
    static let timeLimit: Duration = .seconds(20)
    /// Its answers are one word.
    static let mostBytes = 4_096

    private let endpoint: @Sendable () -> URL?
    private let credentials: CatalogRequestCredentials
    private let send: CatalogFunctionEndpoint.SendRequest
    private let timeLimit: Duration

    init(
        endpoint: @escaping @Sendable () -> URL? = { CatalogFunctionEndpoint.configuredURL(function: "seasonAlerts") },
        credentials: CatalogRequestCredentials,
        send: @escaping CatalogFunctionEndpoint.SendRequest = {
            try await CatalogFunctionEndpoint.send($0, within: timeLimit, upTo: mostBytes)
        },
        timeLimit: Duration = timeLimit
    ) {
        self.endpoint = endpoint
        self.credentials = credentials
        self.send = send
        self.timeLimit = timeLimit
    }

    func set(
        _ registration: SeasonAlertsRegistration, for scopeID: String, if isCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async throws {
        let request = try request(SetBody(registration))
        try await check(expecting: "on") {
            // Around the tokens too, so a renewal started for someone else isn't waited for.
            try await CatalogRequestOwner.$scopeID.withValue(scopeID) {
                try await CatalogFunctionEndpoint.sendAuthorized(request, credentials: credentials) { request in
                    // The tokens can take a while, and the server goes by them.
                    guard request.value(forHTTPHeaderField: "Authorization") != nil else { throw SeasonAlertsError.unauthenticated }
                    guard CatalogTokenOwner.isOwner(scopeID, of: request), await isCurrent() else { throw SeasonAlertsError.outdated }
                    return try await send(request)
                }
            }
        }
    }

    /// Goes out without tokens: after a sign-out there may be none, and it has to work then too.
    func remove(deviceKey: String) async throws {
        let request = try request(RemoveBody(deviceKey: deviceKey))
        try await check(expecting: "off") { try await send(request) }
    }

    private func request(_ body: some Encodable) throws -> URLRequest {
        guard let url = endpoint(), let data = try? JSONEncoder().encode(body) else { throw SeasonAlertsError.unavailable }
        return CatalogFunctionEndpoint.jsonRequest(to: url, body: data)
    }

    private func check(
        expecting status: String, _ call: @escaping @Sendable () async throws -> (Data, URLResponse)
    ) async throws {
        let answer: (Data, URLResponse)?
        do {
            answer = try await CatalogTokenDeadline.value(within: timeLimit, call)
        } catch let error as SeasonAlertsError {
            throw error
        } catch {
            answer = nil
        }
        guard let (data, response) = answer, let http = response as? HTTPURLResponse else { throw SeasonAlertsError.noAnswer }
        let reply = try? JSONDecoder().decode(Reply.self, from: data)
        switch http.statusCode {
        case 200 where reply?.status == status: return
        case 400, 413: throw SeasonAlertsError.invalid
        case 401: throw SeasonAlertsError.unauthenticated
        // Without this body, it comes from the platform: the function isn't there or isn't public.
        case 403 where reply?.error == "refused": throw SeasonAlertsError.refused
        case 409 where reply?.error == "key_used": throw SeasonAlertsError.keyUsed
        case 429:
            throw SeasonAlertsError.busy(
                retryAfter: CatalogShowDetailError.retryAfterSeconds(http.value(forHTTPHeaderField: "Retry-After"))
            )
        default: throw SeasonAlertsError.unavailable
        }
    }

    private struct Reply: Decodable {
        let status: String?
        let error: String?
    }

    private struct RemoveBody: Encodable {
        let action = "remove"
        let deviceKey: String
    }

    private struct SetBody: Encodable {
        let action = "set"
        let deviceKey: String
        let replaces: String?
        let registration: String
        let registrationKind = "token"
        let timeZone: String
        /// Pairs of a show's ID and when it was saved, in milliseconds.
        let shows: [[Int64]]

        init(_ registration: SeasonAlertsRegistration) {
            deviceKey = registration.deviceKey
            replaces = registration.replaces
            self.registration = registration.registration
            timeZone = registration.timeZone
            shows = registration.shows.map { [Int64($0.id), $0.savedAtMilliseconds] }
        }
    }
}

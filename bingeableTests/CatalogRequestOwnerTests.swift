import Foundation
import SwiftData
import SwiftUI
import Testing
@testable import bingeable

// What happens to requests on their way when another person starts using the app: for shows, searches
// and season alerts. The Library, the Search screen's model and the clients are the app's own; only
// the tokens and the servers are made up.

private let alice = "uid-alice", bob = "uid-bob", guest = "guest"
private let endpoint = URL(string: "https://shows.test/showDetail")!

/// Hands out sign-ins, and can keep requests waiting for one. Without `answersForAsker` it is the
/// sign-in of whoever is signed in when it answers, not when it was asked.
@MainActor
private final class Tokens: CatalogCredentialProviding {
    var owner: String
    private(set) var refreshes = 0
    private(set) var answers = 0
    private(set) var waiting: [CheckedContinuation<Void, Never>] = []
    var isHolding = false
    var isHoldingRenewals = false
    var answersForAsker = false

    init(owner: String) { self.owner = owner }

    @MainActor
    func credentials(forceRefresh: Bool) async throws -> CatalogCredentials {
        let asker = owner
        if forceRefresh { refreshes += 1 }
        if isHolding || (isHoldingRenewals && forceRefresh) { await withCheckedContinuation { waiting.append($0) } }
        answers += 1
        return CatalogCredentials(idToken: "header\(refreshes).\(Self.payload(answersForAsker ? asker : owner)).signature", appCheckToken: "check")
    }

    func letGo() {
        isHolding = false
        isHoldingRenewals = false
        waiting.forEach { $0.resume() }
        waiting = []
    }

    /// Whose sign-in `request` carries.
    static func sender(of request: URLRequest) -> String? {
        let header = request.value(forHTTPHeaderField: "Authorization")
        return [alice, bob, guest].first { header?.contains(payload($0)) == true }
    }

    /// The middle part of an ID token. A guest's sign-in is an anonymous one.
    static func payload(_ owner: String) -> String {
        let claims = owner == guest
            ? #"{"sub":"anonymous-1","firebase":{"sign_in_provider":"anonymous"}}"#
            : #"{"sub":"\#(owner)","firebase":{"sign_in_provider":"password"}}"#
        return Data(claims.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// Knows every show, and notes which one was asked for under whose sign-in.
@MainActor
private final class Server {
    struct Request: Equatable {
        let showID: Int
        let sender: String?
    }

    private(set) var requests: [Request] = []
    /// The status of the request with this number, counted from 1.
    var status: (Int) -> Int = { _ in 200 }

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let body = try #require(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        let showID = try #require(body["showID"] as? Int)
        requests.append(Request(showID: showID, sender: Tokens.sender(of: request)))
        let status = status(requests.count)
        let time = Date.now.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        let answer = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "fetchedAt": time, "checkedAt": time, "stale": false,
            "payload": [
                "id": showID, "name": "Show \(showID)", "overview": "", "genres": [["id": 80, "name": "Crime"]],
                "status": "Ended", "seasons": [], "watch/providers": ["results": [:]],
                "season/1": ["id": 1, "season_number": 1, "episodes": []] as [String: Any]
            ] as [String: Any]
        ] as [String: Any])
        return (answer, HTTPURLResponse(url: endpoint, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

/// Answers every search with one show and takes every list, and notes which came under whose sign-in.
@MainActor
private final class Desk {
    struct Request: Equatable {
        /// The text searched for, or the shows on the list. Empty when a device's list is to go.
        let content: String
        let sender: String?
    }

    private(set) var requests: [Request] = []
    /// The status of the request with this number, counted from 1.
    var status: (Int) -> Int = { _ in 200 }

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let body = try #require(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        let shows = (body["shows"] as? [[Int]] ?? []).compactMap(\.first).sorted().map(String.init).joined(separator: ",")
        requests.append(Request(content: body["query"] as? String ?? shows, sender: Tokens.sender(of: request)))
        let answer: [String: Any] = switch body["action"] as? String {
        case "set": ["status": "on"]
        case "remove": ["status": "off"]
        default: ["schemaVersion": 1, "publishedAt": Date.now.ISO8601Format(), "cards": [["showID": 7, "name": "Dark"]]]
        }
        return (try JSONSerialization.data(withJSONObject: answer),
                HTTPURLResponse(url: endpoint, statusCode: status(requests.count), httpVersion: nil, headerFields: nil)!)
    }
}

private final class NoRecents: RecentSearchPersisting {
    func recentShows() -> [Show] { [] }
    func record(show _: Show) {}
    func clearAll() {}
}

/// Notes each call and whose it is. Its refresh is a saved copy, unlike the protocol's own.
private actor Listener: ShowRepository {
    private(set) var calls: [String] = []

    private func note(_ call: String) { calls.append("\(call) \(CatalogRequestOwner.scopeID ?? "nobody")") }

    @MainActor private static func show(_ id: Int) -> Show {
        Show(id: id, name: "Show", posterPath: nil, overview: "", genres: [], status: nil, lastAirDate: nil,
             nextEpisodeAirDate: nil, airedEpisodeCount: nil)
    }

    func trendingShows() async throws -> [Show] { note("trending"); return [] }
    func popularShows() async throws -> [Show] { note("popular"); return [] }
    func searchShows(query _: String) async throws -> [Show] { note("search"); return [] }
    func showDetail(showID: Int) async throws -> Show { note("detail"); return await Self.show(showID) }
    func refreshShowDetail(showID: Int) async throws -> ShowDetailRefresh {
        note("refresh")
        return ShowDetailRefresh(show: await Self.show(showID), fallbackError: URLError(.timedOut))
    }
    func watchProviders(showID _: Int) async throws -> [WatchProvider] { note("providers"); return [] }
    func watchAvailability(showID _: Int) async throws -> WatchAvailability {
        note("availability")
        return .regional(country: "GB", providers: [], link: nil)
    }
    func seasonEpisodes(showID _: Int, seasonNumber _: Int) async throws -> [ShowEpisode] { note("season"); return [] }
    func seasonEpisodes(showID _: Int, seasonNumbers _: [Int]) async -> [Int: [ShowEpisode]] { note("seasons"); return [:] }
    func seasonEpisodesUnlessRefused(showID _: Int, seasonNumbers _: [Int]) async throws -> [Int: [ShowEpisode]] {
        note("seasonsUnlessRefused")
        return [:]
    }
    func clearCache() async {}
}

/// Keeps the saved copies of shows in a folder of the test's own.
private final class OwnCaches: FileManager, @unchecked Sendable {
    let directory: URL

    init(directory: URL) {
        self.directory = directory
        super.init()
    }

    override func urls(for _: FileManager.SearchPathDirectory, in _: FileManager.SearchPathDomainMask) -> [URL] { [directory] }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
final class CatalogRequestOwnerTests {
    private let directory: URL
    private let container: ModelContainer
    private let libraryStore: LibraryStore
    private let server = Server()

    init() throws {
        directory = .temporaryDirectory.appendingPathComponent("RequestOwner-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        container = try ModelContainer(for: TrackedShowEntity.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        libraryStore = LibraryStore(context: container.mainContext)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Library

    @Test("A Library request that waits for its tokens while the account changes isn't sent as the next person", arguments: [
        (alice, bob, true), (alice, guest, true), (guest, alice, true), (alice, bob, false)
    ])
    func libraryWaitsForTokens(old: String, new: String, hasHeardOfIt: Bool) async throws {
        let tokens = Tokens(owner: old)
        let coordinator = coordinator(tokens)
        tokens.isHolding = true
        open(coordinator, as: old, saving: 1)
        try await waitUntil("the Library to ask for tokens") { !tokens.waiting.isEmpty }

        tokens.owner = new
        if hasHeardOfIt { signIn(coordinator, as: new) }
        tokens.letGo()
        await settle()
        #expect(server.requests.isEmpty)
    }

    @Test("A Library request refused with a 401 isn't sent again as the next person", arguments: [
        (alice, bob, true), (alice, guest, true), (guest, alice, true), (alice, bob, false)
    ])
    func libraryRetry(old: String, new: String, hasHeardOfIt: Bool) async throws {
        let tokens = Tokens(owner: old)
        let coordinator = coordinator(tokens)
        server.status = { [weak self] number in
            guard number == 1 else { return 200 }
            tokens.owner = new
            if hasHeardOfIt { self?.signIn(coordinator, as: new) }
            return 401
        }
        open(coordinator, as: old, saving: 1)
        try await waitUntil("the refusal") { tokens.refreshes == 1 }
        await settle()
        #expect(server.requests == [.init(showID: 1, sender: old)])
    }

    @Test("Without a change of account, a Library request refused with a 401 is sent again", arguments: [alice, guest])
    func libraryRetryOfTheSamePerson(person: String) async throws {
        let coordinator = coordinator(Tokens(owner: person))
        server.status = { $0 == 1 ? 401 : 200 }
        open(coordinator, as: person, saving: 1)
        try await waitUntil("the show") { coordinator.savedShowGenres() == [[80]] }
        #expect(server.requests == [.init(showID: 1, sender: person), .init(showID: 1, sender: person)])
    }

    @Test("The next person's request for the same show doesn't share the fate of the old one", arguments: [
        (guest, alice), (alice, bob), (alice, guest)
    ])
    func sameShowForTheNextPerson(old: String, new: String) async throws {
        libraryStore.setActiveScope(new)
        save(1)
        let tokens = Tokens(owner: old)
        let coordinator = coordinator(tokens)
        tokens.isHolding = true
        open(coordinator, as: old, saving: 1)
        try await waitUntil("the Library to ask for tokens") { !tokens.waiting.isEmpty }

        tokens.owner = new
        signIn(coordinator, as: new)
        try await waitUntil("the next person's request") { tokens.waiting.count == 2 }
        tokens.letGo()
        try await waitUntil("their show") { coordinator.savedShowGenres() == [[80]] }
        #expect(server.requests == [.init(showID: 1, sender: new)])
    }

    @Test("The next person doesn't get a sign-in that was being renewed for the old one")
    func renewalForTheOldPerson() async throws {
        let tokens = Tokens(owner: alice)
        tokens.answersForAsker = true
        let coordinator = coordinator(tokens)
        server.status = { number in
            guard number == 1 else { return 200 }
            tokens.isHolding = true
            return 401
        }
        open(coordinator, as: alice, saving: 1)
        try await waitUntil("the renewal") { tokens.refreshes == 1 && !tokens.waiting.isEmpty }

        tokens.owner = bob
        signIn(coordinator, as: bob)
        save(2)
        await settle()
        tokens.letGo()
        try await waitUntil("Bob's show") { coordinator.savedShowGenres() == [[80]] }
        #expect(server.requests.filter { $0.showID == 2 } == [.init(showID: 2, sender: bob)])
        #expect(!server.requests.contains(.init(showID: 1, sender: bob)))
    }

    // MARK: - Show Detail

    @Test("What a show page still has to ask for isn't sent as the next person, a retry after a 401 included",
          arguments: [(alice, bob), (alice, guest), (guest, alice)])
    func showPage(old: String, new: String) async throws {
        let tokens = Tokens(owner: old)
        let repository = PersonalShowRepository(base: repository(tokens), scopeID: old)
        let page = ShowDetailViewModel(seedShow: show(1))
        server.status = { number in
            guard number == 1 else { return 200 }
            tokens.owner = new
            return 401
        }
        await page.load(using: repository)
        #expect(page.detailLookupFailed)
        await page.loadWatchAvailability(using: repository)
        #expect(page.providerLookupFailed)
        await page.selectSeason(1, using: repository)
        #expect(page.failedSeasons == [1])
        #expect(server.requests == [.init(showID: 1, sender: old)])

        // For the person who is there now, the same page works.
        await page.load(using: PersonalShowRepository(base: repository.base, scopeID: new), force: true)
        #expect(!page.detailLookupFailed)
        #expect(server.requests.last == .init(showID: 1, sender: new))
    }

    @Test("The next person's season and services for the same show aren't dropped with the old ones", arguments: [true, false])
    func samePageForTheNextPerson(isSeason: Bool) async throws {
        let tokens = Tokens(owner: guest)
        let shared = repository(tokens)
        func ask(_ scopeID: String) -> Task<Void, any Error> {
            let repository = PersonalShowRepository(base: shared, scopeID: scopeID)
            return Task {
                if isSeason {
                    _ = try await repository.seasonEpisodes(showID: 1, seasonNumber: 1)
                } else {
                    _ = try await repository.watchAvailability(showID: 1)
                }
            }
        }
        tokens.isHolding = true
        let old = ask(guest)
        try await waitUntil("the guest's request") { tokens.waiting.count == 1 }
        tokens.owner = alice
        let new = ask(alice)
        try await waitUntil("Alice's request") { tokens.waiting.count == 2 }
        tokens.letGo()

        await #expect(throws: CancellationError.self) { try await old.value }
        try await new.value
        #expect(server.requests == [.init(showID: 1, sender: alice)])
    }

    @Test("The app's repository belongs to whoever is using the app")
    func repositoryOfTheApp() async throws {
        let defaults = try #require(UserDefaults(suiteName: directory.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: directory.lastPathComponent) }
        let session = SessionManager(defaults: defaults, authAdapter: FakeAuthAdapter())
        let app = AppContainer(sessionManager: session)
        var owner: String? { (app.showRepository as? PersonalShowRepository)?.scopeID }
        session.enterGuestLocal()
        #expect(owner == guest)

        try await session.signIn(email: "alice@example.com", password: "a long password")
        try await waitUntil("the account") { session.authState != .guestLocal }
        #expect(owner == session.authState.libraryScopeIdentifier)
        #expect(owner != guest)
    }

    @Test("A person's repository passes everything on, and says whose it is")
    func passesEverythingOn() async throws {
        let base = Listener()
        let repository = PersonalShowRepository(base: base, scopeID: alice)
        _ = try await repository.trendingShows()
        _ = try await repository.popularShows()
        _ = try await repository.searchShows(query: "a")
        _ = try await repository.showDetail(showID: 1)
        #expect(try await !repository.refreshShowDetail(showID: 1).isFetched)
        _ = try await repository.watchProviders(showID: 1)
        #expect(try await repository.watchAvailability(showID: 1) == .regional(country: "GB", providers: [], link: nil))
        _ = try await repository.seasonEpisodes(showID: 1, seasonNumber: 1)
        _ = await repository.seasonEpisodes(showID: 1, seasonNumbers: [1])
        _ = try await repository.seasonEpisodesUnlessRefused(showID: 1, seasonNumbers: [1])
        #expect(await base.calls == [
            "trending", "popular", "search", "detail", "refresh", "providers", "availability", "season", "seasons", "seasonsUnlessRefused"
        ].map { "\($0) \(alice)" })
        #expect(CatalogRequestOwner.scopeID == nil)
    }

    // MARK: - Search

    @Test("A search isn't sent as the next person, neither once its tokens arrive nor again after a 401. Searching again works",
          arguments: [(alice, bob), (alice, guest), (guest, alice)], [false, true])
    func searchForTheOldPerson(people: (String, String), isRetry: Bool) async throws {
        let (old, new) = people
        let tokens = Tokens(owner: old), desk = Desk(), screen = SearchViewModel()
        let shared = searchCatalog(tokens, desk)
        if isRetry {
            desk.status = { number in
                guard number == 1 else { return 200 }
                tokens.owner = new
                return 401
            }
        }
        tokens.isHolding = !isRetry
        search("dark", on: screen, in: PersonalSearchCatalog(base: shared, scopeID: old))
        if !isRetry {
            try await waitUntil("the search to ask for tokens") { !tokens.waiting.isEmpty }
            tokens.owner = new
            tokens.letGo()
        }
        await screen.pendingSearch?.value
        let sent: [Desk.Request] = isRetry ? [.init(content: "dark", sender: old)] : []
        #expect(desk.requests == sent)

        search("dark", on: screen, in: PersonalSearchCatalog(base: shared, scopeID: new))
        await screen.pendingSearch?.value
        #expect(desk.requests == sent + [.init(content: "dark", sender: new)])
        #expect(screen.displayedResults.map(\.id) == [7])
    }

    @Test("The next person can search for the same text while the old search is still waiting")
    func sameSearchForTheNextPerson() async throws {
        let tokens = Tokens(owner: guest), desk = Desk(), screen = SearchViewModel()
        let shared = searchCatalog(tokens, desk)
        tokens.isHolding = true
        search("dark", on: screen, in: PersonalSearchCatalog(base: shared, scopeID: guest))
        try await waitUntil("the guest's search") { tokens.waiting.count == 1 }
        // Pressing Search again changes nothing for the same person.
        search("dark", on: screen, in: PersonalSearchCatalog(base: shared, scopeID: guest))
        await settle()
        #expect(tokens.waiting.count == 1)

        tokens.owner = alice
        search("dark", on: screen, in: PersonalSearchCatalog(base: shared, scopeID: alice))
        try await waitUntil("Alice's search") { tokens.waiting.count == 2 }
        tokens.letGo()
        await screen.pendingSearch?.value
        #expect(desk.requests == [.init(content: "dark", sender: alice)])
        #expect(screen.displayedResults.map(\.id) == [7])
    }

    @Test("After a search that wasn't sent, Search neither waits nor says that nothing was found", arguments: [true, false])
    func screenAfterADroppedSearch(hasEarlierResults: Bool) async throws {
        let tokens = Tokens(owner: alice), desk = Desk(), screen = SearchViewModel()
        let catalog = PersonalSearchCatalog(base: searchCatalog(tokens, desk), scopeID: alice)
        if hasEarlierResults {
            search("da", on: screen, in: catalog)
            await screen.pendingSearch?.value
        }
        tokens.owner = bob
        search("dark", on: screen, in: catalog)
        #expect(screen.isSearching)
        await screen.pendingSearch?.value

        #expect(!desk.requests.contains { $0.content == "dark" })
        #expect(!screen.isSearching)
        #expect(screen.pendingSearch == nil)
        #expect(!screen.shouldShowNoResultsState)
        #expect(screen.notice == nil)
        #expect(screen.displayedResults.map(\.id) == (hasEarlierResults ? [7] : []))
        #expect(screen.resultsQuery == (hasEarlierResults ? "da" : nil))
    }

    @Test("Without a change of account, a search refused with a 401 is sent again", arguments: [alice, guest])
    func searchRetryOfTheSamePerson(person: String) async throws {
        let desk = Desk(), screen = SearchViewModel()
        desk.status = { $0 == 1 ? 401 : 200 }
        search("dark", on: screen, in: PersonalSearchCatalog(base: searchCatalog(Tokens(owner: person), desk), scopeID: person))
        await screen.pendingSearch?.value
        #expect(desk.requests == [.init(content: "dark", sender: person), .init(content: "dark", sender: person)])
        #expect(screen.displayedResults.map(\.id) == [7])
    }

    @Test("The app's Search belongs to whoever is using the app when they type, not when the pause after it ends")
    func searchOfTheApp() async throws {
        let defaults = try #require(UserDefaults(suiteName: directory.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: directory.lastPathComponent) }
        let auth = FakeAuthAdapter(), tokens = Tokens(owner: guest), desk = Desk(), sleeper = ManualSleeper()
        let session = SessionManager(defaults: defaults, authAdapter: auth)
        let app = AppContainer(sessionManager: session, searchCatalog: searchCatalog(tokens, desk))
        let screen = SearchViewModel(sleeper: sleeper.sleep)
        session.enterGuestLocal()
        search("dark", on: screen, in: app.searchCatalogRepository, trigger: .typing)
        await sleeper.waitForRequests(1)

        auth.signInUID = alice
        try await session.signIn(email: "alice@example.com", password: "a long password")
        try await waitUntil("the account") { session.authState.libraryScopeIdentifier == alice }
        tokens.owner = alice
        await sleeper.releaseAll()
        await screen.pendingSearch?.value
        #expect(desk.requests.isEmpty)

        search("dark", on: screen, in: app.searchCatalogRepository)
        await screen.pendingSearch?.value
        #expect(desk.requests == [.init(content: "dark", sender: alice)])
    }

    @Test("A request made while a sign-in is being renewed for the same person, or that doesn't say whose it is, shares it",
          arguments: [alice, nil])
    func sharedRenewal(scopeID: String?) async throws {
        let tokens = Tokens(owner: alice)
        let credentials = CatalogRequestCredentials(provider: tokens)
        tokens.isHoldingRenewals = true
        let renewal = Task {
            try await CatalogRequestOwner.$scopeID.withValue(alice) {
                try await credentials.refreshed(after: credentials.current())
            }
        }
        try await waitUntil("the renewal") { !tokens.waiting.isEmpty }
        let next = Task {
            try await CatalogRequestOwner.$scopeID.withValue(scopeID) { try await credentials.current().credentials }
        }
        await settle()
        tokens.letGo()
        let renewed = try #require(try await renewal.value)
        #expect(try await next.value == renewed)
        #expect(tokens.refreshes == 1)
        // Nobody asked for more than the first sign-in and its renewal.
        #expect(tokens.answers == 2)
    }

    // MARK: - Season alerts

    @Test("A list isn't sent as the next person, neither once its tokens arrive nor again after a 401",
          arguments: [(alice, bob), (alice, guest), (guest, alice)], [false, true])
    func listForTheOldPerson(people: (String, String), isRetry: Bool) async throws {
        let (old, new) = people
        let tokens = Tokens(owner: old), desk = Desk()
        if isRetry {
            desk.status = { _ in
                tokens.owner = new
                return 401
            }
        }
        tokens.isHolding = !isRetry
        // The app hasn't heard of the change yet.
        let list = Task { try await alertsClient(tokens, desk).set(registration(1), for: old) { true } }
        if !isRetry {
            try await waitUntil("the list to ask for tokens") { !tokens.waiting.isEmpty }
            tokens.owner = new
            tokens.letGo()
        }
        await #expect(throws: SeasonAlertsError.outdated) { try await list.value }
        #expect(desk.requests == (isRetry ? [.init(content: "1", sender: old)] : []))
    }

    @Test("Without a change of account, a list refused with a 401 is sent again", arguments: [alice, guest])
    func listRetryOfTheSamePerson(person: String) async throws {
        let desk = Desk()
        desk.status = { $0 == 1 ? 401 : 200 }
        try await alertsClient(Tokens(owner: person), desk).set(registration(1), for: person) { true }
        #expect(desk.requests == [.init(content: "1", sender: person), .init(content: "1", sender: person)])
    }

    @Test("The next person's list doesn't wait for a sign-in that is being renewed for the old one")
    func listDuringARenewal() async throws {
        let tokens = Tokens(owner: alice), desk = Desk()
        let credentials = CatalogRequestCredentials(provider: tokens)
        let search = PersonalSearchCatalog(
            base: SearchCatalogRepository(endpoint: endpoint, credentials: credentials) { try await desk.send($0) }, scopeID: alice
        )
        tokens.isHoldingRenewals = true
        desk.status = { $0 == 1 ? 401 : 200 }
        let old = Task { try await search.search(query: "dark") }
        try await waitUntil("the renewal") { !tokens.waiting.isEmpty }

        tokens.owner = bob
        let client = SeasonAlertsClient(endpoint: { endpoint }, credentials: credentials, send: { try await desk.send($0) })
        try await client.set(registration(2), for: bob) { true }
        #expect(tokens.waiting.count == 1)
        tokens.letGo()
        await #expect(throws: CancellationError.self) { try await old.value }
        #expect(desk.requests == [.init(content: "dark", sender: alice), .init(content: "2", sender: bob)])
    }

    @Test("After a list that wasn't sent, the next person's own list goes out")
    func listOfTheNextPerson() async throws {
        let tokens = Tokens(owner: alice), desk = Desk()
        let phone = try SeasonAlertsTestPhone(client: alertsClient(tokens, desk))
        phone.auth.signInUID = alice
        try await phone.signIn("alice")
        phone.save(1)
        await phone.open()
        #expect(desk.requests == [.init(content: "1", sender: alice)])

        tokens.isHolding = true
        phone.save(2)
        await phone.finishUntilHeld()
        try await waitUntil("the list to ask for tokens") { tokens.waiting.count == 1 }
        tokens.owner = bob
        tokens.letGo()
        await phone.finish()
        #expect(desk.requests.count == 1)

        phone.auth.signInUID = bob
        try await phone.signIn("bob")
        phone.save(7)
        await phone.finish()
        let lists = desk.requests.filter { !$0.content.isEmpty }
        #expect(lists == [.init(content: "1", sender: alice), .init(content: "7", sender: bob)])
    }

    // MARK: - Helpers

    private func searchCatalog(_ tokens: Tokens, _ desk: Desk) -> SearchCatalogRepository {
        SearchCatalogRepository(endpoint: endpoint, credentials: CatalogRequestCredentials(provider: tokens)) {
            try await desk.send($0)
        }
    }

    private func search(
        _ text: String, on screen: SearchViewModel, in catalog: (any SearchCatalogServing)?, trigger: SearchTrigger = .submit
    ) {
        screen.query = text
        screen.handleQueryChange(using: Listener(), catalogRepository: catalog, recentSearchStore: NoRecents(), trigger: trigger)
    }

    private func alertsClient(_ tokens: Tokens, _ desk: Desk) -> SeasonAlertsClient {
        SeasonAlertsClient(
            endpoint: { endpoint }, credentials: CatalogRequestCredentials(provider: tokens), send: { try await desk.send($0) }
        )
    }

    private func registration(_ showID: Int) -> SeasonAlertsRegistration {
        SeasonAlertsRegistration(
            deviceKey: "key", replaces: nil, registration: "fcm", timeZone: "Asia/Tokyo", shows: [.init(id: showID, savedAt: .now)]
        )
    }

    private func repository(_ tokens: Tokens) -> TMDBShowRepository {
        TMDBShowRepository(
            client: TMDBClient(apiKey: nil),
            detailSource: CatalogShowDetailClient(
                endpoint: endpoint, region: "US", send: { [server] in try await server.send($0) },
                credentials: CatalogRequestCredentials(provider: tokens)
            ),
            detailCache: ShowDetailCache(fileManager: OwnCaches(directory: directory)),
            regionProvider: FixedRegionProvider(regionCode: "US")
        )
    }

    private func coordinator(_ tokens: Tokens) -> LibraryRefreshCoordinator {
        let coordinator = LibraryRefreshCoordinator(
            viewModel: LibraryViewModel(), libraryStore: libraryStore, repository: repository(tokens),
            persistence: LibraryReadinessStore(directory: directory), isEnabled: true, now: { .now },
            sleep: { try await Task.sleep(nanoseconds: $0) }, pacer: RequestPacer()
        )
        coordinator.isLowPowerMode = { false }
        coordinator.isNetworkConstrained = { false }
        coordinator.isProtectedDataAvailable = { true }
        return coordinator
    }

    private func open(_ coordinator: LibraryRefreshCoordinator, as scopeID: String, saving showID: Int) {
        libraryStore.setActiveScope(scopeID)
        save(showID)
        coordinator.scopeDidChange(to: scopeID)
        coordinator.scenePhaseDidChange(.active)
    }

    private func signIn(_ coordinator: LibraryRefreshCoordinator, as scopeID: String) {
        libraryStore.setActiveScope(scopeID)
        coordinator.scopeDidChange(to: scopeID)
    }

    private func save(_ id: Int) {
        libraryStore.upsert(show: show(id), shelf: .waiting)
    }

    private func show(_ id: Int) -> Show {
        Show(id: id, name: "Show \(id)", posterPath: nil, overview: "", genres: [], status: nil, lastAirDate: nil,
             nextEpisodeAirDate: nil, airedEpisodeCount: nil)
    }

    /// Leaves time for a request that shouldn't be sent.
    private func settle() async {
        try? await Task.sleep(for: .milliseconds(100))
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<1_000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Timed out waiting for \(what)")
        throw CancellationError()
    }
}

import Foundation
import SwiftData
import SwiftUI
import Testing
@testable import bingeable

// The row "Because you saved …": when the app asks for suggestions, what it keeps, and what a visit
// to Discover shows. Everything goes through the coordinator and a real file. Nothing uses the network.

private let alice = "uid-alice", bob = "uid-bob", guest = "guest"
private let hour: TimeInterval = 3_600, day: TimeInterval = 86_400

/// A clock that also wakes whoever sleeps by it.
@MainActor
private final class TestTime {
    private(set) var now: Date
    private var sleepers: [UUID: (wakesAt: Date, continuation: CheckedContinuation<Void, any Error>)] = [:]

    init(_ now: Date) { self.now = now }

    func advance(_ seconds: TimeInterval) {
        now += seconds
        for (id, sleeper) in sleepers where sleeper.wakesAt <= now {
            sleepers[id] = nil
            sleeper.continuation.resume()
        }
    }

    func sleep(_ nanoseconds: UInt64) async throws {
        let id = UUID()
        let wakesAt = now + Double(nanoseconds) / 1_000_000_000
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled { return continuation.resume(throwing: CancellationError()) }
                sleepers[id] = (wakesAt, continuation)
            }
        } onCancel: {
            Task { @MainActor in self.sleepers.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError()) }
        }
    }
}

/// Answers like the server, and can hold an answer back until the test lets it go, even if the
/// request was cancelled meanwhile.
@MainActor
private final class FakeSuggestions: ShowSuggestionsServing {
    struct Request: Equatable {
        let showID: Int
        let scopeID: String
    }

    private(set) var requests: [Request] = []
    var answers: [Int: Result<Data, any Error>] = [:]
    var isHolding = false
    private var held: [CheckedContinuation<Void, Never>] = []

    var showIDs: [Int] { requests.map(\.showID) }

    @MainActor
    func suggestions(
        for showID: Int, scopeID: String, if isCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async throws -> Data {
        guard isCurrent() else { throw CancellationError() }
        requests.append(Request(showID: showID, scopeID: scopeID))
        if isHolding { await withCheckedContinuation { held.append($0) } }
        return try (answers[showID] ?? .success(answer([101, 102, 103, 104]))).get()
    }

    func letGo() {
        isHolding = false
        held.forEach { $0.resume() }
        held = []
    }
}

/// Knows every show, without seasons.
private nonisolated struct AnyShowRepository: ShowRepository {
    func trendingShows() async throws -> [Show] { [] }
    func popularShows() async throws -> [Show] { [] }
    func searchShows(query _: String) async throws -> [Show] { [] }
    func watchProviders(showID _: Int) async throws -> [WatchProvider] { [] }
    func clearCache() async {}
    var isReachable = true

    func showDetail(showID: Int) async throws -> Show {
        guard isReachable else { throw CatalogShowDetailError.offline }
        return await show(showID)
    }
}

@MainActor
private func show(_ id: Int) -> Show {
    Show(id: id, name: "Show \(id)", posterPath: nil, overview: "", genres: [Genre(id: 80, name: "Crime")], status: .ended,
         lastAirDate: nil, nextEpisodeAirDate: nil, airedEpisodeCount: nil)
}

/// An answer in the server's format. The shows in `captioned` have one full season.
private nonisolated func answer(_ ids: [Int], captioned: Set<Int> = [], at date: Date = .now - 60) -> Data {
    let time = date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    let cards = ids.map { id -> [String: Any] in
        var card: [String: Any] = ["showID": id, "name": "Suggestion \(id)"]
        if captioned.contains(id) {
            card["readiness"] = [
                "ruleVersion": 1, "lifecycle": "ended", "verifiedSeasonCount": 1, "fullSeasons": [1],
                "watchThroughSeason": 1, "fullSeries": true, "fullSeasonCount": 1,
                "sourceObservedAt": time, "verifiedAt": time, "expiresAt": NSNull()
            ] as [String: Any]
        }
        return card
    }
    return try! JSONSerialization.data(withJSONObject: [
        "schemaVersion": 1, "publishedAt": time, "stale": false, "cards": cards
    ] as [String: Any])
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
final class NewestSaveSuggestionsTests {
    private let directory: URL
    private let container: ModelContainer
    private let libraryStore: LibraryStore
    private let time: TestTime
    private let server = FakeSuggestions()
    private let hold = RetryAfterHold()
    private let files: LibraryReadinessStore
    private var coordinator: LibraryRefreshCoordinator

    init() throws {
        directory = .temporaryDirectory.appendingPathComponent("Suggestions-\(UUID().uuidString)", isDirectory: true)
        container = try ModelContainer(for: TrackedShowEntity.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        libraryStore = LibraryStore(context: container.mainContext)
        time = TestTime(.now)
        files = LibraryReadinessStore(directory: directory)
        coordinator = Self.makeCoordinator(libraryStore, files, time, server, hold)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    private static func makeCoordinator(
        _ libraryStore: LibraryStore, _ persistence: LibraryReadinessStore, _ time: TestTime,
        _ client: any ShowSuggestionsServing, _ hold: RetryAfterHold, pacer: RequestPacer? = nil, isReachable: Bool = true
    ) -> LibraryRefreshCoordinator {
        let coordinator = LibraryRefreshCoordinator(
            viewModel: LibraryViewModel(now: { time.now }, retryHold: hold), libraryStore: libraryStore,
            repository: AnyShowRepository(isReachable: isReachable), persistence: persistence, isEnabled: true, now: { time.now },
            sleep: { try await time.sleep($0) }, pacer: pacer, suggestionsClient: client
        )
        coordinator.isProtectedDataAvailable = { true }
        return coordinator
    }

    // MARK: - Asking

    @Test("A save is asked about 5 seconds later, and the row waits for the next visit")
    func firstSave() async throws {
        open(as: guest)
        #expect(visit() == nil)
        await settle()
        #expect(server.requests.isEmpty, "Nothing is saved yet")

        save(1)
        await settle()
        time.advance(4.9)
        await settle()
        #expect(server.requests.isEmpty)
        #expect(visit() == nil)
        await settle()
        #expect(server.requests.isEmpty, "Opening Discover doesn't cut the wait short")
        time.advance(0.2)
        try await waitUntil("the request") { server.requests == [.init(showID: 1, scopeID: guest)] }
        try await waitUntil("the answer") { row != nil }

        let row = try #require(visit())
        #expect(row.showID == 1)
        #expect(row.showName == "Show 1")
        #expect(row.cards.map(\.show.id) == [101, 102, 103, 104])
        await settle()
        #expect(server.requests.count == 1)
    }

    @Test("Ten quick saves make one request, about the last one")
    func tenQuickSaves() async throws {
        open(as: guest)
        for id in 1...10 {
            save(id)
            await settle()
            time.advance(1)
        }
        await settle()
        #expect(server.requests.isEmpty)
        time.advance(5)
        try await waitUntil("the request") { !server.requests.isEmpty }
        time.advance(60)
        await settle()
        #expect(server.showIDs == [10])
    }

    @Test("Someone who saved shows before there were suggestions gets the row on the second visit")
    func existingLibrary() async throws {
        save(1)
        open(as: guest)
        #expect(visit() == nil)
        try await waitUntil("the answer") { row != nil }
        #expect(server.showIDs == [1])
        #expect(visit()?.showID == 1)
    }

    @Test("Discover asks again once an answer is a day old, and shows the old one meanwhile")
    func dayOldAnswer() async throws {
        try await openWithAnswer(about: 1)
        time.advance(day - 60)
        #expect(visit() != nil)
        await settle()
        #expect(server.requests.count == 1)

        server.answers[1] = .success(answer([201, 202, 203]))
        time.advance(120)
        #expect(visit()?.cards.map(\.show.id) == [101, 102, 103, 104])
        try await waitUntil("the new answer") { row?.cards.first?.show.id == 201 }
        #expect(server.showIDs == [1, 1])
    }

    @Test("Nothing is asked while the app isn't in use. A wait or a request that leaving it stopped goes on later",
          arguments: [false, true])
    func leavingTheApp(isAsking: Bool) async throws {
        open(as: guest)
        server.isHolding = isAsking
        save(1)
        await settle()
        if isAsking {
            time.advance(5)
            try await waitUntil("the request") { server.requests.count == 1 }
        }
        coordinator.scenePhaseDidChange(.background)
        time.advance(60)
        server.letGo()
        await settle()
        #expect(server.requests.count == (isAsking ? 1 : 0))
        #expect(row == nil, "Its answer isn't used")

        coordinator.scenePhaseDidChange(.active)
        try await waitUntil("the answer") { row != nil }
        #expect(server.requests.count == (isAsking ? 2 : 1))
    }

    @Test("Requests wait their turn with the Library's")
    func pacer() async throws {
        let pacer = RequestPacer(burst: 1, perSecond: 0.1, sleep: { [time] in try await time.sleep($0) })
        try await pacer.acquire()
        coordinator = Self.makeCoordinator(libraryStore, files, time, server, hold, pacer: pacer)
        save(1)
        open(as: guest)
        _ = visit()
        await settle()
        #expect(server.requests.isEmpty)
        time.advance(60)
        try await waitUntil("the request") { server.showIDs == [1] }
    }

    // MARK: - Which show

    @Test("A show saved straight to Finished counts, and moving a show between shelves doesn't")
    func shelves() async throws {
        try await openWithAnswer(about: 1)
        save(2, shelf: .finished)
        await settle()
        time.advance(5)
        try await waitUntil("the request") { server.showIDs == [1, 2] }
        try await waitUntil("the answer") { row?.showID == 2 }

        libraryStore.move(showID: 1, to: .watching)
        await settle()
        time.advance(60)
        #expect(visit()?.showID == 2)
        await settle()
        #expect(server.showIDs == [1, 2])
    }

    @Test("Shows in the library are left out, and with fewer than three left there is no row")
    func libraryShowsAreLeftOut() async throws {
        try await openWithAnswer(about: 1)
        server.answers[102] = .success(answer([101, 102, 103, 104]))
        save(102, shelf: .finished)
        await settle()
        time.advance(5)
        try await waitUntil("the answer") { row?.showID == 102 }
        #expect(visit()?.cards.map(\.show.id) == [101, 103, 104])

        // Older saves, so the row stays about the same show.
        save(103, addedAt: .distantPast)
        await settle()
        #expect(visit() == nil)
        await settle()
        #expect(server.showIDs == [1, 102], "It doesn't go back to an older save")
    }

    @Test("Saving the show again as it was brings the row back without another request")
    func savedAgain() async throws {
        try await openWithAnswer(about: 1)
        let saved = try #require(libraryStore.trackedShow(for: 1))
        libraryStore.remove(showID: 1)
        await settle()
        #expect(row == nil)
        #expect(file(of: guest).suggestions == nil, "What was suggested for a show leaves with it")

        libraryStore.upsert(show: saved.asSeedShow, shelf: saved.shelf, addedAt: saved.addedAt)
        await settle()
        #expect(visit()?.showID == 1)
        #expect(file(of: guest).suggestions?.showID == 1)
        #expect(coordinator.savedShowGenres() == [[80]], "What the Library knows about it is still there too")
        #expect(file(of: guest).entries[1] != nil)
        time.advance(60)
        await settle()
        #expect(server.showIDs == [1])
    }

    @Test("When the newest save is removed, the row is about the one that is the newest now")
    func newestIsRemoved() async throws {
        save(1)
        time.advance(1)
        save(2)
        open(as: guest)
        _ = visit()
        try await waitUntil("the answer") { row?.showID == 2 }

        libraryStore.remove(showID: 2)
        await settle()
        time.advance(5)
        try await waitUntil("the answer") { row?.showID == 1 }
        #expect(visit()?.showID == 1)
        #expect(server.showIDs == [2, 1])
    }

    @Test("An answer about a show that isn't the newest any more is dropped", arguments: [false, true])
    func lateAnswer(hasHeardOfTheSave: Bool) async throws {
        open(as: guest)
        save(1)
        await settle()
        server.isHolding = true
        time.advance(5)
        try await waitUntil("the request") { server.showIDs == [1] }
        save(2)
        if hasHeardOfTheSave { await settle() }
        server.letGo()
        await settle()
        #expect(row == nil)
        time.advance(5)
        try await waitUntil("the answer") { row?.showID == 2 }
        #expect(server.showIDs == [1, 2])
    }

    @Test("A visit keeps its row. Only captions follow a newer answer about the same show")
    func newerAnswerDuringAVisit() async throws {
        try await openWithAnswer(about: 1)
        time.advance(day)
        server.answers[1] = .success(answer([102, 101, 105], captioned: [101]))
        let row = try #require(visit())
        let card = try #require(row.cards.first)
        #expect(card.readinessFact(asOf: .now) == nil)
        try await waitUntil("the new answer") { self.row?.cards.count == 3 }

        #expect(row.cards.map(\.show.id) == [101, 102, 103, 104])
        #expect(coordinator.suggestions.card(101, inRowAbout: 1)?.readinessFact(asOf: .now)?.label == "Full series")
        #expect(coordinator.suggestions.card(102, inRowAbout: 1)?.readinessFact(asOf: .now) == nil)
        #expect(coordinator.suggestions.card(103, inRowAbout: 1) == nil)
        #expect(coordinator.suggestions.card(101, inRowAbout: 2) == nil)
    }

    @Test("A show has the same caption in the row as in Search. One from outside the catalog has none")
    func captions() async throws {
        let data = answer([101, 102, 103], captioned: [101, 102])
        let search = SearchCatalogRepository(endpoint: URL(string: "https://search.test/searchCatalog"), send: { request in
            (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let found = try await search.search(query: "suggestion")
        server.answers[1] = .success(data)
        try await openWithAnswer(about: 1)
        let row = try #require(visit())
        #expect(row.cards.map { $0.readinessFact(asOf: .now) } == found.map { $0.readinessFact(asOf: .now) })
        #expect(row.cards.map { $0.readinessFact(asOf: .now)?.label } == ["Full series", "Full series", nil])
    }

    // MARK: - What the server says

    @Test("No suggestions, or a show TMDB doesn't have, clear the row and aren't asked about again for a day",
          arguments: [Result<Data, any Error>.success(answer([])), .failure(CatalogShowDetailError.notFound)])
    func nothingForTheShow(result: Result<Data, any Error>) async throws {
        try await openWithAnswer(about: 1)
        server.answers[2] = result
        save(2)
        await settle()
        time.advance(5)
        try await waitUntil("the row to go") { row == nil }
        #expect(visit() == nil)
        #expect(file(of: guest).suggestions?.showID == 2)
        time.advance(day - hour)
        #expect(visit() == nil)
        await settle()
        #expect(server.showIDs == [1, 2])

        relaunch(as: guest)
        #expect(visit() == nil)
        await settle()
        #expect(server.showIDs == [1, 2], "Not after a relaunch either")
        time.advance(2 * hour)
        _ = visit()
        try await waitUntil("the next request") { server.showIDs == [1, 2, 2] }
    }

    private struct Refusal: Sendable {
        let result: Result<Data, any Error>
        let wait: TimeInterval

        static let all: [Refusal] = [
            Refusal(CatalogShowDetailError.badRequest, wait: 1_800),
            Refusal(CatalogShowDetailError.unavailable, wait: 1_800),
            Refusal(CatalogShowDetailError.unauthorized, wait: 1_800),
            Refusal(CatalogShowDetailError.rateLimited(retryAfter: 90), wait: 90),
            Refusal(CatalogShowDetailError.rateLimited(retryAfter: nil), wait: 60),
            Refusal(data: Data("{}".utf8)),
            Refusal(data: answer(Array(101...121)))
        ]

        init(_ error: CatalogShowDetailError, wait: TimeInterval) {
            result = .failure(error)
            self.wait = wait
        }

        init(data: Data) {
            result = .success(data)
            wait = 1_800
        }
    }

    @Test("A refusal or an unreadable answer keeps the last row, and the app waits before it asks again", arguments: Refusal.all)
    private func refusal(_ refusal: Refusal) async throws {
        let wait = refusal.wait
        try await openWithAnswer(about: 1)
        server.answers[2] = refusal.result
        save(2)
        await settle()
        time.advance(5)
        try await waitUntil("the request") { server.showIDs == [1, 2] }
        await settle()
        #expect(visit()?.showID == 1)
        #expect(file(of: guest).suggestions?.showID == 1)

        // Neither another visit nor another save gets around it.
        save(3)
        await settle()
        time.advance(wait - 10)
        _ = visit()
        await settle()
        #expect(server.showIDs == [1, 2])
        time.advance(20)
        try await waitUntil("the next request") { server.showIDs == [1, 2, 3] }
        try await waitUntil("its answer") { row?.showID == 3 }
    }

    @Test("Suggestions and the rest of the app wait for the same Retry-After")
    func sharedHold() async throws {
        open(as: guest)
        await settle()
        hold.extend(until: time.now + 100)
        save(1)
        await settle()
        time.advance(90)
        _ = visit()
        await settle()
        #expect(server.requests.isEmpty)
        // Extended while a request waits.
        hold.extend(until: time.now + 60)
        time.advance(20)
        await settle()
        #expect(server.requests.isEmpty)

        server.answers[1] = .failure(CatalogShowDetailError.rateLimited(retryAfter: 300))
        time.advance(60)
        try await waitUntil("the request") { server.requests.count == 1 }
        await settle()
        #expect(hold.isHeld(at: time.now + 299))
        #expect(!hold.isHeld(at: time.now + 301))
    }

    @Test("A wait the server asked for is one wait, without trying in between")
    func oneWait() async throws {
        var waits: [TimeInterval] = []
        let suggestions = suggestionsAlone { [time] in
            waits.append(Double($0) / 1_000_000_000)
            try await time.sleep($0)
        }
        save(1)
        hold.extend(until: time.now + 100)
        #expect(suggestions.startVisit() == nil)
        await settle()
        #expect(waits.map { $0.rounded() } == [100])
        #expect(server.requests.isEmpty)
        time.advance(101)
        try await waitUntil("the request") { server.showIDs == [1] }
    }

    @Test("Offline keeps the last row, also after a relaunch, and the next visit asks again",
          arguments: [CatalogShowDetailError.offline, .network])
    func offline(error: CatalogShowDetailError) async throws {
        try await openWithAnswer(about: 1)
        time.advance(2 * day)
        server.answers[1] = .failure(error)
        #expect(visit()?.showID == 1)
        try await waitUntil("the request") { server.requests.count == 2 }

        relaunch(as: guest)
        #expect(visit()?.cards.map(\.show.id) == [101, 102, 103, 104])
        try await waitUntil("the request") { server.requests.count == 3 }
        await settle()
        _ = visit()
        try await waitUntil("the request") { server.requests.count == 4 }
    }

    // MARK: - The file

    @Test("After 30 days a copy isn't shown, and it leaves the file", arguments: [false, true])
    func monthOldCopy(relaunches: Bool) async throws {
        try await openWithAnswer(about: 1)
        server.answers[1] = .failure(CatalogShowDetailError.offline)
        time.advance(30 * day - 60)
        #expect(visit() != nil)
        await settle()
        time.advance(120)
        if relaunches { relaunch(as: guest) }
        #expect(row == nil)
        #expect(visit() == nil)
        await settle()
        #expect(file(of: guest).suggestions == nil)
        #expect(file(of: guest).entries[1] != nil)
    }

    @Test("An unreadable copy costs only the row, and is asked for again", arguments: [
        #""suggestions":{"showID":1,"fetchedAt":NOW,"answer":"bm90IGpzb24="}"#, #""suggestions":{"showID":"one"}"#,
        #""suggestions":"broken""#, #""suggestions":[1,2]"#, #""suggestions":{"showID":1,"fetchedAt":0,"answer":"?"}"#
    ])
    func corruptCopy(broken: String) async throws {
        try await openWithAnswer(about: 1)
        await settle()
        let url = try fileURL()
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect(json.removeValue(forKey: "suggestions") != nil)
        let rest = String(decoding: try JSONSerialization.data(withJSONObject: json), as: UTF8.self)
        let broken = broken.replacingOccurrences(of: "NOW", with: "\(time.now.timeIntervalSinceReferenceDate)")
        try Data((rest.dropLast() + "," + broken + "}").utf8).write(to: url)

        #expect(file(of: guest).entries[1]?.show.id == 1)
        relaunch(as: guest)
        #expect(coordinator.savedShowGenres() == [[80]], "The Library still knows its shows")
        #expect(visit() == nil)
        try await waitUntil("the answer") { row != nil }
        #expect(server.showIDs == [1, 1])
    }

    @Test("Too large a file loses the suggestions before anything about the Library")
    func largeFile() async throws {
        let entry = LibraryReadinessEntry(show: show(1), completedSeasons: [1], lastCheckedAt: time.now, savedState: .ready, savedRelease: "")
        let entries = Dictionary(uniqueKeysWithValues: (1...50).map { id in
            var entry = entry
            entry.show = show(id)
            return (id, entry)
        })
        func save(bytes: Int) -> LibraryReadinessSnapshot {
            files.save(LibraryReadinessSnapshot(
                version: LibraryReadinessSnapshot.currentVersion, scopeKey: guest, entries: entries,
                suggestions: SavedSuggestions(showID: 1, fetchedAt: time.now, answer: Data(count: bytes))
            ), scopeID: guest)
            return file(of: guest)
        }
        #expect(save(bytes: 1_000).suggestions?.answer?.count == 1_000)
        #expect(save(bytes: LibraryReadinessStore.maxFileSize).suggestions == nil)
        #expect(save(bytes: LibraryReadinessStore.maxFileSize).entries.count == 50)
    }

    @Test("A change of the suggestions keeps what is known about shows the library is missing for now", arguments: [false, true])
    func incompleteLibrary(isNewAnswer: Bool) async throws {
        try await openWithAnswer(about: 1)
        // As while the library's file can't be opened: the person's other shows aren't there.
        let missing = LibraryReadinessEntry(show: show(7), completedSeasons: [1], lastCheckedAt: time.now, savedState: .ready, savedRelease: "")
        var saved = file(of: guest)
        saved.entries[7] = missing
        coordinator.scenePhaseDidChange(.background)
        files.save(saved, scopeID: guest)
        // Refreshing the Library cleans up its file, so that mustn't happen here.
        relaunch(as: guest, showsAreReachable: false)
        if isNewAnswer {
            time.advance(day)
            _ = visit()
            try await waitUntil("the request") { server.requests.count == 2 }
        } else {
            server.answers[1] = .failure(CatalogShowDetailError.offline)
            time.advance(30 * day)
            #expect(visit() == nil)
        }
        await settle()
        #expect((file(of: guest).suggestions == nil) == !isNewAnswer)
        #expect(file(of: guest).entries[7]?.show.id == 7)
    }

    // MARK: - Someone else

    @Test("One person's refused request doesn't make the next one wait")
    func refusalLeavesWithThePerson() async throws {
        libraryStore.setActiveScope(bob)
        save(2)
        open(as: alice)
        server.answers[1] = .failure(CatalogShowDetailError.unauthorized)
        save(1)
        await settle()
        time.advance(5)
        try await waitUntil("the request") { server.showIDs == [1] }
        await settle()
        signIn(as: bob)
        _ = visit()
        try await waitUntil("their request") { server.requests.last == .init(showID: 2, scopeID: bob) }
    }

    @Test("A visit's row is only for the person whose visit it is")
    func visitOfSomeoneElse() async throws {
        try await openWithAnswer(about: 1, as: alice)
        var visits = DiscoverVisits()
        visits.start(for: alice, genres: PersonalGenres(), suggestions: visit())
        #expect(visits.current.suggestions(for: alice)?.showID == 1)
        #expect(visits.current.suggestions(for: bob) == nil)
        #expect(visits.current.suggestions(for: guest) == nil)
    }

    @Test("When the account changes during the wait, nothing is sent about the old one's shows", arguments: [
        (alice, bob), (alice, guest), (guest, alice)
    ])
    func accountChangesDuringTheWait(from old: String, to new: String) async throws {
        open(as: old)
        save(1)
        await settle()
        time.advance(3)
        signIn(as: new)
        time.advance(60)
        #expect(visit() == nil)
        await settle()
        #expect(server.requests.isEmpty)
    }

    @Test("When the account changes during a request, its answer is dropped", arguments: [
        (alice, bob), (alice, guest), (guest, alice)
    ])
    func accountChangesDuringTheRequest(from old: String, to new: String) async throws {
        // The next person saved the same show, so only whose it is tells the answers apart.
        libraryStore.setActiveScope(new)
        save(1)
        open(as: old)
        save(1)
        await settle()
        server.isHolding = true
        time.advance(5)
        try await waitUntil("the request") { server.requests == [.init(showID: 1, scopeID: old)] }
        signIn(as: new)
        server.letGo()
        await settle()
        #expect(row == nil)
        #expect(file(of: new).suggestions == nil)
        #expect(file(of: old).suggestions == nil)

        _ = visit()
        try await waitUntil("their own request") { server.requests.last == .init(showID: 1, scopeID: new) }
        #expect(server.requests.count == 2)
    }

    @Test("The old row goes at once when the account changes, and its file too. A guest's is still there later",
          arguments: [(alice, bob), (alice, guest), (guest, alice)])
    func rowLeavesWithThePerson(old: String, new: String) async throws {
        libraryStore.setActiveScope(new)
        save(1)
        try await openWithAnswer(about: 1, as: old)
        await settle()
        #expect(file(of: old).suggestions?.showID == 1)

        libraryStore.setActiveScope(new)
        #expect(visit() == nil, "Also in the moment before the coordinator is told")
        await settle()
        #expect(server.requests.count == 1)
        coordinator.scopeDidChange(to: new)
        #expect(row == nil)
        #expect(coordinator.suggestions.card(101, inRowAbout: 1) == nil)
        #expect(file(of: old).suggestions?.showID == (old == guest ? 1 : nil))
        #expect(file(of: new).suggestions == nil)

        signIn(as: old)
        #expect(row?.showID == (old == guest ? 1 : nil))
    }

    @Test("An answer is dropped even before word of a newer save or another account gets around", arguments: [false, true])
    func answerBeforeTheNews(isNewAccount: Bool) async throws {
        let suggestions = suggestionsAlone { [time] in try await time.sleep($0) }
        save(1)
        server.isHolding = true
        _ = suggestions.startVisit()
        try await waitUntil("the request") { server.showIDs == [1] }
        // Nobody tells `suggestions`.
        if isNewAccount { libraryStore.setActiveScope(bob) }
        time.advance(1)
        save(isNewAccount ? 1 : 2)
        server.letGo()
        await settle()
        #expect(suggestions.card(101, inRowAbout: 1) == nil)
        #expect(suggestions.toKeep == nil)
    }

    @Test("When someone else signs in while a refused request is renewed, it isn't sent again",
          arguments: [(true, false), (true, true), (false, true)])
    func accountChangesDuringTheRetry(tokensAreNew: Bool, hasHeardOfIt: Bool) async throws {
        let tokens = SwitchingTokens()
        let network = Network { [weak self] number in
            guard number == 1 else { return 200 }
            if tokensAreNew { tokens.owner = bob }
            if hasHeardOfIt { self?.signIn(as: bob) }
            return 401
        }
        let client = ShowSuggestionsClient(
            endpoint: URL(string: "https://suggestions.test/showDetail"),
            credentials: CatalogRequestCredentials(provider: tokens), send: { try await network.send($0) }
        )
        coordinator = Self.makeCoordinator(libraryStore, files, time, client, hold)
        open(as: alice)
        save(1)
        await settle()
        time.advance(5)
        try await waitUntil("the refusal") { tokens.refreshes == 1 }
        await settle()
        #expect(network.senders == [alice])
        #expect(row == nil)
    }

    // MARK: - Helpers

    private func visit() -> DiscoverSuggestions? { coordinator.suggestions.startVisit() }

    /// What the next visit would show. Asks for nothing.
    private var row: DiscoverSuggestions? { coordinator.suggestions.row }

    private func open(as scopeID: String) {
        libraryStore.setActiveScope(scopeID)
        coordinator.scopeDidChange(to: scopeID)
        coordinator.scenePhaseDidChange(.active)
    }

    /// Without the coordinator, which would tell it about changes. The guest is using the app.
    private func suggestionsAlone(sleep: @escaping @MainActor (UInt64) async throws -> Void) -> NewestSaveSuggestions {
        libraryStore.setActiveScope(guest)
        let suggestions = NewestSaveSuggestions(
            client: server, libraryStore: libraryStore, pacer: nil, hold: hold, now: { [time] in time.now },
            sleep: { try await sleep($0) }
        )
        suggestions.personDidChange(to: guest, saved: nil)
        suggestions.appDidBecomeActive()
        return suggestions
    }

    private func signIn(as scopeID: String) {
        libraryStore.setActiveScope(scopeID)
        coordinator.scopeDidChange(to: scopeID)
    }

    /// Without `showsAreReachable`, only suggestions get an answer.
    private func relaunch(as scopeID: String, showsAreReachable: Bool = true) {
        coordinator.scenePhaseDidChange(.background)
        files.flushForTesting()
        coordinator = Self.makeCoordinator(libraryStore, files, time, server, hold, isReachable: showsAreReachable)
        open(as: scopeID)
    }

    /// The app is open and has an answer about its newest save.
    private func openWithAnswer(about id: Int, as scopeID: String = guest) async throws {
        open(as: scopeID)
        save(id)
        await settle()
        time.advance(5)
        try await waitUntil("the answer") { row?.showID == id }
        await settle()
    }

    private func save(_ id: Int, shelf: LibraryShelf = .waiting, addedAt: Date? = nil) {
        libraryStore.upsert(show: show(id), shelf: shelf, addedAt: addedAt ?? time.now)
    }

    /// Leaves time for everything that doesn't wait for the clock.
    private func settle() async {
        try? await Task.sleep(for: .milliseconds(60))
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<1_000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Timed out waiting for \(what)")
        throw CancellationError()
    }

    private func file(of scopeID: String) -> LibraryReadinessSnapshot {
        files.flushForTesting()
        return files.load(scopeID: scopeID)
    }

    private func fileURL() throws -> URL {
        try #require(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
    }
}

/// Hands out sign-ins of whoever is signed in now.
@MainActor
private final class SwitchingTokens: CatalogCredentialProviding {
    var owner = alice
    private(set) var refreshes = 0

    @MainActor
    func credentials(forceRefresh: Bool) async throws -> CatalogCredentials {
        if forceRefresh { refreshes += 1 }
        return CatalogCredentials(idToken: idToken(of: owner, number: refreshes), appCheckToken: "check")
    }
}

/// Counts requests and notes whose they are.
@MainActor
private final class Network {
    private(set) var requests: [URLRequest] = []
    private let status: (Int) -> Int

    init(status: @escaping (Int) -> Int) { self.status = status }

    var senders: [String?] {
        requests.map { request in
            [alice, bob, "anonymous-1"].first { owner in
                request.value(forHTTPHeaderField: "Authorization")?.contains(payload(owner)) == true
            }
        }
    }

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let status = status(requests.count)
        return (answer([101, 102, 103]), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Retry-After": "7"])!)
    }
}

/// The middle part of an ID token, in the characters tokens use.
private nonisolated func payload(_ uid: String, isAnonymous: Bool = false) -> String {
    let provider = isAnonymous || uid.hasPrefix("anonymous") ? "anonymous" : "password"
    // The question marks and tildes come out as "/" and "+" in plain base 64.
    return Data(#"{"sub":"\#(uid)","note":"???~~~>>>","firebase":{"sign_in_provider":"\#(provider)"}}"#.utf8).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}

private nonisolated func idToken(of uid: String, number: Int = 0, isAnonymous: Bool = false) -> String {
    "header\(number).\(payload(uid, isAnonymous: isAnonymous)).signature"
}

@MainActor
struct ShowSuggestionsClientTests {
    private func client(_ network: Network, token: String?) -> ShowSuggestionsClient {
        struct Fixed: CatalogCredentialProviding {
            let token: String?
            func credentials(forceRefresh _: Bool) async throws -> CatalogCredentials {
                CatalogCredentials(idToken: token, appCheckToken: "check")
            }
        }
        return ShowSuggestionsClient(
            endpoint: URL(string: "https://suggestions.test/showDetail"),
            credentials: CatalogRequestCredentials(provider: Fixed(token: token)), send: { try await network.send($0) }
        )
    }

    @Test("A request says which show it is about and in which language, and nothing else")
    func body() async throws {
        let network = Network { _ in 200 }
        let data = try await client(network, token: idToken(of: alice)).suggestions(for: 95_480, scopeID: alice, if: { true })
        #expect(try DiscoverCatalogPage.decode(data).cards.map(\.show.id) == [101, 102, 103])
        let request = try #require(network.requests.first)
        let body = try #require(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? NSDictionary)
        #expect(body == ["kind": "recommendations", "showID": 95_480, "language": "en-US"])
        #expect(request.url?.absoluteString == "https://suggestions.test/showDetail")
        #expect(network.requests.count == 1)
    }

    @Test("Only the person who saved the show sends the request", arguments: [
        (alice, idToken(of: alice), true), (alice, nil, true), (alice, idToken(of: bob), false),
        (alice, idToken(of: "anonymous-1"), false), (guest, idToken(of: "anonymous-1"), true), (guest, nil, true),
        (guest, idToken(of: alice), false), (alice, "unreadable", false), (alice, "a.b.c", false),
        (alice, idToken(of: alice, isAnonymous: true), false)
    ] as [(String, String?, Bool)])
    func sender(scopeID: String, token: String?, isSent: Bool) async throws {
        let network = Network { _ in 200 }
        let client = client(network, token: token)
        if isSent {
            _ = try await client.suggestions(for: 1, scopeID: scopeID, if: { true })
        } else {
            await #expect(throws: CancellationError.self) {
                try await client.suggestions(for: 1, scopeID: scopeID, if: { true })
            }
        }
        #expect(network.requests.count == (isSent ? 1 : 0))
    }

    @Test("Nothing leaves once the request is out of date")
    func outOfDate() async {
        let network = Network { _ in 200 }
        await #expect(throws: CancellationError.self) {
            try await client(network, token: idToken(of: alice)).suggestions(for: 1, scopeID: alice, if: { false })
        }
        #expect(network.requests.isEmpty)
    }

    @Test("A Retry-After counts for a day at most", arguments: [("90", 90), ("86400", 86_400), ("9223372036854775807", 86_400)])
    func longRetryAfter(header: String, seconds: TimeInterval) {
        #expect(CatalogShowDetailError.retryAfterSeconds(header) == seconds)
    }

    @Test("Each status has its meaning", arguments: [
        (400, CatalogShowDetailError.badRequest), (401, .unauthorized), (404, .notFound), (429, .rateLimited(retryAfter: 7)),
        (500, .unavailable), (503, .unavailable), (302, .invalidResponse)
    ])
    func statuses(status: Int, error: CatalogShowDetailError) async {
        let network = Network { _ in status }
        await #expect(throws: error) {
            try await client(network, token: nil).suggestions(for: 1, scopeID: guest, if: { true })
        }
    }
}

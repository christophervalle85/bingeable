import Foundation
import Observation

/// What the server last said about one show, as it is kept on the device.
struct SavedSuggestions: Codable, Equatable, Sendable {
    let showID: Int
    let fetchedAt: Date
    /// Its answer, unread. Nil if it doesn't know the show (404).
    let answer: Data?
}

/// The row "Because you saved …" during one visit to Discover.
struct DiscoverSuggestions: Equatable {
    /// With fewer there is no row.
    static let fewestCards = 3

    let showID: Int
    let showName: String
    let cards: [DiscoverCatalogCard]

    /// The same row, whatever the captions say.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.showID == rhs.showID && lhs.showName == rhs.showName && lhs.cards.map(\.show.id) == rhs.cards.map(\.show.id)
    }
}

/// Suggestions based on the show saved last, for whoever is using the app. Asks for them shortly
/// after a save, and when Discover opens if they are old. `LibraryRefreshCoordinator` keeps them in
/// the person's file.
@MainActor @Observable final class NewestSaveSuggestions {
    /// Several shows saved in a row are one request, about the last.
    static let waitAfterSave: TimeInterval = 5
    static let refreshAge: TimeInterval = 24 * 3_600
    static let longestKept: TimeInterval = 30 * 24 * 3_600
    /// After the server refused without saying for how long.
    static let waitAfterRefusal: TimeInterval = LibraryRefreshCoordinator.minimumPassGap
    static let mostCards = 20

    /// The last answer. It stays here when its show leaves the library, in case it is saved again, but not in the file.
    private var saved: SavedSuggestions?
    private var cards: [DiscoverCatalogCard] = []

    /// Called when `toKeep` has changed.
    @ObservationIgnored var onChange: () -> Void = {}

    private struct Save: Equatable {
        let showID: Int
        let addedAt: Date
    }

    @ObservationIgnored private let client: (any ShowSuggestionsServing)?
    @ObservationIgnored private let libraryStore: LibraryStore
    @ObservationIgnored private let pacer: RequestPacer?
    @ObservationIgnored private let hold: RetryAfterHold
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let sleep: @Sendable (UInt64) async throws -> Void

    @ObservationIgnored private var scopeID: String?
    @ObservationIgnored private var lastSave: Save?
    @ObservationIgnored private var wasKept = false
    @ObservationIgnored private var isActive = false
    /// A request that was due while the app wasn't active, or that leaving the app stopped.
    @ObservationIgnored private var isWaitingForApp = false
    /// Waiting to ask, or asking.
    @ObservationIgnored private var request: Task<Void, Never>?
    /// The server refused this person's request.
    @ObservationIgnored private var refusedUntil: Date?

    /// Without a client it never asks.
    init(
        client: (any ShowSuggestionsServing)?, libraryStore: LibraryStore, pacer: RequestPacer?, hold: RetryAfterHold,
        now: @escaping () -> Date, sleep: @escaping @Sendable (UInt64) async throws -> Void
    ) {
        self.client = client
        self.libraryStore = libraryStore
        self.pacer = pacer
        self.hold = hold
        self.now = now
        self.sleep = sleep
    }

    deinit {
        request?.cancel()
    }

    /// What goes in the person's file.
    var toKeep: SavedSuggestions? {
        guard let saved, age(of: saved) < Self.longestKept, libraryStore.trackedShow(for: saved.showID) != nil else { return nil }
        return saved
    }

    /// Someone else is using the app now, or it was just opened. `saved` is what their file has.
    func personDidChange(to scopeID: String, saved: SavedSuggestions?) {
        stopRequest()
        isWaitingForApp = false
        refusedUntil = nil
        self.scopeID = scopeID
        // One that can't be read is as good as none.
        if let answer = saved?.answer {
            let read = Self.read(answer)
            self.saved = read == nil ? nil : saved
            cards = read ?? []
        } else {
            self.saved = saved
            cards = []
        }
        lastSave = newestSave()
        wasKept = toKeep != nil
    }

    func libraryDidChange() {
        // Someone else's library, if `personDidChange` is still to come.
        guard scopeID == libraryStore.activeScopeID else { return }
        if wasKept != (toKeep != nil) {
            wasKept.toggle()
            onChange()
        }
        let newest = newestSave()
        guard newest != lastSave else { return }
        lastSave = newest
        ask(after: Self.waitAfterSave)
    }

    /// The row for the visit that starts now. It stays as it is until the next one, so an answer that
    /// comes later has to wait.
    func startVisit() -> DiscoverSuggestions? {
        guard scopeID == libraryStore.activeScopeID else { return nil }
        if let saved, age(of: saved) >= Self.longestKept {
            self.saved = nil
            cards = []
            wasKept = false
            onChange()
        }
        // Not sooner than planned if there was a save just now.
        if request == nil { ask(after: 0) }
        return row
    }

    /// The latest card for a show in the row about `showID`. Its caption can be newer than the row's.
    func card(_ id: Int, inRowAbout showID: Int) -> DiscoverCatalogCard? {
        saved?.showID == showID ? cards.first { $0.show.id == id } : nil
    }

    func appDidBecomeActive() {
        isActive = true
        if isWaitingForApp { ask(after: 0) }
    }

    func appDidEnterBackground() {
        isActive = false
        guard request != nil else { return }
        stopRequest()
        isWaitingForApp = true
    }

    /// What a visit that starts now would show.
    var row: DiscoverSuggestions? {
        guard let kept = toKeep, let name = libraryStore.trackedShow(for: kept.showID)?.name else { return nil }
        let library = Set(libraryStore.items.map(\.showID))
        let left = cards.filter { !library.contains($0.show.id) }
        guard left.count >= DiscoverSuggestions.fewestCards else { return nil }
        return DiscoverSuggestions(showID: kept.showID, showName: name, cards: left)
    }

    // MARK: - Asking

    private func stopRequest() {
        request?.cancel()
        request = nil
    }

    private func ask(after delay: TimeInterval) {
        stopRequest()
        isWaitingForApp = false
        guard let client, let scopeID, showToAskAbout() != nil else { return }
        guard isActive else {
            isWaitingForApp = true
            return
        }
        let time = now()
        let wait = [time.addingTimeInterval(delay), hold.notBefore, refusedUntil].compactMap(\.self)
            .map { $0.timeIntervalSince(time) }.max() ?? 0
        request = Task(priority: .utility) { [weak self, sleep, pacer] in
            do {
                if wait > 0 { try await sleep(UInt64(wait * 1_000_000_000)) }
                try Task.checkCancellation()
                try await pacer?.acquire()
            } catch { return }
            await self?.send(to: client, for: scopeID)
        }
    }

    private func send(to client: any ShowSuggestionsServing, for scopeID: String) async {
        guard !Task.isCancelled else { return }
        // Something else may have been refused while this waited its turn.
        guard !hold.isHeld(at: now()) else { return ask(after: 0) }
        defer { if !Task.isCancelled { request = nil } }
        guard let showID = showToAskAbout() else { return }
        // The library and the person can change a moment before this hears of it.
        let isCurrent: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self, !Task.isCancelled else { return false }
            return scopeID == self.scopeID && scopeID == libraryStore.activeScopeID && newestSave()?.showID == showID
        }
        do {
            let answer = try await client.suggestions(for: showID, scopeID: scopeID, if: isCurrent)
            guard isCurrent() else { return }
            guard let cards = Self.read(answer) else { throw CatalogShowDetailError.invalidResponse }
            keep(SavedSuggestions(showID: showID, fetchedAt: now(), answer: answer), cards)
        } catch {
            guard isCurrent() else { return }
            switch error as? CatalogShowDetailError {
            case .notFound:
                keep(SavedSuggestions(showID: showID, fetchedAt: now(), answer: nil), [])
            case let .rateLimited(retryAfter):
                hold.extend(until: now().addingTimeInterval(retryAfter ?? 60))
            case .offline, .network, .notConfigured, nil:
                // Nothing was refused. The next visit asks again.
                break
            case .badRequest, .unauthorized, .requestTooLarge, .unsupportedMediaType, .unavailable, .invalidResponse:
                refusedUntil = now().addingTimeInterval(Self.waitAfterRefusal)
            }
        }
    }

    private func keep(_ suggestions: SavedSuggestions, _ cards: [DiscoverCatalogCard]) {
        saved = suggestions
        self.cards = cards
        wasKept = true
        onChange()
    }

    /// The newest save, unless what is known about it is recent.
    private func showToAskAbout() -> Int? {
        guard let newest = newestSave() else { return nil }
        guard let saved, saved.showID == newest.showID, age(of: saved) < Self.refreshAge else { return newest.showID }
        return nil
    }

    /// On any shelf. A show removed by mistake and saved again keeps the time it was first saved.
    private func newestSave() -> Save? {
        libraryStore.items.max { ($0.addedAt, $0.showID) < ($1.addedAt, $1.showID) }
            .map { Save(showID: $0.showID, addedAt: $0.addedAt) }
    }

    /// Also counts up from a time in the future, which a wrong clock can leave behind.
    private func age(of suggestions: SavedSuggestions) -> TimeInterval {
        abs(now().timeIntervalSince(suggestions.fetchedAt))
    }

    private static func read(_ answer: Data) -> [DiscoverCatalogCard]? {
        guard let page = try? DiscoverCatalogPage.decode(answer), page.cards.count <= mostCards else { return nil }
        return page.cards
    }
}

import Foundation

/// Catalog Search results the screen already fetched, keyed by the normalized
/// query. Going back to an earlier query reuses them instead of sending a
/// request. Only successful (200) responses are stored; the view model owns
/// the cache, so it lives as long as the Search screen.
@MainActor
final class SearchResultCache {
    private struct Entry {
        let cards: [DiscoverCatalogCard]
        let expiresAt: Date
    }

    private let capacity: Int
    private let resultLifetime: TimeInterval
    private let emptyLifetime: TimeInterval
    private let now: () -> Date

    private var entries: [String: Entry] = [:]
    /// Keys from least to most recently used.
    private var order: [String] = []

    init(
        capacity: Int = 50,
        resultLifetime: TimeInterval = 5 * 60,
        emptyLifetime: TimeInterval = 2 * 60,
        now: @escaping () -> Date
    ) {
        self.capacity = max(1, capacity)
        self.resultLifetime = resultLifetime
        self.emptyLifetime = emptyLifetime
        self.now = now
    }

    var count: Int { entries.count }

    /// The stored cards for `key`, or nil when there are none or they expired.
    /// A hit counts as a use for the least-recently-used order.
    func cards(for key: String) -> [DiscoverCatalogCard]? {
        guard let entry = entries[key] else { return nil }
        guard now() < entry.expiresAt else {
            remove(key)
            return nil
        }
        touch(key)
        return entry.cards
    }

    func store(_ cards: [DiscoverCatalogCard], for key: String) {
        let lifetime = cards.isEmpty ? emptyLifetime : resultLifetime
        entries[key] = Entry(cards: cards, expiresAt: now().addingTimeInterval(lifetime))
        touch(key)
        while order.count > capacity {
            entries.removeValue(forKey: order.removeFirst())
        }
    }

    private func touch(_ key: String) {
        order.removeAll { $0 == key }
        order.append(key)
    }

    private func remove(_ key: String) {
        entries.removeValue(forKey: key)
        order.removeAll { $0 == key }
    }
}

import Foundation

/// A TV genre someone can pick as a favorite. The ids are TMDB's TV genre ids.
nonisolated struct ProfileGenreOption: Identifiable, Hashable, Sendable {
    let id: Int
    let name: String

    /// At most this many picks are kept.
    static let maxPicks = 5

    /// The ids the account accepts, in the order the app lists them. The server keeps the
    /// same list; a test compares the two.
    static let curatedIDs: [Int] = [10759, 16, 35, 80, 99, 18, 10751, 9648, 10764, 10765, 10768, 37]

    private static let names: [Int: String] = [
        10759: "Action & Adventure",
        16: "Animation",
        35: "Comedy",
        80: "Crime",
        99: "Documentary",
        18: "Drama",
        10751: "Family",
        9648: "Mystery",
        10764: "Reality",
        10765: "Sci-Fi & Fantasy",
        10768: "War & Politics",
        37: "Western"
    ]

    static let curatedOptions: [ProfileGenreOption] = curatedIDs.map {
        ProfileGenreOption(id: $0, name: names[$0] ?? "")
    }

    /// Every curated genre, the picked ones first in pick order, then the rest in list order.
    static func pickedFirst(_ picked: [Int]) -> [Int] {
        let kept = sanitized(picked)
        return kept + curatedIDs.filter { !kept.contains($0) }
    }

    static func option(for id: Int) -> ProfileGenreOption? {
        curatedOptions.first { $0.id == id }
    }

    static func name(for id: Int) -> String? {
        names[id]
    }

    /// Curated ids only, each once, in the order given, and no more than `maxPicks`.
    static func sanitized(_ ids: [Int]) -> [Int] {
        var seen = Set<Int>()
        var result: [Int] = []
        for id in ids where names[id] != nil && seen.insert(id).inserted {
            result.append(id)
            if result.count == maxPicks { break }
        }
        return result
    }
}

import Foundation

/// The genres that come first on Discover for one person: the ones they picked or, without picks,
/// the ones their saved shows have in common.
struct PersonalGenres: Equatable {
    /// How many saved shows a genre needs before its row moves.
    static let minimumSavedShows = 2
    /// How many rows saved shows can move. Picks have their own limit.
    static let maximumSavedGenres = 3
    private static let drama = 18

    /// In the order they were picked.
    private let picked: [Int]
    /// By genre, how many saved shows count toward it.
    private let savedShows: [Int: Int]

    /// `saved` holds the genres of each saved show.
    init(picked: [Int] = [], saved: [Set<Int>] = []) {
        self.picked = ProfileGenreOption.sanitized(picked)
        // Most shows are dramas among other things, so on those it says little about someone's taste.
        let telling = saved.map { $0 == [Self.drama] ? $0 : $0.subtracting([Self.drama]) }
        savedShows = Dictionary(telling.joined().map { ($0, 1) }, uniquingKeysWith: +)
    }

    /// The IDs of the rows that come right after Ready to binge, in order.
    func firstRows(in rows: [DiscoverBrowseManifest.Row]) -> [String] {
        (picked.isEmpty ? savedRows(in: rows) : pickedRows(in: rows)).map(\.id)
    }

    private func pickedRows(in rows: [DiscoverBrowseManifest.Row]) -> [DiscoverBrowseManifest.Row] {
        picked.compactMap { genre in rows.first { $0.genreID == genre } }
    }

    private func savedRows(in rows: [DiscoverBrowseManifest.Row]) -> [DiscoverBrowseManifest.Row] {
        func count(_ row: DiscoverBrowseManifest.Row) -> Int { row.genreID.flatMap { savedShows[$0] } ?? 0 }
        // Sorting is stable, so genres with as many shows keep the order they have.
        let shared = rows.filter { count($0) >= Self.minimumSavedShows }.sorted { count($0) > count($1) }
        return Array(shared.prefix(Self.maximumSavedGenres))
    }
}

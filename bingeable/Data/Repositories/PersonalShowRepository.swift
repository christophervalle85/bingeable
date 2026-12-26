import Foundation

/// Whose request is being made, for everything a `PersonalShowRepository` or a
/// `PersonalSearchCatalog` starts, and for season alerts. Tasks started along the way inherit it,
/// so it stays the same however long a request takes.
nonisolated enum CatalogRequestOwner {
    /// A uid, or `LibraryStore.guestScopeID`. Nil for a request that isn't tied to a person this way.
    @TaskLocal static var scopeID: String?
}

/// A repository for the shows one person asks for. `CatalogShowDetailClient` sends its requests
/// under that person's sign-in only. If someone else is signed in by then, they end without being
/// sent, like cancelled ones. Get a new one for each thing a person does.
nonisolated struct PersonalShowRepository: ShowRepository {
    let base: any ShowRepository
    let scopeID: String

    private func asOwner<Value>(_ request: () async throws -> Value) async rethrows -> Value {
        try await CatalogRequestOwner.$scopeID.withValue(scopeID, operation: request)
    }

    func trendingShows() async throws -> [Show] { try await asOwner { try await base.trendingShows() } }
    func popularShows() async throws -> [Show] { try await asOwner { try await base.popularShows() } }
    func searchShows(query: String) async throws -> [Show] { try await asOwner { try await base.searchShows(query: query) } }

    func showDetail(showID: Int) async throws -> Show {
        try await asOwner { try await base.showDetail(showID: showID) }
    }

    func refreshShowDetail(showID: Int) async throws -> ShowDetailRefresh {
        try await asOwner { try await base.refreshShowDetail(showID: showID) }
    }

    func watchProviders(showID: Int) async throws -> [WatchProvider] {
        try await asOwner { try await base.watchProviders(showID: showID) }
    }

    func watchAvailability(showID: Int) async throws -> WatchAvailability {
        try await asOwner { try await base.watchAvailability(showID: showID) }
    }

    func seasonEpisodes(showID: Int, seasonNumber: Int) async throws -> [ShowEpisode] {
        try await asOwner { try await base.seasonEpisodes(showID: showID, seasonNumber: seasonNumber) }
    }

    func seasonEpisodes(showID: Int, seasonNumbers: [Int]) async -> [Int: [ShowEpisode]] {
        await asOwner { await base.seasonEpisodes(showID: showID, seasonNumbers: seasonNumbers) }
    }

    func seasonEpisodesUnlessRefused(showID: Int, seasonNumbers: [Int]) async throws -> [Int: [ShowEpisode]] {
        try await asOwner { try await base.seasonEpisodesUnlessRefused(showID: showID, seasonNumbers: seasonNumbers) }
    }

    func clearCache() async { await base.clearCache() }
}

/// The catalog's Search for one person: `SearchCatalogRepository` sends their searches under their
/// sign-in only. If someone else is signed in by then, a search ends without being sent, like a
/// cancelled one. Get a new one for each search.
struct PersonalSearchCatalog: SearchCatalogServing {
    let base: any SearchCatalogServing
    let scopeID: String?

    func search(query: String) async throws -> [DiscoverCatalogCard] {
        try await CatalogRequestOwner.$scopeID.withValue(scopeID) { try await base.search(query: query) }
    }
}

import Foundation

nonisolated protocol ShowRepository: Sendable {
    func trendingShows() async throws -> [Show]
    func popularShows() async throws -> [Show]
    func searchShows(query: String) async throws -> [Show]
    func showDetail(showID: Int) async throws -> Show
    /// Like `showDetail(showID:)`, but says when the show came from the on-disk copy because the
    /// fetch failed, and why, so callers don't count that as a refresh.
    func refreshShowDetail(showID: Int) async throws -> ShowDetailRefresh
    func watchProviders(showID: Int) async throws -> [WatchProvider]
    func watchAvailability(showID: Int) async throws -> WatchAvailability
    func seasonEpisodes(showID: Int, seasonNumber: Int) async throws -> [ShowEpisode]
    func seasonEpisodes(showID: Int, seasonNumbers: [Int]) async -> [Int: [ShowEpisode]]
    /// Like `seasonEpisodes(showID:seasonNumbers:)`, but throws when the source refuses
    /// (429 or 503, see `ShowDetailRefusal`), so a caller's season loop can stop instead of
    /// spending more of the allowance. Seasons that fail for other reasons are left out.
    func seasonEpisodesUnlessRefused(showID: Int, seasonNumbers: [Int]) async throws -> [Int: [ShowEpisode]]
    func clearCache() async
}

/// A detail load. `fallbackError` is set when the fetch failed and `show` is the saved copy.
nonisolated struct ShowDetailRefresh: Sendable {
    let show: Show
    let fallbackError: (any Error)?

    var isFetched: Bool { fallbackError == nil }
}

extension ShowRepository {
    func refreshShowDetail(showID: Int) async throws -> ShowDetailRefresh {
        ShowDetailRefresh(show: try await showDetail(showID: showID), fallbackError: nil)
    }

    func seasonEpisodes(showID: Int, seasonNumbers: [Int]) async -> [Int: [ShowEpisode]] {
        var result: [Int: [ShowEpisode]] = [:]
        for number in seasonNumbers {
            guard !Task.isCancelled else { break }
            do {
                result[number] = try await seasonEpisodes(showID: showID, seasonNumber: number)
            } catch where ShowDetailRefusal.stopsSeasonLoop(error) {
                break
            } catch {
                continue
            }
        }
        return result
    }

    func seasonEpisodesUnlessRefused(showID: Int, seasonNumbers: [Int]) async throws -> [Int: [ShowEpisode]] {
        var result: [Int: [ShowEpisode]] = [:]
        for number in seasonNumbers {
            guard !Task.isCancelled else { break }
            do {
                result[number] = try await seasonEpisodes(showID: showID, seasonNumber: number)
            } catch where ShowDetailRefusal.stopsSeasonLoop(error) {
                throw error
            } catch {
                continue
            }
        }
        return result
    }

    nonisolated func watchAvailability(showID _: Int) async throws -> WatchAvailability { .unconfirmed }

    func seasonEpisodes(showID _: Int, seasonNumber _: Int) async throws -> [ShowEpisode] {
        []
    }
}

actor TMDBShowRepository: ShowRepository {
    private enum ListKind: Hashable {
        case trending
        case popular
    }

    private struct ListCacheEntry {
        let value: [Show]
        let timestamp: Date
    }

    // Requests are only shared by the person they are for. After a change of account the old ones
    // can end without being sent, and the next person's must not end with them.

    private struct DetailKey: Hashable {
        let showID: Int
        let owner = CatalogRequestOwner.scopeID
    }

    private struct SeasonKey: Hashable {
        let showID: Int
        let seasonNumber: Int
        let owner = CatalogRequestOwner.scopeID
    }

    /// Provider lookups are shared per show and country, so a region change never joins the
    /// old country's lookup.
    private struct ProviderKey: Hashable {
        let showID: Int
        let country: String
        let owner = CatalogRequestOwner.scopeID
    }

    private struct SeasonCacheEntry {
        let episodes: [ShowEpisode]
        let fetchedAt: Date
    }

    private var episodeCache: [SeasonKey: SeasonCacheEntry] = [:]
    private var seasonGenerations: [Int: UUID] = [:]

    private struct Request<Value: Sendable> {
        let generation: UUID
        let task: Task<Value, Error>
    }
    private var detailGeneration = UUID()

    /// Lists, search and genres. Always TMDB.
    private let client: TMDBClient
    /// Detail, providers and seasons: `client` itself, or the `showDetail` function.
    private let detailSource: any ShowDetailSource
    private let detailCache: ShowDetailCache
    /// Read once per provider lookup, so a region change applies to the next one.
    private let regionProvider: any RegionProviding
    private let listCacheTTL: TimeInterval

    private var listCache: [ListKind: ListCacheEntry] = [:]
    private var detailTasks: [DetailKey: Request<ShowDetailRefresh>] = [:]
    private var providerTasks: [ProviderKey: Task<WatchAvailability, Error>] = [:]
    private var seasonEpisodeTasks: [SeasonKey: Request<[ShowEpisode]>] = [:]
    private var genreLookup: [Int: Genre] = [:]
    private var genreLookupTask: Task<[Int: Genre], Error>?
    /// The latest season inventory per show, so a single-season read can be widened into a batch
    /// without waiting on the disk cache.
    private var seasonListings: [Int: [ShowSeason]] = [:]
    /// Shows whose widened batch failed as a whole in this season generation. Their later reads
    /// ask for one season at a time, so one bad season doesn't fail batch after batch.
    private var unwidenedGenerations: [Int: UUID] = [:]

    init(
        client: TMDBClient,
        detailSource: (any ShowDetailSource)? = nil,
        detailCache: ShowDetailCache,
        regionProvider: any RegionProviding,
        listCacheTTL: TimeInterval = 300
    ) {
        self.client = client
        self.detailSource = detailSource ?? client
        self.detailCache = detailCache
        self.regionProvider = regionProvider
        self.listCacheTTL = listCacheTTL
    }

    func trendingShows() async throws -> [Show] {
        try await cachedList(for: .trending) {
            let response = try await client.trendingTV()
            return response.map(Self.mapSummary)
        } fallback: {
            PilotCatalog.shows
        }
    }

    func popularShows() async throws -> [Show] {
        try await cachedList(for: .popular) {
            let response = try await client.popularTV()
            return response.map(Self.mapSummary)
        } fallback: {
            PilotCatalog.shows
        }
    }

    func searchShows(query: String) async throws -> [Show] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return []
        }

        do {
            let genres = await currentGenreLookup()
            let response = try await client.searchTV(query: trimmed)
            return response.map { Self.mapSummary($0, genreLookup: genres) }
        } catch TMDBError.missingAPIKey {
            return PilotCatalog.shows.filter {
                $0.name.localizedCaseInsensitiveContains(trimmed)
                    || $0.overview.localizedCaseInsensitiveContains(trimmed)
            }
        }
    }

    func showDetail(showID: Int) async throws -> Show {
        try await refreshShowDetail(showID: showID).show
    }

    func refreshShowDetail(showID: Int) async throws -> ShowDetailRefresh {
        let generation = detailGeneration
        let key = DetailKey(showID: showID)
        if let request = detailTasks[key] {
            let refresh = try await request.task.value
            guard generation == detailGeneration else { throw CancellationError() }
            return refresh
        }

        let task = Task<ShowDetailRefresh, Error> {
            do {
                let (dto, vouchedAt) = try await detailSource.showDetail(id: showID)
                guard dto.id == showID else { throw TMDBError.invalidResponse }
                // The server's checkedAt can't make evidence look newer than this device's clock.
                let mapped = Self.mapDetail(dto, fetchedAt: min(vouchedAt, .now))
                let previous = await detailCache.value(for: showID)
                guard generation == detailGeneration else { throw CancellationError() }
                if let previous,
                   previous.status != mapped.status || previous.seasons != mapped.seasons ||
                   previous.nextEpisodeEvidence != mapped.nextEpisodeEvidence || previous.nextEpisodeAirDate != mapped.nextEpisodeAirDate ||
                   previous.declaredSeasonCount != mapped.declaredSeasonCount || previous.declaredEpisodeCount != mapped.declaredEpisodeCount {
                    episodeCache = episodeCache.filter { $0.key.showID != showID }
                    seasonGenerations[showID] = nil
                }
                await detailCache.set(mapped)
                seasonListings[showID] = mapped.seasons
                return ShowDetailRefresh(show: mapped, fallbackError: nil)
            } catch TMDBError.missingAPIKey {
                // Without a key there is nothing better to fetch, so fixtures and the saved copy
                // count as this build's refresh, as before.
                if let fixture = PilotCatalog.shows.first(where: { $0.id == showID }) {
                    return ShowDetailRefresh(show: fixture, fallbackError: nil)
                }

                if let cached = await detailCache.value(for: showID) {
                    return ShowDetailRefresh(show: cached, fallbackError: nil)
                }

                throw TMDBError.missingAPIKey
            } catch {
                // A show loaded before keeps its on-disk copy; only a never-loaded show fails.
                // The cause travels with it, so callers don't treat the copy as a refresh.
                if let cached = await detailCache.value(for: showID) {
                    if generation == detailGeneration, seasonListings[showID] == nil { seasonListings[showID] = cached.seasons }
                    return ShowDetailRefresh(show: cached, fallbackError: error)
                }
                throw error
            }
        }

        detailTasks[key] = Request(generation: generation, task: task)
        defer {
            if detailTasks[key]?.generation == generation { detailTasks[key] = nil }
        }
        let refresh = try await task.value
        guard generation == detailGeneration else { throw CancellationError() }
        return refresh
    }

    func watchProviders(showID: Int) async throws -> [WatchProvider] {
        try await watchAvailability(showID: showID).providers
    }

    func watchAvailability(showID: Int) async throws -> WatchAvailability {
        // A region that isn't ISO alpha-2 (such as 419) has no TMDB entry, so don't ask.
        guard let country = ShowDetailRefusal.validRegion(regionProvider.regionCode) else { return .unconfirmed }
        let key = ProviderKey(showID: showID, country: country)
        if let task = providerTasks[key] {
            return try await task.value
        }

        let task = Task<WatchAvailability, Error> {
            do {
                // The catalog source shares the in-flight detail request for this show.
                let response = try await detailSource.watchProviders(id: showID, region: country)
                guard let region = response.results[country] else { return .unconfirmed }

                var seenIDs: Set<Int> = []
                let providers = (region.flatrate ?? []).compactMap { dto -> WatchProvider? in
                    guard seenIDs.insert(dto.providerId).inserted else { return nil }
                    return WatchProvider(id: dto.providerId, name: dto.providerName, logoPath: dto.logoPath)
                }
                let link = region.link.flatMap { url in
                    url.scheme == "https" && ["www.themoviedb.org", "themoviedb.org"].contains(url.host ?? "")
                        ? url : nil
                }
                return .regional(country: country, providers: providers, link: link)
            } catch TMDBError.missingAPIKey {
                return .unconfirmed
            }
        }

        providerTasks[key] = task
        defer {
            // `clearCache` may have dropped this task and a newer lookup taken the key.
            if providerTasks[key] == task { providerTasks[key] = nil }
        }
        return try await task.value
    }

    func seasonEpisodes(showID: Int, seasonNumber: Int) async throws -> [ShowEpisode] {
        try await seasonEpisodes(showID: showID, seasonNumber: seasonNumber, widen: true)
    }

    /// Thrown to a read that joined a widened batch as a read-ahead season when the batch
    /// failed as a whole. The read re-requests its season alone; callers never see it.
    private struct ReadAheadDropped: Error {}

    private func seasonEpisodes(showID: Int, seasonNumber: Int, widen: Bool) async throws -> [ShowEpisode] {
        guard seasonNumber > 0 else {
            return []
        }

        let key = SeasonKey(showID: showID, seasonNumber: seasonNumber)
        if let episodes = cachedEpisodes(key) { return episodes }
        let generation = seasonGeneration(for: showID)
        if let request = seasonEpisodeTasks[key], request.generation == generation {
            let episodes: [ShowEpisode]
            do {
                episodes = try await request.task.value
            } catch is ReadAheadDropped {
                // The batch this season rode along with failed for another season's sake.
                if seasonEpisodeTasks[key]?.task == request.task { seasonEpisodeTasks[key] = nil }
                guard generation == seasonGenerations[showID] else { throw CancellationError() }
                return try await seasonEpisodes(showID: showID, seasonNumber: seasonNumber, widen: false)
            }
            guard generation == seasonGenerations[showID] else { throw CancellationError() }
            return episodes
        }

        let task: Task<[ShowEpisode], Error>
        if detailSource.prefersSeasonBatches, widen, unwidenedGenerations[showID] != generation {
            task = startSeasonBatch(showID: showID, requested: seasonNumber, generation: generation)
        } else {
            task = Task<[ShowEpisode], Error> {
                do {
                    let response = try await detailSource.seasonDetail(showID: showID, seasonNumber: seasonNumber)
                    let episodes = try Self.validatedEpisodes(response, for: seasonNumber, showID: showID)
                    storeEpisodes(episodes, for: key, generation: generation)
                    return episodes
                } catch TMDBError.missingAPIKey {
                    return PilotCatalog.episodes[showID]?[seasonNumber] ?? []
                }
            }
        }

        seasonEpisodeTasks[key] = Request(generation: generation, task: task)
        defer {
            if seasonEpisodeTasks[key]?.generation == generation { seasonEpisodeTasks[key] = nil }
        }
        let episodes = try await task.value
        guard generation == seasonGenerations[showID] else { throw CancellationError() }
        return episodes
    }

    func seasonEpisodes(showID: Int, seasonNumbers: [Int]) async -> [Int: [ShowEpisode]] {
        await loadSeasonRows(showID: showID, seasonNumbers: seasonNumbers).rows
    }

    func seasonEpisodesUnlessRefused(showID: Int, seasonNumbers: [Int]) async throws -> [Int: [ShowEpisode]] {
        let loaded = await loadSeasonRows(showID: showID, seasonNumbers: seasonNumbers)
        if let refusal = loaded.refusal { throw refusal }
        return loaded.rows
    }

    /// Cached rows plus one request per batch of up to `maxSeasonsPerBatch` missing seasons.
    /// Stops at the first refusal (429 or 503) and reports it.
    private func loadSeasonRows(showID: Int, seasonNumbers: [Int]) async -> (rows: [Int: [ShowEpisode]], refusal: (any Error)?) {
        var result: [Int: [ShowEpisode]] = [:]
        let generation = seasonGeneration(for: showID)
        for number in seasonNumbers {
            result[number] = cachedEpisodes(SeasonKey(showID: showID, seasonNumber: number))
        }
        let missing = seasonNumbers.filter { result[$0] == nil }
        // After a batch failed as a whole for this show, ask one season at a time.
        let batchSize = unwidenedGenerations[showID] == generation ? 1 : max(1, detailSource.maxSeasonsPerBatch)
        var refusal: (any Error)?
        batches: for start in stride(from: 0, to: missing.count, by: batchSize) {
            guard !Task.isCancelled else { break }
            let batch = Array(missing[start..<min(start + batchSize, missing.count)])
            do {
                let response = try await detailSource.seasonDetails(showID: showID, seasonNumbers: batch)
                guard response.showID == nil || response.showID == showID else { throw TMDBError.invalidResponse }
                for number in batch {
                    guard let season = response.seasons[number],
                          let episodes = try? Self.validatedEpisodes(season, for: number, showID: showID)
                    else { continue }
                    storeEpisodes(episodes, for: SeasonKey(showID: showID, seasonNumber: number), generation: generation)
                    result[number] = episodes
                }
            } catch TMDBError.missingAPIKey {
                result = PilotCatalog.episodes[showID]?.filter { seasonNumbers.contains($0.key) } ?? [:]
                break
            } catch where ShowDetailRefusal.stopsSeasonLoop(error) {
                refusal = error
                break
            } catch where ShowDetailRefusal.isolatesSeasonBatch(error) {
                // One unlisted or not-found season fails the whole request. Load the batch one season
                // at a time; a season that fails alone comes back with no episodes, so it never
                // verifies but doesn't ask for a retry on every activation either.
                if generation == seasonGenerations[showID] { unwidenedGenerations[showID] = generation }
                // On the catalog a one-season batch already was that season's own request; don't send
                // it again. (TMDB's single-season read is a different endpoint, so it still gets a try.)
                if batch.count == 1, detailSource.singleSeasonReadIsBatch {
                    result[batch[0]] = []
                    continue batches
                }
                for number in batch {
                    guard !Task.isCancelled else { break batches }
                    do {
                        let season = try await detailSource.seasonDetail(showID: showID, seasonNumber: number)
                        let episodes = try Self.validatedEpisodes(season, for: number, showID: showID)
                        storeEpisodes(episodes, for: SeasonKey(showID: showID, seasonNumber: number), generation: generation)
                        result[number] = episodes
                    } catch where ShowDetailRefusal.stopsSeasonLoop(error) {
                        refusal = error
                        break batches
                    } catch where ShowDetailRefusal.isolatesSeasonBatch(error) {
                        result[number] = []
                    } catch {
                        continue
                    }
                }
            } catch {
                // Keep successfully cached seasons; unavailable batches provide no new evidence.
            }
        }
        return (generation == seasonGenerations[showID] ? result : [:], refusal)
    }

    /// Requests `requested` together with the show's other released, uncached seasons
    /// (nearest first, up to the batch limit), and registers each extra season as in flight
    /// so concurrent single-season reads join this batch. Runs without suspending, so two
    /// reads can't build overlapping batches.
    private func startSeasonBatch(showID: Int, requested: Int, generation: UUID) -> Task<[ShowEpisode], Error> {
        let numbers = [requested] + readAheadSeasons(showID: showID, requested: requested, generation: generation)
        let batch = Task<[Int: [ShowEpisode]], Error> {
            let response = try await detailSource.seasonDetails(showID: showID, seasonNumbers: numbers)
            guard response.showID == nil || response.showID == showID else { throw TMDBError.invalidResponse }
            var rows: [Int: [ShowEpisode]] = [:]
            // A season that is missing or fails validation fails only its own read.
            for number in numbers {
                guard let season = response.seasons[number],
                      let episodes = try? Self.validatedEpisodes(season, for: number, showID: showID)
                else { continue }
                storeEpisodes(episodes, for: SeasonKey(showID: showID, seasonNumber: number), generation: generation)
                rows[number] = episodes
            }
            return rows
        }

        let readAhead = numbers.dropFirst()
        var readAheadTasks: [Int: Task<[ShowEpisode], Error>] = [:]
        for number in readAhead {
            let season = Task<[ShowEpisode], Error> {
                let rows: [Int: [ShowEpisode]]
                do {
                    rows = try await batch.value
                } catch where ShowDetailRefusal.isolatesSeasonBatch(error) {
                    // Fail quietly: a read that joined this entry re-requests the season alone.
                    throw ReadAheadDropped()
                }
                guard let episodes = rows[number] else { throw TMDBError.invalidResponse }
                return episodes
            }
            seasonEpisodeTasks[SeasonKey(showID: showID, seasonNumber: number)] = Request(generation: generation, task: season)
            readAheadTasks[number] = season
        }
        let registered = readAheadTasks
        if !registered.isEmpty {
            // Nobody else clears read-ahead entries; the requested season is cleared by its caller.
            // Only this batch's own entries: a joiner may already have registered a newer request.
            Task {
                _ = try? await batch.value
                for (number, season) in registered {
                    let key = SeasonKey(showID: showID, seasonNumber: number)
                    if self.seasonEpisodeTasks[key]?.task == season { self.seasonEpisodeTasks[key] = nil }
                }
            }
        }

        let widened = numbers.count > 1
        return Task<[ShowEpisode], Error> {
            let rows: [Int: [ShowEpisode]]
            do {
                rows = try await batch.value
            } catch where widened && ShowDetailRefusal.isolatesSeasonBatch(error) {
                // One unlisted or not-found read-ahead season fails the whole request, so ask
                // for the requested season alone. A 429 or 503 is not retried.
                if generation == seasonGenerations[showID] { unwidenedGenerations[showID] = generation }
                let season = try await detailSource.seasonDetail(showID: showID, seasonNumber: requested)
                let episodes = try Self.validatedEpisodes(season, for: requested, showID: showID)
                storeEpisodes(episodes, for: SeasonKey(showID: showID, seasonNumber: requested), generation: generation)
                return episodes
            }
            guard let episodes = rows[requested] else { throw TMDBError.invalidResponse }
            return episodes
        }
    }

    private func readAheadSeasons(showID: Int, requested: Int, generation: UUID) -> [Int] {
        let limit = max(1, detailSource.maxSeasonsPerBatch) - 1
        guard limit > 0, let listing = seasonListings[showID] else { return [] }
        let now = Date.now
        let candidates = Set(listing.lazy
            .filter { $0.seasonNumber > 0 && $0.seasonNumber != requested && $0.airDate.map { $0 <= now } != false }
            .map(\.seasonNumber))
            .filter { number in
                let key = SeasonKey(showID: showID, seasonNumber: number)
                return cachedEpisodes(key) == nil && seasonEpisodeTasks[key]?.generation != generation
            }
        let ordered = candidates.sorted {
            let lhs = abs($0 - requested), rhs = abs($1 - requested)
            return lhs == rhs ? $0 > $1 : lhs < rhs
        }
        return Array(ordered.prefix(limit))
    }

    private func seasonGeneration(for showID: Int) -> UUID {
        if let generation = seasonGenerations[showID] { return generation }
        let generation = UUID()
        seasonGenerations[showID] = generation
        return generation
    }

    private func cachedEpisodes(_ key: SeasonKey) -> [ShowEpisode]? {
        guard let entry = episodeCache[key], Date.now.timeIntervalSince(entry.fetchedAt) < listCacheTTL else { return nil }
        return entry.episodes
    }

    private func storeEpisodes(_ episodes: [ShowEpisode], for key: SeasonKey, generation: UUID) {
        guard generation == seasonGenerations[key.showID] else { return }
        if episodeCache.count >= 96, episodeCache[key] == nil,
           let oldest = episodeCache.min(by: { $0.value.fetchedAt < $1.value.fetchedAt })?.key {
            episodeCache.removeValue(forKey: oldest)
        }
        episodeCache[key] = SeasonCacheEntry(episodes: episodes, fetchedAt: .now)
    }

    nonisolated static func validatedEpisodes(
        _ season: TMDBSeasonDetailDTO, for number: Int, showID: Int
    ) throws -> [ShowEpisode] {
        guard season.seasonNumber == number, season.showId == nil || season.showId == showID,
              season.episodes.allSatisfy({
                  $0.seasonNumber == number && ($0.episodeNumber ?? 0) > 0
                    && ($0.showId == nil || $0.showId == showID)
              }) else { throw TMDBError.invalidResponse }
        return mapSeasonEpisodes(season.episodes, sourceSeasonID: season.id)
    }

    func clearCache() async {
        seasonGenerations.removeAll()
        episodeCache.removeAll()
        listCache.removeAll()
        detailGeneration = UUID()
        detailTasks.removeAll()
        providerTasks.removeAll()
        seasonEpisodeTasks.removeAll()
        genreLookup.removeAll()
        genreLookupTask?.cancel()
        genreLookupTask = nil
        seasonListings.removeAll()
        unwidenedGenerations.removeAll()
        await detailCache.clear()
        await client.clearURLCache()
    }

    private func cachedList(
        for kind: ListKind,
        loader: () async throws -> [Show],
        fallback: () -> [Show]
    ) async throws -> [Show] {
        if let entry = listCache[kind], Date().timeIntervalSince(entry.timestamp) < listCacheTTL {
            return entry.value
        }

        do {
            let value = try await loader()
            listCache[kind] = ListCacheEntry(value: value, timestamp: .now)
            return value
        } catch TMDBError.missingAPIKey {
            return fallback()
        }
    }

    nonisolated private static func mapSummary(_ dto: TMDBShowSummaryDTO) -> Show {
        mapSummary(dto, genreLookup: [:])
    }

    nonisolated private static func mapSummary(_ dto: TMDBShowSummaryDTO, genreLookup: [Int: Genre]) -> Show {
        let genres = (dto.genreIds ?? []).compactMap { genreLookup[$0] }

        return Show(
            id: dto.id,
            name: dto.name,
            posterPath: dto.posterPath,
            overview: dto.overview,
            genres: genres,
            status: nil,
            lastAirDate: nil,
            nextEpisodeAirDate: nil,
            airedEpisodeCount: nil,
            voteAverage: dto.voteAverage,
            voteCount: dto.voteCount,
            backdropPath: dto.backdropPath
        )
    }

    nonisolated static func mapDetail(_ dto: TMDBShowDetailDTO, fetchedAt: Date = .now, sampleSnapshotDate: Date? = nil) -> Show {
        let genres = dto.genres.map { Genre(id: $0.id, name: $0.name) }
        let seasons = dto.seasons?.map { season in
            let trimmedName = season.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return ShowSeason(
                seasonNumber: season.seasonNumber,
                name: trimmedName.isEmpty ? "Season \(season.seasonNumber)" : trimmedName,
                airDate: DateParsing.parseTMDBDate(season.airDate),
                episodeCount: season.episodeCount,
                sourceSeasonID: season.id
            )
        }

        let nextEpisodeEvidence: NextEpisodeEvidence?
        if let next = dto.nextEpisodeToAir {
            nextEpisodeEvidence = .announced(seasonNumber: next.seasonNumber, episodeNumber: next.episodeNumber)
        } else {
            nextEpisodeEvidence = dto.nextEpisodeFieldPresent ? .noneScheduled : nil
        }
        return Show(
            id: dto.id,
            name: dto.name,
            posterPath: dto.posterPath,
            overview: dto.overview,
            genres: genres,
            status: ShowStatus(tmdbValue: dto.status),
            lastAirDate: DateParsing.parseTMDBDate(dto.lastAirDate),
            nextEpisodeAirDate: DateParsing.parseTMDBDate(dto.nextEpisodeToAir?.airDate),
            airedEpisodeCount: nil,
            voteAverage: dto.voteAverage,
            voteCount: dto.voteCount,
            seasons: seasons,
            backdropPath: dto.backdropPath,
            declaredSeasonCount: dto.numberOfSeasons,
            declaredEpisodeCount: dto.numberOfEpisodes,
            nextEpisodeEvidence: nextEpisodeEvidence,
            evidenceFetchedAt: fetchedAt,
            sampleSnapshotDate: sampleSnapshotDate,
            firstAirDate: DateParsing.parseTMDBDate(dto.firstAirDate),
            cast: dto.credits.map { credits in
                Array((credits.cast ?? []).compactMap { member -> CastMember? in
                    guard let name = displayName(member.name) else { return nil }
                    return CastMember(
                        id: member.id,
                        name: name,
                        character: member.character.flatMap(displayName),
                        profilePath: member.profilePath.flatMap(TMDBImagePath.validated)
                    )
                }.prefix(12))
            },
            networks: dto.networks.map { networks in
                Array(networks.compactMap { network -> ShowNetwork? in
                    guard let name = displayName(network.name) else { return nil }
                    return ShowNetwork(id: network.id, name: name, logoPath: network.logoPath.flatMap(TMDBImagePath.validated))
                }.prefix(5))
            },
            creators: dto.createdBy.map { creators in
                Array(creators.compactMap { creator -> ShowCreator? in
                    displayName(creator.name).map { ShowCreator(id: creator.id, name: $0) }
                }.prefix(5))
            }
        )
    }

    /// Trimmed and cut to 120 characters, as the function cuts its text; nil when empty.
    nonisolated private static func displayName(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(120))
    }

    nonisolated static func mapSeasonEpisodes(
        _ episodes: [TMDBSeasonEpisodeDTO], sourceSeasonID: Int? = nil
    ) -> [ShowEpisode] {
        guard episodes.allSatisfy({ ($0.episodeNumber ?? 0) > 0 }) else { return [] }
        return episodes
            .compactMap { dto in
                guard let episodeNumber = dto.episodeNumber, episodeNumber > 0 else {
                    return nil
                }

                let trimmedName = dto.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let normalizedName = trimmedName.isEmpty ? "Episode \(episodeNumber)" : trimmedName

                return ShowEpisode(
                    episodeNumber: episodeNumber,
                    name: normalizedName,
                    airDate: DateParsing.parseTMDBDate(dto.airDate),
                    overview: dto.overview?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                    runtimeMinutes: dto.runtime,
                    stillPath: dto.stillPath,
                    seasonNumber: dto.seasonNumber,
                    episodeType: dto.episodeType,
                    sourceEpisodeID: dto.id,
                    sourceShowID: dto.showId,
                    sourceSeasonID: sourceSeasonID
                )
            }
            .sorted { lhs, rhs in
                lhs.episodeNumber < rhs.episodeNumber
            }
    }

    private func currentGenreLookup() async -> [Int: Genre] {
        if !genreLookup.isEmpty {
            return genreLookup
        }

        if let task = genreLookupTask {
            return (try? await task.value) ?? [:]
        }

        let task = Task<[Int: Genre], Error> {
            let remoteGenres = try await client.tvGenres()
            return Dictionary(
                uniqueKeysWithValues: remoteGenres.map { dto in
                    (dto.id, Genre(id: dto.id, name: dto.name))
                }
            )
        }

        genreLookupTask = task
        defer { genreLookupTask = nil }

        do {
            let resolved = try await task.value
            genreLookup = resolved
            return resolved
        } catch {
            return [:]
        }
    }
}

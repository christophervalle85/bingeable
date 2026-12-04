import Foundation

nonisolated protocol ShowRepository: Sendable {
    func trendingShows() async throws -> [Show]
    func popularShows() async throws -> [Show]
    func searchShows(query: String) async throws -> [Show]
    func showDetail(showID: Int) async throws -> Show
    func watchProviders(showID: Int) async throws -> [WatchProvider]
    func watchAvailability(showID: Int) async throws -> WatchAvailability
    func seasonEpisodes(showID: Int, seasonNumber: Int) async throws -> [ShowEpisode]
    func seasonEpisodes(showID: Int, seasonNumbers: [Int]) async -> [Int: [ShowEpisode]]
    func clearCache() async
}

extension ShowRepository {
    func seasonEpisodes(showID: Int, seasonNumbers: [Int]) async -> [Int: [ShowEpisode]] {
        var result: [Int: [ShowEpisode]] = [:]
        for number in seasonNumbers {
            guard !Task.isCancelled else { break }
            result[number] = try? await seasonEpisodes(showID: showID, seasonNumber: number)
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

    private struct SeasonKey: Hashable {
        let showID: Int
        let seasonNumber: Int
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

    private let client: TMDBClient
    private let detailCache: ShowDetailCache
    private let regionCode: String
    private let listCacheTTL: TimeInterval

    private var listCache: [ListKind: ListCacheEntry] = [:]
    private var detailTasks: [Int: Request<Show>] = [:]
    private var providerTasks: [Int: Task<WatchAvailability, Error>] = [:]
    private var seasonEpisodeTasks: [SeasonKey: Request<[ShowEpisode]>] = [:]
    private var genreLookup: [Int: Genre] = [:]
    private var genreLookupTask: Task<[Int: Genre], Error>?

    init(
        client: TMDBClient,
        detailCache: ShowDetailCache,
        regionProvider: RegionProviding,
        listCacheTTL: TimeInterval = 300
    ) {
        self.client = client
        self.detailCache = detailCache
        self.regionCode = regionProvider.regionCode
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
        let generation = detailGeneration
        if let request = detailTasks[showID] {
            let show = try await request.task.value
            guard generation == detailGeneration else { throw CancellationError() }
            return show
        }

        let task = Task<Show, Error> {
            do {
                let dto = try await client.showDetail(id: showID)
                guard dto.id == showID else { throw TMDBError.invalidResponse }
                let mapped = Self.mapDetail(dto)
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
                return mapped
            } catch TMDBError.missingAPIKey {
                if let fixture = PilotCatalog.shows.first(where: { $0.id == showID }) {
                    return fixture
                }

                if let cached = await detailCache.value(for: showID) {
                    return cached
                }

                throw TMDBError.missingAPIKey
            } catch {
                if let cached = await detailCache.value(for: showID) {
                    return cached
                }
                throw error
            }
        }

        detailTasks[showID] = Request(generation: generation, task: task)
        defer {
            if detailTasks[showID]?.generation == generation { detailTasks[showID] = nil }
        }
        let show = try await task.value
        guard generation == detailGeneration else { throw CancellationError() }
        return show
    }

    func watchProviders(showID: Int) async throws -> [WatchProvider] {
        try await watchAvailability(showID: showID).providers
    }

    func watchAvailability(showID: Int) async throws -> WatchAvailability {
        let country = regionCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !country.isEmpty else { return .unconfirmed }
        if let task = providerTasks[showID] {
            return try await task.value
        }

        let task = Task<WatchAvailability, Error> {
            do {
                let response = try await client.watchProviders(id: showID)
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

        providerTasks[showID] = task
        defer { providerTasks[showID] = nil }
        return try await task.value
    }

    func seasonEpisodes(showID: Int, seasonNumber: Int) async throws -> [ShowEpisode] {
        guard seasonNumber > 0 else {
            return []
        }

        let key = SeasonKey(showID: showID, seasonNumber: seasonNumber)
        if let episodes = cachedEpisodes(key) { return episodes }
        let generation = seasonGeneration(for: showID)
        if let request = seasonEpisodeTasks[key], request.generation == generation {
            let episodes = try await request.task.value
            guard generation == seasonGenerations[showID] else { throw CancellationError() }
            return episodes
        }

        let task = Task<[ShowEpisode], Error> {
            do {
                let response = try await client.seasonDetail(showID: showID, seasonNumber: seasonNumber)
                let episodes = try Self.validatedEpisodes(response, for: seasonNumber, showID: showID)
                storeEpisodes(episodes, for: key, generation: generation)
                return episodes
            } catch TMDBError.missingAPIKey {
                return PilotCatalog.episodes[showID]?[seasonNumber] ?? []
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
        var result: [Int: [ShowEpisode]] = [:]
        let generation = seasonGeneration(for: showID)
        for number in seasonNumbers {
            result[number] = cachedEpisodes(SeasonKey(showID: showID, seasonNumber: number))
        }
        let missing = seasonNumbers.filter { result[$0] == nil }
        guard !missing.isEmpty else { return result }
        do {
            let response = try await client.seasonDetails(showID: showID, seasonNumbers: missing)
            guard response.showID == nil || response.showID == showID else { throw TMDBError.invalidResponse }
            for number in missing {
                guard let season = response.seasons[number], let episodes = try? Self.validatedEpisodes(season, for: number, showID: showID)
                else { continue }
                storeEpisodes(episodes, for: SeasonKey(showID: showID, seasonNumber: number), generation: generation)
                result[number] = episodes
            }
        } catch TMDBError.missingAPIKey {
            result = PilotCatalog.episodes[showID]?.filter { seasonNumbers.contains($0.key) } ?? [:]
        } catch {
            // Keep successfully cached seasons; unavailable batches provide no new evidence.
        }
        return generation == seasonGenerations[showID] ? result : [:]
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
            sampleSnapshotDate: sampleSnapshotDate
        )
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

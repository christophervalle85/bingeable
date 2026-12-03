import Combine
import Foundation

@MainActor
final class ShowDetailViewModel: ObservableObject {
    struct AiredSeason: Identifiable {
        let number: Int
        let episodeCount: Int
        let finale: Date
        let runtimeMinutes: Int?

        var id: Int { number }
    }

    @Published private(set) var show: Show
    @Published private(set) var watchAvailability: WatchAvailability?
    @Published private(set) var providerLookupFailed = false
    @Published private(set) var isLoadingProviders = false
    @Published private(set) var selectedSeasonNumber: Int?
    @Published private(set) var seasonEpisodesByNumber: [Int: [ShowEpisode]] = [:]
    @Published private(set) var isLoading = false
    @Published private(set) var failedSeasons: Set<Int> = []
    @Published private(set) var detailLookupFailed = false

    private var hasLoaded = false
    private var loadWaiters: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var seasonsInFlight: Set<Int> = []
    private var providerTask: Task<Void, Never>?

    init(seedShow: Show) {
        show = seedShow
    }

    var releasedSeasons: [ShowSeason] {
        WatchGuideRelease.regularSeasons(for: show).filter { $0.airDate.map { $0 <= .now } != false }
    }

    var firstEpisodeArtwork: String? {
        seasonEpisodesByNumber[1]?.first { $0.episodeNumber == 1 && $0.airDate.map { $0 <= .now } == true }?.stillPath
    }

    var verifiedSeasons: [AiredSeason] {
        releasedSeasons.compactMap { season in
            guard let episodes = seasonEpisodesByNumber[season.seasonNumber],
                  WatchGuideRelease.isComplete(season, episodes: episodes, for: show),
                  let finale = episodes.last?.airDate else { return nil }

            let runtimes = episodes.compactMap(\.runtimeMinutes).filter { $0 > 0 }
            return AiredSeason(
                number: season.seasonNumber,
                episodeCount: episodes.count,
                finale: finale,
                runtimeMinutes: runtimes.count == episodes.count ? runtimes.reduce(0, +) : nil
            )
        }
    }

    var isFullSeries: Bool {
        WatchGuideRelease.isFullSeries(show, completedSeasons: Set(verifiedSeasons.map(\.number)))
    }

    var commitmentSeasons: [AiredSeason] {
        if show.status == .ended {
            guard isFullSeries else { return [] }
            return verifiedSeasons
        }
        let verified = verifiedSeasons
        if WatchGuideRelease.contiguousSeasons(Set(verified.map(\.number))) {
            return verified
        }
        return verified.last.map { [$0] } ?? []
    }

    func load(using repository: any ShowRepository, force: Bool = false) async {
        while isLoading, !Task.isCancelled {
            let id = UUID()
            let (completion, waiter) = AsyncStream<Void>.makeStream()
            loadWaiters[id] = waiter
            var events = completion.makeAsyncIterator()
            _ = await events.next()
            loadWaiters.removeValue(forKey: id)
        }

        let expired = show.evidenceFetchedAt != nil && !WatchGuideRelease.hasFreshEvidence(show)
        guard !Task.isCancelled, !hasLoaded || force || expired else { return }
        if force || expired {
            seasonEpisodesByNumber.removeAll()
            failedSeasons.removeAll()
            hasLoaded = false
        }
        isLoading = true
        defer {
            isLoading = false
            for waiter in loadWaiters.values { waiter.finish() }
            loadWaiters.removeAll()
        }
        detailLookupFailed = false

        do {
            let detail = try await repository.showDetail(showID: show.id)
            guard !Task.isCancelled else { return }
            show = detail
        } catch {
            guard !Task.isCancelled else { return }
            detailLookupFailed = true
        }

        let seasonNumbers = releasedSeasons.map(\.seasonNumber)
        if !seasonNumbers.contains(selectedSeasonNumber ?? -1) {
            selectedSeasonNumber = seasonNumbers.first
        }

        // Fetch the latest season and artwork first. A bounded batch keeps long-running shows responsive.
        let prioritized = Array(Set(seasonNumbers.suffix(3)).union(seasonNumbers.prefix(1))).sorted(by: >)
        await withTaskGroup(of: Void.self) { group in
            for number in prioritized {
                group.addTask { await self.loadEpisodes(for: number, using: repository, force: force) }
            }
        }
        for number in seasonNumbers.reversed() where !prioritized.contains(number) {
            guard !Task.isCancelled else { return }
            await loadEpisodes(for: number, using: repository, force: force)
        }
        hasLoaded = !Task.isCancelled && !detailLookupFailed && failedSeasons.isEmpty
    }

    func selectSeason(_ number: Int, using repository: any ShowRepository) async {
        selectedSeasonNumber = number
        await loadEpisodes(for: number, using: repository, force: failedSeasons.contains(number))
    }

    func loadWatchAvailability(using repository: any ShowRepository, force: Bool = false) async {
        if let providerTask {
            await providerTask.value
            return
        }
        guard watchAvailability == nil || force else { return }

        isLoadingProviders = true
        let id = show.id
        let lookup = Task {
            do {
                watchAvailability = try await repository.watchAvailability(showID: id)
                providerLookupFailed = false
            } catch {
                watchAvailability = nil
                providerLookupFailed = true
            }
            isLoadingProviders = false
            providerTask = nil
        }
        providerTask = lookup
        await lookup.value
    }

    private func loadEpisodes(for number: Int, using repository: any ShowRepository, force: Bool) async {
        guard (force || seasonEpisodesByNumber[number] == nil), seasonsInFlight.insert(number).inserted else { return }
        defer { seasonsInFlight.remove(number) }
        do {
            let episodes = try await repository.seasonEpisodes(showID: show.id, seasonNumber: number)
            guard !Task.isCancelled else { return }
            seasonEpisodesByNumber[number] = episodes.sorted { $0.episodeNumber < $1.episodeNumber }
            failedSeasons.remove(number)
        } catch {
            guard !Task.isCancelled else { return }
            failedSeasons.insert(number)
        }
    }
}

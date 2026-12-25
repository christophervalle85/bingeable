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
    /// The season a tapped alert was about, until the person looks at something else.
    @Published private(set) var alertSeason: Int?
    @Published private(set) var seasonEpisodesByNumber: [Int: [ShowEpisode]] = [:]
    @Published private(set) var isLoading = false
    @Published private(set) var failedSeasons: Set<Int> = []
    @Published private(set) var detailLookupFailed = false
    /// The hero image, chosen once from the show the person tapped so it never swaps while the
    /// screen is open. A refreshed detail only fills it when the seed had no image at all.
    @Published private(set) var heroArtworkPath: String?
    /// Whether `heroArtworkPath` is a backdrop (wide sizes up to w1280) rather than a poster.
    @Published private(set) var heroArtworkIsBackdrop = false
    /// False while the opening hold keeps the sections below the hero hidden. Turns true once the
    /// detail, the first seasons batch and the provider lookup have finished, or when
    /// `revealLimit` runs out.
    @Published private(set) var isRevealed = false
    /// Whether "Where to watch" starts open: true when providers were listed at the reveal.
    /// Fixed at that moment, so providers arriving later fill in without opening the section and
    /// pushing Seasons and Cast down. The person's own toggles live in the view.
    @Published private(set) var whereToWatchStartsOpen = false
    /// True until the first load finishes (success, saved copy or failure). Sections revealed
    /// before then show "checking" placeholders. A pull-to-refresh doesn't set it back.
    @Published private(set) var isCheckingDetails = true

    /// How long the opening hold waits for data before revealing placeholders.
    static let revealLimit: Duration = .milliseconds(700)

    private var hasLoaded = false
    /// The detail and first seasons batch are in (or failed); the reveal still waits for providers.
    private var contentReady = false
    /// The provider lookup has finished, either way.
    private var providersSettled = false
    /// Whether a load has started. The first load is the user opening the show, so it isn't held
    /// by the shared Retry-After hold (the Library's background refreshes are).
    private var hasStartedLoad = false
    private var loadWaiters: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var seasonsInFlight: Set<Int> = []
    private var providerTask: Task<Void, Never>?
    /// The region Where to watch is shown for, as `RegionSettings.effectiveRegion` gives it. Nil
    /// when the caller doesn't track a region (tests); then saved availability is used as is.
    private var region: String?
    /// When the last detail refresh succeeded. Evidence can stay old after one (see
    /// `WatchGuideRelease.automaticRefreshDue`), so it gates the next automatic refresh.
    private var lastRefreshAt: Date?
    /// After a 429, automatic loads wait for this hold. A pull-to-refresh still tries. The view
    /// sets the app-wide hold, shared with the Library; tests get their own.
    var retryHold = RetryAfterHold()
    private let now: () -> Date
    private let sleep: @Sendable (UInt64) async throws -> Void
    private let snapshots: ShowDetailSnapshotStore?

    /// - Parameters:
    ///   - snapshots: recently opened shows. A fresh snapshot of this show opens the screen fully
    ///     drawn, and a load that finishes with nothing missing is stored back.
    ///   - region: the region Where to watch is shown for. A snapshot stored for another region
    ///     is dropped and the screen loads afresh.
    ///   - sleep: waits out the opening hold (nanoseconds); injectable for tests.
    init(
        seedShow: Show,
        snapshots: ShowDetailSnapshotStore? = nil,
        region: String? = nil,
        now: @escaping () -> Date = { .now },
        sleep: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }
    ) {
        show = seedShow
        self.region = region
        (heroArtworkPath, heroArtworkIsBackdrop) = Self.artwork(for: seedShow)
        self.now = now
        self.sleep = sleep
        self.snapshots = snapshots
        selectedSeasonNumber = ShowDetailPresentation.defaultSeason(for: seedShow, now: now())
        if let snapshot = snapshots?.freshSnapshot(for: seedShow.id, asOf: now(), region: region) {
            apply(snapshot)
        }
    }

    /// Only called from `init`, before the first frame, so changing the hero here never swaps a
    /// drawn image.
    private func apply(_ snapshot: ShowDetailSnapshot) {
        // Library seeds carry a poster but no backdrop; the snapshot's backdrop is the better hero.
        if Self.usable(show.backdropPath) == nil, let backdrop = Self.usable(snapshot.show.backdropPath) {
            (heroArtworkPath, heroArtworkIsBackdrop) = (backdrop, true)
        } else if heroArtworkPath == nil {
            (heroArtworkPath, heroArtworkIsBackdrop) = Self.artwork(for: snapshot.show)
        }
        show = snapshot.show
        seasonEpisodesByNumber = snapshot.episodesBySeason
        lastRefreshAt = snapshot.lastRefreshAt
        let availability = snapshot.watchAvailability.flatMap { matchesRegion($0) ? $0 : nil }
        watchAvailability = availability
        selectedSeasonNumber = ShowDetailPresentation.defaultSeason(for: snapshot.show, now: now())
        hasLoaded = true
        isCheckingDetails = false
        contentReady = true
        providersSettled = availability != nil
        reveal()
    }

    /// False for services listed for a country other than the current region. Unconfirmed
    /// availability carries no country and always matches.
    private func matchesRegion(_ availability: WatchAvailability) -> Bool {
        guard let region, case let .regional(country, _, _) = availability else { return true }
        return ShowDetailRefusal.validRegion(region) == country
    }

    /// The region changed while the screen is open: drop the old country's services and look
    /// them up again for the new one.
    func regionDidChange(to newRegion: String, using repository: any ShowRepository) async {
        guard newRegion != region else { return }
        region = newRegion
        // A lookup for the old region may still be running; it is ignored when it finishes.
        providerTask = nil
        watchAvailability = nil
        providerLookupFailed = false
        await loadWatchAvailability(using: repository, force: true)
    }

    private func reveal() {
        guard !isRevealed else { return }
        whereToWatchStartsOpen = watchAvailability?.providers.isEmpty == false
        isRevealed = true
    }

    private func revealIfReady() {
        if contentReady, providersSettled { reveal() }
    }

    /// The opening hold's time limit. Call from the screen's `.task`; when it runs out before the
    /// data is ready, the sections appear with placeholders and fill in place.
    func holdForReveal() async {
        guard !isRevealed else { return }
        let limit = Self.revealLimit.components
        let nanoseconds = UInt64(limit.seconds) * 1_000_000_000 + UInt64(limit.attoseconds / 1_000_000_000)
        do {
            try await sleep(nanoseconds)
        } catch {
            return
        }
        reveal()
    }

    var releasedSeasons: [ShowSeason] {
        WatchGuideRelease.regularSeasons(for: show).filter { $0.airDate.map { AirDay.isOut($0, asOf: .now) } != false }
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

    /// What the page says that would be news in the Library, by `LibraryNews.topics`.
    var newsTopics: Set<String> {
        let latest = verifiedSeasons.last?.number
        return LibraryNews.topics(
            for: show, latestComplete: latest,
            completedOn: latest.flatMap { seasonEpisodesByNumber[$0] }.flatMap(WatchGuideRelease.completionDay), asOf: now()
        )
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
        guard force else {
            await performLoad(using: repository, force: false)
            return
        }
        // SwiftUI cancels a `.refreshable` action when the view updates mid-refresh (this load
        // publishes `isLoading` right away), which used to drop the refreshed detail and seasons.
        // A refresh the person asked for runs to completion in its own task.
        await Task { await self.performLoad(using: repository, force: true) }.value
    }

    private func performLoad(using repository: any ShowRepository, force: Bool) async {
        while isLoading, !Task.isCancelled {
            let id = UUID()
            let (completion, waiter) = AsyncStream<Void>.makeStream()
            loadWaiters[id] = waiter
            var events = completion.makeAsyncIterator()
            _ = await events.next()
            loadWaiters.removeValue(forKey: id)
        }

        let start = now()
        if !force, hasStartedLoad, retryHold.isHeld(at: start) {
            // A first load cancelled after a 429 never cleared the checking state; this one won't
            // fetch, so settle it here or the facts would read "checking" until a refresh.
            if !hasLoaded {
                isCheckingDetails = false
                contentReady = true
                revealIfReady()
            }
            return
        }
        let expired = WatchGuideRelease.automaticRefreshDue(show, lastRefresh: lastRefreshAt, asOf: start)
        guard !Task.isCancelled, !hasLoaded || force || expired else { return }
        // Loaded episodes stay on screen until replacements arrive; a refresh refetches them.
        let refetch = force || expired
        if refetch {
            failedSeasons.removeAll()
            hasLoaded = false
        }
        hasStartedLoad = true
        isLoading = true
        defer {
            isLoading = false
            for waiter in loadWaiters.values { waiter.finish() }
            loadWaiters.removeAll()
            if !Task.isCancelled {
                isCheckingDetails = false
                contentReady = true
                revealIfReady()
            }
        }
        detailLookupFailed = false
        // The saved copy shown after a failed fetch isn't a refresh: the next activation retries
        // (after any Retry-After hold), and "couldn't refresh" stays for never-loaded shows only.
        var servedSavedCopy = false

        do {
            let refresh = try await repository.refreshShowDetail(showID: show.id)
            guard !Task.isCancelled else { return }
            show = refresh.show
            if heroArtworkPath == nil {
                (heroArtworkPath, heroArtworkIsBackdrop) = Self.artwork(for: refresh.show)
            }
            if let fallbackError = refresh.fallbackError {
                servedSavedCopy = true
                noteRateLimit(fallbackError)
            } else {
                lastRefreshAt = now()
            }
        } catch {
            noteRateLimit(error)
            guard !Task.isCancelled else { return }
            detailLookupFailed = true
        }

        let seasonNumbers = releasedSeasons.map(\.seasonNumber)
        // Drop episodes of seasons the refreshed detail no longer lists. Upcoming seasons the
        // viewer opened keep theirs; they never count toward readiness.
        let listed = Set(WatchGuideRelease.regularSeasons(for: show).map(\.seasonNumber))
        if seasonEpisodesByNumber.keys.contains(where: { !listed.contains($0) }) {
            seasonEpisodesByNumber = seasonEpisodesByNumber.filter { listed.contains($0.key) }
        }
        if !listed.contains(selectedSeasonNumber ?? -1) {
            selectedSeasonNumber = ShowDetailPresentation.defaultSeason(for: show, now: now())
        }
        selectAlertSeason()

        // Fetch the latest seasons and season 1 first. A bounded batch keeps long-running shows responsive.
        let prioritized = Array(Set(seasonNumbers.suffix(3)).union(seasonNumbers.filter { $0 == seasonNumbers.first || $0 == alertSeason })).sorted(by: >)
        var refused = await withTaskGroup(of: Bool.self) { group in
            for number in prioritized {
                group.addTask { await self.loadEpisodes(for: number, using: repository, force: refetch) }
            }
            return await group.contains(true)
        }
        // Detail and the first batch are in: shows with up to 8 seasons are complete, and the rest
        // fill in below the fold. The reveal also waits for providers (see `revealIfReady`).
        if !Task.isCancelled {
            contentReady = true
            revealIfReady()
        }
        // The default selection can be an upcoming season (a show whose only listed season hasn't
        // premiered). It isn't in the released set, so load it here, after the reveal, or its
        // placeholder rows would never resolve.
        if let selected = selectedSeasonNumber, !seasonNumbers.contains(selected), !refused, !Task.isCancelled {
            refused = await loadEpisodes(for: selected, using: repository, force: refetch)
        }
        // After a 429 or 503, stop instead of spending more of the allowance.
        for number in seasonNumbers.reversed() where !prioritized.contains(number) && !refused {
            guard !Task.isCancelled else { return }
            refused = await loadEpisodes(for: number, using: repository, force: refetch)
        }
        hasLoaded = !Task.isCancelled && !refused && !detailLookupFailed && !servedSavedCopy && failedSeasons.isEmpty
        if hasLoaded {
            storeSnapshot()
        } else if !Task.isCancelled {
            snapshots?.remove(showID: show.id)
        }
    }

    private func storeSnapshot() {
        guard let snapshots, hasLoaded, failedSeasons.isEmpty else { return }
        snapshots.store(ShowDetailSnapshot(
            show: show,
            episodesBySeason: seasonEpisodesByNumber,
            lastRefreshAt: lastRefreshAt,
            watchAvailability: watchAvailability,
            region: region
        ))
    }

    func selectSeason(_ number: Int, using repository: any ShowRepository) async {
        alertSeason = nil
        selectedSeasonNumber = number
        await loadEpisodes(for: number, using: repository, force: failedSeasons.contains(number))
    }

    /// Selects the season a tapped alert was about, now or once the details list it. The number
    /// comes from outside the app, so one the show doesn't list changes nothing.
    func openAlertSeason(_ number: Int, using repository: any ShowRepository) async {
        alertSeason = number
        guard selectAlertSeason() else { return }
        // In a task of its own, or leaving the page or tapping the next alert would cancel the request.
        _ = await Task { await self.loadEpisodes(for: number, using: repository, force: self.failedSeasons.contains(number)) }.value
    }

    @discardableResult
    private func selectAlertSeason() -> Bool {
        guard let alertSeason, WatchGuideRelease.regularSeasons(for: show).contains(where: { $0.seasonNumber == alertSeason })
        else { return false }
        selectedSeasonNumber = alertSeason
        return true
    }

    /// The person moved the page. A season they may be looking at by now isn't changed any more.
    func pageWasScrolled() {
        if alertSeason != nil, selectedSeasonNumber != nil { alertSeason = nil }
    }

    func loadWatchAvailability(using repository: any ShowRepository, force: Bool = false) async {
        if let providerTask {
            await providerTask.value
            return
        }
        guard watchAvailability == nil || force else { return }

        isLoadingProviders = true
        let id = show.id
        let lookupRegion = region
        let lookup = Task {
            let result: Result<WatchAvailability, any Error>
            do {
                result = .success(try await repository.watchAvailability(showID: id))
            } catch {
                result = .failure(error)
            }
            // The region changed while this lookup ran; the lookup for the new region owns the state.
            guard lookupRegion == region else { return }
            switch result {
            case let .success(availability) where matchesRegion(availability):
                watchAvailability = availability
                providerLookupFailed = false
                storeSnapshot()
            case .success:
                // Answered for a country that is no longer chosen. Not stored; the region change
                // that caused it starts a lookup for the new country.
                watchAvailability = .unconfirmed
                providerLookupFailed = false
            case .failure:
                watchAvailability = nil
                providerLookupFailed = true
            }
            isLoadingProviders = false
            providerTask = nil
            providersSettled = true
            revealIfReady()
        }
        providerTask = lookup
        await lookup.value
    }

    /// Returns true when the source refused (429 or 503), so callers stop loading more seasons.
    @discardableResult
    private func loadEpisodes(for number: Int, using repository: any ShowRepository, force: Bool) async -> Bool {
        guard (force || seasonEpisodesByNumber[number] == nil), seasonsInFlight.insert(number).inserted else { return false }
        defer { seasonsInFlight.remove(number) }
        do {
            let episodes = try await repository.seasonEpisodes(showID: show.id, seasonNumber: number)
            guard !Task.isCancelled else { return false }
            seasonEpisodesByNumber[number] = episodes.sorted { $0.episodeNumber < $1.episodeNumber }
            failedSeasons.remove(number)
            return false
        } catch {
            noteRateLimit(error)
            guard !Task.isCancelled else { return false }
            failedSeasons.insert(number)
            return ShowDetailRefusal.stopsSeasonLoop(error)
        }
    }

    /// The backdrop, or the poster when there's no backdrop.
    private static func artwork(for show: Show) -> (path: String?, isBackdrop: Bool) {
        if let backdrop = usable(show.backdropPath) { return (backdrop, true) }
        return (usable(show.posterPath), false)
    }

    /// A path the cover can actually load: bundled sample art or a valid TMDB path. An invalid
    /// backdrop falls through to the poster instead of leaving the cover blank.
    private static func usable(_ path: String?) -> String? {
        path.flatMap { WatchGuideArtwork.sampleAsset(path: $0, wide: true) != nil || TMDBImagePath.isValid($0) ? $0 : nil }
    }

    private func noteRateLimit(_ error: any Error) {
        guard let delay = ShowDetailRefusal.automaticRetryDelay(after: error) else { return }
        retryHold.extend(until: now().addingTimeInterval(delay))
    }
}

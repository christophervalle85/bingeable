import Foundation
import Testing
@testable import bingeable

struct WatchAvailabilityOrderingTests {
    private let country = "CA"
    private let source = URL(string: "https://www.themoviedb.org/tv/1/watch?locale=CA")

    private func availability(_ ids: [Int]) -> WatchAvailability {
        .regional(country: country, providers: ids.map { WatchProvider(id: $0, name: "Service \($0)", logoPath: nil) }, link: source)
    }

    @Test func subscriptionsLeadWithoutRemovingAnyLocalOffers() {
        let original = availability([386, 15, 8, 9])
        #expect(original.prioritizing([9, 15, 337]) == availability([15, 9, 386, 8]))
        #expect(original.prioritizing([386, 15, 8, 9]) == original)
        #expect(original.prioritizing([]) == original)
        #expect(original.prioritizing([337]) == original)
    }

    @Test func preferencesCannotSupplyMissingRegionalAvailability() {
        let empty = availability([])
        #expect(empty.prioritizing([8]) == empty)
        #expect(WatchAvailability.unconfirmed.prioritizing([8]) == .unconfirmed)
    }
}

extension WatchAvailabilityOrderingTests {
    private actor PausedProviderRepository: ShowRepository {
        let started: AsyncStream<Void>.Continuation
        var response: CheckedContinuation<WatchAvailability, Never>?
        private(set) var requests = 0

        init(started: AsyncStream<Void>.Continuation) { self.started = started }

        func watchAvailability(showID: Int) async throws -> WatchAvailability {
            requests += 1
            guard requests == 1 else { throw TMDBError.invalidResponse }
            return await withCheckedContinuation {
                response = $0
                started.yield(())
            }
        }
        func complete(with availability: WatchAvailability) { response?.resume(returning: availability); response = nil }

        func trendingShows() async throws -> [Show] { [] }
        func popularShows() async throws -> [Show] { [] }
        func searchShows(query: String) async throws -> [Show] { [] }
        func showDetail(showID: Int) async throws -> Show { throw TMDBError.invalidResponse }
        func watchProviders(showID: Int) async throws -> [WatchProvider] { [] }
        func clearCache() async {}
    }

    @MainActor @Test func forceRefreshWaitsForTheAlreadyRunningRegionalLookup() async {
        let (events, started) = AsyncStream<Void>.makeStream()
        let repository = PausedProviderRepository(started: started)
        let seed = Show(id: 1, name: "Test", posterPath: nil, overview: "", genres: [], status: nil,
                        lastAirDate: nil, nextEpisodeAirDate: nil, airedEpisodeCount: nil)
        let model = ShowDetailViewModel(seedShow: seed)
        let opening = Task { await model.loadWatchAvailability(using: repository) }
        var signals = events.makeAsyncIterator()
        _ = await signals.next()
        opening.cancel()

        var refreshCompleted = false
        let refresh = Task.immediate { @MainActor in
            await model.loadWatchAvailability(using: repository, force: true)
            refreshCompleted = true
        }
        #expect(!refreshCompleted)
        #expect(model.isLoadingProviders)
        let result = availability([9, 8])
        await repository.complete(with: result)
        await opening.value
        await refresh.value
        #expect(refreshCompleted)
        #expect(!model.isLoadingProviders)
        #expect(model.watchAvailability == result)
        #expect(!model.providerLookupFailed)
        #expect(await repository.requests == 1)
    }
}

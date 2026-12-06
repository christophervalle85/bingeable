import Foundation
import Combine
import SwiftUI

@MainActor
final class AppContainer: ObservableObject {
    let sessionManager: SessionManager
    let showRepository: any ShowRepository
    let librarySyncService: any LibrarySyncServicing
    let discoverCatalogRepository: (any DiscoverCatalogServing)?
    let discoverBrowseRepository: (any DiscoverBrowseServing)?
    let searchCatalogRepository: (any SearchCatalogServing)?
    let regionCode: String
    let hasTMDBAPIKey: Bool

    init() {
        self.discoverCatalogRepository = AppConfiguration.discoverUsesFirestore ? FirestoreDiscoverCatalogRepository() : nil
        self.discoverBrowseRepository = AppConfiguration.discoverUsesFirestore ? FirestoreDiscoverBrowseRepository() : nil
        self.searchCatalogRepository = AppConfiguration.searchUsesCatalog ? SearchCatalogRepository() : nil
        let regionProvider = DeviceRegionProvider()
        self.regionCode = regionProvider.regionCode

        self.sessionManager = SessionManager()
        let environment = ProcessInfo.processInfo.environment
        let useFixtureRepositoryForUITests = environment["UI_TEST_USE_FIXTURE_REPOSITORY"] == "1"
        let useLocalOnlySync = useFixtureRepositoryForUITests || AppConfiguration.isRunningInPreviewHost
        self.librarySyncService = useLocalOnlySync ? NoopLibrarySyncService() : FirestoreLibrarySyncService()

        if useFixtureRepositoryForUITests
            || (AppConfiguration.isRunningInPreviewHost && AppConfiguration.discoverPreviewUseFixtureRepository) {
            self.showRepository = PreviewShowRepository(
                includeRegionalOffers: useFixtureRepositoryForUITests && environment["UI_TEST_REGIONAL_OFFERS"] == "1"
            )
            self.hasTMDBAPIKey = false
        } else {
            let detailCache = ShowDetailCache()
            let client = TMDBClient(apiKey: AppConfiguration.tmdbAPIKey)
            self.showRepository = TMDBShowRepository(
                client: client,
                detailSource: Self.makeDetailSource(
                    usesCatalog: AppConfiguration.showDetailUsesCatalog,
                    regionCode: regionProvider.regionCode
                ),
                detailCache: detailCache,
                regionProvider: regionProvider
            )
            self.hasTMDBAPIKey = AppConfiguration.tmdbAPIKey?.isEmpty == false
        }
    }

    /// The `showDetail` function when the flag is on; nil keeps the repository on its TMDB client.
    nonisolated static func makeDetailSource(usesCatalog: Bool, regionCode: String) -> (any ShowDetailSource)? {
        usesCatalog ? CatalogShowDetailClient(region: regionCode) : nil
    }
}

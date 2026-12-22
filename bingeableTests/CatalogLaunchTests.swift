#if DEBUG
import Foundation
import Testing
@testable import bingeable

@MainActor
struct CatalogLaunchTests {
    private let development = "bingeable-b8e5e"
    private let saved = CatalogPreferences(sample: true, logging: true)

    @Test func diagnosticsOnlyReportKnownErrors() {
        let unknown = NSError(domain: "test", code: 12345, userInfo: [NSLocalizedDescriptionKey: "private"])
        #expect(DiscoverBrowseOperation.diagnosticCode(for: unknown) == "other")
        #expect(DiscoverBrowseOperation.diagnosticCode(for: DiscoverCatalogError.unreachable) == "unreachable")
        #expect(DiscoverBrowseOperation.diagnosticCode(for: CancellationError()) == "cancelled")
        #expect(DiscoverBrowseOperation.diagnosticCode(for: nil) == "ok")
    }

    @Test func ordinaryDebugLaunchUsesHostedCatalog() {
        let launch = CatalogLaunch.resolve(project: development, environment: [:], isolated: false,
                                           preferences: CatalogPreferences())
        #expect(launch.mode == .live)
        #expect(launch.discover && launch.search && launch.detail)
        #expect(!launch.logging && !launch.sourceLocked)
    }

    @Test(arguments: ["1", "true", " YES ", "on", "0", "false", "no", "OFF", "maybe", "  "])
    func detailOverride(_ raw: String) {
        let launch = CatalogLaunch.resolve(project: development, environment: ["DETAIL_USE_CATALOG": raw],
                                           isolated: false, preferences: saved)
        if ["maybe", "  "].contains(raw) {
            #expect(launch.mode == .sample)
        } else {
            #expect(launch.sourceLocked)
            #expect(launch.detail == ["1", "true", " YES ", "on"].contains(raw))
        }
    }

    @Test func projectGuardPrecedesOverrides() {
        for project in [nil, "other-project"] {
            let launch = CatalogLaunch.resolve(project: project,
                environment: ["DISCOVER_USE_FIRESTORE": "1", "SEARCH_USE_CATALOG": "1", "DETAIL_USE_CATALOG": "1"],
                isolated: false, preferences: CatalogPreferences())
            let sample = CatalogLaunch.resolve(project: project, environment: ["SEARCH_USE_CATALOG": "1"],
                                               isolated: false, preferences: saved)
            #expect(sample.mode == .sample && !sample.liveAvailable)
            #expect(launch.mode == .unavailable)
            #expect(!launch.discover && !launch.search && !launch.detail)
        }
    }

    @Test func fixturesOnlyAllowExplicitLocalServices() {
        var env = ["UI_TEST_USE_FIXTURE_REPOSITORY": "1", "DISCOVER_USE_FIRESTORE": "1",
                   "SEARCH_USE_CATALOG": "1", "DETAIL_USE_CATALOG": "1"]
        func resolve(_ isolated: Bool = false) -> CatalogLaunch {
            CatalogLaunch.resolve(project: development, environment: env, isolated: isolated, preferences: saved)
        }
        let fixture = resolve()
        #expect(fixture.preferencesLocked && !fixture.logging)
        #expect(fixture.readinessDirectory != LibraryReadinessStore.defaultDirectory)
        #expect(!fixture.discover && !fixture.search && !fixture.detail)
        env["FIRESTORE_USE_EMULATOR"] = "1"
        #expect(resolve().discover && !resolve().search)
        env["FIRESTORE_EMULATOR_HOST"] = "example.invalid"
        env["FUNCTIONS_USE_EMULATOR"] = "1"
        #expect(!resolve().discover && resolve().search && !resolve().detail)
        #expect(!resolve(true).search)
    }

    @Test func preferencesTakeEffectOnRelaunchAndResetOnlyTheirOwnKey() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: "unrelated")
        func launch() -> CatalogLaunch {
            CatalogLaunch.resolve(project: development, environment: [:], isolated: false,
                                  preferences: CatalogPreferences.load(from: defaults))
        }
        let original = launch()
        saved.save(to: defaults)
        #expect(original.mode == .live && !original.logging)
        let updated = launch()
        #expect(updated.mode == .sample && updated.logging)
        #expect(original.readinessDirectory == LibraryReadinessStore.defaultDirectory)
        #expect(updated.readinessDirectory != original.readinessDirectory)
        #expect(!updated.discover && !updated.search && !updated.detail)
        CatalogPreferences.reset(in: defaults)
        #expect(launch().mode == .live && !launch().logging)
        #expect(defaults.bool(forKey: "unrelated"))
        defaults.set(Data("invalid".utf8), forKey: "debug.catalog.v1")
        #expect(launch().mode == .live && !launch().logging)
    }

    @Test func authEmulatorCannotSelectDirectProvider() async throws {
        let env = ["FIREBASE_AUTH_USE_EMULATOR": "1", "TMDB_API_KEY": "unused"]
        for project in [development, "other-project"] {
            let launch = CatalogLaunch.resolve(project: project, environment: env, isolated: false, preferences: saved)
            let local = try #require(launch.localRepository())
            let titles = try await local.trendingShows()
            #expect(titles.map(\.id) == PilotCatalog.shows.map(\.id))
            #expect(!launch.detail && !launch.search && !launch.discover)
        }
    }

    @Test func bundledCatalogUsesOnlyCapturedTitlesAndEpisodes() async throws {
        let repository = BundledShowRepository(available: true)
        let titles = try await repository.trendingShows()
        #expect(titles.count == 4)
        let first = try #require(titles.first)
        let results = try await repository.searchShows(query: first.name)
        #expect(results.contains { $0.id == first.id })
        let detail = try await repository.showDetail(showID: first.id)
        #expect(detail.sampleSnapshotDate != nil)
        let season = try #require(PilotCatalog.episodes[first.id]?.keys.first)
        let episodes = try await repository.seasonEpisodes(showID: first.id, seasonNumber: season)
        #expect(!episodes.isEmpty)
        await #expect(throws: URLError.self) { try await repository.showDetail(showID: -1) }
        await #expect(throws: URLError.self) { try await BundledShowRepository(available: false).popularShows() }
    }
}
#endif

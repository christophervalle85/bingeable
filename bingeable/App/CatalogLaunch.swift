#if DEBUG
import Foundation
import OSLog

struct CatalogPreferences: Codable, Equatable {
    var sample = false
    var logging = false
    private static let key = "debug.catalog.v1"

    static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return value
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }

    static func reset(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key)
    }
}

/// Frozen before any repositories or credentials are created.
struct CatalogLaunch {
    enum Mode: String {
        case live = "Live"
        case sample = "Sample"
        case unavailable = "Unavailable"
        case fixtures = "Fixtures"
        case override = "Launch override"
    }

    let mode: Mode
    enum Environment: String {
        case development = "Development"
        case missing = "Not configured"
        case unexpected = "Unexpected project"
        case emulated = "Local emulators"
    }

    let target: Environment
    var environmentLabel: String { target.rawValue }
    let discover: Bool
    let search: Bool
    let detail: Bool
    let logging: Bool
    let preferencesLocked: Bool
    var sourceLocked: Bool { preferencesLocked || mode == .override }
    var sourceLabel: String { mode.rawValue }
    var usesLocalData: Bool { mode == .sample || mode == .unavailable }

    /// A locked test session can use explicit emulator clients, never the direct provider.
    func localRepository() -> BundledShowRepository? {
        guard usesLocalData || (preferencesLocked && !detail) else { return nil }
        return BundledShowRepository(available: mode != .unavailable)
    }

    var readinessDirectory: URL {
        let base = LibraryReadinessStore.defaultDirectory
        guard usesLocalData || preferencesLocked else { return base }
        return base.deletingLastPathComponent().appendingPathComponent(
            preferencesLocked ? "TestLibraryReadiness" : "SampleLibraryReadiness", isDirectory: true)
    }

    var liveAvailable: Bool { target == .development }

    static let current: Self = {
        let launch = resolve(
            project: FirebaseBootstrap.catalogProjectID,
            environment: ProcessInfo.processInfo.environment,
            isolated: AppConfiguration.isRunningInPreviewHost || AppConfiguration.isRunningUnderXCTest,
            preferences: CatalogPreferences.load()
        )
        if launch.logging {
            let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "bingeable", category: "Catalog")
            log.info("Source \(launch.sourceLabel, privacy: .public), Discover \(launch.discover), Search \(launch.search), Detail \(launch.detail)")
        }
        return launch
    }()

    static func resolve(project: String?, environment: [String: String], isolated: Bool,
                        preferences: @autoclosure () -> CatalogPreferences) -> Self {
        func flag(_ name: String) -> Bool? {
            AppConfiguration.boolean(environment[name])
        }
        let development = project == "bingeable-b8e5e"
        let target: Environment = development ? .development : project == nil ? .missing : .unexpected
        let fixture = environment["UI_TEST_USE_FIXTURE_REPOSITORY"] == "1"
        let firestore = flag("FIRESTORE_USE_EMULATOR") == true
        let functions = flag("FUNCTIONS_USE_EMULATOR") == true
        let emulated = firestore || functions || flag("FIREBASE_AUTH_USE_EMULATOR") == true
        let discover = flag("DISCOVER_USE_FIRESTORE")
        let search = flag("SEARCH_USE_CATALOG")
        let detail = flag("DETAIL_USE_CATALOG")
        if isolated || fixture || emulated {
            let host = environment["FIRESTORE_EMULATOR_HOST"] ?? "127.0.0.1"
            let local = ["localhost", "127.0.0.1", "[::1]"].contains(host)
            return Self(mode: fixture || isolated ? .fixtures : .override,
                        target: emulated ? .emulated : target,
                        discover: !isolated && firestore && local && discover == true,
                        search: !isolated && functions && search == true,
                        detail: !isolated && !fixture && functions && detail == true,
                        logging: false, preferencesLocked: true)
        }
        let saved = preferences()
        let overridden = discover != nil || search != nil || detail != nil
        if saved.sample && (!overridden || !development) {
            return Self(mode: .sample, target: target, discover: false, search: false,
                        detail: false, logging: saved.logging, preferencesLocked: false)
        }
        guard development else {
            return Self(mode: .unavailable, target: target, discover: false, search: false,
                        detail: false, logging: saved.logging, preferencesLocked: false)
        }
        return Self(mode: overridden ? .override : .live, target: target,
                    discover: discover ?? true, search: search ?? true, detail: detail ?? true,
                    logging: saved.logging, preferencesLocked: false)
    }
}

/// Never consult the live detail cache or a configured API key in sample mode.
nonisolated struct BundledShowRepository: ShowRepository {
    let available: Bool

    func trendingShows() async throws -> [Show] {
        guard available else { throw URLError(.notConnectedToInternet) }
        return PilotCatalog.shows
    }

    func popularShows() async throws -> [Show] { try await trendingShows() }

    func searchShows(query: String) async throws -> [Show] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return [] }
        return try await trendingShows().filter {
            $0.name.localizedCaseInsensitiveContains(term) || $0.overview.localizedCaseInsensitiveContains(term)
        }
    }

    func showDetail(showID: Int) async throws -> Show {
        guard let show = try await trendingShows().first(where: { $0.id == showID }) else {
            throw URLError(.resourceUnavailable)
        }
        return show
    }

    func seasonEpisodes(showID: Int, seasonNumber: Int) async throws -> [ShowEpisode] {
        guard available else { return [] }
        return PilotCatalog.episodes[showID]?[seasonNumber] ?? []
    }

    func watchProviders(showID: Int) async throws -> [WatchProvider] { [] }
    func clearCache() async {}
}
#endif

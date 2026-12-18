import Foundation
import Testing
@testable import bingeable

/// The Region choice: stored override, fallback to the iPhone's region, and the country list.
@MainActor
struct RegionSettingsTests {
    @Test("A chosen region persists and the provider reads it; clearing it falls back to the iPhone's region")
    func overridePersistsAndFallsBack() throws {
        let defaults = try IsolatedDefaults()
        let settings = RegionSettings(defaults: defaults.store, deviceRegion: { "US" })
        let provider = StoredRegionProvider(defaults: defaults.store)

        #expect(settings.override == nil)
        #expect(settings.effectiveRegion == "US")
        #expect(provider.regionCode == RegionPreference.deviceRegion)

        #expect(settings.setOverride("in"))
        #expect(settings.override == "IN")
        #expect(settings.effectiveRegion == "IN")
        #expect(settings.deviceRegion == "US")
        #expect(provider.regionCode == "IN")

        // A new launch reads the stored choice.
        let relaunched = RegionSettings(defaults: defaults.store, deviceRegion: { "US" })
        #expect(relaunched.override == "IN")
        #expect(relaunched.effectiveRegion == "IN")

        #expect(relaunched.setOverride(nil))
        #expect(relaunched.override == nil)
        #expect(relaunched.effectiveRegion == "US")
        #expect(provider.regionCode == RegionPreference.deviceRegion)
        #expect(defaults.store.object(forKey: RegionPreference.overrideKey) == nil)
    }

    @Test("Reset goes back to the iPhone's region")
    func resetClearsOverride() throws {
        let defaults = try IsolatedDefaults()
        let settings = RegionSettings(defaults: defaults.store, deviceRegion: { "GB" })
        settings.setOverride("JP")
        settings.reset()
        #expect(settings.override == nil)
        #expect(settings.effectiveRegion == "GB")
        #expect(StoredRegionProvider(defaults: defaults.store).regionCode == RegionPreference.deviceRegion)
    }

    @Test("Codes that aren't two ASCII letters are rejected and change nothing",
          arguments: ["419", "", "USA", "1A", "U", "É S"])
    func invalidCodeRejected(_ code: String) throws {
        let defaults = try IsolatedDefaults()
        let settings = RegionSettings(defaults: defaults.store, deviceRegion: { "US" })
        settings.setOverride("FR")

        #expect(!settings.setOverride(code))
        #expect(settings.override == "FR")
        #expect(defaults.store.string(forKey: RegionPreference.overrideKey) == "FR")
    }

    @Test("A stored value that isn't a valid region counts as no choice")
    func invalidStoredValueIgnored() throws {
        let defaults = try IsolatedDefaults()
        defaults.store.set("419", forKey: RegionPreference.overrideKey)
        #expect(RegionSettings(defaults: defaults.store, deviceRegion: { "US" }).override == nil)
        #expect(StoredRegionProvider(defaults: defaults.store).regionCode == RegionPreference.deviceRegion)
    }

    @Test("The country list has only two-letter codes, once each, sorted by name")
    func countryListIsAlpha2() {
        let english = Locale(identifier: "en_US")
        let countries = RegionSettings.countries(locale: english)
        let codes = countries.map(\.code)

        #expect(countries.count > 200)
        #expect(codes.allSatisfy { ShowDetailRefusal.validRegion($0) == $0 })
        #expect(Set(codes).count == codes.count)
        #expect(!codes.contains("419"))
        #expect(!codes.contains("EU"))
        #expect(!codes.contains("UN"))
        #expect(codes.contains("IN"))
        #expect(codes.contains("US"))
        #expect(countries.first { $0.code == "IN" }?.name == "India")
        let names = countries.map(\.name)
        #expect(zip(names, names.dropFirst()).allSatisfy { $0.localizedStandardCompare($1) != .orderedDescending })
    }
}

/// Region read at request time by the repository and the catalog client.
@MainActor
struct RegionRequestTests {
    @Test("Two regions for one show make two provider requests, even while the first is in flight")
    func providersPerShowAndRegion() async throws {
        let region = MutableRegion("US")
        let gate = ManualSleeper()
        let source = RecordingProviderSource(gate: gate)
        let repository = TMDBShowRepository(
            client: TMDBClient(apiKey: nil),
            detailSource: source,
            detailCache: ShowDetailCache(fileManager: IsolatedCacheDirectory()),
            regionProvider: region
        )

        let first = Task { try await repository.watchAvailability(showID: 42) }
        await gate.waitForRequests(1)
        region.set("IN")
        let second = Task { try await repository.watchAvailability(showID: 42) }
        await gate.waitForRequests(2)
        await gate.releaseAll()

        let us = try await first.value
        let india = try await second.value
        #expect(source.regions == ["US", "IN"])
        guard case let .regional(usCountry, _, _) = us, case let .regional(indiaCountry, _, _) = india else {
            Issue.record("Expected regional availability, got \(us) and \(india)")
            return
        }
        #expect(usCountry == "US")
        #expect(indiaCountry == "IN")
    }

    @Test("The catalog client sends the region chosen at request time")
    func catalogClientSendsCurrentRegion() async throws {
        let region = MutableRegion("US")
        let recorder = BodyRecorder()
        let client = CatalogShowDetailClient(
            endpoint: URL(string: "http://127.0.0.1:5001/demo-bingeable/us-central1/showDetail")!,
            regionProvider: region,
            send: { request in
                recorder.record(request.httpBody)
                throw URLError(.notConnectedToInternet)
            }
        )

        _ = try? await client.showDetail(id: 7)
        region.set("in")
        #expect(client.detailRegion == "IN")
        _ = try? await client.showDetail(id: 7)
        region.set("419")
        #expect(client.detailRegion == "US")

        #expect(recorder.regions == ["US", "IN"])
    }

    @Test("The container's catalog source follows the region provider")
    func containerSourceFollowsProvider() throws {
        let region = MutableRegion("GB")
        let source = try #require(
            AppContainer.makeDetailSource(usesCatalog: true, regionProvider: region) as? CatalogShowDetailClient
        )
        #expect(source.detailRegion == "GB")
        region.set("BR")
        #expect(source.detailRegion == "BR")
    }
}

// MARK: - Fakes

/// A `UserDefaults` suite of its own, removed when the test ends.
private final class IsolatedDefaults {
    let store: UserDefaults
    private let name = "region-tests-\(UUID().uuidString)"

    init() throws {
        store = try #require(UserDefaults(suiteName: name))
    }

    deinit {
        store.removePersistentDomain(forName: name)
    }
}

/// A region the test can change between requests.
private final class MutableRegion: RegionProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var code: String

    init(_ code: String) { self.code = code }

    var regionCode: String { lock.withLock { code } }
    func set(_ code: String) { lock.withLock { self.code = code } }
}

/// Records the `region` of each detail request body.
private final class BodyRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var regions: [String] { lock.withLock { recorded } }

    func record(_ body: Data?) {
        guard let body,
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let region = json["region"] as? String else { return }
        lock.withLock { recorded.append(region) }
    }
}

/// A detail source whose provider lookups wait at a gate and answer for the requested region.
private final class RecordingProviderSource: ShowDetailSource, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    private let gate: ManualSleeper

    init(gate: ManualSleeper) { self.gate = gate }

    var regions: [String] { lock.withLock { recorded } }

    func showDetail(id: Int) async throws -> (TMDBShowDetailDTO, Date) { throw URLError(.notConnectedToInternet) }

    func watchProviders(id: Int, region: String) async throws -> TMDBWatchProviderResponse {
        lock.withLock { recorded.append(region) }
        try await gate.sleep(nanoseconds: 0)
        return TMDBWatchProviderResponse(results: [region: TMDBRegionProviders(flatrate: [], link: nil)])
    }

    func seasonDetail(showID: Int, seasonNumber: Int) async throws -> TMDBSeasonDetailDTO { throw URLError(.notConnectedToInternet) }
    func seasonDetails(showID: Int, seasonNumbers: [Int]) async throws -> TMDBSeasonBatchDTO { throw URLError(.notConnectedToInternet) }
}

/// Keeps the detail cache in a temporary directory of its own.
private final class IsolatedCacheDirectory: FileManager, @unchecked Sendable {
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("region-tests-\(UUID().uuidString)", isDirectory: true)

    override func urls(for directory: FileManager.SearchPathDirectory, in domainMask: FileManager.SearchPathDomainMask) -> [URL] {
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        return [self.directory]
    }
}

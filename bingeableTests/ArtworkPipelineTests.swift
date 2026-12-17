import Foundation
import Testing
@testable import bingeable

/// R3 (pipeline limits) and R4 (clearing artwork caches on account change) in docs/specs/artwork-loading-nuke.md.
@MainActor
struct ArtworkPipelineTests {
    private static let mebibyte = 1024 * 1024

    // MARK: R3 pipeline configuration

    @Test("The installed pipeline uses a 100 MiB memory cache, a 150 MiB disk cache named com.bingeable.artwork, and no URLCache")
    func installedConfiguration() {
        let expected = ArtworkPipelineSettings(
            memoryCostLimit: 100 * Self.mebibyte,
            diskCacheName: "com.bingeable.artwork",
            diskSizeLimit: 150 * Self.mebibyte,
            usesURLCache: false
        )
        #expect(ArtworkPipeline.settingsForInstalledConfiguration() == expected)
    }

    @Test("The published constants match the spec")
    func constants() {
        #expect(ArtworkPipeline.memoryCostLimit == 104_857_600)
        #expect(ArtworkPipeline.diskCacheName == "com.bingeable.artwork")
        #expect(ArtworkPipeline.diskSizeLimit == 157_286_400)
    }

    // MARK: R4 cache policy

    @Test("The guest scope string is the one LibraryStore uses")
    func guestScopeID() {
        #expect(LibraryStore.guestScopeID == "guest")
    }

    @Test("Launch, guest sign-in and repeated scopes keep the cache", arguments: [
        (nil, "guest"),    // first value at launch
        (nil, "uidA"),     // first value is already a uid
        ("guest", "uidA"), // Firebase restores the user after launch, or a guest signs in
        ("guest", "guest"),
        ("uidA", "uidA"),
    ] as [(String?, String)])
    func policyKeepsCache(previous: String?, next: String) {
        #expect(ArtworkCachePolicy.shouldClear(from: previous, to: next) == false)
    }

    @Test("Sign-out and account switch clear the cache", arguments: [
        ("uidA", "guest"), // sign-out
        ("uidA", "uidB"),  // account switch
    ] as [(String?, String)])
    func policyClearsCache(previous: String?, next: String) {
        #expect(ArtworkCachePolicy.shouldClear(from: previous, to: next) == true)
    }

    // MARK: R4 scope observer

    @Test("The observer calls the clearer exactly when the policy says so")
    func observerClearsOnlyWhenPolicySaysSo() {
        let clearer = CountingArtworkCacheClearer()
        let observer = ArtworkScopeObserver(clearer: clearer)
        let steps: [(scope: String, clearsSoFar: Int)] = [
            ("guest", 0), // launch
            ("uidA", 0),  // user restored
            ("guest", 1), // sign-out
            ("uidB", 1),  // new sign-in from guest
            ("uidC", 2),  // account switch
            ("uidC", 2),  // same scope again
        ]

        for step in steps {
            observer.scopeDidChange(to: step.scope)
            #expect(clearer.calls == step.clearsSoFar, "after scope \(step.scope)")
        }
    }

    @Test("The first scope never clears, even when it is a uid")
    func observerFirstScopeNeverClears() {
        let clearer = CountingArtworkCacheClearer()
        let observer = ArtworkScopeObserver(clearer: clearer)

        observer.scopeDidChange(to: "uidA")
        observer.scopeDidChange(to: "uidA")
        #expect(clearer.calls == 0)

        observer.scopeDidChange(to: "uidB")
        #expect(clearer.calls == 1)
    }

    @Test("Each observer tracks its own previous scope")
    func observersAreIndependent() {
        let firstClearer = CountingArtworkCacheClearer()
        let secondClearer = CountingArtworkCacheClearer()
        let first = ArtworkScopeObserver(clearer: firstClearer)
        let second = ArtworkScopeObserver(clearer: secondClearer)

        first.scopeDidChange(to: "uidA")
        second.scopeDidChange(to: "guest")
        first.scopeDidChange(to: "guest")
        second.scopeDidChange(to: "uidA")

        #expect(firstClearer.calls == 1)
        #expect(secondClearer.calls == 0)
    }
}

/// Nonisolated on purpose, so it satisfies `ArtworkCacheClearing` whether or not the app module isolates the protocol.
private final class CountingArtworkCacheClearer: ArtworkCacheClearing {
    private(set) var calls = 0

    func clearArtworkCaches() {
        calls += 1
    }
}

/// Added with the review fixes: launch wiring and the real cache clearer.
@MainActor
struct ArtworkPipelineWiringTests {
    @Test("App launch installed the artwork pipeline as the shared Nuke pipeline")
    func sharedPipelineIsInstalled() {
        let expected = ArtworkPipelineSettings(
            memoryCostLimit: 100 * 1024 * 1024,
            diskCacheName: "com.bingeable.artwork",
            diskSizeLimit: 150 * 1024 * 1024,
            usesURLCache: false
        )
        #expect(ArtworkPipeline.settingsForSharedPipeline() == expected)
    }

    @Test("The clearer removes a cached poster from memory and disk, and the new shared pipeline keeps the same settings")
    func clearerRemovesMemoryAndDiskEntries() async throws {
        let url = try #require(URL(string: "https://image.tmdb.org/t/p/w185/clear-test-\(UUID().uuidString).jpg"))
        await ArtworkPipeline.seedCachesForTesting(url: url, data: Data([0xFF, 0xD8, 0xFF]))
        let before = ArtworkPipeline.cachedEntryForTesting(url: url)
        #expect(before.inMemory && before.onDisk, "the seam should have stored the entry")

        let clearer = NukeArtworkCacheClearer()
        clearer.clearArtworkCaches()
        await clearer.lastClear?.value

        let after = ArtworkPipeline.cachedEntryForTesting(url: url)
        #expect(!after.inMemory)
        #expect(!after.onDisk)
        #expect(ArtworkPipeline.settingsForSharedPipeline() == ArtworkPipeline.settingsForInstalledConfiguration())
    }
}

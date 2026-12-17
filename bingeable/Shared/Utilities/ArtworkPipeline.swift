import Foundation
import Nuke
#if DEBUG
import UIKit
#endif

/// Plain values read back from the artwork pipeline's configuration, for tests.
nonisolated struct ArtworkPipelineSettings: Equatable {
    let memoryCostLimit: Int        // bytes
    let diskCacheName: String?      // nil if no data cache
    let diskSizeLimit: Int?         // bytes
    let usesURLCache: Bool
}

/// Sets up the shared Nuke pipeline that `WatchGuideArtwork` loads posters with.
enum ArtworkPipeline {
    static let memoryCostLimit = 100 * 1024 * 1024
    static let diskCacheName = "com.bingeable.artwork"
    static let diskSizeLimit = 150 * 1024 * 1024

    /// Built once, so `install()` and the settings readback share one `DataCache` instance.
    private static let configuration = makeConfiguration()

    /// Plain values read back from the pipeline `install()` would install.
    static func settingsForInstalledConfiguration() -> ArtworkPipelineSettings {
        settings(of: configuration)
    }

    /// Plain values read back from the pipeline that is actually shared, which
    /// shows whether `install()` ran at launch.
    static func settingsForSharedPipeline() -> ArtworkPipelineSettings {
        settings(of: ImagePipeline.shared.configuration)
    }

    /// Sets the shared Nuke pipeline; call once at launch.
    static func install() {
        ImagePipeline.shared = ImagePipeline(configuration: configuration)
    }

    private static func settings(of configuration: ImagePipeline.Configuration) -> ArtworkPipelineSettings {
        let dataCache = configuration.dataCache as? DataCache
        let urlCache = (configuration.dataLoader as? DataLoader)?.session.configuration.urlCache
        return ArtworkPipelineSettings(
            memoryCostLimit: (configuration.imageCache as? ImageCache)?.costLimit ?? 0,
            diskCacheName: dataCache?.path.lastPathComponent,
            diskSizeLimit: dataCache?.sizeLimit,
            usesURLCache: urlCache != nil
        )
    }

    /// The data cache in Caches keeps the downloaded bytes, so the URLCache layer
    /// is turned off to avoid storing every image twice.
    private static func makeConfiguration() -> ImagePipeline.Configuration {
        var configuration = ImagePipeline.Configuration.withDataCache(name: diskCacheName, sizeLimit: diskSizeLimit)
        configuration.imageCache = ImageCache(costLimit: memoryCostLimit)
        return configuration
    }
}

protocol ArtworkCacheClearing: AnyObject {
    func clearArtworkCaches()
}

/// Clears every cache that can hold artwork: the shared Nuke pipeline's memory
/// and disk caches, and `URLCache.shared`, where the old `AsyncImage` kept posters.
final class NukeArtworkCacheClearer: ArtworkCacheClearing {
    /// The clear in progress, so callers and tests can wait for it.
    private(set) var lastClear: Task<Void, Never>?

    func clearArtworkCaches() {
        lastClear = Task { [previous = lastClear] in
            await previous?.value
            await Self.clear()
        }
    }

    /// A plain `removeAll()` isn't enough: downloads still running (cards keep
    /// loading off screen) would store the old account's posters again, and the
    /// disk removal is only staged. So the old pipeline is invalidated, which
    /// cancels its tasks on `ImagePipelineActor`. Nuke marks the pipeline invalidated
    /// in the same step that cancels them, so once its snapshot reports that, nothing
    /// can store into the caches any more, and only then are they emptied and the
    /// disk change flushed.
    private static func clear() async {
        let oldPipeline = ImagePipeline.shared
        ImagePipeline.shared = ImagePipeline(configuration: oldPipeline.configuration)
        oldPipeline.invalidate()
        while !(await oldPipeline.diagnostics.snapshot().isInvalidated) {
            await Task.yield()
        }

        oldPipeline.cache.removeAll()
        await (oldPipeline.configuration.dataCache as? DataCache)?.flush()
        URLCache.shared.removeAllCachedResponses()
    }
}

/// Decides when a library scope change should wipe cached artwork, which could
/// otherwise show the next person on a shared device which shows were saved.
enum ArtworkCachePolicy {
    /// Every launch starts in the guest scope and moves to the uid once Firebase
    /// restores the user, so leaving `guest` never clears; otherwise the cache
    /// would be wiped on every launch. Leaving a uid (sign-out or account switch) does.
    static func shouldClear(from previous: String?, to next: String) -> Bool {
        guard let previous, previous != LibraryStore.guestScopeID else { return false }
        return previous != next
    }
}

@MainActor
final class ArtworkScopeObserver {
    private let clearer: any ArtworkCacheClearing
    private var previousScopeID: String?

    init(clearer: any ArtworkCacheClearing) {
        self.clearer = clearer
    }

    func scopeDidChange(to scopeID: String) {
        if ArtworkCachePolicy.shouldClear(from: previousScopeID, to: scopeID) {
            clearer.clearArtworkCaches()
        }
        previousScopeID = scopeID
    }
}

#if DEBUG
/// Test seams, so unit tests can check the caches without importing Nuke.
extension ArtworkPipeline {
    /// Puts an entry for `url` in the shared pipeline's memory cache and on disk.
    static func seedCachesForTesting(url: URL, data: Data) async {
        let pipeline = ImagePipeline.shared
        let request = ImageRequest(url: url)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }
        pipeline.cache[request] = ImageContainer(image: image)
        pipeline.cache.storeCachedData(data, for: request)
        await (pipeline.configuration.dataCache as? DataCache)?.flush()
    }

    /// Whether the shared pipeline's memory cache and disk cache hold `url`.
    static func cachedEntryForTesting(url: URL) -> (inMemory: Bool, onDisk: Bool) {
        let pipeline = ImagePipeline.shared
        let request = ImageRequest(url: url)
        let dataCache = pipeline.configuration.dataCache as? DataCache
        let fileURL = dataCache?.url(for: pipeline.cache.makeDataCacheKey(for: request))
        let onDisk = pipeline.cache.containsData(for: request)
            || fileURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        return (pipeline.cache[request] != nil, onDisk)
    }
}
#endif

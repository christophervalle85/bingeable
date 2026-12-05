import CryptoKit
import Foundation

struct CachedDiscoverBrowseManifest {
    let manifest: DiscoverBrowseManifest
    let lastCheckedAt: Date
}

@MainActor
protocol DiscoverBrowseServing {
    func cachedManifest() -> CachedDiscoverBrowseManifest?
    func refreshManifest() async throws -> CachedDiscoverBrowseManifest
    func cachedBrowsePage(for row: DiscoverBrowseManifest.Row, index: Int, publishedAt: Date) -> DiscoverBrowsePage?
    func fetchBrowsePage(for row: DiscoverBrowseManifest.Row, index: Int, publishedAt: Date) async throws -> DiscoverBrowsePage
}

@MainActor
final class FirestoreDiscoverBrowseRepository: DiscoverBrowseServing {
    private struct DiskManifest: Codable {
        let data: Data
        let checkedAt: Date
    }

    private let directory: URL
    private let now: () -> Date
    private let fetch: (String) async throws -> Data
    private var latest: CachedDiscoverBrowseManifest?

    init(directory: URL, now: @escaping () -> Date = Date.init, fetch: @escaping (String) async throws -> Data) {
        self.directory = directory
        self.now = now
        self.fetch = fetch
        if let data = read(DiscoverBrowseManifest.documentID, byteLimit: 2 * DiscoverBrowseManifest.maximumBytes),
           let disk = try? JSONDecoder().decode(DiskManifest.self, from: data),
           let manifest = try? DiscoverBrowseManifest.decode(disk.data, asOf: now()) {
            latest = CachedDiscoverBrowseManifest(manifest: manifest, lastCheckedAt: min(disk.checkedAt, now()))
        }
    }

    convenience init() {
        let source = FirestoreDiscoverDocumentSource()
        let namespace = SHA256.hash(data: Data(source.cacheKey("discover-browse-v2").utf8))
            .map { String(format: "%02x", $0) }.joined()
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.init(directory: root.appendingPathComponent(namespace, isDirectory: true), fetch: source.fetch)
    }

    func cachedManifest() -> CachedDiscoverBrowseManifest? { latest }

    func refreshManifest() async throws -> CachedDiscoverBrowseManifest {
        let data: Data
        do {
            data = try await fetch(DiscoverBrowseManifest.documentID)
        } catch DiscoverCatalogError.unpublished {
            latest = nil
            try? FileManager.default.removeItem(at: file(DiscoverBrowseManifest.documentID))
            throw DiscoverCatalogError.unpublished
        }
        let date = now()
        let manifest = try DiscoverBrowseManifest.decode(data, asOf: date)
        if let latest, latest.manifest.publishedAt > manifest.publishedAt { throw DiscoverCatalogError.olderPage }
        let entry = CachedDiscoverBrowseManifest(manifest: manifest, lastCheckedAt: date)
        latest = entry
        if let encoded = try? JSONEncoder().encode(DiskManifest(data: data, checkedAt: date)) {
            write(encoded, for: DiscoverBrowseManifest.documentID)
        }
        return entry
    }

    func cachedBrowsePage(for row: DiscoverBrowseManifest.Row, index: Int, publishedAt: Date) -> DiscoverBrowsePage? {
        guard let document = row.documentID(for: index),
              let data = read(document, byteLimit: DiscoverBrowseManifest.maximumBytes) else { return nil }
        return try? DiscoverBrowsePage.decode(data, row: row, index: index, publishedAt: publishedAt)
    }

    func fetchBrowsePage(for row: DiscoverBrowseManifest.Row, index: Int, publishedAt: Date) async throws -> DiscoverBrowsePage {
        guard let document = row.documentID(for: index), isCurrent(row, publishedAt: publishedAt) else {
            throw DiscoverCatalogError.olderPage
        }
        let data = try await fetch(document)
        guard isCurrent(row, publishedAt: publishedAt) else { throw DiscoverCatalogError.olderPage }
        let page = try DiscoverBrowsePage.decode(data, row: row, index: index, publishedAt: publishedAt)
        write(data, for: document)
        return page
    }

    private func isCurrent(_ row: DiscoverBrowseManifest.Row, publishedAt: Date) -> Bool {
        latest?.manifest.publishedAt == publishedAt && latest?.manifest.rows.contains(row) == true
    }

    private func file(_ document: String) -> URL {
        directory.appendingPathComponent(document + ".json")
    }

    private func read(_ document: String, byteLimit: Int) -> Data? {
        let file = file(document)
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= byteLimit else { return nil }
        return try? Data(contentsOf: file)
    }

    private func write(_ data: Data, for document: String) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: file(document), options: .atomic)
    }
}

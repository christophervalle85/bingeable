import Foundation
#if canImport(FirebaseFirestore)
import FirebaseFirestore
import FirebaseCore
#endif

enum DiscoverCatalogError: LocalizedError {
    case invalidPage, unavailable, unreachable, unpublished, olderPage, changedPage

    var errorDescription: String? {
        switch self {
        case .invalidPage: "The Discover catalog could not be read."
        case .unavailable: "The Discover catalog is unavailable."
        case .unreachable: "Couldn’t connect to the catalog. Check your connection."
        case .unpublished: "The Discover catalog hasn’t been published yet."
        case .olderPage: "The server returned an older Discover catalog."
        case .changedPage: "The Discover catalog has changed."
        }
    }
}

struct CachedDiscoverPage {
    let page: DiscoverCatalogPage
    let lastCheckedAt: Date
}

@MainActor
protocol DiscoverCatalogServing {
    func cachedPage() -> CachedDiscoverPage?
    func refreshPage() async throws -> CachedDiscoverPage
}

@MainActor
final class FirestoreDiscoverCatalogRepository: DiscoverCatalogServing {
    private struct DiskEntry: Codable {
        let pageData: Data
        let checkedAt: Date
    }

    private let defaults: UserDefaults
    private let cacheKey: String
    private let fetch: () async throws -> Data
    private let now: () -> Date
    private var latest: CachedDiscoverPage?

    init(cacheKey: String, defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init,
         fetch: @escaping () async throws -> Data) {
        self.defaults = defaults
        self.cacheKey = cacheKey
        self.now = now
        self.fetch = fetch
        if let data = defaults.data(forKey: cacheKey),
           let entry = try? JSONDecoder().decode(DiskEntry.self, from: data),
           let page = try? DiscoverCatalogPage.decode(entry.pageData) {
            latest = CachedDiscoverPage(page: page, lastCheckedAt: entry.checkedAt)
        }
    }

    convenience init() {
        let source = FirestoreDiscoverDocumentSource()
        self.init(cacheKey: source.cacheKey("discover-v1")) { try await source.fetch("discover-v1") }
    }

    func cachedPage() -> CachedDiscoverPage? { latest }

    func refreshPage() async throws -> CachedDiscoverPage {
        let data = try await fetch()
        let page = try DiscoverCatalogPage.decode(data)
        if let latest, latest.page.publishedAt > page.publishedAt {
            throw DiscoverCatalogError.olderPage
        }
        let checkedAt = now()
        let encoded = try JSONEncoder().encode(DiskEntry(pageData: data, checkedAt: checkedAt))
        defaults.set(encoded, forKey: cacheKey)
        let entry = CachedDiscoverPage(page: page, lastCheckedAt: checkedAt)
        latest = entry
        return entry
    }
}

@MainActor
struct FirestoreDiscoverDocumentSource {
#if canImport(FirebaseFirestore)
    private let database = FirebaseBootstrap.firestore
    private let project = FirebaseApp.app()?.options.projectID ?? "unconfigured"
#else
    private let project = "unconfigured"
#endif

    func cacheKey(_ version: String) -> String {
        let endpoint = AppConfiguration.firestoreUseEmulator
            ? "\(AppConfiguration.firestoreEmulatorHost):\(AppConfiguration.firestoreEmulatorPort)" : "hosted"
        return "\(version).\(project).\(endpoint)"
    }

    func fetch(_ document: String) async throws -> Data {
#if canImport(FirebaseFirestore)
        guard let database else { throw DiscoverCatalogError.unavailable }
        let snapshot: DocumentSnapshot
        do {
            snapshot = try await database.document("catalogPages/\(document)").getDocument(source: .server)
        } catch let error as NSError where error.domain == FirestoreErrorDomain
                    && error.code == FirestoreErrorCode.unavailable.rawValue {
            throw DiscoverCatalogError.unreachable
        }
        guard let fields = snapshot.data() else { throw DiscoverCatalogError.unpublished }
        guard JSONSerialization.isValidJSONObject(fields) else { throw DiscoverCatalogError.invalidPage }
        return try JSONSerialization.data(withJSONObject: fields, options: .withoutEscapingSlashes)
#else
        throw DiscoverCatalogError.unavailable
#endif
    }
}

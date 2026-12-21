import Foundation
import OSLog

/// One catalog read. Only public catalog coordinates and fixed diagnostic codes enter the log.
struct DiscoverBrowseOperation {
    private static let logger = Logger(subsystem: "com.kovalle.bingeable", category: "DiscoverBrowse")
    private let id = UUID().uuidString
    private let start = ContinuousClock.now
    let trigger: String
    let attempt: Int
    let row: String?
    let page: Int?

    init(trigger: String, attempt: Int, row: String? = nil, page: Int? = nil) {
        self.trigger = trigger
        self.attempt = attempt
        self.row = row
        self.page = page
    }

#if DEBUG
    static func diagnosticCode(for error: Error?) -> String {
        switch error {
        case nil: "ok"
        case let catalog as DiscoverCatalogError: String(describing: catalog)
        case is CancellationError: "cancelled"
        default: "other"
        }
    }
#endif

    func finish(publishedAt: Date?, cacheHit: Bool, error: Error? = nil, ignored: Bool = false) {
#if DEBUG
        guard CatalogLaunch.current.logging else { return }
        let code = Self.diagnosticCode(for: error)
        Self.logger.debug("Discover result=\(code, privacy: .public) cacheHit=\(cacheHit)")
#else
        let elapsed = start.duration(to: .now).components
        let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
        let code: String
        switch error {
        case nil: code = "ok"
        case let catalog as DiscoverCatalogError: code = String(describing: catalog)
        case is CancellationError: code = "cancelled"
        case let failure?: code = "sdk-\((failure as NSError).code)"
        }
        let target = row.map { "\($0)/\(page ?? -1)" } ?? "manifest"
        let publication = publishedAt?.ISO8601Format() ?? "none"
        Self.logger.debug("""
            read=\(id, privacy: .public) target=\(target, privacy: .public) \
            trigger=\(trigger, privacy: .public) attempt=\(attempt) elapsedMs=\(ms) \
            cacheHit=\(cacheHit) published=\(publication, privacy: .public) \
            result=\(code, privacy: .public) ignored=\(ignored)
            """)
#endif
    }

    static func network(isOffline: Bool?) {
#if DEBUG
        guard CatalogLaunch.current.logging else { return }
#endif
        let status = isOffline.map { $0 ? "offline" : "online" } ?? "unknown"
        logger.debug("path=\(status, privacy: .public)")
    }
}

import Foundation

/// One streaming service as the viewer thinks of it. TMDB lists plan tiers and store channels
/// under their own IDs (Netflix 8 and Netflix Standard with Ads 1796; HBO Max 1899 and
/// HBO Max Amazon Channel 1825), which read as duplicates on Show Detail.
nonisolated struct WatchServiceGroup: Identifiable, Equatable, Sendable {
    let key: String
    /// The row title: the service's name when its main listing is there, otherwise the name of
    /// what is listed ("HBO Max Amazon Channel"), so the row never claims the service itself is.
    let name: String
    let logoPath: String?
    /// The listed IDs in this group, in TMDB order.
    let providerIDs: [Int]
    /// Names of the other listed tiers and channels, e.g. "Netflix Standard with Ads".
    let variantNames: [String]
    /// Every ID known to be this service, listed or not. Matching "your services" against it
    /// means a Max subscription saved as 384 still matches a listing of 1899.
    let matchingIDs: Set<Int>

    var id: String { key }

    func isYours(_ subscribedProviderIDs: Set<Int>) -> Bool {
        !matchingIDs.isDisjoint(with: subscribedProviderIDs)
    }

    /// Pay-TV logins such as Spectrum On Demand, listed apart from streaming services.
    var isTVProviderLogin: Bool {
        providerIDs.allSatisfy { WatchServiceGrouping.tvProviderIDs.contains($0) }
    }
}

nonisolated enum WatchServiceGrouping {
    /// Known IDs per service, from a sweep of dev catalog data. Checked before the name rules.
    static let curated: [(name: String, ids: Set<Int>)] = [
        ("Netflix", [8, 1796]),
        ("HBO Max", [384, 1899, 1825])
    ]

    /// Name endings for tiers and store channels, longest first. Matching is case-insensitive.
    /// Prefixes are never matched: "Apple TV" and "Apple TV+" are different services.
    static let variantSuffixes = [
        " Roku Premium Channel",
        " Standard with Ads",
        " Apple TV Channel",
        " Basic with Ads",
        " Amazon Channel",
        " with Ads"
    ]

    /// Pay-TV provider logins.
    static let tvProviderIDs: Set<Int> = [486]

    /// Groups the listed providers, keeping TMDB order by each group's first listing.
    static func groups(for providers: [WatchProvider]) -> [WatchServiceGroup] {
        struct Draft {
            var name: String
            var members: [WatchProvider] = []
            var curatedIDs: Set<Int> = []
        }
        var drafts: [String: Draft] = [:]
        var order: [String] = []
        var seen: Set<Int> = []

        for provider in providers where seen.insert(provider.id).inserted {
            let match = curated.first { $0.ids.contains(provider.id) }
            let name = match?.name ?? baseName(provider.name)
            let key = name.lowercased()
            if drafts[key] == nil {
                drafts[key] = Draft(name: name)
                order.append(key)
            }
            drafts[key]?.members.append(provider)
            if let match { drafts[key]?.curatedIDs.formUnion(match.ids) }
        }

        return order.compactMap { key in
            guard let draft = drafts[key] else { return nil }
            // The main listing's logo when it's there, otherwise the first valid one.
            let main = draft.members.first { $0.name.caseInsensitiveCompare(draft.name) == .orderedSame }
            let logo = ([main].compactMap { $0 } + draft.members)
                .lazy.compactMap(\.logoPath).first(where: TMDBImagePath.isValid)
            let ids = draft.members.map(\.id)
            let title = main == nil ? draft.members[0].name : draft.name
            return WatchServiceGroup(
                key: key,
                name: title,
                logoPath: logo,
                providerIDs: ids,
                variantNames: draft.members.map(\.name).filter { $0.caseInsensitiveCompare(title) != .orderedSame },
                matchingIDs: draft.curatedIDs.union(ids)
            )
        }
    }

    /// Streaming groups with the viewer's services first (TMDB order otherwise), and pay-TV
    /// logins separately.
    static func arrange(
        _ providers: [WatchProvider],
        subscribedProviderIDs: Set<Int>
    ) -> (services: [WatchServiceGroup], tvProviders: [WatchServiceGroup]) {
        let all = groups(for: providers)
        let services = all.filter { !$0.isTVProviderLogin }
        let yours = services.filter { $0.isYours(subscribedProviderIDs) }
        let others = services.filter { !$0.isYours(subscribedProviderIDs) }
        return (yours + others, all.filter(\.isTVProviderLogin))
    }

    /// The name without a tier or channel ending, e.g. "Paramount Plus Apple TV Channel" →
    /// "Paramount Plus".
    static func baseName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in variantSuffixes {
            guard trimmed.count > suffix.count,
                  let range = trimmed.range(of: suffix, options: [.caseInsensitive, .anchored, .backwards]) else { continue }
            return String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
        }
        return trimmed
    }
}

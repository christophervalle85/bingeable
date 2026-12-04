import Foundation

struct DiscoverCatalogPage: Decodable {
    let schemaVersion: Int
    let publishedAt: Date
    let cards: [DiscoverCatalogCard]

    static func decode(_ data: Data) throws -> Self {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let raw = try decoder.singleValueContainer().decode(String.self)
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw) {
                return date
            }
            return try Date.ISO8601FormatStyle().parse(raw)
        }
        guard data.count <= 256 * 1024 else { throw DiscoverCatalogError.invalidPage }
        let page = try decoder.decode(Self.self, from: data)
        guard page.schemaVersion == 1, page.cards.count <= 24,
              Set(page.cards.map { $0.show.id }).count == page.cards.count else {
            throw DiscoverCatalogError.invalidPage
        }
        return page
    }
}

struct DiscoverCatalogCard: Decodable {
    let show: Show
    private let readiness: Summary?

    private enum CodingKeys: String, CodingKey {
        case showID, name, posterPath, backdropPath, overview, genres, lastAirDate
        case seasonCount, episodeCount, voteAverage, voteCount, readiness
    }

    init(from decoder: Decoder) throws {
        let card = try decoder.container(keyedBy: CodingKeys.self)
        let id = try card.decode(Int.self, forKey: .showID)
        let name = try card.decode(String.self, forKey: .name)
        guard id > 0, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DiscoverCatalogError.invalidPage
        }
        // Incompatible readiness must not hide an otherwise readable poster.
        readiness = try? card.decode(Summary.self, forKey: .readiness)
        show = try Show(
            id: id, name: name, posterPath: card.decodeIfPresent(String.self, forKey: .posterPath),
            overview: card.decodeIfPresent(String.self, forKey: .overview) ?? "",
            genres: card.decodeIfPresent([Genre].self, forKey: .genres) ?? [],
            status: readiness?.showStatus,
            lastAirDate: card.decodeIfPresent(Date.self, forKey: .lastAirDate),
            nextEpisodeAirDate: nil, airedEpisodeCount: nil,
            voteAverage: card.decodeIfPresent(Double.self, forKey: .voteAverage),
            voteCount: card.decodeIfPresent(Int.self, forKey: .voteCount),
            backdropPath: card.decodeIfPresent(String.self, forKey: .backdropPath),
            declaredSeasonCount: card.decodeIfPresent(Int.self, forKey: .seasonCount),
            declaredEpisodeCount: card.decodeIfPresent(Int.self, forKey: .episodeCount)
        )
    }

    var expiresAt: Date? { readiness?.expiresAt }

    func verifiedSeasons(asOf date: Date) -> Set<Int> {
        guard let summary = currentSummary(at: date) else { return [] }
        return Set(summary.fullSeasons)
    }

    func isFullSeries(asOf date: Date) -> Bool {
        currentSummary(at: date)?.fullSeries == true
    }

    func readinessLabel(asOf date: Date) -> String? {
        guard let summary = currentSummary(at: date) else { return nil }
        if summary.fullSeries { return "Full series" }
        switch summary.verifiedSeasonCount {
        case 0: return summary.fullSeasonCount == 0 ? "No full seasons yet" : nil
        case 1: return "1 full season"
        default: return "\(summary.verifiedSeasonCount) full seasons"
        }
    }

    private func currentSummary(at date: Date) -> Summary? {
        guard let summary = readiness, summary.ruleVersion == 1, summary.invalidatedAt == nil,
              let verified = summary.verifiedAt, verified <= summary.sourceObservedAt, summary.sourceObservedAt <= date,
              ["ended", "ongoing", "canceled", "unknown"].contains(summary.lifecycle),
              summary.fullSeasons.allSatisfy({ $0 > 0 && $0 <= (show.declaredSeasonCount ?? Int.max) }),
              summary.verifiedSeasonCount == summary.fullSeasons.count,
              summary.fullSeasonCount == nil || summary.fullSeasonCount == summary.verifiedSeasonCount else { return nil }
        let seasons = Set(summary.fullSeasons)
        guard seasons.count == summary.verifiedSeasonCount else { return nil }
        var through = 0
        while seasons.contains(through + 1) { through += 1 }
        guard through == summary.watchThroughSeason else { return nil }

        if summary.fullSeries {
            guard summary.lifecycle == "ended", summary.expiresAt == nil, through > 0, through == summary.fullSeasonCount,
                  show.declaredSeasonCount == nil || show.declaredSeasonCount == through else { return nil }
        } else if summary.expiresAt == nil {
            return nil
        }
        if let expiry = summary.expiresAt, date >= expiry { return nil }
        return summary
    }

    private struct Summary: Decodable {
        let ruleVersion: Int
        let lifecycle: String
        let fullSeasons: [Int]
        let fullSeasonCount: Int?
        let verifiedSeasonCount: Int
        let watchThroughSeason: Int
        let fullSeries: Bool
        let sourceObservedAt: Date
        let verifiedAt: Date?
        let expiresAt: Date?
        let invalidatedAt: Date?

        var showStatus: ShowStatus? {
            switch lifecycle {
            case "ended": .ended
            case "ongoing": .returningSeries
            case "upcoming": .planned
            case "canceled": .canceled
            default: nil
            }
        }
    }
}

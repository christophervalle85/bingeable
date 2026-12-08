import Foundation

struct DiscoverCatalogPage: Decodable {
    let schemaVersion: Int
    let publishedAt: Date
    let cards: [DiscoverCatalogCard]

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, publishedAt, cards
    }

    init(from decoder: Decoder) throws {
        let page = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try page.decode(Int.self, forKey: .schemaVersion)
        publishedAt = try page.decode(Date.self, forKey: .publishedAt)

        var rows = try page.nestedUnkeyedContainer(forKey: .cards)
        var cards: [DiscoverCatalogCard] = []
        while !rows.isAtEnd {
            guard cards.count < 24 else { throw DiscoverCatalogError.invalidPage }
            let row = try rows.superDecoder()
            cards.append(try DiscoverCatalogCard(from: row, publishedAt: publishedAt))
        }
        self.cards = cards
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let raw = try decoder.singleValueContainer().decode(String.self)
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw) {
                return date
            }
            return try Date.ISO8601FormatStyle().parse(raw)
        }
        return decoder
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= 256 * 1024 else { throw DiscoverCatalogError.invalidPage }
        let page = try makeDecoder().decode(Self.self, from: data)
        guard page.schemaVersion == 1, Set(page.cards.map { $0.show.id }).count == page.cards.count else {
            throw DiscoverCatalogError.invalidPage
        }
        return page
    }
}

struct DiscoverCatalogCard {
    let show: Show
    private let readiness: Readiness?
    private let publishedAt: Date

    private enum CodingKeys: String, CodingKey {
        case showID, name, posterPath, backdropPath, overview, genres, lastAirDate
        case seasonCount, episodeCount, voteAverage, voteCount, readiness, readinessV2
    }

    init(from decoder: Decoder, publishedAt: Date) throws {
        self.publishedAt = publishedAt
        let card = try decoder.container(keyedBy: CodingKeys.self)
        let id = try card.decode(Int.self, forKey: .showID)
        let name = try card.decode(String.self, forKey: .name)
        guard id > 0, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DiscoverCatalogError.invalidPage
        }
        // An explicit v2 null or incompatible verdict withdraws the older claim.
        // Keep the poster when its readiness cannot be read.
        if card.contains(.readinessV2) {
            readiness = (try? card.decode(VersionTwo.self, forKey: .readinessV2)).map(Readiness.versionTwo)
        } else {
            readiness = (try? card.decode(Summary.self, forKey: .readiness)).map(Readiness.versionOne)
        }

        show = try Show(
            id: id, name: name, posterPath: card.decodeIfPresent(String.self, forKey: .posterPath),
            overview: card.decodeIfPresent(String.self, forKey: .overview) ?? "",
            genres: card.decodeIfPresent([Genre].self, forKey: .genres) ?? [],
            status: readiness?.summary.showStatus,
            lastAirDate: card.decodeIfPresent(Date.self, forKey: .lastAirDate),
            nextEpisodeAirDate: nil, airedEpisodeCount: nil,
            voteAverage: card.decodeIfPresent(Double.self, forKey: .voteAverage),
            voteCount: card.decodeIfPresent(Int.self, forKey: .voteCount),
            backdropPath: card.decodeIfPresent(String.self, forKey: .backdropPath),
            declaredSeasonCount: card.decodeIfPresent(Int.self, forKey: .seasonCount),
            declaredEpisodeCount: card.decodeIfPresent(Int.self, forKey: .episodeCount)
        )
    }

    var expiresAt: Date? { readiness?.summary.expiresAt }

    func verifiedSeasons(asOf date: Date) -> Set<Int> {
        guard let summary = currentSummary(at: date) else { return [] }
        return Set(summary.fullSeasons)
    }

    func isFullSeries(asOf date: Date) -> Bool {
        currentSummary(at: date)?.fullSeries == true
    }

    /// A card's readiness caption: the season label and, beneath it, the show's lifecycle.
    struct ReadinessFact: Equatable {
        let label: String
        /// "Ongoing", "Ended" or "Canceled". Nil for a full series, which already implies
        /// ended, for an unknown lifecycle, and for any label not drawn from a current summary.
        let status: String?
        /// True when the label names verified full seasons, shown in the verified green.
        let isVerified: Bool

        init(label: String, status: String? = nil, isVerified: Bool) {
            self.label = label
            self.status = status
            self.isVerified = isVerified
        }

        static let unconfirmed = ReadinessFact(label: "Readiness unconfirmed", isVerified: false)
    }

    func readinessFact(asOf date: Date) -> ReadinessFact? {
        guard let summary = currentSummary(at: date) else { return nil }
        if summary.fullSeries { return ReadinessFact(label: "Full series", isVerified: true) }
        let label: String
        switch summary.verifiedSeasonCount {
        case 0:
            guard summary.fullSeasonCount == 0 else { return nil }
            label = "No full seasons yet"
        case 1: label = "1 full season"
        default: label = "\(summary.verifiedSeasonCount) full seasons"
        }
        return ReadinessFact(label: label, status: summary.lifecycleStatus, isVerified: !summary.fullSeasons.isEmpty)
    }

    func readinessLabel(asOf date: Date) -> String? {
        readinessFact(asOf: date)?.label
    }

    private func currentSummary(at date: Date) -> Summary? {
        guard let readiness else { return nil }
        let summary = readiness.summary
        guard summary.invalidatedAt == nil, let verified = summary.verifiedAt,
              verified <= date, summary.sourceObservedAt <= date,
              ["ended", "ongoing", "canceled", "unknown"].contains(summary.lifecycle),
              summary.fullSeasons.allSatisfy({ $0 > 0 && $0 <= (show.declaredSeasonCount ?? Int.max) }),
              summary.verifiedSeasonCount == summary.fullSeasons.count,
              summary.fullSeasonCount == nil || summary.fullSeasonCount == summary.verifiedSeasonCount else { return nil }

        let seasons = Set(summary.fullSeasons)
        guard seasons.count == summary.verifiedSeasonCount else { return nil }
        var through = 0
        while seasons.contains(through + 1) { through += 1 }
        guard through == summary.watchThroughSeason else { return nil }

        switch readiness {
        case .versionOne:
            guard summary.ruleVersion == 1, verified <= summary.sourceObservedAt else { return nil }
            if summary.fullSeries {
                guard summary.expiresAt == nil,
                      show.declaredSeasonCount == nil || show.declaredSeasonCount == through else { return nil }
            } else if summary.expiresAt == nil {
                return nil
            }
        case let .versionTwo(verdict):
            guard verdict.matchesEvidence(asOf: date, publishedAt: publishedAt, declaredSeasons: show.declaredSeasonCount)
            else { return nil }
            if summary.fullSeries, show.declaredSeasonCount != through { return nil }
        }

        if summary.fullSeries {
            guard summary.lifecycle == "ended", through > 0, through == summary.fullSeasonCount else { return nil }
        }
        if let expiry = summary.expiresAt, date >= expiry { return nil }
        return summary
    }

    private enum Readiness {
        case versionOne(Summary)
        case versionTwo(VersionTwo)

        var summary: Summary {
            switch self {
            case let .versionOne(summary): summary
            case let .versionTwo(verdict): verdict.summary
            }
        }
    }

    private struct VersionTwo: Decodable {
        private struct SeasonProof: Decodable {
            let seasonNumber: Int
            let observedAt: Date
        }

        let summary: Summary
        private let proofs: [SeasonProof]

        private enum CodingKeys: String, CodingKey {
            case seasonProofs, label
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            summary = try Summary(from: decoder)
            proofs = try fields.decode([SeasonProof].self, forKey: .seasonProofs)
            let label = try fields.decodeIfPresent(String.self, forKey: .label)

            guard summary.ruleVersion == 2, proofs.count <= 256,
                  fields.contains(.label), label == summary.wireLabel else {
                throw DiscoverCatalogError.invalidPage
            }
        }

        func matchesEvidence(asOf date: Date, publishedAt: Date, declaredSeasons: Int?) -> Bool {
            let seasons = summary.fullSeasons
            // The public lease is supplied by feed assurance and can be newer than both
            // the recorded header and individual season observations.
            guard publishedAt <= date, summary.sourceObservedAt <= publishedAt,
                  let expiry = summary.expiresAt, expiry > publishedAt,
                  expiry <= publishedAt.addingTimeInterval(48 * 60 * 60),
                  proofs.map(\.seasonNumber) == seasons, seasons == seasons.sorted() else { return false }

            if seasons.isEmpty {
                return summary.fullSeasonCount == 0 && summary.verifiedAt == summary.sourceObservedAt
                    && (declaredSeasons ?? 0) > 0
            }

            return proofs.allSatisfy { $0.observedAt <= publishedAt }
                && summary.verifiedAt == proofs.map(\.observedAt).min()
        }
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

        var wireLabel: String? {
            if fullSeries { return "Full series" }
            guard let last = fullSeasons.last else { return nil }
            if watchThroughSeason > 1 && watchThroughSeason == fullSeasons.count {
                return "\(watchThroughSeason) full seasons"
            }
            return "Season \(last) complete"
        }

        /// Same words as Show Detail's lifecycle.
        var lifecycleStatus: String? {
            switch lifecycle {
            case "ongoing": "Ongoing"
            case "ended": "Ended"
            case "canceled": "Canceled"
            default: nil
            }
        }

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

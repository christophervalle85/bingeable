import Foundation

struct DiscoverBrowseManifest: Decodable {
    static let maximumBytes = 256 * 1024
    static let cardsPerPage = 24
    static let lease: TimeInterval = 48 * 60 * 60
    static let documentID = "discover-v2"

    struct Row: Decodable, Equatable, Identifiable {
        let id: String
        let title: String
        let count: Int
        let pages: [String]

        var isReady: Bool { id == "ready" }

        var genreID: Int? {
            guard id.hasPrefix("genre-"), let number = Int(id.dropFirst(6)),
                  (1...999_999).contains(number), id == "genre-\(number)" else { return nil }
            return number
        }

        fileprivate var isValid: Bool {
            guard (1...1000).contains(count), pages.count == (count + cardsPerPage - 1) / cardsPerPage,
                  Set(pages).count == pages.count, pages.allSatisfy(DiscoverBrowseManifest.isDigest),
                  !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, title.count <= 100 else { return false }
            if isReady { return title == "Ready to binge" }
            if id == "other" { return title == "More to explore" }
            return genreID != nil
        }

        func documentID(for index: Int) -> String? {
            guard (isReady || id == "other" || genreID != nil), pages.indices.contains(index), index < 42 else { return nil }
            return "browse-v2-\(id)-\(index)"
        }

        fileprivate func expectedCount(at index: Int) -> Int {
            min(cardsPerPage, count - index * cardsPerPage)
        }
    }

    let publishedAt: Date
    let featured: [DiscoverCatalogCard]
    let rows: [Row]

    var expiresAt: Date { publishedAt.addingTimeInterval(Self.lease) }

    private enum CodingKeys: String, CodingKey { case schemaVersion, publishedAt, featured, rows }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard try fields.decode(Int.self, forKey: .schemaVersion) == 2 else { throw DiscoverCatalogError.invalidPage }
        publishedAt = try fields.decode(Date.self, forKey: .publishedAt)
        featured = try Self.decodeCards(from: fields.nestedUnkeyedContainer(forKey: .featured), countLimit: 2, publishedAt: publishedAt)
        rows = try fields.decode([Row].self, forKey: .rows)
        guard rows.count <= 64, Set(rows.map(\.id)).count == rows.count, rows.allSatisfy(\.isValid) else {
            throw DiscoverCatalogError.invalidPage
        }
    }

    static func decode(_ data: Data, asOf date: Date) throws -> Self {
        guard data.count <= maximumBytes else { throw DiscoverCatalogError.invalidPage }
        let manifest = try DiscoverCatalogPage.makeDecoder().decode(Self.self, from: data)
        guard manifest.publishedAt <= date else { throw DiscoverCatalogError.invalidPage }
        return manifest
    }

    fileprivate static func decodeCards(
        from container: any UnkeyedDecodingContainer, countLimit: Int, publishedAt: Date
    ) throws -> [DiscoverCatalogCard] {
        var container = container
        var cards: [DiscoverCatalogCard] = []
        var IDs = Set<Int>()
        while !container.isAtEnd {
            guard cards.count < countLimit else { throw DiscoverCatalogError.invalidPage }
            let card = try DiscoverCatalogCard(from: container.superDecoder(), publishedAt: publishedAt)
            let genres = card.show.genres
            guard (1...9_007_199_254_740_991).contains(card.show.id), IDs.insert(card.show.id).inserted,
                  genres.allSatisfy({ (1...999_999).contains($0.id) && !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
                  Set(genres.map(\.id)).count == genres.count else { throw DiscoverCatalogError.invalidPage }
            cards.append(card)
        }
        return cards
    }

    fileprivate nonisolated static func isDigest(_ digest: String) -> Bool {
        digest.utf8.count == 64 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

struct DiscoverBrowsePage: Decodable {
    let digest: String
    let publishedAt: Date
    let cards: [DiscoverCatalogCard]

    private enum CodingKeys: String, CodingKey { case schemaVersion, digest, publishedAt, cards }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard try fields.decode(Int.self, forKey: .schemaVersion) == 1 else { throw DiscoverCatalogError.invalidPage }
        digest = try fields.decode(String.self, forKey: .digest)
        publishedAt = try fields.decode(Date.self, forKey: .publishedAt)
        cards = try DiscoverBrowseManifest.decodeCards(
            from: fields.nestedUnkeyedContainer(forKey: .cards), countLimit: DiscoverBrowseManifest.cardsPerPage, publishedAt: publishedAt
        )
    }

    static func decode(_ data: Data, row: DiscoverBrowseManifest.Row, index: Int, publishedAt: Date) throws -> Self {
        guard data.count <= DiscoverBrowseManifest.maximumBytes else { throw DiscoverCatalogError.invalidPage }
        let page = try DiscoverCatalogPage.makeDecoder().decode(Self.self, from: data)
        guard row.pages.indices.contains(index), DiscoverBrowseManifest.isDigest(page.digest) else {
            throw DiscoverCatalogError.invalidPage
        }
        guard page.digest == row.pages[index], page.publishedAt <= publishedAt else {
            throw DiscoverCatalogError.changedPage
        }
        guard page.matches(row: row, index: index, publishedAt: publishedAt) else { throw DiscoverCatalogError.invalidPage }
        return page
    }

    func matches(row: DiscoverBrowseManifest.Row, index: Int, publishedAt manifestDate: Date) -> Bool {
        guard row.pages.indices.contains(index), digest == row.pages[index], publishedAt <= manifestDate,
              cards.count == row.expectedCount(at: index) else { return false }
        if row.isReady {
            return cards.allSatisfy { $0.verifiedSeasons(asOf: manifestDate).contains(1) }
        }
        if let genre = row.genreID { return cards.allSatisfy { $0.show.genres.contains { $0.id == genre } } }
        return row.id == "other" && cards.allSatisfy { $0.show.genres.isEmpty }
    }
}

import Foundation
import Testing
@testable import bingeable

@MainActor
struct DiscoverCaptionParityTests {
    private final class Resource {}

    private struct Fixtures: Decodable {
        let snapshots: [Snapshot]
    }

    private struct Snapshot: Decodable {
        let manifest: DiscoverBrowseManifest
        let pages: [String: DiscoverBrowsePage]
        let labels: [String: String?]
        let displayable: Int
    }

    private func fixtures() throws -> Data {
        let url = try #require(Bundle(for: Resource.self).url(forResource: "DiscoverCaptionFixtures", withExtension: "json"))
        return try Data(contentsOf: url)
    }

    @Test func publishedSampleMatchesSwiftCaptions() throws {
        let fixtures = try DiscoverCatalogPage.makeDecoder().decode(Fixtures.self, from: fixtures())
        #expect(fixtures.snapshots.count == 2)
        for snapshot in fixtures.snapshots {
            let manifest = snapshot.manifest
            var cards = manifest.featured
            for row in manifest.rows {
                let key = try #require(row.documentID(for: 0))
                let page = try #require(snapshot.pages[key])
                #expect(page.matches(row: row, index: 0, publishedAt: manifest.publishedAt))
                cards.append(contentsOf: page.cards.prefix(8))
            }
            var seen = Set<String>()
            var displayable = 0
            for card in cards {
                let id = String(card.show.id)
                let label = card.readinessFact(asOf: manifest.publishedAt)?.label
                #expect(label == (snapshot.labels[id] ?? nil), "Show \(id)")
                if seen.insert(id).inserted, label != nil { displayable += 1 }
            }
            #expect(seen == Set(snapshot.labels.keys))
            #expect(displayable == snapshot.displayable)
        }
    }

    @Test func clockOnlyPublicationNeedsTheNewManifest() throws {
        let data = try fixtures()
        let snapshots = try DiscoverCatalogPage.makeDecoder().decode(Fixtures.self, from: data).snapshots
        let old = try #require(snapshots.first?.manifest)
        let new = try #require(snapshots.last?.manifest)
        #expect(new.publishedAt.timeIntervalSince(old.publishedAt) == 6 * 3600)
        let oldRow = try #require(old.rows.first { $0.genreID != nil })
        let newRow = try #require(new.rows.first { $0.id == oldRow.id })
        let key = try #require(newRow.documentID(for: 0))
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let samples = try #require(json["snapshots"] as? [[String: Any]])
        let pages = try #require(samples.last?["pages"] as? [String: Any])
        let object = try #require(pages[key])
        let page = try JSONSerialization.data(withJSONObject: object)
        #expect(oldRow.pages != newRow.pages)
        #expect(throws: DiscoverCatalogError.changedPage) {
            try DiscoverBrowsePage.decode(page, row: oldRow, index: 0, publishedAt: old.publishedAt)
        }
        _ = try DiscoverBrowsePage.decode(page, row: newRow, index: 0, publishedAt: new.publishedAt)
    }
}

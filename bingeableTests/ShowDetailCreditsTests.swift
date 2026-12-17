import Foundation
import Testing
@testable import bingeable

/// Optional `first_air_date`, `credits`, `networks` and `created_by` in the showDetail detail
/// payload (spec §5.5): decoded when present, ignored when absent or malformed.
@MainActor
struct ShowDetailCreditsTests {
    private func decodeDetail(_ extras: String) throws -> TMDBShowDetailDTO {
        let json = """
        {
          "schemaVersion": 1,
          "fetchedAt": "2026-12-16T10:00:00.000Z",
          "checkedAt": "2026-12-16T10:00:00.000Z",
          "stale": false,
          "payload": {
            "id": 1399,
            "name": "Game of Thrones",
            "overview": "Seven noble families fight for control of the land.",
            "poster_path": "/poster.jpg",
            "backdrop_path": "/backdrop.jpg",
            "genres": [{"id": 18, "name": "Drama"}],
            "status": "Ended",
            "last_air_date": "2019-05-19",
            "vote_average": 8.46,
            "vote_count": 25000\(extras.isEmpty ? "" : ",\n" + extras),
            "watch/providers": {"results": {"US": {"flatrate": [{"provider_id": 1899, "provider_name": "HBO Max", "logo_path": "/max.jpg"}]}}}
          }
        }
        """
        let envelope = try CatalogShowDetailClient.decoder.decode(
            CatalogShowDetailClient.Envelope<CatalogShowDetailClient.DetailPayload>.self,
            from: Data(json.utf8)
        )
        return envelope.payload.detail
    }

    @Test("A detail with credits, networks, creators and first air date decodes and maps them")
    func decodesExtras() throws {
        let dto = try decodeDetail("""
          "first_air_date": "2011-04-17",
          "credits": {"cast": [
            {"id": 22970, "name": "Peter Dinklage", "character": "Tyrion Lannister", "profile_path": "/lRsRgnksAhBRXwAB68MFjmTtLrk.jpg"},
            {"id": 1223786, "name": "Emilia Clarke", "character": null, "profile_path": null},
            {"id": 3, "name": "   ", "character": "Nobody", "profile_path": "/x.jpg"},
            {"id": 4, "name": "Bad Path", "character": "", "profile_path": "https://example.com/a.jpg"}
          ]},
          "networks": [{"id": 49, "name": "HBO", "logo_path": "/tuomPhY2UtuPTqqFnKMVHvSb724.png"}],
          "created_by": [{"id": 9813, "name": "David Benioff"}, {"id": 228068, "name": "D. B. Weiss"}]
        """)

        #expect(dto.firstAirDate == "2011-04-17")
        #expect(dto.credits?.cast?.count == 4)
        #expect(dto.networks?.map(\.name) == ["HBO"])
        #expect(dto.createdBy?.map(\.name) == ["David Benioff", "D. B. Weiss"])

        let show = TMDBShowRepository.mapDetail(dto)
        #expect(show.firstAirDate == DateParsing.parseTMDBDate("2011-04-17"))
        #expect(show.cast?.map(\.name) == ["Peter Dinklage", "Emilia Clarke", "Bad Path"])
        #expect(show.cast?.map(\.character) == ["Tyrion Lannister", nil, nil])
        #expect(show.cast?.map(\.profilePath) == ["/lRsRgnksAhBRXwAB68MFjmTtLrk.jpg", nil, nil])
        #expect(show.networks == [ShowNetwork(id: 49, name: "HBO", logoPath: "/tuomPhY2UtuPTqqFnKMVHvSb724.png")])
        #expect(show.creators?.map(\.name) == ["David Benioff", "D. B. Weiss"])
        #expect(ShowFacts.yearsAired(for: show) == "2011–2019")
    }

    @Test("A detail without the new fields decodes as before, with nothing to show")
    func decodesWithoutExtras() throws {
        let dto = try decodeDetail("")
        #expect(dto.firstAirDate == nil)
        #expect(dto.credits == nil)
        #expect(dto.networks == nil)
        #expect(dto.createdBy == nil)
        #expect(dto.voteCount == 25000)

        let show = TMDBShowRepository.mapDetail(dto)
        #expect(show.firstAirDate == nil)
        #expect(show.cast == nil)
        #expect(show.networks == nil)
        #expect(show.creators == nil)
    }

    @Test("Malformed extras are dropped without failing the detail")
    func malformedExtrasIgnored() throws {
        let dto = try decodeDetail("""
          "first_air_date": 2011,
          "credits": {"cast": "everyone"},
          "networks": [{"name": "No ID"}],
          "created_by": "someone"
        """)
        #expect(dto.name == "Game of Thrones")
        #expect(dto.firstAirDate == nil)
        #expect(dto.credits == nil)
        // A list keeps the entries that decode; this one has none.
        #expect(dto.networks?.isEmpty == true)
        #expect(dto.createdBy == nil)
    }

    @Test("One malformed cast member, network or creator is skipped, not the whole list")
    func malformedEntriesSkipped() throws {
        let dto = try decodeDetail("""
          "credits": {"cast": [
            {"id": 1, "name": "First", "character": "A", "profile_path": null},
            {"id": "two", "name": "Bad ID"},
            null,
            {"id": 3, "name": "Third", "character": "C", "profile_path": "/third.webp"}
          ]},
          "networks": [{"name": "No ID"}, {"id": 49, "name": "HBO", "logo_path": "/hbo.svg"}],
          "created_by": [{"id": 1, "name": "Creator"}, {"id": 2}]
        """)
        let show = TMDBShowRepository.mapDetail(dto)

        #expect(show.cast?.map(\.name) == ["First", "Third"])
        #expect(show.cast?.map(\.profilePath) == [nil, "/third.webp"])
        #expect(show.networks == [ShowNetwork(id: 49, name: "HBO", logoPath: nil)])
        #expect(show.creators?.map(\.name) == ["Creator"])
    }

    @Test("Over-long names are cut to 120 characters, not dropped")
    func longNamesTruncated() throws {
        let long = String(repeating: "Ab", count: 100)
        let dto = try decodeDetail("""
          "credits": {"cast": [{"id": 1, "name": "\(long)", "character": "  \(long)  ", "profile_path": null}]},
          "created_by": [{"id": 2, "name": "\(long)"}]
        """)
        let show = TMDBShowRepository.mapDetail(dto)

        #expect(show.cast?.first?.name == String(long.prefix(120)))
        #expect(show.cast?.first?.character == String(long.prefix(120)))
        #expect(show.creators?.first?.name.count == 120)
    }

    @Test("Cast is capped at 12, networks and creators at 5")
    func caps() throws {
        let cast = (1...20).map { #"{"id": \#($0), "name": "Actor \#($0)", "character": "Role", "profile_path": null}"# }.joined(separator: ",")
        let networks = (1...8).map { #"{"id": \#($0), "name": "Network \#($0)", "logo_path": null}"# }.joined(separator: ",")
        let creators = (1...8).map { #"{"id": \#($0), "name": "Creator \#($0)"}"# }.joined(separator: ",")
        let dto = try decodeDetail("""
          "credits": {"cast": [\(cast)]},
          "networks": [\(networks)],
          "created_by": [\(creators)]
        """)
        let show = TMDBShowRepository.mapDetail(dto)
        #expect(show.cast?.count == 12)
        #expect(show.cast?.first?.name == "Actor 1")
        #expect(show.networks?.count == 5)
        #expect(show.creators?.count == 5)
    }

    @Test("An older saved Show without the new keys still decodes")
    func savedShowWithoutExtras() throws {
        let json = #"{"id": 1, "name": "Saved", "overview": "", "genres": []}"#
        let show = try JSONDecoder().decode(Show.self, from: Data(json.utf8))
        #expect(show.cast == nil)
        #expect(show.firstAirDate == nil)
    }

    @Test("Cast sits after seasons and before the footer, and only when listed")
    func castOrder() {
        #expect(ShowDetailPresentation.sectionOrder(hasCast: true, hasFooter: true) == [.facts, .synopsis, .whereToWatch, .seasons, .cast, .footer])
        #expect(ShowDetailPresentation.sectionOrder(hasCast: false, hasFooter: false) == [.facts, .synopsis, .whereToWatch, .seasons])
    }

    @Test("Creators read as a list")
    func creatorNames() {
        let english = Locale(identifier: "en_US")
        #expect(ShowDetailPresentation.names(["Ryan Condal", "George R. R. Martin"], locale: english) == "Ryan Condal and George R. R. Martin")
        #expect(ShowDetailPresentation.names(["A", "B", "C"], locale: english) == "A, B, and C")
    }
}

import Foundation
import Testing
@testable import bingeable

@MainActor
struct SeriesEpisodeNumberingTests {
    private let reference = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func onePieceSeasonTwoMapsAndVerifiesSeriesWideNumbers() throws {
        // Use One Piece's 61-episode first season and 62...77 second season pattern.
        // Source season/episode identifiers and dates below are fixture values.
        let header = try decode(TMDBShowDetailDTO.self, """
        {"id":37854,"name":"One Piece","overview":"","genres":[],"status":"Returning Series",
         "next_episode_to_air":null,"seasons":[{"id":100,"season_number":1,"episode_count":61},
                                               {"id":101,"season_number":2,"episode_count":16}]}
        """)
        let show = TMDBShowRepository.mapDetail(header, fetchedAt: reference)
        let season = try #require(show.seasons?.last)
        let rows = (62...77).reversed().map { number in
            let type = number == 77 ? "finale" : "standard"
            return """
            {"id":\(1000 + number),"show_id":37854,"season_number":2,"episode_number":\(number),
             "episode_type":"\(type)","air_date":"2026-01-12"}
            """
        }.joined(separator: ",")
        let detail = try decode(TMDBSeasonDetailDTO.self, """
        {"id":101,"show_id":37854,"season_number":2,"episodes":[\(rows)]}
        """)
        let episodes = try TMDBShowRepository.validatedEpisodes(detail, for: 2, showID: show.id)

        #expect(season.sourceSeasonID == 101)
        #expect(episodes.map(\.episodeNumber) == Array(62...77))
        #expect(episodes.first?.sourceShowID == 37854)
        #expect(episodes.last?.sourceEpisodeID == 1077)
        #expect(WatchGuideRelease.isComplete(season, episodes: episodes, for: show, asOf: reference))
    }

    enum InventoryIssue: String, CaseIterable {
        case noIssue, missingPreviousSeason, aliasedPastSeasonID, reusedPastIDInLaterSeason, duplicateTarget
        case duplicateLaterSeason, duplicateSpecials
        case invalidPreviousCount, unsafeOffset, shiftedNumbers, numberGap, duplicateNumber
        case missingEpisodeID, duplicateEpisodeID, missingEpisodeShow, wrongEpisodeShow
        case wrongEpisodeSeason, missingDetailID, wrongDetailID, earlyFinale, sameDayFinale, missingFinaleDate
    }

    @Test(arguments: InventoryIssue.allCases)
    func independentThirdSeasonRequiresAnAnchoredAiredFinale(_ issue: InventoryIssue) {
        // Season 0 is extra material and cannot contribute to the offset of five regular episodes.
        let season = inventory(3, count: 3, sourceID: 103)
        var seasons = [inventory(0, count: 12, sourceID: 100),
                       inventory(1, count: 2, sourceID: 101),
                       inventory(2, count: 3, sourceID: 102), season]
        switch issue {
        case .missingPreviousSeason: seasons.remove(at: 2)
        case .aliasedPastSeasonID: seasons[2] = inventory(2, count: 3, sourceID: 101)
        case .reusedPastIDInLaterSeason: seasons.append(inventory(4, count: 8, sourceID: 101))
        case .duplicateTarget: seasons.append(season)
        case .duplicateLaterSeason:
            seasons.append(contentsOf: [inventory(4, count: 8, sourceID: 104), inventory(4, count: 9, sourceID: 105)])
        case .duplicateSpecials: seasons.append(inventory(0, count: 5, sourceID: 90))
        case .invalidPreviousCount: seasons[2] = inventory(2, count: nil, sourceID: 102)
        case .unsafeOffset: seasons[1] = inventory(1, count: 9_007_199_254_740_991, sourceID: 101)
        default: break
        }
        let show = syntheticShow(seasons)
        var numbers = [6, 7, 8]
        switch issue {
        case .shiftedNumbers: numbers = [7, 8, 9]
        case .numberGap: numbers = [6, 7, 9]
        case .duplicateNumber: numbers = [6, 6, 8]
        default: break
        }
        let episodes = numbers.enumerated().map { index, number in
            let issueHere = index == 2
            let sourceID = issueHere && issue == .missingEpisodeID ? nil : 1001 + (issueHere && issue == .duplicateEpisodeID ? 0 : index)
            let showID = issueHere && issue == .missingEpisodeShow ? nil : (issueHere && issue == .wrongEpisodeShow ? 99 : show.id)
            let seasonID = issueHere && issue == .missingDetailID ? nil : (issueHere && issue == .wrongDetailID ? 999 : 103)
            let date = issueHere && issue == .missingFinaleDate ? nil :
                (issueHere && issue == .sameDayFinale ? reference : reference.addingTimeInterval(-2 * 86400))
            let isFinale = issue == .earlyFinale ? index == 1 : issueHere
            return ShowEpisode(episodeNumber: number, name: "Episode", airDate: date, overview: "", runtimeMinutes: nil,
                               seasonNumber: issueHere && issue == .wrongEpisodeSeason ? 4 : 3,
                               episodeType: isFinale ? "finale" : "standard", sourceEpisodeID: sourceID,
                               sourceShowID: showID, sourceSeasonID: seasonID)
        }
        #expect(WatchGuideRelease.isComplete(season, episodes: episodes, for: show, asOf: reference) == (issue == .noIssue))
    }

    @Test(arguments: [false, true])
    func localNumberingAllowsMissingIdentitiesButRejectsConflictingParentID(_ wrongSeasonID: Bool) throws {
        let season = inventory(3, count: 1, sourceID: 103)
        let show = syntheticShow([
            season, inventory(0, count: 2, sourceID: 100), inventory(0, count: 1, sourceID: 101),
            inventory(4, count: 8, sourceID: 104), inventory(4, count: 9, sourceID: 105)
        ])
        let identity = wrongSeasonID ? ",\"id\":999" : ""
        let detail = try decode(TMDBSeasonDetailDTO.self, """
        {"season_number":3\(identity),"episodes":[
         {"episode_number":1,"season_number":3,"episode_type":"finale","air_date":"2026-01-12"}]}
        """)
        let episodes = try TMDBShowRepository.validatedEpisodes(detail, for: 3, showID: show.id)
        #expect(WatchGuideRelease.isComplete(season, episodes: episodes, for: show, asOf: reference) != wrongSeasonID)
    }

    @Test(arguments: [(2, 10, 3, 10), (3, 11, 3, 10), (3, 10, 2, 10), (3, 10, 3, 11)])
    func seasonResponseRejectsConflictingShowOrSeason(_ season: Int, _ show: Int, _ episodeSeason: Int, _ episodeShow: Int) throws {
        let detail = try decode(TMDBSeasonDetailDTO.self, """
        {"season_number":\(season),"show_id":\(show),"episodes":[
         {"episode_number":1,"season_number":\(episodeSeason),"show_id":\(episodeShow)}]}
        """)
        #expect(throws: TMDBError.self) {
            try TMDBShowRepository.validatedEpisodes(detail, for: 3, showID: 10)
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(type, from: Data(json.utf8))
    }

    private func inventory(_ number: Int, count: Int?, sourceID: Int) -> ShowSeason {
        ShowSeason(seasonNumber: number, name: "Season \(number)", airDate: nil, episodeCount: count, sourceSeasonID: sourceID)
    }

    private func syntheticShow(_ seasons: [ShowSeason]) -> Show {
        Show(id: 10, name: "Synthetic series", posterPath: nil, overview: "", genres: [], status: .returningSeries,
             lastAirDate: nil, nextEpisodeAirDate: nil, airedEpisodeCount: nil, seasons: seasons,
             nextEpisodeEvidence: .noneScheduled, evidenceFetchedAt: reference)
    }
}

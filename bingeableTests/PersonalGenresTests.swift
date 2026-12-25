import SwiftUI
import Testing
@testable import bingeable

private let comedy = 35, drama = 18, crime = 80, mystery = 9648, sciFi = 10765, war = 10768, action = 10759, animation = 16
/// Has no row here.
private let western = 37

/// Genres as TMDB lists them.
private let breakingBad: Set = [drama, crime]
private let homeland: Set = [drama, war, crime]
private let slowHorses: Set = [crime, drama, mystery]
private let bridgerton: Set = [drama]
private let gildedAge: Set = [drama]
private let outlander: Set = [drama, sciFi]

private func rows(_ ids: [String]) -> [DiscoverBrowseManifest.Row] {
    ids.map { .init(id: $0, title: $0, count: 1, pages: [String(repeating: "a", count: 64)]) }
}

@MainActor
struct PersonalGenresTests {
    /// The rows as the server orders them: Comedy, Drama, then the largest genres.
    private let today = ["ready", "genre-35", "genre-18", "genre-10759", "genre-80", "genre-10765", "genre-9648",
                         "genre-16", "genre-10768", "other"]

    private func order(_ genres: PersonalGenres, of ids: [String]? = nil) -> [String] {
        let visit = DiscoverVisit(scopeID: "guest", genres: genres)
        return DiscoverRowOrder().ordering(rows(ids ?? today), for: visit, scopeID: "guest").map(\.id)
    }

    /// Today's order with these rows right after Ready to binge.
    private func today(movingUp first: String...) -> [String] {
        ["ready"] + first + today.dropFirst().filter { !first.contains($0) }
    }

    @Test func nothingSavedAndNoPicksIsTodaysOrder() {
        #expect(order(PersonalGenres()) == today)
    }

    @Test func threeCrimeShowsMoveOnlyCrime() {
        #expect(order(PersonalGenres(saved: [breakingBad, homeland, slowHorses])) == today(movingUp: "genre-80"))
    }

    @Test func dramaCountsOnlyWhereItIsTheOnlyGenre() {
        // Drama is second today, so it takes Comedy's place.
        #expect(order(PersonalGenres(saved: [bridgerton, gildedAge, outlander])) == today(movingUp: "genre-18"))
        #expect(order(PersonalGenres(saved: [bridgerton, outlander, breakingBad])) == today)
    }

    @Test func oneShowOrShowsWithNothingInCommonMoveNothing() {
        #expect(order(PersonalGenres(saved: [breakingBad])) == today)
        #expect(order(PersonalGenres(saved: [[comedy], [crime], [animation], []])) == today)
    }

    @Test func theMostSavedGenreComesFirstAndTiesKeepTodaysOrder() {
        let saved: [Set<Int>] = [[mystery, crime, war], [mystery, crime, war], [mystery]]
        #expect(order(PersonalGenres(saved: saved)) == today(movingUp: "genre-9648", "genre-80", "genre-10768"))
    }

    @Test func savedShowsMoveAtMostThreeRows() {
        let saved = Array(repeating: Set([animation, mystery, sciFi, crime, action]), count: 2)
        #expect(order(PersonalGenres(saved: saved)) == today(movingUp: "genre-10759", "genre-80", "genre-10765"))
    }

    @Test func aSavedGenreWithoutARowLeavesItsPlaceToTheNext() {
        let saved = Array(repeating: Set([western, animation, mystery, sciFi]), count: 2) + [[western]]
        #expect(order(PersonalGenres(saved: saved)) == today(movingUp: "genre-10765", "genre-9648", "genre-16"))
    }

    @Test func picksComeFirstInTheirOwnOrder() {
        #expect(order(PersonalGenres(picked: [comedy, crime])) == today(movingUp: "genre-35", "genre-80"))
        #expect(order(PersonalGenres(picked: [animation, crime, war, sciFi, comedy]))
            == today(movingUp: "genre-16", "genre-80", "genre-10768", "genre-10765", "genre-35"))
    }

    @Test func picksBeatSavedShows() {
        let saved = [breakingBad, homeland, slowHorses]
        #expect(order(PersonalGenres(picked: [animation], saved: saved)) == today(movingUp: "genre-16"))
        // A pick that isn't on the page is still a pick.
        #expect(order(PersonalGenres(picked: [western], saved: saved)) == today)
    }

    @Test func aPickWithoutARowIsSkipped() {
        #expect(order(PersonalGenres(picked: [crime, western, comedy])) == today(movingUp: "genre-80", "genre-35"))
    }

    @Test func withoutReadyToBingeThePersonalRowsComeFirst() {
        let genres = PersonalGenres(picked: [crime])
        #expect(order(genres, of: ["genre-35", "genre-80", "other"]) == ["genre-80", "genre-35", "other"])
        #expect(order(genres, of: []) == [])
    }

    @Test(arguments: [
        PersonalGenres(), PersonalGenres(picked: [crime, crime, animation]),
        PersonalGenres(picked: [drama, western, comedy, 1]),
        PersonalGenres(saved: [breakingBad, homeland, slowHorses, bridgerton, gildedAge, outlander]),
        PersonalGenres(saved: Array(repeating: [comedy, crime, mystery, sciFi, war, action, animation], count: 4))
    ])
    func everyRowStaysOnThePageOnce(genres: PersonalGenres) {
        #expect(order(genres).sorted() == today.sorted())
        #expect(order(genres).first == "ready")
    }
}

@MainActor
struct DiscoverVisitTests {
    @Test func eachVisitTakesTheGenresAndThePersonOfItsStart() {
        let picks = PersonalGenres(picked: [crime])
        var visits = DiscoverVisits()
        #expect(visits.current.scopeID == nil)
        visits.start(for: "guest", genres: PersonalGenres())
        let first = visits.current
        visits.start(for: "uid-mia", genres: picks)
        #expect(visits.current == DiscoverVisit(number: first.number + 1, scopeID: "uid-mia", genres: picks))
    }

    /// Which of these scene phases, each at a second of its own, start a visit.
    private func starts(_ phases: [(ScenePhase, Int)]) -> [Bool] {
        var visits = DiscoverVisits()
        let start = ContinuousClock.now
        return phases.map { visits.isBackAfterLongBreak($0.0, at: start + .seconds($0.1)) }
    }

    @Test(arguments: [(29 * 60 + 59, false), (30 * 60, true), (8 * 3_600, true)])
    func onlyALongTimeAwayStartsAVisit(away: Int, isVisit: Bool) {
        #expect(starts([(.active, 0), (.inactive, 0), (.background, 0), (.inactive, away), (.active, away)])
            == [false, false, false, false, isVisit])
    }

    @Test func aLongTimeAwayStartsOneVisit() {
        #expect(starts([(.background, 0), (.active, 3_600), (.inactive, 3_601), (.active, 9_000)])
            == [false, true, false, false])
    }

    /// Control Center, a call or the app switcher: the page was there all along.
    @Test func anInterruptionIsNotTimeAway() {
        #expect(starts([(.active, 0), (.inactive, 0), (.active, 7_200)]) == [false, false, false])
    }

    /// Passing through the app switcher without opening the app doesn't count as coming back.
    @Test func timeAwayCountsFromTheFirstMoment() {
        #expect(starts([(.background, 0), (.inactive, 1_500), (.background, 1_510), (.active, 1_900)])
            == [false, false, false, true])
    }
}

@MainActor
struct DiscoverRowOrderTests {
    /// Crime and Mystery have as many saved shows, and so do two more genres: only three rows move.
    private let tied = PersonalGenres(saved: Array(repeating: [crime, mystery, sciFi, war], count: 2))
    private let before = ["ready", "genre-35", "genre-80", "genre-9648", "genre-10765", "genre-10768"]
    /// Published later: the last of the tied genres has grown past the others.
    private let after = ["ready", "genre-35", "genre-10768", "genre-80", "genre-9648", "genre-10765"]

    private func order(_ order: DiscoverRowOrder, _ ids: [String], _ visit: DiscoverVisit, scopeID: String = "guest") -> [String] {
        order.ordering(rows(ids), for: visit, scopeID: scopeID).map(\.id)
    }

    @Test func newlyPublishedRowsDoNotChangeWhatComesFirstUntilTheNextVisit() {
        var kept = DiscoverRowOrder()
        let visit = DiscoverVisit(number: 1, scopeID: "guest", genres: tied)
        kept.keep(for: visit, rows: [])
        kept.keep(for: visit, rows: rows(before))
        #expect(order(kept, before, visit) == ["ready", "genre-80", "genre-9648", "genre-10765", "genre-35", "genre-10768"])
        kept.keep(for: visit, rows: rows(after))
        #expect(order(kept, after, visit) == ["ready", "genre-80", "genre-9648", "genre-10765", "genre-35", "genre-10768"])

        let next = DiscoverVisit(number: 2, scopeID: "guest", genres: tied)
        kept.keep(for: next, rows: rows(after))
        #expect(order(kept, after, next) == ["ready", "genre-10768", "genre-80", "genre-9648", "genre-35", "genre-10765"])
    }

    @Test func aRowThatIsNoLongerPublishedLeavesThePage() {
        var kept = DiscoverRowOrder()
        let visit = DiscoverVisit(number: 1, scopeID: "guest", genres: PersonalGenres(picked: [crime, war]))
        kept.keep(for: visit, rows: rows(before))
        #expect(order(kept, ["ready", "genre-35", "genre-10768"], visit) == ["ready", "genre-10768", "genre-35"])
    }

    /// The moment between a change of account and the visit that starts with it.
    @Test(arguments: ["guest", "uid-bob"])
    func anotherPersonNeverGetsTheOrder(next: String) {
        var kept = DiscoverRowOrder()
        let visit = DiscoverVisit(number: 1, scopeID: "uid-alice", genres: PersonalGenres(picked: [crime]))
        kept.keep(for: visit, rows: rows(before))
        #expect(order(kept, before, visit, scopeID: "uid-alice") != before)
        #expect(order(kept, before, visit, scopeID: next) == before)
    }
}

import Foundation
import SwiftData
import Testing
@testable import bingeable

@MainActor
struct SaveToggleTests {
    private let container: ModelContainer
    private let store: LibraryStore
    private let notices = AppNotices()
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    init() throws {
        container = try ModelContainer(
            for: TrackedShowEntity.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        store = LibraryStore(context: container.mainContext)
    }

    private func show(_ id: Int, _ name: String = "Arcane") -> Show {
        TrackedShow(id: id, shelf: .waiting, addedAt: start, updatedAt: start, name: name, posterPath: nil, overview: "").asSeedShow
    }

    @Test("One tap saves a show, the next removes it, and each is said in one message that replaces the last")
    func savesAndRemoves() throws {
        store.toggleSaved(show(1), telling: notices)
        #expect(store.shelf(for: 1) == .waiting)
        let saved = try #require(notices.current)
        #expect(saved.text == "Saved Arcane to your library.")

        store.toggleSaved(show(1), telling: notices)
        #expect(store.shelf(for: 1) == nil)
        let removed = try #require(notices.current)
        #expect(removed.text == "Removed Arcane from your library.")
        #expect(removed.id != saved.id)

        notices.dismiss()
        #expect(notices.current == nil)
    }

    @Test("A show saved again soon after it was removed is as it was; later it is a new save", arguments: [
        (after: 59.0, isCorrection: true), (61, false), (-61, false)
    ])
    func savedAgain(after: TimeInterval, isCorrection: Bool) {
        store.upsert(show: show(1), shelf: .finished, addedAt: start)
        store.toggleSaved(show(1), at: start)
        store.toggleSaved(show(1), at: start + after)
        #expect(store.shelf(for: 1) == (isCorrection ? .finished : .waiting))
        #expect((store.trackedShow(for: 1)?.addedAt == start) == isCorrection)
    }

    @Test("What was removed in one library is never put into another")
    func anotherLibrary() {
        store.upsert(show: show(1), shelf: .finished, addedAt: start)
        store.toggleSaved(show(1), at: start)
        store.setActiveScope("uid-b")
        store.toggleSaved(show(1), at: start + 1)
        #expect(store.shelf(for: 1) == .waiting)
        #expect(store.trackedShow(for: 1)?.addedAt != start)
    }

    @Test("Until the Library is left, a show removed there can be put back as it was last, however long that takes")
    func restoredInTheLibrary() {
        store.upsert(show: show(1), shelf: .watching, addedAt: start)
        store.libraryOpenedAt = start
        store.toggleSaved(show(1), at: start)
        store.toggleSaved(show(1), at: start + 3_600)
        #expect(store.shelf(for: 1) == .watching)
        #expect(store.trackedShow(for: 1)?.addedAt == start)

        // Changed since, such as on another device.
        store.upsert(show: show(1), shelf: .finished, addedAt: start + 4_000)
        store.toggleSaved(show(1), at: start + 5_000)
        store.toggleSaved(show(1), at: start + 9_000)
        #expect(store.shelf(for: 1) == .finished)

        store.toggleSaved(show(1), at: start + 10_000)
        store.libraryOpenedAt = nil
        store.libraryOpenedAt = start + 11_000
        store.toggleSaved(show(1), at: start + 12_000)
        #expect(store.shelf(for: 1) == .waiting, "Its card was gone.")
    }

    @Test("A change of account counts as leaving the Library, also if the same account comes back")
    func accountChangeLeavesTheLibrary() {
        store.setActiveScope("uid-a")
        store.upsert(show: show(1), shelf: .finished, addedAt: start)
        store.libraryOpenedAt = start
        store.toggleSaved(show(1), at: start)
        store.setActiveScope("uid-b")
        store.setActiveScope("uid-a")
        store.toggleSaved(show(1), at: start + 3_600)
        #expect(store.shelf(for: 1) == .waiting)
    }

    // MARK: - How long messages stay

    @Test("Short messages stay for five seconds and long ones for eight", arguments: [
        ("This account was deleted.", 5), (String(repeating: "a", count: 80), 5), (String(repeating: "a", count: 81), 8)
    ])
    func timeByLength(text: String, seconds: Int) {
        #expect(DropInNotice.timeLeft(for: text, isAppActive: true, usesAssistiveNavigation: false) == .seconds(seconds))
        #expect(DropInNotice.timeLeft(for: text, isAppActive: false, usesAssistiveNavigation: false) == nil)
    }

    @Test("With VoiceOver, only a message that the screen says too leaves by itself")
    func timeWithVoiceOver() {
        func timeLeft(isImportant: Bool) -> Duration? {
            DropInNotice.timeLeft(for: "Saved.", isImportant: isImportant, isAppActive: true, usesAssistiveNavigation: true)
        }
        #expect(timeLeft(isImportant: true) == nil)
        #expect(timeLeft(isImportant: false) == .seconds(5))
    }

    // MARK: - Cards that keep their place in the Library

    private func section(_ group: LibraryViewModel.GuideGroup, _ ids: [Int]) -> LibraryViewModel.GuideSection {
        .init(group: group, items: ids.map {
            .init(show: show($0), release: "Season 1 complete", isReady: true, nextDate: nil)
        })
    }

    private func ids(_ sections: [LibraryViewModel.GuideSection]) -> [LibraryViewModel.GuideGroup: [Int]] {
        Dictionary(uniqueKeysWithValues: sections.map { ($0.group, $0.items.map(\.id)) })
    }

    @Test("Removed cards stay where they were, also when they were all there was, and when saved again")
    func heldCardsKeepTheirPlace() {
        let before = [section(.readyNow, [1, 2, 3, 4]), section(.notYet, [5])]
        var held = HeldLibraryCards()
        for id in [4, 5, 2] { held.hold(id, in: held.placed(in: before)) }

        #expect(ids(held.placed(in: [section(.readyNow, [1, 3])])) == [.readyNow: [1, 2, 3, 4], .notYet: [5]])
        // Saving a show again makes it the newest, which would move it to the front.
        #expect(ids(held.placed(in: [section(.readyNow, [2, 1, 3])])) == [.readyNow: [1, 2, 3, 4], .notYet: [5]])
        #expect(ids(held.placed(in: [])) == [.readyNow: [2, 4], .notYet: [5]])

        held.letGo()
        #expect(ids(held.placed(in: [section(.readyNow, [1, 3])])) == [.readyNow: [1, 3]])
    }

    @Test("A held card is shown once, also if the show has moved to another group since")
    func heldCardInAnotherGroup() {
        var held = HeldLibraryCards()
        held.hold(1, in: [section(.readyNow, [1])])
        #expect(ids(held.placed(in: [section(.newUpdates, [1]), section(.notYet, [2])])) == [.readyNow: [1], .notYet: [2]])
    }
}

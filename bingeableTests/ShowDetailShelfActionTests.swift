import Testing
@testable import bingeable

@MainActor
struct ShowDetailShelfActionTests {
    @Test("A saved show reads \"Saved\" and one tap marks it finished; anything else saves to Waiting")
    func oneTapEachWay() {
        for shelf in [LibraryShelf.waiting, .watching] {
            let action = ShowDetailShelfAction(shelf: shelf)
            #expect(action == .markFinished)
            #expect(action.title == "Saved")
            #expect(action.destination == .finished)
        }
        for shelf in [LibraryShelf.finished, nil] {
            let action = ShowDetailShelfAction(shelf: shelf)
            #expect(action == .save)
            #expect(action.title == "Save to Waiting")
            #expect(action.destination == .waiting)
        }
    }
}

import SwiftUI

/// A shelf change that can still be undone from the bar at the bottom of Show Detail.
struct ShowDetailShelfChange {
    let original: TrackedShow
    let destination: LibraryShelf?
    let scope: String
}

/// What the shelf button does. Saving puts the show in Waiting; tapping "Saved" assumes the
/// show is done and moves it to Finished (the Watched archive), with no choices to make. A
/// finished show can be saved again.
enum ShowDetailShelfAction: Equatable {
    case save
    case markFinished

    init(shelf: LibraryShelf?) {
        switch shelf {
        case .waiting, .watching: self = .markFinished
        case .finished, nil: self = .save
        }
    }

    var title: String {
        switch self {
        case .save: "Save to Waiting"
        case .markFinished: "Saved"
        }
    }

    var icon: String {
        switch self {
        case .save: "plus"
        case .markFinished: "bookmark.fill"
        }
    }

    var destination: LibraryShelf {
        switch self {
        case .save: .waiting
        case .markFinished: .finished
        }
    }
}

/// "Save to Waiting", or "Saved". One tap each way: no menu, no choices. Moving a saved show to
/// Finished can be undone from the bar at the bottom.
struct ShowDetailShelfControl: View {
    @EnvironmentObject private var libraryStore: LibraryStore
    let show: Show
    @Binding var undo: ShowDetailShelfChange?

    var body: some View {
        let shelf = libraryStore.shelf(for: show.id)
        let action = ShowDetailShelfAction(shelf: shelf)
        Button {
            switch action {
            case .save:
                if shelf == nil {
                    libraryStore.upsert(show: show, shelf: .waiting)
                } else {
                    libraryStore.move(showID: show.id, to: .waiting)
                }
                if libraryStore.failedChange == nil { undo = nil }
            case .markFinished:
                changeShelf(to: .finished)
            }
        } label: {
            shelfLabel(action.title, icon: action.icon)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("detail-library-section")
        .accessibilityHint(action == .markFinished ? "Marks the show as finished" : "")
    }

    /// A content-width paper capsule: light on the cover, still a 44 pt target. Solid, so it
    /// reads the same with Reduce Transparency.
    private func shelfLabel(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(WatchGuide.ink)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .frame(minHeight: 44)
        .background(WatchGuide.paper, in: Capsule())
        .contentShape(Capsule())
    }

    private func changeShelf(to destination: LibraryShelf?) {
        guard let original = libraryStore.trackedShow(for: show.id) else { return }
        if let destination {
            libraryStore.move(showID: original.id, to: destination)
        } else {
            libraryStore.remove(showID: original.id)
        }
        // Nothing to undo if it couldn't be saved.
        guard libraryStore.shelf(for: original.id) == destination else { return }
        undo = ShowDetailShelfChange(original: original, destination: destination, scope: libraryStore.activeScopeID)
    }
}

/// The Undo bar shown after a shelf change.
struct ShowDetailUndoBar: View {
    @EnvironmentObject private var libraryStore: LibraryStore
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let change: ShowDetailShelfChange
    @Binding var undo: ShowDetailShelfChange?

    private var undoMessage: String {
        switch change.destination {
        case .finished: "Marked as finished."
        case let destination?: "Moved to \(destination.title)."
        case nil: "Removed from Library."
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Text(undoMessage)
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Undo") {
                undo = nil
                guard change.scope == libraryStore.activeScopeID,
                      libraryStore.shelf(for: change.original.id) == change.destination else { return }
                if change.destination == nil {
                    libraryStore.upsert(show: change.original.asSeedShow, shelf: change.original.shelf, addedAt: change.original.addedAt)
                } else {
                    libraryStore.move(showID: change.original.id, to: change.original.shelf)
                }
                // Still there if it couldn't be saved, to try again.
                if libraryStore.failedChange != nil { undo = change }
            }
            .font(.subheadline.bold())
            .frame(minWidth: 44, minHeight: 44)
            Button {
                undo = nil
            } label: {
                Image(systemName: "xmark")
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Dismiss")
        }
        .padding(.leading, 16)
        .background(reduceTransparency ? AnyShapeStyle(WatchGuide.paper) : AnyShapeStyle(.regularMaterial))
    }
}

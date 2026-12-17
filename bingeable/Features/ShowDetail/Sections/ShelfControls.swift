import SwiftUI

/// A shelf change that can still be undone from the bar at the bottom of Show Detail.
struct ShowDetailShelfChange {
    let original: TrackedShow
    let destination: LibraryShelf?
    let scope: String
}

/// "Save to Waiting", or "Saved in {shelf}" with a menu to move or remove the show.
struct ShowDetailShelfControl: View {
    @EnvironmentObject private var libraryStore: LibraryStore
    let show: Show
    @Binding var undo: ShowDetailShelfChange?

    var body: some View {
        if let shelf = libraryStore.shelf(for: show.id) {
            Menu {
                ForEach(LibraryShelf.allCases.filter { $0 != shelf }) { destination in
                    Button("Move to \(destination.title)", systemImage: destination.systemImage) {
                        changeShelf(to: destination)
                    }
                }
                Button("Remove from Library", systemImage: "trash", role: .destructive) {
                    changeShelf(to: nil)
                }
            } label: {
                shelfLabel("Saved in \(shelf.title)", icon: "bookmark.fill", opensMenu: true)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("detail-library-section")
        } else {
            Button {
                libraryStore.upsert(show: show, shelf: .waiting)
                undo = nil
            } label: {
                shelfLabel("Save to Waiting", icon: "plus")
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("detail-library-section")
        }
    }

    /// A content-width paper capsule: light on the cover, still a 44 pt target. Solid, so it
    /// reads the same with Reduce Transparency.
    private func shelfLabel(_ title: String, icon: String, opensMenu: Bool = false) -> some View {
        HStack(spacing: 6) {
            Label(title, systemImage: icon)
            if opensMenu {
                Image(systemName: "chevron.down")
                    .imageScale(.small)
                    .accessibilityHidden(true)
            }
        }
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
        undo = ShowDetailShelfChange(original: original, destination: destination, scope: libraryStore.activeScopeID)
        if let destination {
            libraryStore.move(showID: original.id, to: destination)
        } else {
            libraryStore.remove(showID: original.id)
        }
    }
}

/// The Undo bar shown after a shelf change.
struct ShowDetailUndoBar: View {
    @EnvironmentObject private var libraryStore: LibraryStore
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let change: ShowDetailShelfChange
    @Binding var undo: ShowDetailShelfChange?

    var body: some View {
        HStack(spacing: 12) {
            Text(change.destination.map { "Moved to \($0.title)." } ?? "Removed from Library.")
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Undo") {
                defer { undo = nil }
                guard change.scope == libraryStore.activeScopeID,
                      libraryStore.shelf(for: change.original.id) == change.destination else { return }
                if change.destination == nil {
                    libraryStore.upsert(show: change.original.asSeedShow, shelf: change.original.shelf, addedAt: change.original.addedAt)
                } else {
                    libraryStore.move(showID: change.original.id, to: change.original.shelf)
                }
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

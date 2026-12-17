import SwiftUI

/// A shelf change that can still be undone from the bar at the bottom of Show Detail.
struct ShowDetailShelfChange {
    let original: TrackedShow
    let destination: LibraryShelf?
    let scope: String
}

/// "Save to Waiting", or "Saved". Tapping "Saved" turns the capsule, in place, into the shelf
/// choices (the current one filled) and a remove button, so nothing on the cover moves and no
/// system menu opens over it.
struct ShowDetailShelfControl: View {
    @EnvironmentObject private var libraryStore: LibraryStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let show: Show
    @Binding var undo: ShowDetailShelfChange?
    @State private var isPicking = false

    var body: some View {
        Group {
            if let shelf = libraryStore.shelf(for: show.id) {
                if isPicking {
                    picker(current: shelf)
                        .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .leading)))
                } else {
                    Button {
                        setPicking(true)
                    } label: {
                        shelfLabel("Saved", icon: "bookmark.fill", opensChoices: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("detail-library-section")
                    .accessibilityLabel("Saved in \(shelf.title)")
                    .accessibilityHint("Shows options to move or remove the show")
                    .transition(.opacity)
                }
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
        .onChange(of: libraryStore.shelf(for: show.id)) { _, shelf in
            if shelf == nil { isPicking = false }
        }
    }

    /// The choices in one row, the same height as the capsule they replace. Scrolls sideways
    /// only when it doesn't fit (small phones, large text).
    private func picker(current: LibraryShelf) -> some View {
        let row = HStack(spacing: 6) {
            ForEach(LibraryShelf.allCases) { destination in
                let isCurrent = destination == current
                Button {
                    if isCurrent { setPicking(false) } else { choose(destination) }
                } label: {
                    choiceLabel(destination.title, isCurrent: isCurrent)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isCurrent ? destination.title : "Move to \(destination.title)")
                .accessibilityAddTraits(isCurrent ? .isSelected : [])
            }
            Button {
                choose(nil)
            } label: {
                Image(systemName: "trash")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .overlay(Circle().strokeBorder(.white.opacity(0.5)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove from Library")
        }
        return ViewThatFits(in: .horizontal) {
            row
            ScrollView(.horizontal) { row }
                .scrollIndicators(.hidden)
        }
    }

    /// The current shelf is a filled paper capsule with a check; the others are outlined in white.
    private func choiceLabel(_ title: String, isCurrent: Bool) -> some View {
        HStack(spacing: 5) {
            if isCurrent {
                Image(systemName: "checkmark")
                    .imageScale(.small)
                    .accessibilityHidden(true)
            }
            Text(title)
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(isCurrent ? WatchGuide.ink : .white)
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .background(isCurrent ? WatchGuide.paper : .clear, in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(isCurrent ? 0 : 0.5)))
        .contentShape(Capsule())
    }

    /// A content-width paper capsule: light on the cover, still a 44 pt target. Solid, so it
    /// reads the same with Reduce Transparency.
    private func shelfLabel(_ title: String, icon: String, opensChoices: Bool = false) -> some View {
        HStack(spacing: 6) {
            Label(title, systemImage: icon)
            if opensChoices {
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

    private func setPicking(_ picking: Bool) {
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.3)) {
            isPicking = picking
        }
    }

    private func choose(_ destination: LibraryShelf?) {
        setPicking(false)
        changeShelf(to: destination)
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

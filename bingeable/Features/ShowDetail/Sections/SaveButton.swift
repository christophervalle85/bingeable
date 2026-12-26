import SwiftUI

/// "Save", or "Saved" for a show in the library. One tap saves the show, or removes it.
struct ShowDetailSaveButton: View {
    @EnvironmentObject private var libraryStore: LibraryStore
    @Environment(AppNotices.self) private var notices: AppNotices?
    let show: Show

    var body: some View {
        let isSaved = libraryStore.shelf(for: show.id) != nil
        Button {
            libraryStore.toggleSaved(show, telling: notices)
        } label: {
            // A content-width paper capsule: light on the cover, still a 44 pt target. Solid, so it
            // reads the same with Reduce Transparency.
            Label(isSaved ? "Saved" : "Save", systemImage: isSaved ? "bookmark.fill" : "bookmark")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(WatchGuide.ink)
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .frame(minHeight: 44)
                .background(WatchGuide.paper, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("detail-library-section")
        .accessibilityHint(isSaved ? "Removes the show from your library" : "Adds the show to your library")
    }
}

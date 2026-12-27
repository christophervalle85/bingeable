import SwiftUI

/// The bookmark on a poster: filled for a saved show. One tap saves the show, or removes it.
struct BookmarkButton: View {
    let name: String
    let isSaved: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: isSaved ? "bookmark.fill" : "bookmark")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(WatchGuide.paper)
                .frame(width: 36, height: 36)
                .background(.black.opacity(0.83), in: Circle())
                .overlay { Circle().strokeBorder(.white.opacity(0.38)) }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isSaved ? "Remove \(name) from library" : "Save \(name) to library")
        .accessibilityValue(isSaved ? "Saved" : "Not saved")
    }
}

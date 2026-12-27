import SwiftUI

struct LibraryPosterCard: View {
    let show: Show
    let destinationID: String
    let release: String
    var isReady = false
    /// False for a show removed since the Library was opened, whose card is faded.
    var isSaved = true
    var onToggleSaved: () -> Void = {}

    var body: some View {
        NavigationLink(value: show) {
            VStack(alignment: .leading, spacing: 5) {
                Color.clear
                    .aspectRatio(2.0 / 3.0, contentMode: .fit)
                    .overlay {
                        GeometryReader { geometry in
                            PosterImageView(
                                posterPath: show.posterPath,
                                width: geometry.size.width,
                                height: geometry.size.height
                            )
                        }
                        .accessibilityHidden(true)
                    }

                Text(show.name)
                    .font(.system(.headline, design: .serif))
                    .foregroundStyle(WatchGuide.ink)
                    .fixedSize(horizontal: false, vertical: true)

                Text(release)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isReady ? WatchGuide.green : WatchGuide.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(destinationID)
        .opacity(isSaved ? 1 : 0.4)
        .overlay(alignment: .topTrailing) {
            BookmarkButton(name: show.name, isSaved: isSaved, action: onToggleSaved)
                .accessibilityIdentifier("library-bookmark-\(show.id)")
                .padding(2)
        }
    }
}

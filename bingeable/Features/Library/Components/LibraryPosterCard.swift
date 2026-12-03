import SwiftUI

struct LibraryPosterCard: View {
    let show: Show
    let destinationID: String
    var release: String?
    var isReady = false
    var shelf: LibraryShelf?
    var onChangeShelf: (LibraryShelf?) -> Void = { _ in }

    var body: some View {
        NavigationLink {
            ShowDetailView(seedShow: show)
        } label: {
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

                if let release {
                    Text(release)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isReady ? WatchGuide.green : WatchGuide.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(destinationID)
        .overlay(alignment: .topTrailing) {
            if let shelf {
                Menu {
                    ForEach(LibraryShelf.allCases.filter { $0 != shelf }) { destination in
                        Button {
                            onChangeShelf(destination)
                        } label: {
                            Label("Move to \(destination.title)", systemImage: destination.systemImage)
                        }
                    }

                    Divider()

                    Button(role: .destructive) {
                        onChangeShelf(nil)
                    } label: {
                        Label("Remove from Library", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(.black.opacity(0.76), in: Circle())
                        .overlay { Circle().strokeBorder(.white.opacity(0.55)) }
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Manage \(show.name)")
                .accessibilityValue(shelf.title)
                .accessibilityIdentifier("library-overflow-\(show.id)")
                .padding(2)
            }
        }
    }
}

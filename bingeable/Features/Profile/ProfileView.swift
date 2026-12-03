import SwiftUI

struct ProfileView: View {
    @EnvironmentObject private var libraryStore: LibraryStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var watched: [TrackedShow] {
        libraryStore.trackedShows(in: .finished)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Profile")
                    .font(.system(.largeTitle, design: .serif))
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("profile-heading")

                VStack(alignment: .leading, spacing: 10) {
                    Text("Watched")
                        .font(.system(.title2, design: .serif))
                        .accessibilityAddTraits(.isHeader)

                    if watched.isEmpty {
                        Text("Shows you mark as finished appear here.")
                            .foregroundStyle(WatchGuide.muted)
                            .accessibilityIdentifier("profile-watched-empty")
                    } else {
                        LazyVGrid(
                            columns: Array(
                                repeating: GridItem(.flexible(), spacing: 12, alignment: .top),
                                count: dynamicTypeSize.isAccessibilitySize ? 1 : 2
                            ),
                            alignment: .leading,
                            spacing: 18
                        ) {
                            ForEach(watched) { show in
                                LibraryPosterCard(
                                    show: show.asSeedShow,
                                    destinationID: "profile-watched-\(show.id)"
                                )
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: 670, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
        }
        .foregroundStyle(WatchGuide.ink)
        .background(WatchGuide.paper.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbarBackground(WatchGuide.paper, for: .navigationBar)
    }
}

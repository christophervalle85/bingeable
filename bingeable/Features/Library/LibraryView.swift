import SwiftUI

struct LibraryView: View {
    @EnvironmentObject private var libraryStore: LibraryStore
    /// App-level: `LibraryRefreshCoordinator` keeps it current even while the Library is closed.
    @EnvironmentObject private var viewModel: LibraryViewModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .largeTitle) private var headingSize: CGFloat = 49
    @State private var pendingUndo: ShelfChange?
    @State private var isVisible = false
    @State private var visibilityID = UUID()

    private struct ShelfChange {
        let original: TrackedShow
        let updated: TrackedShow?
        let scope: String
    }

    private var trackedShows: [TrackedShow] {
        libraryStore.allTrackedShows()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header

                if let error = viewModel.hydrationErrorMessage {
                    Label(error, systemImage: "info.circle")
                        .font(.footnote)
                        .foregroundStyle(WatchGuide.muted)
                        .accessibilityIdentifier("library-hydration-banner")
                }

                if viewModel.guideSections.isEmpty {
                    emptyState
                } else {
                    ForEach(viewModel.guideSections) { section in
                        shelf(section)
                            .transition(cardTransition)
                    }
                }
            }
            // Only refresh results animate; seeding, scope changes and filters don't bump the revision.
            .animation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth, value: viewModel.refreshRevision)
            .frame(maxWidth: 670, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
        }
        .foregroundStyle(WatchGuide.ink)
        .background(WatchGuide.paper.ignoresSafeArea())
        .accessibilityIdentifier("library-list")
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let change = pendingUndo {
                undoBar(change)
            }
        }
        .onAppear {
            isVisible = true
            libraryStore.refresh()
            libraryStore.setLiveLibraryVisible(scenePhase == .active, for: visibilityID)
        }
        .onDisappear {
            isVisible = false
            libraryStore.setLiveLibraryVisible(false, for: visibilityID)
        }
        .onChange(of: scenePhase) {
            libraryStore.setLiveLibraryVisible(isVisible && scenePhase == .active, for: visibilityID)
        }
        .onChange(of: trackedShows) {
            if let change = pendingUndo, libraryStore.trackedShow(for: change.original.id) != change.updated {
                pendingUndo = nil
            }
        }
        .onChange(of: libraryStore.activeScopeID) {
            pendingUndo = nil
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            Text("Library")
                .font(.system(size: headingSize, design: .serif))
                .tracking(-1.8)
                .accessibilityAddTraits(.isHeader)

            Spacer(minLength: 0)

            NavigationLink {
                ProfileView()
            } label: {
                Image(systemName: "person.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(WatchGuide.green)
                    .frame(width: 37, height: 37)
                    .background(WatchGuide.green.opacity(0.09), in: Circle())
                    .overlay { Circle().strokeBorder(WatchGuide.muted.opacity(0.34)) }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Profile")
            .accessibilityIdentifier("library-profile-button")
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(trackedShows.isEmpty ? "Your library is empty" : "No shows in your queue")
                .font(.system(.title3, design: .serif))
            Text(trackedShows.isEmpty
                 ? "Save shows from Discover or Search to start building your queue."
                 : "Find the shows you’ve finished in Profile.")
                .font(.subheadline)
                .foregroundStyle(WatchGuide.muted)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("library-empty-all")
    }

    private func shelf(_ section: LibraryViewModel.GuideSection) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(section.group.title)
                .accessibilityIdentifier("library-section-\(section.id)")
                .font(.system(.title2, design: .serif))
                .accessibilityAddTraits(.isHeader)

            LazyVGrid(
                columns: Array(
                    repeating: GridItem(.flexible(), spacing: 12, alignment: .top),
                    count: dynamicTypeSize.isAccessibilitySize ? 1 : 2
                ),
                alignment: .leading,
                spacing: 18
            ) {
                ForEach(section.items) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        LibraryPosterCard(
                            show: item.show,
                            destinationID: "library-row-\(item.id)",
                            release: item.release,
                            isReady: item.isReady,
                            shelf: item.shelf
                        ) { destination in
                            changeShelf(for: item.id, to: destination)
                        }

                        if let capture = item.show.sampleSnapshotDate {
                            Text("Sample catalog · \(capture.formatted(date: .abbreviated, time: .omitted))")
                                .font(.caption)
                                .foregroundStyle(WatchGuide.muted)
                        }
                    }
                    .transition(cardTransition)
                }
            }
        }
    }

    /// A card that changes group fades (and, without Reduce Motion, scales) out and in.
    private var cardTransition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.94))
    }

    private func changeShelf(for showID: Int, to destination: LibraryShelf?) {
        let scope = libraryStore.activeScopeID
        guard let original = libraryStore.trackedShow(for: showID), original.shelf != destination else { return }

        if let destination {
            libraryStore.move(showID: showID, to: destination)
        } else {
            libraryStore.remove(showID: showID)
        }

        let updated = libraryStore.trackedShow(for: showID)
        if updated?.shelf == destination {
            pendingUndo = ShelfChange(original: original, updated: updated, scope: scope)
        }
    }

    private func undo(_ change: ShelfChange) {
        pendingUndo = nil
        let original = change.original
        guard libraryStore.activeScopeID == change.scope,
              libraryStore.trackedShow(for: original.id) == change.updated else { return }

        if change.updated == nil {
            libraryStore.upsert(show: original.asSeedShow, shelf: original.shelf, addedAt: original.addedAt)
        } else {
            libraryStore.move(showID: original.id, to: original.shelf)
        }
    }

    private func undoBar(_ change: ShelfChange) -> some View {
        HStack(spacing: 10) {
            Text(change.updated == nil ? "Removed \(change.original.name)." : "Moved \(change.original.name).")
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button("Undo") { undo(change) }
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 44)
                .accessibilityIdentifier("library-undo")

            Button {
                pendingUndo = nil
            } label: {
                Image(systemName: "xmark")
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 14)
        .background(WatchGuide.paper)
        .overlay(alignment: .top) { Divider() }
    }
}

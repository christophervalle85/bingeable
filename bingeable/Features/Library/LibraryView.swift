import SwiftUI

struct LibraryView: View {
    /// Goes to the top each time this changes.
    let topVisits: Int

    @EnvironmentObject private var libraryStore: LibraryStore
    @EnvironmentObject private var storage: LibraryStorage
    /// App-level: `LibraryRefreshCoordinator` keeps it current even while the Library is closed.
    @EnvironmentObject private var viewModel: LibraryViewModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .largeTitle) private var headingSize: CGFloat = 49
    @State private var position = ScrollPosition()
    @State private var pendingUndo: ShelfChange?
    /// Not persisted: Finished starts collapsed on each launch.
    @State private var isFinishedExpanded = false
    @State private var isVisible = false
    @State private var visibilityID = UUID()
    @State private var isSeeingChoices = false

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

                if isMissingEarlierShows {
                    EarlierShowsCard(isKept: storage.place == .newerShows) { isSeeingChoices = true }
                }

                if let error = viewModel.hydrationErrorMessage {
                    Label(error, systemImage: "info.circle")
                        .font(.footnote)
                        .foregroundStyle(WatchGuide.muted)
                        .accessibilityIdentifier("library-hydration-banner")
                }

                if libraryStore.isMissingAccountShows {
                    accountLoadState
                } else if !viewModel.hasQueueSections, !(isMissingEarlierShows && trackedShows.isEmpty) {
                    // With only the earlier shows missing, the card above says so, and "empty"
                    // would contradict it.
                    emptyState
                }

                ForEach(queueSections) { section in
                    shelf(section)
                        .transition(cardTransition)
                }

                if let finished = finishedSection {
                    finishedShelf(finished)
                        .transition(cardTransition)
                }
            }
            // Only refresh results animate; seeding, scope changes and filters don't bump the revision.
            .animation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth, value: viewModel.refreshRevision)
            .frame(maxWidth: 670, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
        }
        .scrollPosition($position)
        .onChange(of: topVisits) { position.scrollTo(edge: .top) }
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
        .fullScreenCover(isPresented: $isSeeingChoices) {
            StorageProblemView { isSeeingChoices = false }
        }
        .onChange(of: storage.problem) {
            if storage.problem == nil { isSeeingChoices = false }
        }
    }

    /// Only a guest's: an account's shows are read again from the account.
    private var isMissingEarlierShows: Bool {
        storage.problem != nil && libraryStore.activeScopeID == LibraryStore.guestScopeID
    }

    private var queueSections: [LibraryViewModel.GuideSection] {
        viewModel.guideSections.filter { $0.group != .finished }
    }

    private var finishedSection: LibraryViewModel.GuideSection? {
        viewModel.guideSections.first { $0.group == .finished }
    }

    private var header: some View {
        Text("Library")
            .font(.system(size: headingSize, design: .serif))
            .tracking(-1.8)
            .accessibilityAddTraits(.isHeader)
    }

    /// Until an account's shows have been read into a library that started without them.
    private var accountLoadState: some View {
        let isLoading = libraryStore.accountLoad == .loading
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                if isLoading { ProgressView().tint(WatchGuide.muted).accessibilityHidden(true) }
                Text(verbatim: isLoading ? "Getting your library" : "Your library hasn\u{2019}t loaded yet")
                    .font(.system(.title3, design: .serif))
                    .accessibilityAddTraits(.isHeader)
            }
            Text(verbatim: accountLoadExplanation)
                .font(.subheadline)
                .foregroundStyle(WatchGuide.muted)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(isLoading ? "library-account-loading" : "library-account-unavailable")
    }

    private var accountLoadExplanation: String {
        switch libraryStore.accountLoad {
        case .loading:
            "Your saved shows are loading from your account."
        case let .notSaved(isDeviceFull):
            "Your shows are in your account, but they can\u{2019}t be saved on this \(UIDevice.current.model) right now."
                + (isDeviceFull ? " It may be full." : "")
        case .unavailable, nil:
            "Your saved shows load from your account once Bingeable can reach it."
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(trackedShows.isEmpty ? "Your library is empty" : "No shows in your queue")
                .font(.system(.title3, design: .serif))
            Text(emptyStateMessage)
                .font(.subheadline)
                .foregroundStyle(WatchGuide.muted)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("library-empty-all")
    }

    private var emptyStateMessage: String {
        if trackedShows.isEmpty || finishedSection == nil {
            return "Save shows from Discover or Search to start building your queue."
        }
        return "Everything you’ve saved is finished. Save something new from Discover or Search."
    }

    private func shelf(_ section: LibraryViewModel.GuideSection) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(section.group.title)
                .accessibilityIdentifier("library-section-\(section.id)")
                .font(.system(.title2, design: .serif))
                .accessibilityAddTraits(.isHeader)

            posterGrid(section.items)
        }
    }

    /// Finished sits last and starts collapsed; expanded, it works like any other shelf.
    private func finishedShelf(_ section: LibraryViewModel.GuideSection) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth) {
                    isFinishedExpanded.toggle()
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(section.group.title)
                        .font(.system(.title2, design: .serif))
                    Text(section.items.count, format: .number)
                        .font(.subheadline)
                        .foregroundStyle(WatchGuide.muted)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(WatchGuide.muted)
                        .rotationEffect(.degrees(isFinishedExpanded ? 90 : 0))
                        // The chevron turns only when motion is allowed; with Reduce Motion it snaps.
                        .animation(reduceMotion ? nil : .smooth, value: isFinishedExpanded)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(section.group.title)
            .accessibilityValue("\(section.items.count) \(section.items.count == 1 ? "show" : "shows"), \(isFinishedExpanded ? "expanded" : "collapsed")")
            .accessibilityHint(isFinishedExpanded ? "Hides finished shows" : "Shows finished shows")
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("library-finished-toggle")

            if isFinishedExpanded {
                posterGrid(section.items)
                    .transition(.opacity)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("library-section-\(section.id)")
    }

    private func posterGrid(_ items: [LibraryViewModel.GuideItem]) -> some View {
        LazyVGrid(
            columns: Array(
                repeating: GridItem(.flexible(), spacing: 12, alignment: .top),
                count: dynamicTypeSize.isAccessibilitySize ? 1 : 2
            ),
            alignment: .leading,
            spacing: 18
        ) {
            ForEach(items) { item in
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

#if DEBUG
                    if let capture = item.show.sampleSnapshotDate {
                        Text("Sample catalog · \(capture.formatted(date: .abbreviated, time: .omitted))")
                            .font(.caption)
                            .foregroundStyle(WatchGuide.muted)
                    }
#endif
                }
                .transition(cardTransition)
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
        // Still there if it couldn't be saved, to try again.
        if libraryStore.failedChange != nil { pendingUndo = change }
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

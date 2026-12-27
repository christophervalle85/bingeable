import SwiftUI

struct LibraryView: View {
    /// Goes to the top each time this changes.
    let topVisits: Int
    /// Whether its tab is the one on the screen, also with a show's page over it.
    let isOpen: Bool

    @EnvironmentObject private var libraryStore: LibraryStore
    @EnvironmentObject private var storage: LibraryStorage
    /// App-level: `LibraryRefreshCoordinator` keeps it current even while the Library is closed.
    @EnvironmentObject private var viewModel: LibraryViewModel
    @Environment(AppNotices.self) private var notices: AppNotices?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .largeTitle) private var headingSize: CGFloat = 49
    @State private var position = ScrollPosition()
    @State private var held = HeldLibraryCards()
    @State private var isVisible = false
    @State private var visibilityID = UUID()
    @State private var isSeeingChoices = false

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
                } else if sections.isEmpty, !isMissingEarlierShows {
                    // With only the earlier shows missing, the card above says so, and "empty"
                    // would contradict it.
                    emptyState
                }

                ForEach(sections) { section in
                    shelf(section)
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
        // The initial change also comes after each return from a show's page, which isn't leaving.
        .onChange(of: isOpen, initial: true) {
            if !isOpen { startOver() } else if libraryStore.libraryOpenedAt == nil { libraryStore.libraryOpenedAt = .now }
        }
        .onChange(of: libraryStore.activeScopeID) { startOver() }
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

    /// With the cards whose bookmark was tapped still in their places.
    private var sections: [LibraryViewModel.GuideSection] {
        held.placed(in: viewModel.guideSections)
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
            Text("Your library is empty")
                .font(.system(.title3, design: .serif))
            Text("Save shows from Discover or Search to start building your queue.")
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

            posterGrid(section.items)
        }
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
                        isSaved: libraryStore.shelf(for: item.id) != nil
                    ) { toggleSaved(item.show) }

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

    /// Lets go of the removed cards, and of what they could be put back as.
    private func startOver() {
        libraryStore.libraryOpenedAt = isOpen ? .now : nil
        held.letGo()
    }

    private func toggleSaved(_ show: Show) {
        held.hold(show.id, in: sections)
        libraryStore.toggleSaved(show, telling: notices)
    }
}

import Network
import SwiftUI

struct DiscoverView: View {
    @EnvironmentObject private var appContainer: AppContainer
    @EnvironmentObject private var libraryStore: LibraryStore
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var viewModel = DiscoverViewModel()
    @State private var pendingUndo: BookmarkChange?

    private struct BookmarkChange {
        let original: TrackedShow
        let destination: LibraryShelf?
        let scopeID: String
    }

    private let edge: CGFloat = 16

    var body: some View {
        let catalog = viewModel.guideCatalog
        let usesSharedCatalog = appContainer.discoverCatalogRepository != nil
        let observesCatalogNetwork = usesSharedCatalog && scenePhase == .active
        let hasCachedCatalog = usesSharedCatalog && viewModel.cachedDiscoverPage != nil
        let deadlines = usesSharedCatalog
            ? viewModel.catalogDeadlines
            : Set(catalog.shows.compactMap { WatchGuideRelease.evidenceExpiry($0) })
        let shelves = Dictionary(libraryStore.items.map { ($0.showID, $0.shelf) }, uniquingKeysWith: { first, _ in first })

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 26) {
                Text("The watch guide")
                    .font(.system(.largeTitle, design: .serif))
                    .fontWeight(.medium)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, edge)

                if !usesSharedCatalog, !appContainer.hasTMDBAPIKey, !catalog.shows.isEmpty {
                    Text(sampleCatalogLabel)
                        .font(.subheadline)
                        .foregroundStyle(WatchGuide.muted)
                        .padding(.horizontal, edge)
                }

                if let message = viewModel.errorMessage {
                    errorBanner(message: message, showingSavedCatalog: hasCachedCatalog)
                } else if usesSharedCatalog, viewModel.showsOfflineCatalogStatus {
                    Label("Offline. Showing the saved Discover catalog.", systemImage: "wifi.slash")
                        .font(.subheadline)
                        .foregroundStyle(WatchGuide.muted)
                        .padding(.horizontal, edge)
                        .accessibilityIdentifier("discover-catalog-offline")
                }

                if catalog.shows.isEmpty {
                    if !hasCachedCatalog, viewModel.isLoading || (usesSharedCatalog && viewModel.errorMessage == nil) {
                        ProgressView("Loading Discover")
                            .padding(.horizontal, edge)
                    } else if viewModel.errorMessage == nil || hasCachedCatalog {
                        Text("No shows are available.")
                            .foregroundStyle(WatchGuide.muted)
                            .padding(.horizontal, edge)
                            .accessibilityIdentifier("discover-catalog-empty")
                    }
                } else {
                    if !catalog.features.isEmpty {
                        featuredShows(catalog, shelves: shelves)
                    }
                    let bingeWorthy = catalog.bingeWorthyShows
                    if !bingeWorthy.isEmpty {
                        bingeWorthyRail(bingeWorthy, catalog: catalog, shelves: shelves)
                    } else if !usesSharedCatalog, viewModel.isLoading || viewModel.isHydratingDetails {
                        ProgressView("Checking which seasons are complete")
                            .font(.subheadline)
                            .foregroundStyle(WatchGuide.muted)
                            .padding(.horizontal, edge)
                            .accessibilityIdentifier("discover-verifying-readiness")
                    }
                    genreRails(catalog, shelves: shelves)
                    releaseRails(catalog, shows: catalog.remainingShows, shelves: shelves)
                }
            }
            .padding(.vertical, 20)
            .frame(maxWidth: 800)
            .frame(maxWidth: .infinity)
        }
        .background(WatchGuide.paper.ignoresSafeArea())
        .foregroundStyle(WatchGuide.ink)
        .scrollIndicators(.hidden)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let change = pendingUndo, change.scopeID == libraryStore.activeScopeID,
               shelves[change.original.id] == change.destination {
                undoBanner(for: change)
            }
        }
        .onChange(of: libraryStore.activeScopeID) { pendingUndo = nil }
        .onChange(of: shelves) {
            if let change = pendingUndo, shelves[change.original.id] != change.destination {
                pendingUndo = nil
            }
        }
        .navigationTitle("Discover")
        .task(id: observesCatalogNetwork) {
            guard observesCatalogNetwork else { return }
            await observeCatalogNetwork()
        }
        .refreshReadiness(at: deadlines, onActivation: { await loadDiscover() }, onDeadline: checkCatalogDeadline)
        .refreshable { await loadDiscover(force: true) }
        .navigationDestination(for: Show.self) { show in
            ShowDetailView(seedShow: show)
                .toolbar(.visible, for: .navigationBar)
        }
    }

    private func observeCatalogNetwork() async {
        viewModel.updateCatalogNetworkPath(isOffline: nil)
        let monitor = NWPathMonitor()
        defer { monitor.cancel() }

        for await path in monitor {
            guard !Task.isCancelled else { return }
            switch path.status {
            case .satisfied:
                viewModel.updateCatalogNetworkPath(isOffline: false)
            case .unsatisfied:
                viewModel.updateCatalogNetworkPath(isOffline: true)
            default:
                viewModel.updateCatalogNetworkPath(isOffline: nil)
            }
        }
    }

    private func loadDiscover(force: Bool = false) async {
        guard !AppConfiguration.isRunningInPreviewHost || AppConfiguration.discoverPreviewDataLoadingEnabled else { return }
        if let repository = appContainer.discoverCatalogRepository {
            await viewModel.loadCatalog(using: repository, force: force)
        } else if force {
            await viewModel.refresh(using: appContainer.showRepository)
        } else {
            await viewModel.load(using: appContainer.showRepository)
        }
    }

    private func checkCatalogDeadline() async {
        if let repository = appContainer.discoverCatalogRepository {
            await viewModel.catalogDeadlineReached(using: repository)
        } else {
            await loadDiscover()
        }
    }

    private var sampleCatalogLabel: String {
        guard let capture = PilotCatalog.capturedAt else { return "Sample catalog" }
        return "Sample catalog · \(capture.formatted(date: .abbreviated, time: .omitted))"
    }

    private func featuredShows(_ catalog: DiscoverGuideCatalog, shelves: [Int: LibraryShelf]) -> some View {
        let singleFeature = catalog.features.count == 1
        let columns = Array(repeating: GridItem(.flexible(), spacing: 14, alignment: .top), count: singleFeature || typeSize.isAccessibilitySize ? 1 : 2)
        return LazyVGrid(columns: columns, alignment: .leading, spacing: 18) {
            ForEach(catalog.features) { show in
                posterCard(show, fact: catalog.fact(for: show, featured: true), shelf: shelves[show.id], feature: true, wide: singleFeature)
            }
        }
        .padding(.horizontal, edge)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("discover-featured")
    }

    private func genreRails(_ catalog: DiscoverGuideCatalog, shelves: [Int: LibraryShelf]) -> some View {
        ForEach(catalog.genreRows) { row in
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle(row.title)
                posterRail(row.id, shows: row.shows) { show, width in
                    posterCard(
                        show,
                        fact: catalog.fact(for: show, fromStart: true),
                        shelf: shelves[show.id],
                        posterWidth: width,
                        idPrefix: "discover-\(row.id)"
                    )
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("discover-section-\(row.id)")
        }
    }

    private func bingeWorthyRail(
        _ shows: [Show],
        catalog: DiscoverGuideCatalog,
        shelves: [Int: LibraryShelf]
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                sectionTitle("Binge-worthy shows")
                Text("Highly rated on TMDB, with a full first season.")
                    .font(.subheadline)
                    .foregroundStyle(WatchGuide.muted)
                    .padding(.horizontal, edge)
            }

            posterRail("binge-worthy", shows: shows) { show, width in
                posterCard(
                    show,
                    fact: catalog.fact(for: show, fromStart: true),
                    shelf: shelves[show.id],
                    posterWidth: width,
                    idPrefix: "discover-binge-worthy"
                )
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("discover-section-binge-worthy")
    }

    private func releaseRails(
        _ catalog: DiscoverGuideCatalog,
        shows: [Show],
        shelves: [Int: LibraryShelf]
    ) -> some View {
        ForEach(catalog.rows(for: shows)) { row in
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle(row.title)
                posterRail(row.id, shows: row.shows) { show, width in
                    posterCard(
                        show,
                        fact: catalog.fact(for: show, verifying: viewModel.isLoading || viewModel.isHydratingDetails),
                        shelf: shelves[show.id],
                        posterWidth: width,
                        factIsVerified: !catalog.verifiedSeasons(for: show).isEmpty
                    )
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("discover-section-\(row.id)")
        }
    }

    private func posterRail<Card: View>(
        _ id: String,
        shows: [Show],
        @ViewBuilder card: @escaping (Show, CGFloat) -> Card
    ) -> some View {
        let width: CGFloat = typeSize.isAccessibilitySize ? 188 : 136

        return ScrollView(.horizontal) {
            // Measure the row against its tallest caption, not just its first poster.
            HStack(alignment: .top, spacing: 12) {
                ForEach(shows) { show in
                    card(show, width)
                        .frame(width: width, alignment: .topLeading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .contentMargins(.horizontal, edge, for: .scrollContent)
        .scrollIndicators(.hidden)
        .accessibilityIdentifier("discover-rail-\(id)")
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(.title2, design: .serif))
            .fontWeight(.medium)
            .accessibilityAddTraits(.isHeader)
            .padding(.horizontal, edge)
    }

    private func posterCard(
        _ show: Show,
        fact: String?,
        shelf: LibraryShelf?,
        feature: Bool = false,
        wide: Bool = false,
        posterWidth: CGFloat? = nil,
        factIsVerified: Bool = true,
        idPrefix: String = "discover"
    ) -> some View {
        ZStack(alignment: .topTrailing) {
            NavigationLink(value: show) {
                if wide {
                    wideFeature(show, fact: fact)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        if let posterWidth {
                            PosterImageView(posterPath: show.posterPath, width: posterWidth, height: posterWidth * 1.5)
                        } else {
                            GeometryReader { bounds in
                                PosterImageView(posterPath: show.posterPath, width: bounds.size.width, height: bounds.size.height)
                            }
                            .aspectRatio(feature ? 4.0 / 5 : 2.0 / 3, contentMode: .fit)
                        }

                        Text(show.name)
                            .font(.system(feature ? .title3 : .body, design: .serif).weight(.medium))
                            .foregroundStyle(WatchGuide.ink)
                            .fixedSize(horizontal: false, vertical: true)

                        if let fact {
                            Text(fact)
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(factIsVerified ? WatchGuide.green : WatchGuide.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens show details")
            .accessibilityIdentifier("\(idPrefix)-card-\(show.id)")

            DiscoverQuickSaveButton(shelf: shelf) { destination in
                changeShelf(for: show, from: shelf, to: destination)
            }
            .padding(6)
            .accessibilityIdentifier("\(idPrefix)-save-\(show.id)")
        }
    }

    private func wideFeature(_ show: Show, fact: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(show.name)
                .font(.system(.largeTitle, design: .serif).weight(.medium))
            if let fact {
                Text(fact)
                    .font(.subheadline.weight(.semibold))
            }
        }
        .foregroundStyle(.white)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, minHeight: 180, alignment: .bottomLeading)
        .padding(16)
        .background {
            GeometryReader { bounds in
                WatchGuideArtwork(path: show.backdropPath ?? show.posterPath, wide: true)
                    .frame(width: bounds.size.width, height: bounds.size.height)
            }
            .overlay {
                LinearGradient(colors: [.clear, .black.opacity(0.93)], startPoint: .top, endPoint: .bottom)
            }
            .accessibilityHidden(true)
        }
        .background(WatchGuide.green)
        .clipShape(.rect(cornerRadius: 8))
    }

    private func changeShelf(for show: Show, from expected: LibraryShelf?, to destination: LibraryShelf?) {
        let original = libraryStore.trackedShow(for: show.id)
        guard original?.shelf == expected, expected != destination else { return }

        guard let original else {
            if let destination {
                libraryStore.upsert(show: show, shelf: destination)
            }
            return
        }

        if let destination {
            libraryStore.move(showID: show.id, to: destination)
        } else {
            libraryStore.remove(showID: show.id)
        }
        if libraryStore.shelf(for: show.id) == destination {
            pendingUndo = BookmarkChange(original: original, destination: destination, scopeID: libraryStore.activeScopeID)
        }
    }

    private func undo(_ change: BookmarkChange) {
        pendingUndo = nil
        let original = change.original
        guard libraryStore.activeScopeID == change.scopeID,
              libraryStore.shelf(for: original.id) == change.destination else { return }

        if change.destination == nil {
            libraryStore.upsert(show: original.asSeedShow, shelf: original.shelf, addedAt: original.addedAt)
        } else {
            libraryStore.move(showID: original.id, to: original.shelf)
        }
    }

    private func undoBanner(for change: BookmarkChange) -> some View {
        HStack(spacing: 12) {
            Group {
                if let destination = change.destination {
                    Text("Moved \(change.original.name) to \(destination.title).")
                } else {
                    Text("Removed \(change.original.name) from \(change.original.shelf.title).")
                }
            }
            .font(.subheadline)
            .frame(maxWidth: .infinity, alignment: .leading)

            Button("Undo") { undo(change) }
                .buttonStyle(.bordered)
            Button {
                pendingUndo = nil
            } label: {
                Image(systemName: "xmark")
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("Dismiss")
        }
        .padding(.leading, 16)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .background(.regularMaterial)
    }

    private func errorBanner(message: String, showingSavedCatalog: Bool) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                Text(viewModel.catalogIsOffline ? "You’re offline" : "Could not refresh Discover")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(WatchGuide.ink)

                if showingSavedCatalog {
                    Text("Showing the saved Discover catalog.")
                        .font(.caption)
                        .foregroundStyle(WatchGuide.muted)
                }

                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }

            Spacer(minLength: 8)

            Button("Retry") {
                Task {
                    await loadDiscover(force: true)
                }
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .tint(.red)
        }
        .padding(12)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.red.opacity(0.1))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.red.opacity(0.2), lineWidth: 1)
        }
        .padding(.horizontal, 16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("discover-catalog-error")
    }

}

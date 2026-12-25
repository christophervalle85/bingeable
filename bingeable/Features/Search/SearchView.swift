import SwiftUI

struct SearchView: View {
    @EnvironmentObject private var appContainer: AppContainer
    @EnvironmentObject private var libraryStore: LibraryStore
    @EnvironmentObject private var recentSearchStore: RecentSearchStore
    @StateObject private var viewModel = SearchViewModel()
    @State private var pendingUndo: BookmarkChange?
    @FocusState private var isEditing: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    private struct BookmarkChange {
        let showID: Int
        let name: String
        let original: TrackedShow?
        let destination: LibraryShelf?
        let scopeID: String
        let addedAt: Date?
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Search")
                    .font(.system(.largeTitle, design: .serif, weight: .medium))
                    .accessibilityAddTraits(.isHeader)
                HStack {
                    Image(systemName: "magnifyingglass").accessibilityHidden(true)
                    TextField("Search shows", text: $viewModel.query)
                        .focused($isEditing)
                        .accessibilityIdentifier("search-query")
                        .accessibilityHint(viewModel.query.isEmpty ? "Search by title" : "\(viewModel.displayedResults.count) results")
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .onSubmit {
                            isEditing = false
                            search(.submit)
                        }
                    if viewModel.isCatalogPath, viewModel.isSearching {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel("Searching")
                    }
                    if !viewModel.query.isEmpty {
                        Button { viewModel.query = "" } label: {
                            Image(systemName: "xmark.circle.fill").frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityLabel("Clear text")
                    }
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 48)
                .glassEffect(.regular, in: Capsule())

                if viewModel.isCatalogPath {
                    if viewModel.notice == .keepTyping {
                        Text("Keep typing to search, or press Search.")
                            .foregroundStyle(WatchGuide.muted)
                            .accessibilityIdentifier("search-keep-typing")
                    } else if let error = viewModel.errorMessage {
                        errorNotice(error)
                    }
                } else if viewModel.isSearching {
                    // Legacy path, as before: the spinner or the error replaces the results.
                    ProgressView().accessibilityLabel("Searching")
                } else if let error = viewModel.errorMessage {
                    Text(error)
                        .foregroundStyle(WatchGuide.muted)
                        .accessibilityIdentifier("search-error-message")
                }

                if !viewModel.showsResults {
                    EmptyView()
                } else if viewModel.shouldShowNoResultsState {
                    Text("No shows found").accessibilityIdentifier("search-empty-no-results")
                } else if !viewModel.shouldShowInitialPrompt {
                    let recent = viewModel.shouldShowRecents
#if DEBUG
                    if !recent, appContainer.searchCatalogRepository == nil,
                       !appContainer.hasTMDBAPIKey, let sampleDate = PilotCatalog.capturedAt {
                        Text("Sample catalog · \(sampleDate.formatted(date: .abbreviated, time: .omitted))")
                            .font(.footnote)
                            .foregroundStyle(WatchGuide.muted)
                    }
#endif
                    if recent {
                        HStack {
                            Text("Recently viewed")
                                .font(.system(.title2, design: .serif))
                                .accessibilityAddTraits(.isHeader)
                                .accessibilityIdentifier("search-recents-section")
                            Spacer()
                            Button { viewModel.clearRecentShows(using: recentSearchStore) } label: {
                                Text("Clear all").frame(minHeight: 44)
                            }
                                .accessibilityIdentifier("search-recents-clear")
                        }
                    }
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: typeSize.isAccessibilitySize ? 1 : 2), alignment: .leading, spacing: 18) {
                        ForEach(recent ? viewModel.recentShows : viewModel.displayedResults) { show in
                            VStack(alignment: .leading, spacing: 6) {
                                NavigationLink {
                                    ShowDetailView(seedShow: show)
                                        .onAppear { viewModel.recordViewedShow(show, using: recentSearchStore) }
                                } label: {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Color.clear.aspectRatio(2.0/3.0, contentMode: .fit)
                                            .overlay {
                                                GeometryReader { box in
                                                    PosterImageView(posterPath: show.posterPath, width: box.size.width, height: box.size.height)
                                                }
                                            }
                                        Text(show.name).font(.system(.headline, design: .serif))
                                        if !recent, let readiness = viewModel.readiness(for: show.id) {
                                            VStack(alignment: .leading, spacing: 1) {
                                                Text(readiness.label)
                                                    .font(.footnote.weight(.semibold))
                                                    .foregroundStyle(readiness.isVerified ? WatchGuide.green : WatchGuide.muted)
                                                if let status = readiness.status {
                                                    Text(status)
                                                        .font(.footnote)
                                                        .foregroundStyle(WatchGuide.muted)
                                                }
                                            }
                                        }
                                    }
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("\(recent ? "search-recent" : "search-result")-\(show.id)")
                            }
                            .overlay(alignment: .topTrailing) {
                                bookmark(for: show)
                                .padding(4)
                            }
                        }
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollDismissesKeyboard(.interactively)
        .accessibilityIdentifier("search-scroll")
        .foregroundStyle(WatchGuide.ink)
        .background(WatchGuide.paper)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let pendingUndo, canUndo(pendingUndo) {
                undoBanner(for: pendingUndo)
            }
        }
        .onChange(of: libraryStore.activeScopeID) { pendingUndo = nil }
        .onChange(of: pendingUndo.map(canUndo)) { _, isCurrent in
            if isCurrent == false { pendingUndo = nil }
        }
        .onAppear { viewModel.loadRecentShows(from: recentSearchStore) }
        .onChange(of: viewModel.query) { _, _ in search() }
        .onChange(of: viewModel.notice) { _, notice in announce(notice) }
        .refreshReadiness(
            at: viewModel.catalogReadinessDeadlines,
            onActivation: { viewModel.reevaluateCatalogReadiness() },
            onDeadline: { viewModel.reevaluateCatalogReadiness() }
        )
    }

    private func search(_ trigger: SearchTrigger = .typing) {
        viewModel.handleQueryChange(
            using: appContainer.showRepository,
            catalogRepository: appContainer.searchCatalogRepository,
            recentSearchStore: recentSearchStore,
            trigger: trigger
        )
    }

    /// Reads a new catalog notice aloud; the row appears above results VoiceOver may be in.
    private func announce(_ notice: SearchNotice?) {
        guard let notice, notice != .keepTyping, let message = viewModel.errorMessage else { return }
        let text = [message, viewModel.limitedDetailMessage].compactMap { $0 }.joined(separator: " ")
        AccessibilityNotification.Announcement(text).post()
    }

    /// The error line, the Limited notice's second line, and Retry. The results stay below.
    private func errorNotice(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(message)
                    .accessibilityIdentifier("search-error-message")
                if let detail = viewModel.limitedDetailMessage {
                    Text(detail)
                        .font(.footnote)
                }
            }
            .foregroundStyle(WatchGuide.muted)

            if appContainer.searchCatalogRepository != nil {
                retryButton
            }
        }
    }

    /// Disabled during a 429 cooldown. The timeline redraws it half a second after the
    /// cooldown ends, so `isCoolingDown` is surely false by then; nothing is searched until
    /// the person presses it.
    @ViewBuilder
    private var retryButton: some View {
        if case let .limited(until) = viewModel.notice {
            TimelineView(.explicit([until.addingTimeInterval(0.5)])) { _ in
                retryButton(disabled: viewModel.isCoolingDown)
            }
        } else {
            retryButton(disabled: false)
        }
    }

    private func retryButton(disabled: Bool) -> some View {
        Button("Retry") { search(.retry) }
            .buttonStyle(.bordered)
            .frame(minHeight: 44)
            .disabled(disabled)
            .accessibilityHint(disabled ? Text("Available again in a moment.") : Text(""))
            .accessibilityIdentifier("search-retry")
    }

    private func bookmark(for show: Show) -> some View {
        let expected = libraryStore.shelf(for: show.id)
        let scopeID = libraryStore.activeScopeID
        return DiscoverQuickSaveButton(shelf: expected) { destination in
            guard libraryStore.activeScopeID == scopeID else { return }
            changeShelf(for: show, from: expected, to: destination)
        }
        .id(scopeID)
        .accessibilityIdentifier("search-bookmark-\(show.id)")
    }

    private func changeShelf(for show: Show, from expected: LibraryShelf?, to destination: LibraryShelf?) {
        let original = libraryStore.trackedShow(for: show.id)
        guard original?.shelf == expected, expected != destination else { return }

        if let destination {
            if original != nil {
                libraryStore.move(showID: show.id, to: destination)
            } else {
                libraryStore.upsert(show: show, shelf: destination)
            }
        } else {
            libraryStore.remove(showID: show.id)
        }

        let result = libraryStore.trackedShow(for: show.id)
        guard result?.shelf == destination else { return }
        pendingUndo = BookmarkChange(
            showID: show.id,
            name: original?.name ?? show.name,
            original: original,
            destination: destination,
            scopeID: libraryStore.activeScopeID,
            addedAt: result?.addedAt
        )
    }

    private func canUndo(_ change: BookmarkChange) -> Bool {
        guard libraryStore.activeScopeID == change.scopeID else { return false }
        let current = libraryStore.trackedShow(for: change.showID)
        return current?.shelf == change.destination && current?.addedAt == change.addedAt
    }

    private func undo(_ change: BookmarkChange) {
        pendingUndo = nil
        guard canUndo(change) else { return }

        if let original = change.original {
            if change.destination == nil {
                libraryStore.upsert(show: original.asSeedShow, shelf: original.shelf, addedAt: original.addedAt)
            } else {
                libraryStore.move(showID: original.id, to: original.shelf)
            }
        } else {
            libraryStore.remove(showID: change.showID)
        }
        // Still there if it couldn't be saved, to try again.
        if libraryStore.failedChange != nil { pendingUndo = change }
    }

    private func undoBanner(for change: BookmarkChange) -> some View {
        HStack(spacing: 12) {
            Group {
                if let destination = change.destination {
                    if change.original == nil {
                        Text("Saved \(change.name) to \(destination.title).")
                    } else {
                        Text("Moved \(change.name) to \(destination.title).")
                    }
                } else {
                    Text("Removed \(change.name) from Library.")
                }
            }
            .font(.subheadline)
            .frame(maxWidth: .infinity, alignment: .leading)

            Button("Undo") { undo(change) }
                .buttonStyle(.bordered)
                .frame(minHeight: 44)
                .accessibilityIdentifier("search-undo")

            Button {
                pendingUndo = nil
            } label: {
                Image(systemName: "xmark")
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Dismiss")
        }
        .padding(.leading, 16)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .background(.regularMaterial)
    }
}

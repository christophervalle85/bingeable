import SwiftUI

struct ShowDetailView: View {
    @EnvironmentObject private var appContainer: AppContainer
    @EnvironmentObject private var libraryStore: LibraryStore
    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var profileSettings: ProfileSettingsStore
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ScaledMetric(relativeTo: .largeTitle) private var titleSize = 48.0
    @StateObject private var viewModel: ShowDetailViewModel
    @State private var watchExpansionOverride: Bool?
    @State private var undo: ShelfChange?

    private var profileScope: ProfileScopeKey {
        ProfileScopeKey(identifier: sessionManager.profileScopeIdentifier)
    }

    private var selectedServices: Set<Int> {
        profileSettings.currentScope == profileScope ? profileSettings.currentSettings.subscribedProviderIDs : []
    }

    private var watchExpanded: Bool {
        watchExpansionOverride ?? (viewModel.watchAvailability?.providers.isEmpty == false)
    }

    init(seedShow: Show) {
        _viewModel = StateObject(wrappedValue: ShowDetailViewModel(seedShow: seedShow))
    }

    /// Loads with the app-wide Retry-After hold, shared with the Library's refreshes.
    private func load(force: Bool = false) async {
        viewModel.retryHold = appContainer.retryAfterHold
        await viewModel.load(using: appContainer.showRepository, force: force)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                hero
                VStack(alignment: .leading, spacing: 20) {
                    if let sampleDate = viewModel.show.sampleSnapshotDate {
                        Text("Sample catalog · \(sampleDate.formatted(date: .abbreviated, time: .omitted))")
                            .font(.footnote)
                            .foregroundStyle(WatchGuide.muted)
                    }
                    if !viewModel.commitmentSeasons.isEmpty {
                        commitment
                    }

                    if !viewModel.show.overview.isEmpty {
                        Text(viewModel.show.overview)
                            .font(.body)
                            .lineSpacing(4)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(alignment: .leading, spacing: 0) {
                        if !viewModel.releasedSeasons.isEmpty {
                            Divider()
                            seasonGuide
                        }
                        Divider()
                        whereToWatch
                    }

                    if viewModel.detailLookupFailed {
                        HStack {
                            Text("Show details couldn’t refresh.")
                                .foregroundStyle(WatchGuide.muted)
                            Spacer()
                            Button("Retry") {
                                Task { await load(force: true) }
                            }
                        }
                        .font(.footnote)
                    }
                }
                .frame(maxWidth: 640, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity)
            }
        }
        .background(WatchGuide.paper.ignoresSafeArea())
        .foregroundStyle(WatchGuide.ink)
        .toolbar(.visible, for: .navigationBar)
        .toolbarBackground(WatchGuide.paper, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle("Bingeable")
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let undo { undoBar(undo) }
        }
        .refreshReadiness(for: [viewModel.show]) {
            await load()
        }
        .task(id: sessionManager.profileScopeIdentifier) {
            _ = profileSettings.load(scope: profileScope)
            undo = nil
        }
        .task {
            await viewModel.loadWatchAvailability(using: appContainer.showRepository)
        }
        .refreshable {
            await load(force: true)
            await viewModel.loadWatchAvailability(using: appContainer.showRepository, force: true)
        }
    }

    private var hero: some View {
        VStack(alignment: .leading, spacing: 10) {
            Spacer(minLength: 135)
            Text(viewModel.show.name)
                .font(.system(size: titleSize, weight: .regular, design: .serif))
                .tracking(-1.5)
                .accessibilityAddTraits(.isHeader)

            if !viewModel.show.genres.isEmpty {
                Text(viewModel.show.genres.prefix(2).map(\.name).joined(separator: ", "))
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.86))
            }

            Text(releaseDescription)
                .font(.subheadline.weight(.semibold))
            shelfControl
                .padding(.top, 7)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: 640, minHeight: 400, alignment: .bottomLeading)
        .padding(.horizontal, 20)
        .padding(.bottom, 22)
        .frame(maxWidth: .infinity)
        .background {
            GeometryReader { proxy in
                WatchGuideArtwork(path: viewModel.firstEpisodeArtwork ?? viewModel.show.backdropPath ?? viewModel.show.posterPath, wide: true)
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .clipped()
                    .overlay {
                        LinearGradient(stops: [
                            .init(color: .black.opacity(0.13), location: 0),
                            .init(color: .black.opacity(0.38), location: 0.4),
                            .init(color: .black.opacity(0.94), location: 1)
                        ], startPoint: .top, endPoint: .bottom)
                    }
            }
            .accessibilityHidden(true)
        }
    }

    private var releaseDescription: String {
        let show = viewModel.show
        let seasons = Set(viewModel.verifiedSeasons.map(\.number))
        if viewModel.isFullSeries { return "The whole series is out." }
        let seasonFact = WatchGuideRelease.description(for: show, completedSeasons: seasons)
        let lifecycle: String?
        switch show.status {
        case .ended: lifecycle = "Ended"
        case .canceled: lifecycle = "Canceled"
        case .returningSeries, .inProduction: lifecycle = "Ongoing"
        case .planned, .pilot: lifecycle = "Upcoming"
        default: lifecycle = nil
        }
        if !seasons.isEmpty, let seasonFact {
            return [seasonFact, lifecycle].compactMap { $0 }.joined(separator: " · ")
        }
        if let next = show.nextEpisodeAirDate, next > .now {
            return "Next episode \(DateParsing.mediumDateFormatter.string(from: next))"
        }
        return [lifecycle, "Season readiness unconfirmed"].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder
    private var shelfControl: some View {
        if let shelf = libraryStore.shelf(for: viewModel.show.id) {
            Menu {
                ForEach(LibraryShelf.allCases.filter { $0 != shelf }) { destination in
                    Button("Move to \(destination.title)", systemImage: destination.systemImage) {
                        changeShelf(to: destination)
                    }
                }
                Button("Remove from Library", systemImage: "trash", role: .destructive) {
                    changeShelf(to: nil)
                }
            } label: {
                shelfLabel("Saved in \(shelf.title)", icon: "bookmark.fill")
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("detail-library-section")
        } else {
            Button {
                libraryStore.upsert(show: viewModel.show, shelf: .waiting)
                undo = nil
            } label: {
                shelfLabel("Save to Waiting", icon: "plus")
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("detail-library-section")
        }
    }

    private func shelfLabel(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.subheadline.weight(.bold))
            .foregroundStyle(WatchGuide.ink)
            .frame(maxWidth: .infinity, minHeight: 48)
            .padding(.horizontal, 10)
            .background(WatchGuide.paper, in: RoundedRectangle(cornerRadius: 12))
    }

    private struct ShelfChange {
        let original: TrackedShow
        let destination: LibraryShelf?
        let scope: String
    }

    private func changeShelf(to destination: LibraryShelf?) {
        guard let original = libraryStore.trackedShow(for: viewModel.show.id) else { return }
        undo = ShelfChange(original: original, destination: destination, scope: libraryStore.activeScopeID)
        if let destination {
            libraryStore.move(showID: original.id, to: destination)
        } else {
            libraryStore.remove(showID: original.id)
        }
    }

    private func undoBar(_ change: ShelfChange) -> some View {
        HStack(spacing: 12) {
            Text(change.destination.map { "Moved to \($0.title)." } ?? "Removed from Library.")
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Undo") {
                defer { undo = nil }
                guard change.scope == libraryStore.activeScopeID,
                      libraryStore.shelf(for: change.original.id) == change.destination else { return }
                if change.destination == nil {
                    libraryStore.upsert(show: change.original.asSeedShow, shelf: change.original.shelf, addedAt: change.original.addedAt)
                } else {
                    libraryStore.move(showID: change.original.id, to: change.original.shelf)
                }
            }
            .font(.subheadline.bold())
            .frame(minWidth: 44, minHeight: 44)
            Button {
                undo = nil
            } label: {
                Image(systemName: "xmark")
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Dismiss")
        }
        .padding(.leading, 16)
        .background(reduceTransparency ? AnyShapeStyle(WatchGuide.paper) : AnyShapeStyle(.regularMaterial))
    }

    private var commitment: some View {
        let seasons = viewModel.commitmentSeasons
        let runtimes = seasons.compactMap(\.runtimeMinutes)
        return VStack(alignment: .leading, spacing: 10) {
            Divider()
            if viewModel.show.status != .ended, let season = seasons.last {
                Text(seasons.count > 1 ? "Seasons 1–\(season.number)" : "Season \(season.number)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(WatchGuide.muted)
            }
            HStack(alignment: .top, spacing: 18) {
                metric(seasons.reduce(0) { $0 + $1.episodeCount }.formatted(), label: "Episodes")
                if runtimes.count == seasons.count {
                    let minutes = runtimes.reduce(0, +)
                    let duration = Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
                    metric(duration, label: "Listed runtime")
                }
            }
            Divider()
        }
    }

    private func metric(_ value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value).font(.system(.title2, design: .serif))
            Text(label).font(.caption).foregroundStyle(WatchGuide.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var seasonGuide: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(viewModel.verifiedSeasons) { season in
                    HStack(alignment: .firstTextBaseline) {
                        Text("Season \(season.number)")
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("\(season.episodeCount) episodes")
                            Text("Finale \(DateParsing.mediumDateFormatter.string(from: season.finale))")
                        }
                        .foregroundStyle(WatchGuide.muted)
                    }
                    .font(.footnote)
                }
                episodeExplorer
            }
            .padding(.bottom, 12)
        } label: {
            sectionTitle("Season guide")
        }
    }

    private var episodeExplorer: some View {
        VStack(alignment: .leading, spacing: 8) {
            Menu {
                ForEach(viewModel.releasedSeasons) { season in
                    Button("Season \(season.seasonNumber)") {
                        Task { await viewModel.selectSeason(season.seasonNumber, using: appContainer.showRepository) }
                    }
                }
            } label: {
                Label("Episodes by season", systemImage: "list.bullet")
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 44)
            }
            .accessibilityLabel("Season selector")

            if let selected = viewModel.selectedSeasonNumber {
                Text("Season \(selected)")
                    .font(.caption.weight(.semibold))
                if viewModel.failedSeasons.contains(selected) {
                    Button("Retry episodes") {
                        Task { await viewModel.selectSeason(selected, using: appContainer.showRepository) }
                    }
                } else if let episodes = viewModel.seasonEpisodesByNumber[selected] {
                    let aired = episodes.filter { $0.airDate.map { $0 <= .now } == true }
                    if aired.isEmpty {
                        Text("No aired episodes are listed.").font(.footnote)
                    }
                    ForEach(aired) { episode in
                        if episode.overview.isEmpty {
                            episodeLabel(episode)
                        } else {
                            DisclosureGroup {
                                Text(episode.overview).font(.footnote).padding(.vertical, 6)
                            } label: {
                                episodeLabel(episode)
                            }
                        }
                    }
                } else {
                    ProgressView().accessibilityLabel("Loading episodes")
                }
            }
        }
    }

    private func episodeLabel(_ episode: ShowEpisode) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("E\(episode.episodeNumber)").foregroundStyle(WatchGuide.muted)
            Text(episode.name)
        }
        .font(.subheadline)
        .frame(minHeight: 44, alignment: .leading)
    }

    private var whereToWatch: some View {
        DisclosureGroup(isExpanded: Binding(get: { watchExpanded }, set: { watchExpansionOverride = $0 })) {
            VStack(alignment: .leading, spacing: 12) {
                if viewModel.isLoadingProviders {
                    ProgressView().accessibilityLabel("Checking streaming availability")
                } else if viewModel.providerLookupFailed {
                    Text("Availability couldn’t be checked.")
                    Button("Retry") {
                        Task { await viewModel.loadWatchAvailability(using: appContainer.showRepository, force: true) }
                    }
                } else if case let .regional(country, providers, link)? = viewModel.watchAvailability?.prioritizing(selectedServices) {
                    regionalProviders(country: country, providers: providers, link: link)
                } else if viewModel.watchAvailability == .unconfirmed {
                    Text("Streaming availability is unconfirmed for your region.")
                } else {
                    ProgressView().accessibilityLabel("Checking streaming availability")
                }
            }
            .font(.footnote)
            .foregroundStyle(WatchGuide.muted)
            .padding(.bottom, 12)
        } label: {
            sectionTitle("Where to watch")
                .accessibilityIdentifier("detail-providers-section")
        }
    }

    private func regionalProviders(country: String, providers: [WatchProvider], link: URL?) -> some View {
        let name = Locale.current.localizedString(forRegionCode: country) ?? country
        return VStack(alignment: .leading, spacing: 10) {
            if providers.isEmpty {
                Text("No subscription options listed for \(name).")
            } else {
                Text(name).fontWeight(.semibold)
                if !selectedServices.isEmpty, !providers.contains(where: { selectedServices.contains($0.id) }) {
                    Text("None of your services are listed.")
                }
                ForEach(providers) { provider in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(provider.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(WatchGuide.ink)
                        if selectedServices.contains(provider.id) {
                            Text("One of your services").foregroundStyle(WatchGuide.green)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("detail-provider-\(provider.id)")
                }
            }
            if let link {
                Link("View streaming options", destination: link).frame(minHeight: 44)
            }
            Text("Streaming data by JustWatch").font(.caption)
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(WatchGuide.ink)
            .frame(minHeight: 44, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

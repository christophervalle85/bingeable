import Network
import SwiftUI

struct DiscoverView: View {
    let visit: DiscoverVisit
    /// The page the card at the top opens. Nothing else takes the screen while it is open.
    @Binding var emailPage: EmailConfirmationModel?

    @EnvironmentObject private var appContainer: AppContainer
    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var libraryStore: LibraryStore
    @Environment(AppNotices.self) private var notices: AppNotices?
    @Environment(\.libraryRefreshCoordinator) private var libraryRefreshCoordinator
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var viewModel = DiscoverViewModel()
    @StateObject private var browseModel = DiscoverBrowseViewModel()
    @State private var position = ScrollPosition()
    @State private var rowOrder = DiscoverRowOrder()
    @State private var emailCard = ConfirmEmailCardModel()

    private let edge: CGFloat = 16

    var body: some View {
        let catalog = viewModel.guideCatalog
        let usesSharedCatalog = appContainer.discoverCatalogRepository != nil
        let observesCatalogNetwork = usesSharedCatalog && scenePhase == .active
        let usesBrowse = appContainer.discoverBrowseRepository != nil && !browseModel.fallsBackToLegacy
        let hasCachedCatalog = usesBrowse ? browseModel.entry != nil : usesSharedCatalog && viewModel.cachedDiscoverPage != nil
        let errorMessage = usesBrowse ? browseModel.errorMessage : viewModel.errorMessage
        let offlineCatalog = usesBrowse ? hasCachedCatalog && viewModel.catalogIsOffline : viewModel.showsOfflineCatalogStatus
        let deadlines = usesSharedCatalog
            ? browseModel.deadlines.union(usesBrowse ? [] : viewModel.catalogDeadlines)
            : Set(catalog.shows.compactMap { WatchGuideRelease.evidenceExpiry($0) })
        let suggestions = usesBrowse ? visit.suggestions(for: libraryStore.activeScopeID) : nil
        let suggestionDeadlines = suggestions?.cards.compactMap { latestCard($0, in: suggestions).expiresAt } ?? []
        let shelves = Dictionary(libraryStore.items.map { ($0.showID, $0.shelf) }, uniquingKeysWith: { first, _ in first })
        let emailAccount = emailCard.account(in: sessionManager, record: appContainer.confirmEmailCardRecord)

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 26) {
                if let emailAccount {
                    ConfirmEmailCard(
                        address: emailAccount.address, isSending: emailCard.isSending, message: emailCard.message,
                        sendCode: { sendEmailCode(to: emailAccount) },
                        putAway: {
                            emailCard.putAway(emailAccount, in: appContainer.confirmEmailCardRecord)
                            notices?.show(ConfirmEmailCard.laterMessage)
                        },
                        fixEmail: { openEmailPage(.newEmail) }
                    )
                    .padding(.horizontal, edge)
                    .transition(.opacity)
                }
                Text("The watch guide")
                    .font(.system(.largeTitle, design: .serif))
                    .fontWeight(.medium)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, edge)

#if DEBUG
                if !usesSharedCatalog, !appContainer.hasTMDBAPIKey, !catalog.shows.isEmpty {
                    Text(sampleCatalogLabel)
                        .font(.subheadline)
                        .foregroundStyle(WatchGuide.muted)
                        .padding(.horizontal, edge)
                }
#endif

                if let message = errorMessage {
                    errorBanner(message: message, showingSavedCatalog: hasCachedCatalog)
                } else if usesSharedCatalog, offlineCatalog {
                    Label("Offline. Showing the saved Discover catalog.", systemImage: "wifi.slash")
                        .font(.subheadline)
                        .foregroundStyle(WatchGuide.muted)
                        .padding(.horizontal, edge)
                        .accessibilityIdentifier("discover-catalog-offline")
                }

                if usesBrowse {
                    browseContent(suggestions: suggestions, shelves: shelves)
                } else if catalog.shows.isEmpty {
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
            .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: emailAccount)
        }
        .background(WatchGuide.paper.ignoresSafeArea())
        .foregroundStyle(WatchGuide.ink)
        .scrollIndicators(.hidden)
        .scrollPosition($position)
        .onChange(of: visit) { previous, visit in
            let rows = browseModel.entry?.manifest.rows ?? []
            let shown = rowOrder.ordering(rows, for: previous, scopeID: previous.scopeID ?? "")
            rowOrder.keep(for: visit, rows: rows)
            if usesBrowse && visit.suggestions != previous.suggestions
                || rowOrder.ordering(rows, for: visit, scopeID: visit.scopeID ?? "") != shown {
                position.scrollTo(edge: .top)
            }
        }
        .onChange(of: browseModel.entry?.manifest.rows, initial: true) { _, rows in
            rowOrder.keep(for: visit, rows: rows ?? [])
        }
        .navigationTitle("Discover")
        .onDisappear { browseModel.suspend() }
        .onChange(of: scenePhase) {
            if scenePhase != .active { browseModel.suspend() }
        }
        .task(id: observesCatalogNetwork) {
            guard observesCatalogNetwork else { return }
            await observeCatalogNetwork()
        }
        .refreshReadiness(at: deadlines.union(suggestionDeadlines), onActivation: {
            guard !Task.isCancelled else { return }
            if let repository = appContainer.discoverBrowseRepository {
                await browseModel.setActive(true, using: repository)
                guard !Task.isCancelled else { return }
            }
            await loadDiscover()
        }, onDeadline: checkCatalogDeadline)
        .refreshable { await loadDiscover(force: true) }
        .navigationDestination(for: Show.self) { show in
            ShowDetailView(seedShow: show)
                .toolbar(.visible, for: .navigationBar)
        }
        .emailConfirmationPage($emailPage) { notices?.show($0.message) }
        .onChange(of: emailAccount) { _, account in emailCard.accountDidChange(to: account) }
        // Again whenever Discover is back on screen.
        .task(id: emailCard.challenge) { await openCodePage() }
        .onChange(of: emailCard.wasConfirmed) { _, wasConfirmed in
            if wasConfirmed { notices?.show(EmailConfirmationModel.Outcome.confirmed.message) }
        }
        // It may have been confirmed on another device meanwhile.
        .task(id: emailAccount != nil && scenePhase == .active) {
            if emailAccount != nil, scenePhase == .active { await sessionManager.refreshAccountEmail() }
        }
    }

    private func sendEmailCode(to account: ConfirmEmailCardModel.Account) {
        let isSending = emailCard.sendCode(
            to: account, session: sessionManager, using: appContainer.emailConfirmationClient
        )
        // It opens at the password then.
        if !isSending { openEmailPage(.newEmail) }
    }

    /// Someone who went on to another page or tab meanwhile finds the page here when they come back.
    /// It doesn't open under a question, and what was just closed may still lead away from here.
    private func openCodePage() async {
        var wasCovered = false
        while !Task.isCancelled, emailCard.challenge != nil, emailPage == nil {
            let isCovered = PresentedScreens.count > 0
            if !isCovered, !wasCovered {
                let account = emailCard.account(in: sessionManager, record: appContainer.confirmEmailCardRecord)
                // Nothing opens for a code that is over. The card is still there for another.
                if let challenge = emailCard.takeChallenge(for: account) { openEmailPage(.code(challenge)) }
                return
            }
            wasCovered = isCovered
            guard (try? await Task.sleep(for: .milliseconds(300))) != nil else { return }
        }
    }

    private func openEmailPage(_ entry: EmailConfirmationModel.Entry) {
        emailPage = EmailConfirmationModel(
            entry: entry, client: appContainer.emailConfirmationClient, domains: appContainer.emailDomainChecker,
            session: sessionManager
        )
    }

    private func observeCatalogNetwork() async {
        viewModel.updateCatalogNetworkPath(isOffline: nil)
        let monitor = NWPathMonitor()
        defer { monitor.cancel() }

        for await path in monitor {
            guard !Task.isCancelled else { return }
            let wasOffline = viewModel.catalogIsOffline
            let offline: Bool?
            switch path.status {
            case .satisfied:
                offline = false
            case .unsatisfied:
                offline = true
            default:
                offline = nil
            }
            viewModel.updateCatalogNetworkPath(isOffline: offline)
            if let repository = appContainer.discoverBrowseRepository {
                DiscoverBrowseOperation.network(isOffline: offline)
                if wasOffline, offline == false {
                    await browseModel.reconnected(using: repository)
                    if browseModel.fallsBackToLegacy { await loadDiscover() }
                }
            }
        }
    }

    private func loadDiscover(force: Bool = false) async {
        guard !AppConfiguration.isRunningInPreviewHost || AppConfiguration.discoverPreviewDataLoadingEnabled else { return }
        if let browse = appContainer.discoverBrowseRepository {
            await browseModel.loadManifest(using: browse, force: force, trigger: force ? "manual" : "activation")
            guard browseModel.fallsBackToLegacy else { return }
        }
        if let repository = appContainer.discoverCatalogRepository {
            await viewModel.loadCatalog(using: repository, force: force)
        } else if force {
            await viewModel.refresh(using: appContainer.showRepository)
        } else {
            await viewModel.load(using: appContainer.showRepository)
        }
    }

    private func checkCatalogDeadline() async {
        if let browse = appContainer.discoverBrowseRepository {
            await browseModel.visibleDeadlineReached(using: browse)
            guard !Task.isCancelled, browseModel.fallsBackToLegacy else { return }
            if let repository = appContainer.discoverCatalogRepository {
                await viewModel.loadCatalog(using: repository)
            }
        } else if let repository = appContainer.discoverCatalogRepository {
            await viewModel.catalogDeadlineReached(using: repository)
        } else {
            await loadDiscover()
        }
    }

    @ViewBuilder
    private func browseContent(suggestions: DiscoverSuggestions?, shelves: [Int: LibraryShelf]) -> some View {
        if let manifest = browseModel.entry?.manifest, let repository = appContainer.discoverBrowseRepository {
            if !manifest.featured.isEmpty {
                browseFeatured(manifest.featured, shelves: shelves)
            }
            let rows = rowOrder.ordering(manifest.rows, for: visit, scopeID: libraryStore.activeScopeID)
                .filter(browseModel.shouldShow)
            let readyEnd = rows.firstIndex(where: \.isReady).map { $0 + 1 } ?? 0
            browseRails(rows[..<readyEnd], using: repository, shelves: shelves)
            if let suggestions {
                suggestionsRail(suggestions, shelves: shelves)
            }
            browseRails(rows[readyEnd...], using: repository, shelves: shelves)
            if manifest.featured.isEmpty, rows.isEmpty {
                Text("No shows are available.")
                    .foregroundStyle(WatchGuide.muted)
                    .padding(.horizontal, edge)
                    .accessibilityIdentifier("discover-catalog-empty")
            }
        } else if browseModel.errorMessage == nil {
            ProgressView("Loading Discover")
                .padding(.horizontal, edge)
        }
    }

    private var railWidth: CGFloat { typeSize.isAccessibilitySize ? 188 : 136 }

    private func browseRails(
        _ rows: ArraySlice<DiscoverBrowseManifest.Row>, using repository: any DiscoverBrowseServing, shelves: [Int: LibraryShelf]
    ) -> some View {
        ForEach(rows) { row in
            DiscoverBrowseRail(row: row, generation: browseModel.generation, progress: browseModel.rowProgress(row.id),
                               cards: browseModel.cards(in: row), width: railWidth, edge: edge,
                               indexFailed: browseModel.errorMessage != nil,
                               visibilityChanged: { browseModel.setVisible($0, in: row.id) },
                               load: { retry in
                                   await browseModel.loadNextPage(in: row.id, using: repository, retry: retry)
                                   if browseModel.fallsBackToLegacy { await loadDiscover() }
                               }) { card in
                posterCard(card.show, fact: browseModel.fact(for: card), shelf: shelves[card.show.id],
                           posterWidth: railWidth, uniformRailCaption: true, idPrefix: "discover-\(row.id)")
            }
        }
    }

    private func suggestionsRail(_ suggestions: DiscoverSuggestions, shelves: [Int: LibraryShelf]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Because you saved \(suggestions.showName)")
                // At the largest sizes two lines wouldn't have room for the show's name.
                .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(suggestions.cards, id: \.show.id) { card in
                        posterCard(card.show, fact: latestCard(card, in: suggestions).readinessFact(asOf: .now),
                                   shelf: shelves[card.show.id], posterWidth: railWidth, uniformRailCaption: true,
                                   idPrefix: "discover-suggestions")
                            .frame(width: railWidth, alignment: .topLeading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .contentMargins(.horizontal, edge, for: .scrollContent)
            .scrollIndicators(.hidden)
            // Another show's suggestions start at the first one.
            .id(suggestions.showID)
            .accessibilityIdentifier("discover-rail-suggestions")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("discover-section-suggestions")
    }

    /// The row stays the same for a visit, but its captions can fill in when a newer answer comes.
    private func latestCard(_ card: DiscoverCatalogCard, in suggestions: DiscoverSuggestions?) -> DiscoverCatalogCard {
        suggestions.flatMap { libraryRefreshCoordinator?.suggestions.card(card.show.id, inRowAbout: $0.showID) } ?? card
    }

    private func browseFeatured(_ cards: [DiscoverCatalogCard], shelves: [Int: LibraryShelf]) -> some View {
        let columns = Array(repeating: GridItem(.flexible(maximum: 320), spacing: 12, alignment: .top),
                            count: typeSize.isAccessibilitySize ? 1 : cards.count)
        return VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Featured")
            LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                ForEach(cards, id: \.show.id) { card in
                    posterCard(card.show, fact: browseModel.fact(for: card), shelf: shelves[card.show.id],
                               compactFeature: true)
                }
            }
            .padding(.horizontal, edge)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("discover-featured")
    }

#if DEBUG
    private var sampleCatalogLabel: String {
        guard let capture = PilotCatalog.capturedAt else { return "Sample catalog" }
        return "Sample catalog · \(capture.formatted(date: .abbreviated, time: .omitted))"
    }
#endif

    private func featuredShows(_ catalog: DiscoverGuideCatalog, shelves: [Int: LibraryShelf]) -> some View {
        let singleFeature = catalog.features.count == 1
        let columns = Array(repeating: GridItem(.flexible(), spacing: 14, alignment: .top), count: singleFeature || typeSize.isAccessibilitySize ? 1 : 2)
        return LazyVGrid(columns: columns, alignment: .leading, spacing: 18) {
            ForEach(catalog.features) { show in
                posterCard(show, fact: catalog.readinessFact(for: show, featured: true), shelf: shelves[show.id],
                           feature: true, wide: singleFeature)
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
                        fact: catalog.readinessFact(for: show, fromStart: true),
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
                    fact: catalog.readinessFact(for: show, fromStart: true),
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
                        fact: catalog.readinessFact(for: show, verifying: viewModel.isLoading || viewModel.isHydratingDetails),
                        shelf: shelves[show.id],
                        posterWidth: width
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
        fact: DiscoverCatalogCard.ReadinessFact?,
        shelf: LibraryShelf?,
        feature: Bool = false,
        wide: Bool = false,
        compactFeature: Bool = false,
        posterWidth: CGFloat? = nil,
        uniformRailCaption: Bool = false,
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
                                if compactFeature, let backdrop = show.backdropPath {
                                    WatchGuideArtwork(path: backdrop, wide: true)
                                        .frame(width: bounds.size.width, height: bounds.size.height)
                                        .clipShape(.rect(cornerRadius: 6))
                                        .accessibilityHidden(true)
                                } else {
                                    PosterImageView(posterPath: show.posterPath, width: bounds.size.width, height: bounds.size.height)
                                }
                            }
                            .aspectRatio(compactFeature ? 4.0 / 3 : feature ? 4.0 / 5 : 2.0 / 3, contentMode: .fit)
                        }

                        posterCaption(show.name, fact: fact,
                                      titleFont: .system(feature ? .title3 : .body, design: .serif).weight(.medium),
                                      compactFeature: compactFeature, uniformRailCaption: uniformRailCaption)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens show details")
            .accessibilityIdentifier("\(idPrefix)-card-\(show.id)")

            BookmarkButton(name: show.name, isSaved: shelf != nil) {
                libraryStore.toggleSaved(show, telling: notices)
            }
            .padding(6)
            .accessibilityIdentifier("\(idPrefix)-save-\(show.id)")
        }
    }

    private func posterCaption(
        _ title: String, fact: DiscoverCatalogCard.ReadinessFact?, titleFont: Font,
        compactFeature: Bool, uniformRailCaption: Bool
    ) -> some View {
        let railLines = typeSize.isAccessibilitySize ? 3 : 2
        let titleLines = uniformRailCaption ? railLines : (compactFeature && !typeSize.isAccessibilitySize ? 2 : nil)
        let factFont = Font.footnote.weight(.semibold)
        let statusFont = Font.footnote

        return ZStack(alignment: .topLeading) {
            if uniformRailCaption {
                // A LazyHStack can size its height from the first card. Measure a common caption
                // separately so each visible fact can still sit immediately after its own title.
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "M")
                        .font(titleFont)
                        .lineLimit(railLines, reservesSpace: true)
                    VStack(alignment: .leading, spacing: 1) {
                        ZStack(alignment: .topLeading) {
                            Text(verbatim: "No full seasons yet")
                            Text(verbatim: "888888 full seasons")
                        }
                        .font(factFont)
                        // Every card reserves the status line so posters stay level when only some have one.
                        ZStack(alignment: .topLeading) {
                            Text(verbatim: "Ongoing")
                            Text(verbatim: "Canceled")
                        }
                        .font(statusFont)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                .hidden()
                .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(titleFont)
                    .foregroundStyle(WatchGuide.ink)
                    .lineLimit(titleLines)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(title)

                if let fact {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(fact.label)
                            .font(factFont)
                            .foregroundStyle(fact.isVerified ? WatchGuide.green : WatchGuide.muted)
                        if let status = fact.status {
                            Text(status)
                                .font(statusFont)
                                .foregroundStyle(WatchGuide.muted)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func wideFeature(_ show: Show, fact: DiscoverCatalogCard.ReadinessFact?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(show.name)
                .font(.system(.largeTitle, design: .serif).weight(.medium))
            if let fact {
                VStack(alignment: .leading, spacing: 1) {
                    Text(fact.label)
                        .font(.subheadline.weight(.semibold))
                    if let status = fact.status {
                        Text(status)
                            .font(.subheadline)
                    }
                }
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

import SwiftUI

enum WatchGuide {
    static let paper = Color(red: 0.95, green: 0.934, blue: 0.887)
    static let ink = Color(red: 0.145, green: 0.16, blue: 0.13)
    static let muted = Color(red: 0.32, green: 0.35, blue: 0.30)
    static let green = Color(red: 0.18, green: 0.32, blue: 0.26)
}

struct MainTabView: View {
    private enum Tab { case discover, search, library, you }

    /// How often a guest's shows were added to the account. Each time, the Library shows them.
    let guestShowsAdded: Int
    /// Whether `emailPage` is open, for what comes up over the tabs.
    @Binding var isEmailPageOpen: Bool

    @EnvironmentObject private var appContainer: AppContainer
    @EnvironmentObject private var libraryStore: LibraryStore
    @EnvironmentObject private var profileSettingsStore: ProfileSettingsStore
    @EnvironmentObject private var seasonAlerts: SeasonAlerts
    @Environment(\.libraryRefreshCoordinator) private var libraryRefreshCoordinator
    @Environment(\.scenePhase) private var scenePhase
    @State private var selection = Tab.discover
    @State private var discoverVisits = DiscoverVisits()
    /// Confirming or changing the account's email, opened from Discover.
    @State private var emailPage: EmailConfirmationModel?
    @State private var libraryPath: [Show] = []
    /// How often the Library was opened to show its first shows. Each time, it goes to its top.
    @State private var libraryTopVisits = 0
    /// For the page of the show in `libraryPath`, while it stays open.
    @State private var alertSeason: AlertSeason?
    /// While the details of a tapped show that isn't saved are on their way.
    @State private var opening: Task<Void, Never>?

    var body: some View {
        TabView(selection: $selection) {
            root { DiscoverView(visit: discoverVisits.current, emailPage: $emailPage) }
                .tabItem { Label("Discover", systemImage: "sparkles.tv") }
                .tag(Tab.discover)
            root { SearchView() }
                .tabItem { Label("Search", systemImage: "magnifyingglass") }
                .tag(Tab.search)
            root(path: $libraryPath) {
                LibraryView(topVisits: libraryTopVisits, isOpen: selection == .library)
                    // By show, or the page of one alert would stay when the next is tapped.
                    .navigationDestination(for: Show.self) { show in
                        ShowDetailView(seedShow: show, alertSeason: alertSeason?.showID == show.id ? alertSeason : nil)
                            .id(show.id)
                    }
            }
                .tabItem { Label("Library", systemImage: "bookmark") }
                .tag(Tab.library)
            root { YouView() } trailing: {
                HStack(spacing: 4) {
                    YouSettingsButton()
                    YouSignOutButton()
                }
                // Lines the last glyph up with the content's 20 pt edge rather than the bar's 16.
                .padding(.trailing, -8)
            }
                .tabItem { Label("You", systemImage: "person.crop.circle") }
                .tag(Tab.you)
        }
        .tint(WatchGuide.green)
        .preferredColorScheme(.light)
        // At launch and when the account changes.
        .onChange(of: libraryStore.activeScopeID, initial: true) { startDiscoverVisit() }
        .onChange(of: selection) {
            // The page can't stay open where nobody sees it.
            if selection == .discover { startDiscoverVisit() } else { emailPage = nil }
        }
        .onChange(of: scenePhase, initial: true) {
            let isBack = discoverVisits.isBackAfterLongBreak(scenePhase)
            if isBack, selection == .discover { startDiscoverVisit() }
        }
        .onChange(of: emailPage != nil, initial: true) { isEmailPageOpen = emailPage != nil }
        .onChange(of: libraryPath) { if libraryPath.isEmpty { alertSeason = nil } }
        .onChange(of: guestShowsAdded) { openLibraryAtTop() }
        // Also an alert tapped before the person got here.
        .task(id: seasonAlerts.tap) {
            // Not under a sheet or a cover, where nobody would see it, and not in its place either:
            // something may have been typed there. Settings closes by itself. The email page counts too.
            var wasCovered = false
            while seasonAlerts.tap != nil {
                let isCovered = PresentedScreens.count > 0 || emailPage != nil
                // What was just closed may still have something to do, such as going to the Library.
                if !isCovered, !wasCovered { return followTappedAlert() }
                wasCovered = isCovered
                guard (try? await Task.sleep(for: .milliseconds(300))) != nil else { return }
            }
        }
    }

    private func startDiscoverVisit() {
        discoverVisits.start(for: libraryStore.activeScopeID, genres: PersonalGenres(
            picked: profileSettingsStore.currentSettings.favoriteGenreIDs,
            saved: libraryRefreshCoordinator?.savedShowGenres() ?? []
        ), suggestions: libraryRefreshCoordinator?.suggestions.startVisit())
    }

    private func openLibraryAtTop() {
        selection = .library
        libraryPath = []
        libraryTopVisits += 1
    }

    private func followTappedAlert() {
        opening?.cancel()
        guard let destination = seasonAlerts.followTap() else { return }
        guard case let .show(id, season) = destination else { return openLibraryAtTop() }
        selection = .library
        let alertSeason = season.map { AlertSeason(showID: id, number: $0) }
        guard libraryPath.map(\.id) != [id] else {
            self.alertSeason = alertSeason
            return
        }
        if let saved = libraryStore.trackedShow(for: id) {
            libraryPath = [saved.asSeedShow]
            self.alertSeason = alertSeason
            return
        }
        // No longer in the library, so its name isn't known here.
        libraryPath = []
        opening = Task {
            guard let show = try? await appContainer.showRepository.showDetail(showID: id),
                  !Task.isCancelled, libraryPath.isEmpty else { return }
            libraryPath = [show]
            self.alertSeason = alertSeason
        }
    }

    private func root<Content: View>(
        path: Binding<[Show]>? = nil, @ViewBuilder content: () -> Content
    ) -> some View {
        root(path: path, content: content) { EmptyView() }
    }

    /// A tab's stack under the wordmark bar; `trailing` sits at the bar's right end.
    private func root<Content: View, Trailing: View>(
        path: Binding<[Show]>? = nil,
        @ViewBuilder content: () -> Content,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        stack(path: path) {
            // Above the content, not over it as a safe area inset: there, accessibility lookups at the
            // header find whatever has scrolled behind it.
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        StampMark()
                            .frame(width: 34, height: 34)
                            .accessibilityHidden(true)
                        Text("Bingeable").font(.title2.bold()).tracking(-1)
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityIdentifier("app-wordmark")
                        Spacer()
                        trailing()
                    }
                    .frame(minHeight: 44)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 3)
                    Divider()
                }
                .foregroundStyle(WatchGuide.ink)
                .background(WatchGuide.paper)
                content()
            }
            .toolbar(.hidden, for: .navigationBar)
        }
    }

    /// Only the Library's stack is also opened from outside it. The others keep their own path.
    @ViewBuilder
    private func stack<Content: View>(path: Binding<[Show]>?, @ViewBuilder root: () -> Content) -> some View {
        if let path {
            NavigationStack(path: path, root: root)
        } else {
            NavigationStack(root: root)
        }
    }
}

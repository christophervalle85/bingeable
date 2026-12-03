import SwiftUI

enum WatchGuide {
    static let paper = Color(red: 0.95, green: 0.934, blue: 0.887)
    static let ink = Color(red: 0.145, green: 0.16, blue: 0.13)
    static let muted = Color(red: 0.32, green: 0.35, blue: 0.30)
    static let green = Color(red: 0.18, green: 0.32, blue: 0.26)
}

struct MainTabView: View {
    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var libraryStore: LibraryStore

    var body: some View {
        TabView {
            root { DiscoverView() }
                .tabItem { Label("Discover", systemImage: "sparkles.tv") }
            root { SearchView() }
                .tabItem { Label("Search", systemImage: "magnifyingglass") }
            root { LibraryView() }
                .tabItem { Label("Library", systemImage: "bookmark") }
        }
        .tint(WatchGuide.green)
        .preferredColorScheme(.light)
        .onAppear { libraryStore.setActiveScope(sessionManager.libraryScopeIdentifier) }
        .onChange(of: sessionManager.authState) { _, _ in
            libraryStore.setActiveScope(sessionManager.libraryScopeIdentifier)
        }
    }

    private func root<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        NavigationStack {
            content()
                .safeAreaInset(edge: .top, spacing: 0) {
                    VStack(spacing: 0) {
                        HStack(spacing: 8) {
                            Image(systemName: "sparkle")
                                .foregroundStyle(.brown)
                                .padding(5)
                                .overlay { RoundedRectangle(cornerRadius: 5).stroke(.brown) }
                                .rotationEffect(.degrees(-7))
                                .accessibilityHidden(true)
                            Text("Bingeable").font(.title2.bold()).tracking(-1)
                            Spacer()
                            NavigationLink {
                                SettingsView()
                                    .toolbar(.visible, for: .navigationBar)
                            } label: {
                                Image(systemName: "gearshape")
                                    .frame(width: 44, height: 44)
                            }
                            .accessibilityLabel("Settings")
                            .accessibilityIdentifier("app-settings")
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 3)
                        Divider()
                    }
                    .foregroundStyle(WatchGuide.ink)
                    .background(WatchGuide.paper)
                }
                .toolbar(.hidden, for: .navigationBar)
        }
    }
}

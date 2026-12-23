import SwiftUI

enum WatchGuide {
    static let paper = Color(red: 0.95, green: 0.934, blue: 0.887)
    static let ink = Color(red: 0.145, green: 0.16, blue: 0.13)
    static let muted = Color(red: 0.32, green: 0.35, blue: 0.30)
    static let green = Color(red: 0.18, green: 0.32, blue: 0.26)
}

struct MainTabView: View {
    var body: some View {
        TabView {
            root { DiscoverView() }
                .tabItem { Label("Discover", systemImage: "sparkles.tv") }
            root { SearchView() }
                .tabItem { Label("Search", systemImage: "magnifyingglass") }
            root { LibraryView() }
                .tabItem { Label("Library", systemImage: "bookmark") }
            root { YouView() } trailing: {
                HStack(spacing: 4) {
                    YouSettingsButton()
                    YouSignOutButton()
                }
                // Lines the last glyph up with the content's 20 pt edge rather than the bar's 16.
                .padding(.trailing, -8)
            }
                .tabItem { Label("You", systemImage: "person.crop.circle") }
        }
        .tint(WatchGuide.green)
        .preferredColorScheme(.light)
    }

    private func root<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        root(content: content) { EmptyView() }
    }

    /// A tab's stack under the wordmark bar; `trailing` sits at the bar's right end.
    private func root<Content: View, Trailing: View>(
        @ViewBuilder content: () -> Content,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        NavigationStack {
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
}

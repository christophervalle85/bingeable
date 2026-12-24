import SwiftUI
import SwiftData
import Combine

struct ContentView: View {
    var body: some View {
        LibraryStorageGate()
    }
}

#Preview {
    ContentPreviewRoot()
}

@MainActor
private final class PreviewDependencies: ObservableObject {
    let appContainer: AppContainer
    let libraryStorage: LibraryStorage
    let libraryStore: LibraryStore
    let recentSearchStore: RecentSearchStore
    let profileSettingsStore: ProfileSettingsStore
    let regionSettings = RegionSettings(defaults: UserDefaults(suiteName: "preview.region") ?? .standard)
    let libraryViewModel = LibraryViewModel()
    let seasonAlerts: SeasonAlerts

    init() {
        self.appContainer = AppContainer()

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let modelContainer = try! ModelContainer(
            for: TrackedShowEntity.self,
            RecentSearchEntity.self,
            configurations: config
        )
        self.libraryStorage = LibraryStorage(open: modelContainer)
        self.libraryStore = LibraryStore(context: modelContainer.mainContext)
        self.recentSearchStore = RecentSearchStore(context: modelContainer.mainContext)
        self.profileSettingsStore = ProfileSettingsStore()
        self.seasonAlerts = appContainer.makeSeasonAlerts(libraryStore: libraryStore, isLibraryOpen: { true })
    }
}

private struct ContentPreviewRoot: View {
    @StateObject private var deps = PreviewDependencies()

    var body: some View {
        ContentView()
            .environmentObject(deps.appContainer)
            .environmentObject(deps.appContainer.sessionManager)
            .environmentObject(deps.appContainer.usernameGate)
            .environmentObject(deps.libraryStorage)
            .environmentObject(deps.libraryStore)
            .environmentObject(deps.recentSearchStore)
            .environmentObject(deps.profileSettingsStore)
            .environmentObject(deps.regionSettings)
            .environmentObject(deps.libraryViewModel)
            .environmentObject(deps.seasonAlerts)
    }
}

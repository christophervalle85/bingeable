import Combine
import SwiftData
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

#if canImport(UIKit)
final class FirebaseAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        FirebaseBootstrap.configureIfAvailable()
        return true
    }

    /// Firebase would otherwise take this over from the app. Without the push capability,
    /// registering fails and alerts just wait: nothing needs to handle that.
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        SeasonAlertsSystem.current?.didRegister(deviceToken: deviceToken)
    }
}
#endif

@main
struct bingeableApp: App {
#if canImport(UIKit)
    @UIApplicationDelegateAdaptor(FirebaseAppDelegate.self) private var firebaseAppDelegate
#endif
    @StateObject private var appContainer: AppContainer
    @StateObject private var libraryStorage: LibraryStorage
    @StateObject private var libraryStore: LibraryStore
    @StateObject private var recentSearchStore: RecentSearchStore
    @StateObject private var profileSettingsStore: ProfileSettingsStore
    @StateObject private var regionSettings: RegionSettings
    @StateObject private var libraryViewModel: LibraryViewModel
    @StateObject private var seasonAlerts: SeasonAlerts
    @Environment(\.scenePhase) private var scenePhase

    private let libraryScopeSubscription: AnyCancellable
    private let libraryRefreshCoordinator: LibraryRefreshCoordinator
    /// Held for the app's lifetime; the subscription below feeds it every auth state.
    private let profileSyncController: ProfileSyncController
    private let profileScopeSubscription: AnyCancellable
    private let sessionRestoredSubscription: AnyCancellable
    private let sessionCheckScheduler: SessionCheckScheduler
    private let resetLinkFollowUp: ResetLinkFollowUp
    private let accountDeletionSubscriptions: [AnyCancellable]
    private let storageSubscriptions: [AnyCancellable]
    private let arrivedAlertsSubscription: AnyCancellable

    init() {
        FirebaseBootstrap.configureIfAvailable()
        ArtworkPipeline.install()

#if DEBUG
        let storage = LibraryStorageUITestScript.current?.makeStorage() ?? LibraryStorage()
#else
        let storage = LibraryStorage()
#endif
        self.init(libraryStorage: storage, appContainer: AppContainer())
    }

    /// Everything launch connects. Tests pass storage and services of their own.
    init(
        libraryStorage: LibraryStorage,
        appContainer: AppContainer,
        profileSettingsStore injectedSettingsStore: ProfileSettingsStore? = nil,
        defaults: UserDefaults = .standard
    ) {
        libraryStorage.isSignedIn = { [weak session = appContainer.sessionManager] in
            if case .signedIn = session?.authState { true } else { false }
        }
        libraryStorage.start()

        let libraryStore = LibraryStore(
            context: libraryStorage.container?.mainContext, readsAccountFirst: libraryStorage.place != .library,
            writer: libraryStorage.writer
        )
        let recentSearchStore = RecentSearchStore(
            context: libraryStorage.container?.mainContext, writer: libraryStorage.writer
        )
        libraryStorage.didOpen = { [weak libraryStorage] container in
            libraryStore.use(container.mainContext, readsAccountFirst: libraryStorage?.place != .library)
            recentSearchStore.use(container.mainContext)
        }
        let profileSettingsStore = injectedSettingsStore ?? ProfileSettingsStore()
        let regionSettings = RegionSettings()

        libraryStore.configure(syncService: appContainer.librarySyncService)

        let libraryViewModel = LibraryViewModel(retryHold: appContainer.retryAfterHold)
#if DEBUG
        let environment = ProcessInfo.processInfo.environment
        let readinessStore = LibraryReadinessStore(directory: appContainer.catalogLaunch.readinessDirectory)
        if environment["UI_TEST_RESET_LIBRARY"] == "1" {
            readinessStore.removeAll(except: nil)
            readinessStore.remove(scopeID: LibraryStore.guestScopeID)
        }
#else
        let readinessStore = LibraryReadinessStore()
#endif
        let libraryRefreshCoordinator = LibraryRefreshCoordinator(
            viewModel: libraryViewModel,
            libraryStore: libraryStore,
            repository: appContainer.sharedShowRepository,
            persistence: readinessStore,
            isEnabled: !AppConfiguration.isRunningUnderXCTest && !AppConfiguration.isRunningInPreviewHost,
            now: { .now },
            sleep: { try await Task.sleep(nanoseconds: $0) },
            pacer: RequestPacer(),
            suggestionsClient: appContainer.suggestionsClient
        )
        self.libraryRefreshCoordinator = libraryRefreshCoordinator

        // The sink holds the observer, and the subscription lives as long as the app.
        // Its first value arrives during init, so the Library's saved state loads before the first frame.
        let artworkScopeObserver = ArtworkScopeObserver(clearer: NukeArtworkCacheClearer())
        // Before the scope, so a launch into an account being deleted uploads nothing.
        let libraryPause = appContainer.sessionManager.pausedSyncUID
            .sink { libraryStore.setUploadsPaused(scopeID: $0) }
        libraryScopeSubscription = appContainer.sessionManager.$authState
            .map(\.libraryScopeIdentifier)
            .removeDuplicates()
            .sink { scopeID in
                libraryStorage.accountDidSignIn(uid: scopeID)
                libraryStore.setActiveScope(scopeID)
                artworkScopeObserver.scopeDidChange(to: scopeID)
                libraryRefreshCoordinator.scopeDidChange(to: libraryStore.activeScopeID)
            }

#if DEBUG
        if environment["UI_TEST_RESET_LIBRARY"] == "1" {
            libraryStore.clearAll()
        }

        if environment["UI_TEST_RESET_RECENTS"] == "1" {
            recentSearchStore.clearAll()
        }

        if environment["UI_TEST_RESET_PROFILE"] == "1" {
            profileSettingsStore.clearAll()
            regionSettings.reset()
        }
#endif

        // Before anything reads a profile.
        profileSettingsStore.removeCopiesFiledByEmail()

        // After the UI-test reset, so a reset run starts from empty settings. The first value
        // arrives during init: the current account's profile loads before the first frame, so
        // Show Detail lists the person's services first without the You tab being opened.
        let profileSyncController = ProfileSyncController(
            service: appContainer.profileSyncService,
            store: profileSettingsStore,
            usernameGate: appContainer.usernameGate,
            deletionWatch: appContainer.sessionManager
        )
        self.profileSyncController = profileSyncController
        profileScopeSubscription = appContainer.sessionManager.$authState
            .removeDuplicates()
            .sink { state in
                profileSyncController.authStateDidChange(state)
                if let scope = Self.profileScope(for: state) {
                    _ = profileSettingsStore.load(scope: scope)
                }
            }

        sessionRestoredSubscription = Self.reconnectAfterReset(
            session: appContainer.sessionManager,
            libraryStore: libraryStore,
            profileSyncController: profileSyncController
        )

        let localData = LocalAccountData(
            libraryStorage: libraryStorage, libraryStore: libraryStore, profileSettingsStore: profileSettingsStore,
            readinessStore: readinessStore, showDetailSnapshots: appContainer.showDetailSnapshots, defaults: defaults
        )
        accountDeletionSubscriptions = [
            libraryPause,
            appContainer.sessionManager.pausedSyncUID.sink { _ in profileSyncController.syncPauseDidChange() },
            appContainer.sessionManager.deletionWithdrawn.sink { libraryStorage.withdrawAccountDeletion() },
            appContainer.sessionManager.accountEnded.sink { [weak session = appContainer.sessionManager] ended in
                if localData.accountDidEnd(ended), ended.reason == .deleted {
                    session?.deletedAccountDataWasRemoved(uid: ended.uid)
                }
            }
        ]
        // The app may have been closed while it removed a deleted account's data.
        appContainer.sessionManager.resumeRemovingDeletedAccountData()

        sessionCheckScheduler = SessionCheckScheduler(session: appContainer.sessionManager)
        resetLinkFollowUp = ResetLinkFollowUp(
            session: appContainer.sessionManager, service: appContainer.emailConfirmationClient
        )

        let seasonAlerts = appContainer.makeSeasonAlerts(
            libraryStore: libraryStore, isLibraryOpen: { [weak libraryStorage] in libraryStorage?.isLibraryOpen == true }
        )
        arrivedAlertsSubscription = seasonAlerts.$arrived.sink { libraryViewModel.arrivedAlerts = $0 }

        let connection = Task { [weak libraryStore, weak seasonAlerts] in
            for await isOnline in SessionCheckScheduler.networkPath() where isOnline {
                libraryStore?.retryAccountLoad()
                seasonAlerts?.connectionDidReturn()
            }
        }
        storageSubscriptions = [
            AnyCancellable(connection.cancel),
            NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)
                .receive(on: DispatchQueue.main)
                .sink { _ in
                    MainActor.assumeIsolated {
                        libraryStorage.appDidBecomeActive()
                        seasonAlerts.protectedDataDidBecomeAvailable()
                    }
                }
        ]

#if DEBUG
        if let rawSeedCount = environment["UI_TEST_LIBRARY_SEED_COUNT"],
           let seedCount = Int(rawSeedCount),
           seedCount > 0 {
            Self.seedLibraryForUITests(count: seedCount, store: libraryStore)
        }
#endif
        _appContainer = StateObject(wrappedValue: appContainer)
        _libraryStorage = StateObject(wrappedValue: libraryStorage)
        _libraryStore = StateObject(wrappedValue: libraryStore)
        _recentSearchStore = StateObject(wrappedValue: recentSearchStore)
        _profileSettingsStore = StateObject(wrappedValue: profileSettingsStore)
        _regionSettings = StateObject(wrappedValue: regionSettings)
        _libraryViewModel = StateObject(wrappedValue: libraryViewModel)
        _seasonAlerts = StateObject(wrappedValue: seasonAlerts)
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(appContainer)
                .environmentObject(appContainer.sessionManager)
                .environmentObject(appContainer.usernameGate)
                .environmentObject(libraryStorage)
                .environmentObject(libraryStore)
                .environmentObject(recentSearchStore)
                .environmentObject(profileSettingsStore)
                .environmentObject(regionSettings)
                .environmentObject(libraryViewModel)
                .environmentObject(seasonAlerts)
                .environment(\.libraryRefreshCoordinator, libraryRefreshCoordinator)
                .onChange(of: scenePhase, initial: true) { _, phase in
                    scenePhaseDidChange(phase)
                }
        }
    }

    func scenePhaseDidChange(_ phase: ScenePhase) {
        if phase == .active {
            appContainer.sessionManager.forgetExpiredPassword()
            appContainer.prewarmCatalogCredentials()
            libraryStorage.appDidBecomeActive()
            libraryStore.retryAfterFailedSave()
            libraryStore.retryAccountLoad()
            libraryStore.appDidBecomeActive()
        } else if phase == .background {
            libraryStore.appDidEnterBackground()
        }
        libraryRefreshCoordinator.scenePhaseDidChange(phase)
        sessionCheckScheduler.scenePhaseDidChange(phase)
        seasonAlerts.scenePhaseDidChange(phase)
    }

    /// After a password reset or a change of email the same account signs in again, so the
    /// subscriptions above stay quiet. Reattaches what Firestore may have closed.
    static func reconnectAfterReset(
        session: SessionManager, libraryStore: LibraryStore, profileSyncController: ProfileSyncController
    ) -> AnyCancellable {
        session.accountSessionRestored.sink { uid in
            libraryStore.reconnect(scopeID: uid)
            profileSyncController.reconnect(uid: uid)
        }
    }

    /// The profile scope for an auth state, matching `SessionManager.profileScopeIdentifier`.
    /// Nil when signed out: nothing reads a profile then.
    private static func profileScope(for state: SessionManager.AuthState) -> ProfileScopeKey? {
        switch state {
        case let .signedIn(uid, _): .signedIn(uid)
        case .guestLocal: .guest
        case .signedOut: nil
        }
    }

#if DEBUG
    private static func seedLibraryForUITests(count: Int, store: LibraryStore) {
        for index in 0..<count {
            let show = Show(
                id: 9_900_000 + index,
                name: "Seed Show \(index + 1)",
                posterPath: nil,
                overview: "Seeded show for UI tests.",
                genres: [],
                status: nil,
                lastAirDate: nil,
                nextEpisodeAirDate: nil,
                airedEpisodeCount: nil
            )

            // Alternate shelves so stats and inline move actions are exercised.
            let shelf: LibraryShelf
            switch index % 3 {
            case 0:
                shelf = .waiting
            case 1:
                shelf = .watching
            default:
                shelf = .finished
            }

            store.upsert(show: show, shelf: shelf)
        }
    }
#endif
}

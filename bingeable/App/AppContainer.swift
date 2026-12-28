import Foundation
import Combine
import SwiftUI

@MainActor
final class AppContainer: ObservableObject {
    let sessionManager: SessionManager
    /// For everyone who uses the app. Anything that asks for shows goes through a
    /// `PersonalShowRepository`, such as `showRepository`.
    let sharedShowRepository: any ShowRepository
    /// For whoever is using the app now. Get it once for each thing they do, and don't keep it.
    var showRepository: any ShowRepository {
        PersonalShowRepository(base: sharedShowRepository, scopeID: sessionManager.authState.libraryScopeIdentifier)
    }
    let librarySyncService: any LibrarySyncServicing
    /// Syncs a signed-in account's profile with `users/{uid}`. A no-op in local-only runs.
    let profileSyncService: any ProfileSyncServicing
    /// Checks and claims usernames. Unavailable in local-only runs.
    let usernameService: any UsernameServicing
    /// Whether the signed-in account still has to choose a username.
    let usernameGate = AccountUsernameGate()
    /// Emails reset codes and sets new passwords. Unavailable in local-only runs.
    let passwordResetClient: any PasswordResetServing
    /// Confirms and changes an account's email, through `SessionManager`. Unavailable in local-only runs.
    let emailConfirmationClient: any EmailConfirming
    /// When the card that asks to confirm the email was put away.
    let confirmEmailCardRecord: ConfirmEmailCardRecord
    /// Whether the email typed on Create account could receive anything.
    let emailDomainChecker: any EmailDomainChecking
    /// Deletes accounts, through `SessionManager.deleteAccount`. Unavailable in local-only runs.
    let accountDeletionClient: any AccountDeleting
    let discoverCatalogRepository: (any DiscoverCatalogServing)?
    let discoverBrowseRepository: (any DiscoverBrowseServing)?
    private let sharedSearchCatalog: (any SearchCatalogServing)?
    /// For whoever is using the app now, like `showRepository`. Nil without the `searchCatalog` function.
    var searchCatalogRepository: (any SearchCatalogServing)? {
        sharedSearchCatalog.map {
            PersonalSearchCatalog(base: $0, scopeID: sessionManager.authState.libraryScopeIdentifier)
        }
    }
    /// For the row "Because you saved …" on Discover. Nil without the `showDetail` function.
    let suggestionsClient: (any ShowSuggestionsServing)?
    let hasTMDBAPIKey: Bool
    /// Whether this build has season alerts: the question, the row in Settings and the calls.
    let hasSeasonAlerts: Bool
    /// Tokens for the catalog functions, shared by Search and Show Detail so a 401 refresh
    /// is shared too.
    let catalogCredentials: CatalogRequestCredentials
    /// Recently opened Show Detail screens, so reopening one draws at once with no requests.
    let showDetailSnapshots = ShowDetailSnapshotStore()
    /// One Retry-After hold for show-detail loads, shared by the Library and Show Detail.
    let retryAfterHold = RetryAfterHold()
    /// Nil when no catalog function is in use, and in previews, UI-test fixture runs and
    /// unit tests; those send no tokens and never create an anonymous identity.
    private let firebaseCatalogCredentials: FirebaseCatalogCredentialProvider?
    private var catalogPrewarm: Task<Void, Never>?

#if DEBUG
    let catalogLaunch: CatalogLaunch
#endif

    /// Tests pass their own session, services and Search.
    init(
        sessionManager injectedSession: SessionManager? = nil,
        librarySyncService: (any LibrarySyncServicing)? = nil,
        profileSyncService: (any ProfileSyncServicing)? = nil,
        searchCatalog: (any SearchCatalogServing)? = nil
    ) {
#if DEBUG
        let environment = ProcessInfo.processInfo.environment
        let resetScript = PasswordResetUITestScript(environment: environment)
        let deletionScript = AccountDeletionUITestScript(environment: environment)
        let emailScript = EmailConfirmationUITestScript(environment: environment)
        let sessionManager = injectedSession ?? emailScript?.makeSessionManager() ?? deletionScript?.makeSessionManager()
            ?? SessionManager(authAdapter: resetScript?.makeAuthAdapter())
#else
        let sessionManager = injectedSession ?? SessionManager()
#endif
        self.sessionManager = sessionManager

#if DEBUG
        let useFixtureRepositoryForUITests = environment["UI_TEST_USE_FIXTURE_REPOSITORY"] == "1"
        let useLocalOnlySync = useFixtureRepositoryForUITests || AppConfiguration.isRunningInPreviewHost
        let launch = CatalogLaunch.current
        catalogLaunch = launch
        let discover = launch.discover
        let search = launch.search
        let detail = launch.detail
        let localCredentials = launch.preferencesLocked
#else
        let useLocalOnlySync = AppConfiguration.isRunningInPreviewHost
        let discover = false
        let search = false
        let detail = false
        let localCredentials = false
#endif
        let provider = Self.makeCatalogCredentialProvider(
            session: sessionManager,
            searchUsesCatalog: search,
            showDetailUsesCatalog: detail,
            localOnly: useLocalOnlySync || localCredentials,
            runningUnderXCTest: AppConfiguration.isRunningUnderXCTest
        )
        self.firebaseCatalogCredentials = provider as? FirebaseCatalogCredentialProvider
        let catalogCredentials = CatalogRequestCredentials(provider: provider)
        self.catalogCredentials = catalogCredentials

        hasSeasonAlerts = Self.hasSeasonAlerts(
            showDetailUsesCatalog: detail, localOnly: useLocalOnlySync || localCredentials,
            runningUnderXCTest: AppConfiguration.isRunningUnderXCTest
        )
        self.discoverCatalogRepository = discover ? FirestoreDiscoverCatalogRepository() : nil
        let discoverBrowseRepository = discover ? FirestoreDiscoverBrowseRepository() : nil
#if DEBUG
        self.discoverBrowseRepository = DiscoverRowsUITestScript(environment: environment)?.makeRepository()
            ?? discoverBrowseRepository
#else
        self.discoverBrowseRepository = discoverBrowseRepository
#endif
        sharedSearchCatalog = searchCatalog ?? (search ? SearchCatalogRepository(credentials: catalogCredentials) : nil)
        let suggestionsClient = detail ? ShowSuggestionsClient(credentials: catalogCredentials) : nil
#if DEBUG
        self.suggestionsClient = DiscoverRowsUITestScript.makeSuggestionsClient(environment: environment) ?? suggestionsClient
#else
        self.suggestionsClient = suggestionsClient
#endif
        // One provider for detail and providers, reading the Region choice at request time.
        let regionProvider = StoredRegionProvider()
#if DEBUG
        let librarySyncService = librarySyncService ?? LibraryStorageUITestScript.current?.makeSyncService()
#endif
        self.librarySyncService = librarySyncService
            ?? (useLocalOnlySync ? NoopLibrarySyncService() : FirestoreLibrarySyncService())
#if DEBUG
        let profileSyncService = profileSyncService ?? deletionScript?.makeProfileSyncService()
#endif
        self.profileSyncService = profileSyncService
            ?? (useLocalOnlySync ? NoopProfileSyncService() : FirestoreProfileSyncService())
        let passwordResetToken: PasswordResetClient.AccountToken = { [weak sessionManager] in
            try await sessionManager?.accountIDToken()
        }
        let passwordResetClient: any PasswordResetServing = useLocalOnlySync
            ? PasswordResetClient(endpoint: { _ in nil }, accountToken: passwordResetToken)
            : PasswordResetClient(accountToken: passwordResetToken)
#if DEBUG
        self.passwordResetClient = resetScript?.makeClient() ?? passwordResetClient
#else
        self.passwordResetClient = passwordResetClient
#endif
#if DEBUG
        // Addresses made up for a test or an emulator account aren't looked up.
        let usesPracticeAddresses = useLocalOnlySync || AppConfiguration.isRunningUnderXCTest
            || AppConfiguration.firebaseAuthUseEmulator
        emailDomainChecker = usesPracticeAddresses ? UITestEmailDomainChecker() : EmailDomainChecker()
#else
        emailDomainChecker = EmailDomainChecker()
#endif
        let emailConfirmationClient = useLocalOnlySync
            ? EmailConfirmationClient(endpoint: { _ in nil })
            : EmailConfirmationClient()
#if DEBUG
        self.emailConfirmationClient = emailScript?.makeClient() ?? emailConfirmationClient
        confirmEmailCardRecord = emailScript?.makeCardRecord() ?? ConfirmEmailCardRecord()
#else
        self.emailConfirmationClient = emailConfirmationClient
        confirmEmailCardRecord = ConfirmEmailCardRecord()
#endif
        let accountDeletionClient = useLocalOnlySync
            ? AccountDeletionClient(endpoint: { nil })
            : AccountDeletionClient()
#if DEBUG
        self.accountDeletionClient = deletionScript?.makeClient() ?? accountDeletionClient
#else
        self.accountDeletionClient = accountDeletionClient
#endif
        let usernameService: any UsernameServicing = useLocalOnlySync
            ? UnavailableUsernameService() : FirestoreUsernameService()
#if DEBUG
        self.usernameService = deletionScript?.makeUsernameService() ?? usernameService
#else
        self.usernameService = usernameService
#endif

#if DEBUG
        if let scripted = LibraryStorageUITestScript.current?.makeRepository() {
            sharedShowRepository = scripted
            hasTMDBAPIKey = false
            return
        }
        if useFixtureRepositoryForUITests
            || (AppConfiguration.isRunningInPreviewHost && AppConfiguration.discoverPreviewUseFixtureRepository) {
            sharedShowRepository = PreviewShowRepository(
                includeRegionalOffers: useFixtureRepositoryForUITests && environment["UI_TEST_REGIONAL_OFFERS"] == "1"
            )
            hasTMDBAPIKey = false
            return
        }
        if let local = launch.localRepository() {
            sharedShowRepository = local
            hasTMDBAPIKey = false
            return
        }
#endif
        let apiKey = localCredentials ? nil : AppConfiguration.tmdbAPIKey
        let detailCache = ShowDetailCache(inMemory: localCredentials)
        let client = TMDBClient(apiKey: apiKey)
        self.sharedShowRepository = TMDBShowRepository(
            client: client,
            detailSource: Self.makeDetailSource(
                usesCatalog: detail,
                regionProvider: regionProvider,
                credentials: catalogCredentials
            ),
            detailCache: detailCache,
            regionProvider: regionProvider
        )
        self.hasTMDBAPIKey = apiKey?.isEmpty == false
    }

    /// The `showDetail` function when the flag is on; nil keeps the repository on its TMDB client.
    nonisolated static func makeDetailSource(
        usesCatalog: Bool,
        regionProvider: any RegionProviding,
        credentials: CatalogRequestCredentials = CatalogRequestCredentials()
    ) -> (any ShowDetailSource)? {
        usesCatalog ? CatalogShowDetailClient(regionProvider: regionProvider, credentials: credentials) : nil
    }

    /// A detail source for one fixed region.
    nonisolated static func makeDetailSource(
        usesCatalog: Bool,
        regionCode: String,
        credentials: CatalogRequestCredentials = CatalogRequestCredentials()
    ) -> (any ShowDetailSource)? {
        makeDetailSource(usesCatalog: usesCatalog, regionProvider: FixedRegionProvider(regionCode: regionCode),
                         credentials: credentials)
    }

    /// Firebase tokens (and with them an anonymous identity) only when Search or Show Detail
    /// actually calls a catalog function, and never in previews, fixture runs or unit tests.
    static func makeCatalogCredentialProvider(
        session: SessionManager,
        searchUsesCatalog: Bool,
        showDetailUsesCatalog: Bool,
        localOnly: Bool,
        runningUnderXCTest: Bool
    ) -> any CatalogCredentialProviding {
        guard searchUsesCatalog || showDetailUsesCatalog, !localOnly, !runningUnderXCTest else {
            return NoCatalogCredentials()
        }
        return FirebaseCatalogCredentialProvider(session: session)
    }

    /// Season alerts come with the catalog functions: they need the same sign-in, and a show's
    /// page to open. Off in previews, fixture runs and unit tests.
    nonisolated static func hasSeasonAlerts(showDetailUsesCatalog: Bool, localOnly: Bool, runningUnderXCTest: Bool) -> Bool {
        showDetailUsesCatalog && !localOnly && !runningUnderXCTest
    }

    /// The app's own, or a UI test's.
    func makeSeasonAlerts(libraryStore: LibraryStore, isLibraryOpen: @escaping () -> Bool) -> SeasonAlerts {
#if DEBUG
        if let script = SeasonAlertsUITestScript.current {
            return script.makeSeasonAlerts(session: sessionManager, libraryStore: libraryStore, isLibraryOpen: isLibraryOpen)
        }
#endif
        let system = SeasonAlertsSystem()
        let alerts = SeasonAlerts(
            isAvailable: hasSeasonAlerts, session: sessionManager, libraryStore: libraryStore, isLibraryOpen: isLibraryOpen,
            client: SeasonAlertsClient(credentials: catalogCredentials), center: system, push: system
        )
        if hasSeasonAlerts { system.start(for: alerts) }
        return alerts
    }

    /// Makes sure the install has a catalog identity and a cached App Check token, in the
    /// background, when the app becomes active. Skipped whenever no Firebase provider was made
    /// (catalog flags off, previews, fixture runs, unit tests); the provider
    /// itself skips the identity while protected data is unavailable.
    func prewarmCatalogCredentials() {
        sessionManager.noteProtectedDataAvailability()
        guard let firebaseCatalogCredentials, catalogPrewarm == nil else { return }
        catalogPrewarm = Task(priority: .utility) { [weak self] in
            await firebaseCatalogCredentials.prewarm()
            self?.catalogPrewarm = nil
        }
    }
}

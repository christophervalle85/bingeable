import Combine
import Foundation
import SwiftData
import Testing
@testable import bingeable

/// One device with season alerts, over a real session and library, with stand-ins for the server,
/// the keychain, the clock and what iOS says.
@MainActor
final class SeasonAlertsTestPhone {
    let defaults: UserDefaults
    let auth: FakeAuthAdapter
    let session: SessionManager
    let library: LibraryStore
    let server: FakeSeasonAlertsServer
    let keychain: FakeSeasonAlertsKeychain
    let center: FakeNotificationCenter
    let push: FakePush
    let clock: Clock
    /// How often iOS was asked for time in the background, and how often it was given back.
    let background = Background()
    let alerts: SeasonAlerts
    private let suite: String
    private let container: ModelContainer
    private let settling: ManualSleeper
    private let isUnlocked: ProtectedDataFlag
    private let isStorageOpen: ProtectedDataFlag
    private var scope: AnyCancellable?

    final class Background {
        var started = 0, ended = 0
    }

    final class Clock {
        var now = Date(timeIntervalSince1970: 1_797_170_400)
        var timeZone = "America/New_York"
        /// Waits other than the short one before a set. Nothing ends them but the test.
        let longWaits = ManualSleeper()
    }

    /// With a `client` of the test's own, `server` hears nothing.
    convenience init(
        server: FakeSeasonAlertsServer? = nil, permission: NotificationPermission = .allowed, isUnlocked: Bool = true,
        isStorageOpen: Bool = true, isAvailable: Bool = true, oldKeys: SeasonAlertsKeys? = nil,
        client: (any SeasonAlertsServing)? = nil
    ) throws {
        try self.init(
            suite: "SeasonAlerts.\(UUID().uuidString)", auth: FakeAuthAdapter(),
            container: ModelContainer(for: TrackedShowEntity.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true)),
            server: server ?? FakeSeasonAlertsServer(), keychain: FakeSeasonAlertsKeychain(oldKeys),
            center: FakeNotificationCenter(permission), clock: Clock(), isUnlocked: isUnlocked, isStorageOpen: isStorageOpen,
            isAvailable: isAvailable, client: client
        )
    }

    private init(
        suite: String, auth: FakeAuthAdapter, container: ModelContainer, server: FakeSeasonAlertsServer,
        keychain: FakeSeasonAlertsKeychain, center: FakeNotificationCenter, clock: Clock, isUnlocked: Bool = true,
        isStorageOpen: Bool = true, isAvailable: Bool = true, client: (any SeasonAlertsServing)? = nil
    ) throws {
        let settling = ManualSleeper()
        let unlocked = ProtectedDataFlag(isUnlocked), storage = ProtectedDataFlag(isStorageOpen)
        self.suite = suite
        self.auth = auth
        self.container = container
        self.server = server
        self.keychain = keychain
        self.center = center
        self.clock = clock
        self.settling = settling
        self.isUnlocked = unlocked
        self.isStorageOpen = storage
        defaults = UserDefaults(suiteName: suite)!
        push = FakePush()
        session = SessionManager(defaults: defaults, authAdapter: auth, isProtectedDataAvailable: { unlocked.value })
        library = LibraryStore(context: container.mainContext)
        scope = session.$authState.map(\.libraryScopeIdentifier).removeDuplicates().sink { [library] in library.setActiveScope($0) }
        // The real one needs an ID token, and gives a guest an anonymous account for it.
        server.fetchesTokens = { [session] in try? await session.ensureCatalogIdentity() }
        alerts = SeasonAlerts(
            isAvailable: isAvailable, session: session, libraryStore: library, isLibraryOpen: { storage.value }, client: client ?? server,
            center: center, push: push, keychain: keychain, defaults: defaults, now: { clock.now },
            sleep: { duration in
                let sleeper = duration == SeasonAlerts.settlingTime ? settling : clock.longWaits
                try await sleeper.sleep(nanoseconds: UInt64(duration / .nanoseconds(1)))
            },
            timeZone: { clock.timeZone }, isProtectedDataAvailable: { unlocked.value },
            keepRunning: { [background] in
                background.started += 1
                return { background.ended += 1 }
            }
        )
    }

    /// The app stopped as it is and opened again. The old one can't change what the new one reads.
    func relaunched(reinstalled: Bool = false) throws -> SeasonAlertsTestPhone {
        let next = "SeasonAlerts.\(UUID().uuidString)"
        if !reinstalled, let saved = UserDefaults.standard.persistentDomain(forName: suite) {
            UserDefaults.standard.setPersistentDomain(saved, forName: next)
        }
        return try SeasonAlertsTestPhone(
            suite: next, auth: auth, container: container, server: server, keychain: FakeSeasonAlertsKeychain(keychain.saved),
            center: center, clock: clock
        )
    }

    /// Brings the app to the front, past the welcome screen when somebody is using it.
    func open(isInApp: Bool? = nil) async {
        await alerts.didBecomeActive(isOpening: true)
        alerts.isInAppDidChange(isInApp ?? (session.authState != .signedOut))
        await finish()
    }

    /// The app comes back without having been closed: `hours` later.
    func reopen(afterHours hours: Double = 0) async {
        clock.now += hours * 3_600
        await open()
    }

    func unlock() { isUnlocked.value = true }
    func openStorage() { isStorageOpen.value = true }
    /// From now on the shows here are only those saved while the library won't open.
    func closeStorage() { isStorageOpen.value = false }

    func save(_ ids: Int..., at date: Date? = nil) {
        for id in ids {
            library.upsert(
                show: Show(id: id, name: "Show \(id)", posterPath: nil, overview: "", genres: [], status: nil, lastAirDate: nil,
                           nextEpisodeAirDate: nil, airedEpisodeCount: nil),
                shelf: .waiting, addedAt: date ?? clock.now
            )
        }
    }

    func signIn(_ name: String) async throws {
        try await session.signIn(email: "\(name)@example.com", password: "password")
        await turn()
        alerts.isInAppDidChange(true)
        await finish()
    }

    func signOut() async throws {
        try await session.signOut()
        await turn()
        alerts.isInAppDidChange(false)
        await finish()
    }

    func continueAsGuest() async {
        session.continueAsGuest()
        await turn()
        alerts.isInAppDidChange(true)
        await finish()
    }

    /// Lets what was just published arrive.
    func turn() async { try? await Task.sleep(for: .milliseconds(15)) }

    /// Lets everything that isn't a longer wait finish. Something can start again at any time, such
    /// as a change of time zone that another test announced, so it has to stay quiet for a while.
    func finish() async {
        var quietTurns = 0
        for _ in 0..<600 where quietTurns < 3 {
            await turn()
            await settling.releaseAll()
            quietTurns = alerts.settling == nil && alerts.worker == nil ? quietTurns + 1 : 0
        }
        if quietTurns < 3 { Issue.record("Season alerts never finished what they were doing.") }
    }

    /// Like `finish()`, while the server is holding a call.
    func finishUntilHeld() async {
        for _ in 0..<3 {
            await turn()
            await settling.releaseAll()
        }
        await turn()
    }

    /// What an alert carries that the server sends to this device now.
    var tag: String? { keychain.saved?.current?.tag }

    /// The show lists the server would send alerts about.
    var lists: [Set<Int>] { server.records.values.map { Set($0.shows.map(\.id)) } }
}

@MainActor
final class FakeSeasonAlertsServer: SeasonAlertsServing {
    enum Call: Equatable {
        case set(shows: Set<Int>)
        case remove
    }

    private(set) var calls: [Call] = []
    private(set) var sets: [SeasonAlertsRegistration] = []
    private(set) var removed: [String] = []
    /// What it keeps, by device key.
    private(set) var records: [String: SeasonAlertsRegistration] = [:]
    /// Keys whose record was removed or replaced.
    var usedKeys: Set<String> = []
    var isOffline = false
    /// Answers to the next calls, before it does anything.
    var setErrors: [SeasonAlertsError] = []
    var removeErrors: [SeasonAlertsError] = []
    /// Does what it is asked, but the answer is lost.
    var losesAnswers = false
    /// Saves the next lists only when `saveLate()` is called, and never answers.
    var isSlow = false
    private var late: [SeasonAlertsRegistration] = []
    var holds = false
    /// What happens before a list leaves.
    var fetchesTokens: (() async -> Void)?
    private var gates: [CheckedContinuation<Void, Never>] = []

    var callCount: Int { calls.count }

    @MainActor func set(
        _ registration: SeasonAlertsRegistration, for _: String, if isCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async throws {
        await fetchesTokens?()
        guard isCurrent() else { throw SeasonAlertsError.outdated }
        calls.append(.set(shows: Set(registration.shows.map(\.id))))
        sets.append(registration)
        if holds { await withCheckedContinuation { gates.append($0) } }
        if isOffline { throw SeasonAlertsError.noAnswer }
        if !setErrors.isEmpty { throw setErrors.removeFirst() }
        if usedKeys.contains(registration.deviceKey) { throw SeasonAlertsError.keyUsed }
        if isSlow {
            late.append(registration)
            throw SeasonAlertsError.noAnswer
        }
        save(registration)
        if losesAnswers { throw SeasonAlertsError.noAnswer }
    }

    func saveLate() {
        late.filter { !usedKeys.contains($0.deviceKey) }.forEach(save)
        late = []
    }

    private func save(_ registration: SeasonAlertsRegistration) {
        if let old = registration.replaces, records.removeValue(forKey: old) != nil { usedKeys.insert(old) }
        records = records.filter { $0.value.registration != registration.registration || $0.key == registration.deviceKey }
        records[registration.deviceKey] = registration
    }

    @MainActor func remove(deviceKey: String) async throws {
        calls.append(.remove)
        removed.append(deviceKey)
        if holds { await withCheckedContinuation { gates.append($0) } }
        if isOffline { throw SeasonAlertsError.noAnswer }
        if !removeErrors.isEmpty { throw removeErrors.removeFirst() }
        if records.removeValue(forKey: deviceKey) != nil { usedKeys.insert(deviceKey) }
        if losesAnswers { throw SeasonAlertsError.noAnswer }
    }

    func release() {
        holds = false
        let gates = gates
        self.gates = []
        gates.forEach { $0.resume() }
    }
}

nonisolated final class FakeSeasonAlertsKeychain: SeasonAlertsKeyStoring, @unchecked Sendable {
    private(set) var saved: SeasonAlertsKeys?
    var isLocked = false

    init(_ saved: SeasonAlertsKeys? = nil) { self.saved = saved }

    func load() throws -> SeasonAlertsKeys? {
        if isLocked { throw SeasonAlertsKeychain.Failure(status: errSecInteractionNotAllowed) }
        return saved
    }

    func save(_ keys: SeasonAlertsKeys) throws {
        if isLocked { throw SeasonAlertsKeychain.Failure(status: errSecInteractionNotAllowed) }
        saved = keys
    }
}

@MainActor
final class FakeNotificationCenter: NotificationCenterServing {
    var answer: NotificationPermission
    /// What the person will say when asked.
    var reply = NotificationPermission.allowed
    private(set) var questions = 0
    var delivered: [(alert: SeasonAlert, date: Date)] = []

    init(_ answer: NotificationPermission) { self.answer = answer }

    func permission() async -> NotificationPermission { answer }

    func askForPermission() async {
        questions += 1
        if answer == .notAsked { answer = reply }
    }

    func deliveredAlerts() async -> [(alert: SeasonAlert, date: Date)] { delivered }
    func removeDeliveredAlerts() { delivered = [] }
}

@MainActor
final class FakePush: PushRegistering {
    var didReceiveRegistration: ((String) -> Void)?
    /// Nil without the push capability, or while offline.
    var registration: String? = "fcm-1"
    var willReachGoogle: (() -> Void)?
    /// When false, Google was asked for a registration, and maybe made one, but the app never heard.
    var isAnswered = true
    var isOffline = false
    private(set) var log: [String] = []

    func register() {
        log.append("register")
        guard let registration else { return }
        willReachGoogle?()
        if isAnswered { didReceiveRegistration?(registration) }
    }

    func unregister() { log.append("unregister") }

    func deleteRegistration() async -> Bool {
        log.append(isOffline ? "delete failed" : "delete")
        return !isOffline
    }
}

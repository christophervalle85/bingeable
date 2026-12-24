import Combine
import CryptoKit
import Foundation
import OSLog
import SwiftUI

/// Season alerts on this device: the permission, the switch in Settings, what the server is told,
/// and where a tapped alert leads.
///
/// The server keeps a record of this device under a key made here. The key belongs to one person
/// and one stretch of having alerts on, so whatever changes either makes the old record go.
@MainActor
final class SeasonAlerts: ObservableObject {
    /// What Settings says once alerts were turned off.
    enum Farewell: Equatable {
        case waitingForConnection(wasGuest: Bool)
        case done(wasGuest: Bool)
    }

    /// The library may still be changing, or the account's shows arriving.
    static let settlingTime: Duration = .seconds(2)
    /// How long after a removal it is sent once more, when an earlier list may still have been on
    /// its way. Longer than a call can take.
    static let secondRemovalDelay: TimeInterval = 120
    /// How long an alert that arrived keeps a show under New updates.
    private static let arrivalsKept = TimeInterval(LibraryNews.days * 86_400)

    /// False in builds that don't use the catalog functions. Then nothing here does anything.
    let isAvailable: Bool
    /// Nil until the device has said.
    @Published private(set) var permission: NotificationPermission?
    @Published private(set) var farewell: Farewell?
    /// The person's own choice, whatever the device allows.
    @Published private var isSwitchedOn: Bool
    /// By show, the latest alert about it that reached this device.
    @Published private(set) var arrived: [Int: ArrivedSeasonAlert] = [:]
    @Published private(set) var tap: Tap?

    struct Tap: Equatable {
        let destination: SeasonAlert.Destination
        let owner: SeasonAlertsOwner
    }

    var isOn: Bool { permission == .allowed && isSwitchedOn }

    private let session: SessionManager
    private let libraryStore: LibraryStore
    private let isLibraryOpen: () -> Bool
    private let client: any SeasonAlertsServing
    private let center: any NotificationCenterServing
    private let push: any PushRegistering
    private let keychain: any SeasonAlertsKeyStoring
    private let defaults: UserDefaults
    private let now: () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void
    private let timeZone: () -> String
    private let isProtectedDataAvailable: @MainActor () -> Bool
    /// Asks iOS for time to finish in the background. Its result says when that is no longer needed.
    private let keepRunning: @MainActor () -> () -> Void

    /// Nil until it was read, which can't happen before the device's first unlock.
    private var keys: SeasonAlertsKeys?
    private var registration: String?
    private var hasRegistered = false
    private var pausedUID: String?
    private var isInApp = false
    /// Whether alerts were just turned off by a guest, or by somebody with an account.
    private var turnedOffAsGuest: Bool?
    private var wasInBackground = true
    private var setPause = Pause.none
    private var removePause = Pause.none
    private var deletionPause = Pause.none
    private(set) var worker: Task<Void, Never>?
    private var hasMoreWork = false
    /// While it runs, a new set is on its way.
    private(set) var settling: Task<Void, Never>?
    private var secondRemoval: Task<Void, Never>?
    /// Counts what makes a new try worthwhile. A call from before the last of them holds up nothing
    /// when it fails, and doesn't pass for one made after it.
    private var events = 0
    private var subscriptions: [AnyCancellable] = []

    /// When a call that failed may be made again.
    private enum Pause: Equatable {
        case none
        case untilConnected
        case untilOpened
        case untilRelaunched

        mutating func clear(_ pauses: Pause...) {
            if pauses.contains(self) { self = .none }
        }
    }

    private enum Keys {
        static let switchedOn = "seasonAlerts.switchedOn"
        /// The keychain can outlive the app; this can't.
        static let isInstalled = "seasonAlerts.isInstalled"
        /// Whether Google may know this device.
        static let isRegistered = "seasonAlerts.isRegistered"
        static let lastSet = "seasonAlerts.lastSet"
        static let lastSetAt = "seasonAlerts.lastSetAt"
        static let refusedSet = "seasonAlerts.refusedSet"
        static let setAfter = "seasonAlerts.setAfter"
        static let removeAfter = "seasonAlerts.removeAfter"
        static let arrived = "seasonAlerts.arrived"
    }

    private static let logger = Logger(subsystem: "com.kovalle.bingeable", category: "SeasonAlerts")

    init(
        isAvailable: Bool, session: SessionManager, libraryStore: LibraryStore, isLibraryOpen: @escaping () -> Bool,
        client: any SeasonAlertsServing, center: any NotificationCenterServing, push: any PushRegistering,
        keychain: any SeasonAlertsKeyStoring = SeasonAlertsKeychain(), defaults: UserDefaults = .standard,
        now: @escaping () -> Date = { .now },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        timeZone: @escaping () -> String = { TimeZone.autoupdatingCurrent.identifier },
        isProtectedDataAvailable: @escaping @MainActor () -> Bool = SessionManager.deviceProtectedDataAvailable,
        keepRunning: @escaping @MainActor () -> () -> Void = SeasonAlertsSystem.keepRunning
    ) {
        self.isAvailable = isAvailable
        self.session = session
        self.libraryStore = libraryStore
        self.isLibraryOpen = isLibraryOpen
        self.client = client
        self.center = center
        self.push = push
        self.keychain = keychain
        self.defaults = defaults
        self.now = now
        self.sleep = sleep
        self.timeZone = timeZone
        self.isProtectedDataAvailable = isProtectedDataAvailable
        self.keepRunning = keepRunning
        isSwitchedOn = defaults.object(forKey: Keys.switchedOn) as? Bool ?? true
        if isAvailable { start() }
    }

    private func start() {
        push.didReceiveRegistration = { [weak self] in self?.didReceive(registration: $0) }
        push.willReachGoogle = { [weak self] in self?.defaults.set(true, forKey: Keys.isRegistered) }
        subscriptions = [
            // Both say so just before they change, so they are read on the next turn.
            session.$authState.removeDuplicates().dropFirst().receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.events += 1
                        self?.setPause = .none
                        self?.personDidChange()
                    }
                },
            libraryStore.$items.dropFirst().receive(on: DispatchQueue.main)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.setSoon() } },
            session.pausedSyncUID.sink { [weak self] uid in
                guard let self, uid != pausedUID else { return }
                pausedUID = uid
                setSoon()
            },
            session.accountSessionRestored
                .sink { [weak self] _ in self?.sessionWasRestored() },
            NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange).receive(on: DispatchQueue.main)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.setSoon() } }
        ]
    }

    // MARK: Events

    /// The iPhone's question, until it was answered once, and before any question of the app's own.
    func askIfNeverAnswered() async {
        guard isAvailable, await center.permission() == .notAsked else { return }
        await askForPermission()
    }

    func scenePhaseDidChange(_ phase: ScenePhase) {
        guard isAvailable else { return }
        if phase == .background { wasInBackground = true }
        guard phase == .active else { return }
        let isOpening = wasInBackground
        wasInBackground = false
        Task { await didBecomeActive(isOpening: isOpening) }
    }

    func didBecomeActive(isOpening: Bool) async {
        guard isAvailable else { return }
        // Read each time: it can be withdrawn in the iPhone's Settings.
        await readPermission()
        if isOpening {
            events += 1
            hasRegistered = false
            setPause.clear(.untilConnected, .untilOpened)
            removePause.clear(.untilConnected, .untilOpened)
            deletionPause = .none
        }
        personDidChange()
        forgetOldArrivals()
        for (alert, date) in await center.deliveredAlerts() where isForThisPerson(alert) { note(alert, at: date) }
    }

    func protectedDataDidBecomeAvailable() {
        guard isAvailable else { return }
        personDidChange()
    }

    func connectionDidReturn() {
        guard isAvailable else { return }
        events += 1
        setPause.clear(.untilConnected)
        removePause.clear(.untilConnected)
        deletionPause = .none
        if registration == nil { hasRegistered = false }
        work()
    }

    /// Whether the person is past the welcome screen and everything that can follow it.
    func isInAppDidChange(_ isInApp: Bool) {
        guard isAvailable, self.isInApp != isInApp else { return }
        self.isInApp = isInApp
        if isInApp { setSoon() }
    }

    private func personDidChange() {
        settle()
        setSoon()
    }

    /// After a password reset the server forgets this device until it hears from it.
    private func sessionWasRestored() {
        events += 1
        defaults.removeObject(forKey: Keys.lastSet)
        setPause = .none
        settling?.cancel()
        settling = nil
        work()
    }

    private func didReceive(registration: String) {
        guard registration != self.registration else { return }
        self.registration = registration
        setSoon()
    }

    // MARK: The switch

    /// What a tap on the switch does. Returns true when only the iPhone's Settings can allow it.
    func setOn(_ isOn: Bool) -> Bool {
        isSwitchedOn = isOn
        defaults.set(isOn, forKey: Keys.switchedOn)
        // Off, on and off again at once: the record that was deleted is still the one from this visit.
        if !isOn, let key = loadedKeys()?.current { turnedOffAsGuest = key.owner == .guest }
        farewell = nil
        switch permission {
        case .denied: return true
        case .notAsked: Task { await askForPermission() }
        case .allowed, nil: personDidChange()
        }
        return false
    }

    /// The line about having turned alerts off belongs to that visit, unless it isn't done yet.
    func settingsDidClose() {
        turnedOffAsGuest = nil
        if case .done = farewell { farewell = nil }
    }

    private func askForPermission() async {
        await center.askForPermission()
        await readPermission()
        personDidChange()
    }

    private func readPermission() async {
        let permission = await center.permission()
        if permission != self.permission { self.permission = permission }
    }

    // MARK: Alerts that arrive

    /// Returns whether to show an alert that arrives while the app is open.
    func alertDidArrive(_ alert: SeasonAlert, at date: Date) -> Bool {
        guard isAvailable, isSwitchedOn, isForThisPerson(alert) else { return false }
        note(alert, at: date)
        return true
    }

    /// The tap waits for `followTap()`: the person may not be in the app yet.
    func alertWasTapped(_ alert: SeasonAlert, at date: Date) {
        guard isAvailable, isForThisPerson(alert), let owner = loadedKeys()?.person else { return }
        note(alert, at: date)
        tap = Tap(destination: alert.destination, owner: owner)
    }

    /// Where to go now that nothing else is on the screen. Nowhere if somebody else has signed in
    /// since the tap.
    func followTap() -> SeasonAlert.Destination? {
        guard let tap else { return nil }
        self.tap = nil
        guard case let .known(person?) = person, person == tap.owner else { return nil }
        return tap.destination
    }

    /// Whether an alert was sent for the person whose alerts these are, under any of their keys. One
    /// that doesn't say so may be somebody else's.
    private func isForThisPerson(_ alert: SeasonAlert) -> Bool {
        guard let recipient = alert.recipient, let keys = loadedKeys() else { return false }
        return keys.current?.tag == recipient || keys.earlierTags.contains(recipient)
    }

    private func note(_ alert: SeasonAlert, at date: Date) {
        guard let kind = alert.kind else { return }
        var arrived = arrived
        for id in alert.showIDs where arrived[id].map({ $0.arrivedAt < date }) ?? true {
            arrived[id] = ArrivedSeasonAlert(kind: kind, season: alert.season, arrivedAt: date)
        }
        setArrived(arrived)
        forgetOldArrivals()
    }

    private func forgetOldArrivals() {
        let oldest = now().addingTimeInterval(-Self.arrivalsKept)
        setArrived(arrived.filter { $0.value.arrivedAt > oldest })
    }

    private func setArrived(_ arrived: [Int: ArrivedSeasonAlert]) {
        guard arrived != self.arrived else { return }
        self.arrived = arrived
        defaults.set(arrived.isEmpty ? nil : try? JSONEncoder().encode(arrived), forKey: Keys.arrived)
    }

    // MARK: Whose alerts these are

    private enum Person {
        /// The app doesn't know yet who is signed in.
        case unknown
        /// Nil on the welcome screen.
        case known(SeasonAlertsOwner?)
    }

    private var person: Person {
        guard isProtectedDataAvailable() else { return .unknown }
        switch session.authState {
        case .guestLocal: return .known(.guest)
        case let .signedIn(uid, _): return .known(.account(uid: uid))
        case .signedOut:
            // Opened before the first unlock, the app hears about the account a moment later.
            if let user = session.catalogIdentityUser(), !user.isAnonymous { return .unknown }
            return .known(nil)
        }
    }

    private func loadedKeys() -> SeasonAlertsKeys? {
        if let keys { return keys }
        guard isProtectedDataAvailable(), var keys = try? keychain.load() ?? SeasonAlertsKeys() else { return nil }
        if !defaults.bool(forKey: Keys.isInstalled) {
            // Left by an earlier install.
            keys.retireCurrent()
            keys.person = nil
            keys.earlierTags = []
            guard (try? keychain.save(keys)) != nil else { return nil }
            defaults.set(true, forKey: Keys.isInstalled)
        }
        self.keys = keys
        arrived = defaults.data(forKey: Keys.arrived)
            .flatMap { try? JSONDecoder().decode([Int: ArrivedSeasonAlert].self, from: $0) } ?? [:]
        return keys
    }

    @discardableResult
    private func save(_ keys: SeasonAlertsKeys) -> Bool {
        guard keys != self.keys else { return true }
        guard (try? keychain.save(keys)) != nil else { return false }
        self.keys = keys
        return true
    }

    /// Stops using a key that is no longer right. Needs no network, so nobody waits for it.
    private func settle() {
        guard let permission, case let .known(person) = person, var keys = loadedKeys() else { return }
        let isWanted = permission == .allowed && isSwitchedOn
        // A guest who went to the welcome screen keeps the alerts until somebody signs in.
        let isGuestAway = person == nil && keys.person == .guest
        let holder = isGuestAway ? .guest : person
        var canBeReached = isWanted && holder != nil
        let registeredOwner = keys.current?.owner ?? keys.person ?? .guest
        if let key = keys.current, !isWanted || key.owner != holder {
            // The next person's record takes this one's place, so the device stays reachable.
            if !canTakeOver(key, person) { canBeReached = false }
            keys.retireCurrent()
            events += 1
            removePause.clear(.untilConnected, .untilOpened)
            deletionPause = .none
        }
        if !canBeReached, hasRegistered || registration != nil || self.keys?.current != nil {
            hasRegistered = false
            registration = nil
            push.unregister()
        }
        if canBeReached {
            // Turned on again before it was deleted.
            if keys.registrationToDelete == holder { keys.registrationToDelete = nil }
        } else if keys.registrationToDelete == nil, defaults.bool(forKey: Keys.isRegistered) {
            keys.registrationToDelete = registeredOwner
        }
        if holder != keys.person {
            if keys.person != nil {
                center.removeDeliveredAlerts()
                setArrived([:])
            }
            keys.person = holder
            keys.earlierTags = []
        }
        save(keys)
    }

    /// Whether `person`'s record may take the place of an earlier one. Another account's has to be
    /// gone before this device can be reached again.
    private func canTakeOver(_ key: SeasonAlertsKeys.Key, _ person: SeasonAlertsOwner?) -> Bool {
        guard let person else { return false }
        return key.owner == person || key.owner == .guest
    }

    // MARK: Telling the server

    /// Sends a new set in a moment, once things have stopped changing.
    private func setSoon() {
        guard isAvailable else { return }
        settling?.cancel()
        settling = Task { [weak self, sleep] in
            guard (try? await sleep(Self.settlingTime)) != nil, !Task.isCancelled else { return }
            self?.settling = nil
            self?.work()
        }
        work()
    }

    /// One call at a time, in order, so a set can't land after the removal that follows it.
    private func work() {
        hasMoreWork = true
        guard worker == nil else { return }
        worker = Task { [weak self] in
            var stopRunning: (() -> Void)?
            while let self, hasMoreWork {
                hasMoreWork = false
                settle()
                if stopRunning == nil, let keys, !keys.toRemove.isEmpty || keys.registrationToDelete != nil {
                    stopRunning = keepRunning()
                }
                await passOnce()
            }
            stopRunning?()
            self?.worker = nil
        }
    }

    private func passOnce() async {
        guard permission != nil, case let .known(person) = person, let keys = loadedKeys() else { return }
        var tried: [SeasonAlertsKeys.Key] = []
        for key in keys.toRemove where !canTakeOver(key, person) || !isOn {
            tried.append(key)
            await remove(key)
        }
        await removeAgain()
        updateFarewell()
        await deleteRegistration()
        registerIfNeeded()
        guard settling == nil else { return }
        let isSet = await setIfNeeded()
        for key in self.keys?.toRemove ?? [] where !tried.contains(key) && (isSet || !isStillUsed(key)) { await remove(key) }
    }

    private func remove(_ key: SeasonAlertsKeys.Key) async {
        guard await callRemove(key), var keys else { return }
        keys.wasRemoved(key, at: now())
        save(keys)
    }

    /// Returns whether the server has nothing under this key now.
    private func callRemove(_ key: SeasonAlertsKeys.Key) async -> Bool {
        guard mayCall(removePause, after: Keys.removeAfter) else { return false }
        let events = events
        do {
            try await client.remove(deviceKey: key.value)
            return true
        } catch {
            let pause = pause(after: error, holdKey: Keys.removeAfter)
            if events == self.events { removePause = pause }
            return false
        }
    }

    /// Whether an earlier key goes on until the new one is on: only if it is the same person's.
    private func isStillUsed(_ key: SeasonAlertsKeys.Key) -> Bool {
        guard isOn, case .known(key.owner) = person, let keys else { return false }
        return showsToSend(for: keys).map { !$0.shows.isEmpty || keys.current != nil } ?? true
    }

    /// A list can reach the server after the removal that was sent later, and stay there.
    private func removeAgain() async {
        for removed in keys?.toRemoveAgain ?? [] {
            let wait = Self.secondRemovalDelay - abs(now().timeIntervalSince(removed.at))
            if wait > 0 {
                guard secondRemoval == nil else { continue }
                secondRemoval = Task { [weak self, sleep] in
                    guard (try? await sleep(.seconds(wait))) != nil else { return }
                    self?.secondRemoval = nil
                    self?.work()
                }
            } else if await callRemove(removed.key), var keys {
                keys.toRemoveAgain.removeAll { $0 == removed }
                save(keys)
            }
        }
    }

    /// Before registering again, so that nothing meant for the person before reaches this device.
    private func deleteRegistration() async {
        guard keys?.registrationToDelete != nil, deletionPause == .none else { return }
        let events = events
        guard await push.deleteRegistration() else {
            if events == self.events { deletionPause = .untilConnected }
            return
        }
        defaults.removeObject(forKey: Keys.isRegistered)
        registration = nil
        hasRegistered = false
        guard var keys else { return }
        keys.registrationToDelete = nil
        save(keys)
    }

    private func updateFarewell() {
        var next: Farewell?
        if permission == .allowed, !isSwitchedOn {
            // Also one that couldn't be given up yet, because that couldn't be saved, and one whose
            // list may still reach the server.
            if let key = keys?.toRemove.last ?? keys?.current ?? keys?.toRemoveAgain.last?.key {
                next = .waitingForConnection(wasGuest: key.owner == .guest)
            } else if case let .waitingForConnection(wasGuest) = farewell {
                next = .done(wasGuest: wasGuest)
            } else if let turnedOffAsGuest {
                next = .done(wasGuest: turnedOffAsGuest)
            }
        }
        if next != farewell { farewell = next }
    }

    /// What this device should send, or nil when it shouldn't: nobody in the app, an account that
    /// is being deleted, or a key or registration that is still somebody else's.
    private func showsToSend(for keys: SeasonAlertsKeys) -> (owner: SeasonAlertsOwner, shows: [SeasonAlertsRegistration.SavedShow])? {
        guard isOn, isInApp, isLibraryOpen(), case let .known(owner?) = person,
              keys.current.map({ $0.owner == owner }) ?? true, keys.registrationToDelete == nil,
              keys.toRemove.allSatisfy({ canTakeOver($0, owner) }) else { return nil }
        let scope = switch owner {
        case .guest: LibraryStore.guestScopeID
        case let .account(uid): uid
        }
        guard libraryStore.activeScopeID == scope, pausedUID != scope else { return nil }
        let shows = libraryStore.items.map { SeasonAlertsRegistration.SavedShow(id: $0.showID, savedAt: $0.addedAt) }
        return (owner, shows)
    }

    /// Nobody is told about a device without a show, unless they knew one before.
    private func hasReasonToSend(_ keys: SeasonAlertsKeys) -> Bool {
        guard let list = showsToSend(for: keys) else { return false }
        return !list.shows.isEmpty || keys.current != nil
    }

    private func registerIfNeeded() {
        guard !hasRegistered, let keys, hasReasonToSend(keys) else { return }
        hasRegistered = true
        push.register()
    }

    /// Returns whether the server has the list as it is.
    private func setIfNeeded() async -> Bool {
        for attempt in 1...2 {
            guard mayCall(setPause, after: Keys.setAfter), let registration, var keys, hasReasonToSend(keys),
                  let (owner, shows) = showsToSend(for: keys) else { return false }
            let isNew = keys.current == nil
            let key = keys.current ?? SeasonAlertsKeys.Key(owner: owner)
            let earlier = keys.toRemove.last
            let request = SeasonAlertsRegistration(
                deviceKey: key.value, replaces: earlier?.value, registration: registration,
                timeZone: timeZone(), shows: shows
            )
            let fingerprint = Self.fingerprint(of: request)
            guard defaults.string(forKey: Keys.refusedSet) != fingerprint else { return false }
            if !isNew, earlier == nil, defaults.string(forKey: Keys.lastSet) == fingerprint,
               let sentAt = defaults.object(forKey: Keys.lastSetAt) as? Date,
               Calendar.current.isDate(sentAt, inSameDayAs: now()) { return true }
            keys.current = key
            // Until there is an answer. It stays so if there is none, whatever comes later.
            let wasConfirmed = !keys.unconfirmed.contains(key)
            if wasConfirmed { keys.unconfirmed.append(key) }
            guard save(keys) else { return false }

            let events = events
            do {
                try await client.set(request) { [weak self] in
                    guard let self, events == self.events else { return false }
                    return isSignedIn(as: owner)
                }
                guard var keys = self.keys else { return false }
                if wasConfirmed { keys.unconfirmed.removeAll { $0 == key } }
                if let earlier { keys.wasRemoved(earlier, at: now()) }
                save(keys)
                // Somebody may have signed out meanwhile, and then this record goes too.
                guard keys.current == key, events == self.events else { return false }
                defaults.set(fingerprint, forKey: Keys.lastSet)
                defaults.set(now(), forKey: Keys.lastSetAt)
                defaults.removeObject(forKey: Keys.refusedSet)
                return true
            } catch {
                let error = error as? SeasonAlertsError
                if wasConfirmed, error?.leavesNothingBehind == true, var keys = self.keys {
                    keys.unconfirmed.removeAll { $0 == key }
                    save(keys)
                }
                switch error {
                case .keyUsed:
                    guard var keys = self.keys, keys.current == key else { return false }
                    keys.retireCurrent()
                    save(keys)
                    if attempt == 2, events == self.events { setPause = .untilOpened }
                case .invalid:
                    Self.logger.error("The server refused the list as invalid.")
                    defaults.set(fingerprint, forKey: Keys.refusedSet)
                    return false
                default:
                    let pause = pause(after: error, holdKey: Keys.setAfter)
                    if events == self.events { setPause = pause }
                    return false
                }
            }
        }
        return false
    }

    /// Whether this is still the person, for the app and for Firebase, whose token goes along.
    private func isSignedIn(as owner: SeasonAlertsOwner) -> Bool {
        guard case .known(owner) = person, let user = session.catalogIdentityUser() else { return false }
        return switch owner {
        case .guest: user.isAnonymous
        case let .account(uid): !user.isAnonymous && user.uid == uid
        }
    }

    /// Everything a set says, so that it is only sent again when something changed.
    private static func fingerprint(of request: SeasonAlertsRegistration) -> String {
        var hash = SHA256()
        for part in [request.deviceKey, request.registration, request.timeZone] { hash.update(data: Data("\(part)\n".utf8)) }
        for show in request.shows { hash.update(data: Data("\(show.id) \(show.savedAtMilliseconds)\n".utf8)) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Waiting

    private func pause(after error: (any Error)?, holdKey: String) -> Pause {
        switch error as? SeasonAlertsError {
        case let .busy(retryAfter):
            let wait = min(max(retryAfter ?? 60, 1), 86_400)
            // Kept, so that closing the app doesn't shorten it.
            defaults.set(now().addingTimeInterval(wait), forKey: holdKey)
            Task { [weak self, sleep] in
                guard (try? await sleep(.seconds(wait + 1))) != nil else { return }
                self?.work()
            }
            return .none
        case .noAnswer: return .untilConnected
        case .refused: return .untilRelaunched
        case .invalid, .unauthenticated, .outdated, .keyUsed, .unavailable, nil: return .untilOpened
        }
    }

    private func mayCall(_ pause: Pause, after holdKey: String) -> Bool {
        if let date = defaults.object(forKey: holdKey) as? Date {
            // A date too far ahead means the clock was changed.
            guard date <= now() || date > now().addingTimeInterval(86_400) else { return false }
            defaults.removeObject(forKey: holdKey)
        }
        return pause == .none
    }
}

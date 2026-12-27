import Foundation
import Combine
#if canImport(UIKit)
import UIKit
#endif
#if canImport(FirebaseAuth)
import FirebaseAuth
#endif

@MainActor
final class SessionManager: ObservableObject {
    enum AuthState: Equatable {
        case signedOut
        case guestLocal
        case signedIn(uid: String, email: String?)

        var libraryScopeIdentifier: String {
            switch self {
            case let .signedIn(uid, _):
                return uid
            case .guestLocal, .signedOut:
                return "guest"
            }
        }

        /// Who is using the app. The same after an account's email changes.
        var profileScopeIdentifier: String {
            switch self {
            case let .signedIn(uid, _):
                return uid
            case .guestLocal:
                return "guest"
            case .signedOut:
                return "signed_out"
            }
        }
    }

    enum AuthError: LocalizedError, Equatable {
        case invalidEmail
        /// Sign-in with an empty password.
        case missingPassword
        /// Sign-up with a password shorter than `minimumNewPasswordLength`.
        case passwordTooShort
        /// Firebase rejected the new password as too weak.
        case weakPassword
        case emailAlreadyInUse
        /// Wrong password, unknown account or invalid credential: one message for all three.
        case credentialsMismatch
        case userDisabled
        case tooManyRequests
        case network
        /// A password reset link was sent a moment ago.
        case resetCooldown
        case backendUnavailable
        case unknown

        var errorDescription: String? {
            switch self {
            case .invalidEmail:
                return "Enter a valid email address."
            case .missingPassword:
                return "Enter your password."
            case .passwordTooShort:
                return "Use at least \(SessionManager.minimumNewPasswordLength) characters for your password."
            case .weakPassword:
                return "That password is too easy to guess. Try a longer one."
            case .emailAlreadyInUse:
                return "An account already exists for that email."
            case .credentialsMismatch:
                return "That email and password don’t match."
            case .userDisabled:
                return "This account has been turned off."
            case .tooManyRequests:
                return "Too many tries. Wait a few minutes, then try again."
            case .network:
                return "You’re offline. Check your connection and try again."
            case .resetCooldown:
                return "A link was just sent. Wait a moment before sending another."
            case .backendUnavailable:
                return "Sign-in isn’t available right now."
            case .unknown:
                return "Something went wrong. Try again."
            }
        }
    }

    static let minimumNewPasswordLength = 8
    /// How long the reset button stays off after a reset email is requested.
    static let passwordResetCooldown: Duration = .seconds(30)
    /// Shown after any reset request that reached Firebase, whether or not the account exists.
    static let passwordResetSentMessage = "If an account exists for that email, a reset link is on its way."

    @Published private(set) var authState: AuthState = .signedOut {
        didSet { if authState != .signedOut { dismissAccountDeletedNotice() } }
    }

    enum AccountDeletionState: Equatable {
        case none
        /// The server no longer has the account's document. Whether the account was deleted on
        /// another device is being checked, and nothing is uploaded for it.
        case checking
        /// Deleting the account was asked for here, and it isn't known to have finished.
        case unfinished
    }

    /// Where a deletion of the signed-in account stands. Doesn't change while `deleteAccount`
    /// runs, so the screen that started it stays up.
    @Published private(set) var accountDeletion: AccountDeletionState = .none

    /// Whether the welcome screen should say that the account was deleted. Kept across launches
    /// until the screen calls `dismissAccountDeletedNotice()`, or someone signs in or goes on
    /// as a guest.
    @Published private(set) var showsAccountDeletedNotice = false {
        didSet { defaults.set(showsAccountDeletedNotice, forKey: Keys.accountDeletedNotice) }
    }

    /// Whether to say that the signed-in account's deletion never finished: the app opened again
    /// with what the account has left. Kept across launches and sign-outs until it has been on
    /// screen (`dismissIncompleteDeletionNotice()`), or another account signs in.
    @Published private(set) var showsIncompleteDeletionNotice = false

    var profileScopeIdentifier: String { authState.profileScopeIdentifier }

    /// The signed-in account's address, or nil for a guest and when signed out. Changes when the
    /// address is confirmed or changed.
    @Published private(set) var accountEmail: AccountEmail?

    private let defaults: UserDefaults
    private let authAdapter: any FirebaseAuthAdapting
    private var authStateListener: AuthStateListenerHandle?
    /// The signed-in, non-anonymous Firebase user. An anonymous user is a
    /// catalog identity only and is never stored here.
    private var remoteUser: AuthSessionUser?
    private var isGuestLocalEnabled: Bool
    /// Tail of the serial auth queue. Every operation that can change the
    /// Firebase user runs after the previous one finishes, so a late anonymous
    /// sign-in can never replace a real account.
    private var authOperationTail: Task<Void, Never>?
    /// Queued auth operations that have not finished. Zero means nothing can
    /// interleave with a synchronous auth change on the main actor.
    private var pendingAuthOperationCount = 0
    private let isProtectedDataAvailable: @MainActor () -> Bool
    /// Monotonic, so changing the device clock can't shorten or extend the backoff.
    private let now: @MainActor () -> ContinuousClock.Instant
    /// No anonymous sign-in is attempted before this instant (backoff after a failure).
    private var anonymousSignInBlockedUntil: ContinuousClock.Instant?
    /// The current backoff; zero after a success.
    private var anonymousSignInBackoff: Duration = .zero
    /// Whether this process has seen protected data available. Until then the
    /// real-account marker blocks anonymous sign-in.
    private var hasSeenProtectedData = false
    private var protectedDataObserver: AnyCancellable?
    /// No reset email is requested before this instant. Kept here, not in the reset page, so
    /// closing and reopening it doesn't reset it.
    private var passwordResetBlockedUntil: ContinuousClock.Instant?
    /// True while a reset request is waiting on Firebase, however long it takes.
    private var isPasswordResetInFlight = false

    /// The account that stays on screen while its password or email is being changed or it is being
    /// deleted. Each of these ends every session, this one included, so until it finishes Firebase's
    /// auth events are ignored and `authState` keeps showing this account.
    private var heldAccount: AuthSessionUser? {
        didSet { publishAccountRecords() }
    }
    /// A reset waiting for `retryPasswordReset()`. Holds the new password, in memory only.
    private var unfinishedPasswordReset: PasswordResetAttempt?
    /// A change of email that still has to sign in again, for `finishEmailChange(password:)`.
    private var unfinishedEmailChange: EmailChange?
    /// Goes as soon as its time is over. That is checked at every use as well, because timers stand
    /// still while the app is suspended.
    private var recentPassword: RecentPassword? {
        didSet { schedulePasswordExpiry() }
    }
    private var passwordExpiry: Task<Void, Never>?
    /// An address the server says is confirmed, in case Firebase couldn't be asked afterwards.
    private var knownConfirmedEmail: (uid: String, address: String)?
    private let resetLinks: ResetLinkRecords
    /// Set once a reset has, or may have, saved its new password: the server then ends the held
    /// account's session.
    private var heldSessionMayHaveEnded = false
    /// An account whose session a password reset or a change of email may have ended, until
    /// Firebase says whether it did. Kept across launches.
    private var pendingSessionCheck: AccountRecord? {
        didSet { save(pendingSessionCheck, replacing: oldValue, forKey: Keys.pendingSessionCheck) }
    }
    /// Whether the server confirmed every save behind `pendingSessionCheck`. It ends the
    /// account's sessions before it replies, so a later sign-in needs no check. In memory only:
    /// after a relaunch this isn't known, and the check is kept.
    private var isPendingSaveConfirmed = false
    /// An account whose deletion was asked for on this device, until it finishes, is refused
    /// before anything ran, or another account signs in. Kept across launches and sign-outs.
    private var deletionRequest: AccountRecord? {
        didSet { save(deletionRequest, replacing: oldValue, forKey: Keys.deletionRequest) }
    }
    /// An account whose unfinished deletion was given up, until the person has been told.
    private var abandonedDeletion: AccountRecord? {
        didSet { save(abandonedDeletion, replacing: oldValue, forKey: Keys.abandonedDeletion) }
    }
    /// An account whose document the server no longer has, which may mean it was deleted on
    /// another device. Kept across launches.
    private var missingDocument: AccountRecord? {
        didSet { save(missingDocument, replacing: oldValue, forKey: Keys.missingDocument) }
    }
    /// Whether the account behind `missingDocument` was still there `deletionCheckWindow` after
    /// its document went missing. The app then works as usual again, and keeps checking until
    /// `sessionCheckMargin`.
    private var hasOutlivedDocument = false {
        didSet { publishAccountRecords() }
    }
    /// The last account Firebase said no longer exists.
    private var deletedUID: String?
    /// A deleted account whose data hasn't been removed from this device yet. Kept across
    /// launches, so a removal that was cut short is picked up again.
    private var accountToRemove: EndedAccount? {
        didSet {
            guard accountToRemove != oldValue else { return }
            defaults.set(accountToRemove?.stored, forKey: Keys.accountToRemove)
        }
    }
    /// The last account that stopped being signed in, while the reason may still arrive.
    private var endedAccount: AuthSessionUser?
    /// The account whose session the app's own check found ended for a reason that is final, until
    /// it is signed in again. There is nothing more to ask about it.
    private var explainedEndUID: String?
    /// How many calls to `deleteAccount` are waiting for their turn or running.
    private var deletionCount = 0
    /// The account this app itself is signing out, until its auth event arrives.
    private var signedOutUID: String?
    private let accountEndedSubject = PassthroughSubject<EndedAccount, Never>()
    private let deletionWithdrawnSubject = PassthroughSubject<Void, Never>()
    /// An account that is no longer signed in because it was deleted or Firebase ended its
    /// session, sent after `authState` changes. The same account is sent again, as `.deleted`,
    /// if that answer arrives later.
    var accountEnded: AnyPublisher<EndedAccount, Never> {
        accountEndedSubject.eraseToAnyPublisher()
    }
    /// A deletion that was asked for here changed nothing, or was given up: the account stays.
    var deletionWithdrawn: AnyPublisher<Void, Never> {
        deletionWithdrawnSubject.eraseToAnyPublisher()
    }

    enum SessionCheckNeed: Equatable {
        /// Also while a reset or deletion runs, which does its own check.
        case none
        /// The next activation or returning connection is soon enough.
        case routine
        /// The account may have been deleted, so check at once.
        case urgent
    }

    private let sessionCheckNeedSubject = CurrentValueSubject<SessionCheckNeed, Never>(.none)
    /// Whether `recheckSessionIfNeeded()` has something to do. Sends the current value first,
    /// then each change.
    var sessionCheckNeed: AnyPublisher<SessionCheckNeed, Never> {
        sessionCheckNeedSubject.eraseToAnyPublisher()
    }
    private let pausedSyncUIDSubject = CurrentValueSubject<String?, Never>(nil)
    /// The signed-in account when nothing may be uploaded for it, because it is being deleted or
    /// may be gone. Sends the current value first, then each change.
    var pausedSyncUID: AnyPublisher<String?, Never> {
        pausedSyncUIDSubject.eraseToAnyPublisher()
    }
    /// How long a session check waits for Firebase.
    private let sessionCheckTimeout: Duration
    /// How long a deletion, or a request about the email, waits for the token it starts with.
    private let tokenTimeout: Duration
    /// Wall-clock time, which unlike `now` still means something after a relaunch.
    private let date: @MainActor () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void
    private let emailChangesToEndSubject = CurrentValueSubject<String?, Never>(nil)
    /// The signed-in account while `endEmailChanges(using:)` has something to do for it. Sends the
    /// current value first, then each change, and the same account again after a new sign-in.
    var emailChangesToEnd: AnyPublisher<String?, Never> {
        emailChangesToEndSubject.eraseToAnyPublisher()
    }
    private let accountSessionRestoredSubject = PassthroughSubject<String, Never>()
    /// The uid of an account that a reset or a change of email signed in again while it stayed on
    /// screen. Firestore may have closed its listeners in between, so they need reattaching.
    var accountSessionRestored: AnyPublisher<String, Never> {
        accountSessionRestoredSubject.eraseToAnyPublisher()
    }

    static let initialAnonymousSignInBackoff: Duration = .seconds(60)
    static let maxAnonymousSignInBackoff: Duration = .seconds(300)
    /// How long after a save a session has to pass its check to count as still open. The save
    /// can run for 45 seconds on the server, and the SDK can answer a check with a refresh that
    /// started up to 60 seconds before it. The rest is slack. A save that reaches Firebase after
    /// the server gave up on it isn't covered.
    static let sessionCheckMargin: TimeInterval = 150
    /// How long after the last attempt an unfinished deletion is given up, if the account is still
    /// there. The server refuses writes for the account that long.
    static let deletionRequestLifetime: TimeInterval = 2 * 60 * 60
    /// How long after its document went missing an account has to pass its check to count as
    /// still there. A little less than `SessionCheckScheduler.urgentDelays` add up to.
    static let deletionCheckWindow: TimeInterval = 25

    private enum Keys {
        static let guestLocalEnabled = "session.guestLocal.enabled"
        /// Set while a real (non-anonymous) account is believed to be signed in on this
        /// install. Not a secret. It blocks anonymous sign-in only until this process
        /// first sees protected data available: before first unlock Firebase can't read
        /// the keychain and reports no user even though a real account is stored.
        static let realAccountSignedIn = "session.realAccount.signedIn"
        static let pendingSessionCheck = "session.pendingCheck"
        static let deletionRequest = "session.deletionRequested"
        static let abandonedDeletion = "session.deletionAbandoned"
        static let missingDocument = "session.missingDocument"
        static let accountToRemove = "session.accountToRemove"
        static let accountDeletedNotice = "session.accountDeletedNotice"
    }

    /// Something about one account that has to survive a relaunch.
    private struct AccountRecord: Equatable {
        let uid: String
        /// When it happened. For a password reset, the latest moment the save may have been on
        /// its way to the server.
        let savedAt: Date
        /// For a session check: whether the account may have got a new address meanwhile.
        let mayHaveNewEmail: Bool

        init(uid: String, savedAt: Date, mayHaveNewEmail: Bool = false) {
            self.uid = uid
            self.savedAt = savedAt
            self.mayHaveNewEmail = mayHaveNewEmail
        }

        init?(stored: [String: Any]?) {
            guard let uid = stored?["uid"] as? String, let savedAt = stored?["savedAt"] as? Date else { return nil }
            self.init(uid: uid, savedAt: savedAt, mayHaveNewEmail: stored?["mayHaveNewEmail"] as? Bool == true)
        }

        var stored: [String: Any] {
            var fields: [String: Any] = ["uid": uid, "savedAt": savedAt]
            if mayHaveNewEmail { fields["mayHaveNewEmail"] = true }
            return fields
        }
    }

    init(
        defaults: UserDefaults = .standard,
        authAdapter: (any FirebaseAuthAdapting)? = nil,
        isProtectedDataAvailable: @escaping @MainActor () -> Bool = SessionManager.deviceProtectedDataAvailable,
        now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now },
        date: @escaping @MainActor () -> Date = { Date() },
        sessionCheckTimeout: Duration = .seconds(5),
        deletionTokenTimeout: Duration = .seconds(20),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.defaults = defaults
        self.date = date
        self.sleep = sleep
        resetLinks = ResetLinkRecords(defaults: defaults, date: date)
        self.sessionCheckTimeout = sessionCheckTimeout
        tokenTimeout = deletionTokenTimeout
        self.isProtectedDataAvailable = isProtectedDataAvailable
        self.now = now
        if let authAdapter {
            self.authAdapter = authAdapter
        } else if AppConfiguration.isRunningInPreviewHost || AppConfiguration.isRunningUnderXCTest {
            self.authAdapter = DisabledFirebaseAuthAdapter()
        } else {
            self.authAdapter = FirebaseAuthAdapter()
        }
        self.isGuestLocalEnabled = defaults.bool(forKey: Keys.guestLocalEnabled)
        self.authState = isGuestLocalEnabled ? .guestLocal : .signedOut
        if authState == .signedOut, defaults.bool(forKey: Keys.accountDeletedNotice) {
            showsAccountDeletedNotice = true
        }
        loadAccountRecords()
        attachAuthListener()
        noteProtectedDataAvailability()
#if canImport(UIKit)
        protectedDataObserver = NotificationCenter.default
            .publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.noteProtectedDataAvailability()
                    // While the device was locked, the data couldn't be removed.
                    self?.resumeRemovingDeletedAccountData()
                }
            }
#endif
    }

    /// Call when protected data may have become available (launch, scene active,
    /// `protectedDataDidBecomeAvailable`). The first time this process sees it
    /// available, a real-account marker with no Firebase user is cleared: Firebase
    /// has had its chance to load a stored account by then (`currentUser` reads
    /// wait for its queued keychain reload), so the account isn't on this device,
    /// for example after a device migration.
    func noteProtectedDataAvailability() {
        guard !hasSeenProtectedData, isProtectedDataAvailable() else { return }
        hasSeenProtectedData = true
        // Saved settings can't be read before the first unlock either.
        loadAccountRecords()
        resetLinks.removeExpired()
        publishEmailChangesToEnd()
        if authAdapter.currentUser() == nil {
            forgetRealAccount()
        }
        // Read only now, and the data couldn't be removed before either.
        resumeRemovingDeletedAccountData()
    }

    func enterGuestLocal() {
        isGuestLocalEnabled = true
        defaults.set(true, forKey: Keys.guestLocalEnabled)
        authState = .guestLocal
    }

    func continueAsGuest() {
        enterGuestLocal()
    }

    /// Leaves guest mode. Any anonymous Firebase session is kept: it is the
    /// install's catalog identity, not an account.
    func exitGuestLocal() {
        isGuestLocalEnabled = false
        defaults.set(false, forKey: Keys.guestLocalEnabled)
        updateAuthStateFromSources()
    }

    /// Makes sure Firebase has a user to issue catalog ID tokens for. Signs in
    /// anonymously only if there is no current user when this operation's turn
    /// comes in the serial auth queue. Never changes `authState` or the guest
    /// flag. Errors from the adapter are rethrown unmapped so callers can tell
    /// offline from unavailable.
    ///
    /// Does nothing (no error) while a real account is marked as signed in and
    /// this process hasn't yet seen protected data available, or while backing
    /// off after a failed anonymous sign-in.
    ///
    /// - Important: Call this only while protected data is available
    ///   (`UIApplication.shared.isProtectedDataAvailable`). Before first unlock
    ///   Firebase can report no user even though a real account is persisted
    ///   in the keychain; an anonymous sign-in then would replace that account.
    func ensureCatalogIdentity() async throws {
        try await performSerializedAuthOperation { [self] in
            noteProtectedDataAvailability()
            guard heldAccount == nil, authAdapter.currentUser() == nil, !isRealAccountMarked else {
                return
            }
            try await signInAnonymouslyWithBackoff()
        }
    }

    /// The current Firebase user, real or anonymous, whose ID token catalog requests carry.
    func catalogIdentityUser() -> AuthSessionUser? {
        authAdapter.currentUser()
    }

    /// The current Firebase user's ID token, or nil when there is no user. Adapter errors
    /// are rethrown unmapped (see `CatalogCredentialFailure`).
    func catalogIDToken(forceRefresh: Bool) async throws -> String? {
        try await idToken(forceRefresh: forceRefresh)
    }

    /// Every token request goes through here, so an answer that the account no longer exists is
    /// noticed whoever asked, and however late it arrives.
    private func idToken(forceRefresh: Bool) async throws -> String? {
        try await noticingDeletion { try await authAdapter.idToken(forceRefresh: forceRefresh) }
    }

    private func noticingDeletion<Value>(_ request: () async throws -> Value) async throws -> Value {
        let user = authAdapter.currentUser()
        do {
            return try await request()
        } catch {
            if let user, !user.isAnonymous, CatalogCredentialFailure.isDeletedUser(error) {
                noteDeleted(user)
            }
            throw error
        }
    }

    /// Firebase, or the deletion itself, says the account no longer exists.
    private func noteDeleted(_ account: AuthSessionUser) {
        let isBeingDeletedHere = deletionCount > 0 && heldAccount?.uid == account.uid
        let wasNoted = accountToRemove?.uid == account.uid && accountToRemove?.wasRequestedHere == true
        deletedUID = account.uid
        var ended = EndedAccount(account, reason: .deleted)
        ended.wasRequestedHere = isBeingDeletedHere || deletionRequest?.uid == account.uid || wasNoted
        accountToRemove = ended
        resetLinks.accountWasDeleted(uid: account.uid, email: account.email)
        publishEmailChangesToEnd()
        // Firebase can sign the account out before its answer gets here.
        if let endedAccount, endedAccount.uid == account.uid { accountWasDeleted(endedAccount) }
    }

    /// Replaces an anonymous catalog identity that Firebase no longer accepts (anonymous
    /// accounts are cleaned up server-side after 30 days) with a new anonymous user.
    ///
    /// Runs in the serial auth queue. Does nothing unless the current user is still the
    /// anonymous user `uid` when its turn comes, so it never signs out or replaces a real
    /// account. Never changes `authState` or the guest flag. Adapter errors are rethrown
    /// unmapped.
    ///
    /// - Important: Like `ensureCatalogIdentity()`, call this only while protected data is
    ///   available.
    func replaceStaleAnonymousIdentity(uid: String) async throws {
        try await performSerializedAuthOperation { [self] in
            guard let current = authAdapter.currentUser(), current.isAnonymous, current.uid == uid,
                  !isAnonymousSignInBackingOff
            else {
                return
            }
            try authAdapter.signOut()
            try await signInAnonymouslyWithBackoff()
        }
    }

    private var isRealAccountMarked: Bool {
        defaults.bool(forKey: Keys.realAccountSignedIn)
    }

    private func setRealAccountMarker(_ value: Bool) {
        defaults.set(value, forKey: Keys.realAccountSignedIn)
    }

    /// The account is no longer signed in on this device. A check is kept only while the server
    /// may still be saving a password or an email, which would end a new session of the same
    /// account too.
    private func forgetRealAccount() {
        setRealAccountMarker(false)
        if !mayStillBeSaving { pendingSessionCheck = nil }
    }

    private var mayStillBeSaving: Bool {
        guard let pendingSessionCheck, !isPendingSaveConfirmed else { return false }
        return date() < pendingSessionCheck.savedAt.addingTimeInterval(Self.sessionCheckMargin)
    }

    private var isAnonymousSignInBackingOff: Bool {
        guard let anonymousSignInBlockedUntil else { return false }
        return now() < anonymousSignInBlockedUntil
    }

    /// Signs in anonymously unless backing off. A failure that isn't offline blocks further
    /// attempts for 60 s, doubling up to 5 min; a success resets the backoff.
    private func signInAnonymouslyWithBackoff() async throws {
        guard !isAnonymousSignInBackingOff else { return }
        do {
            try await authAdapter.signInAnonymously()
            anonymousSignInBackoff = .zero
            anonymousSignInBlockedUntil = nil
        } catch {
            if !(error is CancellationError), !CatalogCredentialFailure.isOffline(error) {
                anonymousSignInBackoff = anonymousSignInBackoff == .zero
                    ? Self.initialAnonymousSignInBackoff
                    : min(anonymousSignInBackoff * 2, Self.maxAnonymousSignInBackoff)
                anonymousSignInBlockedUntil = now() + anonymousSignInBackoff
            }
            throw error
        }
    }

    /// Signs in with email. Waits for any pending anonymous sign-in, then
    /// replaces the anonymous user if there is one (no account linking).
    func signIn(email: String, password: String) async throws {
        let normalizedEmail = try validateEmail(email)
        guard !password.isEmpty else { throw AuthError.missingPassword }

        try await performSerializedAuthOperation { [self] in
            endPasswordReset()
            recentPassword = nil
            clearGuestLocalFlag()
            let startedAt = now()
            do {
                try await authAdapter.signIn(email: normalizedEmail, password: password)
            } catch {
                throw mapAuthError(error)
            }
            dropSessionCheckAfterSignIn()
            markRealAccountIfCurrent()
            keepPassword(password, signedInAt: startedAt)
            noteSignIn(email: normalizedEmail)
        }
    }

    /// Creates an email account. Waits for any pending anonymous sign-in, then
    /// replaces the anonymous user if there is one (no account linking).
    func signUp(email: String, password: String) async throws {
        let normalizedEmail = try validateEmail(email)
        guard password.count >= Self.minimumNewPasswordLength else { throw AuthError.passwordTooShort }

        try await performSerializedAuthOperation { [self] in
            endPasswordReset()
            recentPassword = nil
            clearGuestLocalFlag()
            let startedAt = now()
            do {
                try await authAdapter.signUp(email: normalizedEmail, password: password)
            } catch {
                throw mapAuthError(error)
            }
            pendingSessionCheck = nil
            markRealAccountIfCurrent()
            keepPassword(password, signedInAt: startedAt)
        }
    }

    /// Time left before another reset email can be requested, or nil when one can be.
    var passwordResetCooldownRemaining: Duration? {
        if isPasswordResetInFlight { return Self.passwordResetCooldown }
        guard let passwordResetBlockedUntil else { return nil }
        let remaining = passwordResetBlockedUntil - now()
        return remaining > .zero ? remaining : nil
    }

    /// Asks Firebase to email a password reset link.
    ///
    /// Returns normally whenever the request reached Firebase, including when no account
    /// uses the address, so callers show `passwordResetSentMessage` either way. Throws
    /// `.invalidEmail` for a malformed address (Firebase isn't called), `.network` when
    /// offline, `.backendUnavailable` when the request couldn't be made, and `.resetCooldown`
    /// while a request is in flight or within `passwordResetCooldown` of the last one.
    ///
    /// Doesn't change the signed-in user, guest mode or `authState`, so it doesn't wait in
    /// the auth queue.
    func sendPasswordReset(email: String) async throws {
        let normalizedEmail = try validateEmail(email)
        guard passwordResetCooldownRemaining == nil else { throw AuthError.resetCooldown }
        isPasswordResetInFlight = true
        defer { isPasswordResetInFlight = false }
        // Whatever the answer, because the email can be on its way without one.
        resetLinks.linkWasRequested(for: normalizedEmail)
        do {
            try await authAdapter.sendPasswordReset(email: normalizedEmail)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            switch mapAuthError(error) {
            case .network:
                throw AuthError.network
            case .invalidEmail:
                throw AuthError.invalidEmail
            case .backendUnavailable:
                throw AuthError.backendUnavailable
            default:
                break
            }
        }
        passwordResetBlockedUntil = now() + Self.passwordResetCooldown
    }

    // MARK: - Password reset by code

    /// The signed-in account's ID token for `PasswordResetRecipient.signedInAccount`, or nil when
    /// signed out or a guest: an anonymous catalog identity never counts. Adapter errors are
    /// rethrown unmapped.
    func accountIDToken() async throws -> String? {
        guard case .signedIn = authState, let current = authAdapter.currentUser(), !current.isAnonymous else {
            return nil
        }
        return try await idToken(forceRefresh: false)
    }

    /// Whether `retryPasswordReset()` has something to retry.
    var canRetryPasswordReset: Bool { unfinishedPasswordReset != nil }

    /// Saves the new password and signs in with it, as one step in the serial auth queue.
    ///
    /// For a signed-in account `authState` doesn't change along the way, even though the server
    /// ends the account's sessions. Signed out or in guest mode, it changes once, when the
    /// sign-in succeeds; a guest stays a guest until then.
    ///
    /// Throws `PasswordResetError` when the device is offline or the service refused, and this
    /// password was not saved. If an earlier save may have gone through, a signed-in account
    /// stays on screen after that too, until `abandonPasswordReset()` or another reset.
    /// Otherwise returns how it ended. After `.signInFailed` or `.offline`, call
    /// `retryPasswordReset()` or, when the person leaves, `abandonPasswordReset()`. Until one of
    /// them ends it, the new password stays in memory and a signed-in account stays on screen.
    ///
    /// Runs to the end even if the calling task is cancelled.
    func finishPasswordReset(
        _ submission: PasswordResetSubmission,
        using service: any PasswordResetServing
    ) async throws -> PasswordResetResult {
        guard let email = try? validateEmail(submission.email) else { throw PasswordResetError.invalidEmail }
        guard submission.newPassword.count >= Self.minimumNewPasswordLength else { throw PasswordResetError.weakPassword }

        return try await performSerializedAuthOperation { [self] in
            unfinishedPasswordReset = nil
            recentPassword = nil
            if unfinishedEmailChange != nil {
                // The reset takes over the held account, whose session has ended.
                unfinishedEmailChange = nil
                heldSessionMayHaveEnded = true
            }
            if heldAccount == nil { heldAccount = remoteUser }
            if heldAccount != nil {
                do {
                    try await confirmAccountIsReachable()
                } catch {
                    stopRefusedPasswordReset()
                    throw error
                }
            }
            return try await runPasswordReset(
                PasswordResetAttempt(submission: submission, email: email, service: service, stage: .notSaved)
            )
        }
    }

    /// Picks up a reset that ended in `.signInFailed`, with the password already entered.
    /// Returns the same as `finishPasswordReset`. Throws when the service refused; if an earlier
    /// reply was lost, the password may have been changed by then, and a signed-in account stays
    /// on screen until `abandonPasswordReset()` or another `finishPasswordReset`.
    func retryPasswordReset() async throws -> PasswordResetResult {
        try await performSerializedAuthOperation { [self] in
            guard let attempt = unfinishedPasswordReset else { throw PasswordResetError.startAgain }
            return try await runPasswordReset(attempt)
        }
    }

    /// Ends a reset the person left, forgets the new password and shows whatever account
    /// Firebase really has. Waits for a step already running. Does nothing when no reset is open.
    ///
    /// If the new password was saved, or may have been, the account's session is checked first,
    /// so one the server ended is signed out now and not when the token next expires. Without a
    /// final answer the account stays, and `sessionCheckNeed` asks for another check.
    func abandonPasswordReset() async {
        try? await performSerializedAuthOperation { [self] in
            // A change of email that waits for the password holds the account, not a reset.
            guard unfinishedEmailChange == nil else { return }
            unfinishedPasswordReset = nil
            if heldSessionMayHaveEnded { await runPendingSessionCheck() }
            endPasswordReset()
        }
    }

    private struct PasswordResetAttempt {
        enum Stage {
            /// The new password hasn't been saved.
            case notSaved
            /// The reply was lost, so the new password may or may not have been saved.
            case unconfirmed
            case saved
        }

        let submission: PasswordResetSubmission
        let email: String
        let service: any PasswordResetServing
        var stage: Stage
        /// The save got no reply because the device was offline.
        var wentOffline = false
        /// Whether any save of this password got no reply, even if a later one did.
        var hasUnansweredSave = false
        /// The latest moment a save may have been on its way to the server.
        var savedAt: Date?
    }

    /// Stops before anything changes when the connection is down. A session that already ended
    /// doesn't stop the reset: signing in with the new password replaces it.
    private func confirmAccountIsReachable() async throws {
        do {
            _ = try await idToken(forceRefresh: true)
        } catch where CatalogCredentialFailure.isStaleUser(error) {
            return
        } catch {
            throw CatalogCredentialFailure.isOffline(error) ? PasswordResetError.offline : .network
        }
    }

    private func runPasswordReset(_ start: PasswordResetAttempt) async throws -> PasswordResetResult {
        var attempt = start
        if attempt.stage == .unconfirmed {
            guard let error = await signInAfterReset(attempt) else { return completePasswordReset(attempt) }
            guard error == .credentialsMismatch else { return keepForRetry(attempt, reason: error) }
            // The new password still doesn't work, so save it again. That alone doesn't show it
            // was never saved: the server may only just be finishing.
        }

        if attempt.stage != .saved {
            let earlierCheck = pendingSessionCheck
            let wasEarlierSaveConfirmed = earlierCheck == nil || isPendingSaveConfirmed
            // Before sending, so the check survives the app being closed during the save.
            noteSessionMayEnd()
            do {
                try await attempt.service.complete(
                    challengeID: attempt.submission.challengeID,
                    ticket: attempt.submission.ticket,
                    newPassword: attempt.submission.newPassword
                )
                noteSessionMayEnd()
                isPendingSaveConfirmed = wasEarlierSaveConfirmed && !attempt.hasUnansweredSave
                attempt.savedAt = date()
                attempt.stage = .saved
                attempt.wentOffline = false
                heldSessionMayHaveEnded = true
            } catch {
                let failure = error as? PasswordResetError ?? .network
                if !failure.leavesOutcomeUnknown {
                    pendingSessionCheck = earlierCheck
                    isPendingSaveConfirmed = wasEarlierSaveConfirmed
                    if attempt.stage == .unconfirmed, case .rateLimited = failure {
                        return keepForRetry(attempt, reason: .tooManyRequests)
                    }
                    stopRefusedPasswordReset()
                    throw failure
                }
                noteSessionMayEnd()
                attempt.hasUnansweredSave = true
                attempt.savedAt = date()
                attempt.stage = .unconfirmed
                attempt.wentOffline = failure == .offline
                heldSessionMayHaveEnded = true
            }
        }

        guard let error = await signInAfterReset(attempt) else { return completePasswordReset(attempt) }
        return keepForRetry(attempt, reason: error)
    }

    /// Nil when the sign-in worked.
    private func signInAfterReset(_ attempt: PasswordResetAttempt) async -> AuthError? {
        do {
            try await authAdapter.signIn(email: attempt.email, password: attempt.submission.newPassword)
            return nil
        } catch {
            return mapAuthError(error)
        }
    }

    private func keepForRetry(_ attempt: PasswordResetAttempt, reason: AuthError) -> PasswordResetResult {
        unfinishedPasswordReset = attempt
        if attempt.wentOffline, reason == .network { return .offline }
        return .signInFailed(passwordChanged: attempt.stage == .saved, reason: reason)
    }

    private func completePasswordReset(_ attempt: PasswordResetAttempt) -> PasswordResetResult {
        let previous = heldAccount
        if attempt.hasUnansweredSave, let savedAt = attempt.savedAt, let current = authAdapter.currentUser() {
            // The server may still be saving, and would end this new session too. Recorded here
            // because a reset started while signed out had no account to record until now.
            pendingSessionCheck = sessionCheck(of: current.uid, savedAt: savedAt)
            isPendingSaveConfirmed = false
        } else {
            dropSessionCheckAfterSignIn()
        }
        endPasswordReset()
        markRealAccountIfCurrent()
        noteSignIn(email: attempt.email)
        guard let previous else {
            handleRemoteAuthStateChange(authAdapter.currentUser())
            return .signedIn
        }
        guard remoteUser?.uid == previous.uid else { return .signedInToAnotherAccount }
        accountSessionRestoredSubject.send(previous.uid)
        return .signedIn
    }

    /// Forgets the new password of a reset that was refused or never sent. If an earlier save
    /// may have gone through, the account stays held until the person leaves, which checks its
    /// session, or resets again.
    private func stopRefusedPasswordReset() {
        unfinishedPasswordReset = nil
        if !heldSessionMayHaveEnded { endPasswordReset() }
    }

    /// Forgets the new password, stops holding the account and applies Firebase's real user.
    private func endPasswordReset() {
        unfinishedPasswordReset = nil
        heldSessionMayHaveEnded = false
        releaseHeldAccount()
    }

    /// Stops holding the account and applies Firebase's real user.
    private func releaseHeldAccount() {
        guard heldAccount != nil else { return }
        unfinishedEmailChange = nil
        heldAccount = nil
        let current = authAdapter.currentUser()
        if current == nil || current?.isAnonymous == true {
            forgetRealAccount()
        }
        handleRemoteAuthStateChange(current)
    }

    // MARK: - Confirming and changing the email

    /// Sends a code to the account's own address, or to the new one it should get.
    ///
    /// Throws `EmailConfirmationError`: `.signInAgain`, without asking the server, when
    /// `needsPassword(for: .sendCode)`. Throws `CancellationError` when its task is cancelled; the
    /// code can be on its way then. A new address is sent in lower case, with an international
    /// domain in its ASCII form.
    func sendEmailCode(
        for purpose: EmailCodePurpose, using service: any EmailConfirming
    ) async throws -> EmailCodeSending {
        guard case let .change(typed) = purpose else {
            return try await requestEmailCode(for: purpose, replacing: nil, using: service)
        }
        guard let address = Self.newAddress(typed) else { throw EmailConfirmationError.invalidEmail }
        guard !needsPassword(for: .sendCode) else { throw EmailConfirmationError.signInAgain }
        return try await requestEmailCode(for: .change(to: address), replacing: nil, using: service)
    }

    /// Sends a new code for the same request. The earlier code stops working. Throws the same as
    /// `sendEmailCode`.
    func resendEmailCode(
        for challenge: EmailChallenge, using service: any EmailConfirming
    ) async throws -> EmailCodeSending {
        try await requestEmailCode(for: challenge.purpose, replacing: challenge.id, using: service)
    }

    private func requestEmailCode(
        for purpose: EmailCodePurpose, replacing challengeID: String?, using service: any EmailConfirming
    ) async throws -> EmailCodeSending {
        let (uid, token) = try await tokenForEmailRequest()
        let sending: EmailCodeSending
        do {
            sending = try await service.sendCode(for: purpose, replacing: challengeID, idToken: token)
        } catch {
            switch error as? EmailConfirmationError {
            case .signInAgain where recentPassword?.uid == uid: recentPassword = nil
            // If the session has ended, this signs the account out.
            case .unauthorized:
                if await reloadAccount(uid) == .unknown { noteUnexplainedRefusal(uid: uid) }
            default: break
            }
            throw error
        }
        guard remoteUser?.uid == uid else { throw EmailConfirmationError.unauthorized }
        switch sending {
        case .alreadyConfirmed:
            guard await reloadAccount(uid) != .gone else { throw EmailConfirmationError.unauthorized }
            if let address = remoteUser?.email { noteConfirmed(address, uid: uid) }
        case let .sent(challenge) where purpose != .confirm:
            forgetExpiredPassword()
            recentPassword?.keep(untilCodeExpires: now() + .seconds(challenge.expiresIn))
        case .sent:
            break
        }
        return sending
    }

    /// Checks a code, then confirms or changes the address.
    ///
    /// Throws `EmailConfirmationError` when nothing changed and the account is signed in as before.
    /// For a change that includes `.signInAgain`, before the code is sent, when
    /// `needsPassword(for: .checkCode)`.
    ///
    /// A change ends the account's sessions, so it is one step in the serial auth queue that ends
    /// with a new sign-in. `authState` keeps the account all along and gets the new address at the
    /// end. After `.signInNeeded`, call `finishEmailChange(password:)` or, when the person leaves,
    /// `abandonEmailChange()`; until then the account stays on screen, and another change only
    /// returns `.signInNeeded(nil)`.
    ///
    /// Runs to the end even if the calling task is cancelled.
    func confirmEmail(
        code: String, for challenge: EmailChallenge, using service: any EmailConfirming
    ) async throws -> EmailConfirmationResult {
        switch challenge.purpose {
        case .confirm:
            try await Task { try await confirmAddress(code: code, for: challenge, using: service) }.value
        case let .change(address):
            try await performSerializedAuthOperation { [self] in
                try await changeAddress(to: address, code: code, for: challenge, using: service)
            }
        }
    }

    private func confirmAddress(
        code: String, for challenge: EmailChallenge, using service: any EmailConfirming
    ) async throws -> EmailConfirmationResult {
        let (uid, token) = try await tokenForEmailRequest()
        let failure: EmailConfirmationError
        do {
            let address = try await service.confirm(code, for: challenge, idToken: token)
            guard await reloadAccount(uid) != .gone else { throw EmailConfirmationError.unauthorized }
            noteConfirmed(address, uid: uid)
            return .confirmed
        } catch {
            failure = error as? EmailConfirmationError ?? .network
        }
        switch failure {
        case .offline, .network, .invalidResponse, .unavailable, .unauthorized, .expired, .startAgain: break
        default: throw failure
        }
        // This or an earlier try may have worked although its answer got lost.
        switch await reloadAccount(uid) {
        case .confirmed:
            return .confirmed
        case .unknown where failure == .expired || failure == .startAgain:
            // Nobody can say yet whether the code is over or did its work.
            throw EmailConfirmationError.network
        case .unknown:
            if failure == .unauthorized { noteUnexplainedRefusal(uid: uid) }
            throw failure
        case .unconfirmed, .gone:
            throw failure
        }
    }

    /// A change that ended the account's sessions, or may have, while it signs in again.
    private struct EmailChange {
        /// The addresses that may work, the new one first.
        let addresses: [String]
        let newAddress: String
        /// What to say if the account still has the old address.
        let stop: EmailChangeStop
    }

    /// Runs inside the auth queue.
    private func changeAddress(
        to newAddress: String, code: String, for challenge: EmailChallenge, using service: any EmailConfirming
    ) async throws -> EmailConfirmationResult {
        // An earlier change has to be finished or abandoned first.
        guard unfinishedEmailChange == nil else { return .signInNeeded(nil) }
        endPasswordReset()
        guard let account = remoteUser, let oldAddress = account.email,
              authAdapter.currentUser()?.uid == account.uid else { throw EmailConfirmationError.unauthorized }
        guard !needsPassword(for: .checkCode) else { throw EmailConfirmationError.signInAgain }
        heldAccount = account
        let unclear = EmailChange(addresses: [newAddress, oldAddress], newAddress: newAddress, stop: .unclear)

        // Stops here, with nothing sent, when the connection is down.
        let token: String
        do {
            token = try await accountToken(forceRefresh: true)
        } catch .sessionEnded {
            try stopIfDeleted(account)
            // An earlier try may have worked although its answer got lost.
            return await signInAgain(after: unclear)
        } catch {
            releaseHeldAccount()
            throw error == .offline ? EmailConfirmationError.offline : .network
        }

        let earlierCheck = pendingSessionCheck
        let wasEarlierSaveConfirmed = earlierCheck == nil || isPendingSaveConfirmed
        // Before sending, so the check survives the app being closed meanwhile.
        noteSessionMayEnd(mayHaveNewEmail: true)
        do {
            let address = try await service.confirm(code, for: challenge, idToken: token)
            isPendingSaveConfirmed = wasEarlierSaveConfirmed
            return await signInAgain(after: EmailChange(addresses: [address], newAddress: address, stop: .unclear))
        } catch {
            let failure = error as? EmailConfirmationError ?? .network
            switch failure {
            case .changeStopped(.unclear), .offline, .network, .invalidResponse:
                // The server may still be at it, so the check counts from now.
                noteSessionMayEnd(mayHaveNewEmail: true)
                return await signInAgain(after: unclear)
            case let .changeStopped(stop):
                isPendingSaveConfirmed = wasEarlierSaveConfirmed
                return await signInAgain(after: EmailChange(addresses: [oldAddress], newAddress: newAddress, stop: stop))
            case .unauthorized, .expired, .startAgain:
                // Also the answers to a code that did its work earlier. The session is over then.
                switch await verifyCurrentSession() {
                case .ended:
                    try stopIfDeleted(account)
                    return await signInAgain(after: unclear)
                case .unknown:
                    // The check stays, to ask again later.
                    releaseHeldAccount()
                    throw failure
                case .open:
                    break
                }
            default:
                break
            }
            pendingSessionCheck = earlierCheck
            isPendingSaveConfirmed = wasEarlierSaveConfirmed
            releaseHeldAccount()
            throw failure
        }
    }

    /// No password signs in to an account that is gone.
    private func stopIfDeleted(_ account: AuthSessionUser) throws {
        guard deletedUID == account.uid else { return }
        releaseHeldAccount()
        throw EmailConfirmationError.unauthorized
    }

    /// Whether a change of email waits for `finishEmailChange(password:)` or `abandonEmailChange()`.
    var isEmailChangeWaitingForPassword: Bool { unfinishedEmailChange != nil }

    /// Goes on after `.signInNeeded`, with the password the person typed. Returns the same as
    /// `confirmEmail`: `.signInNeeded(.credentialsMismatch)` when it's the wrong one. Throws
    /// `AuthError.missingPassword`, or `EmailConfirmationError.startAgain` with nothing to go on with.
    func finishEmailChange(password: String) async throws -> EmailConfirmationResult {
        guard !password.isEmpty else { throw AuthError.missingPassword }
        return try await performSerializedAuthOperation { [self] in
            guard let change = unfinishedEmailChange else { throw EmailConfirmationError.startAgain }
            return await signIn(after: change, password: password)
        }
    }

    /// Ends a change of email the person left at `.signInNeeded`, and shows whatever account
    /// Firebase really has: usually none. Waits for a step already running. Does nothing when no
    /// change is open.
    func abandonEmailChange() async {
        try? await performSerializedAuthOperation { [self] in
            guard unfinishedEmailChange != nil else { return }
            await runPendingSessionCheck()
            releaseHeldAccount()
        }
    }

    /// Uses up the kept password.
    private func signInAgain(after change: EmailChange) async -> EmailConfirmationResult {
        let password = heldAccount.flatMap { recentPassword?.value(for: $0.uid, at: now()) }
        recentPassword = nil
        guard let password else {
            unfinishedEmailChange = change
            return .signInNeeded(nil)
        }
        return await signIn(after: change, password: password)
    }

    private func signIn(after change: EmailChange, password: String) async -> EmailConfirmationResult {
        var reason = AuthError.credentialsMismatch
        for address in change.addresses {
            do {
                try await authAdapter.signIn(email: address, password: password)
            } catch {
                reason = mapAuthError(error)
                if reason == .credentialsMismatch || reason == .invalidEmail { continue }
                break
            }
            guard let account = heldAccount, authAdapter.currentUser()?.uid == account.uid else {
                // Another account that has the same password, not the one being changed.
                try? authAdapter.signOut()
                reason = .credentialsMismatch
                continue
            }
            let isChanged = address == change.newAddress
            // The sessions end before the address changes, so nothing is left that could end this one.
            if isChanged { isPendingSaveConfirmed = true }
            dropSessionCheckAfterSignIn()
            releaseHeldAccount()
            noteSignIn(email: address)
            accountSessionRestoredSubject.send(account.uid)
            return isChanged ? .changed : .notChanged(change.stop)
        }
        unfinishedEmailChange = change
        return .signInNeeded(reason)
    }

    /// Asks Firebase for the account's address and whether it's confirmed, which can have changed on
    /// another device, and updates `accountEmail`. Call it when a screen about the email opens.
    /// Without an answer nothing changes. Does nothing for a guest or while a reset, a change or a
    /// deletion holds the account. Signs the account out if Firebase says its session has ended.
    func refreshAccountEmail() async {
        guard heldAccount == nil, let uid = remoteUser?.uid else { return }
        await reloadAccount(uid)
    }

    enum EmailChangeStep {
        case sendCode, checkCode
    }

    /// Whether the person has to enter their password, for `signInAgain(password:)`, before this
    /// step of a change of email. Not in the first minutes after signing up or in, nor for the code
    /// of a change that started then.
    func needsPassword(for step: EmailChangeStep) -> Bool {
        forgetExpiredPassword()
        guard let recentPassword, recentPassword.uid == remoteUser?.uid else { return true }
        return step == .sendCode && !recentPassword.canStartChange(at: now())
    }

    /// Signs the account in once more with the password the person typed, so that a change of email
    /// can start or go on. Nothing on screen changes. Throws `AuthError`, and the account stays
    /// signed in as before.
    func signInAgain(password: String) async throws {
        guard !password.isEmpty else { throw AuthError.missingPassword }
        try await performSerializedAuthOperation { [self] in
            guard heldAccount == nil, let account = remoteUser, let address = account.email else { throw AuthError.unknown }
            heldAccount = account
            defer { releaseHeldAccount() }
            let startedAt = now()
            do {
                try await authAdapter.signIn(email: address, password: password)
            } catch {
                throw mapAuthError(error)
            }
            guard authAdapter.currentUser()?.uid == account.uid else {
                // Another account has the address now, so this one's session is over.
                try? authAdapter.signOut()
                throw AuthError.credentialsMismatch
            }
            dropSessionCheckAfterSignIn()
            keepPassword(password, signedInAt: startedAt)
            noteSignIn(email: address)
        }
    }

    /// Call when the app becomes active: time went on while it was suspended.
    func forgetExpiredPassword() {
        if recentPassword?.isOver(at: now()) == true { recentPassword = nil }
    }

    private func keepPassword(_ password: String, signedInAt: ContinuousClock.Instant) {
        guard let current = authAdapter.currentUser(), !current.isAnonymous else { return }
        recentPassword = RecentPassword(password, uid: current.uid, signedInAt: signedInAt)
    }

    private func schedulePasswordExpiry() {
        passwordExpiry?.cancel()
        passwordExpiry = nil
        guard let recentPassword else { return }
        let left = recentPassword.deadline - now()
        passwordExpiry = Task { [weak self, sleep] in
            do { try await sleep(left) } catch { return }
            self?.forgetExpiredPassword()
        }
    }

    /// The address as the server writes it. Nil if it isn't one.
    private static func newAddress(_ typed: String) -> String? {
        let email = SignUpRules.normalizedEmail(typed).lowercased()
        guard let domain = SignUpRules.emailDomain(email), let name = EmailDomainChecker.asciiName(domain) else { return nil }
        return email.dropLast(domain.count) + name
    }

    private func tokenForEmailRequest() async throws -> (uid: String, token: String) {
        guard heldAccount == nil, let account = remoteUser, authAdapter.currentUser()?.uid == account.uid else {
            throw EmailConfirmationError.unauthorized
        }
        do {
            return (account.uid, try await accountToken(forceRefresh: false))
        } catch {
            throw switch error {
            case .sessionEnded: EmailConfirmationError.unauthorized
            case .offline: EmailConfirmationError.offline
            case .noAnswer: EmailConfirmationError.network
            }
        }
    }

    private enum ReloadedAccount {
        case confirmed, unconfirmed
        /// No answer.
        case unknown
        /// The account isn't signed in any more.
        case gone
    }

    /// Asks Firebase what the account looks like now and shows it. Signs the account out if its
    /// session has ended. Waits for its turn in the auth queue.
    @discardableResult
    private func reloadAccount(_ uid: String) async -> ReloadedAccount {
        let result = try? await performSerializedAuthOperation { [self] () -> ReloadedAccount in
            guard heldAccount == nil, isCurrentAccount(uid) else { return .gone }
            switch await verifyCurrentSession(reloading: true) {
            case .ended:
                return .gone
            case .unknown:
                return isCurrentAccount(uid) ? .unknown : .gone
            case .open:
                guard isCurrentAccount(uid) else { return .gone }
                handleRemoteAuthStateChange(authAdapter.currentUser())
                return accountEmail?.isConfirmed == true ? .confirmed : .unconfirmed
            }
        }
        return result ?? .unknown
    }

    private func isCurrentAccount(_ uid: String) -> Bool {
        remoteUser?.uid == uid && authAdapter.currentUser()?.uid == uid
    }

    private func noteConfirmed(_ address: String, uid: String) {
        knownConfirmedEmail = (uid, address)
        updateAuthStateFromSources()
    }

    private func isKnownConfirmed(_ address: String, uid: String) -> Bool {
        guard let known = knownConfirmedEmail else { return false }
        return known.uid == uid && known.address == address
    }

    // MARK: - After a reset by link

    /// Ends changes of email that were asked for before a password reset by Firebase's link, if one
    /// was asked for on this device before the account signed in (see `ResetLinkRecords`). Returns
    /// how long to wait before calling this again, or nil when nothing is left to do.
    ///
    /// Stays out of the auth queue, so no sign-in ever waits for it.
    func endEmailChanges(using service: any EmailConfirming) async -> Duration? {
        guard let uid = remoteUser?.uid, let wait = resetLinks.wait(for: uid) else { return nil }
        guard wait <= 0 else { return .seconds(wait) }
        resetLinks.willTry(for: uid)
        do {
            guard heldAccount == nil, isCurrentAccount(uid) else { throw EmailConfirmationError.unauthorized }
            let token = try await accountToken(forceRefresh: false)
            try await service.endEmailChanges(idToken: token)
            // Cancelled by a new sign-in, which needs an answer of its own.
            guard !Task.isCancelled else { return nil }
            resetLinks.isDone(for: uid)
            publishEmailChangesToEnd()
        } catch {
            guard !Task.isCancelled else { return nil }
            if case let .rateLimited(retryAfter?, _) = error as? EmailConfirmationError {
                resetLinks.tryAgain(for: uid, after: retryAfter)
            }
        }
        return remoteUser.flatMap { resetLinks.wait(for: $0.uid) }.map { .seconds(max($0, ResetLinkRecords.shortestWait)) }
    }

    /// Call after every sign-in with a password.
    private func noteSignIn(email: String) {
        guard let current = authAdapter.currentUser(), !current.isAnonymous,
              resetLinks.didSignIn(uid: current.uid, email: email) else { return }
        publishEmailChangesToEnd(startingOver: true)
    }

    private func publishEmailChangesToEnd(startingOver: Bool = false) {
        let uid = remoteUser.flatMap { resetLinks.wait(for: $0.uid) == nil ? nil : $0.uid }
        if startingOver || uid != emailChangesToEndSubject.value { emailChangesToEndSubject.send(uid) }
    }

    // MARK: - Account deletion

    /// Deletes the signed-in account on the server, then signs it out and has its data removed
    /// from this device (see `accountEnded`). One step in the serial auth queue; `authState`
    /// doesn't change until it ends, which can take over two minutes.
    ///
    /// Throws `AccountDeletionError` when it didn't finish. If `nothingWasDeleted`, everything is
    /// as it was, unless Firebase ended the session. Otherwise the account stays signed in with
    /// `accountDeletion` `.unfinished`, and calling this again picks it up.
    ///
    /// Runs to the end even if the calling task is cancelled.
    func deleteAccount(using service: any AccountDeleting) async throws {
        deletionCount += 1
        let uid = remoteUser?.uid
        defer {
            deletionCount -= 1
            if deletionRequest == nil, deletedUID != uid { deletionWithdrawnSubject.send() }
        }
        try await performSerializedAuthOperation { [self] in
            endPasswordReset()
            recentPassword = nil
            guard let account = remoteUser, authAdapter.currentUser()?.uid == account.uid else {
                throw AccountDeletionError.unauthorized
            }
            heldAccount = account
            defer { releaseHeldAccount() }

            let token: String
            do {
                token = try await freshTokenForDeletion()
            } catch {
                // An earlier attempt got through, or the account was deleted elsewhere.
                if deletedUID == account.uid { return try finishDeletion(of: account) }
                throw error
            }

            let earlierRequest = deletionRequest
            // Before sending, so an unfinished deletion survives the app being closed.
            deletionRequest = AccountRecord(uid: account.uid, savedAt: date())
            do {
                try await service.deleteAccount(idToken: token)
                noteDeleted(account)
            } catch {
                let failure = error as? AccountDeletionError ?? .unconfirmed
                // The reply can get lost after the account is gone, and a repeat is then refused
                // as unauthorized. Only Firebase saying the account is gone counts.
                if failure == .unauthorized || !failure.nothingWasDeleted {
                    _ = await verifyCurrentSession()
                }
                if deletedUID != account.uid {
                    // This attempt changed nothing, so only an earlier one can be unfinished.
                    // Otherwise the server's own time limit runs from about now.
                    deletionRequest = failure.nothingWasDeleted
                        ? earlierRequest : AccountRecord(uid: account.uid, savedAt: date())
                    throw failure
                }
            }
            try finishDeletion(of: account)
        }
    }

    private func freshTokenForDeletion() async throws -> String {
        do {
            return try await accountToken(forceRefresh: true)
        } catch {
            throw switch error {
            case .sessionEnded: AccountDeletionError.unauthorized
            case .offline: AccountDeletionError.offline
            case .noAnswer: AccountDeletionError.unavailable
            }
        }
    }

    private enum TokenFailure: Error {
        case sessionEnded, offline, noAnswer
    }

    /// The current user's token. Gives up after a while, because the auth queue has to go on.
    private func accountToken(forceRefresh: Bool) async throws(TokenFailure) -> String {
        let answer: String??
        do {
            answer = try await CatalogTokenDeadline.value(within: tokenTimeout) { [self] in
                try await idToken(forceRefresh: forceRefresh)
            }
        } catch {
            if CatalogCredentialFailure.isStaleUser(error) { throw .sessionEnded }
            throw CatalogCredentialFailure.isOffline(error) ? .offline : .noAnswer
        }
        guard let answer else { throw .noAnswer }
        guard let token = answer else { throw .sessionEnded }
        return token
    }

    /// The account is gone from the server. If signing out fails it stays unfinished, and the
    /// next try ends here again.
    private func finishDeletion(of account: AuthSessionUser) throws {
        if authAdapter.currentUser()?.uid == account.uid {
            do {
                try authAdapter.signOut()
            } catch {
                deletionRequest = deletionRequest ?? AccountRecord(uid: account.uid, savedAt: date())
                throw AccountDeletionError.incomplete
            }
        }
        realAccountDidEnd()
    }

    /// The welcome screen has shown that the account was deleted.
    func dismissAccountDeletedNotice() {
        if showsAccountDeletedNotice { showsAccountDeletedNotice = false }
    }

    /// The person has seen that the deletion never finished.
    func dismissIncompleteDeletionNotice() {
        abandonedDeletion = nil
        // Nothing else is published while a new attempt runs.
        if showsIncompleteDeletionNotice { showsIncompleteDeletionNotice = false }
    }

    /// Shows that no real account is signed in any more, and says why if Firebase did it.
    private func realAccountDidEnd() {
        let ended = remoteUser
        remoteUser = nil
        recentPassword = nil
        updateAuthStateFromSources()
        if let ended {
            forgetRealAccount()
            missingDocument = nil
            if deletedUID == ended.uid {
                accountWasDeleted(ended)
            } else {
                endedAccount = ended
                if signedOutUID != ended.uid {
                    accountEndedSubject.send(EndedAccount(ended, reason: .sessionEnded))
                    askWhyItEnded(ended)
                }
            }
            signedOutUID = nil
        }
        // After `authState`, so nothing held back for the account is sent now.
        publishAccountRecords()
    }

    private func accountWasDeleted(_ account: AuthSessionUser) {
        endedAccount = nil
        // First, so that something is left to pick up again if this is cut short.
        let ended = accountToRemove.flatMap { $0.uid == account.uid ? $0 : nil }
        accountEndedSubject.send(ended ?? EndedAccount(account, reason: .deleted))
        dropRecords { $0.uid == account.uid }
        if authState == .signedOut { showsAccountDeletedNotice = true }
    }

    /// Firebase doesn't say why it signed an account out. The server still does, when asked once
    /// more with the sign-in it had. Only "no longer exists" changes anything (see `noteDeleted`).
    /// Runs in the auth queue, so no newer session of the same account starts meanwhile. Only an
    /// answer that arrives after the time limit can end such a session.
    private func askWhyItEnded(_ account: AuthSessionUser) {
        _ = enqueueAuthOperation { [self] in
            // Decided in the queue: Firebase can sign the account out before the check that is
            // running gets its answer.
            guard endedAccount?.uid == account.uid, explainedEndUID != account.uid else { return }
            _ = try? await CatalogTokenDeadline.value(within: sessionCheckTimeout) { [self] in
                await noteWhetherDeleted(account)
            }
        }
    }

    private func noteWhetherDeleted(_ account: AuthSessionUser) async {
        do {
            _ = try await authAdapter.idTokenAfterSignOut(uid: account.uid)
        } catch {
            if CatalogCredentialFailure.isDeletedUser(error) { noteDeleted(account) }
        }
    }

    /// The data of a deleted account is gone from this device.
    func deletedAccountDataWasRemoved(uid: String) {
        if accountToRemove?.uid == uid { accountToRemove = nil }
    }

    /// Sends a deleted account to `accountEnded` again if its data may still be on this device.
    /// Call it at launch, once something listens. Runs again when protected data becomes available.
    func resumeRemovingDeletedAccountData() {
        guard let accountToRemove, remoteUser?.uid != accountToRemove.uid,
              authAdapter.currentUser()?.uid != accountToRemove.uid else { return }
        accountEndedSubject.send(accountToRemove)
    }

    // MARK: - Account records

    private func loadAccountRecords() {
        func stored(_ key: String) -> AccountRecord? { AccountRecord(stored: defaults.dictionary(forKey: key)) }
        pendingSessionCheck = pendingSessionCheck ?? stored(Keys.pendingSessionCheck)
        deletionRequest = deletionRequest ?? stored(Keys.deletionRequest)
        abandonedDeletion = abandonedDeletion ?? stored(Keys.abandonedDeletion)
        missingDocument = missingDocument ?? stored(Keys.missingDocument)
        accountToRemove = accountToRemove ?? EndedAccount(stored: defaults.dictionary(forKey: Keys.accountToRemove))
    }

    private func save(_ record: AccountRecord?, replacing old: AccountRecord?, forKey key: String) {
        guard record != old else { return }
        defaults.set(record?.stored, forKey: key)
        publishAccountRecords()
    }

    private func dropRecords(where matches: (AccountRecord) -> Bool) {
        if let record = pendingSessionCheck, matches(record) { pendingSessionCheck = nil }
        if let record = deletionRequest, matches(record) { deletionRequest = nil }
        if let record = abandonedDeletion, matches(record) { abandonedDeletion = nil }
        if let record = missingDocument, matches(record) { missingDocument = nil }
    }

    /// Publishes what the records mean for the signed-in account.
    private func publishAccountRecords() {
        let uid = remoteUser?.uid
        let isUnfinished = uid != nil && deletionRequest?.uid == uid
        let isDocumentMissing = uid != nil && missingDocument?.uid == uid
        let isChecking = isDocumentMissing && !hasOutlivedDocument

        let need: SessionCheckNeed = if heldAccount != nil {
            .none
        } else if isDocumentMissing {
            .urgent
        } else if isUnfinished || (uid != nil && pendingSessionCheck?.uid == uid) {
            .routine
        } else {
            .none
        }
        if need != sessionCheckNeedSubject.value { sessionCheckNeedSubject.send(need) }

        let pausedUID = isUnfinished || isChecking ? uid : nil
        if pausedUID != pausedSyncUIDSubject.value { pausedSyncUIDSubject.send(pausedUID) }

        guard heldAccount == nil else { return }
        let deletion: AccountDeletionState = isUnfinished ? .unfinished : isChecking ? .checking : .none
        if deletion != accountDeletion { accountDeletion = deletion }
        let showsNotice = uid != nil && abandonedDeletion?.uid == uid && !isUnfinished
        if showsNotice != showsIncompleteDeletionNotice { showsIncompleteDeletionNotice = showsNotice }
    }

    // MARK: - Session check

    /// Checks the session of an account that `sessionCheckNeed` is about, and signs it out if
    /// Firebase no longer accepts it. Does nothing when that is `.none`. Offline, or with no
    /// answer in time, the session stays and still needs checking, as it does after passing too
    /// soon to settle the matter.
    func recheckSessionIfNeeded() async {
        guard sessionCheckNeedSubject.value != .none else { return }
        try? await performSerializedAuthOperation { [self] in
            guard heldAccount == nil else { return }
            await runPendingSessionCheck()
        }
    }

    /// Runs inside the auth queue.
    private func runPendingSessionCheck() async {
        guard let current = authAdapter.currentUser(), !current.isAnonymous else { return }
        let records = [pendingSessionCheck, deletionRequest, missingDocument]
        guard records.contains(where: { $0?.uid == current.uid }) else { return }
        let startedAt = date()
        // If the device clock was set back, the time since isn't known. Count again.
        if let check = pendingSessionCheck, startedAt < check.savedAt {
            pendingSessionCheck = sessionCheck(of: check.uid, savedAt: startedAt)
        }
        if let missing = missingDocument, startedAt < missing.savedAt {
            missingDocument = AccountRecord(uid: missing.uid, savedAt: startedAt)
        }
        if let request = deletionRequest, startedAt < request.savedAt {
            deletionRequest = AccountRecord(uid: request.uid, savedAt: startedAt)
        }
        var status = await verifyCurrentSession()
        if status == .open, let check = pendingSessionCheck, check.uid == current.uid, check.mayHaveNewEmail {
            // The change can have finished after the account signed in with its old address.
            status = await verifyCurrentSession(reloading: true)
            if status == .open { handleRemoteAuthStateChange(authAdapter.currentUser()) }
        }
        switch status {
        case .open:
            // Before the margin the server may still be saving, and would end the session next.
            if let check = pendingSessionCheck, startedAt >= check.savedAt.addingTimeInterval(Self.sessionCheckMargin) {
                pendingSessionCheck = nil
            }
            // The same goes for a deletion. If the account is still there a while later, its
            // document is missing for another reason.
            if let missing = missingDocument, startedAt >= missing.savedAt.addingTimeInterval(Self.deletionCheckWindow) {
                hasOutlivedDocument = true
                if startedAt >= missing.savedAt.addingTimeInterval(Self.sessionCheckMargin) { missingDocument = nil }
            }
            // No deletion can still be running, and the account can be written to again. The app
            // goes back to what the account has left. Not under a new attempt, which would lose
            // the screen it was started from.
            if deletionCount == 0, let request = deletionRequest,
               startedAt >= request.savedAt.addingTimeInterval(Self.deletionRequestLifetime) {
                // First, so that closing the app in between can't lose the message.
                abandonedDeletion = request
                deletionRequest = nil
                deletionWithdrawnSubject.send()
            }
        case .ended:
            // A save that may still be running would end the next session as well.
            if !mayStillBeSaving { pendingSessionCheck = nil }
        case .unknown:
            break
        }
    }

    private enum SessionStatus {
        case open
        /// The server no longer accepts it. The account has been signed out.
        case ended
        /// No answer: offline, too slow, or another failure.
        case unknown
    }

    /// Asks Firebase whether the signed-in account's session is still accepted, and signs it out
    /// if it isn't. Call it inside the auth queue, so no sign-in can finish while it runs. A
    /// guest's or signed-out device's Firebase user is left alone.
    ///
    /// With `reloading`, `currentUser()` has the account's present address afterwards.
    private func verifyCurrentSession(reloading: Bool = false) async -> SessionStatus {
        guard let user = authAdapter.currentUser(), !user.isAnonymous else { return .unknown }
        do {
            let answer = try await CatalogTokenDeadline.value(within: sessionCheckTimeout) { [self] () -> String? in
                guard reloading else { return try await idToken(forceRefresh: true) }
                try await noticingDeletion { try await authAdapter.reloadUser() }
                return user.uid
            }
            guard let token = answer, token != nil else { return .unknown }
            return .open
        } catch where CatalogCredentialFailure.isStaleUser(error) {
            // Firebase normally signs the user out itself before reporting this.
            guard authAdapter.currentUser()?.uid == user.uid else {
                explainedEndUID = user.uid
                return .ended
            }
            do {
                try authAdapter.signOut()
                explainedEndUID = user.uid
                return .ended
            } catch {
                return .unknown
            }
        } catch {
            return .unknown
        }
    }

    /// After a sign-in, forgets the check unless a save may still be running on the server for
    /// this same account: that would end the new session as well.
    private func dropSessionCheckAfterSignIn() {
        guard mayStillBeSaving, pendingSessionCheck?.uid == authAdapter.currentUser()?.uid else {
            pendingSessionCheck = nil
            return
        }
    }

    /// Remembers that the held account's session has to be checked, counting from now.
    private func noteSessionMayEnd(mayHaveNewEmail: Bool = false) {
        guard let heldAccount else { return }
        isPendingSaveConfirmed = false
        pendingSessionCheck = sessionCheck(of: heldAccount.uid, savedAt: date(), mayHaveNewEmail: mayHaveNewEmail)
    }

    /// Remembers to ask again about a session the server refused while Firebase didn't answer.
    private func noteUnexplainedRefusal(uid: String) {
        guard pendingSessionCheck?.uid != uid else { return }
        // Nothing is being saved, so a new sign-in settles it.
        isPendingSaveConfirmed = true
        pendingSessionCheck = AccountRecord(uid: uid, savedAt: date())
    }

    /// Replaces the check there is, without losing that the address may be new.
    private func sessionCheck(of uid: String, savedAt: Date, mayHaveNewEmail: Bool = false) -> AccountRecord {
        let earlier = pendingSessionCheck?.uid == uid && pendingSessionCheck?.mayHaveNewEmail == true
        return AccountRecord(uid: uid, savedAt: savedAt, mayHaveNewEmail: mayHaveNewEmail || earlier)
    }

    // MARK: - Sign out

    /// Signs out a real account. In guest mode this only leaves guest mode and
    /// keeps the anonymous Firebase session. When signed out, it does nothing.
    ///
    /// The Firebase sign-out goes through the serial auth queue. When the queue
    /// is idle it runs before this call first suspends. When another auth
    /// operation is still running, it is queued behind it and this call waits
    /// for it. Either way a failure is thrown to the caller and leaves the
    /// account signed in.
    func signOut() async throws {
        if authState == .guestLocal {
            exitGuestLocal()
            return
        }

        guard case .signedIn = authState else {
            return
        }

        if pendingAuthOperationCount == 0 {
            try signOutRealAccount()
            return
        }

        try await performSerializedAuthOperation { [self] in
            try signOutRealAccount()
        }
    }

    /// Signs out the current Firebase user only if it is a real account, so a
    /// queued sign-out never removes an anonymous catalog identity.
    private func signOutRealAccount() throws {
        guard let current = authAdapter.currentUser(), !current.isAnonymous else {
            endPasswordReset()
            return
        }

        do {
            try authAdapter.signOut()
        } catch {
            throw mapAuthError(error)
        }
        signedOutUID = current.uid
        recentPassword = nil
        forgetRealAccount()
        endPasswordReset()
    }

    private func markRealAccountIfCurrent() {
        if let current = authAdapter.currentUser(), !current.isAnonymous {
            setRealAccountMarker(true)
        }
    }

    private func clearGuestLocalFlag() {
        isGuestLocalEnabled = false
        defaults.set(false, forKey: Keys.guestLocalEnabled)
    }

    /// Runs `operation` after every previously queued auth operation has
    /// finished, whether it succeeded or failed. Ordering is fixed when this
    /// is called, because the queue is only touched on the main actor.
    private func performSerializedAuthOperation<Value: Sendable>(
        _ operation: @escaping @MainActor () async throws -> Value
    ) async throws -> Value {
        try await enqueueAuthOperation(operation).value
    }

    private func enqueueAuthOperation<Value: Sendable>(
        _ operation: @escaping @MainActor () async throws -> Value
    ) -> Task<Value, Error> {
        let previous = authOperationTail
        pendingAuthOperationCount += 1
        let current = Task { @MainActor in
            // Reaches zero before anyone awaiting this task resumes, so an
            // idle signOut() right after it takes the immediate path.
            defer { pendingAuthOperationCount -= 1 }
            await previous?.value
            return try await operation()
        }
        authOperationTail = Task { @MainActor in
            _ = await current.result
        }
        return current
    }

    private func attachAuthListener() {
        authStateListener?.cancel()
        authStateListener = authAdapter.listenAuthState { [weak self] user in
            guard let self else { return }

            Task { @MainActor in
                self.handleRemoteAuthStateChange(user)
            }
        }

        handleRemoteAuthStateChange(authAdapter.currentUser())
    }

    private func handleRemoteAuthStateChange(_ user: AuthSessionUser?) {
        // `releaseHeldAccount()` applies the real user once the reset or deletion is over.
        guard heldAccount == nil else { return }

        if let user, user.isAnonymous {
            // A delayed anonymous event must not undo a real account that is
            // already current.
            if let current = authAdapter.currentUser(), !current.isAnonymous {
                return
            }
            // Anonymous users are a catalog identity only: keep the guest flag
            // and stay .guestLocal or .signedOut.
            realAccountDidEnd()
            return
        }

        let current = authAdapter.currentUser()
        // A reordered real-user event must not show an account Firebase no
        // longer holds.
        if let user, current?.uid != user.uid {
            return
        }

        // A delayed sign-out event must not hide a real account that is
        // current again (sign out, then sign in).
        if user == nil, let current, !current.isAnonymous {
            return
        }

        // From here on, what Firebase holds now counts: an event from before the email changed
        // still has the old address.
        guard user != nil, let user = current else {
            // A real account this process saw is gone (for example Firebase signed out a
            // deleted or disabled account), whatever the protected-data state. A nil at
            // launch, when no real user was seen, is handled by
            // noteProtectedDataAvailability() instead.
            realAccountDidEnd()
            return
        }

        setRealAccountMarker(true)
        dropRecords { $0.uid != user.uid }
        if endedAccount?.uid == user.uid { endedAccount = nil }
        explainedEndUID = nil
        signedOutUID = nil
        remoteUser = user
        if recentPassword?.uid != user.uid { recentPassword = nil }
        // Before `authState`, so uploads for an account being deleted never start.
        publishAccountRecords()

        if isGuestLocalEnabled {
            isGuestLocalEnabled = false
            defaults.set(false, forKey: Keys.guestLocalEnabled)
        }

        updateAuthStateFromSources()
    }

    private func updateAuthStateFromSources() {
        let state: AuthState = if let user = remoteUser {
            .signedIn(uid: user.uid, email: user.email)
        } else if isGuestLocalEnabled {
            .guestLocal
        } else {
            .signedOut
        }
        let email = remoteUser.flatMap { user in
            user.email.map {
                AccountEmail(address: $0, isConfirmed: user.isEmailConfirmed || isKnownConfirmed($0, uid: user.uid))
            }
        }
        // Assigning an equal value would still publish it.
        if email != accountEmail { accountEmail = email }
        if state != authState { authState = state }
        publishEmailChangesToEnd()
    }

    nonisolated static let deviceProtectedDataAvailable: @MainActor () -> Bool = {
#if canImport(UIKit)
        UIApplication.shared.isProtectedDataAvailable
#else
        true
#endif
    }

    private func validateEmail(_ input: String) throws -> String {
        let normalized = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalized.contains("@"), normalized.contains(".") else {
            throw AuthError.invalidEmail
        }
        return normalized
    }

    func mapAuthError(_ error: Error) -> AuthError {
        if error is FirebaseAuthAdapterError {
            return .backendUnavailable
        }
        if CatalogCredentialFailure.isOffline(error) {
            return .network
        }

        let nsError = error as NSError
        guard nsError.domain == CatalogCredentialFailure.authErrorDomain else {
            return .unknown
        }
        switch nsError.code {
        case FirebaseAuthCode.invalidEmail:
            return .invalidEmail
        case FirebaseAuthCode.emailAlreadyInUse:
            return .emailAlreadyInUse
        case FirebaseAuthCode.userNotFound, FirebaseAuthCode.wrongPassword, FirebaseAuthCode.invalidCredential:
            return .credentialsMismatch
        case FirebaseAuthCode.weakPassword:
            return .weakPassword
        case FirebaseAuthCode.userDisabled:
            return .userDisabled
        case FirebaseAuthCode.tooManyRequests:
            return .tooManyRequests
        case FirebaseAuthCode.networkError:
            return .network
        default:
            return .unknown
        }
    }
}

extension SessionManager: AccountDeletionWatching {
    func accountDocumentIsMissing(uid: String) {
        // A deletion asked for here explains it, and is already checked.
        guard remoteUser?.uid == uid, deletionRequest?.uid != uid, missingDocument?.uid != uid else { return }
        hasOutlivedDocument = false
        missingDocument = AccountRecord(uid: uid, savedAt: date())
    }

    func accountDocumentIsPresent(uid: String) {
        if missingDocument?.uid == uid { missingDocument = nil }
    }

    func isSyncPaused(for uid: String) -> Bool {
        pausedSyncUIDSubject.value == uid
    }
}

private extension EndedAccount {
    init(_ user: AuthSessionUser, reason: Reason) {
        self.init(uid: user.uid, reason: reason)
    }

    /// Only deleted accounts are stored.
    init?(stored: [String: Any]?) {
        guard let uid = stored?["uid"] as? String else { return nil }
        self.init(uid: uid, reason: .deleted, wasRequestedHere: stored?["requestedHere"] as? Bool == true)
    }

    var stored: [String: Any] {
        var fields: [String: Any] = ["uid": uid]
        if wasRequestedHere { fields["requestedHere"] = true }
        return fields
    }
}

struct AccountEmail: Equatable, Sendable {
    let address: String
    /// Whether the person has shown that they receive email there.
    let isConfirmed: Bool
}

/// How `SessionManager.confirmEmail` ended when it wasn't refused.
enum EmailConfirmationResult: Equatable, Sendable {
    case confirmed
    /// Signed in again with the new address.
    case changed
    /// Signed in again with the old address, which still works.
    case notChanged(EmailChangeStop)
    /// The account's sessions ended and signing in again didn't work, or the password wasn't kept
    /// any more (nil). `SessionManager.finishEmailChange(password:)` goes on with a typed one.
    case signInNeeded(SessionManager.AuthError?)
}

/// What `SessionManager.finishPasswordReset` needs. Keep it in memory only.
struct PasswordResetSubmission: Sendable {
    /// The address the code was sent to. In Settings, the account's own.
    let email: String
    let challengeID: String
    let ticket: String
    let newPassword: String
}

/// How a reset ended when the new password was, or may have been, saved.
enum PasswordResetResult: Equatable, Sendable {
    /// Signed in with the new password, to the same account if one was signed in before.
    case signedIn
    /// The address now belongs to a different account from the one that was signed in. The app
    /// has switched to it, so screens about the earlier account should close.
    case signedInToAnotherAccount
    /// Not signed in yet; `SessionManager.retryPasswordReset()` tries again. `passwordChanged`
    /// is false when the reply was lost and it isn't known whether the password was saved.
    case signInFailed(passwordChanged: Bool, reason: SessionManager.AuthError)
    /// The device was offline for the save and the sign-in. `SessionManager.retryPasswordReset()`
    /// tries again.
    case offline
}

/// Firebase Auth error codes the session maps to its own messages.
nonisolated enum FirebaseAuthCode {
#if canImport(FirebaseAuth)
    static let invalidCredential = AuthErrorCode.invalidCredential.rawValue
    static let userDisabled = AuthErrorCode.userDisabled.rawValue
    static let emailAlreadyInUse = AuthErrorCode.emailAlreadyInUse.rawValue
    static let invalidEmail = AuthErrorCode.invalidEmail.rawValue
    static let wrongPassword = AuthErrorCode.wrongPassword.rawValue
    static let tooManyRequests = AuthErrorCode.tooManyRequests.rawValue
    static let userNotFound = AuthErrorCode.userNotFound.rawValue
    static let networkError = AuthErrorCode.networkError.rawValue
    static let weakPassword = AuthErrorCode.weakPassword.rawValue
#else
    static let invalidCredential = 17004
    static let userDisabled = 17005
    static let emailAlreadyInUse = 17007
    static let invalidEmail = 17008
    static let wrongPassword = 17009
    static let tooManyRequests = 17010
    static let userNotFound = 17011
    static let networkError = 17020
    static let weakPassword = 17026
#endif
}

private struct DisabledFirebaseAuthAdapter: FirebaseAuthAdapting {
    func currentUser() -> AuthSessionUser? {
        nil
    }

    func listenAuthState(_ handler: @escaping @Sendable (AuthSessionUser?) -> Void) -> AuthStateListenerHandle {
        handler(nil)
        return AuthStateListenerHandle {}
    }

    func signIn(email _: String, password _: String) async throws {
        throw FirebaseAuthAdapterError.unavailable
    }

    func signUp(email _: String, password _: String) async throws {
        throw FirebaseAuthAdapterError.unavailable
    }

    func signInAnonymously() async throws {
        throw FirebaseAuthAdapterError.unavailable
    }

    func idToken(forceRefresh _: Bool) async throws -> String? {
        nil
    }

    func idTokenAfterSignOut(uid _: String) async throws -> String? {
        nil
    }

    func reloadUser() async throws {}

    func signOut() throws {}

    func sendPasswordReset(email _: String) async throws {}
}

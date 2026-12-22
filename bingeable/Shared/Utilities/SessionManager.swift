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

    @Published private(set) var authState: AuthState = .signedOut

    var profileScopeIdentifier: String {
        switch authState {
        case let .signedIn(uid, email):
            return email ?? uid
        case .guestLocal:
            return "guest"
        case .signedOut:
            return "signed_out"
        }
    }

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
    /// No reset email is requested before this instant. Kept here, not in the sheet, so
    /// closing and reopening the sheet doesn't reset it.
    private var passwordResetBlockedUntil: ContinuousClock.Instant?
    /// True while a reset request is waiting on Firebase, however long it takes.
    private var isPasswordResetInFlight = false

    /// The account that stays on screen while its password is being changed. Changing it ends
    /// every session, this one included, so until the new sign-in finishes Firebase's auth
    /// events are ignored and `authState` keeps showing this account.
    private var heldAccount: AuthSessionUser? {
        didSet { publishSessionCheckNeeded() }
    }
    /// A reset waiting for `retryPasswordReset()`. Holds the new password, in memory only.
    private var unfinishedPasswordReset: PasswordResetAttempt?
    /// Set once a reset has, or may have, saved its new password: the server then ends the held
    /// account's session.
    private var heldSessionMayHaveEnded = false
    /// An account whose session a password reset may have ended, until Firebase says whether it
    /// did. Kept across launches.
    private var pendingSessionCheck: PendingSessionCheck? {
        didSet {
            guard pendingSessionCheck != oldValue else { return }
            defaults.set(pendingSessionCheck?.stored, forKey: Keys.pendingSessionCheck)
            publishSessionCheckNeeded()
        }
    }
    /// Whether the server confirmed every save behind `pendingSessionCheck`. It ends the
    /// account's sessions before it replies, so a later sign-in needs no check. In memory only:
    /// after a relaunch this isn't known, and the check is kept.
    private var isPendingSaveConfirmed = false
    private let sessionCheckNeededSubject = CurrentValueSubject<Bool, Never>(false)
    /// Whether `recheckSessionIfNeeded()` has something to do: false while a reset is open,
    /// which does its own check on leaving. Sends the current value first, then each change.
    var sessionCheckNeeded: AnyPublisher<Bool, Never> {
        sessionCheckNeededSubject.eraseToAnyPublisher()
    }
    /// How long a session check waits for Firebase.
    private let sessionCheckTimeout: Duration
    /// Wall-clock time, which unlike `now` still means something after a relaunch.
    private let date: @MainActor () -> Date
    private let accountSessionRestoredSubject = PassthroughSubject<String, Never>()
    /// The uid of an account a reset signed in again without `authState` changing. Firestore
    /// may have closed the account's listeners in between, so they need reattaching.
    var accountSessionRestored: AnyPublisher<String, Never> {
        accountSessionRestoredSubject.eraseToAnyPublisher()
    }

    static let initialAnonymousSignInBackoff: Duration = .seconds(60)
    static let maxAnonymousSignInBackoff: Duration = .seconds(300)
    /// How long after a save a session has to pass its check to count as still open. The save
    /// can run for 20 seconds on the server, and the SDK can answer a check with a refresh that
    /// started up to 60 seconds before it. The rest is slack.
    static let sessionCheckMargin: TimeInterval = 120

    private enum Keys {
        static let guestLocalEnabled = "session.guestLocal.enabled"
        /// Set while a real (non-anonymous) account is believed to be signed in on this
        /// install. Not a secret. It blocks anonymous sign-in only until this process
        /// first sees protected data available: before first unlock Firebase can't read
        /// the keychain and reports no user even though a real account is stored.
        static let realAccountSignedIn = "session.realAccount.signedIn"
        static let pendingSessionCheck = "session.pendingCheck"
    }

    private struct PendingSessionCheck: Equatable {
        let uid: String
        /// The latest moment the save may have been on its way to the server.
        let savedAt: Date

        init(uid: String, savedAt: Date) {
            self.uid = uid
            self.savedAt = savedAt
        }

        init?(stored: [String: Any]?) {
            guard let uid = stored?["uid"] as? String, let savedAt = stored?["savedAt"] as? Date else { return nil }
            self.init(uid: uid, savedAt: savedAt)
        }

        var stored: [String: Any] { ["uid": uid, "savedAt": savedAt] }
    }

    init(
        defaults: UserDefaults = .standard,
        authAdapter: (any FirebaseAuthAdapting)? = nil,
        isProtectedDataAvailable: @escaping @MainActor () -> Bool = SessionManager.deviceProtectedDataAvailable,
        now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now },
        date: @escaping @MainActor () -> Date = { Date() },
        sessionCheckTimeout: Duration = .seconds(5)
    ) {
        self.defaults = defaults
        self.date = date
        self.sessionCheckTimeout = sessionCheckTimeout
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
        self.pendingSessionCheck = PendingSessionCheck(stored: defaults.dictionary(forKey: Keys.pendingSessionCheck))
        publishSessionCheckNeeded()
        attachAuthListener()
        noteProtectedDataAvailability()
#if canImport(UIKit)
        protectedDataObserver = NotificationCenter.default
            .publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.noteProtectedDataAvailability() }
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
        if authAdapter.currentUser() == nil {
            forgetRealAccount()
        }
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
        try await authAdapter.idToken(forceRefresh: forceRefresh)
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

    /// The account is no longer signed in on this device, so nothing about it needs checking.
    private func forgetRealAccount() {
        setRealAccountMarker(false)
        pendingSessionCheck = nil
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
            clearGuestLocalFlag()
            do {
                try await authAdapter.signIn(email: normalizedEmail, password: password)
            } catch {
                throw mapAuthError(error)
            }
            dropSessionCheckAfterSignIn()
            markRealAccountIfCurrent()
        }
    }

    /// Creates an email account. Waits for any pending anonymous sign-in, then
    /// replaces the anonymous user if there is one (no account linking).
    func signUp(email: String, password: String) async throws {
        let normalizedEmail = try validateEmail(email)
        guard password.count >= Self.minimumNewPasswordLength else { throw AuthError.passwordTooShort }

        try await performSerializedAuthOperation { [self] in
            endPasswordReset()
            clearGuestLocalFlag()
            do {
                try await authAdapter.signUp(email: normalizedEmail, password: password)
            } catch {
                throw mapAuthError(error)
            }
            pendingSessionCheck = nil
            markRealAccountIfCurrent()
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
        return try await authAdapter.idToken(forceRefresh: false)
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
    /// final answer the account stays, and `sessionCheckNeeded` asks for another check.
    func abandonPasswordReset() async {
        try? await performSerializedAuthOperation { [self] in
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
            _ = try await authAdapter.idToken(forceRefresh: true)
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
            notePasswordSave()
            do {
                try await attempt.service.complete(
                    challengeID: attempt.submission.challengeID,
                    ticket: attempt.submission.ticket,
                    newPassword: attempt.submission.newPassword
                )
                notePasswordSave()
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
                notePasswordSave()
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
            pendingSessionCheck = PendingSessionCheck(uid: current.uid, savedAt: savedAt)
            isPendingSaveConfirmed = false
        } else {
            dropSessionCheckAfterSignIn()
        }
        endPasswordReset()
        markRealAccountIfCurrent()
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
        guard heldAccount != nil else { return }
        heldAccount = nil
        let current = authAdapter.currentUser()
        if current == nil || current?.isAnonymous == true {
            forgetRealAccount()
        }
        handleRemoteAuthStateChange(current)
    }

    // MARK: - Session check

    /// Checks a session that a password reset may have ended and signs it out if it did. Does
    /// nothing when `sessionCheckNeeded` is false. Offline, or with no answer in time, the
    /// session stays and still needs checking, as it does after passing within
    /// `sessionCheckMargin` of the save.
    func recheckSessionIfNeeded() async {
        guard sessionCheckNeededSubject.value else { return }
        try? await performSerializedAuthOperation { [self] in
            guard heldAccount == nil else { return }
            await runPendingSessionCheck()
        }
    }

    /// Runs inside the auth queue.
    private func runPendingSessionCheck() async {
        guard let check = pendingSessionCheck, let current = authAdapter.currentUser() else { return }
        guard !current.isAnonymous, current.uid == check.uid else {
            pendingSessionCheck = nil
            return
        }
        let startedAt = date()
        if startedAt < check.savedAt {
            // The device clock was set back, so the time since the save isn't known. Count again.
            pendingSessionCheck = PendingSessionCheck(uid: check.uid, savedAt: startedAt)
        }
        switch await verifyCurrentSession() {
        case .open:
            // Before the margin the server may still be saving, and would end the session next.
            if startedAt >= check.savedAt.addingTimeInterval(Self.sessionCheckMargin) { pendingSessionCheck = nil }
        case .ended:
            pendingSessionCheck = nil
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

    /// Asks Firebase whether the signed-in account's session is still accepted, and signs out
    /// like `signOut()` if it isn't. Call it inside the auth queue, so no sign-in can finish
    /// while it runs. A guest's or signed-out device's Firebase user is left alone.
    private func verifyCurrentSession() async -> SessionStatus {
        guard let user = authAdapter.currentUser(), !user.isAnonymous else { return .unknown }
        do {
            let answer = try await CatalogTokenDeadline.value(within: sessionCheckTimeout) { [authAdapter] in
                try await authAdapter.idToken(forceRefresh: true)
            }
            guard let token = answer, token != nil else { return .unknown }
            return .open
        } catch where CatalogCredentialFailure.isStaleUser(error) {
            // Firebase normally signs the user out itself before reporting this.
            guard authAdapter.currentUser()?.uid == user.uid else { return .ended }
            do {
                try signOutRealAccount()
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
        guard !isPendingSaveConfirmed, pendingSessionCheck?.uid == authAdapter.currentUser()?.uid else {
            pendingSessionCheck = nil
            return
        }
    }

    /// Remembers that the held account's session has to be checked, counting from now.
    private func notePasswordSave() {
        guard let heldAccount else { return }
        isPendingSaveConfirmed = false
        pendingSessionCheck = PendingSessionCheck(uid: heldAccount.uid, savedAt: date())
    }

    private func publishSessionCheckNeeded() {
        let needed = pendingSessionCheck != nil && heldAccount == nil
        if needed != sessionCheckNeededSubject.value { sessionCheckNeededSubject.send(needed) }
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
            pendingSessionCheck = nil
            endPasswordReset()
            return
        }

        do {
            try authAdapter.signOut()
        } catch {
            throw mapAuthError(error)
        }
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
        // `endPasswordReset()` applies the real user once the reset is over.
        guard heldAccount == nil else { return }

        if let user, user.isAnonymous {
            // A delayed anonymous event must not undo a real account that is
            // already current.
            if let current = authAdapter.currentUser(), !current.isAnonymous {
                return
            }
            // Anonymous users are a catalog identity only: keep the guest flag
            // and stay .guestLocal or .signedOut.
            remoteUser = nil
            updateAuthStateFromSources()
            return
        }

        // A reordered real-user event must not show an account Firebase no
        // longer holds.
        if let user, authAdapter.currentUser()?.uid != user.uid {
            return
        }

        // A delayed sign-out event must not hide a real account that is
        // current again (sign out, then sign in).
        if user == nil, let current = authAdapter.currentUser(), !current.isAnonymous {
            return
        }

        if user != nil {
            setRealAccountMarker(true)
        } else if remoteUser != nil {
            // A real account this process saw is gone (for example Firebase signed out a
            // deleted or disabled account), whatever the protected-data state. A nil at
            // launch, when no real user was seen, is handled by
            // noteProtectedDataAvailability() instead.
            forgetRealAccount()
        }

        if let user, let pendingSessionCheck, pendingSessionCheck.uid != user.uid {
            self.pendingSessionCheck = nil
        }

        remoteUser = user

        if user != nil, isGuestLocalEnabled {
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
        // Assigning an equal value would still publish it.
        if state != authState { authState = state }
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
enum FirebaseAuthCode {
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

    func signOut() throws {}

    func sendPasswordReset(email _: String) async throws {}
}

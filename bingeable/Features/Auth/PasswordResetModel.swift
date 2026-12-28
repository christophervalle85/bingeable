import Foundation
import Observation

/// Drives a password reset: email, code, new password. Codes, tickets and passwords live
/// here only while its page is open.
@Observable
@MainActor
final class PasswordResetModel: Identifiable {
    /// Where the reset was opened from.
    enum Entry: Equatable {
        /// Sign in, with whatever address was typed there.
        case signedOut(email: String)
        /// Settings, for the signed-in account's own address.
        case account(email: String)
    }

    enum Step: Equatable {
        case email, code, newPassword
    }

    /// A line shown under the form, and what the person can do about it.
    struct Problem: Equatable {
        enum Recovery: Equatable {
            /// Correct what was typed.
            case edit
            /// Send the same request again.
            case tryAgain
            /// This reset can't go on; a new code starts another.
            case startAgain
        }

        let message: String
        var recovery = Recovery.edit
        /// The emailed link is offered while codes can't be sent.
        var offersLink = false
        /// The address the problem is about, if it is about that.
        var email: String?
        /// Whether the code is no good. The connection or the service being down says nothing about it.
        var isAboutCode = false
    }

    /// The emailed link, kept for when codes can't be sent.
    enum LinkState: Equatable {
        case idle
        case sending
        case requested
        case failed(String)
    }

    /// The new password was, or may have been, saved but the sign-in didn't finish.
    enum Unfinished: Equatable {
        case signIn
        case unconfirmed
        /// Trying again can't help: the account is turned off, or refuses its new password.
        case refused(passwordChanged: Bool)
    }

    enum Outcome: Equatable {
        case signedIn
        case signedInToAnotherAccount
    }

    static let codeLength = 8
    static let codeRenewedNotice = "Use the code in the newest email."
    static let resendUnavailableMessage = "We can\u{2019}t send a new code right now. The last one may still work."
    static let mismatchMessage = "Those passwords don\u{2019}t match."
    static let tookTooLongMessage = "This took too long. Send a new code."
    static let signInFailedMessage = "Your password was changed. We couldn\u{2019}t sign you in."
    static let unconfirmedMessage = "We couldn\u{2019}t confirm the change. Try again."
    static let endedUnconfirmedMessage =
        "We couldn\u{2019}t confirm the change. Try signing in with your new password, or send a new code."
    static let newPasswordRefusedMessage =
        "Your password was changed, but signing in didn\u{2019}t work: that email and password don\u{2019}t match."

    let id = UUID()
    let isSignedIn: Bool

    private(set) var step: Step
    var email: String
    /// What the code field holds. `codeDidChange()` keeps it to at most eight ASCII digits.
    var code = ""
    var newPassword = ""
    var confirmation = ""

    private(set) var problem: Problem?
    /// How long the newest code works, in whole minutes. Less than the usual 10 near the end
    /// of a reset.
    private(set) var codeMinutes: Int?
    /// Shown after a new code replaced an earlier one.
    private(set) var notice: String?
    private(set) var isSending = false
    private(set) var isChecking = false
    private(set) var isSaving = false
    private(set) var link = LinkState.idle
    private(set) var unfinished: Unfinished?
    /// Set once, when the reset is over and its page should close.
    private(set) var outcome: Outcome?

    /// When another code can be requested. Fixed, so time spent in another app counts.
    private(set) var resendDeadline: ContinuousClock.Instant?
    /// Whole seconds left until `resendDeadline`; nil when a new code can be requested.
    private(set) var resendSeconds: Int?
    /// Bumped when the code field should take focus again.
    private(set) var codeFocusRequests = 0
    private var showsPasswordErrors = false
    private var showsMismatch = false

    private var challengeID: String?
    private var ticket: String?
    private var ticketDeadline: ContinuousClock.Instant?
    /// The code already sent, so the same eight digits are never sent twice on their own.
    private var submittedCode: String?
    /// A reply from an earlier generation is ignored.
    private var generation = 0
    private(set) var isClosed = false

    @ObservationIgnored private var hasStarted = false
    /// The request in progress, for tests to wait on.
    @ObservationIgnored private(set) var pending: Task<Void, Never>?
    @ObservationIgnored private let client: any PasswordResetServing
    @ObservationIgnored private let session: SessionManager
    @ObservationIgnored private let now: @MainActor () -> ContinuousClock.Instant
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void

    init(
        entry: Entry,
        client: any PasswordResetServing,
        session: SessionManager,
        now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        switch entry {
        case let .signedOut(email):
            self.email = SignUpRules.normalizedEmail(email)
            isSignedIn = false
            step = .email
        case let .account(email):
            self.email = email
            isSignedIn = true
            step = .code
        }
        self.client = client
        self.session = session
        self.now = now
        self.sleep = sleep
    }

    /// Covers the screen that holds the reset being removed: nothing calls `close()` then,
    /// but nothing else keeps the reset either. What was typed goes with it.
    isolated deinit {
        guard hasStarted, !isClosed else { return }
        let session = session
        Task { await session.abandonPasswordReset() }
    }

    // MARK: - What the screen reads

    var isBusy: Bool { isSending || isChecking || isSaving || link == .sending }
    /// Whether a code was requested, so there's something to type.
    var hasChallenge: Bool { challengeID != nil }
    var canResend: Bool { hasChallenge && resendDeadline == nil && !isBusy }
    /// Codes can't be typed once this reset has ended.
    var needsNewReset: Bool { problem?.recovery == .startAgain }
    /// Leaving the last step throws away a checked code, so it asks first. Once the password
    /// has changed there is nothing left to stop.
    var asksBeforeLeaving: Bool {
        step == .newPassword && outcome == nil && (unfinished == nil || unfinished == .unconfirmed)
    }

    /// Whether the new password is known to be saved, though the sign-in didn't work.
    var isPasswordChanged: Bool { unfinished == .signIn || unfinished == .refused(passwordChanged: true) }

    var passwordProblem: String? {
        guard showsPasswordErrors else { return nil }
        return SignUpRules.passwordProblem(newPassword, email: email)?.message
    }

    var mismatchProblem: String? {
        showsMismatch && confirmation != newPassword ? Self.mismatchMessage : nil
    }

    // MARK: - Opening and closing

    /// Call when the page appears. From Settings this asks for the first code.
    func start() {
        guard !hasStarted, !isClosed else { return }
        hasStarted = true
        if isSignedIn { requestCode() }
    }

    /// Call whenever the page goes away, however it does. Forgets the code and passwords,
    /// ignores replies still on their way, and lets the session drop an unfinished reset.
    @discardableResult
    func close() -> Task<Void, Never>? {
        guard !isClosed else { return nil }
        isClosed = true
        cancelRequests()
        clearSecrets()
        let session = session
        return Task { await session.abandonPasswordReset() }
    }

    /// Closes the reset once its page has slid out. Until then the page stays as it was left:
    /// the fields keep their text, and a late reply moves nothing.
    func closeOnceOffScreen() {
        guard !isClosed else { return }
        ignoreReplies()
        Task {
            try? await Task.sleep(for: .milliseconds(700))
            close()
        }
    }

    // MARK: - Sending

    /// Asks for a code for a new reset.
    func requestCode() {
        guard !isBusy, !isClosed else { return }
        if !isSignedIn, let emailProblem = SignUpRules.emailProblem(email) {
            problem = Problem(message: emailProblem.message, email: email)
            return
        }
        email = SignUpRules.normalizedEmail(email)
        clearSecrets()
        resetMessages()
        isSending = true
        let recipient: PasswordResetRecipient = isSignedIn ? .signedInAccount : .email(SignUpRules.accountEmail(email))
        run { [client] in try await client.requestCode(for: recipient) } finish: { model, result in
            model.isSending = false
            switch result {
            case let .success(challenge):
                model.accept(challenge)
                model.step = .code
            case let .failure(error):
                model.problem = Self.sendingProblem(error)
            }
        }
    }

    /// Asks for a new code for the same reset.
    func resendCode() {
        guard canResend, !needsNewReset, let challengeID else { return }
        resetMessages()
        isSending = true
        run { [client] in try await client.resendCode(challengeID: challengeID) } finish: { model, result in
            model.isSending = false
            switch result {
            case let .success(challenge):
                model.accept(challenge)
                model.notice = Self.codeRenewedNotice
            case let .failure(.rateLimited(retryAfter?)) where retryAfter <= 60:
                // Asked a moment too soon; the button counts down again.
                model.setResendDeadline(after: retryAfter)
            case let .failure(error):
                // The code sent earlier may still work, so the field and its digits stay.
                var problem = Self.sendingProblem(error)
                if error == .unavailable { problem = Problem(message: Self.resendUnavailableMessage, offersLink: true) }
                if problem.recovery != .startAgain {
                    // "Try again" checks typed digits; Send again is its own button.
                    problem.recovery = model.code.count == Self.codeLength ? .tryAgain : .edit
                }
                model.problem = problem
                model.submitCodeIfComplete()
            }
        }
    }

    /// After a reset ended: a new reset, with a code to the same address.
    func startAgain() {
        guard !isBusy, !isClosed else { return }
        step = .code
        requestCode()
    }

    func changeEmail() {
        guard !isSignedIn, !isSaving else { return }
        cancelRequests()
        clearSecrets()
        resetMessages()
        step = .email
    }

    private func accept(_ challenge: PasswordResetChallenge) {
        code = ""
        submittedCode = nil
        challengeID = challenge.id
        codeMinutes = Int(challenge.expiresIn / 60)
        setResendDeadline(after: challenge.resendIn)
        codeFocusRequests += 1
    }

    // MARK: - Countdown

    /// Updates `resendSeconds` once a second and returns when the wait is over.
    func runCountdown() async {
        while !Task.isCancelled, refreshCountdown() {
            try? await sleep(.seconds(1))
        }
    }

    /// Reads the time left from the deadline. Returns whether there is any.
    @discardableResult
    func refreshCountdown() -> Bool {
        guard let resendDeadline else { return false }
        let left = resendDeadline - now()
        guard left > .zero else {
            self.resendDeadline = nil
            resendSeconds = nil
            return false
        }
        let seconds = Int((left / .seconds(1)).rounded(.up))
        if seconds != resendSeconds { resendSeconds = seconds }
        return true
    }

    private func setResendDeadline(after seconds: TimeInterval) {
        resendDeadline = now() + .seconds(seconds)
        refreshCountdown()
    }

    // MARK: - Code

    /// The ASCII digits of typed, pasted or filled text, at most eight.
    static func digits(in text: String) -> String {
        String(text.filter { $0.isASCII && $0.isNumber }.prefix(codeLength))
    }

    /// Call after every change to `code`. Sends the code when the eighth digit arrives.
    func codeDidChange() {
        if isChecking, let submittedCode {
            // The field is locked while a code is checked.
            if code != submittedCode { code = submittedCode }
            return
        }
        let digits = Self.digits(in: code)
        if digits != code { code = digits }
        guard digits != submittedCode else { return }
        submittedCode = nil
        if !digits.isEmpty, problem?.recovery != .startAgain { problem = nil }
        submitCodeIfComplete()
    }

    private func submitCodeIfComplete() {
        guard code.count == Self.codeLength, submittedCode != code else { return }
        checkCode()
    }

    /// Sends the typed code. Also the action behind "Try again" after a failed check.
    func checkCode() {
        guard !isBusy, !isClosed, !needsNewReset, step == .code,
              code.count == Self.codeLength, let challengeID else { return }
        let code = code
        submittedCode = code
        resetMessages()
        isChecking = true
        run { [client] in try await client.verifyCode(code, challengeID: challengeID) } finish: { model, result in
            model.isChecking = false
            switch result {
            case let .success(ticket):
                model.ticket = ticket.value
                model.ticketDeadline = model.now() + .seconds(ticket.expiresIn)
                model.code = ""
                model.submittedCode = nil
                model.step = .newPassword
            case let .failure(error):
                model.codeWasRefused(error)
            }
        }
    }

    private func codeWasRefused(_ error: PasswordResetError) {
        switch error {
        case .offline, .network, .invalidResponse:
            problem = Problem(message: error.localizedDescription, recovery: .tryAgain)
            return
        case .unavailable:
            problem = Problem(message: "We can\u{2019}t check codes right now. Try again in a moment.", recovery: .tryAgain)
            return
        case .rateLimited:
            problem = Problem(message: error.localizedDescription, recovery: .tryAgain, offersLink: true)
            return
        case .tooManyTries:
            problem = Problem(message: error.localizedDescription, recovery: .startAgain)
        case .startAgain, .unauthorized:
            problem = Problem(message: "That code no longer works. Send a new one.", recovery: .startAgain)
        case .wrongCode, .expired:
            problem = Problem(message: error.localizedDescription, isAboutCode: true)
        case .invalidRequest, .invalidEmail, .weakPassword:
            problem = Problem(message: error.localizedDescription)
        }
        code = ""
        submittedCode = nil
        codeFocusRequests += 1
    }

    /// "Try again" on the code step: the check if there's a reset to check against, otherwise
    /// the first request.
    func tryAgain() {
        if step == .code, hasChallenge { checkCode() } else { requestCode() }
    }

    // MARK: - New password

    /// Call when the second password field loses focus.
    func confirmationDidEnd() {
        if !confirmation.isEmpty { showsMismatch = true }
    }

    /// Saves the new password and signs in. Returns false when something typed needs fixing.
    @discardableResult
    func save() -> Bool {
        guard !isBusy, !isClosed, step == .newPassword, unfinished == nil, !needsNewReset,
              let challengeID, let ticket else { return true }
        showsPasswordErrors = true
        showsMismatch = true
        problem = nil
        guard passwordProblem == nil, mismatchProblem == nil else { return false }
        if let ticketDeadline, now() >= ticketDeadline {
            resetExpired()
            return true
        }
        let submission = PasswordResetSubmission(
            email: email, challengeID: challengeID, ticket: ticket, newPassword: newPassword
        )
        isSaving = true
        run { [client, session] in
            try await session.finishPasswordReset(submission, using: client)
        } finish: { $0.saveDidEnd($1) }
        return true
    }

    /// Picks up after `unfinished`, without the password being typed again.
    func retrySave() {
        guard !isBusy, !isClosed, unfinished != nil else { return }
        problem = nil
        isSaving = true
        run { [session] in try await session.retryPasswordReset() } finish: { $0.saveDidEnd($1) }
    }

    private func saveDidEnd(_ result: Result<PasswordResetResult, PasswordResetError>) {
        isSaving = false
        let wasUnconfirmed = unfinished == .unconfirmed
        switch result {
        case .success(.signedIn):
            clearChallenge()
            unfinished = nil
            outcome = .signedIn
        case .success(.signedInToAnotherAccount):
            clearChallenge()
            unfinished = nil
            outcome = .signedInToAnotherAccount
        case .success(.offline):
            unfinished = .unconfirmed
            problem = Problem(message: PasswordResetError.offline.localizedDescription, recovery: .tryAgain)
        case let .success(.signInFailed(passwordChanged, reason))
            where reason == .userDisabled || (passwordChanged && reason == .credentialsMismatch):
            clearSecrets()
            unfinished = .refused(passwordChanged: passwordChanged)
            problem = Problem(message: Self.refusalMessage(passwordChanged: passwordChanged, reason: reason))
        case let .success(.signInFailed(passwordChanged, _)):
            unfinished = passwordChanged ? .signIn : .unconfirmed
            problem = Problem(
                message: passwordChanged ? Self.signInFailedMessage : Self.unconfirmedMessage, recovery: .tryAgain
            )
            if passwordChanged {
                // The session keeps what a retry needs.
                clearSecrets()
            }
        case let .failure(error):
            unfinished = nil
            if wasUnconfirmed {
                // An earlier save may have gone through, so this can't say nothing changed.
                clearSecrets()
                problem = Problem(message: Self.endedUnconfirmedMessage, recovery: .startAgain)
                return
            }
            switch error {
            case .expired, .startAgain, .tooManyTries, .unauthorized:
                resetExpired()
            case let .rateLimited(retryAfter):
                // Too many tries, or something else is changing the account right now.
                let wait = retryAfter == nil ? "Wait a few minutes, then try again." : error.localizedDescription
                problem = Problem(message: "We can\u{2019}t change your password right now. \(wait)")
            case .weakPassword, .offline, .invalidEmail, .wrongCode:
                problem = Problem(message: error.localizedDescription)
            case .unavailable, .network, .invalidResponse, .invalidRequest:
                problem = Problem(message: "We couldn\u{2019}t change your password. Try again.")
            }
        }
    }

    private static func refusalMessage(passwordChanged: Bool, reason: SessionManager.AuthError) -> String {
        guard passwordChanged else { return reason.localizedDescription }
        if reason == .credentialsMismatch { return newPasswordRefusedMessage }
        return "Your password was changed. \(reason.localizedDescription)"
    }

    private func resetExpired() {
        clearSecrets()
        problem = Problem(message: Self.tookTooLongMessage, recovery: .startAgain)
    }

    // MARK: - Link

    /// Asks for the emailed link instead of a code.
    func requestLink() {
        guard !isBusy, !isClosed else { return }
        link = .sending
        let (session, email) = (session, email)
        let generation = generation
        pending = Task { [weak self] in
            var state = LinkState.requested
            do {
                try await session.sendPasswordReset(email: email)
            } catch SessionManager.AuthError.resetCooldown {
                state = .failed("Wait a moment before asking for another link.")
            } catch {
                state = .failed(error.localizedDescription)
            }
            guard let self, self.generation == generation else { return }
            self.link = state
        }
    }

    // MARK: - Helpers

    private static func sendingProblem(_ error: PasswordResetError) -> Problem {
        switch error {
        case .unavailable:
            Problem(message: "We can\u{2019}t send codes right now.", recovery: .tryAgain, offersLink: true)
        case .rateLimited:
            Problem(message: error.localizedDescription, recovery: .tryAgain, offersLink: true)
        case .tooManyTries:
            Problem(message: error.localizedDescription, recovery: .startAgain)
        case .expired, .startAgain:
            Problem(message: "This reset has ended. Send a new code.", recovery: .startAgain)
        case .invalidEmail, .unauthorized:
            Problem(message: error.localizedDescription)
        case .offline, .network, .invalidResponse, .invalidRequest, .weakPassword, .wrongCode:
            Problem(message: error.localizedDescription, recovery: .tryAgain)
        }
    }

    /// Runs one request and hands its result back, unless the reset has moved on since.
    private func run<Value: Sendable>(
        _ request: @escaping @MainActor () async throws -> Value,
        finish: @escaping @MainActor (PasswordResetModel, Result<Value, PasswordResetError>) -> Void
    ) {
        let generation = generation
        pending = Task { [weak self] in
            let result: Result<Value, PasswordResetError>
            do {
                result = .success(try await request())
            } catch {
                result = .failure(error as? PasswordResetError ?? .network)
            }
            guard let self, self.generation == generation else { return }
            finish(self, result)
        }
    }

    /// Drops whatever is in flight. A new password being saved still runs to its end in the
    /// session; only its reply is ignored here.
    private func ignoreReplies() {
        generation += 1
        pending?.cancel()
    }

    private func cancelRequests() {
        ignoreReplies()
        isSending = false
        isChecking = false
        isSaving = false
    }

    private func resetMessages() {
        problem = nil
        notice = nil
        link = .idle
    }

    private func clearSecrets() {
        clearChallenge()
        newPassword = ""
        confirmation = ""
    }

    /// Leaves the passwords to `close()`, so that the fields don't empty while the page leaves.
    private func clearChallenge() {
        code = ""
        submittedCode = nil
        showsPasswordErrors = false
        showsMismatch = false
        challengeID = nil
        ticket = nil
        ticketDeadline = nil
        resendDeadline = nil
        resendSeconds = nil
    }
}

extension PasswordResetModel: Hashable {
    nonisolated static func == (one: PasswordResetModel, other: PasswordResetModel) -> Bool { one === other }
    nonisolated func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

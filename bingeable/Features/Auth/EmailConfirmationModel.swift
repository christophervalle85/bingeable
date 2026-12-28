import Combine
import Foundation
import Observation

/// Drives the page that confirms an account's email or changes it: the address, the code and,
/// when it is needed, the password. What is typed here lives only while the page is open.
@Observable
@MainActor
final class EmailConfirmationModel: Identifiable {
    /// Where the page was opened from.
    enum Entry: Equatable {
        /// The email in Settings: confirming it, or changing it once it is confirmed.
        case account
        /// "Wrong email? Fix it" on the card.
        case newEmail
        /// The card, which has sent a code already.
        case code(EmailChallenge)
    }

    enum Step: Equatable {
        case confirm, newEmail, code, password
    }

    enum Field: Hashable {
        case password, email
    }

    /// A line shown under the form, and what the person can do about it.
    struct Problem: Equatable {
        enum Recovery: Equatable {
            /// Correct what was typed, or use the button that is there anyway.
            case edit
            /// Check the same code again.
            case tryAgain
            /// The code is over; the next one starts another request.
            case startAgain
        }

        let message: String
        var recovery = Recovery.edit
        /// Whether it is about the address the code should go to.
        var isAboutEmail = false
        /// Whether the code is no good. The connection or the service being down says nothing about it.
        var isAboutCode = false
    }

    /// What goes on once the password was entered on its own page.
    private enum PasswordUse: Equatable {
        /// The change was made, or may have been, and the account has to sign in again.
        case finishChange
        case checkCode
        case send
    }

    enum Outcome: Equatable {
        case confirmed
        /// The account has the new address, which is confirmed too. `wasConfirmed` is about the old one.
        case changed(wasConfirmed: Bool)

        var message: String {
            self == .changed(wasConfirmed: true) ? "Email changed." : "Email confirmed."
        }
    }

    static let codeLength = PasswordResetModel.codeLength
    static let wrongPasswordMessage = "That password isn\u{2019}t right."
    static let missingEmailMessage = "Enter your new email."
    static let failedChangeMessage = EmailConfirmationError.changeStopped(.failed).localizedDescription
    static let changingText = "Changing your email"
    static let longWaitText = AccountDeletionModel.longWaitText

    let id = UUID()
    /// The address the account had when the page opened.
    let accountAddress: String
    let wasConfirmed: Bool

    private(set) var step: Step
    /// The new address, with the same check and typo hint as on Create account.
    let address: CreateAccountModel
    var password = "" {
        didSet { if !password.isEmpty { passwordRefusal = nil } }
    }
    /// What the code field holds. `codeDidChange()` keeps it to at most eight ASCII digits.
    var code = ""

    private(set) var problem: Problem?
    /// Shown after a new code replaced an earlier one.
    private(set) var notice: String?
    /// Whether the page for the new address has a password field.
    private(set) var asksForPassword = false
    private(set) var isSending = false
    private(set) var isChecking = false
    /// While the typed password signs in on its own page.
    private(set) var isSigningIn = false
    /// A change has been running for a while.
    private(set) var isTakingLong = false
    /// Why "Sign out" didn't work.
    var signOutFailure: String?
    /// Set once, when there is nothing left to do and the page should close.
    private(set) var outcome: Outcome?

    /// What the newest code is for.
    private(set) var purpose = EmailCodePurpose.confirm
    /// How long the newest code works, in whole minutes.
    private(set) var codeMinutes = 0
    /// When another code can be requested. Fixed, so time spent in another app counts.
    private(set) var resendDeadline: ContinuousClock.Instant?
    /// Whole seconds left until `resendDeadline`; nil when a new code can be requested.
    private(set) var resendSeconds: Int?
    /// Bumped when the code field should take focus again.
    private(set) var codeFocusRequests = 0
    private(set) var isClosed = false

    private var showsFieldErrors = false
    private var passwordRefusal: String?
    /// What the server said about an address. Editing the address ends it.
    private var emailRefusal: (address: String, message: String)?
    private var passwordUse = PasswordUse.finishChange
    private var challenge: EmailChallenge?
    /// The code already sent, so the same eight digits are never sent twice on their own.
    private var submittedCode: String?
    /// A reply from an earlier generation is ignored.
    private var generation = 0

    /// The request in progress, for tests to wait on.
    @ObservationIgnored private(set) var pending: Task<Void, Never>?
    @ObservationIgnored private let firstStep: Step
    @ObservationIgnored private var accountChanges: AnyCancellable?
    @ObservationIgnored private let client: any EmailConfirming
    @ObservationIgnored private let session: SessionManager
    @ObservationIgnored private let now: @MainActor () -> ContinuousClock.Instant
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void

    init(
        entry: Entry,
        client: any EmailConfirming,
        domains: any EmailDomainChecking,
        session: SessionManager,
        now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        let account = session.accountEmail
        accountAddress = account?.address ?? ""
        wasConfirmed = account?.isConfirmed == true
        address = CreateAccountModel(domains: domains)
        firstStep = switch entry {
        // A change that was left at the password goes on there.
        case _ where session.isEmailChangeWaitingForPassword: .password
        case .account: account?.isConfirmed == true ? .newEmail : .confirm
        case .newEmail: .newEmail
        case .code: .code
        }
        step = firstStep
        self.client = client
        self.session = session
        self.now = now
        self.sleep = sleep
        if case let .code(challenge) = entry, firstStep == .code { accept(challenge) }
        if firstStep == .newEmail { asksForPassword = session.needsPassword(for: .sendCode) }

        let uid = session.authState.uid
        accountChanges = session.$authState.sink { [weak self] state in
            // Signed out, or someone else signed in: this page is about nobody's email then.
            if state.uid != uid { self?.close() }
        }
    }

    /// Covers the screen that holds the page being removed: nothing calls `close()` then, but
    /// nothing else keeps the model either. What was typed goes with it. A code that is being
    /// checked still is, because the session does that.
    isolated deinit {
        guard !isClosed else { return }
        pending?.cancel()
        address.pageDidClose()
        let session = session
        Task { await session.abandonEmailChange() }
    }

    // MARK: - What the screen reads

    var isBusy: Bool { isSending || isChecking || isSigningIn }
    /// Whether a code was sent, so there's something to type.
    var hasChallenge: Bool { challenge != nil }
    var canResend: Bool { hasChallenge && resendDeadline == nil && !isBusy }
    /// No more codes can be typed until another is sent.
    var needsNewCode: Bool { problem?.recovery == .startAgain }
    var isChange: Bool { purpose != .confirm }
    /// The address the newest code went to, as the server writes it.
    var codeAddress: String { address(for: purpose) }

    private func address(for purpose: EmailCodePurpose) -> String {
        if case let .change(address) = purpose { address } else { accountAddress }
    }

    /// Whether the account waits for its password after a change.
    var isFinishingChange: Bool { step == .password && passwordUse == .finishChange }
    /// Signs the account in again whatever happens, so it can't be stopped half way.
    var isChangingEmail: Bool { (isChecking && isChange) || (isSigningIn && passwordUse == .finishChange) }
    var isFirstStep: Bool { step == firstStep }

    var passwordError: String? {
        if let passwordRefusal { return passwordRefusal }
        guard showsFieldErrors, password.isEmpty else { return nil }
        return SessionManager.AuthError.missingPassword.localizedDescription
    }

    /// Why the new address can't be used. What the look-up says is in `address.emailAdvice`.
    var emailError: String? {
        if let emailRefusal, emailRefusal.address == address.email { return emailRefusal.message }
        guard showsFieldErrors, let problem = address.emailProblem else { return nil }
        return problem == .missing ? Self.missingEmailMessage : problem.message
    }

    var hasEmailError: Bool { emailError != nil || address.emailAdvice?.refusal != nil }

    // MARK: - Closing and going back

    /// Call whenever the page goes away, however it does. Forgets what was typed, ignores replies
    /// still on their way, and lets the session drop an unfinished change.
    @discardableResult
    func close() -> Task<Void, Never>? {
        guard !isClosed else { return nil }
        isClosed = true
        accountChanges = nil
        cancelRequests()
        clearCode()
        password = ""
        let session = session
        return Task { await session.abandonEmailChange() }
    }

    /// Closes the model once its page has slid out. Until then the page stays as it was left.
    func closeOnceOffScreen() {
        guard !isClosed else { return }
        ignoreReplies()
        Task {
            try? await Task.sleep(for: .milliseconds(700))
            close()
        }
    }

    /// Leaves an unfinished change by signing out, also while the account's session still works or
    /// nobody can say whether it does. Returns whether it worked; the page is closed then.
    @discardableResult
    func signOut() async -> Bool {
        guard !isClosed, !isBusy else { return isClosed }
        do {
            try await session.signOut()
        } catch {
            signOutFailure = error.localizedDescription
            return false
        }
        close()
        return true
    }

    /// The step Back goes to, or nil when it leaves the page.
    var previousStep: Step? {
        switch step {
        case .password: passwordUse == .finishChange ? nil : .code
        case .code where isChange: .newEmail
        case .code, .newEmail: firstStep == .confirm ? .confirm : nil
        case .confirm: nil
        }
    }

    func goBack() {
        guard let previousStep, !isChangingEmail else { return }
        cancelRequests()
        password = ""
        resetMessages()
        if previousStep == .code {
            // The digits are still there, or the code was over already.
            problem = Problem(
                message: EmailConfirmationError.signInAgain.localizedDescription,
                recovery: passwordUse == .checkCode ? .tryAgain : .startAgain
            )
        } else {
            clearCode()
        }
        open(previousStep)
    }

    /// "Wrong email? Fix it" and "Change email".
    func editEmail() {
        guard !isChangingEmail, !isClosed else { return }
        cancelRequests()
        resetMessages()
        clearCode()
        open(.newEmail)
    }

    private func open(_ next: Step) {
        if next == .newEmail {
            showsFieldErrors = false
            asksForPassword = session.needsPassword(for: .sendCode)
        }
        step = next
    }

    // MARK: - Sending

    /// Sends a code to the account's own address.
    func sendCode() {
        guard !isBusy, !isClosed, step == .confirm else { return }
        send(for: .confirm)
    }

    /// Checks the new address, signs in again if needed and sends a code to the address. Returns the
    /// field to correct first, if something is wrong already.
    @discardableResult
    func sendCodeToNewEmail() -> Field? {
        guard !isBusy, !isClosed, step == .newEmail else { return nil }
        resetMessages()
        showsFieldErrors = true
        if asksForPassword, password.isEmpty { return .password }
        if address.emailProblem != nil { return .email }
        if SignUpRules.normalizedEmail(address.email).lowercased() == accountAddress.lowercased() {
            refuseEmail(EmailConfirmationError.invalidEmail.localizedDescription)
            return .email
        }
        // What is there is complete. It isn't missing once it has been used.
        showsFieldErrors = false
        address.emailFieldWasLeft()
        let typedPassword = asksForPassword ? password : nil
        isSending = true
        run { [address, client, session] () -> EmailCodeSending? in
            var checked: String?
            _ = await address.create { email, _ in checked = email }
            try Task.checkCancellation()
            guard let checked else { return nil }
            if let typedPassword {
                try await session.signInAgain(password: typedPassword)
                try Task.checkCancellation()
            }
            return try await session.sendEmailCode(for: .change(to: checked), using: client)
        } finish: { [typed = address.email] model, result in
            model.isSending = false
            switch result {
            case .success(nil):
                // The look-up refused the address. The password wasn't used.
                break
            case let .success(sending?):
                model.password = ""
                model.sendingDidEnd(.success(sending), for: .change(to: typed))
            case let .failure(error):
                model.password = ""
                model.asksForPassword = model.session.needsPassword(for: .sendCode)
                model.sendingDidEnd(.failure(error), for: .change(to: typed))
            }
        }
        return nil
    }

    /// Another code after the last one was over: a new request for the same address.
    func startAgain() {
        guard !isBusy, !isClosed, step == .code else { return }
        if isChange, session.needsPassword(for: .sendCode) { return askForPassword(to: .send) }
        clearCode()
        send(for: purpose)
    }

    private func send(for purpose: EmailCodePurpose) {
        resetMessages()
        isSending = true
        run { [client, session] in
            try await session.sendEmailCode(for: purpose, using: client)
        } finish: { model, result in
            model.isSending = false
            model.sendingDidEnd(result, for: purpose)
        }
    }

    /// Asks for a new code for the same request.
    func resendCode() {
        guard canResend, !needsNewCode, let challenge else { return }
        resetMessages()
        isSending = true
        run { [client, session] in
            try await session.resendEmailCode(for: challenge, using: client)
        } finish: { model, result in
            model.isSending = false
            guard case let .failure(error) = result else {
                model.sendingDidEnd(result, for: challenge.purpose)
                if model.step == .code, model.outcome == nil { model.notice = PasswordResetModel.codeRenewedNotice }
                return
            }
            model.resendingFailed(error)
        }
    }

    private func sendingDidEnd(_ result: Result<EmailCodeSending, any Error>, for purpose: EmailCodePurpose) {
        switch result {
        case let .success(.sent(challenge)):
            resetMessages()
            accept(challenge)
            step = .code
        case .success(.alreadyConfirmed):
            finish(.confirmed)
        case let .failure(error):
            sendingFailed(error, for: purpose)
        }
    }

    /// `purpose` is what was asked for. The newest code can be for another address.
    private func sendingFailed(_ error: any Error, for purpose: EmailCodePurpose) {
        let target = address(for: purpose)
        if step == .newEmail {
            switch error {
            case let error as SessionManager.AuthError:
                return refusePassword(error)
            case EmailConfirmationError.signInAgain:
                asksForPassword = true
                passwordRefusal = error.localizedDescription
                return
            case _ where Self.isAboutEmail(error):
                return refuseEmail(Self.sendingMessage(for: error, address: target))
            default:
                break
            }
        } else if case EmailConfirmationError.signInAgain = error, purpose != .confirm {
            return askForPassword(to: .send)
        }
        problem = Problem(
            message: Self.sendingMessage(for: error, address: target),
            recovery: step == .code ? .startAgain : .edit,
            isAboutEmail: Self.isAboutEmail(error)
        )
    }

    private func resendingFailed(_ error: any Error) {
        let message = Self.sendingMessage(for: error, address: codeAddress)
        switch error as? EmailConfirmationError {
        case let .rateLimited(retryAfter?, nil) where retryAfter <= 60:
            // Asked a moment too soon; the button counts down again.
            setResendDeadline(after: retryAfter)
            // The last code still works, and nothing else would send digits that are complete.
            checkCode()
        case .signInAgain where isChange:
            askForPassword(to: .send)
        case .startAgain, .expired, .tooManyTries:
            clearCode()
            problem = Problem(message: message, recovery: .startAgain)
        case .sendFailed:
            // The earlier code doesn't work any more, and there is no newer one.
            code = ""
            submittedCode = nil
            problem = Problem(message: message)
        case let error:
            // The code sent earlier may still work, so the field and its digits stay.
            problem = Problem(
                message: error == .unavailable ? PasswordResetModel.resendUnavailableMessage : message,
                recovery: code.count == Self.codeLength ? .tryAgain : .edit
            )
            submitCodeIfComplete()
        }
    }

    private func accept(_ challenge: EmailChallenge) {
        clearCode()
        self.challenge = challenge
        purpose = challenge.purpose
        codeMinutes = Int(challenge.expiresIn / 60)
        setResendDeadline(after: challenge.resendIn)
        codeFocusRequests += 1
    }

    private static func isAboutEmail(_ error: any Error) -> Bool {
        switch error as? EmailConfirmationError {
        case .invalidEmail, .undeliverableDomain: true
        default: false
        }
    }

    /// What to say when no code went out. Names the domain that can't receive one.
    static func sendingMessage(for error: any Error, address: String) -> String {
        let domain = SignUpRules.emailDomain(address)
        switch error as? EmailConfirmationError {
        case .undeliverableDomain(.missing):
            guard let domain else { break }
            return "We can\u{2019}t find \(domain). Check your email for a typo."
        case .undeliverableDomain(.takesNoMail):
            guard let domain else { break }
            return "\(domain) can\u{2019}t receive email. Check your email for a typo."
        case .unavailable:
            return "We can\u{2019}t send codes right now. Try again later."
        default:
            break
        }
        return error.localizedDescription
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

    /// Call after every change to `code`. Sends the code when the eighth digit arrives.
    func codeDidChange() {
        if isChecking, let submittedCode {
            // The field is locked while a code is checked.
            if code != submittedCode { code = submittedCode }
            return
        }
        let digits = PasswordResetModel.digits(in: code)
        if digits != code { code = digits }
        guard digits != submittedCode else { return }
        submittedCode = nil
        if !digits.isEmpty, !needsNewCode { problem = nil }
        submitCodeIfComplete()
    }

    private func submitCodeIfComplete() {
        guard code.count == Self.codeLength, submittedCode != code else { return }
        checkCode()
    }

    /// Sends the typed code. Also the action behind "Try again" after a failed check.
    func checkCode() {
        guard !isBusy, !isClosed, !needsNewCode, step == .code,
              code.count == Self.codeLength, let challenge else { return }
        let code = code
        submittedCode = code
        resetMessages()
        isChecking = true
        if isChange { noteLongWait() }
        run { [client, session] in
            try await session.confirmEmail(code: code, for: challenge, using: client)
        } finish: { model, result in
            model.isChecking = false
            model.isTakingLong = false
            switch result {
            case let .success(result): model.checkDidEnd(result)
            case let .failure(error): model.codeWasRefused(error)
            }
        }
    }

    private func checkDidEnd(_ result: EmailConfirmationResult) {
        switch result {
        case .confirmed:
            finish(.confirmed)
        case .changed:
            finish(.changed(wasConfirmed: wasConfirmed))
        case .notChanged(.emailInUse):
            startOver(saying: EmailConfirmationError.emailInUse.localizedDescription, isAboutEmail: true)
        case .notChanged(.failed), .notChanged(.unclear):
            startOver(saying: Self.failedChangeMessage)
        case let .signInNeeded(reason):
            clearCode()
            askForPassword(to: .finishChange)
            // Nobody has typed a password yet, so it can't be a wrong one.
            if let reason, reason != .credentialsMismatch { refusePassword(reason) }
        }
    }

    private func codeWasRefused(_ error: any Error) {
        let message = error.localizedDescription
        switch error as? EmailConfirmationError {
        case .signInAgain:
            // Keeps the digits for when the password was entered.
            submittedCode = nil
            return askForPassword(to: .checkCode)
        case .emailInUse:
            return startOver(saying: message, isAboutEmail: true)
        case .unavailable:
            problem = Problem(message: "We can\u{2019}t check codes right now. Try again in a moment.", recovery: .tryAgain)
            return
        case .startAgain, .tooManyTries:
            problem = Problem(message: message, recovery: .startAgain)
        case .wrongCode, .expired:
            problem = Problem(message: message, isAboutCode: true)
        default:
            // Not about the code, so its digits stay.
            problem = Problem(message: message, recovery: .tryAgain)
            return
        }
        code = ""
        submittedCode = nil
        codeFocusRequests += 1
    }

    /// Back to the new address after a code that is used up although nothing changed.
    private func startOver(saying message: String, isAboutEmail: Bool = false) {
        clearCode()
        password = ""
        open(.newEmail)
        if isAboutEmail { refuseEmail(message) } else { problem = Problem(message: message) }
    }

    // MARK: - Password

    private func askForPassword(to use: PasswordUse) {
        resetMessages()
        showsFieldErrors = false
        password = ""
        passwordUse = use
        step = .password
    }

    /// Goes on with the password typed on its own page. Returns false when there is none.
    @discardableResult
    func submitPassword() -> Bool {
        guard !isBusy, !isClosed, step == .password else { return true }
        resetMessages()
        showsFieldErrors = true
        guard !password.isEmpty else { return false }
        let typedPassword = password
        password = ""
        // The empty field isn't a mistake while its password is used.
        showsFieldErrors = false
        isSigningIn = true
        if passwordUse == .finishChange {
            noteLongWait()
            run { [session] in
                try await session.finishEmailChange(password: typedPassword)
            } finish: { model, result in
                model.isSigningIn = false
                model.isTakingLong = false
                switch result {
                case let .success(.signInNeeded(reason)): model.refusePassword(reason ?? .unknown)
                case let .success(result): model.checkDidEnd(result)
                // Nothing to go on with, and the account is as it was.
                case .failure: model.startOver(saying: Self.failedChangeMessage)
                }
            }
        } else {
            run { [session] in
                try await session.signInAgain(password: typedPassword)
            } finish: { model, result in
                model.isSigningIn = false
                switch result {
                case .success:
                    model.step = .code
                    if model.passwordUse == .checkCode { model.checkCode() } else { model.startAgain() }
                case let .failure(error):
                    model.refusePassword(error as? SessionManager.AuthError ?? .unknown)
                }
            }
        }
        return true
    }

    private func refusePassword(_ error: SessionManager.AuthError) {
        switch error {
        case .credentialsMismatch: passwordRefusal = Self.wrongPasswordMessage
        case .missingPassword: passwordRefusal = error.localizedDescription
        default: problem = Problem(message: error.localizedDescription)
        }
    }

    private func refuseEmail(_ message: String) {
        emailRefusal = (address.email, message)
    }

    // MARK: - Helpers

    private func finish(_ outcome: Outcome) {
        clearCode()
        password = ""
        self.outcome = outcome
    }

    /// A change can take a while, and can't be left meanwhile.
    private func noteLongWait() {
        let generation = generation
        Task { [weak self, sleep] in
            try? await sleep(AccountDeletionModel.longWait)
            guard let self, self.generation == generation, isChangingEmail else { return }
            isTakingLong = true
        }
    }

    /// Runs one request and hands its result back, unless the page has moved on since.
    private func run<Value: Sendable>(
        _ request: @escaping @MainActor () async throws -> Value,
        finish: @escaping @MainActor (EmailConfirmationModel, Result<Value, any Error>) -> Void
    ) {
        let generation = generation
        pending = Task { [weak self] in
            let result: Result<Value, any Error>
            do {
                result = .success(try await request())
            } catch {
                result = .failure(error)
            }
            guard let self, self.generation == generation else { return }
            if case let .failure(error) = result, error is CancellationError {
                // Stopped on purpose, so there is nothing to say.
                cancelRequests()
                return
            }
            finish(self, result)
        }
    }

    /// Drops whatever is in flight. A change of email still runs to its end in the session; only
    /// its reply is ignored here.
    private func ignoreReplies() {
        generation += 1
        pending?.cancel()
        address.pageDidClose()
    }

    private func cancelRequests() {
        ignoreReplies()
        if !isClosed { address.pageDidOpen() }
        isSending = false
        isChecking = false
        isSigningIn = false
        isTakingLong = false
    }

    private func resetMessages() {
        problem = nil
        notice = nil
        passwordRefusal = nil
        emailRefusal = nil
    }

    private func clearCode() {
        code = ""
        submittedCode = nil
        challenge = nil
        resendDeadline = nil
        resendSeconds = nil
    }
}

extension EmailConfirmationModel: Hashable {
    nonisolated static func == (one: EmailConfirmationModel, other: EmailConfirmationModel) -> Bool { one === other }
    nonisolated func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

private extension SessionManager.AuthState {
    var uid: String? {
        if case let .signedIn(uid, _) = self { uid } else { nil }
    }
}

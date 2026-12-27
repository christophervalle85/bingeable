import Foundation
import Observation

/// Drives Create account. The domain of the email is looked up once the person leaves the field,
/// and an address that can't receive email makes no account.
@Observable
@MainActor
final class CreateAccountModel {
    enum Field: Hashable { case email, password }

    /// What to correct first, and what VoiceOver says about it unless that is heard anyway.
    struct Problem: Equatable {
        let field: Field
        var announcement: String?
    }

    /// The line under the email field. Never both parts missing.
    struct EmailAdvice: Equatable {
        /// Why this address can't have an account.
        let refusal: String?
        /// The address that was probably meant.
        let suggestion: String?

        /// The words before the suggestion, or everything without one.
        var lead: String {
            [refusal, suggestion == nil ? "Check your email for a typo." : "Did you mean"]
                .compactMap(\.self).joined(separator: " ")
        }

        var text: String {
            suggestion.map { "\(lead) \($0)?" } ?? lead
        }
    }

    var email = "" {
        didSet { if email != oldValue { emailDidChange() } }
    }
    var password = ""
    /// Field errors show after the first Create account tap, then follow the typing.
    private(set) var showsFieldErrors = false
    private(set) var errorMessage: String?
    private(set) var isLoading = false
    /// The address the server refused, and why.
    private var serverRefusal: (email: String, message: String)?

    /// Whether the email has been left since it was last edited. Nothing is said about it before.
    private var hasLeftEmail = false
    /// The last answer by domain, for as long as the page is open. Only accepted ones are final.
    private var verdicts: [String: EmailDomainVerdict] = [:]
    private var isClosed = false

    @ObservationIgnored private let domains: any EmailDomainChecking
    @ObservationIgnored private var lookup: (domain: String, task: Task<Void, Never>)?

    init(domains: any EmailDomainChecking) {
        self.domains = domains
    }

    var emailProblem: SignUpRules.EmailProblem? { SignUpRules.emailProblem(email) }
    var passwordProblem: SignUpRules.PasswordProblem? { SignUpRules.passwordProblem(password, email: email) }

    /// Why the server refused this email. Editing the email ends it.
    var emailRefusal: String? {
        serverRefusal.flatMap { $0.email == email ? $0.message : nil }
    }

    /// Whether an error on the page is about the email.
    var hasEmailError: Bool {
        (showsFieldErrors && emailProblem != nil) || emailRefusal != nil || emailAdvice?.refusal != nil
    }

    var emailAdvice: EmailAdvice? {
        guard hasLeftEmail, let domain = SignUpRules.emailDomain(email) else { return nil }
        let refusal: String? = switch verdicts[domain] {
        case .notFound: "We can\u{2019}t find \(domain)."
        case .takesNoMail: "\(domain) can\u{2019}t receive email."
        case .accepted, nil: nil
        }
        let suggestion = EmailTypo.suggestion(for: email)
        return refusal == nil && suggestion == nil ? nil : EmailAdvice(refusal: refusal, suggestion: suggestion)
    }

    // MARK: - Email

    /// Call when the focus moves away from the email.
    func emailFieldWasLeft() {
        guard !isClosed, let domain = SignUpRules.emailDomain(email) else { return }
        hasLeftEmail = true
        // A refused domain is asked about again, and stays refused until the new answer.
        guard verdicts[domain] != .accepted, lookup == nil else { return }
        let task = Task { [weak self, domains] in
            let verdict = await domains.verdict(on: domain)
            // Cancelled when the domain was edited or the page closed.
            guard !Task.isCancelled, let self else { return }
            self.verdicts[domain] = verdict
            self.lookup = nil
        }
        lookup = (domain, task)
    }

    func useSuggestion() {
        guard !isLoading, let suggestion = emailAdvice?.suggestion else { return }
        email = suggestion
        emailFieldWasLeft()
    }

    private func emailDidChange() {
        hasLeftEmail = false
        if let lookup, lookup.domain != SignUpRules.emailDomain(email) { cancelLookup() }
    }

    private func cancelLookup() {
        lookup?.task.cancel()
        lookup = nil
    }

    // MARK: - Page

    func pageDidOpen() {
        isClosed = false
    }

    /// Ends a running lookup. An account that is still waiting for it isn't created.
    func pageDidClose() {
        isClosed = true
        cancelLookup()
    }

    // MARK: - Create account

    /// Call on Create account, before `create`. Nil if everything known so far is right.
    func checkFields() -> Problem? {
        showsFieldErrors = true
        errorMessage = nil
        serverRefusal = nil
        if let emailProblem { return Problem(field: .email, announcement: emailProblem.message) }
        let earlierAdvice = emailAdvice
        emailFieldWasLeft()
        if let passwordProblem {
            return refusal(since: earlierAdvice) ?? Problem(field: .password, announcement: passwordProblem.message)
        }
        return nil
    }

    /// The refusal as something to correct. A new message is read anyway, but one that was there
    /// already has to be announced again.
    private func refusal(since earlierAdvice: EmailAdvice?) -> Problem? {
        guard let advice = emailAdvice, advice.refusal != nil else { return nil }
        return Problem(field: .email, announcement: advice == earlierAdvice ? advice.text : nil)
    }

    /// Waits for a running lookup, then signs up. Returns what stopped it, if that can be corrected.
    func create(signUp: (_ email: String, _ password: String) async throws -> Void) async -> Problem? {
        guard !isLoading else { return nil }
        isLoading = true
        defer { isLoading = false }
        let typedEmail = email, typedPassword = password, earlierAdvice = emailAdvice
        await lookup?.task.value
        // Edited or left while it waited: nothing is sent until the next tap.
        guard !isClosed, hasLeftEmail, email == typedEmail, password == typedPassword else { return nil }
        if let refusal = refusal(since: earlierAdvice) { return refusal }
        do {
            try await signUp(SignUpRules.normalizedEmail(typedEmail), typedPassword)
        } catch {
            switch error as? SessionManager.AuthError {
            case .invalidEmail, .emailAlreadyInUse: serverRefusal = (typedEmail, error.localizedDescription)
            default: errorMessage = error.localizedDescription
            }
        }
        return nil
    }
}

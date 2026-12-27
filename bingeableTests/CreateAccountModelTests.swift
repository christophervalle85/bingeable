import Foundation
import Synchronization
import Testing
@testable import bingeable

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct CreateAccountModelTests {
    private let domains = FakeDomains()
    private let model: CreateAccountModel

    init() {
        model = CreateAccountModel(domains: domains)
        model.password = "a quiet evening"
    }

    /// Types an email, leaves the field and lets the lookup answer.
    private func enter(_ email: String, _ verdict: EmailDomainVerdict) async {
        model.email = email
        model.emailFieldWasLeft()
        await answer(verdict)
    }

    private func answer(_ verdict: EmailDomainVerdict) async {
        await domains.waitForQuestion()
        domains.answer(verdict)
        await settle()
    }

    private func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }

    /// Taps Create account while a lookup has to answer first.
    private func startCreating() -> (accounts: Accounts, task: Task<CreateAccountModel.Problem?, Never>) {
        #expect(model.checkFields() == nil)
        let accounts = Accounts()
        return (accounts, Task { await model.create { email, _ in accounts.emails.append(email) } })
    }

    /// Taps Create account and returns what was signed up.
    private func create() async -> (accounts: [String], problem: CreateAccountModel.Problem?) {
        if let problem = model.checkFields() { return ([], problem) }
        var accounts: [String] = []
        let problem = await model.create { email, _ in accounts.append(email) }
        return (accounts, problem)
    }

    // MARK: Under the field

    @Test("A domain that doesn't exist is named once the field is left, and editing clears it")
    func notFound() async {
        model.email = "rita@totally-fake.zz"
        await settle()
        #expect(domains.asked.isEmpty, "Nothing is looked up while typing.")
        model.emailFieldWasLeft()
        #expect(model.emailAdvice == nil)
        await answer(.notFound)
        #expect(model.emailAdvice?.text == "We can\u{2019}t find totally-fake.zz. Check your email for a typo.")
        #expect(model.emailAdvice?.suggestion == nil)

        model.email = "rita@totally-fake.z"
        #expect(model.emailAdvice == nil)
        model.email = "rita@totally-fake.zz"
        #expect(model.emailAdvice == nil, "Not again before the field is left")
    }

    @Test("A domain that takes no email has its own message")
    func takesNoMail() async {
        await enter("rita@Example.com", .takesNoMail)
        #expect(model.emailAdvice?.text == "example.com can\u{2019}t receive email. Check your email for a typo.")
    }

    @Test("The hint is there at once, and using it changes only the domain")
    func hint() async {
        model.email = "Sam.Rivera@gmial.com"
        #expect(model.emailAdvice == nil, "Not while typing")
        model.emailFieldWasLeft()
        #expect(model.emailAdvice?.text == "Did you mean Sam.Rivera@gmail.com?")
        #expect(model.emailAdvice?.refusal == nil)
        #expect(model.email == "Sam.Rivera@gmial.com", "Never changed by itself")
        await domains.waitForQuestion()

        model.useSuggestion()
        #expect(model.email == "Sam.Rivera@gmail.com")
        #expect(model.emailAdvice == nil)
        await answer(.accepted)
        #expect(domains.asked == ["gmial.com", "gmail.com"])
        #expect(domains.cancelled == ["gmial.com"])
        #expect(model.emailAdvice == nil)
    }

    @Test("When both apply, one message has the reason and the address to use instead")
    func refusedWithHint() async {
        await enter("sam@gmail.con", .notFound)
        #expect(model.emailAdvice?.text == "We can\u{2019}t find gmail.con. Did you mean sam@gmail.com?")
        #expect(model.emailAdvice?.suggestion == "sam@gmail.com")
    }

    @Test("An accepted domain is looked up once while the page is open")
    func remembersAccepted() async {
        await enter("rita@shows.example", .accepted)
        model.email = "rita.b@shows.example"
        model.emailFieldWasLeft()
        await settle()
        #expect(await create().accounts == ["rita.b@shows.example"])
        #expect(domains.asked == ["shows.example"])
    }

    @Test("A refused domain is looked up again, and its message stays until the answer")
    func asksAgain() async {
        await enter("rita@totally-fake.zz", .notFound)
        model.emailFieldWasLeft()
        await domains.waitForQuestion()
        #expect(model.emailAdvice?.refusal != nil)
        await answer(.accepted)
        #expect(model.emailAdvice == nil)
        #expect(domains.asked == ["totally-fake.zz", "totally-fake.zz"])
    }

    @Test("Editing only the name keeps the lookup going")
    func editingTheName() async {
        model.email = "rita@totally-fake.zz"
        model.emailFieldWasLeft()
        await domains.waitForQuestion()
        model.email = "rita.b@totally-fake.zz"
        model.emailFieldWasLeft()
        await answer(.notFound)
        #expect(model.emailAdvice?.refusal != nil)
        #expect(domains.asked == ["totally-fake.zz"])
        #expect(domains.cancelled.isEmpty)
    }

    @Test("A late answer about an earlier domain says nothing about the new one")
    func lateAnswer() async {
        domains.ignoresCancelling = true
        model.email = "rita@totally-fake.zz"
        model.emailFieldWasLeft()
        await domains.waitForQuestion()
        model.email = "rita@shows.example"
        model.emailFieldWasLeft()
        await domains.waitForQuestion(2)
        domains.answer(.notFound)
        await settle()
        #expect(model.emailAdvice == nil)
        domains.answer(.accepted)
        await settle()
        #expect(model.emailAdvice == nil)
        #expect(await create().accounts == ["rita@shows.example"])
    }

    // MARK: Create account

    @Test("A refused address makes no account, and asks to correct the email")
    func refused() async {
        await enter("rita@totally-fake.zz", .notFound)
        let (accounts, creating) = startCreating()
        await domains.waitForQuestion()
        await settle()
        #expect(model.isLoading)
        #expect(model.emailAdvice?.refusal != nil, "The message stays while it is looked up again.")
        domains.answer(.notFound)
        let problem = await creating.value
        #expect(problem?.field == .email)
        #expect(problem?.announcement == model.emailAdvice?.text, "It was there already, so it is read again.")
        #expect(problem?.announcement != nil)
        #expect(accounts.emails.isEmpty)
        #expect(!model.isLoading)
    }

    @Test("A domain that was refused by mistake makes the account at the next tap")
    func refusedThenAccepted() async {
        await enter("rita@shows.example", .notFound)
        let (accounts, creating) = startCreating()
        await answer(.accepted)
        #expect(await creating.value == nil)
        #expect(accounts.emails == ["rita@shows.example"])
        #expect(model.emailAdvice == nil)
    }

    @Test("Two quick taps make one account")
    func twoTaps() async {
        model.email = "sam@shows.example"
        let first = startCreating(), second = startCreating()
        await answer(.accepted)
        #expect(await first.task.value == nil)
        #expect(await second.task.value == nil)
        #expect(first.accounts.emails + second.accounts.emails == ["sam@shows.example"])
        #expect(domains.asked == ["shows.example"])
        #expect(!model.isLoading)
    }

    @Test("The suggestion does nothing while the account is being made")
    func suggestionWhileBusy() async {
        model.email = "sam@gmial.com"
        let (accounts, creating) = startCreating()
        await domains.waitForQuestion()
        await settle()
        #expect(model.isLoading)
        #expect(model.emailAdvice?.suggestion == "sam@gmail.com")
        model.useSuggestion()
        #expect(model.email == "sam@gmial.com")
        await answer(.accepted)
        #expect(await creating.value == nil)
        #expect(accounts.emails == ["sam@gmial.com"])
        #expect(domains.asked == ["gmial.com"])
    }

    @Test("Create account waits for the lookup, also when the field was never left")
    func waits() async {
        model.email = "rita@totally-fake.zz"
        let (accounts, creating) = startCreating()
        await domains.waitForQuestion()
        await settle()
        #expect(model.isLoading)
        #expect(accounts.emails.isEmpty)
        domains.answer(.notFound)
        #expect(await creating.value == CreateAccountModel.Problem(field: .email))
        #expect(accounts.emails.isEmpty)
        #expect(!model.isLoading)
        #expect(model.emailAdvice?.refusal != nil)
    }

    @Test("An accepted address makes the account, hint or not")
    func accepted() async {
        await enter(" sam@gmial.com ", .accepted)
        #expect(model.emailAdvice?.suggestion == "sam@gmail.com")
        #expect(await create().accounts == ["sam@gmial.com"])
    }

    @Test("What is edited while it waits isn't sent")
    func editedWhileWaiting() async {
        model.email = "sam@shows.example"
        let (accounts, creating) = startCreating()
        await domains.waitForQuestion()
        await settle()
        model.email = "sam@other.example"
        #expect(await creating.value == nil)
        #expect(accounts.emails.isEmpty)
        #expect(!model.isLoading)
    }

    @Test("Leaving the page ends the lookup and makes no account")
    func leaving() async {
        model.email = "sam@shows.example"
        let (accounts, creating) = startCreating()
        await domains.waitForQuestion()
        await settle()
        model.pageDidClose()
        #expect(await creating.value == nil)
        #expect(accounts.emails.isEmpty)
        #expect(domains.cancelled == ["shows.example"])
        model.emailFieldWasLeft()
        await settle()
        #expect(domains.asked.count == 1, "The keyboard closing with the page asks nothing.")
    }

    @Test("The shape of the email and the password come before any account")
    func fieldErrors() async {
        model.email = "sam"
        #expect(!model.hasEmailError, "Not before the first tap")
        #expect(await create().problem == .init(field: .email, announcement: "Enter an email like name@example.com."))
        #expect(model.showsFieldErrors)
        #expect(model.hasEmailError)
        #expect(domains.asked.isEmpty)
        model.email = "sam@shows.example"
        #expect(!model.hasEmailError)
        model.password = "short"
        #expect(await create().problem == .init(field: .password, announcement: "Use at least 8 characters."))
        #expect(!model.hasEmailError, "This one is about the password.")
        await answer(.notFound)
        #expect(model.hasEmailError)
        #expect(await create().problem == .init(field: .email, announcement: model.emailAdvice?.text), "The first of the two")
    }

    @Test("Why signing up failed is shown until the next tap")
    func failure() async {
        await enter("sam@shows.example", .accepted)
        #expect(model.checkFields() == nil)
        let error = URLError(.notConnectedToInternet)
        #expect(await model.create { _, _ in throw error } == nil)
        #expect(model.errorMessage == error.localizedDescription)
        #expect(!model.hasEmailError)
        #expect(await create().accounts == ["sam@shows.example"])
        #expect(model.errorMessage == nil)
    }

    @Test("What the server says about the address stands under the email until it is edited", arguments: [
        SessionManager.AuthError.emailAlreadyInUse, .invalidEmail,
    ])
    func refusedByTheServer(error: SessionManager.AuthError) async {
        await enter("sam@shows.example", .accepted)
        #expect(model.checkFields() == nil)
        #expect(await model.create { _, _ in throw error } == nil)
        #expect(model.emailRefusal == error.localizedDescription)
        #expect(model.errorMessage == nil, "Not a second time above the button")
        #expect(model.hasEmailError)
        model.email = "sam.rivera@shows.example"
        #expect(model.emailRefusal == nil)
        #expect(!model.hasEmailError)
        model.email = "sam@shows.example"
        #expect(model.checkFields() == nil)
        #expect(model.emailRefusal == nil, "Another try starts without it.")
        #expect(!model.hasEmailError)
    }
}

@MainActor
private final class Accounts {
    var emails: [String] = []
}

/// Holds each lookup until the test answers it, oldest first.
private nonisolated final class FakeDomains: EmailDomainChecking {
    private struct State {
        var asked: [String] = []
        var cancelled: [String] = []
        var waiting: [(domain: String, continuation: CheckedContinuation<EmailDomainVerdict, Never>)] = []
        var ignoresCancelling = false
    }

    private let state = Mutex(State())

    var asked: [String] { state.withLock { $0.asked } }
    var cancelled: [String] { state.withLock { $0.cancelled } }
    var ignoresCancelling: Bool {
        get { state.withLock { $0.ignoresCancelling } }
        set { state.withLock { $0.ignoresCancelling = newValue } }
    }

    func verdict(on domain: String) async -> EmailDomainVerdict {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                state.withLock {
                    $0.asked.append(domain)
                    $0.waiting.append((domain, continuation))
                }
            }
        } onCancel: {
            let stopped = state.withLock { state -> CheckedContinuation<EmailDomainVerdict, Never>? in
                guard !state.ignoresCancelling else { return nil }
                state.cancelled.append(domain)
                guard let index = state.waiting.firstIndex(where: { $0.domain == domain }) else { return nil }
                return state.waiting.remove(at: index).continuation
            }
            stopped?.resume(returning: .accepted)
        }
    }

    func answer(_ verdict: EmailDomainVerdict) {
        state.withLock { $0.waiting.isEmpty ? nil : $0.waiting.removeFirst() }?.continuation.resume(returning: verdict)
    }

    /// Records an issue if the lookup isn't asked for within five seconds.
    func waitForQuestion(_ count: Int = 1, sourceLocation: SourceLocation = #_sourceLocation) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while state.withLock({ $0.waiting.count }) < count {
            guard ContinuousClock.now < deadline, !Task.isCancelled else {
                Issue.record("The domain wasn't looked up", sourceLocation: sourceLocation)
                return
            }
            await Task.yield()
        }
    }
}

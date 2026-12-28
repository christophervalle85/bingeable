import SwiftUI
import Testing
import UIKit
@testable import bingeable

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct EmailConfirmationModelTests {
    // MARK: - Where it starts

    @Test("An unconfirmed address is shown before anything is sent")
    func startsAtTheAddress() async throws {
        let page = try await Page.open()
        #expect(page.model.step == .confirm)
        #expect(page.model.accountAddress == Fixture.oldAddress)
        #expect(!page.model.wasConfirmed)
        await page.settle()
        #expect(page.service.calls.isEmpty)
    }

    @Test("A confirmed address can only be changed")
    func startsAtTheNewAddress() async throws {
        let page = try await Page.open(isConfirmed: true)
        #expect(page.model.step == .newEmail)
        #expect(page.model.wasConfirmed)
        #expect(page.model.previousStep == nil)
    }

    @Test("A change that was left at the password goes on there", arguments: [EmailConfirmationModel.Entry.account, .newEmail])
    func rebuiltPage(entry: EmailConfirmationModel.Entry) async throws {
        let fixture = try await Fixture.signedIn()
        _ = try await fixture.leaveChangeUnfinished()
        let page = Page(fixture, entry: entry)
        #expect(page.model.step == .password)
        #expect(page.model.isFinishingChange)
        page.model.password = Fixture.password
        page.model.submitPassword()
        await page.settle()
        #expect(page.model.outcome == .changed(wasConfirmed: false))
    }

    // MARK: - Confirming

    @Test("The last digit confirms the email by itself")
    func confirms() async throws {
        let page = try await Page.open()
        page.model.sendCode()
        #expect(page.model.isSending)
        await page.settle()
        #expect(page.model.step == .code)
        #expect(page.model.codeAddress == Fixture.oldAddress)
        #expect(page.model.codeMinutes == 10)
        page.type("1234 567")
        #expect(page.model.code == "1234567")
        #expect(!page.model.isChecking)
        page.type("12345678")
        #expect(page.model.isChecking)
        await page.settle()
        #expect(page.model.outcome == .confirmed)
        #expect(EmailConfirmationModel.Outcome.confirmed.message == "Email confirmed.")
        #expect(page.fixture.session.accountEmail?.isConfirmed == true)
        #expect(page.service.calls == ["send confirm", "check 12345678"])
        page.expectNoSecrets()
    }

    @Test("Nothing is left to do when it was confirmed elsewhere")
    func alreadyConfirmed() async throws {
        let page = try await Page.open()
        page.service.isAlreadyConfirmed = true
        page.model.sendCode()
        await page.settle()
        #expect(page.model.outcome == .confirmed)
    }

    @Test("When no code goes out, the page says why and stays", arguments: [
        (EmailConfirmationError.dailyLimit, "We can\u{2019}t send codes right now. Try again tomorrow."),
        (.unavailable, "We can\u{2019}t send codes right now. Try again later."),
        (.sendFailed, "We couldn\u{2019}t send the code. Try again."),
        (.offline, "You\u{2019}re offline. Check your connection and try again."),
        (.rateLimited(retryAfter: 3600, longWait: .tomorrow), "We can\u{2019}t do that right now. Try again tomorrow."),
        (.undeliverableDomain(.missing), "We can\u{2019}t find example.com. Check your email for a typo."),
        (.undeliverableDomain(.takesNoMail), "example.com can\u{2019}t receive email. Check your email for a typo.")
    ])
    func sendingFails(error: EmailConfirmationError, message: String) async throws {
        let page = try await Page.open()
        page.service.errors = [error]
        page.model.sendCode()
        await page.settle()
        #expect(page.model.step == .confirm)
        #expect(page.model.problem?.message == message)
        #expect(page.model.problem?.isAboutEmail == error.isAboutTheDomain)
        #expect(!page.model.isBusy)
        page.model.sendCode()
        #expect(page.model.problem == nil)
        await page.settle()
        #expect(page.model.step == .code)
    }

    // MARK: - The code

    @Test("A code that is no good clears the field for the next one", arguments: [
        (EmailConfirmationError.wrongCode(attemptsLeft: 4), "That code isn\u{2019}t right. 4 tries left."),
        (.expired, "That code has expired. Send a new one.")
    ])
    func codeIsWrong(error: EmailConfirmationError, message: String) async throws {
        let page = try await Page.atCode()
        page.service.errors = [error]
        let focusRequests = page.model.codeFocusRequests
        page.type("11111111")
        await page.settle()
        #expect(page.model.problem?.message == message)
        #expect(page.model.problem?.recovery == .edit)
        #expect(page.model.problem?.isAboutCode == true)
        #expect(page.model.code.isEmpty)
        #expect(page.model.codeFocusRequests == focusRequests + 1)
        page.type("1")
        #expect(page.model.problem == nil)
        page.type("12345678")
        await page.settle()
        #expect(page.model.outcome == .confirmed)
    }

    @Test("Trouble that isn't about the code keeps its digits", arguments: [
        EmailConfirmationError.offline, .network, .invalidResponse, .unavailable, .unauthorized,
        .rateLimited(retryAfter: 40, longWait: nil)
    ])
    func keepsDigits(error: EmailConfirmationError) async throws {
        let page = try await Page.atCode()
        page.service.errors = [error]
        page.type("12345678")
        await page.settle()
        #expect(page.model.code == "12345678")
        #expect(page.model.problem?.recovery == .tryAgain)
        #expect(page.model.problem?.isAboutCode == false)
        // The digits aren't sent again on their own.
        page.model.codeDidChange()
        #expect(!page.model.isChecking)
        page.model.checkCode()
        await page.settle()
        #expect(page.model.outcome == .confirmed)
    }

    @Test("A code that is over gives way to a new one", arguments: [EmailConfirmationError.tooManyTries, .startAgain])
    func codeIsOver(error: EmailConfirmationError) async throws {
        let page = try await Page.atCode()
        page.service.errors = [error, EmailConfirmationError.dailyLimit]
        page.type("11111111")
        await page.settle()
        #expect(page.model.needsNewCode)
        #expect(!page.model.canResend)
        page.type("12345678")
        #expect(!page.model.isChecking)

        page.model.startAgain()
        await page.settle()
        #expect(page.model.step == .code)
        #expect(page.model.problem == .init(message: EmailConfirmationError.dailyLimit.localizedDescription, recovery: .startAgain))
        page.model.startAgain()
        await page.settle()
        #expect(page.model.problem == nil)
        #expect(page.model.hasChallenge)
        #expect(page.service.calls.suffix(2) == ["send confirm", "send confirm"])
    }

    @Test("Another code can be asked for after the countdown")
    func resends() async throws {
        let page = try await Page.atCode()
        #expect(page.model.resendSeconds == 60)
        page.model.resendCode()
        #expect(!page.model.isSending)
        page.fixture.clock.advance(12.5)
        #expect(page.model.refreshCountdown())
        #expect(page.model.resendSeconds == 48)
        page.fixture.clock.advance(60)
        #expect(!page.model.refreshCountdown())
        #expect(page.model.canResend)
        page.type("1234")
        page.model.resendCode()
        await page.settle()
        #expect(page.service.calls.last == "send confirm again ch-1")
        #expect(page.model.notice == "Use the code in the newest email.")
        #expect(page.model.code.isEmpty)
        #expect(page.model.resendSeconds == 60)
    }

    @Test("When a new code can't be sent, what was typed for the last one stays", arguments: [
        (EmailConfirmationError.unavailable, "We can\u{2019}t send a new code right now. The last one may still work."),
        (.dailyLimit, "We can\u{2019}t send codes right now. Try again tomorrow."),
        (.offline, "You\u{2019}re offline. Check your connection and try again.")
    ])
    func resendFails(error: EmailConfirmationError, message: String) async throws {
        let page = try await Page.atCode()
        page.waitToResend()
        page.type("1234")
        page.service.errors = [error]
        page.model.resendCode()
        await page.settle()
        #expect(page.model.problem == .init(message: message))
        #expect(page.model.code == "1234")
        page.type("12345678")
        await page.settle()
        #expect(page.model.outcome == .confirmed)
    }

    @Test("A new code that wasn't sent ended the last one, so its digits go")
    func resendIsLost() async throws {
        let page = try await Page.atCode()
        page.waitToResend()
        page.type("1234")
        page.service.errors = [EmailConfirmationError.sendFailed]
        page.model.resendCode()
        await page.settle()
        #expect(page.model.problem?.message == "We couldn\u{2019}t send the code. Try again.")
        #expect(page.model.code.isEmpty)
        #expect(page.model.canResend)
    }

    @Test("Asked a moment too soon, the countdown starts over without an error")
    func resendIsEarly() async throws {
        let page = try await Page.atCode()
        page.waitToResend()
        page.service.errors = [EmailConfirmationError.rateLimited(retryAfter: 20, longWait: nil)]
        page.model.resendCode()
        await page.settle()
        #expect(page.model.problem == nil)
        #expect(page.model.resendSeconds == 20)
    }

    @Test("Digits that were complete by then are checked, because nothing else would send them", arguments: [false, true])
    func resendIsEarlyWithDigits(wasTriedBefore: Bool) async throws {
        let page = try await Page.atCode()
        page.waitToResend()
        let gate = Gate()
        if wasTriedBefore {
            page.service.errors = [EmailConfirmationError.offline]
            page.type("12345678")
            await page.settle()
            #expect(page.model.problem?.recovery == .tryAgain)
        }
        page.service.errors = [EmailConfirmationError.rateLimited(retryAfter: 20, longWait: nil)]
        page.service.onCall = { await gate.wait() }
        page.model.resendCode()
        await gate.waitUntilHeld()
        page.type("12345678")
        #expect(!page.model.isChecking)
        gate.open()
        await page.settle()
        await page.settle()
        #expect(page.model.outcome == .confirmed)
        #expect(page.service.calls.last == "check 12345678")
    }

    @Test("A new code that can't come any more ends the last one and offers another", arguments: [
        EmailConfirmationError.startAgain, .expired, .tooManyTries
    ])
    func resendIsRefused(error: EmailConfirmationError) async throws {
        let page = try await Page.atCode()
        page.waitToResend()
        page.type("1234")
        page.service.errors = [error]
        page.model.resendCode()
        await page.settle()
        #expect(page.model.step == .code)
        #expect(page.model.problem == .init(message: error.localizedDescription, recovery: .startAgain))
        page.expectNoSecrets()
        page.model.startAgain()
        await page.settle()
        #expect(page.model.hasChallenge)
        #expect(page.service.calls.last == "send confirm")
    }

    @Test("A new code for a change can need the password first")
    func resendNeedsPassword() async throws {
        let page = try await Page.atChangeCode()
        page.waitToResend()
        page.service.errors = [EmailConfirmationError.signInAgain]
        page.model.resendCode()
        await page.settle()
        #expect(page.model.step == .password)
        #expect(!page.model.isFinishingChange)
        page.model.password = Fixture.password
        page.model.submitPassword()
        await page.settle()
        await page.settle()
        #expect(page.model.step == .code)
        #expect(page.model.hasChallenge)
        #expect(page.service.calls.last == "send change \(Fixture.newAddress)")
    }

    @Test("A code from the card counts from when it arrived")
    func startsWithAnOlderCode() async throws {
        let page = try await Page.open(.code(EmailChallenge(id: "ch-1", purpose: .confirm, expiresIn: 510, resendIn: 0)))
        #expect(page.model.codeMinutes == 8)
        #expect(page.model.resendSeconds == nil)
        #expect(page.model.canResend)
    }

    // MARK: - A new address

    @Test("Right after signing in, only the new address is asked for", arguments: [false, true])
    func changesWithoutPassword(isConfirmed: Bool) async throws {
        let page = try await Page.open(.newEmail, isConfirmed: isConfirmed)
        #expect(!page.model.asksForPassword)
        page.model.address.email = " New@B\u{FC}cher.de "
        #expect(page.model.sendCodeToNewEmail() == nil)
        await page.settle()
        #expect(page.model.step == .code)
        #expect(page.model.codeAddress == "new@xn--bcher-kva.de", "As the server writes it")
        #expect(page.fixture.session.accountEmail?.address == Fixture.oldAddress, "Until the code was entered")
        page.type("12345678")
        #expect(page.model.isChangingEmail)
        await page.settle()
        #expect(page.model.outcome == .changed(wasConfirmed: isConfirmed))
        #expect(page.model.outcome?.message == (isConfirmed ? "Email changed." : "Email confirmed."))
        #expect(page.fixture.session.accountEmail == AccountEmail(address: "new@xn--bcher-kva.de", isConfirmed: true))
        page.expectNoSecrets()
    }

    @Test("Later the password comes first, and is forgotten once it was used")
    func changesWithPassword() async throws {
        let page = try await Page.open(.newEmail)
        page.fixture.clock.advance(6 * 60)
        page.model.editEmail()
        #expect(page.model.asksForPassword)
        page.model.address.email = Fixture.newAddress
        #expect(page.model.sendCodeToNewEmail() == .password)
        #expect(page.model.passwordError == "Enter your password.")
        page.model.password = "typo"
        #expect(page.model.passwordError == nil)

        page.fixture.auth.signInErrors = [Fixture.oldAddress: [Fixture.mismatch, Fixture.offline]]
        #expect(page.model.sendCodeToNewEmail() == nil)
        await page.settle()
        #expect(page.model.passwordError == "That password isn\u{2019}t right.")
        #expect(page.model.password.isEmpty)
        #expect(page.model.address.email == Fixture.newAddress)
        #expect(page.model.problem == nil)

        page.model.password = Fixture.password
        page.model.sendCodeToNewEmail()
        await page.settle()
        #expect(page.model.problem?.message == "You\u{2019}re offline. Check your connection and try again.")
        #expect(page.model.passwordError == nil, "One message is enough.")
        #expect(page.service.calls.isEmpty, "No code goes out without the right password.")

        page.model.password = Fixture.password
        page.model.sendCodeToNewEmail()
        await page.settle()
        #expect(page.model.step == .code)
        #expect(page.model.password.isEmpty)
        page.type("12345678")
        await page.settle()
        #expect(page.model.outcome == .changed(wasConfirmed: false))
        page.expectNoSecrets()
    }

    @Test("A page that stayed open too long asks for the password after all")
    func passwordRunsOut() async throws {
        let page = try await Page.open(.newEmail)
        page.fixture.clock.advance(6 * 60)
        page.model.address.email = Fixture.newAddress
        page.model.sendCodeToNewEmail()
        await page.settle()
        #expect(page.model.asksForPassword)
        #expect(page.model.passwordError == "Enter your password to change your email.")
        #expect(page.service.calls.isEmpty)
    }

    @Test("An address that can't work is refused before anything is sent", arguments: [
        ("", "Enter your new email."), (" ", "Enter your new email."), ("omar", "Enter an email like name@example.com."),
        ("Viewer@Example.com", "Enter a different email address.")
    ])
    func refusesAddress(typed: String, message: String) async throws {
        let page = try await Page.open(.newEmail)
        page.model.address.email = typed
        #expect(page.model.emailError == nil)
        #expect(page.model.sendCodeToNewEmail() == .email)
        #expect(page.model.emailError == message)
        #expect(page.model.hasEmailError)
        page.model.address.email = Fixture.newAddress
        #expect(!page.model.hasEmailError)
        #expect(page.service.calls.isEmpty)
    }

    @Test("The account's own address is refused in any spelling")
    func refusesOwnInternationalAddress() async throws {
        let fixture = Fixture()
        try await fixture.session.signIn(email: "viewer@b\u{FC}cher.de", password: Fixture.password)
        await fixture.settle()
        let page = Page(fixture, entry: .newEmail)
        page.model.address.email = "Viewer@B\u{DC}CHER.de"
        #expect(page.model.sendCodeToNewEmail() == .email)
        #expect(page.model.hasEmailError)
        #expect(page.service.calls.isEmpty)
    }

    @Test("A domain that doesn't exist is refused before the password is used")
    func refusesDomain() async throws {
        let page = try await Page.open(.newEmail)
        page.fixture.clock.advance(6 * 60)
        page.model.editEmail()
        page.model.password = Fixture.password
        page.model.address.email = "omar@nowhere.example"
        page.model.sendCodeToNewEmail()
        await page.settle()
        #expect(!page.model.isSending)
        #expect(page.model.hasEmailError)
        #expect(page.model.address.emailAdvice?.text == "We can\u{2019}t find nowhere.example. Check your email for a typo.")
        #expect(page.model.password == Fixture.password)
        #expect(page.fixture.auth.signInEmails.count == 1)
        #expect(page.service.calls.isEmpty)
    }

    @Test("What the server says about the address stands under it until it is edited", arguments: [
        (EmailConfirmationError.undeliverableDomain(.missing), "We can\u{2019}t find example.com. Check your email for a typo."),
        (.invalidEmail, "Enter a different email address.")
    ])
    func serverRefusesAddress(error: EmailConfirmationError, message: String) async throws {
        let page = try await Page.open(.newEmail)
        page.service.errors = [error]
        page.model.address.email = Fixture.newAddress
        page.model.sendCodeToNewEmail()
        await page.settle()
        #expect(page.model.emailError == message)
        #expect(page.model.problem == nil)
        page.model.address.email = "newer@example.com"
        #expect(page.model.emailError == nil)
    }

    // MARK: - How a change ends

    @Test("When nothing changed, the page goes back to the new address and says so", arguments: [
        (EmailChangeStop.emailInUse, "Another account already uses that email."),
        (.failed, "We couldn\u{2019}t change your email. Send a new code to try again."),
        (.unclear, "We couldn\u{2019}t change your email. Send a new code to try again.")
    ])
    func notChanged(stop: EmailChangeStop, message: String) async throws {
        let page = try await Page.atChangeCode()
        page.service.errors = [EmailConfirmationError.changeStopped(stop)]
        page.fixture.auth.signInErrors = [Fixture.newAddress: [Fixture.mismatch]]
        page.type("12345678")
        await page.settle()
        #expect(page.model.step == .newEmail)
        #expect(page.model.outcome == nil)
        #expect((page.model.emailError ?? page.model.problem?.message) == message)
        #expect((page.model.emailError != nil) == (stop == .emailInUse), "Under the field it is about")
        #expect(page.model.address.email == Fixture.newAddress)
        #expect(page.model.asksForPassword, "It was used up signing in again.")
        #expect(page.fixture.session.accountEmail?.address == Fixture.oldAddress)
        page.expectNoSecrets()
    }

    @Test("An address in use without an end to the session does the same")
    func emailInUse() async throws {
        let page = try await Page.atChangeCode()
        page.service.errors = [EmailConfirmationError.emailInUse]
        page.type("12345678")
        await page.settle()
        #expect(page.model.step == .newEmail)
        #expect(page.model.emailError == "Another account already uses that email.")
        #expect(!page.model.asksForPassword)
    }

    @Test("When signing in again fails, the password finishes the change")
    func finishesWithPassword() async throws {
        let page = try await Page.atChangeCode()
        page.fixture.auth.signInErrors = [Fixture.newAddress: [Fixture.offline, Fixture.mismatch, Fixture.offline]]
        page.type("12345678")
        await page.settle()
        #expect(page.model.step == .password)
        #expect(page.model.isFinishingChange)
        #expect(page.model.previousStep == nil, "The code can't be entered again.")
        #expect(page.model.problem?.message == "You\u{2019}re offline. Check your connection and try again.")
        #expect(!page.model.submitPassword())
        #expect(page.model.passwordError == "Enter your password.")

        for (typed, error, problem) in [
            ("typo", "That password isn\u{2019}t right.", nil),
            (Fixture.password, nil, "You\u{2019}re offline. Check your connection and try again.")
        ] as [(String, String?, String?)] {
            page.model.password = typed
            #expect(page.model.submitPassword())
            #expect(page.model.isChangingEmail)
            #expect(page.model.password.isEmpty)
            await page.settle()
            #expect(page.model.step == .password)
            #expect(page.model.passwordError == error)
            #expect(page.model.problem?.message == problem)
        }
        page.model.password = Fixture.password
        page.model.submitPassword()
        await page.settle()
        #expect(page.model.outcome == .changed(wasConfirmed: false))
        #expect(page.fixture.session.accountEmail == AccountEmail(address: Fixture.newAddress, isConfirmed: true))
        page.expectNoSecrets()
    }

    @Test("Nobody is told of a wrong password before typing one")
    func noPasswordErrorAtFirst() async throws {
        let page = try await Page.atChangeCode()
        page.fixture.auth.signInErrors = [Fixture.newAddress: [Fixture.mismatch]]
        page.type("12345678")
        await page.settle()
        #expect(page.model.step == .password)
        #expect(page.model.passwordError == nil)
        #expect(page.model.problem == nil)
    }

    @Test("A password that is needed before the code is checked doesn't cost the code")
    func passwordBeforeCheck() async throws {
        let page = try await Page.atChangeCode()
        page.fixture.clock.advance(11 * 60)
        page.type("12345678")
        await page.settle()
        #expect(page.model.step == .password)
        #expect(!page.model.isFinishingChange)
        #expect(page.model.previousStep == .code)
        #expect(page.service.calls.count == 1, "The code wasn't sent.")

        page.model.goBack()
        #expect(page.model.step == .code)
        #expect(page.model.code == "12345678")
        #expect(page.model.problem?.recovery == .tryAgain)
        page.model.checkCode()
        await page.settle()
        #expect(page.model.step == .password)
        page.model.password = Fixture.password
        page.model.submitPassword()
        await page.settle()
        await page.settle()
        #expect(page.model.outcome == .changed(wasConfirmed: false))
        #expect(page.service.calls == ["send change \(Fixture.newAddress)", "check 12345678"])
        page.expectNoSecrets()
    }

    @Test("A new code for a change asks for the password first when it has been a while")
    func passwordBeforeNewCode() async throws {
        let page = try await Page.atChangeCode()
        page.service.errors = [EmailConfirmationError.tooManyTries]
        page.type("11111111")
        await page.settle()
        page.fixture.clock.advance(6 * 60)
        page.model.startAgain()
        #expect(page.model.step == .password)
        page.model.password = Fixture.password
        page.model.submitPassword()
        await page.settle()
        await page.settle()
        #expect(page.model.step == .code)
        #expect(page.model.hasChallenge)
        #expect(page.model.problem == nil)
        #expect(page.service.calls.last == "send change \(Fixture.newAddress)")
    }

    @Test("Only a change that takes long says so")
    func longWait() async throws {
        let page = try await Page.atChangeCode()
        let gate = Gate()
        page.service.onCall = { await gate.wait() }
        page.type("12345678")
        await gate.waitUntilHeld()
        await expectSleeping(page.sleeper)
        #expect(!page.model.isTakingLong)
        await page.sleeper.releaseAll()
        #expect(await ProfileTestSupport.waitUntil { page.model.isTakingLong })
        gate.open()
        await page.settle()
        #expect(!page.model.isTakingLong)
        #expect(page.model.outcome == .changed(wasConfirmed: false))
    }

    /// Fails instead of waiting for good when nothing sleeps.
    private func expectSleeping(_ sleeper: ManualSleeper, sourceLocation: SourceLocation = #_sourceLocation) async {
        let deadline = ContinuousClock.now + .seconds(3)
        while await sleeper.pendingCount == 0, ContinuousClock.now < deadline { await Task.yield() }
        #expect(await sleeper.pendingCount > 0, sourceLocation: sourceLocation)
    }

    // MARK: - Going back

    @Test("Back goes one step at a time")
    func goesBack() async throws {
        let page = try await Page.atCode()
        page.type("1234")
        page.model.goBack()
        #expect(page.model.step == .confirm)
        page.expectNoSecrets()

        page.model.sendCode()
        await page.settle()
        page.model.editEmail()
        #expect(page.model.step == .newEmail)
        page.model.address.email = Fixture.newAddress
        page.model.sendCodeToNewEmail()
        await page.settle()
        #expect(page.model.step == .code)
        page.model.goBack()
        #expect(page.model.step == .newEmail)
        #expect(page.model.address.email == Fixture.newAddress)
        page.model.goBack()
        #expect(page.model.step == .confirm)
        #expect(page.model.previousStep == nil)
    }

    @Test("After going back, a refusal is about the address that was asked for")
    func refusalAfterGoingBack() async throws {
        let page = try await Page.open()
        page.model.editEmail()
        page.model.address.email = "omar@other.example"
        page.model.sendCodeToNewEmail()
        await page.settle()
        #expect(page.model.codeAddress == "omar@other.example")
        page.model.goBack()
        page.model.goBack()
        #expect(page.model.step == .confirm)
        page.service.errors = [EmailConfirmationError.undeliverableDomain(.takesNoMail)]
        page.model.sendCode()
        await page.settle()
        #expect(page.model.problem?.message == "example.com can\u{2019}t receive email. Check your email for a typo.")
        // The account's own address needs no password.
        page.service.errors = [EmailConfirmationError.signInAgain]
        page.model.sendCode()
        await page.settle()
        #expect(page.model.step == .confirm)
    }

    @Test("Nothing leads away from a change that runs")
    func changeCannotBeLeft() async throws {
        let page = try await Page.atChangeCode()
        let gate = Gate()
        page.service.onCall = { await gate.wait() }
        page.type("12345678")
        await gate.waitUntilHeld()
        page.model.editEmail()
        page.model.goBack()
        #expect(page.model.step == .code)
        #expect(page.model.isChangingEmail)
        gate.open()
        await page.settle()
        #expect(page.model.outcome == .changed(wasConfirmed: false))
    }

    @Test("From the card, Back leaves the page")
    func goesBackToTheCard() async throws {
        let page = try await Page.open(.code(Fixture.ownChallenge))
        #expect(page.model.step == .code)
        #expect(page.model.previousStep == nil)
        page.model.editEmail()
        #expect(page.model.step == .newEmail)
        #expect(page.model.previousStep == nil)
    }

    @Test("A code that is still being sent opens nothing once the person went back")
    func lateReply() async throws {
        let page = try await Page.open()
        let gate = Gate()
        page.service.onCall = { await gate.wait() }
        page.model.sendCode()
        await gate.waitUntilHeld()
        page.model.editEmail()
        #expect(!page.model.isBusy)
        gate.open()
        await page.settle()
        #expect(page.model.step == .newEmail)
        #expect(page.model.problem == nil)
    }

    @Test("A cancelled request is no error")
    func cancelled() async throws {
        let page = try await Page.open()
        page.service.errors = [CancellationError()]
        page.model.sendCode()
        await page.settle()
        #expect(page.model.problem == nil)
        #expect(!page.model.isBusy)
        #expect(page.model.step == .confirm)
    }

    // MARK: - Leaving

    enum Place: CaseIterable, Sendable {
        case confirm, newEmail, code, changeCode, password
    }

    @Test("Leaving forgets what was typed, wherever it was", arguments: Place.allCases)
    func closes(place: Place) async throws {
        let page = try await Page.at(place)
        page.model.password = "late night"
        page.model.code = "1234"
        await page.model.close()?.value
        #expect(page.model.isClosed)
        page.expectNoSecrets()
        #expect(!page.fixture.session.isEmailChangeWaitingForPassword)
        #expect(page.model.close() == nil)
        // Without a session the account is gone, and otherwise as it was.
        #expect(page.fixture.session.authState == (place == .password ? .signedOut : page.fixture.account))
        // Nothing holds it: a sign-out from Firebase counts.
        page.fixture.auth.setCurrentAndNotify(nil)
        await page.settle()
        #expect(page.fixture.session.authState == .signedOut)
    }

    @Test("Sign out ends an unfinished change signed out, also when the old session may still work", arguments: [false, true])
    func signsOut(isOffline: Bool) async throws {
        let page = try await Page.open(.newEmail)
        try await page.goToPassword(endsSession: false)
        page.model.password = "late night"
        if isOffline { page.fixture.auth.idTokenErrors = Array(repeating: Fixture.offline, count: 5) }
        #expect(await page.model.signOut())
        #expect(page.fixture.session.authState == .signedOut)
        #expect(!page.fixture.session.isEmailChangeWaitingForPassword)
        #expect(page.fixture.auth.currentUser() == nil)
        #expect(page.model.isClosed)
        page.expectNoSecrets()
    }

    @Test("A sign-out that fails says so and leaves the page as it was")
    func signOutFails() async throws {
        let page = try await Page.open(.newEmail)
        try await page.goToPassword(endsSession: false)
        page.fixture.auth.signOutError = Fixture.offline
        #expect(await !page.model.signOut())
        #expect(page.model.signOutFailure == "You\u{2019}re offline. Check your connection and try again.")
        #expect(page.model.step == .password)
        #expect(!page.model.isClosed)
        #expect(page.fixture.session.isEmailChangeWaitingForPassword)
        #expect(page.fixture.session.authState == page.fixture.account)
        page.fixture.auth.signOutError = nil
        #expect(await page.model.signOut())
        #expect(page.fixture.session.authState == .signedOut)
    }

    @Test("A page that slides out stays as it was, then closes")
    func closesOnceOffScreen() async throws {
        let page = try await Page.at(.password)
        page.model.password = "late night"
        page.model.closeOnceOffScreen()
        #expect(page.model.password == "late night")
        #expect(await ProfileTestSupport.waitUntil { page.model.isClosed })
        #expect(await ProfileTestSupport.waitUntil { !page.fixture.session.isEmailChangeWaitingForPassword })
        page.expectNoSecrets()
    }

    @Test("Closing while the change runs lets it finish, then lets go of the account")
    func closesWhileChanging() async throws {
        let page = try await Page.atChangeCode()
        let gate = Gate()
        page.service.onCall = { await gate.wait() }
        page.fixture.auth.signInErrors = [Fixture.newAddress: [Fixture.offline]]
        page.type("12345678")
        await gate.waitUntilHeld()
        page.model.goBack()
        #expect(page.model.step == .code, "It can't be called back.")
        let closing = try #require(page.model.close())
        page.expectNoSecrets()
        page.fixture.auth.setCurrentAndNotify(nil)
        #expect(page.fixture.session.authState == page.fixture.account)
        gate.open()
        await closing.value
        #expect(!page.fixture.session.isEmailChangeWaitingForPassword)
        #expect(page.fixture.session.authState == .signedOut)
        #expect(page.model.outcome == nil)
    }

    @Test("Signing out closes the page, and so does someone else signing in", arguments: [false, true])
    func accountIsGone(isSwitched: Bool) async throws {
        let page = try await Page.atCode()
        page.type("1234")
        page.fixture.auth.setCurrentAndNotify(isSwitched ? AuthSessionUser(uid: "u-2", email: "b@example.com") : nil)
        #expect(await ProfileTestSupport.waitUntil { page.model.isClosed })
        page.expectNoSecrets()
    }

    @Test("An ended session found out while sending closes the page without an error")
    func sessionEnded() async throws {
        let page = try await Page.open()
        page.service.errors = [EmailConfirmationError.unauthorized]
        page.fixture.auth.reloadErrors = [Fixture.staleSession]
        page.model.sendCode()
        await page.settle()
        #expect(page.fixture.session.authState == .signedOut)
        #expect(page.model.isClosed)
        #expect(page.model.problem == nil)
    }

    @Test("A page that goes away without closing still ends the change")
    func dropped() async throws {
        let fixture = try await Fixture.signedIn()
        var page: Page? = Page(fixture, entry: .newEmail)
        try await page?.goToPassword()
        #expect(fixture.session.isEmailChangeWaitingForPassword)
        weak let model = page?.model
        page = nil
        #expect(await ProfileTestSupport.waitUntil { !fixture.session.isEmailChangeWaitingForPassword })
        #expect(model == nil)
        #expect(fixture.session.authState == .signedOut)
    }

    @Test("A page that goes away during the look-up signs nobody in and sends nothing")
    func droppedDuringLookUp() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.clock.advance(6 * 60)
        let gate = Gate()
        var page: Page? = Page(fixture, entry: .newEmail, domains: SlowDomains(gate: gate))
        page?.model.password = Fixture.password
        page?.model.address.email = Fixture.newAddress
        #expect(page?.model.sendCodeToNewEmail() == nil)
        await gate.waitUntilHeld()
        let pending = page?.model.pending
        weak let model = page?.model
        page = nil
        await fixture.settle()
        #expect(model == nil)
        gate.open()
        await pending?.value
        await fixture.settle()
        #expect(fixture.auth.signInEmails == [Fixture.oldAddress], "Only the sign-in at the start")
        #expect(fixture.service.calls.isEmpty)
    }

    @Test("A code that is being checked still confirms the email when the page goes away")
    func droppedDuringCheck() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.auth.confirmedEmails = [Fixture.oldAddress]
        let gate = Gate()
        var page: Page? = Page(fixture, entry: .code(Fixture.ownChallenge))
        fixture.service.onCall = { await gate.wait() }
        page?.type("12345678")
        await gate.waitUntilHeld()
        page = nil
        gate.open()
        #expect(await ProfileTestSupport.waitUntil { fixture.session.accountEmail?.isConfirmed == true })
    }
}

struct EmailAddressWrappingTests {
    @Test("Only a long address gets places to end a line, best at the @ and the dots", arguments: [
        ("viewer@example.com", false, "viewer@example.com"),
        ("viewer@example.com", true, "viewer@|example|.com"),
        ("a@b.example", true, "a@b.example"),
        ("maximilian.alexandersson@post.example.com", false, "maximilian|.alexandersson@|post|.example|.com"),
        ("verylongnamed@b.example", true, "v|e|r|y|l|o|n|g|n|a|m|e|d|@|b|.example")
    ])
    func wraps(address: String, isLargeText: Bool, expected: String) {
        let wrapped = address.wrappingAsAddress(isLargeText: isLargeText)
        #expect(wrapped.replacingOccurrences(of: "\u{200B}", with: "|") == expected)
    }

    @Test("With nothing around it, any address can end a line there", arguments: [
        ("viewer@example.com", false, "viewer@|example|.com"),
        ("viewer@example.com", true, "viewer@|example|.com"),
        ("maximilian.alexandersson@post.example.com", false, "maximilian|.alexandersson@|post|.example|.com")
    ])
    func wrapsAlone(address: String, isLargeText: Bool, expected: String) {
        let wrapped = address.wrappingAsAddress(isLargeText: isLargeText, isAlone: true)
        #expect(wrapped.replacingOccurrences(of: "\u{200B}", with: "|") == expected)
    }
}

/// The real page, opened the way Settings does it: from inside a full-screen cover.
@MainActor
@Suite(.serialized)
struct EmailConfirmationPageTests {
    enum Exit: CaseIterable, Sendable {
        case pageLeft, coverClosed, screenReplaced, signedOut
    }

    @Test("However the page goes away, the change and its hold on the account end", arguments: Exit.allCases)
    func everyExit(exit: Exit) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let fixture = try await Fixture.signedIn()
        let screen = EmailScreen()
        screen.make = { Page(fixture, entry: .newEmail).model }
        window.rootViewController = UIHostingController(rootView: EmailHost(screen: screen))
        window.isHidden = false
        screen.showsCover = true
        #expect(await ProfileTestSupport.waitUntil { screen.model != nil })
        // Past the opening animation it is still there.
        try await Task.sleep(for: .seconds(1))
        #expect(screen.model?.isClosed == false)

        screen.model?.address.email = Fixture.newAddress
        screen.model?.sendCodeToNewEmail()
        #expect(await ProfileTestSupport.waitUntil { screen.model?.step == .code })
        fixture.auth.signInErrors = [Fixture.newAddress: [Fixture.offline]]
        fixture.service.onCall = { fixture.auth.setCurrentAndNotify(nil) }
        screen.model?.code = "12345678"
        screen.model?.checkCode()
        #expect(await ProfileTestSupport.waitUntil { fixture.session.isEmailChangeWaitingForPassword })

        switch exit {
        case .pageLeft: screen.leavesPage = true
        case .coverClosed: screen.showsCover = false
        case .screenReplaced: screen.isReplaced = true
        case .signedOut: try await fixture.session.signOut()
        }
        #expect(await ProfileTestSupport.waitUntil { !fixture.session.isEmailChangeWaitingForPassword })
        #expect(await ProfileTestSupport.waitUntil { fixture.session.authState == .signedOut })
        // SwiftUI can keep the closed model a little longer, but with nothing left in it.
        #expect(await ProfileTestSupport.waitUntil { screen.model.map { $0.isClosed && $0.password.isEmpty && $0.code.isEmpty } ?? true })
        if exit == .signedOut { #expect(await ProfileTestSupport.waitUntil { screen.pageIsGone }) }
    }
}

@Observable
@MainActor
private final class EmailScreen {
    var showsCover = false
    var isReplaced = false
    var leavesPage = false
    var pageIsGone = false
    @ObservationIgnored var make: () -> EmailConfirmationModel? = { nil }
    @ObservationIgnored weak var model: EmailConfirmationModel?
}

private struct EmailHost: View {
    @Bindable var screen: EmailScreen

    var body: some View {
        if screen.isReplaced {
            Color.red
        } else {
            Color.white.fullScreenCover(isPresented: $screen.showsCover) { EmailCover(screen: screen) }
        }
    }
}

private struct EmailCover: View {
    let screen: EmailScreen
    @State private var page: EmailConfirmationModel?

    var body: some View {
        NavigationStack {
            Color.white.emailConfirmationPage($page) { _ in }
        }
        .task {
            try? await Task.sleep(for: .milliseconds(600))
            let model = screen.make()
            screen.model = model
            page = model
        }
        .onChange(of: screen.leavesPage) { page = nil }
        .onChange(of: page == nil) { _, isGone in screen.pageIsGone = isGone }
    }
}

private typealias Fixture = EmailSessionFixture

private extension EmailConfirmationError {
    var isAboutTheDomain: Bool {
        if case .undeliverableDomain = self { true } else { false }
    }
}

private struct Domains: EmailDomainChecking {
    nonisolated func verdict(on domain: String) async -> EmailDomainVerdict {
        domain == "nowhere.example" ? .notFound : .accepted
    }
}

private struct SlowDomains: EmailDomainChecking {
    let gate: Gate

    nonisolated func verdict(on _: String) async -> EmailDomainVerdict {
        await gate.wait()
        return .accepted
    }
}

@MainActor
private final class Gate {
    private var isOpen = false
    private(set) var isHeld = false

    func wait() async {
        isHeld = true
        while !isOpen { await Task.yield() }
    }

    /// Fails instead of waiting for good when nothing comes to the gate.
    func waitUntilHeld(sourceLocation: SourceLocation = #_sourceLocation) async {
        #expect(await ProfileTestSupport.waitUntil { isHeld }, sourceLocation: sourceLocation)
    }

    func open() { isOpen = true }
}

@MainActor
private final class Page {
    let fixture: EmailSessionFixture
    let sleeper = ManualSleeper()
    let model: EmailConfirmationModel
    var service: FakeEmailService { fixture.service }

    init(_ fixture: EmailSessionFixture, entry: EmailConfirmationModel.Entry, domains: any EmailDomainChecking = Domains()) {
        self.fixture = fixture
        let (clock, sleeper) = (fixture.clock, sleeper)
        model = EmailConfirmationModel(
            entry: entry, client: fixture.service, domains: domains, session: fixture.session, now: { clock.now },
            sleep: { try await sleeper.sleep(nanoseconds: UInt64($0 / .nanoseconds(1))) }
        )
    }

    static func open(_ entry: EmailConfirmationModel.Entry = .account, isConfirmed: Bool = false) async throws -> Page {
        let fixture = EmailSessionFixture()
        fixture.auth.confirmedEmails = [EmailSessionFixture.newAddress, "new@xn--bcher-kva.de"]
        if isConfirmed { fixture.auth.confirmedEmails.insert(EmailSessionFixture.oldAddress) }
        try await fixture.session.signIn(email: EmailSessionFixture.oldAddress, password: EmailSessionFixture.password)
        await fixture.settle()
        return Page(fixture, entry: entry)
    }

    static func atCode() async throws -> Page {
        let page = try await open()
        page.model.sendCode()
        await page.settle()
        try #require(page.model.step == .code)
        return page
    }

    static func atChangeCode() async throws -> Page {
        let page = try await open(.newEmail)
        try await page.goToChangeCode()
        return page
    }

    static func at(_ place: EmailConfirmationModelTests.Place) async throws -> Page {
        switch place {
        case .confirm: return try await open()
        case .newEmail: return try await open(.newEmail)
        case .code: return try await atCode()
        case .changeCode: return try await atChangeCode()
        case .password:
            let page = try await open(.newEmail)
            try await page.goToPassword()
            return page
        }
    }

    func goToChangeCode() async throws {
        model.address.email = EmailSessionFixture.newAddress
        model.sendCodeToNewEmail()
        await settle()
        try #require(model.step == .code)
    }

    /// To a change that can't sign in again. It has ended the session, unless `endsSession` is false:
    /// then nothing on the device shows it yet.
    func goToPassword(endsSession: Bool = true) async throws {
        try await goToChangeCode()
        fixture.auth.signInErrors = [EmailSessionFixture.newAddress: [EmailSessionFixture.offline]]
        if endsSession { service.onCall = { [auth = fixture.auth] in auth.setCurrentAndNotify(nil) } }
        type("12345678")
        await settle()
        try #require(model.step == .password)
    }

    func type(_ text: String) {
        model.code = text
        model.codeDidChange()
    }

    func waitToResend() {
        fixture.clock.advance(60)
        model.refreshCountdown()
    }

    func settle() async {
        await model.pending?.value
        await fixture.settle()
    }

    func expectNoSecrets(sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(model.password.isEmpty, sourceLocation: sourceLocation)
        #expect(model.code.isEmpty, sourceLocation: sourceLocation)
        #expect(!model.hasChallenge, sourceLocation: sourceLocation)
    }
}

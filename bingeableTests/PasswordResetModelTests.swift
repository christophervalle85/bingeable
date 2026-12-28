import Combine
import Foundation
import SwiftUI
import Testing
@testable import bingeable

/// The steps, messages and timing behind the password reset page.
@MainActor
struct PasswordResetModelTests {

    // MARK: - Email

    @Test("Sign in starts at the email step with the typed address, and sends nothing yet")
    func startsAtEmail() async {
        let fixture = Fixture(email: "  viewer@example.com ")
        #expect(fixture.model.step == .email)
        #expect(fixture.model.email == "viewer@example.com")
        #expect(fixture.client.calls.isEmpty)

        await fixture.sendCode()
        #expect(fixture.client.calls == ["request viewer@example.com"])
        #expect(fixture.model.step == .code)
        #expect(fixture.model.hasChallenge)
        #expect(fixture.model.resendSeconds == 60)
    }

    @Test("An international domain is asked for in the form accounts have, and shown as typed")
    func internationalDomain() async {
        let fixture = Fixture(email: "Me@b\u{FC}cher.de")
        await fixture.sendCode()
        #expect(fixture.client.calls == ["request me@xn--bcher-kva.de"])
        #expect(fixture.model.email == "Me@b\u{FC}cher.de")

        fixture.type("12345678")
        await fixture.settle()
        fixture.enter("late night tv 1", "late night tv 1")
        await fixture.settle()
        #expect(fixture.model.outcome == .signedIn)
        #expect(fixture.auth.signInEmails == ["me@xn--bcher-kva.de"])
    }

    @Test("A malformed address is refused before anything is sent", arguments: ["", "viewer", "viewer@example"])
    func malformedEmail(email: String) {
        let fixture = Fixture(email: email)
        fixture.model.requestCode()
        #expect(fixture.model.problem?.message == SignUpRules.emailProblem(email)?.message)
        #expect(fixture.model.problem?.email == email, "It is about what was typed.")
        #expect(!fixture.model.isSending)
        #expect(fixture.client.calls.isEmpty)
    }

    @Test("Settings asks for a code at once, for the account's own address")
    func settingsStartsAtCode() async {
        let fixture = await Fixture.settings()
        #expect(fixture.client.calls == ["request account"])
        #expect(fixture.model.step == .code)
        #expect(fixture.model.hasChallenge)

        // Appearing again doesn't send another.
        fixture.model.start()
        #expect(fixture.client.calls.count == 1)
    }

    @Test("When codes can't be sent the link is offered; offline it isn't", arguments: [
        (PasswordResetError.unavailable, "We can\u{2019}t send codes right now.", true),
        (.rateLimited(retryAfter: 700), "Try again in 12 minutes.", true),
        (.rateLimited(retryAfter: 3_600), "Wait at least 1 hour, then try again.", true),
        (.offline, "You\u{2019}re offline. Check your connection and try again.", false),
        (.network, "Something went wrong. Try again.", false)
    ])
    func sendingFailures(error: PasswordResetError, message: String, offersLink: Bool) async {
        for fixture in [Fixture(), Fixture.settingsNotStarted()] {
            fixture.client.failures = [error]
            if fixture.model.isSignedIn { fixture.model.start() } else { fixture.model.requestCode() }
            await fixture.settle()
            #expect(fixture.model.problem?.message == message)
            #expect(fixture.model.problem?.offersLink == offersLink)
            #expect(fixture.model.problem?.recovery == .tryAgain)
            #expect(!fixture.model.hasChallenge)

            fixture.model.tryAgain()
            await fixture.settle()
            #expect(fixture.model.step == .code)
            #expect(fixture.model.hasChallenge)
            #expect(fixture.model.problem == nil)
        }
    }

    @Test("The link is requested once at a time and reports without promising delivery")
    func linkFallback() async {
        let fixture = Fixture()
        fixture.client.failures = [.unavailable]
        await fixture.sendCode()
        fixture.model.requestLink()
        fixture.model.requestLink()
        await fixture.settle()
        #expect(fixture.model.link == .requested)
        #expect(fixture.auth.passwordResetEmails == ["viewer@example.com"])
        #expect(SessionManager.passwordResetSentMessage.hasPrefix("If an account exists"))

        // Asking again within the session's wait says to wait, not that a link was sent.
        fixture.model.requestLink()
        await fixture.settle()
        #expect(fixture.model.link == .failed("Wait a moment before asking for another link."))
        #expect(fixture.auth.passwordResetEmails.count == 1)
    }

    // MARK: - Code

    @Test("Typed and pasted codes keep ASCII digits only, eight at most", arguments: [
        ("1234 5678", "12345678"), ("Code: 1234-5678.", "12345678"), ("123456789", "12345678"),
        ("\u{0661}\u{0662}3", "3"), ("\u{FF11}2", "2"), ("abc", "")
    ])
    func digitsOnly(text: String, digits: String) {
        #expect(PasswordResetModel.digits(in: text) == digits)
    }

    @Test("The eighth digit sends the code, once")
    func submitsOnce() async {
        let fixture = await Fixture.atCode()
        fixture.type("1234567")
        #expect(!fixture.model.isChecking)
        fixture.client.holds = true

        fixture.type("1234 5678")
        fixture.model.codeDidChange()
        fixture.model.checkCode()
        #expect(fixture.model.isChecking)
        // The field is locked: a change while checking is undone.
        fixture.type("1234")
        #expect(fixture.model.code == "12345678")

        await fixture.release()
        #expect(fixture.client.calls.filter { $0.hasPrefix("verify") } == ["verify 12345678"])
        #expect(fixture.model.step == .newPassword)
        #expect(fixture.model.code.isEmpty)
    }

    @Test("A wrong code says how many tries are left, clears and takes focus back")
    func wrongCode() async {
        let fixture = await Fixture.atCode()
        let focusRequests = fixture.model.codeFocusRequests
        await fixture.submitCode(failing: .wrongCode(attemptsLeft: 3))
        #expect(fixture.model.problem?.message == "That code isn\u{2019}t right. 3 tries left.")
        #expect(fixture.model.problem?.isAboutCode == true)
        #expect(fixture.model.code.isEmpty)
        #expect(fixture.model.codeFocusRequests == focusRequests + 1)

        // The field clearing keeps the message; the next digit removes it.
        fixture.model.codeDidChange()
        #expect(fixture.model.problem != nil)
        fixture.type("1")
        #expect(fixture.model.problem == nil)

        // The same code can be tried again on purpose.
        fixture.type("12345678")
        await fixture.settle()
        #expect(fixture.model.step == .newPassword)
    }

    @Test("An expired code asks for a new one, which the resend sends")
    func expiredCode() async {
        let fixture = await Fixture.atCode()
        fixture.clock.advance(600)
        fixture.model.refreshCountdown()
        await fixture.submitCode(failing: .expired)
        #expect(fixture.model.problem?.message == "That code has expired. Send a new one.")
        #expect(fixture.model.problem?.isAboutCode == true)
        #expect(fixture.model.canResend)

        fixture.model.resendCode()
        await fixture.settle()
        #expect(fixture.client.calls.last == "resend ch-1")
        #expect(fixture.model.notice == "Use the code in the newest email.")
        #expect(fixture.model.problem == nil)
        #expect(fixture.model.resendSeconds == 60)
    }

    @Test("A reset that ended starts a new one for the same address", arguments: [
        PasswordResetError.tooManyTries, .startAgain
    ])
    func endedReset(error: PasswordResetError) async {
        for fixture in [await Fixture.atCode(), await Fixture.settings()] {
            await fixture.submitCode(failing: error)
            #expect(fixture.model.needsNewReset)
            if error == .tooManyTries {
                #expect(fixture.model.problem?.message == "Too many tries. Start again to get a new code.")
            }
            let before = fixture.client.calls.count
            fixture.model.startAgain()
            await fixture.settle()
            let request = fixture.model.isSignedIn ? "request account" : "request viewer@example.com"
            #expect(Array(fixture.client.calls.dropFirst(before)) == [request])
            #expect(fixture.model.step == .code)
            #expect(fixture.model.hasChallenge)
            #expect(fixture.model.problem == nil)
        }
    }

    @Test("When no more codes can be sent for a reset, the next one is a new request", arguments: [
        PasswordResetError.expired, .startAgain
    ])
    func resendAfterTheResetEnded(error: PasswordResetError) async {
        for fixture in [await Fixture.atCode(), await Fixture.settings()] {
            fixture.finishCountdown()
            fixture.client.failures = [error]
            fixture.model.resendCode()
            await fixture.settle()
            #expect(fixture.model.needsNewReset)
            #expect(!fixture.model.problem!.offersLink)
            fixture.model.resendCode()
            #expect(fixture.client.calls.filter { $0.hasPrefix("resend") }.count == 1)

            fixture.model.startAgain()
            await fixture.settle()
            #expect(fixture.client.calls.last == (fixture.model.isSignedIn ? "request account" : "request viewer@example.com"))
            #expect(fixture.model.hasChallenge)
        }
    }

    @Test("The code's lifetime is the one the server gave", arguments: [(600.0, 10), (185, 3), (40, 0)])
    func codeLifetime(expiresIn: TimeInterval, minutes: Int) async {
        let fixture = Fixture()
        fixture.client.codeExpiresIn = expiresIn
        await fixture.sendCode()
        #expect(fixture.model.codeMinutes == minutes)
        fixture.finishCountdown()
        fixture.client.codeExpiresIn = 61
        fixture.model.resendCode()
        await fixture.settle()
        #expect(fixture.model.codeMinutes == 1)
    }

    @Test("A ticket's own lifetime decides when it's too old")
    func shortTicket() async {
        let fixture = await Fixture.atCode()
        fixture.client.ticketExpiresIn = 20
        fixture.type("12345678")
        await fixture.settle()
        fixture.clock.advance(20)
        fixture.enter("late night tv 1", "late night tv 1")
        #expect(fixture.model.needsNewReset)
    }

    @Test("When a check can't be made the digits stay and can be sent again", arguments: [
        PasswordResetError.offline, .network, .unavailable, .rateLimited(retryAfter: 720)
    ])
    func keepsDigits(error: PasswordResetError) async {
        let fixture = await Fixture.atCode()
        await fixture.submitCode(failing: error)
        #expect(fixture.model.code == "12345678")
        #expect(fixture.model.problem?.recovery == .tryAgain)
        #expect(fixture.model.problem?.isAboutCode == false)
        // Nothing is sent again by itself.
        fixture.model.codeDidChange()
        #expect(!fixture.model.isChecking)

        fixture.model.tryAgain()
        await fixture.settle()
        #expect(fixture.model.step == .newPassword)
    }

    @Test("Changing the email drops the code and the reply still on its way")
    func changeEmail() async {
        let fixture = await Fixture.atCode()
        fixture.client.holds = true
        fixture.type("12345678")
        fixture.model.changeEmail()
        #expect(fixture.model.step == .email)
        #expect(fixture.model.code.isEmpty)
        #expect(!fixture.model.isBusy)
        #expect(fixture.model.resendSeconds == nil)

        await fixture.release()
        #expect(fixture.model.step == .email)

        let settings = await Fixture.settings()
        settings.model.changeEmail()
        #expect(settings.model.step == .code)
    }

    // MARK: - Resend

    @Test("The countdown follows its deadline, so time in another app counts")
    func countdown() async {
        let fixture = await Fixture.atCode()
        #expect(!fixture.model.canResend)
        fixture.model.resendCode()
        #expect(fixture.client.calls.count == 1)

        fixture.clock.advance(17.5)
        fixture.model.refreshCountdown()
        #expect(fixture.model.resendSeconds == 43)
        fixture.clock.advance(60)
        fixture.model.refreshCountdown()
        #expect(fixture.model.resendSeconds == nil)
        #expect(fixture.model.canResend)
    }

    @Test("Nothing ticks once the wait is over")
    func countdownStops() async {
        let fixture = await Fixture.atCode()
        await fixture.model.runCountdown()
        #expect(fixture.sleeps.count == 60)
        #expect(fixture.model.resendDeadline == nil)
        await fixture.model.runCountdown()
        #expect(fixture.sleeps.count == 60)
    }

    @Test("A resend that came too soon counts down again; other refusals say why")
    func resendFailures() async {
        let fixture = await Fixture.atCode()
        fixture.finishCountdown()
        fixture.client.failures = [.rateLimited(retryAfter: 8)]
        fixture.model.resendCode()
        await fixture.settle()
        #expect(fixture.model.resendSeconds == 8)
        #expect(fixture.model.problem == nil)

        fixture.finishCountdown()
        fixture.client.failures = [.unavailable]
        fixture.model.resendCode()
        await fixture.settle()
        #expect(fixture.model.problem?.offersLink == true)
        #expect(fixture.model.hasChallenge)

        fixture.client.failures = [.startAgain]
        fixture.model.resendCode()
        await fixture.settle()
        #expect(fixture.model.needsNewReset)
    }

    @Test("When a new code can't be sent, the earlier one can still be used", arguments: [
        PasswordResetError.unavailable, .rateLimited(retryAfter: 3_600), .offline
    ])
    func resendKeepsTheEarlierCode(error: PasswordResetError) async {
        for fixture in [await Fixture.atCode(), await Fixture.settings()] {
            fixture.finishCountdown()
            fixture.type("1234")
            fixture.client.failures = [error]
            fixture.model.resendCode()
            await fixture.settle()
            #expect(fixture.model.step == .code)
            #expect(fixture.model.code == "1234")
            #expect(fixture.model.canResend)
            #expect(fixture.model.problem?.offersLink == (error != .offline))
            #expect(fixture.model.problem?.isAboutCode == false)
            #expect(fixture.model.problem?.recovery == .edit)
            if error == .unavailable {
                #expect(fixture.model.problem?.message
                    == "We can\u{2019}t send a new code right now. The last one may still work.")
            }

            fixture.type("12345678")
            await fixture.settle()
            #expect(fixture.client.calls.last == "verify 12345678")
            #expect(fixture.model.step == .newPassword)
        }
    }

    @Test("Digits finished while a resend fails are checked against the earlier code")
    func digitsTypedDuringAFailedResend() async {
        let fixture = await Fixture.atCode()
        fixture.finishCountdown()
        fixture.client.holds = true
        fixture.client.failures = [.unavailable]
        fixture.model.resendCode()
        fixture.type("12345678")
        #expect(!fixture.model.isChecking)
        await fixture.release()
        await fixture.settle()
        #expect(fixture.client.calls.last == "verify 12345678")
        #expect(fixture.model.step == .newPassword)
    }

    @Test("From Settings, an ended session says to sign in again")
    func endedSession() async {
        let fixture = Fixture.settingsNotStarted()
        fixture.client.failures = [.unauthorized]
        fixture.model.start()
        await fixture.settle()
        #expect(fixture.model.problem?.message == "Sign in again to reset your password.")
        #expect(!fixture.model.hasChallenge)
    }

    // MARK: - New password

    @Test("Password problems and a mismatch are caught before anything is sent")
    func passwordChecks() async {
        let fixture = await Fixture.atNewPassword()
        #expect(fixture.model.passwordProblem == nil)
        #expect(!fixture.enter("short", "short"))
        #expect(fixture.model.passwordProblem == "Use at least 8 characters.")
        #expect(!fixture.enter("viewer-nights", "viewer-nights"))
        #expect(fixture.model.passwordProblem == "Don't use your email's name in your password.")
        #expect(!fixture.enter("late night tv 1", "late night tv 2"))
        #expect(fixture.model.mismatchProblem == "Those passwords don\u{2019}t match.")
        fixture.model.confirmation = "late night tv 1"
        #expect(fixture.model.mismatchProblem == nil)
        #expect(!fixture.client.calls.contains { $0.hasPrefix("complete") })
    }

    @Test("A mismatch shows on leaving the second field, but not while it's empty")
    func mismatchOnLeaving() async {
        let fixture = await Fixture.atNewPassword()
        fixture.model.newPassword = "late night tv 1"
        fixture.model.confirmationDidEnd()
        #expect(fixture.model.mismatchProblem == nil)
        fixture.model.confirmation = "late"
        #expect(fixture.model.mismatchProblem == nil)
        fixture.model.confirmationDidEnd()
        #expect(fixture.model.mismatchProblem != nil)
    }

    @Test("A password with too many bytes says to try a shorter one, and isn't sent")
    func tooManyBytes() async {
        let fixture = await Fixture.atNewPassword()
        let password = String(repeating: "👨‍👩‍👧‍👦", count: 41)
        #expect(!fixture.enter(password, password))
        #expect(fixture.model.passwordProblem == "That password is too long. Try a shorter one.")
        let longer = String(repeating: "a", count: 65)
        #expect(!fixture.enter(longer, longer))
        #expect(fixture.model.passwordProblem == "Use 64 characters or fewer.")
        #expect(!fixture.client.calls.contains { $0.hasPrefix("complete") })
    }

    @Test("Saving signs in, once, and clears everything typed", arguments: [true, false])
    func saves(fromSettings: Bool) async {
        let fixture = await Fixture.atNewPassword(fromSettings: fromSettings)
        #expect(fixture.model.asksBeforeLeaving)
        #expect(fixture.enter("late night tv 1", "late night tv 1"))
        fixture.model.save()
        #expect(fixture.model.isSaving)
        await fixture.settle()
        #expect(fixture.model.outcome == .signedIn)
        #expect(fixture.client.calls.filter { $0.hasPrefix("complete") } == ["complete ch-1 t-1 late night tv 1"])
        #expect(fixture.session.authState == .signedIn(uid: "uid_viewer@example.com", email: "viewer@example.com"))
        #expect(!fixture.model.hasChallenge)
        #expect(fixture.model.newPassword == "late night tv 1", "The fields don't empty while the page leaves.")
        fixture.model.closeOnceOffScreen()
        #expect(await ProfileTestSupport.waitUntil { fixture.model.isClosed })
        fixture.expectNoSecrets()
        #expect(!fixture.model.asksBeforeLeaving)
    }

    @Test("Another account on the same address is reported, so Settings can close")
    func anotherAccount() async {
        let fixture = await Fixture.atNewPassword(fromSettings: true)
        fixture.auth.signInUID = "uid-other"
        fixture.enter("late night tv 1", "late night tv 1")
        await fixture.settle()
        #expect(fixture.model.outcome == .signedInToAnotherAccount)
    }

    @Test("Past five minutes, or refused as too old, a new code is needed", arguments: [true, false])
    func tookTooLong(knownLocally: Bool) async {
        let fixture = await Fixture.atNewPassword()
        if knownLocally { fixture.clock.advance(300) } else { fixture.client.failures = [.startAgain] }
        fixture.enter("late night tv 1", "late night tv 1")
        await fixture.settle()
        #expect(fixture.client.calls.contains { $0.hasPrefix("complete") } == !knownLocally)
        #expect(fixture.model.problem?.message == "This took too long. Send a new code.")
        #expect(fixture.model.needsNewReset)
        fixture.expectNoSecrets()

        fixture.model.startAgain()
        await fixture.settle()
        #expect(fixture.model.step == .code)
        #expect(fixture.model.hasChallenge)
        #expect(fixture.model.problem == nil)
    }

    @Test("A refused password can be changed and saved again")
    func refusedPassword() async {
        let fixture = await Fixture.atNewPassword()
        fixture.client.failures = [.weakPassword]
        fixture.enter("late night tv 1", "late night tv 1")
        await fixture.settle()
        #expect(fixture.model.problem?.message == "That password is too easy to guess. Try a longer one.")
        #expect(fixture.model.newPassword == "late night tv 1")
        fixture.enter("late night tv 22", "late night tv 22")
        await fixture.settle()
        #expect(fixture.model.outcome == .signedIn)
    }

    @Test("A save that has to wait says so without blaming the number of tries", arguments: [
        (40.0, "We can\u{2019}t change your password right now. Try again in 40 seconds."),
        (nil, "We can\u{2019}t change your password right now. Wait a few minutes, then try again.")
    ] as [(TimeInterval?, String)])
    func saveHasToWait(retryAfter: TimeInterval?, message: String) async {
        let fixture = await Fixture.atNewPassword()
        fixture.client.failures = [.rateLimited(retryAfter: retryAfter)]
        fixture.enter("late night tv 1", "late night tv 1")
        await fixture.settle()
        #expect(fixture.model.problem?.message == message)
        #expect(fixture.model.newPassword == "late night tv 1")
    }

    @Test("A changed password with a failed sign-in is retried without retyping")
    func signInFailed() async {
        let fixture = await Fixture.atNewPassword()
        fixture.auth.emailAuthError = Fixture.offline
        fixture.enter("late night tv 1", "late night tv 1")
        await fixture.settle()
        #expect(fixture.model.unfinished == .signIn)
        #expect(fixture.model.problem?.message == "Your password was changed. We couldn\u{2019}t sign you in.")
        #expect(!fixture.model.asksBeforeLeaving)
        fixture.expectNoSecrets()

        fixture.auth.emailAuthError = nil
        fixture.model.retrySave()
        fixture.model.retrySave()
        await fixture.settle()
        #expect(fixture.model.outcome == .signedIn)
        #expect(fixture.auth.receivedPasswords == ["late night tv 1", "late night tv 1"])
    }

    @Test("When it isn't known whether the password changed, it never says it did")
    func unconfirmed() async {
        let fixture = await Fixture.atNewPassword()
        fixture.client.failures = [.network]
        fixture.auth.emailAuthError = Fixture.offline
        fixture.enter("late night tv 1", "late night tv 1")
        await fixture.settle()
        #expect(fixture.model.unfinished == .unconfirmed)
        #expect(fixture.model.problem?.message == "We couldn\u{2019}t confirm the change. Try again.")
        #expect(fixture.model.asksBeforeLeaving)

        fixture.auth.emailAuthError = nil
        fixture.model.retrySave()
        await fixture.settle()
        #expect(fixture.model.outcome == .signedIn)
    }

    @Test("If the retry finds the reset is over, it doesn't say the password is unchanged")
    func lostReplyThenEnded() async {
        for fromSettings in [true, false] {
            let fixture = await Fixture.atNewPassword(fromSettings: fromSettings)
            fixture.client.failures = [.unavailable, .startAgain]
            fixture.auth.emailAuthError = Fixture.mismatch
            fixture.enter("late night tv 1", "late night tv 1")
            await fixture.settle()
            #expect(fixture.model.unfinished == .unconfirmed)
            #expect(fixture.model.problem?.message == "We couldn\u{2019}t confirm the change. Try again.")

            fixture.model.retrySave()
            await fixture.settle()
            #expect(fixture.model.unfinished == nil)
            #expect(fixture.model.problem?.message
                == "We couldn\u{2019}t confirm the change. Try signing in with your new password, or send a new code.")
            #expect(fixture.model.needsNewReset)
            fixture.expectNoSecrets()

            fixture.model.startAgain()
            await fixture.settle()
            #expect(fixture.model.hasChallenge)
        }
    }

    @Test("Offline while saving says so, and can be retried without retyping")
    func offlineAtSave() async {
        let fixture = await Fixture.atNewPassword()
        fixture.client.failures = [.offline]
        fixture.auth.emailAuthError = Fixture.offline
        fixture.enter("late night tv 1", "late night tv 1")
        await fixture.settle()
        #expect(fixture.model.problem?.message == "You\u{2019}re offline. Check your connection and try again.")
        #expect(fixture.model.problem?.recovery == .tryAgain)
        #expect(fixture.model.asksBeforeLeaving)
        fixture.auth.emailAuthError = nil
        fixture.model.retrySave()
        await fixture.settle()
        #expect(fixture.model.outcome == .signedIn)
    }

    @Test("A sign-in that can't work says why instead of offering another try", arguments: [
        (true, 17005, "Your password was changed. This account has been turned off."),
        (true, 17004, "Your password was changed, but signing in didn\u{2019}t work: that email and password don\u{2019}t match."),
        (false, 17005, "This account has been turned off.")
    ])
    func refusedSignIn(saved: Bool, code: Int, message: String) async {
        let fixture = await Fixture.atNewPassword()
        if !saved { fixture.client.failures = [.network] }
        fixture.auth.emailAuthError = NSError(domain: "FIRAuthErrorDomain", code: code)
        fixture.enter("late night tv 1", "late night tv 1")
        await fixture.settle()
        #expect(fixture.model.unfinished == .refused(passwordChanged: saved))
        #expect(fixture.model.isPasswordChanged == saved)
        #expect(fixture.model.problem == .init(message: message))
        #expect(!fixture.model.asksBeforeLeaving)
        fixture.expectNoSecrets()
        await fixture.model.close()?.value
        #expect(!fixture.session.canRetryPasswordReset)
    }

    // MARK: - Closing

    @Test("A reply that arrives after Cancel changes nothing")
    func lateReply() async {
        let sending = Fixture()
        sending.client.holds = true
        sending.model.requestCode()
        sending.model.close()
        await sending.release()
        #expect(sending.model.step == .email)
        #expect(!sending.model.hasChallenge)

        let checking = await Fixture.atCode()
        checking.client.holds = true
        checking.type("12345678")
        checking.model.close()
        await checking.release()
        #expect(checking.model.step == .code)
        #expect(checking.model.problem == nil)
        checking.expectNoSecrets()

        // Nothing can be started on a closed reset.
        checking.model.requestCode()
        checking.model.requestLink()
        #expect(!checking.model.isBusy)
    }

    @Test("A reply that comes after the person left changes nothing on the page sliding away")
    func leavingIgnoresLateReplies() async {
        let sending = Fixture()
        sending.client.holds = true
        sending.model.start()
        sending.model.email = "viewer@example.com"
        sending.model.requestCode()
        #expect(sending.model.isSending)
        sending.model.closeOnceOffScreen()
        await sending.release()
        #expect(sending.model.step == .email)
        #expect(sending.model.problem == nil)
        #expect(await ProfileTestSupport.waitUntil { sending.model.isClosed })
        #expect(!sending.model.hasChallenge)
    }

    @Test("Leaving Sign in ends its reset: at once, or after the page has gone when it is finished", arguments: [true, false])
    func routerEndsTheReset(finished: Bool) async {
        let fixture = await Fixture.atNewPassword()
        if finished {
            fixture.enter("late night tv 1", "late night tv 1")
            await fixture.settle()
            #expect(fixture.model.outcome == .signedIn)
        }
        let router = AuthRouter()
        router.passwordReset = fixture.model
        router.endPasswordReset()
        #expect(router.passwordReset == nil)
        #expect(fixture.model.isClosed == !finished)
        #expect(await ProfileTestSupport.waitUntil { fixture.model.isClosed })
        fixture.expectNoSecrets()
    }

    @Test("Closing clears what was typed and ends the session's unfinished reset")
    func closingEndsTheReset() async {
        let fixture = await Fixture.atNewPassword(fromSettings: true)
        fixture.client.failures = [.network]
        fixture.auth.emailAuthError = Fixture.offline
        fixture.enter("late night tv 1", "late night tv 1")
        await fixture.settle()
        #expect(fixture.session.canRetryPasswordReset)

        await fixture.model.close()?.value
        fixture.expectNoSecrets()
        #expect(!fixture.session.canRetryPasswordReset)
        #expect(fixture.model.close() == nil)
    }

    @Test("Closing while the password is being saved lets the save finish, then lets go of the account")
    func closingWhileSaving() async throws {
        let fixture = await Fixture.atNewPassword(fromSettings: true)
        var published: [SessionManager.AuthState] = []
        let watch = fixture.session.$authState.dropFirst().sink { published.append($0) }
        defer { watch.cancel() }
        fixture.client.holds = true
        fixture.enter("late night tv 1", "late night tv 1")
        #expect(await ProfileTestSupport.waitUntil { fixture.client.calls.last?.hasPrefix("complete") == true })
        let closing = try #require(fixture.model.close())
        fixture.expectNoSecrets()

        fixture.client.release()
        await closing.value
        #expect(fixture.model.outcome == nil)
        #expect(fixture.auth.receivedPasswords == ["late night tv 1"])
        #expect(published.isEmpty)
        #expect(!fixture.session.canRetryPasswordReset)
        // Nothing is held any more: a sign-out from Firebase counts.
        fixture.auth.setCurrentAndNotify(nil)
        #expect(await ProfileTestSupport.waitUntil { fixture.session.authState == .signedOut })
    }

    @Test("A page that goes away without closing still ends the session's reset")
    func droppedModel() async {
        var fixture: Fixture? = await Fixture.atNewPassword(fromSettings: true)
        let session = fixture!.session
        fixture?.auth.emailAuthError = Fixture.offline
        fixture?.enter("late night tv 1", "late night tv 1")
        await fixture?.settle()
        #expect(session.canRetryPasswordReset)
        fixture = nil
        #expect(await ProfileTestSupport.waitUntil { !session.canRetryPasswordReset })
    }
}

/// The real page, opened the way Settings does it: from inside a full-screen cover.
@MainActor
@Suite(.serialized)
struct PasswordResetPageTests {
    enum Exit: CaseIterable, Sendable {
        case pageLeft, coverClosed, screenReplaced
    }

    @Test("However the page goes away, the reset and its hold on the account end", arguments: Exit.allCases)
    func everyExitEndsTheReset(exit: Exit) async throws {
        try await withUnfinishedReset { fixture, screen in
            switch exit {
            case .pageLeft: screen.leavesPage = true
            case .coverClosed: screen.showsCover = false
            case .screenReplaced: screen.isReplaced = true
            }
            #expect(await ProfileTestSupport.waitUntil { !fixture.session.canRetryPasswordReset })
            // SwiftUI can keep the closed reset a little longer, but with nothing left in it.
            #expect(await ProfileTestSupport.waitUntil { screen.model.map(isEmptied) ?? true })
            fixture.auth.setCurrentAndNotify(nil)
            #expect(await ProfileTestSupport.waitUntil { fixture.session.authState == .signedOut })
        }
    }

    @Test("Leaving the page closes the reset even while something still refers to it")
    func dismissalClosesTheReset() async throws {
        try await withUnfinishedReset { fixture, screen in
            // Kept past the checks, so the reset can't end by being released.
            let model = try #require(screen.model)
            screen.leavesPage = true
            #expect(await ProfileTestSupport.waitUntil { isEmptied(model) })
            #expect(await ProfileTestSupport.waitUntil { !fixture.session.canRetryPasswordReset })
            withExtendedLifetime(model) {}
        }
    }

    private func isEmptied(_ model: PasswordResetModel) -> Bool {
        model.isClosed && model.newPassword.isEmpty && model.confirmation.isEmpty && !model.hasChallenge
    }

    /// Opens the page and takes it to a saved password whose sign-in failed, then runs `body`.
    private func withUnfinishedReset(_ body: (Fixture, ResetScreen) async throws -> Void) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let fixture = Fixture(fromSettings: true)
        let screen = ResetScreen()
        screen.makeReset = {
            PasswordResetModel(
                entry: .account(email: "viewer@example.com"), client: fixture.client, session: fixture.session
            )
        }
        window.rootViewController = UIHostingController(rootView: ResetHost(screen: screen))
        window.isHidden = false
        screen.showsCover = true

        #expect(await ProfileTestSupport.waitUntil { screen.model?.hasChallenge == true })
        // Past the opening animation the reset is still alive.
        try await Task.sleep(for: .seconds(1))
        #expect(screen.model?.isClosed == false)

        screen.model?.code = "12345678"
        screen.model?.checkCode()
        #expect(await ProfileTestSupport.waitUntil { screen.model?.step == .newPassword })
        fixture.auth.emailAuthError = Fixture.offline
        screen.model?.newPassword = "late night tv 1"
        screen.model?.confirmation = "late night tv 1"
        screen.model?.save()
        #expect(await ProfileTestSupport.waitUntil { fixture.session.canRetryPasswordReset })

        try await body(fixture, screen)
    }
}

@Observable
@MainActor
private final class ResetScreen {
    var showsCover = false
    var isReplaced = false
    var leavesPage = false
    @ObservationIgnored var makeReset: () -> PasswordResetModel? = { nil }
    @ObservationIgnored weak var model: PasswordResetModel?
}

private struct ResetHost: View {
    @Bindable var screen: ResetScreen

    var body: some View {
        if screen.isReplaced {
            Color.red
        } else {
            Color.white.fullScreenCover(isPresented: $screen.showsCover) { ResetCover(screen: screen) }
        }
    }
}

private struct ResetCover: View {
    let screen: ResetScreen
    @State private var reset: PasswordResetModel?

    var body: some View {
        NavigationStack {
            Color.white.passwordResetPage($reset)
        }
        .task {
            try? await Task.sleep(for: .milliseconds(600))
            let model = screen.makeReset()
            screen.model = model
            reset = model
        }
        .onChange(of: screen.leavesPage) { reset = nil }
    }
}

@MainActor
private final class Fixture {
    static let offline = NSError(
        domain: "FIRAuthErrorDomain", code: 17020,
        userInfo: [NSUnderlyingErrorKey: URLError(.notConnectedToInternet)]
    )

    static let mismatch = NSError(domain: "FIRAuthErrorDomain", code: 17004)

    let auth = FakeAuthAdapter()
    let client = FakeResetClient()
    let clock = SessionTestClock()
    let session: SessionManager
    let model: PasswordResetModel
    private let sleepLog = SleepLog()
    var sleeps: [Duration] { sleepLog.sleeps }

    init(email: String = "viewer@example.com", fromSettings: Bool = false) {
        let (clock, sleepLog) = (clock, sleepLog)
        if fromSettings {
            auth.setCurrentAndNotify(AuthSessionUser(uid: "uid_\(email)", email: email))
        }
        session = SessionManager(
            defaults: ProfileTestSupport.isolatedDefaults(), authAdapter: auth, isProtectedDataAvailable: { true }
        )
        model = PasswordResetModel(
            entry: fromSettings ? .account(email: email) : .signedOut(email: email),
            client: client, session: session, now: { clock.now },
            sleep: { duration in
                await MainActor.run {
                    sleepLog.sleeps.append(duration)
                    clock.advance(1)
                }
            }
        )
    }

    static func settingsNotStarted() -> Fixture { Fixture(fromSettings: true) }

    static func settings() async -> Fixture {
        let fixture = Fixture(fromSettings: true)
        fixture.model.start()
        await fixture.settle()
        return fixture
    }

    static func atCode(fromSettings: Bool = false) async -> Fixture {
        if fromSettings { return await settings() }
        let fixture = Fixture()
        fixture.model.start()
        await fixture.sendCode()
        return fixture
    }

    static func atNewPassword(fromSettings: Bool = false) async -> Fixture {
        let fixture = await atCode(fromSettings: fromSettings)
        fixture.type("12345678")
        await fixture.settle()
        return fixture
    }

    func sendCode() async {
        model.requestCode()
        await settle()
    }

    /// What the field does: set the text, then report the change.
    func type(_ text: String) {
        model.code = text
        model.codeDidChange()
    }

    func submitCode(failing error: PasswordResetError) async {
        client.failures = [error]
        type("12345678")
        await settle()
    }

    @discardableResult
    func enter(_ password: String, _ confirmation: String) -> Bool {
        model.newPassword = password
        model.confirmation = confirmation
        return model.save()
    }

    func finishCountdown() {
        clock.advance(60)
        model.refreshCountdown()
    }

    func settle() async { await model.pending?.value }

    func release() async {
        client.release()
        await settle()
        for _ in 0..<20 { await Task.yield() }
    }

    func expectNoSecrets(sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(model.code.isEmpty, sourceLocation: sourceLocation)
        #expect(model.newPassword.isEmpty, sourceLocation: sourceLocation)
        #expect(model.confirmation.isEmpty, sourceLocation: sourceLocation)
        #expect(!model.hasChallenge, sourceLocation: sourceLocation)
        #expect(!Mirror(reflecting: model).children.contains { child in
            (child.label == "_ticket" || child.label == "_submittedCode") && "\(child.value)" != "nil"
        }, sourceLocation: sourceLocation)
    }
}

@MainActor
private final class SleepLog {
    var sleeps: [Duration] = []
}

/// Answers every call, or fails with the next queued error. `holds` keeps calls waiting.
@MainActor
private final class FakeResetClient: PasswordResetServing {
    var failures: [PasswordResetError] = []
    var holds = false
    var codeExpiresIn: TimeInterval = 600
    var ticketExpiresIn: TimeInterval = 300
    private(set) var calls: [String] = []
    private var held: [CheckedContinuation<Void, Never>] = []

    func release() {
        holds = false
        held.forEach { $0.resume() }
        held = []
    }

    private func answer(_ call: String) async throws {
        calls.append(call)
        if holds { await withCheckedContinuation { held.append($0) } }
        if !failures.isEmpty { throw failures.removeFirst() }
    }

    @MainActor
    func requestCode(for recipient: PasswordResetRecipient) async throws -> PasswordResetChallenge {
        switch recipient {
        case let .email(email): try await answer("request \(email)")
        case .signedInAccount: try await answer("request account")
        }
        return PasswordResetChallenge(id: "ch-1", expiresIn: codeExpiresIn, resendIn: 60)
    }

    @MainActor
    func resendCode(challengeID: String) async throws -> PasswordResetChallenge {
        try await answer("resend \(challengeID)")
        return PasswordResetChallenge(id: "ch-1", expiresIn: codeExpiresIn, resendIn: 60)
    }

    @MainActor
    func verifyCode(_ code: String, challengeID _: String) async throws -> PasswordResetTicket {
        try await answer("verify \(code)")
        return PasswordResetTicket(value: "t-1", expiresIn: ticketExpiresIn)
    }

    @MainActor
    func complete(challengeID: String, ticket: String, newPassword: String) async throws {
        try await answer("complete \(challengeID) \(ticket) \(newPassword)")
    }
}

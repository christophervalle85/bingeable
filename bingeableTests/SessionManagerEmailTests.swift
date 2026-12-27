import Combine
import Foundation
import Testing
@testable import bingeable

/// The account's email in the session: whether it's confirmed, confirming it and changing it.
@MainActor
struct SessionManagerEmailTests {
    typealias Fixture = EmailSessionFixture

    // MARK: - What the session knows

    @Test("The session has the account's address and whether it's confirmed", arguments: [true, false])
    func accountEmail(isConfirmed: Bool) async throws {
        let fixture = Fixture()
        #expect(fixture.session.accountEmail == nil)
        if isConfirmed { fixture.auth.confirmedEmails = [Fixture.oldAddress] }
        try await fixture.session.signIn(email: Fixture.oldAddress, password: Fixture.password)
        #expect(fixture.session.accountEmail == AccountEmail(address: Fixture.oldAddress, isConfirmed: isConfirmed))

        try await fixture.session.signOut()
        await fixture.settle()
        #expect(fixture.session.accountEmail == nil)
    }

    @Test("A guest has nothing to confirm")
    func guest() async throws {
        let fixture = Fixture()
        fixture.session.continueAsGuest()
        await fixture.settle()
        #expect(fixture.session.authState == .guestLocal)
        #expect(fixture.session.accountEmail == nil)
        #expect(fixture.session.needsPassword(for: .sendCode))
        await #expect(throws: EmailConfirmationError.unauthorized) {
            _ = try await fixture.session.sendEmailCode(for: .confirm, using: fixture.service)
        }
        #expect(fixture.service.calls.isEmpty)
    }

    @Test("A late event doesn't bring back an old address")
    func lateEvent() async throws {
        let fixture = try await Fixture.signedIn()
        let earlier = try #require(fixture.auth.current)
        #expect(try await fixture.confirm() == .changed)

        fixture.auth.deliver(earlier)
        await fixture.settle()
        #expect(fixture.session.authState == fixture.changedAccount)
        #expect(fixture.session.accountEmail?.address == Fixture.newAddress)
    }

    @Test("A late event doesn't make a confirmed address unconfirmed")
    func lateEventAfterConfirming() async throws {
        let fixture = try await Fixture.signedIn()
        let earlier = try #require(fixture.auth.current)
        fixture.serverConfirms()
        #expect(try await fixture.confirm(Fixture.ownChallenge) == .confirmed)
        fixture.auth.deliver(earlier)
        await fixture.settle()
        #expect(fixture.session.accountEmail?.isConfirmed == true)
    }

    // MARK: - Asking for a code

    @Test("A new address is sent the way the server writes it, and a wrong one not at all")
    func newAddressIsNormalized() async throws {
        let fixture = try await Fixture.signedIn()
        let sending = try await fixture.session.sendEmailCode(for: .change(to: " Viewer@B\u{FC}cher.de "), using: fixture.service)
        #expect(fixture.service.calls == ["send change viewer@xn--bcher-kva.de"])
        guard case let .sent(challenge) = sending else { return #expect(Bool(false)) }
        #expect(challenge.purpose == .change(to: "viewer@xn--bcher-kva.de"))

        await #expect(throws: EmailConfirmationError.invalidEmail) {
            _ = try await fixture.session.sendEmailCode(for: .change(to: "viewer"), using: fixture.service)
        }
        _ = try await fixture.session.resendEmailCode(for: challenge, using: fixture.service)
        #expect(fixture.service.calls.last == "send change viewer@xn--bcher-kva.de again ch-1")
        #expect(fixture.service.calls.count == 2)
    }

    @Test("When the server says it's confirmed already, the session knows", arguments: [true, false])
    func alreadyConfirmed(canReload: Bool) async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.isAlreadyConfirmed = true
        if canReload { fixture.serverConfirms() } else { fixture.auth.reloadErrors = [Fixture.offline] }
        #expect(try await fixture.session.sendEmailCode(for: .confirm, using: fixture.service) == .alreadyConfirmed)
        #expect(fixture.session.accountEmail?.isConfirmed == true)
        #expect(fixture.published.isEmpty)
    }

    @Test("An ended session noticed while asking for a code signs the account out")
    func sendUnauthorized() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.errors = [EmailConfirmationError.unauthorized]
        fixture.auth.reloadErrors = [Fixture.staleSession]
        await #expect(throws: EmailConfirmationError.unauthorized) {
            _ = try await fixture.session.sendEmailCode(for: .confirm, using: fixture.service)
        }
        #expect(fixture.session.authState == .signedOut)
    }

    @Test("Offline or without a token, no code is asked for", arguments: [true, false])
    func sendWithoutToken(isOffline: Bool) async throws {
        let fixture = try await Fixture.signedIn()
        fixture.auth.idTokenErrors = [isOffline ? Fixture.offline : NSError(domain: "FIRAuthErrorDomain", code: 17020)]
        await #expect(throws: isOffline ? EmailConfirmationError.offline : .network) {
            _ = try await fixture.session.sendEmailCode(for: .confirm, using: fixture.service)
        }
        #expect(fixture.service.calls.isEmpty)
    }

    // MARK: - Confirming

    @Test("After confirming, the account is reloaded without a new sign-in")
    func confirms() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.serverConfirms()
        #expect(try await fixture.confirm(Fixture.ownChallenge) == .confirmed)
        #expect(fixture.auth.reloadCount == 1)
        #expect(fixture.session.accountEmail == AccountEmail(address: Fixture.oldAddress, isConfirmed: true))
        #expect(fixture.published.isEmpty)
        #expect(fixture.auth.signInEmails.count == 1)
    }

    @Test("A confirmation counts even when the account can't be reloaded")
    func confirmsWithoutReload() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.auth.reloadErrors = [Fixture.offline]
        #expect(try await fixture.confirm(Fixture.ownChallenge) == .confirmed)
        #expect(fixture.session.accountEmail?.isConfirmed == true)
    }

    @Test("After an unclear answer the account is asked first", arguments: [
        EmailConfirmationError.network, .offline, .invalidResponse, .unavailable, .expired, .startAgain, .unauthorized
    ])
    func confirmAfterLostReply(failure: EmailConfirmationError) async throws {
        let confirmed = try await Fixture.signedIn()
        confirmed.service.errors = [failure]
        confirmed.serverConfirms()
        #expect(try await confirmed.confirm(Fixture.ownChallenge) == .confirmed)

        let unconfirmed = try await Fixture.signedIn()
        unconfirmed.service.errors = [failure]
        await #expect(throws: failure) { _ = try await unconfirmed.confirm(Fixture.ownChallenge) }
        #expect(unconfirmed.auth.reloadCount == 1)
        #expect(unconfirmed.session.accountEmail?.isConfirmed == false)
    }

    @Test("A code isn't called expired while the account can't be asked", arguments: [
        EmailConfirmationError.expired, .startAgain
    ])
    func expiredWithoutReload(failure: EmailConfirmationError) async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.errors = [failure]
        fixture.auth.reloadErrors = [Fixture.offline]
        await #expect(throws: EmailConfirmationError.network) { _ = try await fixture.confirm(Fixture.ownChallenge) }
    }

    @Test("A clear refusal is reported as it is", arguments: [
        EmailConfirmationError.wrongCode(attemptsLeft: 2), .tooManyTries, .rateLimited(retryAfter: 40, longWait: nil), .notAllowed
    ])
    func confirmRefused(failure: EmailConfirmationError) async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.errors = [failure]
        await #expect(throws: failure) { _ = try await fixture.confirm(Fixture.ownChallenge) }
        #expect(fixture.auth.reloadCount == 0)
        #expect(!fixture.session.needsPassword(for: .sendCode))
    }

    @Test("Leaving the page doesn't stop a confirmation")
    func confirmSurvivesCancellation() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.serverConfirms()
        let gate = Gate()
        fixture.service.onCall = { await gate.wait() }
        let task = Task { try await fixture.confirm(Fixture.ownChallenge) }
        await gate.waitUntilHeld()
        task.cancel()
        gate.open()
        #expect(try await task.value == .confirmed)
        #expect(fixture.session.accountEmail?.isConfirmed == true)
    }

    // MARK: - Changing

    @Test("A change refreshes the token, sends the code, then signs in with the new address")
    func changes() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.auth.confirmedEmails = [Fixture.newAddress]
        fixture.service.onCall = {
            #expect(fixture.auth.idTokenRequests.last == "u-1+forced")
            #expect(fixture.auth.signInEmails == [Fixture.oldAddress])
            #expect(fixture.defaults.object(forKey: "session.pendingCheck") != nil)
            // The server ends the sessions before it answers, and Firebase may notice.
            fixture.auth.setCurrentAndNotify(nil)
            await fixture.settle()
            #expect(fixture.session.authState == fixture.account)
        }

        #expect(try await fixture.confirm() == .changed)
        await fixture.settle()
        #expect(fixture.service.calls == ["check 12345678"])
        #expect(fixture.auth.signInEmails == [Fixture.oldAddress, Fixture.newAddress])
        #expect(fixture.auth.receivedPasswords == [Fixture.password, Fixture.password])
        // One step on screen: the same account with its new address.
        #expect(fixture.published == [fixture.changedAccount])
        #expect(fixture.session.accountEmail == AccountEmail(address: Fixture.newAddress, isConfirmed: true))
        #expect(fixture.restored == [Fixture.uid])
        #expect(fixture.session.needsPassword(for: .checkCode))
        #expect(fixture.defaults.object(forKey: "session.pendingCheck") == nil)
    }

    @Test("When the change stopped, the old address signs in again", arguments: [
        EmailChangeStop.emailInUse, .failed
    ])
    func changeStopped(stop: EmailChangeStop) async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.errors = [EmailConfirmationError.changeStopped(stop)]
        #expect(try await fixture.confirm() == .notChanged(stop))
        await fixture.settle()
        #expect(fixture.auth.signInEmails == [Fixture.oldAddress, Fixture.oldAddress])
        #expect(fixture.published.isEmpty)
        #expect(fixture.restored == [Fixture.uid])
        #expect(fixture.defaults.object(forKey: "session.pendingCheck") == nil)
    }

    @Test("After an unclear or lost answer, the new address is tried before the old", arguments: [
        EmailConfirmationError.changeStopped(.unclear), .network, .offline, .invalidResponse
    ])
    func changeUnclear(failure: EmailConfirmationError) async throws {
        let done = try await Fixture.signedIn()
        done.service.errors = [failure]
        #expect(try await done.confirm() == .changed)
        #expect(done.auth.signInEmails == [Fixture.oldAddress, Fixture.newAddress])

        let notDone = try await Fixture.signedIn()
        notDone.service.errors = [failure]
        notDone.auth.signInErrors = [Fixture.newAddress: [Fixture.mismatch]]
        #expect(try await notDone.confirm() == .notChanged(.unclear))
        #expect(notDone.auth.signInEmails == [Fixture.oldAddress, Fixture.newAddress, Fixture.oldAddress])
        #expect(notDone.session.authState == notDone.account)
        // The server may still be at it, so the new session is checked later.
        #expect(notDone.defaults.object(forKey: "session.pendingCheck") != nil)
    }

    @Test("Another account behind the new address isn't taken for this one")
    func newAddressIsAnotherAccount() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.errors = [EmailConfirmationError.network]
        fixture.auth.signInUID = "someone-else"
        fixture.auth.onSignOut = { fixture.auth.signInUID = Fixture.uid }

        #expect(try await fixture.confirm() == .notChanged(.unclear))
        await fixture.settle()
        #expect(fixture.auth.signInEmails == [Fixture.oldAddress, Fixture.newAddress, Fixture.oldAddress])
        #expect(fixture.session.authState == fixture.account)
        #expect(fixture.published.isEmpty)
    }

    @Test("A definite refusal leaves the account and the password as they were", arguments: [
        EmailConfirmationError.wrongCode(attemptsLeft: 2), .tooManyTries, .emailInUse, .unavailable,
        .rateLimited(retryAfter: 40, longWait: nil), .expired, .startAgain, .unauthorized
    ])
    func changeRefused(failure: EmailConfirmationError) async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.errors = [failure]
        await #expect(throws: failure) { _ = try await fixture.confirm() }
        await fixture.settle()
        #expect(fixture.auth.signInEmails.count == 1)
        #expect(fixture.published.isEmpty)
        #expect(!fixture.session.needsPassword(for: .checkCode))
        #expect(fixture.defaults.object(forKey: "session.pendingCheck") == nil)

        // The hold is over: a real sign-out counts.
        fixture.auth.setCurrentAndNotify(nil)
        await fixture.settle()
        #expect(fixture.session.authState == .signedOut)
    }

    @Test("A used code with an ended session means the change may be done", arguments: [
        EmailConfirmationError.unauthorized, .startAgain, .expired
    ])
    func repeatedChange(failure: EmailConfirmationError) async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.errors = [failure]
        fixture.service.onCall = { fixture.auth.idTokenErrors = [Fixture.staleSession] }
        #expect(try await fixture.confirm() == .changed)
        #expect(fixture.published == [fixture.changedAccount])
    }

    @Test("A session that ended before the code was sent signs in with either address")
    func endedSessionBeforeChange() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.auth.idTokenErrors = [Fixture.staleSession]
        #expect(try await fixture.confirm() == .changed)
        #expect(fixture.service.calls.isEmpty)
    }

    @Test("Offline before the code is sent, nothing happens and it can be tried again")
    func offlineBeforeChange() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.auth.idTokenErrors = [Fixture.offline]
        await #expect(throws: EmailConfirmationError.offline) { _ = try await fixture.confirm() }
        #expect(fixture.service.calls.isEmpty)
        #expect(try await fixture.confirm() == .changed)
    }

    @Test("When signing in again fails, a typed password goes on with the change")
    func finishesWithTypedPassword() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.auth.signInErrors = [Fixture.newAddress: [Fixture.offline, Fixture.mismatch]]
        fixture.service.onCall = { fixture.auth.setCurrentAndNotify(nil) }

        #expect(try await fixture.confirm() == .signInNeeded(.network))
        await fixture.settle()
        #expect(fixture.published.isEmpty)
        #expect(fixture.session.needsPassword(for: .checkCode))

        await #expect(throws: SessionManager.AuthError.missingPassword) {
            _ = try await fixture.session.finishEmailChange(password: "")
        }
        #expect(try await fixture.session.finishEmailChange(password: "typo") == .signInNeeded(.credentialsMismatch))
        #expect(fixture.published.isEmpty)
        #expect(try await fixture.session.finishEmailChange(password: Fixture.password) == .changed)
        #expect(fixture.published == [fixture.changedAccount])
        #expect(fixture.service.calls.count == 1)
        await #expect(throws: EmailConfirmationError.startAgain) {
            _ = try await fixture.session.finishEmailChange(password: Fixture.password)
        }
    }

    @Test("Confirming again while a change waits for the password keeps that change")
    func confirmsAgainWhileWaiting() async throws {
        let fixture = try await Fixture.signedIn()
        #expect(!fixture.session.isEmailChangeWaitingForPassword)
        #expect(try await fixture.leaveChangeUnfinished() == .signInNeeded(.network))
        #expect(fixture.session.isEmailChangeWaitingForPassword)

        #expect(try await fixture.confirm() == .signInNeeded(nil))
        await fixture.settle()
        #expect(fixture.service.calls.count == 1)
        #expect(fixture.published.isEmpty)
        #expect(try await fixture.session.finishEmailChange(password: Fixture.password) == .changed)
        #expect(!fixture.session.isEmailChangeWaitingForPassword)
    }

    @Test("Leaving an unfinished change shows the account Firebase really has", arguments: [true, false])
    func abandonsChange(sessionEnded: Bool) async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.errors = [EmailConfirmationError.network]
        fixture.auth.emailAuthError = Fixture.offline
        #expect(try await fixture.confirm() == .signInNeeded(.network))
        if sessionEnded { fixture.auth.idTokenErrors = [Fixture.staleSession] }

        await fixture.session.abandonEmailChange()
        await fixture.settle()
        #expect(fixture.session.authState == (sessionEnded ? .signedOut : fixture.account))
        #expect(fixture.published == (sessionEnded ? [.signedOut] : []))
        await #expect(throws: EmailConfirmationError.startAgain) {
            _ = try await fixture.session.finishEmailChange(password: Fixture.password)
        }
    }

    @Test("Leaving the page doesn't stop a change halfway")
    func changeSurvivesCancellation() async throws {
        let fixture = try await Fixture.signedIn()
        let gate = Gate()
        fixture.service.onCall = { await gate.wait() }
        let task = Task { try await fixture.confirm() }
        await gate.waitUntilHeld()
        task.cancel()
        gate.open()
        #expect(try await task.value == .changed)
    }

    // MARK: - Something else happens meanwhile

    @Test("Whatever is asked for during a change waits for it, then happens", arguments: Step.allCases)
    func stepDuringChange(step: Step) async throws {
        let fixture = try await Fixture.signedIn()
        let gate = Gate()
        fixture.service.onCall = { await gate.wait() }
        let change = Task { try await fixture.confirm() }
        await gate.waitUntilHeld()
        let other = Task { try await step.run(in: fixture) }
        await fixture.settle()
        #expect(fixture.session.authState == fixture.account)
        #expect(fixture.auth.signInEmails == [Fixture.oldAddress])
        gate.open()
        #expect(try await change.value == .changed)
        try await other.value
        await fixture.settle()
        #expect(fixture.session.authState == step.authState)
        #expect(fixture.session.accountEmail?.address == step.address)
    }

    @Test("Anything else ends a change that waits for the password", arguments: Step.allCases)
    func stepAfterUnfinishedChange(step: Step) async throws {
        let fixture = try await Fixture.signedIn()
        fixture.auth.signInErrors = [Fixture.newAddress: [Fixture.offline]]
        #expect(try await fixture.confirm() == .signInNeeded(.network))

        try await step.run(in: fixture)
        await fixture.settle()
        #expect(fixture.session.authState == step.authState)
        await #expect(throws: EmailConfirmationError.startAgain) {
            _ = try await fixture.session.finishEmailChange(password: Fixture.password)
        }
    }

    @Test("A page about resetting that closes doesn't end a change of email")
    func abandonedResetKeepsChange() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.onCall = { fixture.auth.setCurrentAndNotify(nil) }
        fixture.auth.signInErrors = [Fixture.newAddress: [Fixture.offline]]
        #expect(try await fixture.confirm() == .signInNeeded(.network))
        await fixture.session.abandonPasswordReset()
        #expect(fixture.session.authState == fixture.account)
        #expect(try await fixture.session.finishEmailChange(password: Fixture.password) == .changed)
    }

    @Test("An answer about a code that arrives after something else says nothing any more", arguments: Step.allCases, [
        true, false
    ])
    func stepDuringRequest(step: Step, codeIsBeingSent: Bool) async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.isAlreadyConfirmed = true
        fixture.service.onCall = { try? await step.run(in: fixture, resetting: Fixture.oldAddress) }
        // A reset keeps the account, so the answer still counts.
        let request: () async throws -> Void = {
            if codeIsBeingSent {
                _ = try await fixture.session.sendEmailCode(for: .confirm, using: fixture.service)
            } else {
                _ = try await fixture.confirm(Fixture.ownChallenge)
            }
        }
        if step == .reset {
            try await request()
        } else {
            await #expect(throws: EmailConfirmationError.unauthorized) { try await request() }
            #expect(fixture.auth.reloadCount == 0)
        }
        await fixture.settle()
        #expect(fixture.session.accountEmail?.address == (step == .reset ? Fixture.oldAddress : step.address))
        #expect(fixture.session.accountEmail?.isConfirmed == (step.address == nil ? nil : step == .reset))
    }

    @Test("An account found deleted while its code was checked is removed")
    func deletedElsewhereDuringRequest() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.errors = [EmailConfirmationError.unauthorized]
        fixture.auth.reloadErrors = [Fixture.userNotFound]
        await #expect(throws: EmailConfirmationError.unauthorized) { _ = try await fixture.confirm(Fixture.ownChallenge) }
        await fixture.settle()
        #expect(fixture.session.authState == .signedOut)
        #expect(fixture.isDeleted)
    }

    @Test("An account deleted during a change isn't signed in again")
    func deletedDuringChange() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.errors = [EmailConfirmationError.unauthorized]
        fixture.service.onCall = {
            fixture.auth.idTokenErrors = [Fixture.userNotFound]
            fixture.auth.emailAuthError = Fixture.mismatch
        }
        await #expect(throws: EmailConfirmationError.unauthorized) { _ = try await fixture.confirm() }
        await fixture.settle()
        #expect(fixture.auth.signInEmails.count == 1)
        #expect(!fixture.session.isEmailChangeWaitingForPassword)
        #expect(fixture.session.authState == .signedOut)
        #expect(fixture.isDeleted)
    }

    @Test("An account that was deleted before the code was sent asks for no password")
    func deletedBeforeChange() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.auth.idTokenErrors = [Fixture.userNotFound]
        await #expect(throws: EmailConfirmationError.unauthorized) { _ = try await fixture.confirm() }
        await fixture.settle()
        #expect(fixture.service.calls.isEmpty)
        #expect(fixture.auth.signInEmails.count == 1)
        #expect(fixture.session.authState == .signedOut)
        #expect(fixture.isDeleted)
    }

    // MARK: - Checked again later

    @Test("A change that finishes after signing in with the old address shows up later", arguments: [true, false])
    func lateChange(afterRelaunch: Bool) async throws {
        var fixture = try await Fixture.signedIn()
        fixture.service.errors = [EmailConfirmationError.network]
        fixture.auth.signInErrors = [Fixture.newAddress: [Fixture.mismatch]]
        #expect(try await fixture.confirm() == .notChanged(.unclear))
        #expect(fixture.session.accountEmail?.address == Fixture.oldAddress)
        #expect(fixture.sessionCheckNeed == .routine)
        if afterRelaunch {
            fixture = Fixture(defaults: fixture.defaults, auth: fixture.auth, wallClock: fixture.wallClock)
            await fixture.settle()
        }

        fixture.auth.serverUser = AuthSessionUser(uid: Fixture.uid, email: Fixture.newAddress, isEmailConfirmed: true)
        // Without an answer the account stays as it is, and the check too.
        fixture.wallClock.date += 200
        fixture.auth.reloadErrors = [Fixture.offline]
        await fixture.session.recheckSessionIfNeeded()
        #expect(fixture.session.accountEmail?.address == Fixture.oldAddress)
        #expect(fixture.sessionCheckNeed == .routine)

        await fixture.session.recheckSessionIfNeeded()
        #expect(fixture.session.authState == fixture.changedAccount)
        #expect(fixture.session.accountEmail == AccountEmail(address: Fixture.newAddress, isConfirmed: true))
        #expect(fixture.sessionCheckNeed == .none)
    }

    @Test("A reset in between doesn't make the later check forget the address")
    func lateChangeAfterReset() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.errors = [EmailConfirmationError.network]
        fixture.auth.signInErrors = [Fixture.newAddress: [Fixture.mismatch]]
        #expect(try await fixture.confirm() == .notChanged(.unclear))
        let reset = FakePasswordResetService()
        reset.errors = [.network]
        let submission = PasswordResetSubmission(
            email: Fixture.oldAddress, challengeID: "r-1", ticket: "t-1", newPassword: "newer password"
        )
        #expect(try await fixture.session.finishPasswordReset(submission, using: reset) == .signedIn)

        fixture.auth.serverUser = AuthSessionUser(uid: Fixture.uid, email: Fixture.newAddress)
        await fixture.session.recheckSessionIfNeeded()
        #expect(fixture.session.accountEmail?.address == Fixture.newAddress)
    }

    @Test("The check after a reset alone doesn't reload the account")
    func resetCheckIsUnchanged() async throws {
        let fixture = try await Fixture.signedIn()
        let reset = FakePasswordResetService()
        reset.errors = [.network]
        let submission = PasswordResetSubmission(
            email: Fixture.oldAddress, challengeID: "r-1", ticket: "t-1", newPassword: "newer password"
        )
        #expect(try await fixture.session.finishPasswordReset(submission, using: reset) == .signedIn)
        #expect(fixture.sessionCheckNeed == .routine)
        await fixture.session.recheckSessionIfNeeded()
        #expect(fixture.auth.reloadCount == 0)
    }

    @Test("A refusal that Firebase can't explain yet is looked at again", arguments: [
        EmailConfirmationError.unauthorized, .expired, .startAgain
    ])
    func unexplainedRefusalOfChange(failure: EmailConfirmationError) async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.errors = [failure]
        fixture.service.onCall = { fixture.auth.idTokenErrors = [Fixture.offline] }
        await #expect(throws: failure) { _ = try await fixture.confirm() }
        await fixture.settle()
        #expect(fixture.session.authState == fixture.account)
        #expect(!fixture.session.isEmailChangeWaitingForPassword)
        #expect(fixture.sessionCheckNeed == .routine)
        await fixture.expectLaterCheckSignsOut()
    }

    @Test("The same goes for asking for a code and for confirming", arguments: [true, false])
    func unexplainedRefusalOfRequest(codeIsBeingSent: Bool) async throws {
        let fixture = try await Fixture.signedIn()
        #expect(fixture.sessionCheckNeed == .none)
        fixture.service.errors = [EmailConfirmationError.unauthorized]
        fixture.auth.reloadErrors = [Fixture.offline]
        await #expect(throws: EmailConfirmationError.unauthorized) {
            if codeIsBeingSent {
                _ = try await fixture.session.sendEmailCode(for: .confirm, using: fixture.service)
            } else {
                _ = try await fixture.confirm(Fixture.ownChallenge)
            }
        }
        #expect(fixture.session.authState == fixture.account)
        #expect(fixture.sessionCheckNeed == .routine)
        await fixture.expectLaterCheckSignsOut()
    }

    // MARK: - Changed on another device

    @Test("An address confirmed or changed on another device shows up when a screen asks", arguments: [
        Fixture.oldAddress, Fixture.newAddress
    ])
    func refreshes(address: String) async throws {
        let fixture = try await Fixture.signedIn()
        fixture.auth.serverUser = AuthSessionUser(uid: Fixture.uid, email: address, isEmailConfirmed: true)
        await fixture.session.refreshAccountEmail()
        #expect(fixture.session.accountEmail == AccountEmail(address: address, isConfirmed: true))
        #expect(fixture.session.authState == .signedIn(uid: Fixture.uid, email: address))
        #expect(!fixture.session.needsPassword(for: .sendCode))
    }

    @Test("Without a connection, refreshing changes nothing")
    func refreshesOffline() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.auth.reloadErrors = [Fixture.offline]
        await fixture.session.refreshAccountEmail()
        await fixture.settle()
        #expect(fixture.auth.reloadCount == 1)
        #expect(fixture.published.isEmpty)
        #expect(fixture.sessionCheckNeed == .none)
    }

    @Test("A guest, and an account that is being changed, aren't refreshed")
    func refreshesNothing() async throws {
        let guest = Fixture()
        guest.session.continueAsGuest()
        await guest.session.refreshAccountEmail()
        #expect(guest.auth.reloadCount == 0)

        let fixture = try await Fixture.signedIn()
        #expect(try await fixture.leaveChangeUnfinished(sessionEnded: false) == .signInNeeded(.network))
        await fixture.session.refreshAccountEmail()
        #expect(fixture.auth.reloadCount == 0)
        #expect(fixture.session.isEmailChangeWaitingForPassword)
        #expect(fixture.published.isEmpty)
    }

    @Test("Refreshing that had to wait for a change does nothing while that change waits for the password")
    func refreshAfterUnfinishedChange() async throws {
        let fixture = try await Fixture.signedIn()
        let gate = Gate()
        fixture.auth.onReload = { await gate.wait() }
        let first = Task { await fixture.session.refreshAccountEmail() }
        await gate.waitUntilHeld()
        // Both start before the change holds the account.
        let change = Task { try await fixture.leaveChangeUnfinished(sessionEnded: false) }
        await fixture.settle()
        let second = Task { await fixture.session.refreshAccountEmail() }
        await fixture.settle()
        gate.open()

        await first.value
        #expect(try await change.value == .signInNeeded(.network))
        await second.value
        #expect(fixture.auth.reloadCount == 1)
        #expect(fixture.session.isEmailChangeWaitingForPassword)
    }

    // MARK: - Entering the password again

    @Test("Entering the password again keeps everything on screen", arguments: [true, false])
    func signsInAgain(isRight: Bool) async throws {
        let fixture = try await Fixture.signedIn()
        fixture.clock.advance(301)
        #expect(fixture.session.needsPassword(for: .sendCode))
        if isRight {
            try await fixture.session.signInAgain(password: Fixture.password)
        } else {
            fixture.auth.emailAuthError = Fixture.mismatch
            await #expect(throws: SessionManager.AuthError.credentialsMismatch) {
                try await fixture.session.signInAgain(password: "typo")
            }
        }
        await fixture.settle()
        #expect(fixture.auth.signInEmails.last == Fixture.oldAddress)
        #expect(fixture.published.isEmpty)
        #expect(fixture.session.needsPassword(for: .sendCode) != isRight)
    }

    @Test("Signing in again never lands in another account")
    func signInAgainElsewhere() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.auth.signInUID = "u-2"
        await #expect(throws: SessionManager.AuthError.credentialsMismatch) {
            try await fixture.session.signInAgain(password: Fixture.password)
        }
        await fixture.settle()
        #expect(fixture.published == [.signedOut])
    }
}

private extension EmailSessionFixture {
    func expectLaterCheckSignsOut(sourceLocation: SourceLocation = #_sourceLocation) async {
        auth.idTokenErrors = [Self.staleSession]
        await session.recheckSessionIfNeeded()
        await settle()
        #expect(session.authState == .signedOut, sourceLocation: sourceLocation)
        #expect(sessionCheckNeed == .none, sourceLocation: sourceLocation)
    }

    func serverConfirms() {
        auth.serverUser = AuthSessionUser(uid: Self.uid, email: Self.oldAddress, isEmailConfirmed: true)
    }
}

/// What else can happen to the account while something about its email is going on.
enum Step: CaseIterable, Sendable {
    case signOut, signInElsewhere, delete, reset

    @MainActor
    func run(in fixture: EmailSessionFixture, resetting email: String = EmailSessionFixture.newAddress) async throws {
        switch self {
        case .signOut:
            try await fixture.session.signOut()
        case .signInElsewhere:
            // The change itself still signs in to its own account.
            fixture.auth.signInUIDs = ["other@example.com": "u-2"]
            try await fixture.session.signIn(email: "other@example.com", password: "another one 2")
        case .delete:
            try await fixture.session.deleteAccount(using: Deletion())
        case .reset:
            let submission = PasswordResetSubmission(
                email: email, challengeID: "r-1", ticket: "t-1", newPassword: "newer password"
            )
            _ = try await fixture.session.finishPasswordReset(submission, using: FakePasswordResetService())
        }
    }

    /// Once it's over, for an account whose email was changed.
    var address: String? {
        switch self {
        case .signOut, .delete: nil
        case .signInElsewhere: "other@example.com"
        case .reset: EmailSessionFixture.newAddress
        }
    }

    var authState: SessionManager.AuthState {
        address.map { .signedIn(uid: self == .reset ? EmailSessionFixture.uid : "u-2", email: $0) } ?? .signedOut
    }

    private struct Deletion: AccountDeleting {
        func deleteAccount(idToken _: String) async throws {}
    }
}

/// Holds one call until the test opens it.
@MainActor
private final class Gate {
    private var isOpen = false
    private(set) var isHeld = false

    func wait() async {
        isHeld = true
        while !isOpen { await Task.yield() }
    }

    func waitUntilHeld() async {
        while !isHeld { await Task.yield() }
    }

    func open() { isOpen = true }
}

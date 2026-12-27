import Foundation
import Testing
@testable import bingeable

/// How long a password is kept after signing up or in, seen through what the session asks for.
@MainActor
struct RecentPasswordTests {
    typealias Fixture = EmailSessionFixture

    @Test("For five minutes after signing up or in, no password is needed", arguments: [true, false])
    func fiveMinutes(signsUp: Bool) async throws {
        let fixture = Fixture()
        if signsUp {
            try await fixture.session.signUp(email: Fixture.oldAddress, password: Fixture.password)
        } else {
            try await fixture.session.signIn(email: Fixture.oldAddress, password: Fixture.password)
        }
        fixture.clock.advance(299)
        #expect(!fixture.session.needsPassword(for: .sendCode))
        #expect(!fixture.session.needsPassword(for: .checkCode))
        fixture.clock.advance(1)
        #expect(fixture.session.needsPassword(for: .sendCode))
        #expect(fixture.session.needsPassword(for: .checkCode))

        await #expect(throws: EmailConfirmationError.signInAgain) {
            _ = try await fixture.session.sendEmailCode(for: .change(to: Fixture.newAddress), using: fixture.service)
        }
        await #expect(throws: EmailConfirmationError.signInAgain) { _ = try await fixture.confirm() }
        #expect(fixture.service.calls.isEmpty)
    }

    @Test("A session restored at launch needs the password")
    func restoredSession() async {
        let auth = FakeAuthAdapter()
        auth.setCurrentAndNotify(AuthSessionUser(uid: Fixture.uid, email: Fixture.oldAddress))
        let fixture = Fixture(auth: auth)
        await fixture.settle()
        #expect(fixture.session.authState == fixture.account)
        #expect(fixture.session.needsPassword(for: .sendCode))
    }

    @Test("A change that started in time keeps the password until its code expires")
    func keptUntilCodeExpires() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.clock.advance(120)
        _ = try await fixture.session.sendEmailCode(for: .change(to: Fixture.newAddress), using: fixture.service)
        fixture.clock.advance(599)
        // The code can still be entered, but another change can't start.
        #expect(!fixture.session.needsPassword(for: .checkCode))
        #expect(fixture.session.needsPassword(for: .sendCode))
        fixture.clock.advance(1)
        #expect(fixture.session.needsPassword(for: .checkCode))
    }

    @Test("New codes can't stretch it past fifteen minutes")
    func fifteenMinutesAtMost() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.clock.advance(290)
        _ = try await fixture.session.sendEmailCode(for: .change(to: Fixture.newAddress), using: fixture.service)
        fixture.clock.advance(500)
        _ = try await fixture.session.resendEmailCode(for: Fixture.changeChallenge, using: fixture.service)
        fixture.clock.advance(109)
        #expect(!fixture.session.needsPassword(for: .checkCode))
        fixture.clock.advance(1)
        #expect(fixture.session.needsPassword(for: .checkCode))
    }

    @Test("A code for the account's own address, or a refused change, doesn't stretch it")
    func otherCodesDontKeepIt() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.clock.advance(200)
        _ = try await fixture.session.sendEmailCode(for: .confirm, using: fixture.service)
        fixture.service.errors = [EmailConfirmationError.dailyLimit]
        _ = try? await fixture.session.sendEmailCode(for: .change(to: Fixture.newAddress), using: fixture.service)
        fixture.clock.advance(100)
        #expect(fixture.session.needsPassword(for: .checkCode))
    }

    @Test("A short code never shortens it")
    func shortCode() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.expiresIn = 10
        _ = try await fixture.session.sendEmailCode(for: .change(to: Fixture.newAddress), using: fixture.service)
        fixture.clock.advance(299)
        #expect(!fixture.session.needsPassword(for: .checkCode))
    }

    @Test("It isn't used once its time ran out while the code was being checked")
    func runsOutDuringTheCheck() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.service.onCall = { fixture.clock.advance(300) }
        #expect(try await fixture.confirm() == .signInNeeded(nil))
        #expect(fixture.auth.signInEmails.count == 1)
        #expect(try await fixture.session.finishEmailChange(password: Fixture.password) == .changed)
    }

    @Test("It's gone when its time is over, without anyone asking")
    func timer() async throws {
        let fixture = try await Fixture.signedIn()
        #expect(fixture.keepsPassword)
        await fixture.sleeper.waitForRequests(1)
        #expect(await fixture.sleeper.requested == [300_000_000_000])
        fixture.clock.advance(300)
        await fixture.sleeper.releaseAll()
        await fixture.settle()
        #expect(!fixture.keepsPassword)
    }

    @Test("It's gone when the app comes back after a long sleep")
    func returnToTheApp() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.clock.advance(60)
        fixture.session.forgetExpiredPassword()
        #expect(fixture.keepsPassword)
        fixture.clock.advance(3_600)
        fixture.session.forgetExpiredPassword()
        #expect(!fixture.keepsPassword)
    }

    @Test("Signing out, an ended session, a switch, a deletion and a reset all clear it")
    func cleared() async throws {
        let steps: [(String, (Fixture) async throws -> Void)] = [
            ("sign out", { try await $0.session.signOut() }),
            ("ended session", { $0.auth.setCurrentAndNotify(nil) }),
            ("switch", { $0.auth.setCurrentAndNotify(AuthSessionUser(uid: "u-2", email: "other@example.com")) }),
            ("failed sign-in", {
                $0.auth.emailAuthError = Fixture.mismatch
                try? await $0.session.signIn(email: "other@example.com", password: "typo")
            }),
            ("deletion", { try? await $0.session.deleteAccount(using: FailingDeletion()) }),
            ("reset", {
                let submission = PasswordResetSubmission(
                    email: Fixture.oldAddress, challengeID: "r-1", ticket: "t-1", newPassword: "newer password"
                )
                _ = try await $0.session.finishPasswordReset(submission, using: FakePasswordResetService())
            }),
            ("refused as too old", {
                $0.service.errors = [EmailConfirmationError.signInAgain]
                _ = try? await $0.session.sendEmailCode(for: .change(to: Fixture.newAddress), using: $0.service)
            }),
            ("use", { _ = try await $0.confirm() })
        ]
        for (name, step) in steps {
            let fixture = try await Fixture.signedIn()
            #expect(fixture.keepsPassword)
            try await step(fixture)
            await fixture.settle()
            #expect(!fixture.keepsPassword, "\(name)")
            #expect(fixture.session.needsPassword(for: .checkCode), "\(name)")
        }
    }

    @Test("Signing out clears it at once, before Firebase reports the sign-out")
    func clearedBySignOut() async throws {
        let fixture = try await Fixture.signedIn()
        try await fixture.session.signOut()
        #expect(!fixture.keepsPassword)
    }

    @Test("It belongs to one account")
    func tiedToAccount() {
        let start = ContinuousClock.now
        let password = RecentPassword("late night tv 1", uid: "u-1", signedInAt: start)
        #expect(password.value(for: "u-1", at: start) == "late night tv 1")
        #expect(password.value(for: "u-2", at: start) == nil)
        #expect(password.value(for: "u-1", at: start + .seconds(300)) == nil)
    }

    @Test("Printing or dumping it, or the session, shows nothing")
    func redacted() async throws {
        let password = RecentPassword(Fixture.password, uid: "u-1", signedInAt: .now)
        var dumped = ""
        dump(password, to: &dumped)
        dump(Optional(password), to: &dumped)
        #expect(!(dumped + "\(password)" + String(reflecting: password) + String(describing: [password])).contains(Fixture.password))
        #expect(!((password as Any) is any Encodable))

        let fixture = try await Fixture.signedIn()
        let kept = try #require(Mirror(reflecting: fixture.session).children.first { $0.label == "recentPassword" })
        var session = ""
        dump(kept.value, to: &session)
        #expect(session.contains("RecentPassword(redacted)"))
        #expect(!session.contains(Fixture.password))
    }

    @Test("It's never written to the settings")
    func notStored() async throws {
        let fixture = try await Fixture.signedIn()
        fixture.auth.emailAuthError = Fixture.offline
        #expect(try await fixture.confirm() == .signInNeeded(.network))
        #expect(!"\(fixture.defaults.dictionaryRepresentation())".contains(Fixture.password))
    }
}

private extension EmailSessionFixture {
    /// Whether the session still has it, without asking in a way that would drop it.
    var keepsPassword: Bool {
        Mirror(reflecting: session).children.contains { label, value in
            label == "recentPassword" && Mirror(reflecting: value).children.count == 1
        }
    }
}

private struct FailingDeletion: AccountDeleting {
    func deleteAccount(idToken _: String) async throws { throw AccountDeletionError.unavailable }
}

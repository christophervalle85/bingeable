import Combine
import Foundation
import Testing
@testable import bingeable

/// Ending open changes of email after a password reset by link.
@MainActor
struct ResetLinkFollowUpTests {
    typealias Fixture = EmailSessionFixture
    private static let key = "session.resetLinks"

    @Test("Each sign-in within a day of asking for a link ends open changes")
    func everySignInWithinADay() async throws {
        let fixture = Fixture()
        try await fixture.session.sendPasswordReset(email: " Viewer@Example.com ")
        let followUp = fixture.followUp()
        await fixture.settle()
        #expect(fixture.service.calls.isEmpty)

        try await fixture.session.signIn(email: Fixture.oldAddress, password: Fixture.password)
        #expect(await fixture.hasCalled(1))
        #expect(fixture.service.calls == ["end id-u-1"])
        // Nothing more until the next sign-in.
        #expect(await fixture.session.endEmailChanges(using: fixture.service) == nil)

        fixture.wallClock.date += 24 * 60 * 60 - 1
        try await fixture.session.signIn(email: Fixture.oldAddress, password: Fixture.password)
        #expect(await fixture.hasCalled(2))
        withExtendedLifetime(followUp) {}
    }

    @Test("The first sign-in a day or more later is the last that counts", arguments: [true, false])
    func signInAfterADay(hasSignedInBefore: Bool) async throws {
        let fixture = Fixture()
        try await fixture.session.sendPasswordReset(email: Fixture.oldAddress)
        if hasSignedInBefore {
            try await fixture.session.signIn(email: Fixture.oldAddress, password: Fixture.password)
        }
        fixture.wallClock.date += 24 * 60 * 60
        try await fixture.session.signIn(email: Fixture.oldAddress, password: Fixture.password)
        let followUp = fixture.followUp()
        #expect(await fixture.hasCalled(1))
        #expect(fixture.isDone)

        try await fixture.session.signIn(email: Fixture.oldAddress, password: Fixture.password)
        await fixture.settle()
        #expect(fixture.service.calls.count == 1)
        withExtendedLifetime(followUp) {}
    }

    @Test("An answer for an earlier sign-in doesn't count for a new one")
    func answerForEarlierSignIn() async throws {
        let fixture = Fixture()
        try await fixture.session.sendPasswordReset(email: Fixture.oldAddress)
        let isOpen = ProtectedDataFlag(false)
        fixture.service.onCall = {
            guard fixture.service.calls.count == 1 else { return }
            while !isOpen.value { await Task.yield() }
        }
        let followUp = fixture.followUp()
        try await fixture.session.signIn(email: Fixture.oldAddress, password: Fixture.password)
        #expect(await fixture.hasCalled(1))
        fixture.service.errors = [EmailConfirmationError.unavailable]
        try await fixture.session.signIn(email: Fixture.oldAddress, password: Fixture.password)
        #expect(await fixture.hasCalled(2))

        isOpen.value = true
        await fixture.settle()
        #expect(await fixture.session.endEmailChanges(using: fixture.service) == .seconds(60))
        withExtendedLifetime(followUp) {}
    }

    @Test("It still counts for the account after its address changed")
    func changedAddress() async throws {
        let fixture = Fixture()
        try await fixture.session.sendPasswordReset(email: Fixture.oldAddress)
        let followUp = fixture.followUp()
        try await fixture.session.signIn(email: Fixture.oldAddress, password: Fixture.password)
        #expect(await fixture.hasCalled(1))
        try await fixture.session.signIn(email: Fixture.newAddress, password: Fixture.password)
        #expect(await fixture.hasCalled(2))
        withExtendedLifetime(followUp) {}
    }

    @Test("Old records are removed at launch, once the settings can be read", arguments: [true, false])
    func removedAtLaunch(hasSignedIn: Bool) async throws {
        let fixture = Fixture()
        try await fixture.session.sendPasswordReset(email: Fixture.oldAddress)
        if hasSignedIn {
            try await fixture.session.signIn(email: Fixture.oldAddress, password: Fixture.password)
            try await fixture.session.signOut()
        }
        let isUnlocked = ProtectedDataFlag(false)
        func launch(afterDays days: Double) -> Fixture {
            fixture.wallClock.date += days * 86_400
            isUnlocked.value = false
            return Fixture(defaults: fixture.defaults, wallClock: fixture.wallClock, isUnlocked: { isUnlocked.value })
        }

        let early = launch(afterDays: 29)
        isUnlocked.value = true
        early.session.noteProtectedDataAvailability()
        #expect(!early.isDone)

        let late = launch(afterDays: 2)
        #expect(!late.isDone)
        isUnlocked.value = true
        late.session.noteProtectedDataAvailability()
        #expect(late.isDone)
    }

    @Test("A link counts even when Firebase's answer was lost")
    func failedRequestCounts() async throws {
        let fixture = Fixture()
        fixture.auth.passwordResetError = Fixture.offline
        await #expect(throws: (any Error).self) { try await fixture.session.sendPasswordReset(email: Fixture.oldAddress) }
        fixture.auth.passwordResetError = nil
        let followUp = fixture.followUp()
        try await fixture.session.signIn(email: Fixture.oldAddress, password: Fixture.password)
        #expect(await fixture.hasCalled(1))
        withExtendedLifetime(followUp) {}
    }

    @Test("Without a link, or for a new account, nothing is asked")
    func notNeeded() async throws {
        let fixture = Fixture()
        let followUp = fixture.followUp()
        try await fixture.session.signIn(email: Fixture.oldAddress, password: Fixture.password)
        try await fixture.session.signOut()
        try await fixture.session.sendPasswordReset(email: Fixture.newAddress)
        try await fixture.session.signUp(email: Fixture.newAddress, password: Fixture.password)
        await fixture.settle()
        #expect(fixture.service.calls.isEmpty)
        withExtendedLifetime(followUp) {}
    }

    @Test("The link and the sign-in can spell the domain differently", arguments: [false, true])
    func internationalDomain(byCode: Bool) async throws {
        let fixture = Fixture()
        try await fixture.session.sendPasswordReset(email: "viewer@b\u{FC}cher.de")
        let followUp = fixture.followUp()
        if byCode {
            let submission = PasswordResetSubmission(
                email: "Viewer@B\u{DC}CHER.de", challengeID: "ch-1", ticket: "t-1", newPassword: "another one 2"
            )
            _ = try await fixture.session.finishPasswordReset(submission, using: FakePasswordResetService())
        } else {
            try await fixture.session.signIn(email: "viewer@xn--bcher-kva.de", password: Fixture.password)
        }
        #expect(fixture.auth.signInEmails == ["viewer@xn--bcher-kva.de"])
        #expect(await fixture.hasCalled(1))
        withExtendedLifetime(followUp) {}
    }

    @Test("Another account signing in leaves the note for the right one")
    func anotherAccount() async throws {
        let fixture = Fixture()
        try await fixture.session.sendPasswordReset(email: Fixture.oldAddress)
        let followUp = fixture.followUp()
        fixture.auth.signInUID = "u-2"
        try await fixture.session.signIn(email: "other@example.com", password: "another one 2")
        await fixture.settle()
        #expect(fixture.service.calls.isEmpty)

        fixture.auth.signInUID = Fixture.uid
        try await fixture.session.signIn(email: Fixture.oldAddress, password: Fixture.password)
        #expect(await fixture.hasCalled(1))
        withExtendedLifetime(followUp) {}
    }

    @Test("The sign-in doesn't wait for it, and neither does anything after")
    func neverBlocks() async throws {
        let fixture = Fixture()
        try await fixture.session.sendPasswordReset(email: Fixture.oldAddress)
        let isOpen = ProtectedDataFlag(false)
        fixture.service.onCall = { while !isOpen.value { await Task.yield() } }
        let followUp = fixture.followUp()
        try await fixture.session.signIn(email: Fixture.oldAddress, password: Fixture.password)
        #expect(fixture.session.authState == fixture.account)
        #expect(await fixture.hasCalled(1))
        try await fixture.session.signOut()
        await fixture.settle()
        #expect(fixture.session.authState == .signedOut)
        isOpen.value = true
        withExtendedLifetime(followUp) {}
    }

    @Test("A function that isn't there is asked again after longer and longer waits")
    func thinsOut() async throws {
        let fixture = try await fixtureThatKeepsFailing(.unavailable)
        var waits: [TimeInterval] = []
        for _ in 0..<14 {
            let wait = try #require(await fixture.session.endEmailChanges(using: fixture.service))
            waits.append((wait / .seconds(1)).rounded())
            fixture.wallClock.date += wait / .seconds(1)
        }
        #expect(waits.first == 60)
        #expect(zip(waits, waits.dropFirst()).allSatisfy { $0 <= $1 })
        #expect(waits.suffix(4) == [21_600, 21_600, 21_600, 21_600])
        #expect(fixture.service.calls.count == 14)
    }

    @Test("Asked too early, it says how long to wait and sends nothing")
    func notTooFast() async throws {
        let fixture = try await fixtureThatKeepsFailing(.unauthorized)
        #expect(await fixture.session.endEmailChanges(using: fixture.service) == .seconds(60))
        fixture.wallClock.date += 20
        #expect(await fixture.session.endEmailChanges(using: fixture.service) == .seconds(40))
        #expect(fixture.service.calls.count == 1)
    }

    @Test("The server's own wait counts, a short one as a minute", arguments: [(1_200.0, 1_200.0), (2, 60)])
    func retryAfter(server: TimeInterval, expected: TimeInterval) async throws {
        let fixture = try await fixtureThatKeepsFailing(.rateLimited(retryAfter: server, longWait: nil))
        #expect(await fixture.session.endEmailChanges(using: fixture.service) == .seconds(expected))
    }

    @Test("It goes on after a relaunch, and not sooner than it would have")
    func relaunch() async throws {
        let fixture = try await fixtureThatKeepsFailing(.unavailable)
        _ = await fixture.session.endEmailChanges(using: fixture.service)

        let isUnlocked = ProtectedDataFlag(false)
        let next = Fixture(
            defaults: fixture.defaults, auth: fixture.auth, wallClock: fixture.wallClock, isUnlocked: { isUnlocked.value }
        )
        await next.settle()
        isUnlocked.value = true
        next.session.noteProtectedDataAvailability()
        let followUp = next.followUp()
        await next.sleeper.waitForRequests(1)
        #expect(await next.sleeper.requested == [60_000_000_000])
        #expect(next.service.calls.isEmpty)

        next.wallClock.date += 60
        await next.sleeper.releaseAll()
        #expect(await next.hasCalled(1))
        #expect(next.hasNothingToDo)
        withExtendedLifetime(followUp) {}
    }

    @Test("It ends some day", arguments: [31.0, -31.0])
    func endsSomeDay(days: Double) async throws {
        let fixture = try await fixtureThatKeepsFailing(.unavailable)
        fixture.wallClock.date += days * 86_400
        #expect(await fixture.session.endEmailChanges(using: fixture.service) == nil)
        #expect(fixture.service.calls.isEmpty)
    }

    @Test("A clock that was set back doesn't stretch the wait past six hours")
    func clockSetBack() async throws {
        let fixture = try await fixtureThatKeepsFailing(.unavailable)
        _ = await fixture.session.endEmailChanges(using: fixture.service)
        fixture.wallClock.date -= 10 * 86_400
        #expect(await fixture.session.endEmailChanges(using: fixture.service) == .seconds(6 * 60 * 60))
    }

    @Test("Signed out it pauses, and goes on for the same account")
    func pausesWhileSignedOut() async throws {
        let fixture = Fixture()
        try await fixture.session.sendPasswordReset(email: Fixture.oldAddress)
        fixture.service.errors = [EmailConfirmationError.unavailable]
        let followUp = fixture.followUp()
        try await fixture.session.signIn(email: Fixture.oldAddress, password: Fixture.password)
        #expect(await fixture.hasCalled(1))
        try await fixture.session.signOut()
        await fixture.settle()
        #expect(await fixture.session.endEmailChanges(using: fixture.service) == nil)

        fixture.wallClock.date += 60
        try await fixture.session.signIn(email: Fixture.oldAddress, password: Fixture.password)
        #expect(await fixture.hasCalled(2))
        #expect(fixture.hasNothingToDo)
        withExtendedLifetime(followUp) {}
    }

    @Test("The address isn't in the settings, and nothing is left after a deletion", arguments: [true, false])
    func storage(hasSignedIn: Bool) async throws {
        let fixture = Fixture()
        if !hasSignedIn {
            try await fixture.session.signIn(email: Fixture.oldAddress, password: Fixture.password)
        }
        try await fixture.session.sendPasswordReset(email: Fixture.oldAddress)
        let stored = try #require(fixture.defaults.data(forKey: Self.key))
        #expect(!String(decoding: stored, as: UTF8.self).contains("viewer"))
        if hasSignedIn {
            try await fixture.session.signIn(email: Fixture.oldAddress, password: Fixture.password)
        }

        try await fixture.session.deleteAccount(using: Deletion())
        await fixture.settle()
        #expect(fixture.defaults.data(forKey: Self.key) == nil)
    }

    private func fixtureThatKeepsFailing(_ error: EmailConfirmationError) async throws -> Fixture {
        let fixture = Fixture()
        try await fixture.session.sendPasswordReset(email: Fixture.oldAddress)
        try await fixture.session.signIn(email: Fixture.oldAddress, password: Fixture.password)
        fixture.service.errors = Array(repeating: error, count: 20)
        return fixture
    }
}

private extension EmailSessionFixture {
    /// Nothing is kept on the device any more.
    var isDone: Bool { defaults.data(forKey: "session.resetLinks") == nil }

    /// Nothing until the next sign-in.
    var hasNothingToDo: Bool {
        var uid: String?
        session.emailChangesToEnd.sink { uid = $0 }.cancel()
        return uid == nil
    }

    func followUp() -> ResetLinkFollowUp {
        let sleeper = sleeper
        return ResetLinkFollowUp(session: session, service: service) {
            try await sleeper.sleep(nanoseconds: UInt64($0 / .nanoseconds(1)))
        }
    }

    func hasCalled(_ count: Int) async -> Bool {
        let hasCalled = await ProfileTestSupport.waitUntil { service.calls.count == count }
        await settle()
        return hasCalled
    }
}

private struct Deletion: AccountDeleting {
    func deleteAccount(idToken _: String) async throws {}
}

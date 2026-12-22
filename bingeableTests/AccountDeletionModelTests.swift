import Foundation
import Testing
@testable import bingeable

/// What the screens that delete an account show and announce.
@MainActor
struct AccountDeletionModelTests {
    private static let progress = "Deleting your account\u{2026}"
    private static let longWait = "This can take a minute or two."

    @Test("Announces the start, and ends without a message once the account is gone")
    func success() async throws {
        let fixture = try await Fixture()
        fixture.service.onDelete = {
            #expect(fixture.model.isDeleting)
            #expect(!fixture.model.isTakingLong)
            // A second tap starts nothing.
            await fixture.delete()
        }
        await fixture.delete()
        #expect(fixture.service.calls == 1)
        #expect(!fixture.model.isDeleting)
        #expect(fixture.model.message == nil)
        #expect(fixture.announced == [Self.progress])
        #expect(fixture.session.authState == .signedOut)
    }

    @Test("Says that it can take a while only once it has")
    func longWait() async throws {
        let fixture = try await Fixture(waits: true)
        fixture.service.onDelete = {
            #expect(await ProfileTestSupport.waitUntil { fixture.model.isTakingLong })
        }
        await fixture.delete()
        #expect(!fixture.model.isTakingLong)
        #expect(fixture.announced == [Self.progress, Self.longWait])
    }

    @Test("When the account wasn't deleted, it says so and why", arguments: [
        (AccountDeletionError.offline, "You\u{2019}re offline. Your account wasn\u{2019}t deleted."),
        (.unavailable, "Your account wasn\u{2019}t deleted. We can\u{2019}t delete accounts right now. Try again later."),
        (.rateLimited(retryAfter: 40), "Your account wasn\u{2019}t deleted. Try again in 40 seconds."),
        (.unauthorized, "Your account wasn\u{2019}t deleted. Sign in again to delete your account."),
        (.notAllowed, "Your account wasn\u{2019}t deleted. Something went wrong. Try again.")
    ])
    func nothingDeleted(error: AccountDeletionError, message: String) async throws {
        let fixture = try await Fixture()
        fixture.service.errors = [error]
        await fixture.delete()
        #expect(fixture.model.message == message)
        #expect(fixture.announced == [Self.progress, message])

        // Gone while the next try runs.
        fixture.service.onDelete = { #expect(fixture.model.message == nil) }
        await fixture.delete()
        #expect(fixture.model.message == nil)
    }

    @Test("After an attempt that may have run, no message says that the account wasn't deleted", arguments: [
        AccountDeletionError.offline, .unavailable, .rateLimited(retryAfter: 40), .unauthorized, .notAllowed,
        .invalidRequest, .incomplete, .unconfirmed
    ])
    func retry(error: AccountDeletionError) async throws {
        let fixture = try await Fixture()
        fixture.service.errors = [.incomplete, error]
        await fixture.delete()
        #expect(fixture.session.accountDeletion == .unfinished)
        #expect(fixture.model.message == "Couldn\u{2019}t finish deleting your account. Try again.")
        await fixture.delete()
        let message = try #require(fixture.model.message)
        #expect(message == error.localizedDescription)
        #expect(!message.contains("wasn\u{2019}t deleted"))
    }

    @Test("Nor while the account may have been deleted on another device")
    func deletedElsewhere() async throws {
        let fixture = try await Fixture()
        fixture.session.accountDocumentIsMissing(uid: "uid_viewer@example.com")
        #expect(fixture.session.accountDeletion == .checking)
        fixture.service.errors = [.unavailable]
        await fixture.delete()
        #expect(fixture.model.message == AccountDeletionError.unavailable.localizedDescription)
    }

    @Test("If Firebase ended the session meanwhile, the welcome screen takes over without a message")
    func sessionEnded() async throws {
        let fixture = try await Fixture()
        fixture.service.errors = [.unauthorized]
        fixture.service.onDelete = {
            fixture.auth.idTokenErrors = [NSError(domain: "FIRAuthErrorDomain", code: 17021)]
        }
        await fixture.delete()
        #expect(fixture.session.authState == .signedOut)
        #expect(fixture.model.message == nil)
        #expect(fixture.announced == [Self.progress])
    }
}

@MainActor
private final class Fixture {
    let auth = FakeAuthAdapter()
    let session: SessionManager
    let service = Service()
    private(set) var announced: [String] = []
    private(set) var model: AccountDeletionModel!

    /// `waits` lets the wait before "this can take a while" pass at once.
    init(waits: Bool = false) async throws {
        session = SessionManager(
            defaults: ProfileTestSupport.isolatedDefaults(), authAdapter: auth, isProtectedDataAvailable: { true }
        )
        model = AccountDeletionModel(
            sleep: { _ in if !waits { try await Task.sleep(for: .seconds(60)) } },
            announce: { [weak self] in self?.announced.append($0) }
        )
        try await session.signIn(email: "viewer@example.com", password: "password")
        for _ in 0..<50 { await Task.yield() }
    }

    func delete() async { await model.delete(using: service, session: session) }

    @MainActor
    final class Service: AccountDeleting {
        var errors: [AccountDeletionError] = []
        var onDelete: @MainActor () async -> Void = {}
        private(set) var calls = 0

        @MainActor
        func deleteAccount(idToken _: String) async throws {
            calls += 1
            await onDelete()
            if !errors.isEmpty { throw errors.removeFirst() }
        }
    }
}

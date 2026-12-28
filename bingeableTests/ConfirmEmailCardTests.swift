import Combine
import Foundation
import Testing
@testable import bingeable

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ConfirmEmailCardTests {
    private typealias Fixture = EmailSessionFixture
    private static let day: TimeInterval = 24 * 60 * 60

    private let card = ConfirmEmailCardModel()

    private func record(_ fixture: EmailSessionFixture) -> ConfirmEmailCardRecord {
        let wall = fixture.wallClock
        return ConfirmEmailCardRecord(defaults: fixture.defaults) { wall.date }
    }

    private func settle(_ fixture: EmailSessionFixture) async {
        await card.pending?.value
        await fixture.settle()
    }

    // MARK: - Who sees it

    @Test("Only someone signed in with an unconfirmed email sees it")
    func whoSeesIt() async throws {
        let signedOut = Fixture()
        #expect(card.account(in: signedOut.session, record: record(signedOut)) == nil)
        signedOut.session.continueAsGuest()
        #expect(card.account(in: signedOut.session, record: record(signedOut)) == nil)

        let fixture = try await Fixture.signedIn()
        #expect(card.account(in: fixture.session, record: record(fixture)) == .init(uid: Fixture.uid, address: Fixture.oldAddress))
        fixture.auth.serverUser = AuthSessionUser(uid: Fixture.uid, email: Fixture.oldAddress, isEmailConfirmed: true)
        await fixture.session.refreshAccountEmail()
        #expect(card.account(in: fixture.session, record: record(fixture)) == nil, "Confirmed on another device")
    }

    // MARK: - Not now

    @Test("After Not now it comes back once, 3 days later")
    func comesBackOnce() async throws {
        let fixture = try await Fixture.signedIn()
        let record = record(fixture)
        let account = try #require(card.account(in: fixture.session, record: record))
        card.putAway(account, in: record)
        #expect(card.account(in: fixture.session, record: record) == nil)
        fixture.wallClock.date += 3 * Self.day - 1
        #expect(card.account(in: fixture.session, record: record) == nil)
        fixture.wallClock.date += 1
        #expect(card.account(in: fixture.session, record: record) == account)
        // Looking at it doesn't use it up.
        fixture.wallClock.date += 30 * Self.day
        #expect(ConfirmEmailCardModel().account(in: fixture.session, record: record) == account)

        card.putAway(account, in: record)
        for _ in 0..<4 {
            #expect(card.account(in: fixture.session, record: record) == nil)
            fixture.wallClock.date += 100 * Self.day
        }
    }

    @Test("Two taps count once")
    func doubleTap() {
        let defaults = ProfileTestSupport.isolatedDefaults()
        var now = Date(timeIntervalSince1970: 1_790_000_000)
        let record = ConfirmEmailCardRecord(defaults: defaults) { now }
        record.putAway(for: "u-1")
        record.putAway(for: "u-1")
        now += 3 * Self.day
        #expect(!record.isPutAway(for: "u-1"))
    }

    @Test("It is kept for each account, and a clock that is set back doesn't hide the card")
    func perAccount() {
        let defaults = ProfileTestSupport.isolatedDefaults()
        var now = Date(timeIntervalSince1970: 1_790_000_000)
        let record = ConfirmEmailCardRecord(defaults: defaults) { now }
        record.putAway(for: "u-1")
        #expect(record.isPutAway(for: "u-1"))
        #expect(!record.isPutAway(for: "u-2"))
        now -= 10 * Self.day
        #expect(!record.isPutAway(for: "u-1"))
        record.putAway(for: "u-2")
        record.forget("u-1")
        #expect(record.isPutAway(for: "u-2"))
        record.forget("u-2")
        #expect(defaults.object(forKey: ConfirmEmailCardRecord.key) == nil)
    }

    // MARK: - Send code

    @Test("Send code hands the code to its page once")
    func sends() async throws {
        let fixture = try await Fixture.signedIn()
        let account = try #require(card.account(in: fixture.session, record: record(fixture)))
        await fixture.settle()
        #expect(fixture.service.calls.isEmpty, "Nothing before the tap")
        card.sendCode(to: account, session: fixture.session, using: fixture.service)
        #expect(card.isSending)
        card.sendCode(to: account, session: fixture.session, using: fixture.service)
        await settle(fixture)
        #expect(fixture.service.calls == ["send confirm"])
        #expect(!card.isSending)
        #expect(card.takeChallenge(for: account) == Fixture.ownChallenge)
        #expect(card.takeChallenge(for: account) == nil)
    }

    @Test("A code that had to wait has less time left, and is dropped once it is over", arguments: [
        (0.9, 600.0, 60.0), (45.5, 555, 15), (90, 510, 0), (599.5, 1, 0), (600, nil, nil), (4000, nil, nil)
    ] as [(TimeInterval, TimeInterval?, TimeInterval?)])
    func waits(passed: TimeInterval, expiresIn: TimeInterval?, resendIn: TimeInterval?) async throws {
        let fixture = try await Fixture.signedIn()
        let clock = fixture.clock
        let card = ConfirmEmailCardModel { clock.now }
        let account = try #require(card.account(in: fixture.session, record: record(fixture)))
        card.sendCode(to: account, session: fixture.session, using: fixture.service)
        await card.pending?.value
        clock.advance(passed)
        let challenge = card.takeChallenge(for: account)
        #expect(challenge?.expiresIn == expiresIn)
        #expect(challenge?.resendIn == resendIn)
        #expect(card.challenge == nil)
        #expect(card.account(in: fixture.session, record: record(fixture)) == account, "The card is still there.")
    }

    @Test("A code for one account isn't handed to another")
    func codeOfAnotherAccount() async throws {
        let fixture = try await Fixture.signedIn()
        let account = try #require(card.account(in: fixture.session, record: record(fixture)))
        for other in [ConfirmEmailCardModel.Account(uid: "u-2", address: "b@example.com"), nil] {
            card.sendCode(to: account, session: fixture.session, using: fixture.service)
            await settle(fixture)
            #expect(card.challenge != nil)
            #expect(card.takeChallenge(for: other) == nil)
        }
    }

    @Test("A change that waits for the password comes before a code")
    func changeIsWaiting() async throws {
        let fixture = try await Fixture.signedIn()
        let account = try #require(card.account(in: fixture.session, record: record(fixture)))
        _ = try await fixture.leaveChangeUnfinished()
        let calls = fixture.service.calls
        #expect(!card.sendCode(to: account, session: fixture.session, using: fixture.service))
        #expect(!card.isSending)
        #expect(card.pending == nil)
        #expect(fixture.service.calls == calls)
        // The page that opens instead.
        let page = EmailConfirmationModel(
            entry: .newEmail, client: fixture.service, domains: UITestEmailDomainChecker(), session: fixture.session
        )
        #expect(page.step == .password)
        await page.close()?.value
        #expect(card.sendCode(to: account, session: fixture.session, using: fixture.service))
    }

    @Test("Errors stay in the card until the next try", arguments: [
        (EmailConfirmationError.dailyLimit, "We can\u{2019}t send codes right now. Try again tomorrow."),
        (.unavailable, "We can\u{2019}t send codes right now. Try again later."),
        (.undeliverableDomain(.takesNoMail), "example.com can\u{2019}t receive email. Check your email for a typo.")
    ])
    func fails(error: EmailConfirmationError, message: String) async throws {
        let fixture = try await Fixture.signedIn()
        let account = try #require(card.account(in: fixture.session, record: record(fixture)))
        fixture.service.errors = [error]
        card.sendCode(to: account, session: fixture.session, using: fixture.service)
        await settle(fixture)
        #expect(card.message == message)
        #expect(card.challenge == nil)
        card.sendCode(to: account, session: fixture.session, using: fixture.service)
        #expect(card.message == nil)
        await settle(fixture)
        #expect(card.challenge != nil)
    }

    @Test("An email that was confirmed elsewhere takes the card away")
    func alreadyConfirmed() async throws {
        let fixture = try await Fixture.signedIn()
        let account = try #require(card.account(in: fixture.session, record: record(fixture)))
        fixture.service.isAlreadyConfirmed = true
        card.sendCode(to: account, session: fixture.session, using: fixture.service)
        await settle(fixture)
        #expect(card.wasConfirmed)
        #expect(card.account(in: fixture.session, record: record(fixture)) == nil)
    }

    @Test("It is said even when the card is gone before the answer")
    func alreadyConfirmedAndGone() async throws {
        let fixture = try await Fixture.signedIn()
        let account = try #require(card.account(in: fixture.session, record: record(fixture)))
        fixture.service.isAlreadyConfirmed = true
        // The screen takes the card away as soon as it hears that the email is confirmed.
        let screen = fixture.session.$accountEmail.sink { [card] email in
            if email?.isConfirmed == true { card.accountDidChange(to: nil) }
        }
        card.sendCode(to: account, session: fixture.session, using: fixture.service)
        let pending = card.pending
        await pending?.value
        await fixture.settle()
        screen.cancel()
        #expect(card.wasConfirmed)
        #expect(!card.isSending)
    }

    @Test("A cancelled request is no error")
    func cancelled() async throws {
        let fixture = try await Fixture.signedIn()
        let account = try #require(card.account(in: fixture.session, record: record(fixture)))
        fixture.service.errors = [CancellationError()]
        card.sendCode(to: account, session: fixture.session, using: fixture.service)
        await settle(fixture)
        #expect(card.message == nil)
        #expect(!card.isSending)
    }

    @Test("A reply for one account never reaches the next")
    func accountSwitch() async throws {
        let fixture = try await Fixture.signedIn()
        let account = try #require(card.account(in: fixture.session, record: record(fixture)))
        let other = ConfirmEmailCardModel.Account(uid: "u-2", address: "b@example.com")
        fixture.service.errors = [EmailConfirmationError.dailyLimit]
        card.sendCode(to: account, session: fixture.session, using: fixture.service)
        let pending = card.pending
        card.accountDidChange(to: other)
        #expect(!card.isSending)
        await pending?.value
        #expect(card.message == nil)

        fixture.service.errors = []
        card.sendCode(to: account, session: fixture.session, using: fixture.service)
        await settle(fixture)
        #expect(card.challenge != nil)
        card.accountDidChange(to: nil)
        #expect(card.takeChallenge(for: account) == nil)
    }
}

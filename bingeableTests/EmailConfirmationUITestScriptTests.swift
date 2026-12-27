import Foundation
import Testing
@testable import bingeable

/// The practice version that UI tests run against, through the app's own client and session.
@MainActor
struct EmailConfirmationUITestScriptTests {
    private func practice(_ options: String) throws -> (session: SessionManager, client: any EmailConfirming) {
        let script = try #require(EmailConfirmationUITestScript(environment: [
            "UI_TEST_USE_FIXTURE_REPOSITORY": "1", EmailConfirmationUITestScript.environmentKey: options
        ]))
        return (script.makeSessionManager(), script.makeClient())
    }

    private func challenge(_ sending: EmailCodeSending) throws -> EmailChallenge {
        guard case let .sent(challenge) = sending else { throw EmailConfirmationError.invalidResponse }
        return challenge
    }

    /// Enters the password, asks for a change and enters the code.
    private func change(_ options: String, to address: String = "new@example.com") async throws -> (SessionManager, EmailConfirmationResult) {
        let (session, client) = try practice(options)
        #expect(session.needsPassword(for: .sendCode))
        try await session.signInAgain(password: "late night tv 1")
        let challenge = try challenge(await session.sendEmailCode(for: .change(to: address), using: client))
        return (session, try await session.confirmEmail(code: "12345678", for: challenge, using: client))
    }

    @Test("It needs its own switch and the fixtures")
    func needsSwitch() {
        #expect(EmailConfirmationUITestScript(environment: ["UI_TEST_USE_FIXTURE_REPOSITORY": "1"]) == nil)
        #expect(EmailConfirmationUITestScript(environment: [EmailConfirmationUITestScript.environmentKey: ""]) == nil)
    }

    @Test("Confirming works after wrong and expired codes")
    func confirms() async throws {
        let (session, client) = try practice("shortResend")
        #expect(session.accountEmail == AccountEmail(address: "viewer@example.com", isConfirmed: false))
        let challenge = try challenge(await session.sendEmailCode(for: .confirm, using: client))
        #expect(challenge.resendIn == 3)
        await #expect(throws: EmailConfirmationError.wrongCode(attemptsLeft: 4)) {
            _ = try await session.confirmEmail(code: "11111111", for: challenge, using: client)
        }
        await #expect(throws: EmailConfirmationError.expired) {
            _ = try await session.confirmEmail(code: "00000000", for: challenge, using: client)
        }
        #expect(try await session.confirmEmail(code: "12345678", for: challenge, using: client) == .confirmed)
        #expect(session.accountEmail?.isConfirmed == true)
    }

    @Test("Each way of not sending a code", arguments: [
        ("unavailable", EmailConfirmationError.unavailable), ("dailyLimit", .dailyLimit), ("sendFails", .sendFailed),
        ("sendLimited", .rateLimited(retryAfter: 40, longWait: nil)),
        ("sendTomorrow", .rateLimited(retryAfter: 3_600, longWait: .tomorrow)),
        ("sendLater", .rateLimited(retryAfter: 3_600, longWait: .later)), ("sendOffline", .offline)
    ])
    func sendingFails(option: String, expected: EmailConfirmationError) async throws {
        let (session, client) = try practice(option)
        await #expect(throws: expected) { _ = try await session.sendEmailCode(for: .confirm, using: client) }
        _ = try challenge(await session.sendEmailCode(for: .confirm, using: client))
    }

    @Test("An address confirmed elsewhere, and addresses that can't be used")
    func otherAddresses() async throws {
        let (session, client) = try practice("confirmedElsewhere")
        #expect(try await session.sendEmailCode(for: .confirm, using: client) == .alreadyConfirmed)
        #expect(session.accountEmail?.isConfirmed == true)

        try await session.signInAgain(password: "late night tv 1")
        for (address, expected) in [
            ("viewer@example.com", EmailConfirmationError.invalidEmail),
            ("me@totally-fake.zz", .undeliverableDomain(.missing)), ("me@takes-no-mail.zz", .undeliverableDomain(.takesNoMail))
        ] {
            await #expect(throws: expected) { _ = try await session.sendEmailCode(for: .change(to: address), using: client) }
        }
        await #expect(throws: EmailConfirmationError.emailInUse) { _ = try await change("", to: "taken@example.com") }
    }

    @Test("Each way a change can end", arguments: [
        ("", EmailConfirmationResult.changed), ("lostReply", .changed), ("changeUnclearDone", .changed),
        ("changeFails", .notChanged(.failed)), ("changeTaken", .notChanged(.emailInUse)),
        ("changeUnclear", .notChanged(.unclear)), ("signInFails", .signInNeeded(.network))
    ])
    func changes(option: String, expected: EmailConfirmationResult) async throws {
        let (session, result) = try await change(option)
        #expect(result == expected)
        if case .signInNeeded = result {
            #expect(try await session.finishEmailChange(password: "typo") == .signInNeeded(.credentialsMismatch))
            #expect(try await session.finishEmailChange(password: "late night tv 1") == .changed)
        }
        if case .notChanged = result {
            #expect(session.accountEmail?.address == "viewer@example.com")
        } else {
            #expect(session.accountEmail == AccountEmail(address: "new@example.com", isConfirmed: true))
        }
    }

    @Test("Signed out, any email makes an account that needs no password at first")
    func signsUp() async throws {
        let (session, client) = try practice("signedOut")
        #expect(session.authState == .signedOut)
        try await session.signUp(email: "me@example.com", password: "late night tv 1")
        #expect(!session.needsPassword(for: .sendCode))
        _ = try challenge(await session.sendEmailCode(for: .confirm, using: client))
        await #expect(throws: SessionManager.AuthError.credentialsMismatch) {
            try await session.signInAgain(password: "typo")
        }
    }
}

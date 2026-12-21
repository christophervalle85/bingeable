import Foundation
import Testing
@testable import bingeable

struct SettingsLinksTests {
    @Test func acceptsAnHTTPSAddressAndTrimsSpaceAroundIt() {
        #expect(AppConfiguration.httpsURL("https://example.com/privacy")?.absoluteString == "https://example.com/privacy")
        #expect(AppConfiguration.httpsURL("  https://example.com/terms?lang=en\n")?.absoluteString == "https://example.com/terms?lang=en")
        #expect(AppConfiguration.httpsURL("HTTPS://example.com")?.host() == "example.com")
    }

    @Test(arguments: [nil, "", "   ", "\n"])
    func treatsAMissingOrEmptyAddressAsUnset(value: String?) {
        #expect(AppConfiguration.httpsURL(value) == nil)
    }

    @Test(arguments: [
        "http://example.com/privacy",
        "ftp://example.com/privacy",
        "javascript:alert(1)",
        "file:///etc/hosts",
        "mailto:help@example.com",
        "example.com/privacy",
        "//example.com/privacy"
    ])
    func refusesAnythingThatIsNotHTTPS(value: String) {
        #expect(AppConfiguration.httpsURL(value) == nil)
    }

    @Test(arguments: [
        "https://",
        "https:///privacy",
        "https://exa mple.com",
        "https://example.com/a b",
        "https://user:secret@example.com/privacy",
        "https://user@example.com/privacy",
        "$(PRIVACY_POLICY_URL)",
        "not a url"
    ])
    func refusesMalformedAddresses(value: String) {
        #expect(AppConfiguration.httpsURL(value) == nil)
    }

    @Test func acceptsAPlainEmailAddressAndTrimsSpaceAroundIt() {
        #expect(AppConfiguration.emailAddress("help@example.com") == "help@example.com")
        #expect(AppConfiguration.emailAddress(" first.last+tv@mail.example.co.uk \n") == "first.last+tv@mail.example.co.uk")
    }

    @Test(arguments: [
        nil, "", "  ", "help", "help@", "@example.com", "help@example", "help@@example.com",
        "help @example.com", "help@example.com?cc=other@example.com", "help@example.com,other@example.com",
        "mailto:help@example.com", "Help <help@example.com>", "help@example..com", "$(SUPPORT_EMAIL)"
    ])
    func treatsAMissingOrMalformedEmailAsUnset(value: String?) {
        #expect(AppConfiguration.emailAddress(value) == nil)
    }

    @Test func supportMailCarriesAFixedSubjectAndOnlyTheVersion() throws {
        let url = try #require(AppConfiguration.supportMailURL(address: "help@example.com", versionText: "Bingeable Version 1.2 (34)"))
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(components.scheme == "mailto")
        #expect(components.path == "help@example.com")
        #expect(components.queryItems?.map(\.name) == ["subject", "body"])
        #expect(components.queryItems?.first?.value == "Bingeable support")
        #expect(components.queryItems?.last?.value == "\r\n\r\nBingeable Version 1.2 (34)")
        #expect(url.absoluteString.contains("body=%0D%0A%0D%0ABingeable"))

        let bare = try #require(AppConfiguration.supportMailURL(address: "help@example.com", versionText: nil))
        #expect(URLComponents(url: bare, resolvingAgainstBaseURL: false)?.queryItems?.map(\.name) == ["subject"])
    }

    @Test func bundledAcknowledgementsMatchTheExpectedPackageNames() {
        let list = Acknowledgement.load()
        #expect(list.map(\.name) == [
            "Abseil", "App Check Core", "BoringSSL", "Firebase Apple SDK", "Google Promises", "Google Utilities",
            "gRPC", "GTM Session Fetcher", "Interop for Google SDKs", "LevelDB", "nanopb", "Nuke"
        ])
        #expect(list.allSatisfy { $0.license.count > 500 })
    }

    @Test func reflowingALicenceJoinsWrappedLinesAndKeepsParagraphs() {
        let text = "  Apache License\n  Version 2.0\n\n\n   1. Definitions.\n\n      \"License\" shall mean the terms\n      and conditions.\n"
        #expect(Acknowledgement.reflowed(text) == "Apache License Version 2.0\n\n1. Definitions.\n\n\"License\" shall mean the terms and conditions.")
        let words = { (value: String) in value.split(whereSeparator: \.isWhitespace) }
        #expect(words(Acknowledgement.reflowed(text)) == words(text))
    }

    @Test func reflowingALicenceInACommentDropsTheMarkersAndKeepsOtherBullets() {
        let text = "/* =====\n * Copyright (c) 1998\n * The Project.\n *\n * 1. Keep this\n *    notice.\n * =====\n */\n\n/* Second\n * notice. */\n\n   * Neither the name\n"
        #expect(Acknowledgement.reflowed(text)
            == "Copyright (c) 1998 The Project.\n\n1. Keep this notice.\n\nSecond notice.\n\n* Neither the name")
    }

    @Test func theBundledBoringSSLLicenceReadsWithoutCommentMarkers() throws {
        let license = try #require(Acknowledgement.load().first { $0.name == "BoringSSL" }).license
        let shown = Acknowledgement.reflowed(license)
        #expect(!shown.contains("/*"))
        #expect(!shown.contains("*/"))
        // The licences that follow this heading have real bullets.
        let commented = try #require(shown.components(separatedBy: "ISC license used for").first)
        #expect(!commented.contains("*"))
        #expect(shown.contains("Redistribution and use in source and binary forms, with or without modification, are permitted"))
        #expect(shown.contains("The code in third_party/fiat carries the MIT license:"))
    }

    /// The manifest has to list what an account stores: the email, the account ID and username, the
    /// name, the photo, and the rest of the profile and saved shows as other user content.
    @Test func thePrivacyManifestListsWhatAnAccountStores() throws {
        let url = try #require(Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        let manifest = try #require(plist as? [String: Any])
        let types = try #require(manifest["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
        let prefix = "NSPrivacyCollectedDataType"
        #expect(Set(types.compactMap { $0[prefix] as? String }) == Set([
            "EmailAddress", "UserID", "Name", "PhotosorVideos", "OtherUserContent"
        ].map { prefix + $0 }))
        #expect(types.allSatisfy { $0[prefix + "Linked"] as? Bool == true })
        #expect(types.allSatisfy { $0[prefix + "Tracking"] as? Bool == false })
        #expect(manifest["NSPrivacyTracking"] as? Bool == false)
    }

    @Test func aDebugOverrideWinsEvenWhenEmptyAndAnAbsentOneChangesNothing() {
        #expect(AppConfiguration.debugOverride("", of: "https://example.com/privacy") == "")
        #expect(AppConfiguration.httpsURL(AppConfiguration.debugOverride("", of: "https://example.com/privacy")) == nil)
        #expect(AppConfiguration.debugOverride("https://example.org/", of: nil) == "https://example.org/")
        #expect(AppConfiguration.debugOverride(nil, of: "https://example.com/privacy") == "https://example.com/privacy")
        #expect(AppConfiguration.debugOverride(nil, of: nil) == nil)
    }
}

/// What the Reset password row in Settings reports after a request.
@MainActor
struct SettingsPasswordResetTests {
    @Test func aRequestThatGoesThroughReportsSent() async {
        let auth = FakeAuthAdapter()
        let session = makeSession(auth)

        let note = await PasswordResetNote.send(to: "viewer@example.com", using: session)

        #expect(note == .sent)
        #expect(note.text == "A reset link is on its way to your email.")
        #expect(auth.passwordResetEmails == ["viewer@example.com"])
        #expect(session.passwordResetCooldownRemaining != nil)
    }

    @Test func anOfflineRequestReportsTheNetworkAndStartsNoCooldown() async {
        let auth = FakeAuthAdapter()
        auth.passwordResetError = NSError(
            domain: "FIRAuthErrorDomain", code: FirebaseAuthCode.networkError,
            userInfo: [NSUnderlyingErrorKey: URLError(.notConnectedToInternet)]
        )
        let session = makeSession(auth)

        let note = await PasswordResetNote.send(to: "viewer@example.com", using: session)

        #expect(note == .failed(SessionManager.AuthError.network.localizedDescription))
        #expect(note.text == "You\u{2019}re offline. Check your connection and try again.")
        #expect(session.passwordResetCooldownRemaining == nil)
    }

    @Test func aRequestThatCannotBeMadeSaysSo() async {
        let auth = FakeAuthAdapter()
        auth.passwordResetError = FirebaseAuthAdapterError.unavailable
        let session = makeSession(auth)

        let note = await PasswordResetNote.send(to: "viewer@example.com", using: session)

        #expect(note == .failed(SessionManager.AuthError.backendUnavailable.localizedDescription))
        #expect(session.passwordResetCooldownRemaining == nil)
    }

    @Test func aSecondRequestDuringTheCooldownIsRefusedWithItsOwnMessage() async {
        let session = makeSession(FakeAuthAdapter())
        _ = await PasswordResetNote.send(to: "viewer@example.com", using: session)

        let note = await PasswordResetNote.send(to: "viewer@example.com", using: session)

        #expect(note == .failed(SessionManager.AuthError.resetCooldown.localizedDescription))
    }

    private func makeSession(_ auth: FakeAuthAdapter) -> SessionManager {
        let suiteName = "SettingsPasswordResetTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let now = ContinuousClock.now
        return SessionManager(
            defaults: defaults,
            authAdapter: auth,
            isProtectedDataAvailable: { true },
            now: { now }
        )
    }
}

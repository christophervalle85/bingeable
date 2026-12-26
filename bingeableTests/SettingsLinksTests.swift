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
            "Abseil", "address_sorting", "App Check Core", "BoringSSL", "Chromium", "Firebase Apple SDK",
            "Google Data Transport", "Google Promises", "Google Utilities", "gRPC", "GTM Session Fetcher",
            "Interop for Google SDKs", "LevelDB", "Mozilla CA certificates", "nanopb", "nlohmann/json", "Nuke",
            "RE2", "upb", "utf8_range", "xxHash"
        ])
        #expect(list.allSatisfy { $0.license.count > 500 })
    }

    /// What the Firebase and gRPC binaries contain, and gRPC's own notice.
    @Test(arguments: [
        ("address_sorting", ["Copyright (C) 1995, 1996, 1997, and 1998 WIDE Project."]),
        ("Chromium", ["Copyright 2015 The Chromium Authors. All rights reserved."]),
        ("gRPC", ["Copyright 2014 gRPC authors."]),
        ("Mozilla CA certificates", [
            "The source file is at https://github.com/grpc/grpc/blob/v1.69.0/etc/roots.pem",
            "6. Disclaimer of Warranty Covered Software is provided under this License",
            "1. Definitions 1.1. \"Contributor\" means"
        ]),
        ("nlohmann/json", [
            "Copyright (c) 2013-2020 Niels Lohmann", "Copyright © 2008-2009 Björn Hoehrmann",
            "Copyright © 2009 Florian Loitsch"
        ]),
        ("RE2", ["Copyright (c) 2009 The RE2 Authors. All rights reserved.", "Copyright (c) 2002 by Lucent Technologies."]),
        ("upb", ["Copyright 2008 Google Inc. All rights reserved."]),
        ("utf8_range", ["Copyright (c) 2019 Yibo Cai Copyright 2022 Google LLC"]),
        ("xxHash", ["Copyright (c) 2012-2020 Yann Collet"])
    ])
    func theLicenceOfWhatIsInsideABinaryKeepsItsNotices(name: String, notices: [String]) throws {
        let license = try #require(Acknowledgement.load().first { $0.name == name }).license
        let shown = Acknowledgement.reflowed(license).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        for notice in notices { #expect(shown.contains(notice)) }
        #expect(!shown.contains("/*") && !shown.contains("*/"))
        #expect(!shown.contains("// "))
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

    @Test func reflowingALicenceInLineCommentsDropsTheMarkersAndKeepsWebAddresses() {
        let text = "// Copyright 2009\n// The Authors.\n//\n//    * Keep this\n// notice.\n\nhttp://example.com/a//b\n"
        #expect(Acknowledgement.reflowed(text)
            == "Copyright 2009 The Authors.\n\n* Keep this notice.\n\nhttp://example.com/a//b")
    }

    @Test func reflowingALicenceDropsUnderlinesAndBoxesAndKeepsARuleBetweenLicences() {
        let text = "Title\n=====\n\n1. First\n-----\n\n*****\n*   *\n*  2. Boxed  *\n*  -------  *\n*   *\n*  Some  *\n*  text.  *\n*****\n\n* A bullet\n\n=====\n\nNext"
        #expect(Acknowledgement.reflowed(text)
            == "Title\n\n1. First\n\n2. Boxed\n\nSome text.\n\n* A bullet\n\n=====\n\nNext")
    }

    @Test func reflowingABundledLicenceDropsNothingButDrawnMarks() {
        let text = { (value: String) in value.filter { !$0.isWhitespace && !"/*=-".contains($0) } }
        for item in Acknowledgement.load() {
            #expect(text(Acknowledgement.reflowed(item.license)) == text(item.license), "\(item.name)")
        }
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
    /// name, the photo, and the rest of the profile and saved shows as other user content. Season
    /// alerts add an ID for the device.
    @Test func thePrivacyManifestListsWhatAnAccountStores() throws {
        let url = try #require(Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        let manifest = try #require(plist as? [String: Any])
        let types = try #require(manifest["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
        let prefix = "NSPrivacyCollectedDataType"
        #expect(Set(types.compactMap { $0[prefix] as? String }) == Set([
            "EmailAddress", "UserID", "DeviceID", "ProductInteraction", "Name", "PhotosorVideos", "OtherUserContent"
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

/// The emailed link as Settings offers it, when codes can't be sent.
@MainActor
struct SettingsPasswordResetTests {
    @Test func aRequestThatGoesThroughNeverSaysALinkWasSent() async {
        let auth = FakeAuthAdapter()
        let (session, model) = makeReset(auth)

        await requestLink(model)

        #expect(model.link == .requested)
        #expect(SessionManager.passwordResetSentMessage == "If an account exists for that email, a reset link is on its way.")
        #expect(auth.passwordResetEmails == ["viewer@example.com"])
        #expect(session.passwordResetCooldownRemaining != nil)
    }

    @Test func anOfflineRequestReportsTheNetworkAndStartsNoCooldown() async {
        let auth = FakeAuthAdapter()
        auth.passwordResetError = NSError(
            domain: "FIRAuthErrorDomain", code: FirebaseAuthCode.networkError,
            userInfo: [NSUnderlyingErrorKey: URLError(.notConnectedToInternet)]
        )
        let (session, model) = makeReset(auth)

        await requestLink(model)

        #expect(model.link == .failed("You\u{2019}re offline. Check your connection and try again."))
        #expect(session.passwordResetCooldownRemaining == nil)
    }

    @Test func aRequestThatCannotBeMadeSaysSo() async {
        let auth = FakeAuthAdapter()
        auth.passwordResetError = FirebaseAuthAdapterError.unavailable
        let (session, model) = makeReset(auth)

        await requestLink(model)

        #expect(model.link == .failed(SessionManager.AuthError.backendUnavailable.localizedDescription))
        #expect(session.passwordResetCooldownRemaining == nil)
    }

    @Test func aSecondRequestDuringTheCooldownIsRefusedWithoutClaimingALinkWasSent() async {
        let auth = FakeAuthAdapter()
        let (_, model) = makeReset(auth)
        await requestLink(model)
        await requestLink(model)

        #expect(model.link == .failed("Wait a moment before asking for another link."))
        #expect(auth.passwordResetEmails.count == 1)
    }

    private func requestLink(_ model: PasswordResetModel) async {
        model.requestLink()
        await model.pending?.value
    }

    private func makeReset(_ auth: FakeAuthAdapter) -> (SessionManager, PasswordResetModel) {
        let now = ContinuousClock.now
        let session = SessionManager(
            defaults: ProfileTestSupport.isolatedDefaults(),
            authAdapter: auth,
            isProtectedDataAvailable: { true },
            now: { now }
        )
        let client = PasswordResetClient(endpoint: { _ in nil }, appCheckToken: { nil }, accountToken: { nil })
        return (session, PasswordResetModel(entry: .account(email: "viewer@example.com"), client: client, session: session))
    }
}

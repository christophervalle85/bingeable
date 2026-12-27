#if DEBUG
import Foundation

/// Stands in for the email confirmation functions and Firebase sign-in during UI tests, so no
/// request leaves the device. The app's own client reads the replies. Chosen with
/// `UI_TEST_EMAIL_CONFIRMATION`, a comma-separated list, empty for an account whose email isn't
/// confirmed:
/// - `confirmed`: the email is confirmed
/// - `confirmedElsewhere`: it turns out to be when a code is asked for
/// - `signedOut`: start without an account. Any email and password then make or open one
/// - `shortResend`: a new code can be requested after 3 seconds instead of 60
/// - `slow`: every reply takes 5 seconds
/// - `unavailable`, `dailyLimit`, `sendFails`, `sendLimited`, `sendTomorrow`, `sendLater`,
///   `sendOffline`: a reply to asking for a code, one for each request in the order given. After
///   the last one, codes are sent
/// - `busy`, `checkUnavailable`, `lostReply`, `changeFails`, `changeTaken`, `changeUnclear`,
///   `changeUnclearDone`: the same for a right code. `lostReply` and `changeUnclearDone` do what
///   was asked, the others don't
/// - `signInFails`: the first sign-in after a change can't reach Firebase
///
/// The right code is `12345678` and `00000000` has expired. Any other code is wrong, and the fifth
/// wrong one is the last. No email reaches `totally-fake.zz` or `takes-no-mail.zz`, and another
/// account has `taken@example.com`. The password is whatever was typed to sign up or in, or
/// anything but `wrong password` for the account that is there at the start.
struct EmailConfirmationUITestScript {
    static let environmentKey = "UI_TEST_EMAIL_CONFIRMATION"

    private let account: UITestEmailAccount
    private let options: [String]

    @MainActor
    init?(environment: [String: String]) {
        guard environment["UI_TEST_USE_FIXTURE_REPOSITORY"] == "1",
              let value = environment[Self.environmentKey] else { return nil }
        options = value.split(separator: ",").map(String.init)
        account = UITestEmailAccount(options: options)
    }

    /// Keeps its settings apart from the app's, so nothing left open here shows up in other tests.
    @MainActor
    func makeSessionManager() -> SessionManager {
        let suite = "ui-test-email-confirmation"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        return SessionManager(defaults: defaults, authAdapter: account)
    }

    func makeClient() -> any EmailConfirming {
        let (account, delay) = (account, options.contains("slow") ? Duration.seconds(5) : .zero)
        return EmailConfirmationClient(
            endpoint: { URL(string: "https://ui-test.invalid/\($0.rawValue)") },
            send: { request in
                try await Task.sleep(for: delay)
                return try await account.reply(to: request)
            },
            appCheckToken: { nil }
        )
    }
}

/// One account, as Firebase and the email confirmation functions know it.
@MainActor
final class UITestEmailAccount: FirebaseAuthAdapting {
    private static let sendReplies: [String: (Int, String)] = [
        "unavailable": (503, #"{"error":"unavailable"}"#),
        "dailyLimit": (503, #"{"error":"daily_limit"}"#),
        "sendFails": (503, #"{"error":"send_failed"}"#),
        "sendLimited": (429, #"{"error":"rate_limited","retryAfter":40}"#),
        "sendTomorrow": (429, #"{"error":"rate_limited","retryAfter":3600,"tryAgain":"tomorrow"}"#),
        "sendLater": (429, #"{"error":"rate_limited","retryAfter":3600,"tryAgain":"later"}"#),
        "sendOffline": (0, "")
    ]
    private static let checkReplies: Set<String> = [
        "busy", "checkUnavailable", "lostReply", "changeFails", "changeTaken", "changeUnclear", "changeUnclearDone"
    ]

    private var address: String?
    private var password: String?
    private var isConfirmed: Bool
    private var failsNextSignIn: Bool
    private var turnsOutConfirmed: Bool
    private let resendIn: Int
    private var sendReplies: [(Int, String)]
    private var checkReplies: [String]
    private var triesLeft = 5
    /// What Firebase holds on this device. The account can have changed since.
    private var user: AuthSessionUser?
    private var isSessionOver = false
    private var listeners: [UUID: @Sendable (AuthSessionUser?) -> Void] = [:]

    init(options: [String]) {
        isConfirmed = options.contains("confirmed")
        turnsOutConfirmed = options.contains("confirmedElsewhere")
        failsNextSignIn = options.contains("signInFails")
        resendIn = options.contains("shortResend") ? 3 : 60
        sendReplies = options.compactMap { Self.sendReplies[$0] }
        checkReplies = options.filter(Self.checkReplies.contains)
        if !options.contains("signedOut") {
            address = "viewer@example.com"
            user = current
        }
    }

    private var current: AuthSessionUser {
        AuthSessionUser(uid: "ui-test", email: address, isEmailConfirmed: isConfirmed)
    }

    // MARK: - Firebase

    func currentUser() -> AuthSessionUser? { user }

    func listenAuthState(_ handler: @escaping @Sendable (AuthSessionUser?) -> Void) -> AuthStateListenerHandle {
        let id = UUID()
        listeners[id] = handler
        handler(user)
        return AuthStateListenerHandle { [weak self] in
            Task { @MainActor in self?.listeners[id] = nil }
        }
    }

    func signIn(email: String, password: String) async throws {
        if isSessionOver, failsNextSignIn {
            failsNextSignIn = false
            throw URLError(.notConnectedToInternet)
        }
        let isRight = self.password.map { $0 == password } ?? (password != "wrong password")
        guard isRight, address == nil || address == email else {
            throw NSError(domain: CatalogCredentialFailure.authErrorDomain, code: FirebaseAuthCode.invalidCredential)
        }
        open(email, password)
    }

    func signUp(email: String, password: String) async throws {
        open(email, password)
    }

    func signInAnonymously() async throws { throw FirebaseAuthAdapterError.unavailable }

    func idToken(forceRefresh: Bool) async throws -> String? {
        if isSessionOver, forceRefresh { throw endSession() }
        return user.map { _ in "ui-test" }
    }

    func idTokenAfterSignOut(uid _: String) async throws -> String? { nil }

    func reloadUser() async throws {
        if isSessionOver { throw endSession() }
        if user != nil { setUser(current) }
    }

    func signOut() throws { setUser(nil) }
    func sendPasswordReset(email _: String) async throws {}

    private func open(_ email: String, _ password: String) {
        address = email
        self.password = password
        isSessionOver = false
        setUser(current)
    }

    private func endSession() -> any Error {
        setUser(nil)
        return NSError(domain: CatalogCredentialFailure.authErrorDomain, code: 17021)
    }

    /// Like Firebase, says nothing when the account stays the same.
    private func setUser(_ next: AuthSessionUser?) {
        let isSame = next?.uid == user?.uid
        user = next
        if !isSame { listeners.values.forEach { $0(next) } }
    }

    // MARK: - Functions

    func reply(to request: URLRequest) throws -> (Data, URLResponse) {
        let body = try JSONDecoder().decode([String: String].self, from: request.httpBody ?? Data())
        let (status, reply): (Int, String) = switch request.url?.lastPathComponent {
        case "sendEmailConfirmation": sendCode(to: body["email"])
        case "confirmEmail": check(body["code"] ?? "", newAddress: body["email"])
        default: (200, #"{"status":"ended"}"#)
        }
        guard status > 0 else { throw URLError(.notConnectedToInternet) }
        guard let url = request.url, let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: nil, headerFields: nil
        ) else { throw URLError(.badURL) }
        return (Data(reply.utf8), response)
    }

    private func sendCode(to newAddress: String?) -> (Int, String) {
        if !sendReplies.isEmpty { return sendReplies.removeFirst() }
        if turnsOutConfirmed { isConfirmed = true }
        if newAddress == nil, isConfirmed { return (200, #"{"status":"already_confirmed"}"#) }
        if newAddress == address { return (400, #"{"error":"invalid_email"}"#) }
        if newAddress?.hasSuffix("@totally-fake.zz") == true {
            return (422, #"{"error":"undeliverable_domain","reason":"missing"}"#)
        }
        if newAddress?.hasSuffix("@takes-no-mail.zz") == true {
            return (422, #"{"error":"undeliverable_domain","reason":"no_mail"}"#)
        }
        triesLeft = 5
        return (202, #"{"challengeId":"ui-test","expiresIn":600,"resendIn":\#(resendIn)}"#)
    }

    private func check(_ code: String, newAddress: String?) -> (Int, String) {
        if code == "00000000" { return (410, #"{"error":"expired"}"#) }
        guard code == "12345678" else {
            triesLeft -= 1
            return triesLeft > 0 ? (422, #"{"error":"wrong_code","attemptsLeft":\#(triesLeft)}"#)
                : (429, #"{"error":"too_many_tries"}"#)
        }
        if newAddress == "taken@example.com" { return (409, #"{"error":"email_in_use"}"#) }

        let answer = checkReplies.isEmpty ? nil : checkReplies.removeFirst()
        switch answer {
        case "busy": return (429, #"{"error":"rate_limited","retryAfter":40}"#)
        case "checkUnavailable": return (503, #"{"error":"unavailable"}"#)
        case "changeFails", "changeTaken", "changeUnclear":
            isSessionOver = true
            return answer == "changeTaken" ? (409, #"{"error":"email_in_use","signInWith":"old"}"#)
                : (503, #"{"error":"unavailable","signInWith":"\#(answer == "changeFails" ? "old" : "either")"}"#)
        default: break
        }

        isConfirmed = true
        if let newAddress {
            address = newAddress
            isSessionOver = true
        }
        if answer == "lostReply" { return (0, "") }
        if answer == "changeUnclearDone" { return (503, #"{"error":"unavailable","signInWith":"either"}"#) }
        return (200, #"{"status":"\#(newAddress == nil ? "confirmed" : "changed")","email":"\#(address ?? "")"}"#)
    }
}
#endif

import Observation
import SwiftUI

/// When someone put the card away with Not now, for each account on this device. After the first
/// time it comes back once.
struct ConfirmEmailCardRecord {
    static let key = "confirmEmailCard.putAway"
    static let returnsAfter: TimeInterval = 3 * 24 * 60 * 60

    var defaults: UserDefaults = .standard
    var date: () -> Date = { Date() }

    private var putAway: [String: [Date]] {
        defaults.dictionary(forKey: Self.key) as? [String: [Date]] ?? [:]
    }

    func isPutAway(for uid: String) -> Bool {
        // Either way, because the clock can be set back.
        let dates = putAway[uid] ?? []
        guard let first = dates.first else { return false }
        return dates.count > 1 || abs(date().timeIntervalSince(first)) < Self.returnsAfter
    }

    func putAway(for uid: String) {
        guard !isPutAway(for: uid) else { return }
        var putAway = putAway
        putAway[uid, default: []].append(date())
        defaults.set(putAway, forKey: Self.key)
    }

    /// Call when the account is deleted.
    func forget(_ uid: String) {
        var putAway = putAway
        guard putAway.removeValue(forKey: uid) != nil else { return }
        defaults.set(putAway.isEmpty ? nil : putAway, forKey: Self.key)
    }
}

/// Sends the code from the card on Discover, so that an error can be shown there.
@Observable
@MainActor
final class ConfirmEmailCardModel {
    /// Whom the card is for.
    struct Account: Equatable {
        let uid: String
        let address: String
    }

    private(set) var isSending = false
    private(set) var message: String?
    /// The code that is on its way. `takeChallenge` hands it to the page that asks for it.
    private(set) var challenge: EmailChallenge?
    @ObservationIgnored private var challengeArrivedAt: ContinuousClock.Instant?
    /// Whether the account turned out to be confirmed already.
    private(set) var wasConfirmed = false

    /// The record isn't observed, so this is what tells the screen.
    private var putAways = 0
    /// Who the message and the code are for.
    private var account: Account?
    /// The request in progress, for tests to wait on.
    @ObservationIgnored private(set) var pending: Task<Void, Never>?
    @ObservationIgnored private let now: @MainActor () -> ContinuousClock.Instant

    init(now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.now = now
    }

    /// The account to show the card for, or nil. Known from the first frame on, so that the card
    /// doesn't push anything down later.
    func account(in session: SessionManager, record: ConfirmEmailCardRecord) -> Account? {
        _ = putAways
        guard case let .signedIn(uid, _) = session.authState, let email = session.accountEmail,
              !email.isConfirmed, !record.isPutAway(for: uid) else { return nil }
        return Account(uid: uid, address: email.address)
    }

    func putAway(_ account: Account, in record: ConfirmEmailCardRecord) {
        record.putAway(for: account.uid)
        message = nil
        putAways += 1
    }

    /// Call when the card is for someone else, or gone.
    func accountDidChange(to account: Account?) {
        guard account != self.account else { return }
        pending?.cancel()
        pending = nil
        self.account = account
        isSending = false
        message = nil
        challenge = nil
    }

    /// Returns false, with nothing sent, when a change of email waits for the password: its page comes first.
    @discardableResult
    func sendCode(to account: Account, session: SessionManager, using client: any EmailConfirming) -> Bool {
        guard !session.isEmailChangeWaitingForPassword else { return false }
        guard !isSending else { return true }
        accountDidChange(to: account)
        message = nil
        challenge = nil
        wasConfirmed = false
        isSending = true
        pending = Task { [weak self] in
            var sending: EmailCodeSending?
            var failure: (any Error)?
            do {
                sending = try await session.sendEmailCode(for: .confirm, using: client)
            } catch {
                failure = error
            }
            guard let self else { return }
            // The card can be gone by now, because the account already counts as confirmed.
            if sending == .alreadyConfirmed, case .signedIn(account.uid, _) = session.authState { wasConfirmed = true }
            guard !Task.isCancelled, self.account == account else { return }
            isSending = false
            switch sending {
            case let .sent(challenge):
                self.challenge = challenge
                challengeArrivedAt = now()
            case .alreadyConfirmed: break
            case nil:
                if let failure, !(failure is CancellationError) {
                    message = EmailConfirmationModel.sendingMessage(for: failure, address: account.address)
                }
            }
        }
        return true
    }

    /// The code that was sent, once, with the time that is left of it. Nil when it's over, or when
    /// it was sent to someone else.
    func takeChallenge(for account: Account?) -> EmailChallenge? {
        guard let challenge, let challengeArrivedAt else { return nil }
        self.challenge = nil
        self.challengeArrivedAt = nil
        // Whole seconds, so that opening the page at once doesn't cost the first minute.
        let passed = ((now() - challengeArrivedAt) / .seconds(1)).rounded(.down)
        guard account != nil, account == self.account, passed < challenge.expiresIn else { return nil }
        return EmailChallenge(
            id: challenge.id, purpose: challenge.purpose,
            expiresIn: challenge.expiresIn - passed, resendIn: max(challenge.resendIn - passed, 0)
        )
    }
}

/// Asks someone who has just made an account to confirm its email. Nothing is sent before Send code.
struct ConfirmEmailCard: View {
    static let reason = "So you can always get back into your account."
    static let fixTitle = "Wrong email? Fix it"
    /// Shown once the card was put away.
    static let laterMessage = "You can confirm it later in Settings."

    let address: String
    let isSending: Bool
    let message: String?
    let sendCode: () -> Void
    let putAway: () -> Void
    let fixEmail: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: "Confirm your email")
                    .font(.system(.title3, design: .serif))
                    .tracking(-0.3)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: address.wrappingAsAddress(isLargeText: typeSize.isAccessibilitySize, isAlone: true))
                    .font(.body.weight(.semibold))
                    .accessibilityLabel(Text(verbatim: address))
                    .accessibilityIdentifier("confirm-email-address")
                Text(verbatim: Self.reason)
                    .font(.subheadline)
                    .foregroundStyle(WatchGuide.muted)
            }
            .fixedSize(horizontal: false, vertical: true)

            if let message {
                AuthMessage(text: message)
                    .accessibilityIdentifier("confirm-email-error")
                    .padding(.top, 12)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 18) {
                    sendButton
                    putAwayButton
                }
                VStack(alignment: .leading, spacing: 4) {
                    sendButton
                    putAwayButton
                }
            }
            .padding(.top, 14)

            Button(Self.fixTitle, action: fixEmail)
                .buttonStyle(AuthTextButtonStyle())
                .disabled(isSending)
                .opacity(isSending ? 0.5 : 1)
                .accessibilityIdentifier("confirm-email-fix")
                .padding(.top, 4)
        }
        .padding(.horizontal, 18)
        .padding(.top, 18)
        // The last button's own space makes up the rest.
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.5), in: shape)
        .overlay { shape.strokeBorder(AuthStyle.hairline) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("confirm-email-card")
        .announces(message)
    }

    private var sendButton: some View {
        Button(action: sendCode) {
            HStack(spacing: 10) {
                if isSending { ProgressView().tint(WatchGuide.paper) }
                Text(verbatim: isSending ? "Sending" : "Send code")
            }
        }
        .buttonStyle(AuthPillButtonStyle(kind: .primary, isBusy: isSending))
        .disabled(isSending)
        .accessibilityIdentifier("confirm-email-send")
    }

    private var putAwayButton: some View {
        Button("Not now", action: putAway)
            .buttonStyle(AuthTextButtonStyle())
            .fixedSize()
            .disabled(isSending)
            .opacity(isSending ? 0.5 : 1)
            .accessibilityIdentifier("confirm-email-not-now")
    }
}

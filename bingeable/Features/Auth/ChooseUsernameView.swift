import SwiftUI

/// "Choose your username": required once for every account, right after Create account and on
/// any launch where the account still has none. Sign out and Delete account are always offered,
/// so nobody is stuck.
struct ChooseUsernameView: View {
    @Bindable var model: ChooseUsernameModel
    let email: String?
    /// "Set up your profile" is on top, or still sliding away.
    let isCovered: Bool
    /// Goes on to "Set up your profile" if the name is free.
    let next: () async -> Void

    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var usernameGate: AccountUsernameGate
    @EnvironmentObject private var appContainer: AppContainer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @FocusState private var isFocused: Bool
    @State private var isSigningOut = false
    @State private var signOutMessage: String?
    @State private var confirmingDeletion = false
    @State private var deletion = AccountDeletionModel()

    var body: some View {
        AuthActionPage(identifier: "choose-username", closeKeyboard: { isFocused = false }) {
            form
                .disabled(deletion.isDeleting)
        } actions: { isTight in
            VStack(spacing: 12) {
                continueButton
                if !isTight { accountArea }
            }
        }
        .accountDeletionConfirmation(isPresented: $confirmingDeletion) {
            Task { await deletion.delete(using: appContainer.accountDeletionClient, session: sessionManager) }
        }
        .announces(signOutMessage)
        .onChange(of: model.check) { _, check in
            // Read results aloud; the typing itself is already heard.
            guard check != .checking, let message = check.message else { return }
            if check == .taken {
                // This may also be why "Set up your profile" just closed.
                AccessibilityNotification.Announcement.post(important: message)
            } else {
                AccessibilityNotification.Announcement(message).post()
            }
        }
        .onChange(of: isCovered, initial: true) {
            // Opened while the page is still sliding back in, the keyboard would cover Continue.
            // It would also cover the Delete account button that the message points to.
            if !isCovered, !sessionManager.showsIncompleteDeletionNotice { isFocused = true }
        }
        .onChange(of: usernameGate.hasServerCopy, initial: true) { _, confirmed in
            model.isAccountConfirmed = confirmed
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 0) {
            AuthSignOutButton(
                identifier: "choose-username-sign-out", isDisabled: model.isConfirming,
                isSigningOut: $isSigningOut, message: $signOutMessage
            )
            .frame(maxWidth: .infinity, alignment: .trailing)
            if let signOutMessage {
                AuthMessage(text: signOutMessage)
                    .accessibilityIdentifier("choose-username-sign-out-error")
                    .padding(.bottom, 12)
            }

            AuthHeader(title: "Choose your username")
                .padding(.bottom, 22)
                // A tap on it closes the keyboard too.
                .allowsHitTesting(false)

            usernameField

            if !model.isAccountConfirmed {
                connectionNotice
                    .padding(.top, 16)
            }

            if model.isOffline {
                Button("Try again") { model.recheck() }
                    .buttonStyle(AuthTextButtonStyle())
                    .accessibilityIdentifier("choose-username-retry")
            }
        }
    }

    private var continueButton: some View {
        Button {
            isFocused = false
            Task { await next() }
        } label: {
            HStack(spacing: 10) {
                if model.isConfirming {
                    ProgressView().tint(WatchGuide.paper)
                }
                Text(verbatim: model.isConfirming ? "Checking" : "Continue")
            }
        }
        .buttonStyle(AuthPillButtonStyle(kind: .primary, isBusy: model.isConfirming))
        .disabled(!model.canContinue || deletion.isDeleting || isSigningOut)
        .accessibilityIdentifier("choose-username-continue")
    }

    /// Shown until the server has answered for this account: Continue stays off meanwhile.
    private var connectionNotice: some View {
        Label {
            Text(verbatim: ChooseUsernameModel.needsConnectionMessage)
        } icon: {
            Image(systemName: "wifi.slash")
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(WatchGuide.muted)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("choose-username-needs-connection")
    }

    // MARK: Username

    private var usernameField: some View {
        VStack(alignment: .leading, spacing: 6) {
            AuthField(
                label: "Username", note: "You can\u{2019}t change this later.", noteSymbol: "lock.fill",
                isFocused: isFocused, hasError: isRefused
            ) {
                HStack(spacing: 0) {
                    Text(verbatim: "@")
                        .foregroundStyle(model.username.isEmpty ? WatchGuide.muted : WatchGuide.ink)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    TextField(
                        "Username",
                        text: $model.username,
                        prompt: Text(verbatim: "username").foregroundStyle(WatchGuide.muted)
                    )
                    // Not `.username`: the account signs in with its email, and password
                    // managers would save this instead.
                    .textContentType(.nickname)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                    .submitLabel(.done)
                    .focused($isFocused)
                    .onChange(of: model.username) { model.usernameDidChange() }
                    .accessibilityLabel(Text(verbatim: "Username"))
                    // The page opens in this field, past the note above it.
                    .accessibilityHint(Text(verbatim: "You can\u{2019}t change this later."))
                    .accessibilityIdentifier("choose-username-field")
                }
            } accessory: {
                statusIcon
                    // Larger, it would run over the edge of the field.
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .frame(width: 44, height: 44)
                    .allowsHitTesting(false)
            }
            statusLine
        }
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch model.check {
        case .checking:
            ProgressView()
                .controlSize(.small)
                .accessibilityHidden(true)
        case .available, .yours:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(WatchGuide.green)
                .transition(reduceMotion ? .opacity : .scale.combined(with: .opacity))
                .accessibilityHidden(true)
        case .taken, .invalid:
            // Not a cross, which clears the field on the next page.
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(AuthStyle.error)
                .accessibilityHidden(true)
        case .idle, .offline, .failed:
            EmptyView()
        }
    }

    private var isRefused: Bool {
        switch model.check {
        case .taken, .invalid: true
        default: false
        }
    }

    /// The reason or "Available"; before anything is typed, the rules.
    @ViewBuilder
    private var statusLine: some View {
        Group {
            if let message = model.check.message {
                Text(verbatim: message)
                    .foregroundStyle(statusColor)
                    .fontWeight(.medium)
            } else {
                Text(verbatim: "3–20 letters, numbers or _, starting with a letter.")
                    .foregroundStyle(WatchGuide.muted)
            }
        }
        .font(.footnote)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("choose-username-status")
    }

    private var statusColor: Color {
        switch model.check {
        case .available, .yours: WatchGuide.green
        case .offline, .failed: WatchGuide.muted
        default: AuthStyle.error
        }
    }

    // MARK: Leaving

    private var accountArea: some View {
        VStack(spacing: 2) {
            if let email { AuthSignedInAs(email: email) }
            if deletion.isDeleting {
                AccountDeletionProgress(isTakingLong: deletion.isTakingLong)
                    .padding(.vertical, 12)
            } else {
                Button("Delete account") {
                    isFocused = false
                    confirmingDeletion = true
                }
                .buttonStyle(AuthLinkButtonStyle(color: WatchGuide.muted, weight: .regular))
                .disabled(isSigningOut || model.isConfirming)
                .accessibilityIdentifier("choose-username-delete-account")
            }
            if let message = deletion.message {
                AuthMessage(text: message)
                    .accessibilityIdentifier("choose-username-delete-error")
            }
        }
        .frame(maxWidth: .infinity)
    }
}

/// Shown while the app learns whether a signed-in account has a username. Sign out stays
/// reachable in case the answer is slow.
struct AccountCheckView: View {
    let email: String?

    @ScaledMetric(relativeTo: .title2) private var stampSize = 44.0
    @State private var isSigningOut = false

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)
            VStack(spacing: 18) {
                StampMark()
                    .frame(width: stampSize, height: stampSize)
                    .accessibilityHidden(true)
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityHidden(true)
                    Text(verbatim: "Checking your account…")
                        .font(.subheadline)
                        .foregroundStyle(WatchGuide.muted)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("account-check-status")
            }
            Spacer(minLength: 24)
            AuthSignOutArea(email: email, identifier: "account-check-sign-out", isSigningOut: $isSigningOut)
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(WatchGuide.ink)
        .background(WatchGuide.paper.ignoresSafeArea())
        .tint(WatchGuide.ink)
        .preferredColorScheme(.light)
        .accessibilityIdentifier("account-check")
    }
}

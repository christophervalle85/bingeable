import SwiftUI

/// "Choose your username": required once for every account, right after Create account and on
/// any launch where the account still has none. Sign out is always offered, so nobody is stuck.
struct ChooseUsernameView: View {
    @State private var model: ChooseUsernameModel
    let email: String?

    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var usernameGate: AccountUsernameGate
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Field: Hashable { case username, name }

    @FocusState private var focus: Field?
    @State private var isSigningOut = false
    @State private var signOutMessage: String?

    init(model: ChooseUsernameModel, email: String?) {
        _model = State(initialValue: model)
        self.email = email
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                AuthHeader(
                    title: "Choose your username",
                    subtitle: "It's how your account is known in Bingeable. You can't change it later."
                )
                .padding(.bottom, 28)

                usernameField
                    .padding(.bottom, 20)

                nameField

                if let message = model.claimMessage {
                    AuthMessage(text: message)
                        .accessibilityIdentifier("choose-username-error")
                        .padding(.top, 16)
                }

                if !model.isAccountConfirmed {
                    connectionNotice
                        .padding(.top, 16)
                }

                if model.isOffline {
                    Button("Try again") { model.retry() }
                        .buttonStyle(AuthTextButtonStyle())
                        .accessibilityIdentifier("choose-username-retry")
                }

                Button {
                    focus = nil
                    Task { await model.claim() }
                } label: {
                    HStack(spacing: 10) {
                        if model.isClaiming {
                            ProgressView().tint(WatchGuide.paper)
                        }
                        Text(verbatim: model.isClaiming ? "Saving" : "Continue")
                    }
                }
                .buttonStyle(AuthPillButtonStyle(kind: .primary, isBusy: model.isClaiming))
                .disabled(!model.canContinue)
                .accessibilityIdentifier("choose-username-continue")
                .padding(.top, 24)

                signOutArea
                    .padding(.top, 20)
            }
            .frame(maxWidth: 460, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 24)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .authScreenBackground()
        .tint(WatchGuide.green)
        .preferredColorScheme(.light)
        .announces(model.claimMessage)
        .onChange(of: model.check) { _, check in
            // Read results aloud; the typing itself is already heard.
            if check != .checking, let message = check.message {
                AccessibilityNotification.Announcement(message).post()
            }
        }
        .onAppear { focus = .username }
        .onChange(of: usernameGate.hasServerCopy, initial: true) { _, confirmed in
            model.isAccountConfirmed = confirmed
        }
        .accessibilityIdentifier("choose-username")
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
            AuthField(label: "Username") {
                HStack(spacing: 2) {
                    Text(verbatim: "@")
                        .foregroundStyle(WatchGuide.muted)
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
                    .submitLabel(.next)
                    .focused($focus, equals: .username)
                    .onSubmit { focus = .name }
                    .onChange(of: model.username) { model.usernameDidChange() }
                    .accessibilityIdentifier("choose-username-field")
                }
            } accessory: {
                statusIcon
                    .frame(width: 44, height: 44)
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
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(AuthStyle.error)
                .accessibilityHidden(true)
        case .idle, .offline, .failed:
            EmptyView()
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

    // MARK: Display name

    private var nameField: some View {
        VStack(alignment: .leading, spacing: 6) {
            AuthField(label: "What should we call you?") {
                TextField(
                    "What should we call you?",
                    text: $model.displayName,
                    prompt: Text(verbatim: "Your name (optional)").foregroundStyle(WatchGuide.muted)
                )
                .textContentType(.name)
                .submitLabel(.done)
                .focused($focus, equals: .name)
                .accessibilityIdentifier("choose-username-name")
            }
            if let problem = model.displayNameProblem {
                AuthMessage(text: problem.message)
                    .accessibilityIdentifier("choose-username-name-error")
            } else {
                Text(verbatim: "Shown on your profile. You can change it any time.")
                    .font(.footnote)
                    .foregroundStyle(WatchGuide.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Sign out

    private var signOutArea: some View {
        VStack(spacing: 2) {
            if let email {
                Text(verbatim: "Signed in as \(email)")
                    .font(.footnote)
                    .foregroundStyle(WatchGuide.muted)
                    .multilineTextAlignment(.center)
            }
            Button {
                signOut()
            } label: {
                HStack(spacing: 8) {
                    if isSigningOut { ProgressView().controlSize(.small) }
                    Text(verbatim: "Sign out")
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(WatchGuide.ink)
                .underline(color: WatchGuide.ink.opacity(0.35))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isSigningOut || model.isClaiming)
            .accessibilityIdentifier("choose-username-sign-out")
            if let signOutMessage {
                AuthMessage(text: signOutMessage)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func signOut() {
        isSigningOut = true
        signOutMessage = nil
        Task {
            defer { isSigningOut = false }
            do {
                try await sessionManager.signOut()
            } catch {
                signOutMessage = error.localizedDescription
            }
        }
    }
}

/// Shown while the app learns whether a signed-in account has a username. Sign out stays
/// reachable in case the answer is slow.
struct AccountCheckView: View {
    let email: String?

    @EnvironmentObject private var sessionManager: SessionManager
    @ScaledMetric(relativeTo: .title2) private var stampSize = 44.0
    @State private var isSigningOut = false
    @State private var signOutMessage: String?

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
            VStack(spacing: 2) {
                if let email {
                    Text(verbatim: "Signed in as \(email)")
                        .font(.footnote)
                        .foregroundStyle(WatchGuide.muted)
                        .multilineTextAlignment(.center)
                }
                Button {
                    signOut()
                } label: {
                    Text(verbatim: "Sign out")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(WatchGuide.ink)
                        .underline(color: WatchGuide.ink.opacity(0.35))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isSigningOut)
                .accessibilityIdentifier("account-check-sign-out")
                if let signOutMessage {
                    AuthMessage(text: signOutMessage)
                }
            }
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

    private func signOut() {
        isSigningOut = true
        signOutMessage = nil
        Task {
            defer { isSigningOut = false }
            do {
                try await sessionManager.signOut()
            } catch {
                signOutMessage = error.localizedDescription
            }
        }
    }
}

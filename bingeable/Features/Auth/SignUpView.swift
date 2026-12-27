import SwiftUI

/// Email and password. The username is chosen on the next screen, once the account exists.
struct SignUpView: View {
    /// Replaces this screen with Sign in.
    let showSignIn: () -> Void

    @EnvironmentObject private var sessionManager: SessionManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var model: CreateAccountModel
    @FocusState private var focus: CreateAccountModel.Field?

    init(domains: any EmailDomainChecking, showSignIn: @escaping () -> Void) {
        self.showSignIn = showSignIn
        _model = State(initialValue: CreateAccountModel(domains: domains))
    }

    var body: some View {
        let advice = model.emailAdvice
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                AuthHeader(title: "Create account", subtitle: "Your saved shows sync to every device you sign in on.")
                    .padding(.bottom, 28)

                VStack(alignment: .leading, spacing: 6) {
                    AuthField(label: "Email", hasError: model.hasEmailError) {
                        AuthEmailInput(email: $model.email)
                            .focused($focus, equals: .email)
                            .submitLabel(.next)
                            .onSubmit { focus = .password }
                    }
                    if model.showsFieldErrors, let emailProblem = model.emailProblem {
                        AuthMessage(text: emailProblem.message)
                            .accessibilityIdentifier("auth-email-error")
                    } else if let refusal = model.emailRefusal {
                        AuthMessage(text: refusal)
                            .accessibilityIdentifier("auth-email-error")
                    } else if let advice {
                        EmailAdviceLine(advice: advice, useSuggestion: useSuggestion)
                            .disabled(model.isLoading)
                    }
                }
                .padding(.bottom, 16)

                AuthNewPasswordField(
                    password: $model.password, returnKey: .join,
                    problem: model.showsFieldErrors ? model.passwordProblem?.message : nil,
                    focus: $focus, field: .password, onSubmit: submit
                )

                if let errorMessage = model.errorMessage {
                    AuthMessage(text: errorMessage)
                        .accessibilityIdentifier("auth-error")
                        .padding(.top, 12)
                }

                Button(action: submit) {
                    HStack(spacing: 10) {
                        if model.isLoading {
                            ProgressView().tint(WatchGuide.paper)
                        }
                        Text(verbatim: model.isLoading ? "Creating account" : "Create account")
                    }
                }
                .buttonStyle(AuthPillButtonStyle(kind: .primary, isBusy: model.isLoading))
                .disabled(model.isLoading)
                .accessibilityIdentifier("auth-submit")
                .padding(.top, 12)

                switchLink
                    .padding(.top, 20)
            }
            .frame(maxWidth: 460, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 12)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity)
            // It can come while the password is being typed, so the fields slide to make room.
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: advice)
        }
        .scrollDismissesKeyboard(.interactively)
        .authScreenBackground()
        .navigationBarTitleDisplayMode(.inline)
        .announces(model.errorMessage)
        .announces(model.emailRefusal)
        .announcesOnceFocusMoved(advice?.text)
        .onChange(of: focus) { old, _ in
            if old == .email { model.emailFieldWasLeft() }
        }
        .onAppear { model.pageDidOpen() }
        .onDisappear { model.pageDidClose() }
    }

    private var switchLink: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { switchLinkParts }
            VStack(alignment: .leading, spacing: 0) { switchLinkParts }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var switchLinkParts: some View {
        Text(verbatim: "Already have an account?")
            .font(.subheadline)
            .foregroundStyle(WatchGuide.muted)
        Button("Sign in", action: showSignIn)
            .buttonStyle(AuthTextButtonStyle())
            .accessibilityIdentifier("auth-switch")
    }

    private func submit() {
        guard !model.isLoading else { return }
        if let problem = model.checkFields() { return show(problem) }
        // A refused address probably stays refused, so the keyboard stays for correcting it.
        if model.emailAdvice?.refusal == nil { focus = nil }
        let session = sessionManager
        Task {
            // Signing in replaces this screen with "Choose your username".
            let problem = await model.create { email, password in
                focus = nil
                try await session.signUp(email: email, password: password)
            }
            if let problem { show(problem) }
        }
    }

    private func show(_ problem: CreateAccountModel.Problem) {
        focus = problem.field
        if let announcement = problem.announcement {
            // The focus moves now, and VoiceOver reads the field too.
            AccessibilityNotification.Announcement.post(afterOthers: announcement)
        }
    }

    private func useSuggestion() {
        model.useSuggestion()
        AccessibilityNotification.Announcement("Email changed to \(model.email)").post()
    }
}

/// Why the email can't be used, or "Did you mean …?", which is a button as a whole.
private struct EmailAdviceLine: View {
    let advice: CreateAccountModel.EmailAdvice
    let useSuggestion: () -> Void

    var body: some View {
        if let suggestion = advice.suggestion {
            Button(action: useSuggestion) {
                let text = text(suggesting: suggestion)
                if advice.refusal != nil {
                    AuthMessage(text: text)
                } else {
                    Text(text)
                        .font(.subheadline)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .buttonStyle(EmailAdviceButtonStyle())
            .accessibilityLabel(Text(verbatim: advice.text))
            .accessibilityHint(Text(verbatim: "Changes the email to this address."))
            .accessibilityIdentifier("auth-email-suggestion")
        } else {
            AuthMessage(text: advice.text)
                .accessibilityIdentifier("auth-email-error")
        }
    }

    private func text(suggesting suggestion: String) -> AttributedString {
        var address = AttributedString(suggestion)
        address.font = .subheadline.weight(.semibold)
        address.foregroundColor = WatchGuide.green
        return AttributedString(advice.lead + " ") + address + AttributedString("?")
    }
}

/// A line of text with a 44 pt target, which reaches into the space around it.
private struct EmailAdviceButtonStyle: ButtonStyle {
    private let reach = 8.0

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.vertical, reach)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.6 : 1)
            .padding(.vertical, -reach)
    }
}

/// Three short bars and a word: "Too short", "Fine" or "Strong".
struct PasswordStrengthLine: View {
    let strength: SignUpRules.PasswordStrength

    private var filled: Int {
        switch strength {
        case .tooShort: 1
        case .fine: 2
        case .strong: 3
        }
    }

    private var color: Color {
        switch strength {
        case .tooShort: AuthStyle.error
        case .fine: WatchGuide.ink
        case .strong: WatchGuide.green
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                ForEach(0..<3, id: \.self) { index in
                    Capsule()
                        .fill(index < filled ? color : WatchGuide.ink.opacity(0.12))
                        .frame(width: 22, height: 4)
                }
            }
            Text(verbatim: strength.label)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(color)
        }
        .animation(.easeOut(duration: 0.15), value: strength)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "Password strength: \(strength.label)"))
        .accessibilityIdentifier("auth-password-strength")
    }
}

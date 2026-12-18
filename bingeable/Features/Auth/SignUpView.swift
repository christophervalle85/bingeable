import SwiftUI

/// Email and password. The username is chosen on the next screen, once the account exists.
struct SignUpView: View {
    /// Replaces this screen with Sign in.
    let showSignIn: () -> Void

    @EnvironmentObject private var sessionManager: SessionManager

    private enum Field: Hashable { case email, password }

    @State private var email = ""
    @State private var password = ""
    /// Field errors show after the first Create account tap, then follow the typing.
    @State private var showsFieldErrors = false
    @State private var errorMessage: String?
    @State private var isLoading = false
    @FocusState private var focus: Field?

    private var emailProblem: SignUpRules.EmailProblem? {
        SignUpRules.emailProblem(email)
    }

    private var passwordProblem: SignUpRules.PasswordProblem? {
        SignUpRules.passwordProblem(password, email: email)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                AuthHeader(title: "Create account", subtitle: "Your saved shows sync to every device you sign in on.")
                    .padding(.bottom, 28)

                VStack(alignment: .leading, spacing: 6) {
                    AuthField(label: "Email") {
                        AuthEmailInput(email: $email)
                            .focused($focus, equals: .email)
                            .submitLabel(.next)
                            .onSubmit { focus = .password }
                    }
                    if showsFieldErrors, let emailProblem {
                        AuthMessage(text: emailProblem.message)
                            .accessibilityIdentifier("auth-email-error")
                    }
                }
                .padding(.bottom, 16)

                VStack(alignment: .leading, spacing: 6) {
                    AuthPasswordField(
                        password: $password,
                        contentType: .newPassword,
                        prompt: "At least \(SignUpRules.minPasswordLength) characters",
                        focus: $focus,
                        field: .password
                    )
                    .submitLabel(.join)
                    .onSubmit(submit)
                    passwordNote
                }

                if let errorMessage {
                    AuthMessage(text: errorMessage)
                        .accessibilityIdentifier("auth-error")
                        .padding(.top, 12)
                }

                Button(action: submit) {
                    HStack(spacing: 10) {
                        if isLoading {
                            ProgressView().tint(WatchGuide.paper)
                        }
                        Text(verbatim: isLoading ? "Creating account" : "Create account")
                    }
                }
                .buttonStyle(AuthPillButtonStyle(kind: .primary, isBusy: isLoading))
                .disabled(isLoading)
                .accessibilityIdentifier("auth-submit")
                .padding(.top, 24)

                switchLink
                    .padding(.top, 20)
            }
            .frame(maxWidth: 460, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 12)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .authScreenBackground()
        .navigationBarTitleDisplayMode(.inline)
        .announces(errorMessage)
    }

    /// The problem once errors show, otherwise the strength of what's typed so far.
    @ViewBuilder
    private var passwordNote: some View {
        if showsFieldErrors, let passwordProblem {
            AuthMessage(text: passwordProblem.message)
                .accessibilityIdentifier("auth-password-error")
        } else if !password.isEmpty {
            PasswordStrengthLine(strength: SignUpRules.strength(password))
        }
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
        guard !isLoading else { return }
        showsFieldErrors = true
        errorMessage = nil
        if let problem = emailProblem {
            focus = .email
            AccessibilityNotification.Announcement(problem.message).post()
            return
        }
        if let problem = passwordProblem {
            focus = .password
            AccessibilityNotification.Announcement(problem.message).post()
            return
        }
        focus = nil
        isLoading = true
        let session = sessionManager
        let email = SignUpRules.normalizedEmail(email)
        let password = password
        Task {
            defer { isLoading = false }
            do {
                // Signing in replaces this screen with "Choose your username".
                try await session.signUp(email: email, password: password)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// Three short bars and a word: "Too short", "Fine" or "Strong".
private struct PasswordStrengthLine: View {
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

import SwiftUI

struct SignInView: View {
    /// Replaces this screen with Create account.
    let showSignUp: () -> Void

    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var appContainer: AppContainer
    @EnvironmentObject private var router: AuthRouter

    private enum Field: Hashable { case email, password }

    @State private var email = ""
    @State private var password = ""
    @State private var errorMessage: String?
    /// The field the error is about, until it is edited.
    @State private var errorField: Field?
    @State private var isLoading = false
    @FocusState private var focus: Field?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                AuthHeader(title: "Sign in", subtitle: "Pick up where you left off with your saved shows.")
                    .padding(.bottom, 28)

                AuthField(label: "Email", hasError: errorField == .email) {
                    AuthEmailInput(email: $email)
                        .focused($focus, equals: .email)
                        .submitLabel(.next)
                        .onSubmit { focus = .password }
                }
                .padding(.bottom, 16)

                AuthPasswordField(
                    password: $password,
                    contentType: .password,
                    hasError: errorField == .password,
                    returnKey: .go,
                    focus: $focus,
                    field: .password,
                    onSubmit: submit
                )

                HStack {
                    Spacer()
                    Button("Forgot password?", action: resetPassword)
                        .buttonStyle(AuthTextButtonStyle())
                        .disabled(isLoading)
                        .accessibilityIdentifier("auth-forgot-password")
                }
                .padding(.top, 2)

                if let errorMessage {
                    AuthMessage(text: errorMessage)
                        .accessibilityIdentifier("auth-error")
                        .padding(.top, 8)
                }

                Button(action: submit) {
                    HStack(spacing: 10) {
                        if isLoading {
                            ProgressView().tint(WatchGuide.paper)
                        }
                        Text(verbatim: isLoading ? "Signing in" : "Sign in")
                    }
                }
                .buttonStyle(AuthPillButtonStyle(kind: .primary, isBusy: isLoading))
                .disabled(isLoading)
                .accessibilityIdentifier("auth-submit")
                .padding(.top, 20)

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
        .onChange(of: email) { if errorField == .email { errorField = nil } }
        .onChange(of: password) { if errorField == .password { errorField = nil } }
        .announces(errorMessage)
        .passwordResetPage($router.passwordReset)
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
        Text(verbatim: "New to Bingeable?")
            .font(.subheadline)
            .foregroundStyle(WatchGuide.muted)
        Button("Create account", action: showSignUp)
            .buttonStyle(AuthTextButtonStyle())
            .accessibilityIdentifier("auth-switch")
    }

    private func resetPassword() {
        focus = nil
        // Left in the field, iOS would offer to save it, and it's probably the wrong one.
        password = ""
        errorMessage = nil
        errorField = nil
        router.passwordReset = PasswordResetModel(
            entry: .signedOut(email: email), client: appContainer.passwordResetClient, session: sessionManager
        )
    }

    private func submit() {
        guard !isLoading else { return }
        focus = nil
        isLoading = true
        errorMessage = nil
        errorField = nil
        Task {
            defer { isLoading = false }
            do {
                try await sessionManager.signIn(email: email, password: password)
            } catch {
                errorMessage = error.localizedDescription
                // A wrong password marks neither: it can be the email as well.
                errorField = switch error as? SessionManager.AuthError {
                case .invalidEmail: .email
                case .missingPassword: .password
                default: nil
                }
            }
        }
    }
}

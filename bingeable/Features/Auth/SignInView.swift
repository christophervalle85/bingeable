import SwiftUI

struct SignInView: View {
    /// Replaces this screen with Create account.
    let showSignUp: () -> Void

    @EnvironmentObject private var sessionManager: SessionManager

    private enum Field: Hashable { case email, password }

    @State private var email = ""
    @State private var password = ""
    @State private var errorMessage: String?
    @State private var isLoading = false
    /// The address to start the reset sheet with, captured when it opens.
    @State private var resetRequest: ResetRequest?
    @FocusState private var focus: Field?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                AuthHeader(title: "Sign in", subtitle: "Pick up where you left off with your saved shows.")
                    .padding(.bottom, 28)

                AuthField(label: "Email") {
                    AuthEmailInput(email: $email)
                        .focused($focus, equals: .email)
                        .submitLabel(.next)
                        .onSubmit { focus = .password }
                }
                .padding(.bottom, 16)

                AuthPasswordField(
                    password: $password,
                    contentType: .password,
                    focus: $focus,
                    field: .password
                )
                .submitLabel(.go)
                .onSubmit(submit)

                HStack {
                    Spacer()
                    Button("Forgot password?") { resetRequest = ResetRequest(email: email) }
                        .buttonStyle(AuthTextButtonStyle())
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
        .announces(errorMessage)
        .sheet(item: $resetRequest) { request in
            ForgotPasswordSheet(initialEmail: request.email)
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
        Text(verbatim: "New to Bingeable?")
            .font(.subheadline)
            .foregroundStyle(WatchGuide.muted)
        Button("Create account", action: showSignUp)
            .buttonStyle(AuthTextButtonStyle())
            .accessibilityIdentifier("auth-switch")
    }

    private struct ResetRequest: Identifiable {
        let id = UUID()
        let email: String
    }

    private func submit() {
        guard !isLoading else { return }
        focus = nil
        isLoading = true
        errorMessage = nil
        Task {
            defer { isLoading = false }
            do {
                try await sessionManager.signIn(email: email, password: password)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

import SwiftUI

struct SignUpView: View {
    /// Replaces this screen with Sign in.
    let showSignIn: () -> Void

    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var profileSettingsStore: ProfileSettingsStore

    private enum Field: Hashable { case email, password, username }

    @State private var email = ""
    @State private var password = ""
    @State private var username = ""
    @State private var errorMessage: String?
    @State private var isLoading = false
    @FocusState private var focus: Field?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                AuthHeader(title: "Create account", subtitle: "Your saved shows sync to every device you sign in on.")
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
                    contentType: .newPassword,
                    prompt: "At least \(SessionManager.minimumNewPasswordLength) characters",
                    focus: $focus,
                    field: .password
                )
                .submitLabel(.next)
                .onSubmit { focus = .username }
                .padding(.bottom, 16)

                usernameField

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
                .disabled(isLoading || usernameProblem != nil)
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

    private var usernameProblem: ProfileUsername.Problem? {
        ProfileUsername.problem(with: username)
    }

    /// Optional, and set once: it can't be changed after the account is created.
    private var usernameField: some View {
        VStack(alignment: .leading, spacing: 6) {
            AuthField(label: "Username (optional)") {
                HStack(spacing: 2) {
                    Text(verbatim: "@")
                        .foregroundStyle(WatchGuide.muted)
                        .accessibilityHidden(true)
                    TextField(
                        "Username (optional)",
                        text: $username,
                        prompt: Text(verbatim: "username").foregroundStyle(WatchGuide.muted)
                    )
                    // Not `.username`: the account signs in with its email, and password
                    // managers would save this instead.
                    .textContentType(.nickname)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focus, equals: .username)
                    .submitLabel(.join)
                    .onSubmit(submit)
                    .accessibilityIdentifier("auth-username")
                }
            }
            if let usernameProblem {
                AuthMessage(text: usernameProblem.message)
                    .accessibilityIdentifier("auth-username-error")
            } else {
                Text(verbatim: "You can't change this later.")
                    .font(.footnote)
                    .foregroundStyle(WatchGuide.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("auth-username-note")
            }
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
        guard !isLoading, usernameProblem == nil else { return }
        focus = nil
        isLoading = true
        errorMessage = nil
        // Held here: this screen goes away as soon as the account signs in.
        let session = sessionManager
        let profiles = profileSettingsStore
        let chosenUsername = ProfileUsername.normalized(username)
        Task {
            defer { isLoading = false }
            do {
                try await session.signUp(email: email, password: password)
                // Saved to the new account's profile, which sends it to the account. If it
                // can't be, the You tab says where to set it; the account itself is fine.
                if !chosenUsername.isEmpty {
                    profiles.saveSignUpUsername(chosenUsername, forNewAccount: session.catalogIdentityUser())
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

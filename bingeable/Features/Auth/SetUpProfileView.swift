import SwiftUI

/// "Set up your profile", the last step of sign-up. Everything on it is optional, and Edit profile
/// has the same form later. "Create profile" also claims the username picked before it.
struct SetUpProfileView: View {
    let signUp: SignUpModel
    let model: EditProfileModel

    @FocusState private var focus: ProfileForm.Field?
    @EnvironmentObject private var sessionManager: SessionManager

    var body: some View {
        ScrollViewReader { scroll in
            AuthActionPage(identifier: "set-up-profile", closeKeyboard: { focus = nil }) {
                VStack(alignment: .leading, spacing: 0) {
                    AuthHeader(
                        title: "Set up your profile",
                        subtitle: "You can change all of this later.",
                        identifier: "set-up-profile-title"
                    )
                    .padding(.bottom, 26)
                    // A tap on it closes the keyboard too.
                    .allowsHitTesting(false)
                    ProfileForm(model: model, focus: $focus, scroll: scroll)
                        .disabled(signUp.isCreating)
                }
            } actions: { _ in
                VStack(spacing: 12) {
                    if let message = signUp.message {
                        AuthMessage(text: message)
                            .accessibilityIdentifier("set-up-profile-error")
                    }
                    createButton
                }
            }
        }
        .announces(signUp.message)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(!signUp.canGoBack)
        .toolbar {
            // Without anything in it the bar closes up, and the page would jump whenever Back hides.
            ToolbarItem(placement: .principal) {
                Color.clear
                    .frame(width: 1, height: 1)
                    .accessibilityHidden(true)
            }
        }
    }

    private var createButton: some View {
        Button {
            focus = nil
            Task {
                await signUp.createProfile {
                    ProfileScopeKey(identifier: sessionManager.profileScopeIdentifier)
                }
            }
        } label: {
            HStack(spacing: 10) {
                if signUp.isCreating {
                    ProgressView().tint(WatchGuide.paper)
                }
                Text(verbatim: signUp.isCreating ? "Saving" : "Create profile")
            }
        }
        .buttonStyle(AuthPillButtonStyle(kind: .primary, isBusy: signUp.isCreating))
        .disabled(!model.isReady || signUp.isCreating)
        .accessibilityIdentifier("set-up-profile-create")
    }
}

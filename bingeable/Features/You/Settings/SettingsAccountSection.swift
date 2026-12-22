import SwiftUI

/// The Account rows in Settings. Signed in: the account's email, Reset password, Sign out and
/// Delete account.
/// A guest gets a single Sign in row.
struct SettingsAccountSection: View {
    /// Slides Settings away, then runs the action once the page is gone.
    let closeThen: (@escaping () -> Void) -> Void
    /// Removes Settings at once, for when the screen behind it is about to be replaced.
    let closeNow: () -> Void
    /// Whether a reset just changed the password.
    let passwordChanged: Bool
    /// Opens the reset sheet for the account's own address.
    let resetPassword: (_ email: String) -> Void
    let deletion: AccountDeletionModel
    /// Deletes the account, once the person has confirmed it.
    let deleteAccount: () -> Void

    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var authRouter: AuthRouter
    @Environment(\.dynamicTypeSize) private var typeSize

    static let passwordChangedNote = "Password changed. You\u{2019}re still signed in."

    @State private var confirmingSignOut = false
    @State private var isSigningOut = false
    @State private var confirmingDeletion = false

    var body: some View {
        SettingsSection(title: "Account") {
            switch sessionManager.authState {
            case let .signedIn(_, email):
                if let email, !email.isEmpty {
                    emailRow(email)
                    resetRow(email)
                }
                signOutRow
                deleteRow
            case .guestLocal, .signedOut:
                signInRow
            }
        }
    }

    // MARK: Signed in

    private func emailRow(_ email: String) -> some View {
        HStack(spacing: 12) {
            if !typeSize.isAccessibilitySize {
                Image(systemName: "envelope")
                    .foregroundStyle(WatchGuide.muted)
                    .frame(width: 26)
            }
            Text(verbatim: email)
                .font(.body)
                .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                .truncationMode(.middle)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 17)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "Signed in as \(email)"))
        .accessibilityIdentifier("settings-account-email")
    }

    /// Opens the reset sheet at the code step: the code goes to the account's own address, so
    /// there is no email to type.
    private func resetRow(_ email: String) -> some View {
        VStack(spacing: 0) {
            Button {
                resetPassword(email)
            } label: {
                SettingsRow(title: "Reset password", icon: "key", accessory: .none)
            }
            .accessibilityHint(Text(verbatim: "Emails a code to \(email)."))
            .accessibilityIdentifier("settings-reset-password")
            if passwordChanged {
                SettingsRowNote(text: Self.passwordChangedNote)
                    .accessibilityIdentifier("settings-reset-note")
            }
        }
    }

    /// Asks first, with the same question as the You tab's own sign-out button.
    private var signOutRow: some View {
        Button {
            confirmingSignOut = true
        } label: {
            SettingsRow(
                title: "Sign out",
                icon: "rectangle.portrait.and.arrow.right",
                accessory: .none,
                isBusy: isSigningOut
            )
        }
        .disabled(isSigningOut)
        .accessibilityIdentifier("settings-sign-out")
        .signOutConfirmation(
            isPresented: $confirmingSignOut,
            isSigningOut: $isSigningOut,
            confirmIdentifier: "settings-confirm-sign-out",
            // The welcome screen replaces the tabs; Settings goes with them.
            onSignedOut: closeNow
        )
    }

    /// The deletion's progress takes the row's place. The rest of Settings is off meanwhile.
    private var deleteRow: some View {
        VStack(spacing: 0) {
            if deletion.isDeleting {
                AccountDeletionProgress(isTakingLong: deletion.isTakingLong)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 17)
            } else {
                Button {
                    confirmingDeletion = true
                } label: {
                    SettingsRow(title: "Delete account", icon: "trash", accessory: .none, isDestructive: true)
                }
                .disabled(isSigningOut)
                .accessibilityIdentifier("settings-delete-account")
            }
            if let message = deletion.message {
                SettingsRowNote(text: message)
                    .accessibilityIdentifier("settings-delete-note")
            }
        }
        .accountDeletionConfirmation(isPresented: $confirmingDeletion, delete: deleteAccount)
    }

    // MARK: Guest

    /// Closes Settings, then leaves guest mode for the Sign in screen, as the You tab's own
    /// Sign in button does.
    private var signInRow: some View {
        Button {
            let sessionManager = sessionManager
            let authRouter = authRouter
            closeThen {
                // Leaving guest mode doesn't fail; if it ever did, the guest stays where they were.
                Task { try? await authRouter.leaveGuest(to: .signIn, using: sessionManager) }
            }
        } label: {
            SettingsRow(title: "Sign in", icon: "person.crop.circle", accessory: .none)
        }
        .accessibilityIdentifier("settings-sign-in")
    }
}

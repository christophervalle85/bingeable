import SwiftUI

/// The Account rows in Settings. Signed in: the account's email, Reset password and Sign out.
/// A guest gets a single Sign in row.
struct SettingsAccountSection: View {
    /// Slides Settings away, then runs the action once the page is gone.
    let closeThen: (@escaping () -> Void) -> Void
    /// Removes Settings at once, for when the screen behind it is about to be replaced.
    let closeNow: () -> Void

    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var authRouter: AuthRouter
    @Environment(\.dynamicTypeSize) private var typeSize

    @State private var isSendingReset = false
    @State private var resetNote: PasswordResetNote?
    /// Whole seconds until another reset email can be requested; nil when one can be.
    @State private var resetWait: Int?
    /// Counts reset requests, so the countdown starts again after each one.
    @State private var resetRequests = 0
    @State private var confirmingSignOut = false
    @State private var isSigningOut = false

    var body: some View {
        SettingsSection(title: "Account") {
            switch sessionManager.authState {
            case let .signedIn(_, email):
                if let email, !email.isEmpty {
                    emailRow(email)
                    resetRow(email)
                }
                signOutRow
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

    /// Emails a reset link to the account's own address. There is nothing to type, and the
    /// row rests for `SessionManager.passwordResetCooldown` after each request.
    private func resetRow(_ email: String) -> some View {
        VStack(spacing: 0) {
            Button {
                sendReset(to: email)
            } label: {
                SettingsRow(
                    title: "Reset password",
                    icon: "key",
                    accessory: .none,
                    value: isSendingReset ? nil : resetWait.map { "Again in \($0) s" },
                    spokenValue: resetWait.map { "Available again in \($0) \($0 == 1 ? "second" : "seconds")" },
                    isBusy: isSendingReset
                )
            }
            .disabled(isSendingReset || resetWait != nil)
            .accessibilityHint(Text(verbatim: "Emails a reset link to \(email)."))
            .accessibilityIdentifier("settings-reset-password")
            if let resetNote {
                SettingsRowNote(text: resetNote.text)
                    .accessibilityIdentifier(resetNote == .sent ? "settings-reset-note" : "settings-reset-error")
            }
        }
        // Counts down only while a cooldown is running, then stops.
        .task(id: resetRequests) {
            while !Task.isCancelled, let remaining = sessionManager.passwordResetCooldownRemaining {
                resetWait = Int(remaining.components.seconds) + (remaining.components.attoseconds > 0 ? 1 : 0)
                try? await Task.sleep(for: .seconds(1))
            }
            if !Task.isCancelled { resetWait = nil }
        }
    }

    private func sendReset(to email: String) {
        guard !isSendingReset, sessionManager.passwordResetCooldownRemaining == nil else { return }
        isSendingReset = true
        resetNote = nil
        Task {
            let note = await PasswordResetNote.send(to: email, using: sessionManager)
            isSendingReset = false
            resetNote = note
            resetRequests += 1
            AccessibilityNotification.Announcement(note.text).post()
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

/// What Reset password reports under its row after a tap.
enum PasswordResetNote: Equatable {
    case sent
    case failed(String)

    var text: String {
        switch self {
        case .sent: "A reset link is on its way to your email."
        case let .failed(message): message
        }
    }

    /// Requests a reset email for the account's own address. A failure is reported as it is:
    /// the address is the signed-in user's, so there is nothing to keep vague.
    static func send(to email: String, using sessionManager: SessionManager) async -> PasswordResetNote {
        do {
            try await sessionManager.sendPasswordReset(email: email)
            return .sent
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}

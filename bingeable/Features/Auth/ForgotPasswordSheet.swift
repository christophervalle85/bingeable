import SwiftUI

/// Sends a password reset link. Every request that reaches Firebase shows the same message,
/// and the button rests for `SessionManager.passwordResetCooldown` after each one.
struct ForgotPasswordSheet: View {
    @EnvironmentObject private var sessionManager: SessionManager
    @Environment(\.dismiss) private var dismiss

    private enum Status: Equatable {
        case sent
        case failed(String)
    }

    @State private var email: String
    @State private var status: Status?
    @State private var isSending = false
    @FocusState private var isEmailFocused: Bool

    init(initialEmail: String) {
        // A one-time seed from the sign-in form; edits here don't flow back.
        _email = State(initialValue: initialEmail.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    AuthHeader(
                        title: "Reset password",
                        subtitle: "Enter the email you signed up with. We\u{2019}ll send a link to choose a new password."
                    )
                    .padding(.bottom, 24)

                    AuthField(label: "Email") {
                        AuthEmailInput(email: $email, identifier: "reset-email")
                            .focused($isEmailFocused)
                            .submitLabel(.send)
                            .onSubmit(send)
                    }

                    if let status {
                        message(for: status)
                            .padding(.top, 12)
                    }

                    // Redraws once a second so the countdown on the button stays current.
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        sendButton(remaining: sessionManager.passwordResetCooldownRemaining)
                    }
                    .padding(.top, 20)
                }
                .frame(maxWidth: 460, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.top, 8)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .authScreenBackground()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(status == .sent ? "Done" : "Cancel") { dismiss() }
                        .accessibilityIdentifier("reset-close")
                }
            }
            .announces(statusAnnouncement)
            .onAppear {
                if email.isEmpty { isEmailFocused = true }
            }
        }
        .tint(WatchGuide.green)
        .presentationDetents([.medium, .large])
        .presentationBackground(WatchGuide.paper)
    }

    @ViewBuilder
    private func message(for status: Status) -> some View {
        switch status {
        case .sent:
            AuthMessage(text: SessionManager.passwordResetSentMessage, isError: false)
                .accessibilityIdentifier("reset-message")
        case let .failed(text):
            AuthMessage(text: text)
                .accessibilityIdentifier("reset-error")
        }
    }

    private func sendButton(remaining: Duration?) -> some View {
        Button(action: send) {
            HStack(spacing: 10) {
                if isSending {
                    ProgressView().tint(WatchGuide.paper)
                }
                Text(verbatim: buttonTitle(remaining: remaining))
                    .monospacedDigit()
            }
        }
        .buttonStyle(AuthPillButtonStyle(kind: .primary, isBusy: isSending))
        .disabled(isSending || remaining != nil)
        .accessibilityIdentifier("reset-send")
    }

    private func buttonTitle(remaining: Duration?) -> String {
        if isSending { return "Sending" }
        if let remaining {
            let seconds = Int(remaining.components.seconds) + (remaining.components.attoseconds > 0 ? 1 : 0)
            return "Send again in \(seconds) s"
        }
        return status == .sent ? "Send again" : "Send reset link"
    }

    private var statusAnnouncement: String? {
        switch status {
        case .sent: SessionManager.passwordResetSentMessage
        case let .failed(text): text
        case nil: nil
        }
    }

    private func send() {
        guard !isSending, sessionManager.passwordResetCooldownRemaining == nil else { return }
        isEmailFocused = false
        isSending = true
        status = nil
        Task {
            defer { isSending = false }
            do {
                try await sessionManager.sendPasswordReset(email: email)
                status = .sent
            } catch {
                status = .failed(error.localizedDescription)
            }
        }
    }
}

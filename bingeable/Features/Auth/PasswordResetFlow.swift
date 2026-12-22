import SwiftUI

extension View {
    /// Presents a password reset. Attach it to a screen that stays put while the account signs
    /// out and in: the reset lives as long as that screen, or until the sheet closes.
    func passwordResetSheet(
        _ reset: Binding<PasswordResetModel?>,
        onFinished: @escaping (PasswordResetModel.Outcome) -> Void = { _ in }
    ) -> some View {
        modifier(PasswordResetSheet(reset: reset, onFinished: onFinished))
    }
}

private struct PasswordResetSheet: ViewModifier {
    @Binding var reset: PasswordResetModel?
    let onFinished: (PasswordResetModel.Outcome) -> Void

    /// The reset on screen. `reset` is already nil by the time the sheet reports it closed.
    @State private var presented: PasswordResetModel?

    func body(content: Content) -> some View {
        content
            .onChange(of: reset?.id) {
                if let reset { presented = reset }
            }
            .sheet(item: $reset) {
                // Not `onDisappear`: SwiftUI also reports that while a sheet is still opening.
                presented?.close()
                presented = nil
            } content: { model in
                PasswordResetFlow(model: model, onFinished: onFinished)
            }
    }
}

/// The password reset sheet: email, code, then a new password. Opened from Sign in, or from
/// Settings at the code step.
struct PasswordResetFlow: View {
    let model: PasswordResetModel
    /// Called once, after the account is signed in with its new password.
    var onFinished: (PasswordResetModel.Outcome) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmingLeave = false

    var body: some View {
        NavigationStack {
            ScrollView {
                Group {
                    switch model.step {
                    case .email: PasswordResetEmailStep(model: model)
                    case .code: PasswordResetCodeStep(model: model)
                    case .newPassword: PasswordResetNewPasswordStep(model: model)
                    }
                }
                .transition(.opacity)
                .frame(maxWidth: 460, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.top, 8)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity)
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: model.step)
            .scrollDismissesKeyboard(.interactively)
            .authScreenBackground()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(action: leave) {
                        Text(verbatim: isDone ? "Done" : "Cancel")
                            // Set here so the presenting screen's color can't carry over.
                            .foregroundStyle(model.isSaving ? WatchGuide.muted : WatchGuide.green)
                    }
                        // A password being saved can't be called back.
                        .disabled(model.isSaving)
                        .accessibilityIdentifier("reset-close")
                }
            }
        }
        .tint(WatchGuide.green)
        .preferredColorScheme(.light)
        .presentationBackground(WatchGuide.paper)
        .interactiveDismissDisabled(model.step != .email || model.isBusy)
        .alert(Text(verbatim: "Stop resetting your password?"), isPresented: $confirmingLeave) {
            Button("Stop resetting", role: .destructive) { close() }
            Button("Keep going", role: .cancel) {}
        } message: {
            Text(verbatim: "You\u{2019}ll need a new code to start again.")
        }
        .announces(model.problem?.message)
        .announces(model.notice)
        .announces(linkMessage)
        .onChange(of: model.outcome) { _, outcome in
            guard let outcome else { return }
            onFinished(outcome)
            close()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.refreshCountdown() }
        }
        .onAppear { model.start() }
    }

    private var isDone: Bool {
        if case .refused = model.unfinished { return true }
        return model.link == .requested || model.isPasswordChanged
    }

    private var linkMessage: String? {
        switch model.link {
        case .requested: SessionManager.passwordResetSentMessage
        case let .failed(message): message
        case .idle, .sending: nil
        }
    }

    private func leave() {
        if model.asksBeforeLeaving { confirmingLeave = true } else { close() }
    }

    private func close() {
        model.close()
        dismiss()
    }
}

// MARK: - Email

private struct PasswordResetEmailStep: View {
    @Bindable var model: PasswordResetModel
    @FocusState private var isEmailFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PasswordResetHeader(
                title: "Reset password",
                subtitle: AttributedString("Enter your email and we\u{2019}ll send an 8-digit code.")
            )
            .padding(.bottom, 24)

            AuthField(label: "Email") {
                AuthEmailInput(email: $model.email, identifier: "reset-email")
                    .focused($isEmailFocused)
                    .submitLabel(.send)
                    .onSubmit(send)
                    .disabled(model.isSending)
            }

            PasswordResetMessages(model: model)

            PasswordResetButton(
                title: "Send code", busyTitle: "Sending", isBusy: model.isSending,
                identifier: "reset-send", action: send
            )
            .disabled(model.isBusy)
            .padding(.top, 20)

            PasswordResetLinkOffer(model: model)
        }
        .onAppear {
            if model.email.isEmpty { isEmailFocused = true }
        }
    }

    private func send() {
        model.requestCode()
        isEmailFocused = !model.isSending
    }
}

// MARK: - Code

private struct PasswordResetCodeStep: View {
    @Bindable var model: PasswordResetModel
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverOn
    @Environment(\.dynamicTypeSize) private var typeSize
    @FocusState private var isCodeFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PasswordResetHeader(title: title, subtitle: model.needsNewReset ? nil : subtitle)
                .padding(.bottom, model.isSignedIn ? 24 : 4)

            if !model.isSignedIn {
                Button("Change email") { model.changeEmail() }
                    .buttonStyle(AuthTextButtonStyle())
                    .accessibilityIdentifier("reset-change-email")
                    .padding(.bottom, 10)
            }

            // At the largest sizes the keyboard covers whatever is under the field.
            if typeSize.isAccessibilitySize {
                PasswordResetMessages(model: model)
                    .padding(.bottom, 14)
            }

            if model.hasChallenge, !model.needsNewReset {
                OneTimeCodeField(
                    code: $model.code, isLocked: model.isChecking,
                    hasError: model.problem != nil, focus: $isCodeFocused
                )
                .onChange(of: model.code) { model.codeDidChange() }
            }

            if model.isChecking || (model.isSending && !model.hasChallenge) {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(verbatim: model.isChecking ? "Checking" : "Sending")
                        .font(.subheadline)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("reset-progress")
                .padding(.top, 14)
            }

            if !typeSize.isAccessibilitySize {
                PasswordResetMessages(model: model)
            }

            recovery

            if model.hasChallenge, !model.needsNewReset {
                resendButton
                    .padding(.top, 8)
            }

            PasswordResetLinkOffer(model: model)
        }
        // Runs only while there's time to count.
        .task(id: model.resendDeadline) { await model.runCountdown() }
        .onAppear(perform: focusCode)
        .onChange(of: model.codeFocusRequests) { focusCode() }
        .onChange(of: model.isChecking) { _, isChecking in
            if isChecking { AccessibilityNotification.Announcement("Checking").post() }
        }
    }

    private var title: String {
        if model.hasChallenge { return "Check your email" }
        return "Reset password"
    }

    private var subtitle: AttributedString {
        var address = AttributedString(model.email)
        address.font = .subheadline.bold()
        address.foregroundColor = WatchGuide.ink
        guard model.hasChallenge else {
            return AttributedString("We\u{2019}ll send an 8-digit code to ") + address + AttributedString(".")
        }
        if model.isSignedIn {
            return AttributedString("We\u{2019}re sending an 8\u{2011}digit code to ") + address
                + AttributedString(". \(lifetime)")
        }
        return AttributedString("If an account uses ") + address
            // A non-breaking hyphen, so the line never ends at "8-".
            + AttributedString(", an 8\u{2011}digit code is on its way. \(lifetime)")
    }

    private var lifetime: String {
        guard let minutes = model.codeMinutes, minutes > 0 else { return "It works for less than a minute." }
        return "It works for \(minutes) \(minutes == 1 ? "minute" : "minutes")."
    }

    @ViewBuilder
    private var recovery: some View {
        switch model.problem?.recovery {
        case .tryAgain where !model.isBusy:
            PasswordResetButton(title: "Try again", identifier: "reset-try-again") { model.tryAgain() }
                .padding(.top, 16)
        case .startAgain where !model.isBusy:
            PasswordResetButton(title: "Send a new code", identifier: "reset-start-again") { model.startAgain() }
                .padding(.top, 16)
        default:
            EmptyView()
        }
    }

    private var resendButton: some View {
        Button {
            model.resendCode()
        } label: {
            Text(verbatim: resendTitle)
                .monospacedDigit()
                .foregroundStyle(model.canResend ? WatchGuide.green : WatchGuide.muted)
        }
        .buttonStyle(AuthTextButtonStyle())
        .disabled(!model.canResend)
        .accessibilityLabel(Text(verbatim: spokenResendTitle))
        .accessibilityIdentifier("reset-resend")
    }

    private var resendTitle: String {
        if model.isSending { return "Sending" }
        return model.resendSeconds.map { "Send again in \($0) s" } ?? "Send again"
    }

    private var spokenResendTitle: String {
        guard !model.isSending, let seconds = model.resendSeconds else { return resendTitle }
        return "Send again in \(seconds) \(seconds == 1 ? "second" : "seconds")"
    }

    /// With VoiceOver the heading is read first instead (see `PasswordResetHeader`), except
    /// after a refused code, when the field is next.
    private func focusCode() {
        guard model.hasChallenge, !model.needsNewReset else {
            isCodeFocused = false
            return
        }
        if !isVoiceOverOn || model.problem != nil { isCodeFocused = true }
    }
}

// MARK: - New password

private struct PasswordResetNewPasswordStep: View {
    @Bindable var model: PasswordResetModel
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverOn
    @FocusState private var focus: Field?

    private enum Field: Hashable { case password, confirmation }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.isPasswordChanged {
                PasswordResetHeader(title: "Password changed", subtitle: nil)
            } else if case .refused = model.unfinished {
                PasswordResetHeader(title: "Reset password", subtitle: nil)
            } else {
                PasswordResetHeader(
                    title: "Choose a new password",
                    subtitle: AttributedString("Your other devices will be signed out.")
                )
                .padding(.bottom, 24)
                if !model.needsNewReset { fields }
            }

            PasswordResetMessages(model: model)
            button
                .padding(.top, 24)
        }
        .onAppear {
            if !isVoiceOverOn { focus = .password }
        }
        .onChange(of: focus) { old, _ in
            if old == .confirmation { model.confirmationDidEnd() }
        }
        .announces(model.mismatchProblem)
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 16) {
            AuthField(label: "Email") {
                // Lets a password manager save the new password under the right account.
                TextField("Email", text: .constant(model.email))
                    .textContentType(.username)
                    .foregroundStyle(WatchGuide.muted)
                    .disabled(true)
                    .accessibilityIdentifier("reset-account-email")
            }

            VStack(alignment: .leading, spacing: 6) {
                AuthPasswordField(
                    password: $model.newPassword, label: "New password", identifier: "reset-new-password",
                    contentType: .newPassword, prompt: "At least \(SignUpRules.minPasswordLength) characters",
                    focus: $focus, field: .password
                )
                .submitLabel(.next)
                .onSubmit { focus = .confirmation }
                if let problem = model.passwordProblem {
                    AuthMessage(text: problem)
                        .accessibilityIdentifier("reset-password-error")
                } else if !model.newPassword.isEmpty {
                    PasswordStrengthLine(strength: SignUpRules.strength(model.newPassword))
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                AuthPasswordField(
                    password: $model.confirmation, label: "Confirm new password", identifier: "reset-confirm-password",
                    contentType: .newPassword, focus: $focus, field: .confirmation
                )
                .submitLabel(.go)
                .onSubmit(save)
                if let problem = model.mismatchProblem {
                    AuthMessage(text: problem)
                        .accessibilityIdentifier("reset-mismatch")
                }
            }
        }
        .disabled(model.isSaving || model.unfinished != nil)
    }

    @ViewBuilder
    private var button: some View {
        if model.needsNewReset {
            PasswordResetButton(title: "Send a new code", identifier: "reset-start-again") { model.startAgain() }
        } else if case .refused = model.unfinished {
            EmptyView()
        } else if model.unfinished != nil {
            PasswordResetButton(
                title: "Try again", busyTitle: model.unfinished == .signIn ? "Signing in" : "Saving",
                isBusy: model.isSaving, identifier: "reset-try-again"
            ) { model.retrySave() }
                .disabled(model.isSaving)
        } else {
            PasswordResetButton(
                title: model.isSignedIn ? "Save password" : "Save and sign in", busyTitle: "Saving",
                isBusy: model.isSaving, identifier: "reset-save", action: save
            )
            .disabled(model.isSaving)
        }
    }

    private func save() {
        guard !model.save() else {
            focus = nil
            return
        }
        focus = model.passwordProblem != nil ? .password : .confirmation
        if let problem = model.passwordProblem {
            AccessibilityNotification.Announcement(problem).post()
        }
    }
}

// MARK: - Shared pieces

/// A step's title and the line under it. VoiceOver starts here on each new step.
private struct PasswordResetHeader: View {
    let title: String
    let subtitle: AttributedString?

    @AccessibilityFocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            AuthHeader(title: title, identifier: "reset-title")
                .accessibilityFocused($isFocused)
            if let subtitle {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(WatchGuide.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("reset-subtitle")
            }
        }
        .task(id: title) {
            // Focus set while the step is still arriving can be dropped.
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            AccessibilityNotification.ScreenChanged().post()
            isFocused = true
        }
    }
}

private struct PasswordResetButton: View {
    let title: String
    var busyTitle: String?
    var isBusy = false
    let identifier: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                if isBusy {
                    ProgressView().tint(WatchGuide.paper)
                }
                Text(verbatim: isBusy ? busyTitle ?? title : title)
            }
        }
        .buttonStyle(AuthPillButtonStyle(kind: .primary, isBusy: isBusy))
        .accessibilityIdentifier(identifier)
    }
}

/// The current problem or notice.
private struct PasswordResetMessages: View {
    let model: PasswordResetModel

    var body: some View {
        if let problem = model.problem {
            AuthMessage(text: problem.message)
                .accessibilityIdentifier("reset-error")
                .padding(.top, 14)
        } else if let notice = model.notice {
            AuthMessage(text: notice, isError: false)
                .accessibilityIdentifier("reset-notice")
                .padding(.top, 14)
        }
    }
}

/// The emailed link, offered only while codes can't be sent.
private struct PasswordResetLinkOffer: View {
    let model: PasswordResetModel

    var body: some View {
        if model.link == .requested {
            AuthMessage(text: SessionManager.passwordResetSentMessage, isError: false)
                .accessibilityIdentifier("reset-link-message")
                .padding(.top, 20)
        } else if model.problem?.offersLink == true {
            VStack(alignment: .leading, spacing: 10) {
                Button {
                    model.requestLink()
                } label: {
                    Text(verbatim: model.link == .sending ? "Asking for a link" : "Email me a link instead")
                }
                .buttonStyle(AuthPillButtonStyle(kind: .secondary, isBusy: model.link == .sending))
                .disabled(model.isBusy)
                .accessibilityIdentifier("reset-link")
                Text(verbatim: "The link opens a web page where you choose a new password.")
                    .font(.footnote)
                    .foregroundStyle(WatchGuide.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if case let .failed(message) = model.link {
                    AuthMessage(text: message)
                        .accessibilityIdentifier("reset-link-error")
                }
            }
            .padding(.top, 12)
        }
    }
}

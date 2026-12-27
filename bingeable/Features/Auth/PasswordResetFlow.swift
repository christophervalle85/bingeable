import SwiftUI

extension View {
    /// Opens a password reset as the next page. Attach it to a page of a `NavigationStack`. The
    /// reset lives as long as whatever holds it, or until its page is left.
    func passwordResetPage(
        _ reset: Binding<PasswordResetModel?>,
        onFinished: @escaping (PasswordResetModel.Outcome) -> Void = { _ in }
    ) -> some View {
        modifier(PasswordResetPage(reset: reset, onFinished: onFinished))
    }
}

private struct PasswordResetPage: ViewModifier {
    @Binding var reset: PasswordResetModel?
    let onFinished: (PasswordResetModel.Outcome) -> Void

    func body(content: Content) -> some View {
        content
            .navigationDestination(item: $reset) { model in
                PasswordResetFlow(model: model, onFinished: onFinished)
            }
            .onChange(of: reset) { left, _ in left?.closeOnceOffScreen() }
    }
}

/// The password reset page: email, code, then a new password. Opened from Sign in, or from
/// Settings at the code step.
struct PasswordResetFlow: View {
    let model: PasswordResetModel
    /// Called once, after the account is signed in with its new password.
    var onFinished: (PasswordResetModel.Outcome) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmingLeave = false
    /// Set before the step changes, because the step that leaves goes the way it was last told to.
    @State private var isGoingBack = false

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                // Both steps share the place while one slides out and the other in.
                ZStack(alignment: .top) {
                    Group {
                        switch model.step {
                        case .email: PasswordResetEmailStep(model: model, isBack: isGoingBack)
                        case .code: PasswordResetCodeStep(model: model, scroll: scroll, changeEmail: changeEmail)
                        case .newPassword: PasswordResetNewPasswordStep(model: model, scroll: scroll)
                        }
                    }
                    .frame(maxWidth: 460, alignment: .leading)
                    .padding(.horizontal, 24)
                    .padding(.top, 12)
                    .padding(.bottom, 24)
                    .frame(maxWidth: .infinity)
                    // What a step drops as it leaves goes with it, and doesn't fade over the next one.
                    .geometryGroup()
                    // Makes the whole width a new view with each step, so that it slides, and not
                    // only the step inside it, which would fade.
                    .id(model.step)
                    .transition(stepChange)
                }
                .id(PasswordResetPlace.top)
            }
            // The steps share the scrolling too, and each starts at its title.
            .onChange(of: model.step) { scroll.scrollTo(PasswordResetPlace.top, anchor: .top) }
        }
        // Like the pages before it.
        .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: model.step)
        .scrollDismissesKeyboard(.interactively)
        .authScreenBackground()
        .navigationBarTitleDisplayMode(.inline)
        // After the first step, the system's button and its swipe would throw away a code
        // without asking.
        .navigationBarBackButtonHidden(!isEasyToLeave)
        .swipeBackDisabled(!isEasyToLeave)
        .toolbar {
            if !isEasyToLeave {
                ToolbarItem(placement: .topBarLeading) {
                    // Looks like the system's.
                    Button(action: leave) {
                        Image(systemName: "chevron.backward")
                    }
                    .tint(.primary)
                    // A password being saved can't be called back.
                    .disabled(model.isSaving)
                    .accessibilityLabel(Text(verbatim: "Back"))
                    .accessibilityIdentifier("reset-back")
                }
            }
        }
        .accessibilityAction(.escape, leave)
        .alert(Text(verbatim: "Stop resetting your password?"), isPresented: $confirmingLeave) {
            Button("Stop resetting", role: .destructive) { dismiss() }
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
            dismiss()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.refreshCountdown() }
        }
        .onAppear { model.start() }
    }

    private var stepChange: AnyTransition {
        .asymmetric(
            insertion: .move(edge: isGoingBack ? .leading : .trailing),
            removal: .move(edge: isGoingBack ? .trailing : .leading)
        )
    }

    private var isEasyToLeave: Bool { model.step == .email && !model.isBusy }

    private var linkMessage: String? {
        switch model.link {
        case .requested: SessionManager.passwordResetSentMessage
        case let .failed(message): message
        case .idle, .sending: nil
        }
    }

    private func leave() {
        guard !model.isSaving else { return }
        if model.asksBeforeLeaving {
            confirmingLeave = true
        } else if model.step == .code, !model.isSignedIn {
            changeEmail()
        } else {
            dismiss()
        }
    }

    private func changeEmail() {
        isGoingBack = true
        Task {
            model.changeEmail()
            // Once the steps have passed each other, the next change goes forward again.
            try? await Task.sleep(for: .milliseconds(400))
            isGoingBack = false
        }
    }
}

// MARK: - Email

private struct PasswordResetEmailStep: View {
    @Bindable var model: PasswordResetModel
    /// Whether the person came back to correct the address.
    let isBack: Bool
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverOn
    @FocusState private var isEmailFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PasswordResetHeader(
                title: "Reset password",
                subtitle: AttributedString("Enter your email and we\u{2019}ll send an 8-digit code.")
            )
            .padding(.bottom, 28)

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
            if model.email.isEmpty || (isBack && !isVoiceOverOn) { isEmailFocused = true }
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
    let scroll: ScrollViewProxy
    let changeEmail: () -> Void
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverOn
    @Environment(\.dynamicTypeSize) private var typeSize
    @FocusState private var isCodeFocused: Bool
    /// Going back clears the code at once. The step still slides out as it was.
    @State private var lastLook = Look(hasChallenge: false, hasEnded: false)

    private struct Look: Equatable {
        let hasChallenge: Bool
        let hasEnded: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PasswordResetHeader(title: title, subtitle: look.hasEnded ? nil : subtitle)
                .padding(.bottom, model.isSignedIn ? 28 : 4)

            if !model.isSignedIn {
                Button("Change email", action: changeEmail)
                    .buttonStyle(AuthTextButtonStyle())
                    .accessibilityIdentifier("reset-change-email")
                    .padding(.bottom, 10)
            }

            // At the largest sizes the keyboard covers whatever is under the field.
            if typeSize.isAccessibilitySize {
                PasswordResetMessages(model: model)
                    .padding(.bottom, 14)
            }

            if showsCode {
                OneTimeCodeField(
                    code: $model.code, isLocked: model.isChecking,
                    hasError: model.problem != nil, focus: $isCodeFocused
                )
                .onChange(of: model.code) { model.codeDidChange() }
                .padding(.bottom, typeSize.isAccessibilitySize ? 12 : 0)
                .keptInView(as: .code)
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

            if showsCode {
                resendButton
                    .padding(.top, 8)
            }

            PasswordResetLinkOffer(model: model)
        }
        // Runs only while there's time to count.
        .task(id: model.resendDeadline) { await model.runCountdown() }
        .onAppear(perform: focusCode)
        .onChange(of: look, initial: true) { _, look in lastLook = look }
        .onChange(of: model.codeFocusRequests) { focusCode() }
        .onChange(of: model.problem?.message) { _, message in
            // The message goes above the code then, and pushes it behind the keyboard.
            if message != nil { showCode() }
        }
        .onKeyboardShown { if model.problem != nil { showCode() } }
        .onChange(of: model.isChecking) { _, isChecking in
            if isChecking { AccessibilityNotification.Announcement("Checking").post() }
        }
    }

    private var look: Look {
        guard model.step == .code else { return lastLook }
        return Look(hasChallenge: model.hasChallenge, hasEnded: model.needsNewReset)
    }

    private var showsCode: Bool { look.hasChallenge && !look.hasEnded }

    private var title: String {
        if look.hasChallenge { return "Check your email" }
        return "Reset password"
    }

    private var subtitle: AttributedString {
        var address = AttributedString(model.email)
        address.font = .subheadline.bold()
        address.foregroundColor = WatchGuide.ink
        guard look.hasChallenge else {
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

    private func showCode() {
        if typeSize.isAccessibilitySize { scroll.show(.code) }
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
    let scroll: ScrollViewProxy
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverOn
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @FocusState private var focus: Field?
    /// Asking for a new code starts over at once. The step still slides out as it was.
    @State private var hadEnded = false

    private var hasEnded: Bool { model.step == .newPassword ? model.needsNewReset : hadEnded }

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
                .padding(.bottom, 28)
                if !hasEnded { fields }
            }

            PasswordResetMessages(model: model)
            button
                .padding(.bottom, 12)
                .keptInView(as: .button)
                .padding(.top, 24)
        }
        .onAppear {
            if !isVoiceOverOn { focus = .password }
        }
        .onChange(of: hasEnded, initial: true) { _, ended in hadEnded = ended }
        .onChange(of: focus) { old, _ in
            if old == .confirmation { model.confirmationDidEnd() }
            showFocus()
        }
        .onChange(of: model.mismatchProblem) { _, problem in
            // The message pushes the button down.
            if problem != nil { showFocus() }
        }
        .onKeyboardShown(perform: showFocus)
        .onChange(of: verticalSizeClass) { showFocus() }
        .announces(model.mismatchProblem)
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 16) {
            AuthField(label: "Email") {
                // Lets a password manager save the new password under the right account.
                TextField("Email", text: .constant(model.email))
                    .textContentType(.username)
                    .foregroundStyle(WatchGuide.muted)
                    .accessibilityIdentifier("reset-account-email")
            }
            .disabled(true)

            AuthNewPasswordField(
                password: $model.newPassword, label: "New password", identifier: "reset-new-password",
                // Not a password: with two on the page, iOS opens its own password panel in the
                // keyboard's place whenever this one is empty. No type at all doesn't stop it.
                restingContentType: .oneTimeCode,
                problem: model.passwordProblem, focus: $focus, field: .password,
                onSuggested: { model.confirmation = $0 },
                onSubmit: { focus = .confirmation }
            )
            .keptInView(as: .password)

            VStack(alignment: .leading, spacing: 6) {
                AuthPasswordField(
                    password: $model.confirmation, label: "Confirm new password", identifier: "reset-confirm-password",
                    contentType: .password, returnKey: .go, focus: $focus, field: .confirmation, onSubmit: save
                )
                if let problem = model.mismatchProblem {
                    AuthMessage(text: problem)
                        .accessibilityIdentifier("reset-mismatch")
                }
            }
            .keptInView(as: .confirmation)
        }
        .disabled(model.isSaving || model.unfinished != nil)
    }

    @ViewBuilder
    private var button: some View {
        if hasEnded {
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

    private func showFocus() {
        switch focus {
        case .password where typeSize.isAccessibilitySize || verticalSizeClass == .compact:
            // What is above it takes most of the page then.
            scroll.show(.password, at: .top)
        case .confirmation:
            // The last thing to type, so the button is next. On its side, a phone has no room
            // for both, and the keyboard has its own.
            scroll.show(verticalSizeClass == .compact ? .confirmation : .button)
        default:
            break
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

/// What a step scrolls to when the keyboard would cover it.
private enum PasswordResetPlace: Hashable { case top, code, password, confirmation, button }

private extension View {
    /// Marks the view for `ScrollViewProxy.show`.
    func keptInView(as place: PasswordResetPlace) -> some View {
        background { Color.clear.id(place) }
    }

    /// The keyboard can come after what it is for, and cover what was in view until then.
    func onKeyboardShown(perform action: @escaping () -> Void) -> some View {
        onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in action() }
    }
}

private extension ScrollViewProxy {
    func show(_ place: PasswordResetPlace, at anchor: UnitPoint = .bottom) {
        Task {
            // Once the page has made room for the keyboard and for what just appeared.
            try? await Task.sleep(for: .milliseconds(100))
            withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : .default) {
                scrollTo(place, anchor: anchor)
            }
        }
    }
}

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
            try? await Task.sleep(for: .milliseconds(500))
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

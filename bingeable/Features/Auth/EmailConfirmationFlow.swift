import SwiftUI

extension View {
    /// Opens the page for confirming or changing the account's email as the next page. Attach it to
    /// a page of a `NavigationStack`. The model lives as long as whatever holds it, or until its
    /// page is left.
    func emailConfirmationPage(
        _ model: Binding<EmailConfirmationModel?>,
        onFinished: @escaping (EmailConfirmationModel.Outcome) -> Void
    ) -> some View {
        modifier(EmailConfirmationPage(model: model, onFinished: onFinished))
    }
}

private struct EmailConfirmationPage: ViewModifier {
    @Binding var model: EmailConfirmationModel?
    let onFinished: (EmailConfirmationModel.Outcome) -> Void

    func body(content: Content) -> some View {
        content
            .navigationDestination(item: $model) { model in
                EmailConfirmationFlow(model: model, onFinished: onFinished)
            }
            .onChange(of: model) { left, _ in left?.closeOnceOffScreen() }
            // It closes by itself when the account is gone.
            .onChange(of: model?.isClosed) { if model?.isClosed == true { model = nil } }
    }
}

/// Confirming or changing the account's email: the address, the code, and the password if needed.
struct EmailConfirmationFlow: View {
    let model: EmailConfirmationModel
    /// Called once, when the email is confirmed or changed.
    let onFinished: (EmailConfirmationModel.Outcome) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmingLeave = false
    /// Follows the model's step once the page knows which way it goes, because the step that
    /// leaves goes the way it was last told to.
    @State private var step: EmailConfirmationModel.Step
    @State private var isGoingBack = false

    init(model: EmailConfirmationModel, onFinished: @escaping (EmailConfirmationModel.Outcome) -> Void) {
        self.model = model
        self.onFinished = onFinished
        _step = State(initialValue: model.step)
    }

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                // Both steps share the place while one slides out and the other in.
                ZStack(alignment: .top) {
                    Group {
                        switch step {
                        case .confirm: ConfirmEmailStep(model: model)
                        case .newEmail: NewEmailStep(model: model, scroll: scroll)
                        case .code: EmailCodeStep(model: model, scroll: scroll)
                        case .password: EmailPasswordStep(model: model, scroll: scroll)
                        }
                    }
                    .frame(maxWidth: 460, alignment: .leading)
                    .padding(.horizontal, 24)
                    .padding(.top, 12)
                    .padding(.bottom, 24)
                    .frame(maxWidth: .infinity)
                    // What a step drops as it leaves goes with it, and doesn't fade over the next one.
                    .geometryGroup()
                    // Makes the whole width a new view with each step, so that it slides.
                    .id(step)
                    .transition(stepChange)
                }
                .id(EmailPlace.top)
            }
            .onChange(of: step) { scroll.scrollTo(EmailPlace.top, anchor: .top) }
        }
        // Like the pages before it.
        .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: step)
        .onChange(of: model.step) { old, new in
            isGoingBack = new.position < old.position
            Task { step = model.step }
        }
        .scrollDismissesKeyboard(.interactively)
        .authScreenBackground()
        .tint(WatchGuide.green)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        // The code and a change belong to this page, so nothing leads away from it but Back.
        .toolbar(.hidden, for: .tabBar)
        // Past the first step, the system's button and its swipe would leave the whole page.
        .navigationBarBackButtonHidden(!isEasyToLeave)
        .swipeBackDisabled(!isEasyToLeave)
        .toolbar {
            if !isEasyToLeave {
                ToolbarItem(placement: .topBarLeading) {
                    // Looks like the system's.
                    Button(action: leave) {
                        // The bar doesn't dim it by itself with a tint of its own.
                        Image(systemName: "chevron.backward")
                            .opacity(model.isChangingEmail ? 0.3 : 1)
                    }
                    .tint(.primary)
                    // A change of email can't be called back.
                    .disabled(model.isChangingEmail)
                    .accessibilityLabel(Text(verbatim: "Back"))
                    .accessibilityIdentifier("email-back")
                }
            }
        }
        .accessibilityAction(.escape, leave)
        .alert(Text(verbatim: "Leave without signing in?"), isPresented: $confirmingLeave) {
            Button("Sign out", role: .destructive, action: signOut)
            Button("Stay", role: .cancel) {}
        } message: {
            Text(verbatim: "You\u{2019}ll be signed out. If your new email doesn\u{2019}t work the next time you sign in, use the old one.")
        }
        // As after the other sign-out buttons.
        .alert(
            Text(verbatim: "Couldn't sign out"),
            isPresented: Binding(get: { model.signOutFailure != nil }, set: { if !$0 { model.signOutFailure = nil } })
        ) {
            Button(role: .cancel) {} label: { Text(verbatim: "OK") }
        } message: {
            Text(verbatim: model.signOutFailure ?? "")
        }
        .announces(model.problem?.message)
        .announces(model.notice)
        .onChange(of: model.outcome) { _, outcome in
            guard let outcome else { return }
            onFinished(outcome)
            dismiss()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.refreshCountdown() }
        }
    }

    private var stepChange: AnyTransition {
        .asymmetric(
            insertion: .move(edge: isGoingBack ? .leading : .trailing),
            removal: .move(edge: isGoingBack ? .trailing : .leading)
        )
    }

    private var isEasyToLeave: Bool {
        model.isFirstStep && (model.step == .confirm || model.step == .newEmail) && !model.isBusy
    }

    private func leave() {
        guard !model.isChangingEmail else { return }
        if model.previousStep != nil {
            model.goBack()
        } else if model.isFinishingChange, model.outcome == nil {
            confirmingLeave = true
        } else {
            dismiss()
        }
    }

    private func signOut() {
        Task { if await model.signOut() { dismiss() } }
    }
}

private extension EmailConfirmationModel.Step {
    /// Its place in the order the steps come in.
    var position: Int {
        switch self {
        case .confirm: 0
        case .newEmail: 1
        case .code: 2
        case .password: 3
        }
    }
}

// MARK: - Confirm

private struct ConfirmEmailStep: View {
    let model: EmailConfirmationModel

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            EmailHeader(title: "Confirm your email", subtitle: AttributedString(ConfirmEmailCard.reason))
                .padding(.bottom, 28)

            AuthField(label: "Email", hasError: model.problem?.isAboutEmail == true) {
                Text(verbatim: model.accountAddress.wrappingAsAddress(isLargeText: typeSize.isAccessibilitySize, isAlone: true))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 12)
                    .accessibilityLabel(Text(verbatim: "Email, \(model.accountAddress)"))
                    .accessibilityIdentifier("email-account-address")
            }

            EmailMessages(model: model)

            EmailButton(
                title: "Send code", busyTitle: "Sending", isBusy: model.isSending, identifier: "email-send",
                action: model.sendCode
            )
            .disabled(model.isBusy)
            .padding(.top, 20)

            Button(ConfirmEmailCard.fixTitle, action: model.editEmail)
                .buttonStyle(AuthTextButtonStyle())
                .multilineTextAlignment(.center)
                .disabled(model.isBusy)
                .opacity(model.isBusy ? 0.5 : 1)
                .accessibilityIdentifier("email-fix")
                .frame(maxWidth: .infinity)
                .padding(.top, 8)
        }
    }
}

// MARK: - New email

private struct NewEmailStep: View {
    @Bindable var model: EmailConfirmationModel
    @Bindable var address: CreateAccountModel
    let scroll: ScrollViewProxy
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverOn
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focus: EmailConfirmationModel.Field?

    init(model: EmailConfirmationModel, scroll: ScrollViewProxy) {
        self.model = model
        address = model.address
        self.scroll = scroll
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            EmailHeader(
                title: model.wasConfirmed ? "Change email" : "Fix your email",
                subtitle: AttributedString("We\u{2019}ll send a code to the new address. Nothing changes until you enter it.")
            )
            .padding(.bottom, 28)

            VStack(alignment: .leading, spacing: 16) {
                if model.asksForPassword {
                    EmailPasswordField(model: model, returnKey: .next, focus: $focus) { focus = .email }
                        .keptInView(as: .password)
                }
                VStack(alignment: .leading, spacing: 6) {
                    AuthField(label: "New email", hasError: model.hasEmailError) {
                        AuthEmailInput(email: $address.email, identifier: "email-new-address")
                            .focused($focus, equals: .email)
                            .submitLabel(.send)
                            .onSubmit(send)
                    }
                    if let error = model.emailError {
                        AuthMessage(text: error)
                            .accessibilityIdentifier("email-address-error")
                    } else if let advice = address.emailAdvice {
                        EmailAdviceRow(advice: advice) {
                            address.useSuggestion()
                            if focus != nil { focus = .email }
                        }
                    }
                }
                .keptInView(as: .email)
            }
            .disabled(model.isSending)
            .opacity(model.isSending ? 0.5 : 1)

            EmailMessages(model: model)

            EmailButton(
                title: "Send code", busyTitle: "Sending", isBusy: model.isSending, identifier: "email-send", action: send
            )
            .disabled(model.isBusy)
            .padding(.bottom, 12)
            .keptInView(as: .button)
            .padding(.top, 20)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: model.asksForPassword)
        .onAppear {
            guard !isVoiceOverOn else { return }
            focus = model.asksForPassword ? .password : .email
        }
        .onChange(of: focus) { old, _ in
            if old == .email { address.emailFieldWasLeft() }
            showFocus()
        }
        .onChange(of: model.isSending) { _, isSending in
            guard !isSending, model.step == .newEmail else { return }
            if model.asksForPassword, model.passwordError != nil {
                focus = .password
            } else if model.hasEmailError {
                focus = .email
            }
        }
        .onKeyboardShown(perform: showFocus)
        .onChange(of: verticalSizeClass) { showFocus() }
        .announcesOnceFocusMoved(model.emailError ?? address.emailAdvice?.text)
    }

    private func send() {
        focus = model.sendCodeToNewEmail()
    }

    private func showFocus() {
        switch focus {
        case .password where typeSize.isAccessibilitySize || verticalSizeClass == .compact:
            // What is above it takes most of the page then.
            scroll.show(.password, at: .top)
        case .email:
            // The last thing to type, so the button is next. On its side, a phone has no room for
            // both, and the keyboard has its own.
            scroll.show(verticalSizeClass == .compact ? .email : .button)
        default:
            break
        }
    }
}

/// Says why an address can't get email and offers the one that was probably meant. As on Create account.
private struct EmailAdviceRow: View {
    let advice: CreateAccountModel.EmailAdvice
    let useSuggestion: () -> Void

    var body: some View {
        if let suggestion = advice.suggestion {
            Button(action: useSuggestion) {
                Group {
                    if advice.refusal != nil {
                        AuthMessage(text: text(suggesting: suggestion))
                    } else {
                        Text(text(suggesting: suggestion))
                            .font(.subheadline)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: advice.text))
            .accessibilityHint(Text(verbatim: "Changes the email to this address."))
            .accessibilityIdentifier("email-suggestion")
        } else {
            AuthMessage(text: advice.text)
                .accessibilityIdentifier("email-address-error")
        }
    }

    private func text(suggesting suggestion: String) -> AttributedString {
        var address = AttributedString(suggestion)
        address.font = .subheadline.weight(.semibold)
        address.foregroundColor = WatchGuide.green
        return AttributedString(advice.lead + " ") + address + AttributedString("?")
    }
}

// MARK: - Code

private struct EmailCodeStep: View {
    @Bindable var model: EmailConfirmationModel
    let scroll: ScrollViewProxy
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverOn
    @Environment(\.dynamicTypeSize) private var typeSize
    @FocusState private var isCodeFocused: Bool
    /// Leaving the step clears the code at once. The step still slides out as it was.
    @State private var hadCode = true

    private var hasCode: Bool {
        model.step == .code && model.outcome == nil ? model.hasChallenge && !model.needsNewCode : hadCode
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            EmailHeader(title: "Check your email", subtitle: hasCode ? subtitle : address)
                .padding(.bottom, 4)

            Button("Change email", action: model.editEmail)
                .buttonStyle(AuthTextButtonStyle())
                .disabled(model.isChangingEmail)
                .opacity(model.isChangingEmail ? 0.5 : 1)
                .accessibilityIdentifier("email-change-address")
                .padding(.bottom, 10)

            // At the largest sizes the keyboard covers whatever is under the field.
            if typeSize.isAccessibilitySize {
                messages
                    .padding(.bottom, 14)
            }

            if hasCode {
                OneTimeCodeField(
                    code: $model.code, isLocked: model.isChecking, hasError: model.problem?.isAboutCode == true,
                    identifier: "email-code", focus: $isCodeFocused
                )
                .onChange(of: model.code) { model.codeDidChange() }
                .padding(.bottom, typeSize.isAccessibilitySize ? 12 : 0)
                .keptInView(as: .code)
            }

            if !typeSize.isAccessibilitySize { messages }

            recovery

            if hasCode {
                resendButton
                    .padding(.top, 8)
            }
        }
        // Runs only while there's time to count.
        .task(id: model.resendDeadline) { await model.runCountdown() }
        .onAppear(perform: focusCode)
        .onChange(of: hasCode, initial: true) { _, hasCode in hadCode = hasCode }
        .onChange(of: model.codeFocusRequests) { focusCode() }
        .onChange(of: model.problem?.message) { _, message in
            // The message goes above the code then, and pushes it behind the keyboard.
            if message != nil { showCode() }
        }
        .onKeyboardShown { if model.problem != nil { showCode() } }
        .onChange(of: model.isChecking) { _, isChecking in
            if isChecking { AccessibilityNotification.Announcement(progressText).post() }
        }
        .announces(model.isTakingLong ? EmailConfirmationModel.longWaitText : nil)
    }

    private var address: AttributedString {
        var address = AttributedString(model.codeAddress.wrappingAsAddress(isLargeText: typeSize.isAccessibilitySize))
        address.font = .subheadline.bold()
        address.foregroundColor = WatchGuide.ink
        return address
    }

    private var subtitle: AttributedString {
        let minutes = model.codeMinutes
        let lifetime = minutes > 0
            ? "It works for \(minutes) \(minutes == 1 ? "minute" : "minutes")." : "It works for less than a minute."
        // A non-breaking hyphen, so the line never ends at "8-".
        return AttributedString("We\u{2019}re sending an 8\u{2011}digit code to ") + address
            + AttributedString(". \(lifetime)")
    }

    private var progressText: String {
        model.isChecking ? (model.isChange ? EmailConfirmationModel.changingText : "Checking") : "Sending"
    }

    @ViewBuilder
    private var messages: some View {
        if model.isChecking || (model.isSending && !model.hasChallenge) {
            EmailProgress(text: progressText, isTakingLong: model.isTakingLong)
                .padding(.top, 14)
        }
        EmailMessages(model: model)
    }

    @ViewBuilder
    private var recovery: some View {
        switch model.problem?.recovery {
        case .tryAgain where !model.isBusy:
            EmailButton(title: "Try again", identifier: "email-try-again", action: model.checkCode)
                .padding(.top, 16)
        case .startAgain where !model.isBusy:
            EmailButton(title: "Send a new code", identifier: "email-start-again", action: model.startAgain)
                .padding(.top, 16)
        default:
            EmptyView()
        }
    }

    private var resendButton: some View {
        Button(action: model.resendCode) {
            Text(verbatim: resendTitle)
                .monospacedDigit()
                .foregroundStyle(model.canResend ? WatchGuide.green : WatchGuide.muted)
        }
        .buttonStyle(AuthTextButtonStyle())
        .disabled(!model.canResend)
        .accessibilityLabel(Text(verbatim: spokenResendTitle))
        .accessibilityIdentifier("email-resend")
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

    /// With VoiceOver the heading is read first instead (see `EmailHeader`), except after a
    /// refused code, when the field is next.
    private func focusCode() {
        guard model.hasChallenge, !model.needsNewCode else {
            isCodeFocused = false
            return
        }
        if !isVoiceOverOn || model.problem != nil { isCodeFocused = true }
    }
}

// MARK: - Password

/// The password on its own: to finish a change that ended the account's session, or to go on after
/// more than a few minutes.
private struct EmailPasswordStep: View {
    let model: EmailConfirmationModel
    let scroll: ScrollViewProxy
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverOn
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @FocusState private var focus: EmailConfirmationModel.Field?
    /// What the page says must not change while it slides out.
    @State private var isFinishing: Bool

    init(model: EmailConfirmationModel, scroll: ScrollViewProxy) {
        self.model = model
        self.scroll = scroll
        _isFinishing = State(initialValue: model.isFinishingChange)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            EmailHeader(title: "Enter your password", subtitle: AttributedString(
                isFinishing ? "Sign in again to finish changing your email." : "You need it to change your email."
            ))
            .padding(.bottom, 28)

            EmailPasswordField(model: model, returnKey: .go, focus: $focus, onSubmit: submit)
                .disabled(model.isBusy)

            EmailMessages(model: model)

            EmailButton(
                title: isFinishing ? "Sign in" : "Continue", busyTitle: "Signing in", isBusy: model.isSigningIn,
                identifier: "email-sign-in", action: submit
            )
            .disabled(model.isBusy)
            .padding(.bottom, 12)
            .keptInView(as: .button)
            .padding(.top, 20)

            if model.isTakingLong {
                Text(verbatim: EmailConfirmationModel.longWaitText)
                    .font(.footnote)
                    .foregroundStyle(WatchGuide.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { if !isVoiceOverOn { focus = .password } }
        .onChange(of: model.isSigningIn) { _, isSigningIn in
            if !isSigningIn, model.step == .password, model.outcome == nil { focus = .password }
        }
        .onKeyboardShown { scroll.show(.button) }
        .onChange(of: verticalSizeClass) { scroll.show(.button) }
        .announces(model.isTakingLong ? EmailConfirmationModel.longWaitText : nil)
    }

    private func submit() {
        focus = model.submitPassword() ? nil : .password
    }
}

// MARK: - Shared pieces

private struct EmailPasswordField: View {
    @Bindable var model: EmailConfirmationModel
    let returnKey: UIReturnKeyType
    let focus: FocusState<EmailConfirmationModel.Field?>.Binding
    let onSubmit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            AuthPasswordField(
                password: $model.password, label: "Your password", identifier: "email-password", contentType: .password,
                hasError: model.passwordError != nil, returnKey: returnKey, focus: focus, field: .password,
                onSubmit: onSubmit
            )
            if let error = model.passwordError {
                AuthMessage(text: error)
                    .accessibilityIdentifier("email-password-error")
            }
        }
        .announcesOnceFocusMoved(model.passwordError)
    }
}

/// What a step scrolls to when the keyboard would cover it.
private enum EmailPlace: Hashable { case top, code, password, email, button }

private extension View {
    /// Marks the view for `ScrollViewProxy.show`.
    func keptInView(as place: EmailPlace) -> some View {
        background { Color.clear.id(place) }
    }
}

private extension ScrollViewProxy {
    func show(_ place: EmailPlace, at anchor: UnitPoint = .bottom) {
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
private struct EmailHeader: View {
    let title: String
    let subtitle: AttributedString

    @AccessibilityFocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            AuthHeader(title: title, identifier: "email-title")
                .accessibilityFocused($isFocused)
            Text(subtitle)
                .font(.subheadline)
                .foregroundStyle(WatchGuide.muted)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(Text(verbatim: String(subtitle.characters).filter { $0 != "\u{200B}" }))
                .accessibilityIdentifier("email-subtitle")
        }
        .task {
            // Focus set while the step is still arriving can be dropped.
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            AccessibilityNotification.ScreenChanged().post()
            isFocused = true
        }
    }
}

private struct EmailButton: View {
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

private struct EmailProgress: View {
    let text: String
    let isTakingLong: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                ProgressView()
                Text(verbatim: text)
                    .font(.subheadline)
            }
            if isTakingLong {
                Text(verbatim: EmailConfirmationModel.longWaitText)
                    .font(.footnote)
                    .foregroundStyle(WatchGuide.muted)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("email-progress")
    }
}

/// The current problem or notice.
private struct EmailMessages: View {
    let model: EmailConfirmationModel

    var body: some View {
        if let problem = model.problem {
            AuthMessage(text: problem.message)
                .accessibilityIdentifier("email-error")
                .padding(.top, 14)
        } else if let notice = model.notice {
            AuthMessage(text: notice, isError: false)
                .accessibilityIdentifier("email-notice")
                .padding(.top, 14)
        }
    }
}

extension String {
    /// The same address, with places where a line may end. Without them a line that is too short
    /// for it adds a hyphen the address doesn't have. It is for the eye only: VoiceOver gets the
    /// address itself. In a sentence, one that fits on a line stays whole. `isAlone` is for an address
    /// with nothing around it, which only ends a line where it has to.
    func wrappingAsAddress(isLargeText: Bool, isAlone: Bool = false) -> String {
        let longestPart = isLargeText ? 12 : isAlone ? 28 : 36
        guard isAlone || count > longestPart else { return self }
        let lineEnd = "\u{200B}"
        // Better after the @ and before a dot than anywhere else.
        return replacingOccurrences(of: "@", with: "@\(lineEnd)")
            .replacingOccurrences(of: ".", with: "\(lineEnd).")
            .components(separatedBy: lineEnd)
            .map { $0.count > longestPart ? $0.map(String.init).joined(separator: lineEnd) : $0 }
            .joined(separator: lineEnd)
    }
}

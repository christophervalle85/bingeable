import SwiftUI

/// Shared pieces of the welcome, sign-in, create-account and reset screens, drawn in the
/// app's paper-and-ink look (see the You tab).
enum AuthStyle {
    /// Field and button hairlines.
    static let hairline = WatchGuide.ink.opacity(0.16)
    /// Error text: the stamp's rust, 5:1 on paper.
    static let error = StampMark.color
}

/// Full-width pill. Primary is filled ink; secondary is outlined; destructive is filled rust.
struct AuthPillButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, destructive }

    let kind: Kind
    /// Keeps the filled look while the action runs, so a spinner doesn't read as disabled.
    var isBusy = false

    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let looksDisabled = !isEnabled && !isBusy
        configuration.label
            .font(.body.weight(.semibold))
            .multilineTextAlignment(.center)
            .foregroundStyle(foreground(looksDisabled: looksDisabled))
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background {
                Capsule().fill(background(looksDisabled: looksDisabled))
            }
            .overlay {
                if kind == .secondary || looksDisabled {
                    Capsule().strokeBorder(WatchGuide.ink.opacity(0.28))
                }
            }
            .opacity(configuration.isPressed ? 0.75 : 1)
            .contentShape(Capsule())
    }

    private func foreground(looksDisabled: Bool) -> Color {
        if looksDisabled { return WatchGuide.muted }
        return kind == .secondary ? WatchGuide.ink : WatchGuide.paper
    }

    private func background(looksDisabled: Bool) -> Color {
        if looksDisabled { return WatchGuide.ink.opacity(0.06) }
        return switch kind {
        case .primary: WatchGuide.ink
        case .secondary: Color.white.opacity(0.5)
        case .destructive: AuthStyle.error
        }
    }
}

/// A quiet text action, such as "Forgot password?", with a 44 pt target.
struct AuthTextButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(WatchGuide.green)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

/// A quieter text action: small underlined text with a 44 pt target.
struct AuthLinkButtonStyle: ButtonStyle {
    var color = WatchGuide.ink
    var weight = Font.Weight.semibold

    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(weight))
            .foregroundStyle(color)
            .underline(color: color.opacity(0.35))
            .multilineTextAlignment(.center)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.5)
    }
}

/// Serif title with an optional line under it, as on the You tab.
struct AuthHeader: View {
    let title: String
    var subtitle: String?
    var identifier = "auth-title"

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: title)
                .font(.system(.largeTitle, design: .serif))
                .tracking(-1.1)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier(identifier)
            if let subtitle {
                Text(verbatim: subtitle)
                    .font(.subheadline)
                    .foregroundStyle(WatchGuide.muted)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// A labelled field on paper: label above, with an optional note under it, then a
/// hairline-bordered rounded input.
struct AuthField<Input: View, Accessory: View>: View {
    let label: String
    let note: String?
    let noteSymbol: String?
    let isFocused: Bool
    let hasError: Bool
    @ViewBuilder let input: Input
    @ViewBuilder let accessory: Accessory
    @FocusState private var isInputFocused: Bool

    init(
        label: String, note: String? = nil, noteSymbol: String? = nil, isFocused: Bool = false,
        hasError: Bool = false, @ViewBuilder input: () -> Input, @ViewBuilder accessory: () -> Accessory = { EmptyView() }
    ) {
        self.label = label
        self.note = note
        self.noteSymbol = noteSymbol
        self.isFocused = isFocused
        self.hasError = hasError
        self.input = input()
        self.accessory = accessory()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: label)
                    .font(.subheadline.weight(.semibold))
                    .accessibilityHidden(true)
                if let note { noteLine(note) }
            }
            HStack(spacing: 4) {
                input
                    .font(.body)
                    .focused($isInputFocused)
                    .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                accessory
            }
            .padding(.leading, 14)
            .padding(.trailing, 4)
            .background {
                // The input itself is only as tall as its text; a tap anywhere in the box counts.
                shape.fill(Color.white.opacity(0.5))
                    .contentShape(shape)
                    .onTapGesture { isInputFocused = true }
                    .accessibilityHidden(true)
            }
            .overlay {
                shape.strokeBorder(hasError ? AuthStyle.error : WatchGuide.ink.opacity(isFocused ? 0.55 : 0.22))
            }
        }
    }

    private func noteLine(_ note: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            if let noteSymbol {
                Image(systemName: noteSymbol)
                    .imageScale(.small)
                    .accessibilityHidden(true)
            }
            Text(verbatim: note)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.footnote)
        .foregroundStyle(WatchGuide.muted)
    }
}

/// A form that scrolls, with its actions pinned under it. They stay above the keyboard, unless
/// that would cover the form: in landscape and at the largest text sizes they come after it.
struct AuthActionPage<Form: View, Actions: View>: View {
    let identifier: String
    /// For a tap beside the fields.
    let closeKeyboard: () -> Void
    @ViewBuilder let form: Form
    /// Gets whether an open keyboard leaves room for the main action only.
    @ViewBuilder let actions: (_ isTight: Bool) -> Actions

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var isKeyboardUp = false

    private var pinsActions: Bool { verticalSizeClass != .compact && !typeSize.isAccessibilitySize }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    form
                    if !pinsActions {
                        actions(false)
                            .padding(.top, 24)
                    }
                }
                .padding(.bottom, 24)
                .modifier(Column())
                .background {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture(perform: closeKeyboard)
                }
            }
            // Always scrolls, even when everything fits: dragging down is how the keyboard closes.
            .scrollBounceBehavior(.always)
            .scrollDismissesKeyboard(.interactively)
            .accessibilityIdentifier(identifier)
            if pinsActions {
                actions(isKeyboardUp)
                    .padding(.vertical, 12)
                    .modifier(Column())
            }
        }
        // An open keyboard counts as unsafe area; nothing else at the bottom is this tall.
        .onGeometryChange(for: Bool.self) { $0.safeAreaInsets.bottom > 120 } action: { isKeyboardUp = $0 }
        .authScreenBackground()
        .tint(WatchGuide.green)
        .preferredColorScheme(.light)
    }

    /// The form and the actions share a column, so that their edges line up.
    private struct Column: ViewModifier {
        func body(content: Content) -> some View {
            content
                .frame(maxWidth: 460, alignment: .leading)
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity)
        }
    }
}

/// An inline message under a form. Errors are rust with a warning symbol; notices are ink.
struct AuthMessage: View {
    let text: AttributedString
    let isError: Bool

    init(text: String, isError: Bool = true) {
        self.init(text: AttributedString(text), isError: isError)
    }

    init(text: AttributedString, isError: Bool = true) {
        self.text = text
        self.isError = isError
    }

    var body: some View {
        Label {
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: isError ? "exclamationmark.circle.fill" : "envelope")
        }
        .font(.subheadline.weight(isError ? .medium : .regular))
        .foregroundStyle(isError ? AuthStyle.error : WatchGuide.ink)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// A message with a close button.
struct DismissibleNotice: View {
    let text: String
    /// Also names the close button, with "-dismiss" added.
    let identifier: String
    let dismiss: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        HStack(spacing: 4) {
            Text(verbatim: text)
                .font(.subheadline.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 12)
                .accessibilityIdentifier(identifier)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.subheadline.weight(.semibold))
                    // Bigger than this it no longer fits its 44 pt button.
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .foregroundStyle(WatchGuide.muted)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: "Dismiss"))
            .accessibilityIdentifier("\(identifier)-dismiss")
        }
        .frame(minHeight: 60)
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .background(Color.white.opacity(0.5), in: shape)
        .overlay { shape.strokeBorder(AuthStyle.hairline) }
    }
}

/// Which account is signed in, with Sign out: the way out of a screen that an account can't skip.
struct AuthSignOutArea: View {
    let email: String?
    let identifier: String
    var isDisabled = false
    @Binding var isSigningOut: Bool

    @State private var message: String?

    var body: some View {
        VStack(spacing: 2) {
            if let email { AuthSignedInAs(email: email) }
            AuthSignOutButton(
                identifier: identifier, isDisabled: isDisabled, isSigningOut: $isSigningOut, message: $message
            )
            if let message {
                AuthMessage(text: message)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

struct AuthSignedInAs: View {
    let email: String

    var body: some View {
        Text(verbatim: "Signed in as \(email)")
            .font(.footnote)
            .foregroundStyle(WatchGuide.muted)
            .multilineTextAlignment(.center)
    }
}

/// Signs out. The screen shows `message`, why it didn't work.
struct AuthSignOutButton: View {
    let identifier: String
    var isDisabled = false
    @Binding var isSigningOut: Bool
    @Binding var message: String?

    @EnvironmentObject private var sessionManager: SessionManager

    var body: some View {
        Button(action: signOut) {
            HStack(spacing: 8) {
                if isSigningOut { ProgressView().controlSize(.small) }
                Text(verbatim: "Sign out")
            }
        }
        .buttonStyle(AuthLinkButtonStyle())
        .disabled(isSigningOut || isDisabled)
        .accessibilityIdentifier(identifier)
    }

    private func signOut() {
        isSigningOut = true
        message = nil
        Task {
            defer { isSigningOut = false }
            do {
                try await sessionManager.signOut()
            } catch {
                message = error.localizedDescription
            }
        }
    }
}

/// Email field shared by the forms: email keyboard, no capitals or autocorrect.
struct AuthEmailInput: View {
    @Binding var email: String
    var identifier = "auth-email"

    var body: some View {
        TextField("Email", text: $email, prompt: Text(verbatim: "name@example.com").foregroundStyle(WatchGuide.muted))
            .textContentType(.emailAddress)
            .keyboardType(.emailAddress)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .accessibilityIdentifier(identifier)
    }
}

/// Password field with a show/hide button. Nothing is trimmed.
struct AuthPasswordField<Focus: Hashable>: View {
    @Binding var password: String
    var label = "Password"
    /// Also names the show/hide button, with "-visibility" added.
    var identifier = "auth-password"
    let contentType: UITextContentType
    /// What the field is for once its text was shown, if that is something else.
    var contentTypeOnceShown: UITextContentType?
    var prompt: String = ""
    var hasError = false
    let returnKey: UIReturnKeyType
    let focus: FocusState<Focus?>.Binding
    let field: Focus
    var onPaste: () -> Void = {}
    let onSubmit: () -> Void

    @State private var isRevealed = false
    @State private var wasShown = false
    /// iOS 26 puts a cover over a password it filled in, which only a new field is without. The new
    /// one goes on top, and the first stays under it: iOS takes a field that goes for a finished
    /// form, and would ask about updating the password before the form is sent.
    @State private var isCovered = false

    var body: some View {
        AuthField(label: label, hasError: hasError) {
            ZStack {
                ForEach(0..<(isCovered ? 2 : 1), id: \.self) { layer in
                    let isTop = layer == (isCovered ? 1 : 0)
                    PasswordTextField(
                        text: $password, label: label, prompt: prompt, identifier: identifier,
                        contentType: wasShown && isTop ? contentTypeOnceShown ?? contentType : contentType,
                        isRevealed: isRevealed && isTop, returnKey: returnKey, onPaste: onPaste, onSubmit: onSubmit
                    )
                    .focused(focus, equals: field)
                    .disabled(!isTop)
                    .opacity(isTop ? 1 : 0)
                    .accessibilityHidden(!isTop)
                }
            }
        } accessory: {
            Button(action: toggle) {
                Image(systemName: isRevealed ? "eye.slash" : "eye")
                    .font(.body)
                    // Bigger than this it no longer fits its 44 pt button.
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .foregroundStyle(WatchGuide.muted)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: isRevealed ? "Hide password" : "Show password"))
            .accessibilityIdentifier("\(identifier)-visibility")
        }
    }

    private func toggle() {
        isRevealed.toggle()
        guard !password.isEmpty, !wasShown else { return }
        wasShown = true
        // iOS 27 has no cover.
        if #unavailable(iOS 27), contentType == .newPassword {
            let wasFocused = focus.wrappedValue == field
            isCovered = true
            if wasFocused { focus.wrappedValue = field }
        }
    }
}

/// A field for a password the person makes up. The keyboard opens as usual: iOS's own "Use Strong
/// Password?" panel, which takes the keyboard's place, only opens with the button under the field.
struct AuthNewPasswordField<Focus: Hashable>: View {
    @Binding var password: String
    var label = "Password"
    var identifier = "auth-password"
    var returnKey = UIReturnKeyType.next
    /// What the field is for while no suggestion is asked for.
    var restingContentType = UITextContentType.password
    /// What is wrong with the password, once errors show.
    let problem: String?
    let focus: FocusState<Focus?>.Binding
    let field: Focus
    /// Called with a password that iOS filled in, which nobody has typed and could repeat.
    var onSuggested: (String) -> Void = { _ in }
    let onSubmit: () -> Void

    /// The panel belongs to a field for new passwords, so this is one only while it is asked for.
    @State private var isSuggesting = false
    /// Whether the password was typed or pasted after all. iOS takes what is in a field for new
    /// passwords for its own suggestion, and can show it on coming back to the field, even when
    /// it's hidden. So the field stops being one then, and also once its text was shown.
    @State private var isTyped = false
    /// iOS only opens the panel for a field that is new, so the field is replaced then.
    /// Never with text in it: iOS would take that for a finished form, and offer to save it.
    @State private var fieldID = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            AuthPasswordField(
                password: $password, label: label, identifier: identifier,
                contentType: isSuggesting && !isTyped ? .newPassword : restingContentType,
                contentTypeOnceShown: restingContentType,
                prompt: "At least \(SignUpRules.minPasswordLength) characters", hasError: problem != nil,
                returnKey: returnKey, focus: focus, field: field,
                onPaste: { isTyped = true }, onSubmit: onSubmit
            )
            .id(fieldID)
            if let problem {
                AuthMessage(text: problem)
                    .accessibilityIdentifier("\(identifier)-error")
            }
            // One slot, so that the screen doesn't move with the first letter.
            Group {
                if password.isEmpty {
                    Button("Suggest a strong password", action: suggest)
                        .buttonStyle(AuthTextButtonStyle())
                        .accessibilityIdentifier("\(identifier)-suggest")
                } else if problem == nil {
                    PasswordStrengthLine(strength: SignUpRules.strength(password))
                }
            }
            .frame(minHeight: 44)
        }
        .onChange(of: focus.wrappedValue) { old, _ in
            if old == field, isSuggesting, password.isEmpty { replaceField(suggesting: false) }
        }
        .onChange(of: password) { old, new in
            guard isSuggesting else { return }
            if old.isEmpty, new.count > 1, !isTyped { onSuggested(new) } else { isTyped = true }
        }
    }

    private func replaceField(suggesting: Bool) {
        isSuggesting = suggesting
        isTyped = false
        fieldID += 1
    }

    /// Only offered while the field is empty.
    private func suggest() {
        focus.wrappedValue = nil
        Task {
            // The old field has to let go of the focus, and the new one has to be there to get it.
            try? await Task.sleep(for: .milliseconds(100))
            replaceField(suggesting: true)
            try? await Task.sleep(for: .milliseconds(100))
            focus.wrappedValue = field
        }
    }
}

extension View {
    /// Reads a new inline message aloud with VoiceOver; the text stays on screen.
    func announces(_ message: String?) -> some View {
        onChange(of: message) { _, newValue in
            guard let newValue else { return }
            AccessibilityNotification.Announcement(newValue).post()
        }
    }

    /// The same for a message that can come just as the focus moves, when the name of the next
    /// field would cut it off. One that is gone or replaced by then isn't read.
    func announcesOnceFocusMoved(_ message: String?) -> some View {
        task(id: message) {
            guard let message else { return }
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            AccessibilityNotification.Announcement.post(afterOthers: message)
        }
    }

    /// The keyboard can come after what it is for, and cover what was in view until then.
    func onKeyboardShown(perform action: @escaping () -> Void) -> some View {
        onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in action() }
    }

    /// Paper screen with a paper navigation bar.
    func authScreenBackground() -> some View {
        foregroundStyle(WatchGuide.ink)
            .background(WatchGuide.paper.ignoresSafeArea())
            .toolbarBackground(WatchGuide.paper, for: .navigationBar)
    }
}

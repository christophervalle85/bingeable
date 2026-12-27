import SwiftUI
import UIKit

/// A password that can be shown and hidden while it is typed. SwiftUI needs two fields for that,
/// a `SecureField` and a `TextField`, and iOS takes the one that goes for a finished form: it
/// closes the keyboard and offers to save the password. This is one field for both.
struct PasswordTextField: UIViewRepresentable {
    @Binding var text: String
    let label: String
    var prompt = ""
    let identifier: String
    /// iOS only opens its password panel for this when the field is new.
    let contentType: UITextContentType
    let isRevealed: Bool
    let returnKey: UIReturnKeyType
    /// Called before text is pasted, which otherwise looks the same as a password iOS fills in.
    var onPaste: () -> Void = {}
    /// Says where the focus goes next; the field keeps it otherwise.
    let onSubmit: () -> Void

    func makeUIView(context: Context) -> UITextField {
        let field = Field()
        field.coordinator = context.coordinator
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.textChanged), for: .editingChanged)
        field.isSecureTextEntry = !isRevealed
        field.textContentType = contentType
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.smartInsertDeleteType = .no
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.textColor = UIColor(WatchGuide.ink)
        field.tintColor = UIColor(WatchGuide.green)
        field.accessibilityLabel = label
        field.accessibilityIdentifier = identifier
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.isEnabled = context.environment.isEnabled
        if field.text != text, !coordinator.isRestoring { field.text = text }
        if field.returnKeyType != returnKey { field.returnKeyType = returnKey }
        field.attributedPlaceholder = NSAttributedString(
            string: prompt, attributes: [.foregroundColor: UIColor(WatchGuide.muted)]
        )
        // What moves the keyboard waits until SwiftUI is done updating: the page is laid out again
        // for it, and in the middle of an update of that page it never ends.
        if coordinator.needsChange(field) {
            DispatchQueue.main.async { [weak field] in
                if let field { coordinator.change(field) }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView field: UITextField, context: Context) -> CGSize? {
        // A prompt that is shrunk to fit makes the field shorter, until the first letter.
        let height = max(
            field.intrinsicContentSize.height,
            UIFont.preferredFont(forTextStyle: .body, compatibleWith: field.traitCollection).lineHeight.rounded(.up)
        )
        return CGSize(width: proposal.replacingUnspecifiedDimensions(by: CGSize(width: 200, height: height)).width, height: height)
    }

    private final class Field: UITextField {
        weak var coordinator: Coordinator?

        override func paste(_ sender: Any?) {
            coordinator?.parent.onPaste()
            super.paste(sender)
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: PasswordTextField
        var isEnabled = true
        private(set) var isRestoring = false

        init(parent: PasswordTextField) { self.parent = parent }

        @objc func textChanged(_ field: UITextField) {
            if !isRestoring { parent.text = field.text ?? "" }
        }

        func textFieldShouldReturn(_: UITextField) -> Bool {
            parent.onSubmit()
            return false
        }

        func needsChange(_ field: UITextField) -> Bool {
            field.isEnabled != isEnabled || field.isSecureTextEntry == parent.isRevealed
                || field.textContentType != parent.contentType
        }

        func change(_ field: UITextField) {
            if field.isEnabled != isEnabled { field.isEnabled = isEnabled }
            if field.textContentType != parent.contentType { field.textContentType = parent.contentType }
            guard field.isSecureTextEntry == parent.isRevealed else { return }
            field.isSecureTextEntry = !parent.isRevealed
            if field.isSecureTextEntry { keepText(in: field) }
        }

        /// A field that starts hiding its text while it is being typed clears it with the next
        /// letter, unless the text was put in after that.
        private func keepText(in field: UITextField) {
            guard field.isFirstResponder, let text = field.text, !text.isEmpty else { return }
            let cursor = field.selectedTextRange.map {
                field.offset(from: field.beginningOfDocument, to: $0.end)
            }
            isRestoring = true
            field.text = nil
            field.insertText(text)
            isRestoring = false
            if let cursor, let place = field.position(from: field.beginningOfDocument, offset: cursor) {
                field.selectedTextRange = field.textRange(from: place, to: place)
            }
        }
    }
}

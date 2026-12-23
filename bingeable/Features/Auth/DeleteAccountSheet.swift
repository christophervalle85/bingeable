import SwiftUI

extension View {
    /// The question asked before an account is deleted, the same wherever it is offered.
    /// `delete` runs once the sheet has closed, so the screen under it can show the progress.
    func accountDeletionConfirmation(isPresented: Binding<Bool>, delete: @escaping () -> Void) -> some View {
        modifier(AccountDeletionConfirmation(isPresented: isPresented, delete: delete))
    }
}

private struct AccountDeletionConfirmation: ViewModifier {
    @Binding var isPresented: Bool
    let delete: () -> Void

    @EnvironmentObject private var storage: LibraryStorage
    @EnvironmentObject private var sessionManager: SessionManager
    @State private var isConfirmed = false

    func body(content: Content) -> some View {
        content.onChange(of: isPresented) {
            // Each time it opens, the question needs its own answer.
            if isPresented { isConfirmed = false }
        }
        .sheet(isPresented: $isPresented) {
            guard isConfirmed else { return }
            isConfirmed = false
            delete()
        } content: {
            DeleteAccountSheet(effects: storage.deletionEffects) {
                if case let .signedIn(uid, _) = sessionManager.authState {
                    storage.confirmAccountDeletion(uid: uid)
                }
                isConfirmed = true
                isPresented = false
            } cancel: {
                isPresented = false
            }
        }
    }
}

/// Swiping the sheet down keeps the account, like its second button.
private struct DeleteAccountSheet: View {
    let effects: [LibraryStorage.DeletionEffect]
    let confirm: () -> Void
    let cancel: () -> Void

    var body: some View {
        PaperQuestionSheet(
            title: "Delete your account?",
            paragraphs: [
                "This is permanent and happens right away. Your profile, photo, username and saved shows will be deleted."
            ] + effects.map(\.explanation),
            identifier: "delete-account"
        ) {
            Button(role: .destructive, action: confirm) {
                Text(verbatim: "Delete account")
            }
            .buttonStyle(AuthPillButtonStyle(kind: .destructive))
            .accessibilityIdentifier("delete-account-confirm")
            Button(action: cancel) {
                Text(verbatim: "Keep my account")
            }
            .buttonStyle(AuthPillButtonStyle(kind: .secondary))
            .accessibilityIdentifier("delete-account-cancel")
        }
    }
}

extension LibraryStorage.DeletionEffect {
    var explanation: String {
        switch self {
        case .deletesUnopenedLibrary:
            "This also deletes an older library on this device that Bingeable couldn\u{2019}t open. It may include shows you saved before you had an account."
        case .waitsForSpace:
            "This device is too full to open the shows saved on it. Once it has space, your account\u{2019}s shows are deleted from it too."
        }
    }
}

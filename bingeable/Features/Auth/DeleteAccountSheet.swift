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
            DeleteAccountSheet {
                isConfirmed = true
                isPresented = false
            } cancel: {
                isPresented = false
            }
        }
    }
}

/// A paper sheet as tall as its text. Swiping it down keeps the account, like its second button.
private struct DeleteAccountSheet: View {
    let confirm: () -> Void
    let cancel: () -> Void

    @State private var height: CGFloat = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: "Delete your account?")
                    .font(.system(.title, design: .serif))
                    .tracking(-0.8)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("delete-account-title")
                Text(verbatim: "This is permanent and happens right away. Your profile, photo, username and saved shows will be deleted.")
                    .font(.body)
                    .foregroundStyle(WatchGuide.muted)
                    .padding(.top, 8)
                VStack(spacing: 12) {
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
                .padding(.top, 24)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 460, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 32)
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .foregroundStyle(WatchGuide.ink)
        .tint(WatchGuide.green)
        .preferredColorScheme(.light)
        .presentationBackground(WatchGuide.paper)
        .presentationDetents([height > 0 ? .height(height) : .medium])
        .presentationDragIndicator(.visible)
    }
}

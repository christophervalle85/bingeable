import SwiftUI

/// "Deletion didn't finish": all that is shown to an account whose deletion was started and may
/// have stopped halfway. Signing out keeps that on record, so signing in again leads back here.
struct UnfinishedDeletionView: View {
    let email: String?

    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var appContainer: AppContainer
    @ScaledMetric(relativeTo: .title2) private var stampSize = 34.0
    @State private var deletion = AccountDeletionModel()
    @State private var isSigningOut = false

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    StampMark()
                        .frame(width: stampSize, height: stampSize)
                        .accessibilityHidden(true)
                        .padding(.bottom, 28)
                    AuthHeader(
                        title: "Deletion didn\u{2019}t finish",
                        subtitle: "Some of your data may already be gone. Try again to finish deleting your account.",
                        identifier: "unfinished-deletion-title"
                    )
                    if let message = deletion.message {
                        AuthMessage(text: message)
                            .accessibilityIdentifier("unfinished-deletion-error")
                            .padding(.top, 20)
                    }
                    Spacer(minLength: 32)
                    tryAgain
                    AuthSignOutArea(
                        email: email, identifier: "unfinished-deletion-sign-out",
                        isDisabled: deletion.isDeleting, isSigningOut: $isSigningOut
                    )
                    .padding(.top, 20)
                }
                .frame(maxWidth: 460, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.top, 24)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .authScreenBackground()
        .tint(WatchGuide.ink)
        .preferredColorScheme(.light)
        .accessibilityIdentifier("unfinished-deletion")
    }

    private var tryAgain: some View {
        VStack(spacing: 10) {
            Button {
                Task { await deletion.delete(using: appContainer.accountDeletionClient, session: sessionManager) }
            } label: {
                HStack(spacing: 10) {
                    if deletion.isDeleting { ProgressView().tint(WatchGuide.paper) }
                    Text(verbatim: deletion.isDeleting ? AccountDeletionModel.progressText : "Try again")
                }
            }
            .buttonStyle(AuthPillButtonStyle(kind: .primary, isBusy: deletion.isDeleting))
            .disabled(deletion.isDeleting || isSigningOut)
            .accessibilityIdentifier("unfinished-deletion-retry")
            if deletion.isTakingLong {
                Text(verbatim: AccountDeletionModel.longWaitText)
                    .font(.footnote)
                    .foregroundStyle(WatchGuide.muted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("unfinished-deletion-wait")
            }
        }
    }
}

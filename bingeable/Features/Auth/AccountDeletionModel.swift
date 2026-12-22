import Accessibility
import Observation
import SwiftUI

/// Deletes the signed-in account for the screen that offers it: whether it is running, what went
/// wrong, and what VoiceOver hears. The screen stays up until `delete` returns.
@MainActor
@Observable
final class AccountDeletionModel {
    static let progressText = "Deleting your account\u{2026}"
    static let longWaitText = "This can take a minute or two."
    /// How long the deletion runs before the screen says that it can take a while.
    static let longWait: Duration = .seconds(5)

    private(set) var isDeleting = false
    private(set) var isTakingLong = false
    /// Why the last attempt failed. Nil while one is running.
    private(set) var message: String?

    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private let announce: @MainActor (String) -> Void

    init(
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        announce: @escaping @MainActor (String) -> Void = { AccessibilityNotification.Announcement.post(important: $0) }
    ) {
        self.sleep = sleep
        self.announce = announce
    }

    func delete(using service: any AccountDeleting, session: SessionManager) async {
        guard !isDeleting else { return }
        message = nil
        isDeleting = true
        announce(Self.progressText)
        let longWait = Task { [weak self, sleep] in
            try? await sleep(Self.longWait)
            guard !Task.isCancelled, let self else { return }
            isTakingLong = true
            announce(Self.longWaitText)
        }
        defer {
            longWait.cancel()
            isTakingLong = false
            isDeleting = false
        }

        do {
            try await session.deleteAccount(using: service)
        } catch {
            // The session ended meanwhile, so the welcome screen has replaced this one.
            guard case .signedIn = session.authState else { return }
            let text = Self.message(
                for: error as? AccountDeletionError ?? .unconfirmed,
                mayHaveRunBefore: session.accountDeletion != .none
            )
            message = text
            announce(text)
        }
    }

    /// Says that the account wasn't deleted only when that is known. If an earlier attempt, here or
    /// on another device, may have got through, the account can be gone although this one did
    /// nothing, so only the reason is given.
    static func message(for error: AccountDeletionError, mayHaveRunBefore: Bool) -> String {
        let reason = error.localizedDescription
        guard error.nothingWasDeleted, !mayHaveRunBefore else { return reason }
        if error == .offline { return "You\u{2019}re offline. Your account wasn\u{2019}t deleted." }
        return "Your account wasn\u{2019}t deleted. \(reason)"
    }
}

extension AccessibilityNotification.Announcement {
    /// Posts text that VoiceOver finishes even if the screen changes meanwhile, as it does when
    /// an alert closes or another screen takes over.
    static func post(important text: String) {
        var announcement = AttributedString(text)
        announcement.accessibilitySpeechAnnouncementPriority = .high
        Self(announcement).post()
    }
}

extension View {
    /// The question asked before an account is deleted, the same wherever it is offered.
    func accountDeletionConfirmation(isPresented: Binding<Bool>, delete: @escaping () -> Void) -> some View {
        alert(Text(verbatim: "Delete your account?"), isPresented: isPresented) {
            Button("Close", role: .cancel) {}
            Button("Delete anyway", role: .destructive, action: delete)
        } message: {
            Text(verbatim: "This is permanent and happens right away. Your profile, photo, username and saved shows will be deleted.")
        }
    }
}

/// "Deleting your account…" with a spinner, in place of the control that started it.
struct AccountDeletionProgress: View {
    let isTakingLong: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            // As tall as a line of the text, so the spinner is centered on the first one.
            ZStack {
                Text(verbatim: " ").font(.body.weight(.semibold))
                ProgressView().controlSize(.small)
            }
            // The icon column of a Settings row.
            .frame(minWidth: 26)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: AccountDeletionModel.progressText)
                    .font(.body.weight(.semibold))
                if isTakingLong {
                    Text(verbatim: AccountDeletionModel.longWaitText)
                        .font(.footnote)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(WatchGuide.ink)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: isTakingLong
            ? "\(AccountDeletionModel.progressText) \(AccountDeletionModel.longWaitText)"
            : AccountDeletionModel.progressText))
        .accessibilityIdentifier("account-deletion-progress")
    }
}

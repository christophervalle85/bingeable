import SwiftUI

/// What is asked before a choice that costs something.
enum StorageQuestion: Equatable, Identifiable {
    case startFresh(newerShows: Int, isKept: Bool, deletesLibrary: Bool)
    /// The device can't save new shows either.
    case notKept

    var id: String { title }

    var title: String {
        switch self {
        case .startFresh(0, _, _): "Start with an empty library?"
        case .startFresh: "Stop trying to open your earlier shows?"
        case .notKept: "Shows you save won\u{2019}t be kept"
        }
    }

    var text: String {
        switch self {
        case let .startFresh(newerShows, isKept, deletesLibrary):
            [
                deletesLibrary
                    ? "Your earlier shows will be deleted, because they\u{2019}re in the same file as an account that was deleted."
                    : "Your earlier shows won\u{2019}t be deleted from this device, but Bingeable won\u{2019}t show them again.",
                StorageProblemText.whatStays(newerShows: newerShows, isKept: isKept),
                "You can\u{2019}t undo this."
            ].compactMap(\.self).joined(separator: " ")
        case .notKept:
            "Bingeable can\u{2019}t save to this device right now. You can look around, but anything you save will be gone when Bingeable closes."
        }
    }

    var confirm: String {
        switch self {
        case .startFresh: "Start fresh"
        case .notKept: "Continue anyway"
        }
    }
}

extension View {
    /// Asks `question` in a sheet. `answer` runs once the sheet has closed, and only on a yes.
    func storageQuestion(
        _ question: Binding<StorageQuestion?>, answer: @escaping (StorageQuestion) -> Void
    ) -> some View {
        modifier(StorageQuestionPresenter(question: question, answer: answer))
    }
}

private struct StorageQuestionPresenter: ViewModifier {
    @Binding var question: StorageQuestion?
    let answer: (StorageQuestion) -> Void

    @State private var confirmed: StorageQuestion?

    func body(content: Content) -> some View {
        content.sheet(item: $question) {
            guard let confirmed else { return }
            self.confirmed = nil
            answer(confirmed)
        } content: { question in
            PaperQuestionSheet(title: question.title, paragraphs: [question.text], identifier: "storage-question") {
                Button(role: question == .notKept ? nil : .destructive) {
                    confirmed = question
                    self.question = nil
                } label: {
                    Text(verbatim: question.confirm)
                }
                .buttonStyle(AuthPillButtonStyle(kind: question == .notKept ? .primary : .destructive))
                .accessibilityIdentifier("storage-question-confirm")
                Button {
                    self.question = nil
                } label: {
                    Text(verbatim: "Go back")
                }
                .buttonStyle(AuthPillButtonStyle(kind: .secondary))
                .accessibilityIdentifier("storage-question-cancel")
            }
        }
    }
}

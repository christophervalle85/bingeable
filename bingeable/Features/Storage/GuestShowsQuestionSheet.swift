import SwiftUI
import UIKit

/// What the signed-in account is asked about the shows saved before it signed in.
enum GuestShowsQuestion: Equatable {
    case add(count: Int, deviceName: String)
    case delete(count: Int, deviceName: String)

    var title: String {
        switch self {
        case let .add(count, _): "Add your current \(count == 1 ? "show" : "shows") to your account?"
        case let .delete(count, deviceName): "Delete \(Self.shows(count)) from this \(deviceName)?"
        }
    }

    var text: String {
        switch self {
        case let .add(count, deviceName):
            "You saved \(Self.shows(count)) on this \(deviceName) before you signed in."
        case .delete(1, let deviceName):
            "It was saved here without an account, and it won\u{2019}t be in yours. If it\u{2019}s already in your account, it stays there. If this is someone else\u{2019}s \(deviceName), it may be that person\u{2019}s show. You can\u{2019}t undo this."
        case let .delete(_, deviceName):
            "They were saved here without an account, and they won\u{2019}t be in yours. Any that are already in your account stay there. If this is someone else\u{2019}s \(deviceName), they may be that person\u{2019}s shows. You can\u{2019}t undo this."
        }
    }

    var confirm: String {
        switch self {
        case let .add(count, _): "Add \(Self.shows(count))"
        case let .delete(count, _): "Delete \(Self.shows(count))"
        }
    }

    var other: String {
        switch self {
        case .add: "Start fresh"
        case .delete: "Go back"
        }
    }

    private static func shows(_ count: Int) -> String {
        count == 1 ? "1 show" : "\(count) shows"
    }

    /// Whether the app is where the question may come up. `LibraryStore` checks the rest: whose
    /// shows they are, and that the account's own were read.
    static func canBeAsked(
        on screen: LaunchGateView.Screen, for state: SessionManager.AuthState,
        deletion: SessionManager.AccountDeletionState, place: LibraryStorage.Place?, problem: LibraryStorage.Problem?
    ) -> Bool {
        guard case .signedIn = state else { return false }
        return screen == .app && deletion == .none && place == .library && problem == nil
    }
}

extension View {
    /// Asks what to do with a guest's shows, once per sign-in, while `isAllowed`. It waits while
    /// `isNoticeShown`, while `isPageOpen` says that a page is open that mustn't be interrupted, or
    /// while anything else is on top of the screen. `didAdd` runs once they were added.
    func guestShowsQuestion(
        isAllowed: Bool, isNoticeShown: Bool, isPageOpen: @escaping () -> Bool, didAdd: @escaping () -> Void
    ) -> some View {
        modifier(GuestShowsQuestionPresenter(
            isAllowed: isAllowed, isNoticeShown: isNoticeShown, isPageOpen: isPageOpen, didAdd: didAdd
        ))
    }
}

private struct GuestShowsQuestionPresenter: ViewModifier {
    let isAllowed: Bool
    let isNoticeShown: Bool
    let isPageOpen: () -> Bool
    let didAdd: () -> Void

    private enum Answer {
        case add(LibraryStore.GuestShows), delete(LibraryStore.GuestShows)
    }

    private struct Situation: Equatable {
        let isAllowed: Bool
        let isNoticeShown: Bool
        let scopeID: String
        let wasAsked: Bool
    }

    @EnvironmentObject private var libraryStore: LibraryStore
    @State private var shows: LibraryStore.GuestShows?
    @State private var answer: Answer?

    func body(content: Content) -> some View {
        let situation = Situation(
            isAllowed: isAllowed && libraryStore.canClearGuestShows, isNoticeShown: isNoticeShown,
            scopeID: libraryStore.activeScopeID, wasAsked: libraryStore.hasAskedAboutGuestShows
        )
        content
            .task(id: situation) {
                if let shows, !situation.isAllowed || shows.accountScopeID != situation.scopeID {
                    self.shows = nil
                    answer = nil
                    libraryStore.guestShowsQuestionWasWithdrawn()
                }
                guard situation.isAllowed, !isNoticeShown else { return }
                // Again until the question is on screen, in case something else opened at that moment.
                var wasPageOpen = false
                while let shows = libraryStore.guestShowsToAskAbout() {
                    let isPageOpen = isPageOpen()
                    // It would be lost, because a second sheet can't open over one, or would take the
                    // keyboard away from someone who is typing.
                    let isCovered = PresentedScreens.count > 0 || PresentedScreens.isTyping || isPageOpen
                    // Nor while the page slides away.
                    if !isCovered, !wasPageOpen { self.shows = shows }
                    wasPageOpen = isPageOpen
                    guard (try? await Task.sleep(for: .seconds(1))) != nil else { return }
                }
            }
            .sheet(item: $shows) {
                guard let answer else { return }
                self.answer = nil
                switch answer {
                case let .add(shows): if libraryStore.addGuestShows(shows) { didAdd() }
                case let .delete(shows): libraryStore.deleteGuestShows(shows)
                }
            } content: { shows in
                GuestShowsQuestionSheet(count: shows.count) { isAdding in
                    answer = isAdding ? .add(shows) : .delete(shows)
                    self.shows = nil
                }
                .onAppear { libraryStore.guestShowsQuestionWasShown() }
            }
    }
}

/// Both questions in one sheet, so that "Go back" returns to the first.
private struct GuestShowsQuestionSheet: View {
    let count: Int
    /// True to add the shows, false to delete them.
    let answer: (Bool) -> Void

    @State private var isDeleting = false

    var body: some View {
        let deviceName = UIDevice.current.model
        let question: GuestShowsQuestion = isDeleting
            ? .delete(count: count, deviceName: deviceName) : .add(count: count, deviceName: deviceName)
        PaperQuestionSheet(title: question.title, paragraphs: [question.text], identifier: "guest-shows-question") {
            VStack(spacing: 12) {
                Button(role: isDeleting ? .destructive : nil) {
                    answer(!isDeleting)
                } label: {
                    Text(verbatim: question.confirm)
                }
                .buttonStyle(AuthPillButtonStyle(kind: isDeleting ? .destructive : .primary))
                .accessibilityIdentifier("guest-shows-question-confirm")
                Button {
                    isDeleting.toggle()
                } label: {
                    Text(verbatim: question.other)
                }
                .buttonStyle(AuthPillButtonStyle(kind: .secondary))
                .accessibilityIdentifier("guest-shows-question-other")
            }
            // Each question has buttons of its own. Otherwise the one that was tapped slides over the
            // other to its new place as it is let go.
            .id(isDeleting)
            .transition(.identity)
        }
    }
}

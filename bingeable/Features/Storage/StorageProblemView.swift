import SwiftUI
import UIKit

/// "Your saved shows couldn't be opened": what is shown instead of the app when the library won't
/// open and the person hasn't yet said how to go on, and from the Library's "See your choices"
/// once they have.
struct StorageProblemView: View {
    /// Set when it was opened from the Library, which it then leads back to.
    var backToLibrary: (() -> Void)?

    @EnvironmentObject private var storage: LibraryStorage
    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var libraryStore: LibraryStore
    @ScaledMetric(relativeTo: .title2) private var stampSize = 34.0
    @State private var isTrying = false
    @State private var message: String?
    @State private var question: StorageQuestion?

    private static let messageID = "message"
    static let stillClosed = "Still couldn\u{2019}t open them. Nothing has changed."
    static let freshStartFailed = "Couldn\u{2019}t start fresh, so nothing has changed. Restart your device, then tap Start fresh again."

    var body: some View {
        let text = StorageProblemText(
            isFull: storage.problem == .full, authState: sessionManager.authState,
            deviceName: UIDevice.current.model,
            newerShows: backToLibrary == nil ? nil : libraryStore.items.count, isKept: storage.place != .memory,
            startingFreshDeletesLibrary: storage.startingFreshDeletesLibrary
        )
        GeometryReader { proxy in
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        StampMark()
                            .frame(width: stampSize, height: stampSize)
                            .accessibilityHidden(true)
                            .padding(.bottom, 28)
                        AuthHeader(title: text.title, subtitle: text.subtitle, identifier: "storage-title")
                        if let accountHint = text.accountHint {
                            Text(verbatim: accountHint)
                                .font(.subheadline)
                                .foregroundStyle(WatchGuide.muted)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("storage-account-hint")
                                .padding(.top, 12)
                        }
                        if let message {
                            AuthMessage(text: message)
                                .accessibilityIdentifier("storage-error")
                                .id(Self.messageID)
                                .padding(.top, 20)
                        }
                        Spacer(minLength: 32)
                        choices(text)
                    }
                    .frame(maxWidth: 460, alignment: .leading)
                    .padding(.horizontal, 24)
                    .padding(.top, 24)
                    .padding(.bottom, 16)
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: message) {
                    // With large text the buttons are far below it.
                    if message != nil { scroll.scrollTo(Self.messageID, anchor: .center) }
                }
            }
        }
        .authScreenBackground()
        .tint(WatchGuide.ink)
        .preferredColorScheme(.light)
        .announces(message)
        .storageQuestion($question, answer: goOn)
    }

    private func choices(_ text: StorageProblemText) -> some View {
        VStack(spacing: 18) {
            Button(action: tryAgain) {
                HStack(spacing: 10) {
                    if isTrying { ProgressView().tint(WatchGuide.paper).accessibilityHidden(true) }
                    Text(verbatim: isTrying ? "Trying again\u{2026}" : "Try again")
                }
            }
            .buttonStyle(AuthPillButtonStyle(kind: .primary, isBusy: isTrying))
            .accessibilityIdentifier("storage-retry")

            VStack(spacing: 7) {
                Button {
                    goOnWithoutLibrary()
                } label: {
                    Text(verbatim: text.goOn)
                }
                .buttonStyle(AuthPillButtonStyle(kind: .secondary))
                .accessibilityIdentifier("storage-continue")
                if let note = text.goOnNote { self.note(note) }
            }

            if let freshNote = text.startFreshNote {
                VStack(spacing: 0) {
                    Button {
                        question = .startFresh(
                            newerShows: text.newerShows ?? 0, isKept: storage.place != .memory,
                            deletesLibrary: storage.startingFreshDeletesLibrary
                        )
                    } label: {
                        Text(verbatim: "Start fresh")
                    }
                    .buttonStyle(AuthLinkButtonStyle())
                    .accessibilityIdentifier("storage-start-fresh")
                    note(freshNote)
                }
            }
            if case let .signedIn(_, email?) = sessionManager.authState {
                AuthSignedInAs(email: email)
            }
        }
        .frame(maxWidth: .infinity)
        .disabled(isTrying)
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.footnote)
            .foregroundStyle(WatchGuide.muted)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 8)
    }

    private func tryAgain() {
        isTrying = true
        message = nil
        Task {
            // Opening takes no time to speak of. Without a pause, a second failure would look as
            // if the button did nothing.
            try? await Task.sleep(for: .milliseconds(700))
            if !storage.tryAgain() { message = Self.stillClosed }
            isTrying = false
        }
    }

    private func goOnWithoutLibrary() {
        message = nil
        if let backToLibrary { return backToLibrary() }
        if case .signedIn = sessionManager.authState {
            if !storage.loadFromAccount() { message = Self.stillClosed }
        } else if storage.problem == .full {
            if !storage.continueInMemory() { message = Self.stillClosed }
        } else if !storage.continueWithoutLibrary() {
            question = .notKept
        }
    }

    private func goOn(_ question: StorageQuestion) {
        message = nil
        switch question {
        case .notKept:
            if !storage.continueInMemory() { message = Self.stillClosed }
        case .startFresh:
            if !storage.startFresh() { message = Self.freshStartFailed }
        }
    }
}

/// The words on the screen for each situation.
struct StorageProblemText: Equatable {
    let title: String
    let subtitle: String
    let accountHint: String?
    let goOn: String
    let goOnNote: String?
    /// Nil where starting fresh isn't offered.
    let startFreshNote: String?
    /// How many shows were saved since. Nil until the person has gone on without the library.
    let newerShows: Int?

    init(
        isFull: Bool, authState: SessionManager.AuthState, deviceName: String,
        newerShows: Int? = nil, isKept: Bool = true, startingFreshDeletesLibrary: Bool = false
    ) {
        self.newerShows = newerShows
        let isSignedIn = if case .signedIn = authState { true } else { false }

        if isFull {
            title = "Your \(deviceName) is too full to open your saved shows"
            subtitle = "Nothing has been deleted. To free up space, open Settings, then General, then \(deviceName) Storage. Bingeable tries again when you come back."
        } else if let newerShows {
            title = "Your earlier shows still couldn\u{2019}t be opened"
            subtitle = Self.subtitle(newerShows: newerShows, isKept: isKept)
        } else {
            title = "Your saved shows couldn\u{2019}t be opened"
            subtitle = isSignedIn
                ? "Nothing has been deleted, and your shows are also saved in your account."
                : "Nothing has been deleted. They\u{2019}re still on this device, but Bingeable can\u{2019}t read them right now."
        }
        accountHint = authState == .signedOut ? "If you have an account, sign in next to get its shows back." : nil

        if newerShows != nil {
            goOn = "Back to my library"
            goOnNote = nil
        } else if isSignedIn {
            goOn = "Load from my account"
            goOnNote = "Needs an internet connection. Changes you made while offline may be missing."
        } else if isFull {
            // Signed out, the welcome screen comes next.
            goOn = authState == .signedOut ? "Continue" : "Just look around"
            goOnNote = "Shows you save now won\u{2019}t be kept."
        } else {
            goOn = "Continue for now"
            goOnNote = "Use Bingeable without these shows for now. If they open later, anything new you\u{2019}ve saved joins them."
        }

        startFreshNote = if isFull || isSignedIn {
            nil
        } else {
            (startingFreshDeletesLibrary ? "Deletes your earlier shows. " : "Stops trying to open your earlier shows. ")
                + (Self.whatStays(newerShows: newerShows ?? 0, isKept: isKept) ?? "Your library starts empty.")
        }
    }

    /// What starting fresh does with the shows saved since. While they aren't being kept, that
    /// depends on whether a new library can be made. Nil if there are none.
    static func whatStays(newerShows: Int, isKept: Bool) -> String? {
        switch (newerShows, isKept) {
        case (0, _): nil
        case (1, true): "You keep the newer one."
        case (1, false): "If a new library can be made, you keep the newer one."
        case (_, true): "You keep the \(newerShows) newer ones."
        case (_, false): "If a new library can be made, you keep the \(newerShows) newer ones."
        }
    }

    private static func subtitle(newerShows: Int, isKept: Bool) -> String {
        let start = "Nothing has been deleted."
        guard newerShows > 0 else { return start }
        guard isKept else {
            return "\(start) Shows you\u{2019}ve saved since then will be gone when Bingeable closes."
        }
        return newerShows == 1
            ? "\(start) The show you\u{2019}ve saved since then is safe too."
            : "\(start) The \(newerShows) shows you\u{2019}ve saved since then are safe too."
    }
}

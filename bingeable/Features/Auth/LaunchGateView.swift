import Combine
import SwiftUI

struct LaunchGateView: View {
    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var usernameGate: AccountUsernameGate
    @EnvironmentObject private var storage: LibraryStorage
    @EnvironmentObject private var libraryStore: LibraryStore
    @EnvironmentObject private var seasonAlerts: SeasonAlerts
    @StateObject private var router = AuthRouter()
    @State private var notices = AppNotices()
    @State private var guestShowsAdded = 0
    @State private var isEmailPageOpen = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let screen = Self.screen(
            for: sessionManager.authState, gate: usernameGate.status,
            isSettingUpProfile: usernameGate.isSettingUpProfile, deletion: sessionManager.accountDeletion
        )
        Group {
            switch screen {
            case .app:
                MainTabView(guestShowsAdded: guestShowsAdded, isEmailPageOpen: $isEmailPageOpen)
            case .auth:
                AuthEntryView()
            case let .accountCheck(email):
                AccountCheckView(email: email)
            case let .unfinishedDeletion(email):
                UnfinishedDeletionView(email: email)
            case let .chooseUsername(uid, email), let .setUpProfile(uid, email):
                // One view for both, so that going back keeps what was typed.
                SignUpGateScreen(uid: uid, email: email)
                    .id(uid)
            }
        }
        .environmentObject(router)
        .environment(notices)
        .overlay(alignment: .top) {
            let deleteAgain = sessionManager.showsIncompleteDeletionNotice ? screen.deleteAgain : nil
            let recovery = sessionManager.authState == .guestLocal ? storage.recovery : nil
            let failedChange = screen == .app ? libraryStore.failedChange : nil
            let showsAccountDeleted = screen == .auth && sessionManager.showsAccountDeletedNotice
            let notice = screen == .app ? notices.current : nil
            ZStack {
                // These two first, because they answer what the person has just done.
                if let failedChange {
                    DropInNotice(
                        text: failedChange.message(deviceName: UIDevice.current.model), identifier: "change-not-saved",
                        dismiss: libraryStore.dismissFailedChange
                    )
                    // Each failure is its own message, also right after the same one.
                    .id(failedChange.id)
                    .transition(.dropIn(reduceMotion: reduceMotion))
                } else if let notice {
                    // The bookmark on the screen says the same, so it can also leave by itself with VoiceOver.
                    DropInNotice(text: notice.text, identifier: "app-notice", isImportant: false, dismiss: notices.dismiss)
                        .id(notice.id)
                        .transition(.dropIn(reduceMotion: reduceMotion))
                } else if let deleteAgain {
                    IncompleteDeletionBanner(deleteAgain: deleteAgain) {
                        sessionManager.dismissIncompleteDeletionNotice()
                    }
                    .transition(.dropIn(reduceMotion: reduceMotion))
                } else if let recovery {
                    DropInNotice(text: recovery.message, identifier: "earlier-shows-back", dismiss: storage.dismissRecovery)
                        .transition(.dropIn(reduceMotion: reduceMotion))
                } else if showsAccountDeleted {
                    DropInNotice(
                        text: "This account was deleted.", identifier: "auth-account-deleted",
                        dismiss: sessionManager.dismissAccountDeletedNotice
                    )
                    .transition(.dropIn(reduceMotion: reduceMotion))
                }
            }
            .animation(.easeOut(duration: 0.25), value: deleteAgain != nil || recovery != nil || showsAccountDeleted)
            // A second failure drops in again, or the tap would seem to have done nothing.
            .animation(.easeOut(duration: 0.25), value: failedChange?.id)
            .animation(.easeOut(duration: 0.25), value: notice?.id)
        }
        // What it says is out of date after a later change that failed, and in another library.
        .onChange(of: libraryStore.failedChange?.id) { _, id in if id != nil { notices.dismiss() } }
        .onChange(of: libraryStore.activeScopeID) { notices.dismiss() }
        .onChange(of: screen == .app, initial: true) { _, isInApp in seasonAlerts.isInAppDidChange(isInApp) }
        // This view is only shown with storage open, unless a deletion is unfinished.
        .task(id: storage.place != nil) {
            if storage.place != nil { await seasonAlerts.askIfNeverAnswered() }
        }
        // Here, not on Sign in, which is gone as soon as a sign-in works, the reset's own or another.
        .onChange(of: screen == .auth) { _, isInAuth in
            if !isInAuth { router.endPasswordReset() }
        }
        .guestShowsQuestion(
            isAllowed: GuestShowsQuestion.canBeAsked(
                on: screen, for: sessionManager.authState, deletion: sessionManager.accountDeletion,
                place: storage.place, problem: storage.problem
            ),
            isNoticeShown: libraryStore.failedChange != nil || sessionManager.showsIncompleteDeletionNotice,
            isPageOpen: { isEmailPageOpen },
            didAdd: { guestShowsAdded += 1 }
        )
    }

    enum Screen: Equatable {
        case app
        case auth
        case accountCheck(email: String?)
        case chooseUsername(uid: String, email: String?)
        case setUpProfile(uid: String, email: String?)
        /// "Deletion didn't finish", with Try again and Sign out.
        case unfinishedDeletion(email: String?)

        /// What the message about an unfinished deletion points to here. Nil where it isn't shown,
        /// such as while the app is still finding out what the account has left.
        var deleteAgain: IncompleteDeletionBanner.DeleteAgain? {
            switch self {
            case .app: .inSettings
            case .chooseUsername: .below
            case .auth, .accountCheck, .setUpProfile, .unfinishedDeletion: nil
            }
        }
    }

    /// A signed-in account can't reach the app until it has a username. Once it has picked one, it
    /// is offered the rest of its profile, and both are saved together. An account being deleted
    /// is never asked for one, nor is one that may have been deleted on another device.
    static func screen(
        for state: SessionManager.AuthState, gate: AccountUsernameGate.Status,
        isSettingUpProfile: Bool = false,
        deletion: SessionManager.AccountDeletionState = .none
    ) -> Screen {
        switch state {
        case .signedOut:
            return .auth
        case .guestLocal:
            return .app
        case let .signedIn(_, email) where deletion == .unfinished:
            return .unfinishedDeletion(email: email)
        case let .signedIn(uid, email):
            switch gate {
            case .satisfied where isSettingUpProfile: return .setUpProfile(uid: uid, email: email)
            case .notRequired, .satisfied: return .app
            case .checking: return .accountCheck(email: email)
            case .required where deletion == .checking: return .accountCheck(email: email)
            case .required where isSettingUpProfile: return .setUpProfile(uid: uid, email: email)
            case .required: return .chooseUsername(uid: uid, email: email)
            }
        }
    }
}

/// Builds the model for sign-up from the app's services.
private struct SignUpGateScreen: View {
    let uid: String
    let email: String?

    @EnvironmentObject private var appContainer: AppContainer
    @EnvironmentObject private var profileSettingsStore: ProfileSettingsStore

    var body: some View {
        let gate = appContainer.usernameGate
        let username = ChooseUsernameModel(
            uid: uid,
            scope: .signedIn(uid),
            service: appContainer.usernameService,
            store: profileSettingsStore,
            gate: gate
        )
        SignUpFlowView(model: SignUpModel(username: username, store: profileSettingsStore, gate: gate), email: email)
    }
}

/// "Choose your username" with "Set up your profile" on top of it, so Back works as on Sign in.
private struct SignUpFlowView: View {
    @State private var model: SignUpModel
    let email: String?

    @EnvironmentObject private var usernameGate: AccountUsernameGate
    @State private var isProfileOnScreen = false

    init(model: SignUpModel, email: String?) {
        _model = State(initialValue: model)
        self.email = email
    }

    var body: some View {
        NavigationStack {
            ChooseUsernameView(
                model: model.username, email: email, isCovered: isProfileOnScreen, next: model.continueToProfile
            )
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(isPresented: isSettingUpProfile) {
                if let profile = model.profile {
                    SetUpProfileView(signUp: model, model: profile)
                        .onAppear { isProfileOnScreen = true }
                        .onDisappear { isProfileOnScreen = false }
                }
            }
        }
        .tint(WatchGuide.green)
        .preferredColorScheme(.light)
        .onAppear { model.start() }
        .onChange(of: usernameGate.status) { model.accountChanged() }
    }

    private var isSettingUpProfile: Binding<Bool> {
        Binding {
            usernameGate.isSettingUpProfile && model.profile != nil
        } set: { isPresented in
            if !isPresented { model.goBack() }
        }
    }
}

enum AuthRoute: Hashable {
    case signIn
    case signUp
}

/// Which auth screen to open when leaving guest mode from the You tab, and the password reset
/// opened from Sign in.
@MainActor
final class AuthRouter: ObservableObject {
    /// Read once by the welcome screen, then cleared.
    var pendingRoute: AuthRoute?
    @Published var passwordReset: PasswordResetModel?

    /// A new password already on its way is still saved.
    func endPasswordReset() {
        guard let reset = passwordReset else { return }
        passwordReset = nil
        // A finished reset has nothing left to call off, and its page is still leaving.
        if reset.outcome == nil { reset.close() } else { reset.closeOnceOffScreen() }
    }
}

/// The welcome screen: what the app does, then create an account, sign in, or go on as a guest.
private struct AuthEntryView: View {
    @EnvironmentObject private var router: AuthRouter
    @EnvironmentObject private var appContainer: AppContainer
    @State private var path: [AuthRoute] = []

    var body: some View {
        NavigationStack(path: $path) {
            WelcomeView(path: $path)
                .navigationDestination(for: AuthRoute.self) { route in
                    switch route {
                    case .signIn:
                        SignInView { path = [.signUp] }
                    case .signUp:
                        SignUpView(domains: appContainer.emailDomainChecker) { path = [.signIn] }
                    }
                }
        }
        .tint(WatchGuide.green)
        .preferredColorScheme(.light)
        // The Back button's menu can skip Sign in.
        .onChange(of: path) { if !path.contains(.signIn) { router.endPasswordReset() } }
        .onAppear {
            // Opened from the You tab's Create account or Sign in: start on that screen,
            // with Back leading to the welcome screen.
            guard let route = router.pendingRoute else { return }
            router.pendingRoute = nil
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { path = [route] }
        }
    }
}

private struct WelcomeView: View {
    @EnvironmentObject private var sessionManager: SessionManager
    @Binding var path: [AuthRoute]

    @ScaledMetric(relativeTo: .title2) private var stampSize = 34.0

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    wordmark
                    WelcomeArtwork(width: min(proxy.size.width - 48, 460))
                        .padding(.top, 28)
                    headline
                        .padding(.top, 30)
                    Spacer(minLength: 32)
                    actions
                }
                .frame(maxWidth: 460, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.top, 12)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .authScreenBackground()
        .toolbar(.hidden, for: .navigationBar)
    }

    /// The same stamp and wordmark as the app's header.
    private var wordmark: some View {
        HStack(spacing: 8) {
            StampMark()
                .frame(width: stampSize, height: stampSize)
                .accessibilityHidden(true)
            Text(verbatim: "Bingeable")
                .font(.title2.bold())
                .tracking(-1)
                .accessibilityIdentifier("auth-wordmark")
        }
    }

    private var headline: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: "Is it ready to binge?")
                .font(.system(.largeTitle, design: .serif).weight(.semibold))
                .tracking(-1.2)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("auth-headline")
            Text(verbatim: "See when a season or a whole series has aired, where it streams near you, and keep the rest waiting.")
                .font(.body)
                .foregroundStyle(WatchGuide.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var actions: some View {
        VStack(spacing: 12) {
            Button {
                path = [.signUp]
            } label: {
                Text(verbatim: "Create account")
            }
            .buttonStyle(AuthPillButtonStyle(kind: .primary))
            .accessibilityIdentifier("auth-create-account")

            Button {
                path = [.signIn]
            } label: {
                Text(verbatim: "Sign in")
            }
            .buttonStyle(AuthPillButtonStyle(kind: .secondary))
            .accessibilityIdentifier("auth-sign-in")

            Button {
                sessionManager.enterGuestLocal()
            } label: {
                Text(verbatim: "Continue without an account")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(WatchGuide.ink)
                    .underline(color: WatchGuide.ink.opacity(0.35))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("auth-guest")
        }
    }
}

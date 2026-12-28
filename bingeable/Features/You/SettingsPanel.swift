import SwiftUI
import UIKit

/// The gear in the You tab's header bar. Settings opens the way Edit profile does: without
/// the system animation, as a page that slides itself in over a clear cover.
struct YouSettingsButton: View {
    @State private var showingSettings = false

    var body: some View {
        Button {
            setShown(true)
        } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 19, weight: .regular))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Settings")
        .accessibilityIdentifier("you-settings")
        .fullScreenCover(isPresented: $showingSettings) {
            SettingsPanel { setShown(false) }
                .presentationBackground(.clear)
        }
    }

    private func setShown(_ shown: Bool) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { showingSettings = shown }
    }
}

/// The pages Settings can push.
enum SettingsRoute: Hashable {
    #if DEBUG
    case developerTools
    #endif
    case about
    case storedData
    case acknowledgements
    /// One package's licence, by the package's name.
    case license(String)
}

/// The Settings list and the pages it opens. It covers the whole screen, sliding in from
/// the leading edge (a fade with Reduce Motion), with the same timing as Edit profile.
///
/// Done closes it, and so does swiping the list back toward the leading edge or the
/// VoiceOver escape gesture. The swipe only works on the list itself, so it can't fight
/// the controls on the pages behind it. While an account is being deleted, nothing closes it.
private struct SettingsPanel: View {
    /// Removes the panel once its closing animation has finished.
    let close: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.displayScale) private var displayScale
    @Environment(\.openURL) private var openURL
    @EnvironmentObject private var appContainer: AppContainer
    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var seasonAlerts: SeasonAlerts
    @AccessibilityFocusState private var isTitleFocused: Bool

    private typealias Route = SettingsRoute

    /// Read once: the bundled licences don't change while the app runs.
    @State private var acknowledgements = Acknowledgement.load()
    /// The policy or terms page open in the in-app browser.
    @State private var webPage: SafariView.Page?
    /// The password reset in progress. Kept here because the rows change with the account.
    @State private var passwordReset: PasswordResetModel?
    /// Confirming or changing the email, kept here for the same reason.
    @State private var emailPage: EmailConfirmationModel?
    @State private var emailResult: EmailConfirmationModel.Outcome?
    @State private var passwordChanged = false
    @State private var deletion = AccountDeletionModel()
    /// Shown under Contact support when no mail app could take the message.
    @State private var supportNote: String?

    /// A drag of the page toward the leading edge. Resets on its own when the drag ends or
    /// the system cancels it.
    private struct PageDrag {
        /// Set on the first movement: true when it runs sideways, so scrolling is left alone.
        var isHorizontal: Bool?
        var offset: CGFloat = 0
    }

    @State private var path: [Route] = []
    @State private var isShown = false
    @State private var isClosing = false
    @GestureState(resetTransaction: Transaction(animation: .spring(duration: 0.32, bounce: 0)))
    private var drag = PageDrag()

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width + proxy.safeAreaInsets.leading + proxy.safeAreaInsets.trailing
            NavigationStack(path: $path) {
                list
                    // No navigation title here: the hidden bar still lays its title out,
                    // and that label would fly across the screen as the page slides in.
                    .toolbar(.hidden, for: .navigationBar)
                    .navigationDestination(for: Route.self) { route in
                        switch route {
                        #if DEBUG
                        case .developerTools: DeveloperToolsView()
                        #endif
                        case .about: AboutView()
                        case .storedData: StoredDataView()
                        case .acknowledgements: AcknowledgementsView(acknowledgements: acknowledgements)
                        case let .license(name):
                            if let item = acknowledgements.first(where: { $0.name == name }) {
                                LicenseView(acknowledgement: item)
                            }
                        }
                    }
                    .passwordResetPage($passwordReset) { outcome in
                        switch outcome {
                        case .signedIn:
                            passwordChanged = true
                        case .signedInToAnotherAccount:
                            close()
                        }
                    }
                    .emailConfirmationPage($emailPage) { emailResult = $0 }
            }
            .background {
                WatchGuide.paper
                    // Only seen while the page is dragged aside.
                    .shadow(color: .black.opacity(drag.offset < 0 ? 0.18 : 0), radius: 20, x: 6, y: 0)
                    .ignoresSafeArea()
            }
            // Settings covers the app's own messages.
            .overlay(alignment: .top) {
                ZStack {
                    if passwordChanged {
                        DropInNotice(
                            text: "Password changed. You\u{2019}re still signed in.", identifier: "settings-password-changed"
                        ) { passwordChanged = false }
                            .transition(.dropIn(reduceMotion: reduceMotion))
                    } else if let emailResult {
                        DropInNotice(text: emailResult.message, identifier: "settings-email-result", isImportant: false) {
                            self.emailResult = nil
                        }
                        .transition(.dropIn(reduceMotion: reduceMotion))
                    }
                }
                .animation(.easeOut(duration: 0.25), value: passwordChanged)
                .animation(.easeOut(duration: 0.25), value: emailResult)
            }
            .offset(x: reduceMotion ? 0 : (isShown ? drag.offset : -(width + 24)))
            .opacity(reduceMotion && !isShown ? 0 : 1)
            .simultaneousGesture(swipeToClose(width: width))
            .accessibilityAddTraits(.isModal)
            .accessibilityAction(.escape, animateOut)
        }
        .tint(WatchGuide.green)
        .onAppear(perform: animateIn)
        // The email may have been confirmed on another device meanwhile.
        .task { await sessionManager.refreshAccountEmail() }
        // Makes way for what a tapped alert opens, once nothing is open over it, no password is
        // being reset, no email is being confirmed or changed and no account is being deleted.
        .task(id: seasonAlerts.tap) {
            while seasonAlerts.tap != nil {
                if PresentedScreens.count == 1, isAccountPageClosed, !deletion.isDeleting { return close() }
                guard (try? await Task.sleep(for: .milliseconds(300))) != nil else { return }
            }
        }
        .fullScreenCover(item: $webPage) { page in
            SafariView(url: page.url) { webPage = nil }
                .ignoresSafeArea()
        }
    }

    /// Whether no password is being reset and no email is being confirmed or changed.
    private var isAccountPageClosed: Bool { passwordReset == nil && emailPage == nil }
    private var isListOnTop: Bool { path.isEmpty && isAccountPageClosed }

    private func openEmail() {
        passwordChanged = false
        emailResult = nil
        emailPage = EmailConfirmationModel(
            entry: .account, client: appContainer.emailConfirmationClient, domains: appContainer.emailDomainChecker,
            session: sessionManager
        )
    }

    private func resetPassword(email: String) {
        passwordChanged = false
        emailResult = nil
        passwordReset = PasswordResetModel(
            entry: .account(email: email), client: appContainer.passwordResetClient, session: sessionManager
        )
    }

    /// Nothing in Settings can be used until this ends. Afterwards the welcome screen or
    /// "Deletion didn't finish" may have taken the place of the tabs, and Settings goes with them.
    private func deleteAccount() {
        Task {
            await deletion.delete(using: appContainer.accountDeletionClient, session: sessionManager)
            if case .signedIn = sessionManager.authState, sessionManager.accountDeletion != .unfinished { return }
            close()
        }
    }

    // MARK: List

    private var list: some View {
        VStack(spacing: 0) {
            header
            Rectangle()
                .fill(WatchGuide.ink.opacity(0.14))
                .frame(height: 1 / displayScale)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if typeSize.isAccessibilitySize {
                        // The header has no room for the title at these sizes.
                        title
                            .font(.system(.largeTitle, design: .serif))
                    }
                    SettingsAccountSection(
                        closeThen: { animateOut(then: $0) }, closeNow: close,
                        openEmail: openEmail, resetPassword: resetPassword,
                        deletion: deletion, deleteAccount: deleteAccount
                    )
                    if seasonAlerts.isAvailable { SeasonAlertsSection() }
                    privacySection
                    supportSection
                    SettingsSection(title: "About") {
                        NavigationLink(value: Route.about) {
                            row("About Bingeable", icon: "info.circle")
                        }
                        .accessibilityIdentifier("you-about")
                        NavigationLink(value: Route.acknowledgements) {
                            row("Acknowledgements", icon: "doc.plaintext")
                        }
                        .accessibilityIdentifier("settings-acknowledgements")
                    }
                    #if DEBUG
                    SettingsSection(title: "Developer") {
                        NavigationLink(value: Route.developerTools) {
                            row("Developer tools", icon: "hammer")
                        }
                        .accessibilityIdentifier("developer-tools")
                    }
                    #endif
                }
                .buttonStyle(.plain)
                .disabled(deletion.isDeleting)
                .frame(maxWidth: 500)
                .padding(.horizontal, 20)
                // The first section's own top space stands in for most of the top padding.
                .padding(.top, typeSize.isAccessibilitySize ? 12 : -10)
                .padding(.bottom, 32)
                .frame(maxWidth: .infinity)
            }
        }
        .foregroundStyle(WatchGuide.ink)
        .background(WatchGuide.paper.ignoresSafeArea())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings-panel")
    }

    private var title: some View {
        Text("Settings")
            .tracking(-0.4)
            .accessibilityAddTraits(.isHeader)
            .accessibilityFocused($isTitleFocused)
            .accessibilityIdentifier("settings-title")
    }

    /// The title and Done, like a navigation bar on paper.
    private var header: some View {
        HStack(spacing: 12) {
            Spacer(minLength: 0)
            Button(action: animateOut) {
                Text("Done")
                    .fontWeight(.bold)
                    .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(deletion.isDeleting)
            .accessibilityIdentifier("settings-done")
        }
        .font(.body)
        .overlay {
            if !typeSize.isAccessibilitySize {
                title
                    .font(.system(.title3, design: .serif).weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, 96)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 6)
    }

    private func row(_ title: String, icon: String) -> some View {
        SettingsRow(title: title, icon: icon)
    }

    // MARK: Privacy and support

    private var privacySection: some View {
        SettingsSection(title: "Privacy") {
            webRow("Privacy policy", icon: "hand.raised", identifier: "settings-privacy-policy",
                   url: AppConfiguration.privacyPolicyURL)
            webRow("Terms of use", icon: "doc.text", identifier: "settings-terms",
                   url: AppConfiguration.termsURL)
            NavigationLink(value: Route.storedData) {
                row("What Bingeable stores", icon: "externaldrive")
            }
            .accessibilityIdentifier("settings-stored-data")
        }
    }

    @ViewBuilder
    private var supportSection: some View {
        if let address = AppConfiguration.supportEmail {
            SettingsSection(title: "Support") {
                VStack(spacing: 0) {
                    Button {
                        contactSupport(at: address)
                    } label: {
                        SettingsRow(title: "Contact support", icon: "envelope", accessory: .external)
                    }
                    .accessibilityHint(Text(verbatim: "Starts an email to \(address)."))
                    .accessibilityIdentifier("settings-contact-support")
                    if let supportNote {
                        SettingsRowNote(text: supportNote)
                            .accessibilityIdentifier("settings-support-note")
                    }
                }
            }
        } else {
            #if DEBUG
            SettingsSection(title: "Support") {
                unsetRow("Contact support", icon: "envelope", identifier: "settings-contact-support")
            }
            #endif
        }
    }

    /// A row that opens a web page in the in-app browser. Without an address the row is left
    /// out, except in Debug builds, which show it as not set.
    @ViewBuilder
    private func webRow(_ title: String, icon: String, identifier: String, url: URL?) -> some View {
        if let url {
            Button {
                webPage = SafariView.Page(url: url)
            } label: {
                SettingsRow(title: title, icon: icon, accessory: .external)
            }
            .accessibilityHint(Text(verbatim: "Opens a web page."))
            .accessibilityIdentifier(identifier)
        } else {
            #if DEBUG
            unsetRow(title, icon: icon, identifier: identifier)
            #endif
        }
    }

    #if DEBUG
    /// Debug builds only: a link whose build setting is empty.
    private func unsetRow(_ title: String, icon: String, identifier: String) -> some View {
        Button {} label: {
            SettingsRow(title: title, icon: icon, accessory: .none, value: "Not set")
        }
        .disabled(true)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityValue(Text(verbatim: "Not set"))
        .accessibilityIdentifier(identifier)
    }
    #endif

    /// Starts an email with a fixed subject and the app version; nothing about the account
    /// goes in. With no mail app to take it, the address is copied instead.
    private func contactSupport(at address: String) {
        supportNote = nil
        let version = "Bingeable \(AboutView.versionText)"
        guard let url = AppConfiguration.supportMailURL(address: address, versionText: version) else {
            copySupportAddress(address)
            return
        }
        openURL(url) { accepted in
            if !accepted { copySupportAddress(address) }
        }
    }

    private func copySupportAddress(_ address: String) {
        UIPasteboard.general.string = address
        let note = "No mail app could open. The address \(address) was copied."
        supportNote = note
        AccessibilityNotification.Announcement(note).post()
    }

    // MARK: Showing and closing

    /// The same pace as Edit profile: it eases to a stop coming in and eases away going out.
    private static let slideDuration = 0.34

    private func animateIn() {
        let animation: Animation = reduceMotion
            ? .easeOut(duration: 0.2)
            : .timingCurve(0.2, 0.8, 0.2, 1, duration: Self.slideDuration)
        withAnimation(animation) { isShown = true }
        Task {
            // Moving VoiceOver focus during the presentation can be dropped; wait for it to settle.
            try? await Task.sleep(for: .milliseconds(450))
            isTitleFocused = true
        }
    }

    private func animateOut() {
        animateOut(then: {})
    }

    /// Closes the page, then runs `action` once it has been removed.
    private func animateOut(then action: @escaping () -> Void) {
        guard !isClosing, isAccountPageClosed, !deletion.isDeleting else { return }
        isClosing = true
        let animation: Animation = reduceMotion
            ? .easeIn(duration: 0.2)
            : .timingCurve(0.8, 0, 0.8, 0.2, duration: Self.slideDuration)
        withAnimation(animation) {
            isShown = false
        } completion: {
            close()
            action()
        }
    }

    /// The list follows a sideways drag toward the leading edge. Past a third of its width,
    /// or on a quick flick, it closes; otherwise it springs back.
    private func swipeToClose(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 14)
            .updating($drag) { value, drag, _ in
                if drag.isHorizontal == nil {
                    drag.isHorizontal = abs(value.translation.width) > abs(value.translation.height)
                        && isListOnTop && !deletion.isDeleting
                }
                guard drag.isHorizontal == true, !isClosing, !reduceMotion else { return }
                drag.offset = min(0, value.translation.width)
            }
            .onEnded { value in
                guard abs(value.translation.width) > abs(value.translation.height),
                      isListOnTop, !isClosing, !deletion.isDeleting else { return }
                let travelled = -min(0, value.translation.width)
                let projected = -min(0, value.predictedEndTranslation.width)
                guard travelled > width / 3 || projected > width * 0.6 else { return }
                animateOut()
            }
    }
}

#if DEBUG
private struct DeveloperToolsView: View {
    @EnvironmentObject private var appContainer: AppContainer
    @State private var preferences = CatalogPreferences()

    var body: some View {
        let launch = appContainer.catalogLaunch
        let selectedSource = preferences.sample ? "Sample" : (launch.liveAvailable ? "Live" : "Unavailable")
        let locked = launch.sourceLocked
        let changedSource = !locked && (launch.mode == .sample) != preferences.sample
        let changedLogging = !launch.preferencesLocked && launch.logging != preferences.logging

        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Catalog")
                    .font(.system(.title2, design: .serif).weight(.semibold))
                    .accessibilityAddTraits(.isHeader)

                Text("Environment: \(launch.environmentLabel)")
                    .accessibilityIdentifier("developer-environment")
                Text("Current source: \(launch.sourceLabel)")
                    .accessibilityIdentifier("developer-current-source")

                Picker("Catalog source", selection: sourceSelection) {
                    Text("Live").tag(false)
                    Text("Sample").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(minHeight: 44)
                .disabled(locked)
                .accessibilityIdentifier("developer-source")

                if locked {
                    note("Launch settings control the catalog source for this session.")
                } else if !launch.liveAvailable {
                    note("Live data requires the development project. Choose Sample to use bundled shows.")
                } else {
                    note("Applies to Discover, Search and show details.")
                }

                Divider()

                Toggle("Catalog logging", isOn: binding(\.logging))
                    .frame(minHeight: 44)
                    .disabled(launch.preferencesLocked)
                    .accessibilityIdentifier("developer-logging")
                note(launch.logging ? "Local catalog logging is on." : "Local catalog logging is off.")

                if changedSource || changedLogging {
                    VStack(alignment: .leading, spacing: 6) {
                        if changedSource { Text("Next source: \(selectedSource)") }
                        if changedLogging { Text(preferences.logging ? "Logging will turn on." : "Logging will turn off.") }
                        Text("Quit and reopen Bingeable to apply changes.")
                    }
                    .font(.subheadline)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("developer-relaunch")
                }

                Divider()

                Button("Restore defaults") {
                    guard !launch.preferencesLocked else { return }
                    CatalogPreferences.reset()
                    preferences = CatalogPreferences()
                }
                .frame(minHeight: 44)
                .disabled(launch.preferencesLocked)
                .accessibilityIdentifier("developer-reset")
            }
            .frame(maxWidth: 500, alignment: .leading)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .foregroundStyle(WatchGuide.ink)
        .background(WatchGuide.paper.ignoresSafeArea())
        .navigationTitle("Developer tools")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(WatchGuide.paper, for: .navigationBar)
        .onAppear {
            if launch.preferencesLocked {
                preferences.logging = launch.logging
            } else {
                preferences = CatalogPreferences.load()
            }
        }
    }

    private var sourceSelection: Binding<Bool?> {
        let launch = appContainer.catalogLaunch
        if launch.sourceLocked { return .constant(nil) }
        return Binding {
            preferences.sample
        } set: { value in
            if let value { binding(\.sample).wrappedValue = value }
        }
    }

    private func binding(_ key: WritableKeyPath<CatalogPreferences, Bool>) -> Binding<Bool> {
        Binding {
            preferences[keyPath: key]
        } set: { value in
            guard !appContainer.catalogLaunch.preferencesLocked else { return }
            preferences[keyPath: key] = value
            preferences.save()
        }
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(WatchGuide.muted)
    }
}
#endif

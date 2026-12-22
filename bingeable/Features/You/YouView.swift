import SwiftUI

/// The You tab: who is using the app, the services they pay for, and the region Where to watch
/// is shown for.
struct YouView: View {
    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var profileSettingsStore: ProfileSettingsStore
    @EnvironmentObject private var regionSettings: RegionSettings
    @EnvironmentObject private var authRouter: AuthRouter
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.displayScale) private var displayScale

    @State private var editing: EditProfileModel?
    @State private var isLeavingGuest = false
    @State private var signInMessage: String?
    /// The genre chips' order, set when the tab appears: picked ones first, in pick order.
    /// It holds still while chips are tapped, so nothing moves under a finger.
    @State private var genreOrder: [Int] = ProfileGenreOption.curatedIDs
    @State private var isGenreLimitShown = false
    @State private var refusedGenrePicks = 0
    /// The picks after this tab's last tap, so a change from elsewhere (sync) can be told apart.
    @State private var tappedGenres: [Int]?

    private var scope: ProfileScopeKey {
        ProfileScopeKey(identifier: sessionManager.profileScopeIdentifier)
    }

    private var isSignedIn: Bool {
        if case .signedIn = scope { true } else { false }
    }

    /// The store's settings when it holds this scope; defaults until it does.
    private var settings: ProfileSettings {
        profileSettingsStore.currentScope == scope ? profileSettingsStore.currentSettings : .defaults(for: scope)
    }

    private var photoURL: URL? {
        isSignedIn ? profileSettingsStore.photoURL(for: settings, scope: scope) : nil
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                identity
                    .padding(.vertical, 28)

                regionRow

                services
                    .padding(.top, 26)

                if isSignedIn {
                    genres
                        .padding(.top, 30)
                }
            }
            .frame(maxWidth: 500, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity)
        }
        .foregroundStyle(WatchGuide.ink)
        .background(WatchGuide.paper.ignoresSafeArea())
        .accessibilityIdentifier("you-tab")
        .onChange(of: scope, initial: true) {
            signInMessage = nil
            if scope != .signedOut { _ = profileSettingsStore.load(scope: scope) }
            sortGenres()
        }
        .onAppear(perform: sortGenres)
        // Picks that arrive from the account re-sort the chips; this tab's own taps don't.
        .onChange(of: settings.favoriteGenreIDs) {
            if settings.favoriteGenreIDs != tappedGenres { sortGenres() }
        }
        // Presented without the system animation: the panel slides itself in from the
        // leading edge (or fades, with Reduce Motion) over a clear cover.
        .fullScreenCover(item: $editing) { model in
            EditProfilePanel(model: model, close: closeEditor)
                .presentationBackground(.clear)
        }
    }

    // MARK: Identity

    private var identity: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 18))

        return VStack(alignment: .leading, spacing: 8) {
            layout {
                avatar
                VStack(alignment: .leading, spacing: 0) {
                    nameAndHandle
                    if !isSignedIn {
                        signInButton
                            .padding(.top, 11)
                    }
                }
            }
            aboutYou
            if let message = signInMessage {
                Text(verbatim: message)
                    .font(.footnote)
                    .foregroundStyle(WatchGuide.ink)
                    .accessibilityIdentifier("you-identity-message")
            }
        }
    }

    /// Signed in, the picture and its pencil badge open Edit profile. A guest's picture is
    /// plain: photos need an account.
    @ViewBuilder
    private var avatar: some View {
        let picture = ProfileAvatar(source: photoURL.map(ProfileAvatar.Source.file) ?? .none)
        if isSignedIn {
            Button(action: openEditor) {
                picture
                    .overlay(alignment: .bottomTrailing) {
                        ProfileEditBadge()
                            .offset(x: 1, y: 1)
                    }
                    // The whole picture and the badge, which sits past the circle's edge.
                    .contentShape(Rectangle().inset(by: -4))
            }
            .buttonStyle(.plain)
            // The only way into Edit profile, so it carries that name.
            .accessibilityLabel(Text(verbatim: "Edit profile"))
            .accessibilityIdentifier("you-edit-avatar")
        } else {
            picture
        }
    }

    /// The account's email, when signed in.
    private var email: String? {
        if case let .signedIn(_, email) = sessionManager.authState { email } else { nil }
    }

    /// The display name; without one, the @username, and before that arrives the email's name.
    private var shownName: String {
        if !settings.displayName.isEmpty { return settings.displayName }
        guard isSignedIn else { return ProfileScopeKey.guest.defaultDisplayName }
        if !settings.username.isEmpty { return "@\(settings.username)" }
        return email?.split(separator: "@").first.map(String.init) ?? "You"
    }

    /// The handle under the name, unless the name already is the handle.
    private var handle: String? {
        guard isSignedIn, !settings.username.isEmpty, !settings.displayName.isEmpty else { return nil }
        return "@\(settings.username)"
    }

    /// Name and handle, read by VoiceOver as one element.
    private var nameAndHandle: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: shownName)
                .font(.system(.largeTitle, design: .serif))
                .tracking(-1.1)
                .lineLimit(2)
                .minimumScaleFactor(0.75)
                .fixedSize(horizontal: false, vertical: true)
            if let handle {
                Text(verbatim: handle)
                    .font(.callout)
                    .foregroundStyle(WatchGuide.muted)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: identityLabel))
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("you-identity")
    }

    /// The account's bio, under the name. Guests have none.
    @ViewBuilder
    private var aboutYou: some View {
        if isSignedIn, !settings.profileBio.isEmpty {
            ProfileBioText(bio: settings.profileBio)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 10)
                .accessibilityIdentifier("you-bio")
        }
    }

    private var identityLabel: String {
        [shownName, handle].compactMap(\.self).joined(separator: ", ")
    }

    /// Guests only: signed in, the picture's pencil badge is the way into Edit profile.
    private var signInButton: some View {
        Button {
            leaveGuest(to: .signIn)
        } label: {
            Label {
                Text(verbatim: "Sign in")
            } icon: {
                if isLeavingGuest {
                    ProgressView().controlSize(.small).tint(WatchGuide.paper)
                } else {
                    Image(systemName: "arrow.right")
                }
            }
            .labelStyle(PillLabelStyle(iconFirst: false))
        }
        .buttonStyle(PillButtonStyle(filled: true))
        .disabled(isLeavingGuest)
        .accessibilityIdentifier("you-sign-in")
    }

    // MARK: Services

    private var services: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: "Your services")
                .font(.system(.title, design: .serif))
                .tracking(-0.8)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: "Pick what you pay for. They come first in Where to watch.")
                .font(.subheadline)
                .foregroundStyle(WatchGuide.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
                .padding(.bottom, 16)

            LazyVGrid(
                columns: Array(
                    repeating: GridItem(.flexible(), spacing: 9),
                    count: typeSize.isAccessibilitySize ? 1 : 2
                ),
                spacing: 9
            ) {
                ForEach(ProfileProviderOption.curatedOptions) { provider in
                    ServiceTile(
                        provider: provider,
                        isSelected: settings.subscribedProviderIDs.contains(provider.id)
                    ) {
                        profileSettingsStore.toggleProvider(provider.id, for: scope)
                    }
                }
            }
        }
    }

    // MARK: Genres

    /// Signed in only: favorite genres sync with the account, like the photo and bio.
    private var genres: some View {
        let picked = settings.favoriteGenreIDs
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(verbatim: "Your genres")
                    .font(.system(.title, design: .serif))
                    .tracking(-0.8)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Text(verbatim: "\(picked.count) of \(ProfileGenreOption.maxPicks)")
                    .font(.footnote.weight(.semibold).monospacedDigit())
                    .foregroundStyle(WatchGuide.muted)
                    .accessibilityLabel(Text(verbatim: "\(picked.count) of \(ProfileGenreOption.maxPicks) picked"))
                    .accessibilityIdentifier("you-genre-count")
            }
            Text(verbatim: "Pick up to \(ProfileGenreOption.maxPicks) you like most.")
                .font(.subheadline)
                .foregroundStyle(WatchGuide.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
                .padding(.bottom, 14)

            FlowLayout(spacing: 8, lineSpacing: 8) {
                ForEach(genreOrder, id: \.self) { id in
                    if let genre = ProfileGenreOption.option(for: id) {
                        GenreChip(genre: genre, isSelected: picked.contains(id), identifier: "you-genre-\(id)") {
                            toggleGenre(id)
                        }
                    }
                }
            }
            if isGenreLimitShown {
                Text(verbatim: "Pick up to \(ProfileGenreOption.maxPicks).")
                    .font(.footnote)
                    .foregroundStyle(StampMark.color)
                    .padding(.top, 8)
                    .transition(.opacity)
                    .accessibilityIdentifier("you-genre-limit")
            }
        }
        .animation(.easeOut(duration: 0.15), value: isGenreLimitShown)
        .onChange(of: refusedGenrePicks) {
            AccessibilityNotification.Announcement("Pick up to \(ProfileGenreOption.maxPicks).").post()
        }
    }

    private func toggleGenre(_ id: Int) {
        let accepted = profileSettingsStore.toggleGenre(id, for: scope)
        tappedGenres = settings.favoriteGenreIDs
        isGenreLimitShown = !accepted
        if !accepted { refusedGenrePicks += 1 }
    }

    /// Picked genres first, in the order they were picked, then the rest in the usual order.
    private func sortGenres() {
        genreOrder = ProfileGenreOption.pickedFirst(settings.favoriteGenreIDs)
        tappedGenres = nil
        isGenreLimitShown = false
    }

    // MARK: Region

    private var regionRow: some View {
        NavigationLink {
            RegionPickerView()
        } label: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    regionKey
                    Spacer(minLength: 8)
                    regionValue
                }
                VStack(alignment: .leading, spacing: 6) {
                    regionKey
                    regionValue
                }
            }
            .padding(.vertical, 17)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .top) { hairline }
            .overlay(alignment: .bottom) { hairline }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "Region"))
        .accessibilityValue(Text(verbatim: regionName))
        .accessibilityHint(Text(verbatim: "Where to watch lists services for this region."))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("you-region-row")
    }

    private var regionKey: some View {
        HStack(spacing: 12) {
            Image(systemName: "globe")
                .font(.body.weight(.regular))
                .foregroundStyle(WatchGuide.green)
            Text(verbatim: "Region")
                .font(.body.weight(.semibold))
        }
    }

    private var regionValue: some View {
        HStack(spacing: 7) {
            if let flag = RegionFlag.emoji(for: regionSettings.effectiveRegion) {
                Text(verbatim: flag)
            }
            Text(verbatim: regionName)
                .foregroundStyle(WatchGuide.muted)
                .multilineTextAlignment(.trailing)
            Image(systemName: "chevron.forward")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(WatchGuide.muted)
        }
        .font(.body)
    }

    private var regionName: String {
        let code = regionSettings.effectiveRegion
        return code.isEmpty ? "Not set" : RegionSettings.name(for: code)
    }

    private var hairline: some View {
        Rectangle().fill(WatchGuide.ink.opacity(0.16)).frame(height: 1 / displayScale)
    }

    // MARK: Actions

    private func openEditor() {
        guard editing == nil else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            editing = EditProfileModel(store: profileSettingsStore, scope: scope)
        }
    }

    /// Called by the panel once its own closing animation has finished.
    private func closeEditor() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { editing = nil }
    }

    /// Leaves guest mode for the auth screen, opened on Create account or Sign in.
    private func leaveGuest(to route: AuthRoute) {
        isLeavingGuest = true
        signInMessage = nil
        Task {
            defer { isLeavingGuest = false }
            do {
                try await authRouter.leaveGuest(to: route, using: sessionManager)
            } catch {
                signInMessage = error.localizedDescription
            }
        }
    }
}

extension AuthRouter {
    /// Leaves guest mode for the auth screen, which opens on `route`. If leaving fails the
    /// route is dropped and the error is thrown.
    func leaveGuest(to route: AuthRoute, using sessionManager: SessionManager) async throws {
        pendingRoute = route
        do {
            try await sessionManager.signOut()
        } catch {
            pendingRoute = nil
            throw error
        }
    }
}

// MARK: - Sign out

/// The sign-out icon at the right end of the You tab's header bar, shown only when signed in.
/// It asks first; signing out returns to the welcome screen.
struct YouSignOutButton: View {
    @EnvironmentObject private var sessionManager: SessionManager

    @State private var confirming = false
    @State private var isSigningOut = false

    private var isSignedIn: Bool {
        if case .signedIn = sessionManager.authState { true } else { false }
    }

    var body: some View {
        if isSignedIn {
            Button {
                confirming = true
            } label: {
                ZStack {
                    if isSigningOut {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "rectangle.portrait.and.arrow.right")
                            .font(.system(size: 19, weight: .regular))
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(WatchGuide.ink)
            .disabled(isSigningOut)
            .accessibilityLabel(Text(verbatim: "Sign out"))
            .accessibilityIdentifier("you-sign-out")
            .signOutConfirmation(
                isPresented: $confirming,
                isSigningOut: $isSigningOut,
                confirmIdentifier: "you-confirm-sign-out"
            )
        }
    }
}

/// Asks before signing out, signs out, and says so if that fails. Shared by the header button
/// and the Sign out row in Settings.
private struct SignOutConfirmation: ViewModifier {
    @Binding var isPresented: Bool
    /// True while the sign-out is under way, so the control that asked can show progress.
    @Binding var isSigningOut: Bool
    let confirmIdentifier: String
    let onSignedOut: () -> Void

    @EnvironmentObject private var sessionManager: SessionManager
    @State private var failure: String?

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                Text(verbatim: "Sign out of Bingeable?"),
                isPresented: $isPresented,
                titleVisibility: .visible
            ) {
                Button(role: .destructive, action: signOut) {
                    Text(verbatim: "Sign out")
                }
                .accessibilityIdentifier(confirmIdentifier)
            } message: {
                Text(verbatim: "Your profile and saved shows stay with your account and come back when you sign in.")
            }
            .alert(
                Text(verbatim: "Couldn't sign out"),
                isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
            ) {
                Button(role: .cancel) {} label: { Text(verbatim: "OK") }
            } message: {
                Text(verbatim: failure ?? "")
            }
    }

    private func signOut() {
        isSigningOut = true
        Task {
            defer { isSigningOut = false }
            do {
                try await sessionManager.signOut()
                onSignedOut()
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

extension View {
    /// The sign-out question, shown while `isPresented` is true. `onSignedOut` runs after a
    /// successful sign-out.
    func signOutConfirmation(
        isPresented: Binding<Bool>,
        isSigningOut: Binding<Bool>,
        confirmIdentifier: String,
        onSignedOut: @escaping () -> Void = {}
    ) -> some View {
        modifier(SignOutConfirmation(
            isPresented: isPresented,
            isSigningOut: isSigningOut,
            confirmIdentifier: confirmIdentifier,
            onSignedOut: onSignedOut
        ))
    }
}

// MARK: - Service tile

/// One streaming service. Tapping saves at once; selected tiles turn green with a check.
private struct ServiceTile: View {
    let provider: ProfileProviderOption
    let isSelected: Bool
    let toggle: () -> Void

    @ScaledMetric(relativeTo: .body) private var scaledMarkSize = 30.0

    /// Grows with text, but stops at 40 pt so large names keep the room.
    private var markSize: CGFloat { min(scaledMarkSize, 40) }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        Button(action: toggle) {
            HStack(spacing: 9) {
                logo
                Text(verbatim: provider.name)
                    .font(.body.weight(isSelected ? .semibold : .medium))
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .heavy))
                        .foregroundStyle(.white)
                        .frame(width: 22, height: 22)
                        .background(WatchGuide.green, in: Circle())
                }
            }
            .foregroundStyle(isSelected ? WatchGuide.green : WatchGuide.ink)
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 58, alignment: .leading)
            .background(isSelected ? WatchGuide.green.opacity(0.08) : Color.white.opacity(0.42), in: shape)
            .overlay {
                shape.strokeBorder(
                    isSelected ? WatchGuide.green : WatchGuide.ink.opacity(0.16),
                    lineWidth: isSelected ? 1.5 : 1
                )
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: isSelected)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: provider.name))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("you-provider-\(provider.id)")
    }

    /// The service's own logo, drawn like Where to watch's; its symbol until one is available.
    private var logo: some View {
        let mark = RoundedRectangle(cornerRadius: markSize * 0.22, style: .continuous)
        return ZStack {
            Image(systemName: provider.symbolName)
                .font(.system(size: markSize * 0.5, weight: .semibold))
                .foregroundStyle(WatchGuide.ink)
                .frame(width: markSize, height: markSize)
                .background(WatchGuide.ink.opacity(0.08))
            if provider.logoPath != nil {
                // Up to 40 pt at 3x stays within TMDB's w185 logo size.
                WatchGuideArtwork(path: provider.logoPath, pixelWidth: 185)
                    .frame(width: markSize, height: markSize)
            }
        }
        .clipShape(mark)
        .overlay { mark.strokeBorder(WatchGuide.ink.opacity(0.12), lineWidth: 0.5) }
        .accessibilityHidden(true)
    }
}

// MARK: - Pill buttons

/// The comp's pill under the name: outlined for Edit profile, filled ink for Sign in.
private struct PillButtonStyle: ButtonStyle {
    let filled: Bool
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(filled ? WatchGuide.paper : WatchGuide.ink)
            .padding(.horizontal, 16)
            .frame(minHeight: 38)
            .background {
                Capsule().fill(filled ? WatchGuide.ink : Color.white.opacity(0.5))
            }
            .overlay {
                if !filled { Capsule().strokeBorder(WatchGuide.ink.opacity(0.28)) }
            }
            .opacity(configuration.isPressed ? 0.7 : (isEnabled ? 1 : 0.6))
            // A 38 pt pill with 3 pt of tappable margin keeps the 44 pt target.
            .padding(.vertical, 3)
            .contentShape(Rectangle())
    }
}

private struct PillLabelStyle: LabelStyle {
    let iconFirst: Bool

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 7) {
            if iconFirst { configuration.icon.imageScale(.small) }
            configuration.title
            if !iconFirst { configuration.icon.imageScale(.small) }
        }
    }
}

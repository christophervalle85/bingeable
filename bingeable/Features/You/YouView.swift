import SwiftUI

/// The You tab: who is using the app, the services they pay for, and the region Where to watch
/// is shown for.
struct YouView: View {
    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var profileSettingsStore: ProfileSettingsStore
    @EnvironmentObject private var regionSettings: RegionSettings
    @Environment(\.dynamicTypeSize) private var typeSize

    @State private var editing: EditProfileModel?
    @State private var isLeavingGuest = false
    @State private var signInMessage: String?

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

                Divider().overlay(WatchGuide.ink.opacity(0.16))

                services
                    .padding(.top, 24)

                regionRow
                    .padding(.top, 22)

                aboutLink
                    .padding(.top, 18)
                    .frame(maxWidth: .infinity)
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
                    primaryAction
                        .padding(.top, 11)
                }
            }
            if let message = signInMessage ?? accountNotice {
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
                            .offset(x: 4, y: 4)
                    }
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: "Edit profile photo"))
            .accessibilityIdentifier("you-edit-avatar")
        } else {
            picture
        }
    }

    /// Name and handle, read by VoiceOver as one element.
    private var nameAndHandle: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: settings.displayName)
                .font(.system(.largeTitle, design: .serif))
                .tracking(-1.1)
                .lineLimit(2)
                .minimumScaleFactor(0.75)
                .fixedSize(horizontal: false, vertical: true)
            if isSignedIn, !settings.username.isEmpty {
                Text(verbatim: "@\(settings.username)")
                    .font(.callout)
                    .foregroundStyle(WatchGuide.muted)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: identityLabel))
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("you-identity")
    }

    /// A message left for this account, such as a sign-up username that wasn't saved.
    private var accountNotice: String? {
        guard isSignedIn, let notice = profileSettingsStore.notice, notice.scope == scope else { return nil }
        return notice.text
    }

    private var identityLabel: String {
        var parts = [settings.displayName]
        if isSignedIn, !settings.username.isEmpty { parts.append("@\(settings.username)") }
        return parts.joined(separator: ", ")
    }

    @ViewBuilder
    private var primaryAction: some View {
        if isSignedIn {
            Button(action: openEditor) {
                Label {
                    Text(verbatim: "Edit profile")
                } icon: {
                    Image(systemName: "pencil")
                }
                .labelStyle(PillLabelStyle(iconFirst: true))
            }
            .buttonStyle(PillButtonStyle(filled: false))
            .accessibilityIdentifier("you-edit-profile")
        } else {
            Button {
                leaveGuest()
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

    // MARK: Region and About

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
            .overlay(alignment: .top) {
                Rectangle().fill(WatchGuide.ink.opacity(0.16)).frame(height: 1)
            }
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

    private var aboutLink: some View {
        NavigationLink {
            AboutView()
        } label: {
            Text(verbatim: "About Bingeable")
                .font(.footnote)
                .foregroundStyle(WatchGuide.muted)
                .frame(minHeight: 44)
                .padding(.horizontal, 12)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("you-about")
    }

    // MARK: Actions

    private func openEditor() {
        guard editing == nil else { return }
        profileSettingsStore.clearNotice()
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

    /// Guests sign in from the auth screen; leaving the guest session returns there.
    private func leaveGuest() {
        isLeavingGuest = true
        signInMessage = nil
        Task {
            defer { isLeavingGuest = false }
            do {
                try await sessionManager.signOut()
            } catch {
                signInMessage = error.localizedDescription
            }
        }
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

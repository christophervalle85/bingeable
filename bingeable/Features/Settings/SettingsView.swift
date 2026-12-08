import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var profileSettingsStore: ProfileSettingsStore
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var authStatusMessage: String?
    @State private var isSigningOut = false

    private var scope: ProfileScopeKey {
        ProfileScopeKey(identifier: sessionManager.profileScopeIdentifier)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                Text("Settings")
                    .font(.system(.largeTitle, design: .serif).weight(.medium))
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("settings-heading")

                streamingServices
                account
                credits
            }
            .frame(maxWidth: 500, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity)
        }
        .foregroundStyle(WatchGuide.ink)
        .background(WatchGuide.paper.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbarBackground(WatchGuide.paper, for: .navigationBar)
        .onChange(of: scope, initial: true) {
            authStatusMessage = nil
            _ = profileSettingsStore.load(scope: scope)
        }
    }

    private var streamingServices: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionTitle("Choose your streaming services")

            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: typeSize.isAccessibilitySize ? 1 : 2),
                spacing: 10
            ) {
                ForEach(ProfileProviderOption.curatedOptions) { provider in
                    providerButton(provider)
                }
            }
        }
    }

    private func providerButton(_ provider: ProfileProviderOption) -> some View {
        let selected = profileSettingsStore.currentScope == scope
            && profileSettingsStore.currentSettings.subscribedProviderIDs.contains(provider.id)
        let shape = RoundedRectangle(cornerRadius: 10)

        return Button {
            profileSettingsStore.toggleProvider(provider.id, for: scope)
        } label: {
            HStack(spacing: 8) {
                Text(provider.name)
                    .font(.body.weight(.medium))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.body.weight(.regular))
                    .foregroundStyle(selected ? WatchGuide.green : WatchGuide.muted.opacity(0.8))
                    .accessibilityHidden(true)
            }
            .foregroundStyle(selected ? WatchGuide.green : WatchGuide.ink)
            .padding(.horizontal, 13)
            .padding(.vertical, 10)
            .frame(minHeight: 50)
            .background(selected ? WatchGuide.green.opacity(0.1) : Color.white.opacity(0.48), in: shape)
            .overlay { shape.strokeBorder(WatchGuide.green.opacity(selected ? 0.65 : 0.18)) }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("profile-provider-\(provider.id)")
        .accessibilityValue(selected ? "selected" : "not-selected")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var account: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Account")

            if sessionManager.authState == .signedOut {
                Text("You’re signed out.")
                    .foregroundStyle(WatchGuide.muted)
            } else {
                let guest = sessionManager.authState == .guestLocal
                Button(role: guest ? nil : .destructive) {
                    // Sign-out can wait behind another queued auth operation.
                    isSigningOut = true
                    Task {
                        defer { isSigningOut = false }
                        do {
                            try await sessionManager.signOut()
                            authStatusMessage = nil
                        } catch {
                            authStatusMessage = error.localizedDescription
                        }
                    }
                } label: {
                    HStack(spacing: 12) {
                        Text(guest ? "Sign in" : "Sign out")
                            .font(.body.weight(.semibold))
                        Spacer()
                        if isSigningOut {
                            ProgressView()
                                .controlSize(.small)
                                .tint(WatchGuide.ink)
                                .accessibilityHidden(true)
                        } else {
                            Image(systemName: guest ? "chevron.forward" : "rectangle.portrait.and.arrow.right")
                                .font(.subheadline.weight(.semibold))
                                .accessibilityHidden(true)
                        }
                    }
                    .foregroundStyle(guest ? WatchGuide.green : WatchGuide.ink)
                    .padding(.horizontal, 15)
                    .padding(.vertical, 12)
                    .frame(minHeight: 50)
                    .background(WatchGuide.ink.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isSigningOut)
                .accessibilityValue(isSigningOut ? Text("Signing out") : Text(verbatim: ""))
                .accessibilityIdentifier("profile-sign-out")
            }

            if let authStatusMessage {
                Text(authStatusMessage)
                    .font(.footnote)
                    .foregroundStyle(WatchGuide.ink)
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(.title2, design: .serif).weight(.medium))
            .accessibilityAddTraits(.isHeader)
    }

    private var credits: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Credits")

            Image("tmdb-credit-logo")
                .renderingMode(.original)
                .resizable()
                .scaledToFit()
                .frame(width: 116)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(WatchGuide.ink, in: RoundedRectangle(cornerRadius: 3))
                .accessibilityLabel("The Movie Database")

            Text("This product uses the [TMDB API](https://www.themoviedb.org/) but is not endorsed or certified by TMDB.")
                .font(.footnote)
                .foregroundStyle(WatchGuide.muted)
                .tint(WatchGuide.green)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("settings-catalog-credit")
        }
    }
}

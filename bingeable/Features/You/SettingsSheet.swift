import SwiftUI

struct YouSettingsButton: View {
    @State private var showingSettings = false

    var body: some View {
        Button {
            showingSettings = true
        } label: {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 19))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Settings")
        .accessibilityIdentifier("you-settings")
        .sheet(isPresented: $showingSettings) {
            SettingsSheet()
        }
    }
}

private struct SettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var detent = PresentationDetent.medium

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    #if DEBUG
                    NavigationLink {
                        DeveloperToolsView()
                            .onAppear { detent = .large }
                    } label: {
                        row("Developer tools", icon: "hammer")
                    }
                    .accessibilityIdentifier("developer-tools")
                    Divider()
                    #endif

                    NavigationLink {
                        AboutView()
                            .onAppear { detent = .large }
                    } label: {
                        row("About Bingeable", icon: "info.circle")
                    }
                    .accessibilityIdentifier("you-about")
                }
                .buttonStyle(.plain)
                .frame(maxWidth: 500)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
            }
            .foregroundStyle(WatchGuide.ink)
            .background(WatchGuide.paper.ignoresSafeArea())
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(WatchGuide.paper, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("settings-done")
                }
            }
        }
        .tint(WatchGuide.green)
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large],
                             selection: typeSize.isAccessibilitySize ? .constant(.large) : $detent)
    }

    private func row(_ title: LocalizedStringKey, icon: String) -> some View {
        HStack(spacing: 12) {
            if !typeSize.isAccessibilitySize {
                Image(systemName: icon)
                    .foregroundStyle(WatchGuide.green)
                    .accessibilityHidden(true)
            }
            Text(title)
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
            if !typeSize.isAccessibilitySize {
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(WatchGuide.muted)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 17)
        .contentShape(Rectangle())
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

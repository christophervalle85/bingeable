import SwiftUI
import UIKit

/// "Notifications" in Settings: one switch for every show, on this device only.
struct SeasonAlertsSection: View {
    @EnvironmentObject private var seasonAlerts: SeasonAlerts
    @EnvironmentObject private var libraryStore: LibraryStore
    @EnvironmentObject private var storage: LibraryStorage
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.openURL) private var openURL

    var body: some View {
        SettingsSection(title: "Notifications") {
            row
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: "When a new season starts, and when every episode is out.")
                    .font(.footnote)
                    .foregroundStyle(WatchGuide.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)
                    .padding(.bottom, 8)
                if let farewell = seasonAlerts.farewell {
                    SettingsRowNote(text: message(for: farewell))
                        .padding(.top, 3)
                        .accessibilityIdentifier("settings-season-alerts-note")
                }
            }
        }
        .onChange(of: seasonAlerts.farewell) { _, farewell in
            if let farewell { AccessibilityNotification.Announcement(message(for: farewell)).post() }
        }
        .onDisappear { seasonAlerts.settingsDidClose() }
    }

    private func message(for farewell: SeasonAlerts.Farewell) -> String {
        let hasGuestShows = Self.hasGuestShows(
            scopeID: libraryStore.activeScopeID, count: libraryStore.items.count, place: storage.place
        )
        return farewell.message(hasGuestShows: hasGuestShows, deviceName: UIDevice.current.model)
    }

    /// Whether the person is a guest whose shows are kept on this device. The ones that are only in
    /// memory are gone when the app closes.
    static func hasGuestShows(scopeID: String, count: Int, place: LibraryStorage.Place?) -> Bool {
        scopeID == LibraryStore.guestScopeID && count > 0 && (place == .library || place == .newerShows)
    }

    /// The whole row works, not only the switch. The switch itself takes no taps: one that can't be
    /// turned on here would slide over and back.
    private var row: some View {
        Button(action: change) {
            HStack(spacing: 12) {
                if !typeSize.isAccessibilitySize {
                    Image(systemName: "bell")
                        .foregroundStyle(WatchGuide.green)
                        .frame(width: 26)
                }
                Text(verbatim: "Season alerts")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(WatchGuide.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Toggle(isOn: .constant(seasonAlerts.isOn)) { EmptyView() }
                    .labelsHidden()
                    .tint(WatchGuide.green)
                    .allowsHitTesting(false)
                    // It draws a little outside its frame, past the divider below.
                    .padding(.trailing, 2)
            }
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .accessibilityRepresentation {
            Toggle(isOn: Binding(get: { seasonAlerts.isOn }, set: { _ in change() })) {
                Text(verbatim: "Season alerts")
            }
            .accessibilityHint(Text(verbatim: seasonAlerts.permission == .denied ? "Opens your device\u{2019}s Settings." : ""))
            .accessibilityIdentifier("settings-season-alerts")
        }
    }

    private func change() {
        guard seasonAlerts.setOn(!seasonAlerts.isOn),
              let url = URL(string: UIApplication.openNotificationSettingsURLString) else { return }
        openURL(url)
    }
}

extension SeasonAlerts.Farewell {
    /// A guest could take a deleted list for the saved shows themselves, so it also says where those
    /// are, while there are any.
    func message(hasGuestShows: Bool, deviceName: String) -> String {
        let shows = hasGuestShows ? " Your saved shows are still on this \(deviceName)." : ""
        return switch self {
        case .waitingForConnection(wasGuest: true):
            "Season alerts are off. Your list of shows will be deleted from Bingeable\u{2019}s servers the next time you open Bingeable with a connection." + shows
        case .waitingForConnection(wasGuest: false):
            "Season alerts are off. This finishes the next time you open Bingeable with a connection."
        case .done(wasGuest: true):
            "Season alerts are off. Your list of shows was deleted from Bingeable\u{2019}s servers." + shows
        case .done(wasGuest: false):
            "Season alerts are off."
        }
    }
}

#if DEBUG
import Foundation
import UIKit
import notify

/// Turns season alerts on in a UI test, with a server that stays on the device. Without it, fixture
/// runs have no permission question and no row in Settings. Chosen with `UI_TEST_SEASON_ALERTS`, a
/// comma-separated list of:
/// - `real`: the device's own question, permission and notifications
/// - `denied`, `notAsked`: what the device allows; allowed otherwise. With `allowedLater`, a denied
///   permission is given while the app is in the background. The answer to the question is yes
/// - `offline`: the server can't be reached
/// - `tapped=9900000`: an alert about that show was tapped to open the app; `tapped`: one about several.
///   `9900000.4` names a season, 2 otherwise, and `9900000.4.starts` one that starts, not one that is out
/// - `tappable`: the test taps alerts while the app runs, by posting `tapName` with one of `tappable`
/// - `keep`: keep what the last launch saved, as a real relaunch does
struct SeasonAlertsUITestScript {
    static let current = SeasonAlertsUITestScript(environment: ProcessInfo.processInfo.environment)

    fileprivate let options: [String: String]

    init?(environment: [String: String]) {
        guard environment["UI_TEST_USE_FIXTURE_REPOSITORY"] == "1", let value = environment["UI_TEST_SEASON_ALERTS"] else { return nil }
        options = Dictionary(value.split(separator: ",").map { option in
            let parts = option.split(separator: "=")
            return (String(parts[0]), parts.count > 1 ? String(parts[1]) : "")
        }) { $1 }
    }

    @MainActor
    func makeSeasonAlerts(
        session: SessionManager, libraryStore: LibraryStore, isLibraryOpen: @escaping () -> Bool
    ) -> SeasonAlerts {
        let suite = "ui-test-season-alerts"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        if options["keep"] == nil { defaults.removePersistentDomain(forName: suite) }
        let keys = UITestSeasonAlertsKeys(suite: suite)
        let system = options["real"] == nil ? nil : SeasonAlertsSystem()
        let device = UITestAlertDevice(options: options)
        let alerts = SeasonAlerts(
            isAvailable: true, session: session, libraryStore: libraryStore, isLibraryOpen: isLibraryOpen,
            client: UITestSeasonAlertsServer(isOffline: options["offline"] != nil), center: system ?? device, push: device,
            keychain: keys, defaults: defaults
        )
        system?.start(for: alerts)
        func tap(_ alert: String) {
            let parts = alert.split(separator: ".").map(String.init)
            var data = parts.isEmpty ? ["kind": "several", "shows": "9900000,9900004"] : [
                "kind": parts.count > 2 ? parts[2] : "ready", "show": parts[0], "season": parts.count > 1 ? parts[1] : "2"
            ]
            data["to"] = (try? keys.load())?.current?.tag
            alerts.alertWasTapped(SeasonAlert(data: data), at: .now)
        }
        // iOS says so once the app has launched.
        if let alert = options["tapped"] { Task { tap(alert) } }
        if options["tappable"] != nil {
            for alert in Self.tappable {
                var token: Int32 = 0
                notify_register_dispatch(Self.tapName + alert, &token, .main) { _ in MainActor.assumeIsolated { tap(alert) } }
            }
        }
        return alerts
    }

    static let tapName = "com.kovalle.bingeable.ui-test.alert-tapped."
    /// The empty one is about several shows.
    static let tappable = ["", "9900000", "9900004", "9900011", "9900001.4", "9900001.9", "9900005.4.starts"]
}

/// Has a registration at once, without Apple or Google.
@MainActor
private final class UITestAlertDevice: NotificationCenterServing, PushRegistering {
    var didReceiveRegistration: ((String) -> Void)?
    private var answer: NotificationPermission
    private var observer: (any NSObjectProtocol)?

    init(options: [String: String]) {
        answer = options["denied"] != nil ? .denied : options["notAsked"] != nil ? .notAsked : .allowed
        guard options["allowedLater"] != nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.answer = .allowed } }
    }

    func permission() async -> NotificationPermission { answer }
    func askForPermission() async { if answer == .notAsked { answer = .allowed } }
    func deliveredAlerts() async -> [(alert: SeasonAlert, date: Date)] { [] }
    func removeDeliveredAlerts() {}
    var willReachGoogle: (() -> Void)?
    func register() { didReceiveRegistration?("ui-test") }
    func unregister() {}
    func deleteRegistration() async -> Bool { true }
}

private struct UITestSeasonAlertsServer: SeasonAlertsServing {
    let isOffline: Bool

    func set(_: SeasonAlertsRegistration, for _: String, if _: @escaping @MainActor @Sendable () -> Bool) async throws { try answer() }
    func remove(deviceKey _: String) async throws { try answer() }

    private func answer() throws {
        if isOffline { throw SeasonAlertsError.noAnswer }
    }
}

private struct UITestSeasonAlertsKeys: SeasonAlertsKeyStoring {
    let suite: String

    func load() throws -> SeasonAlertsKeys? {
        try UserDefaults(suiteName: suite)?.data(forKey: "keys").map { try JSONDecoder().decode(SeasonAlertsKeys.self, from: $0) }
    }

    func save(_ keys: SeasonAlertsKeys) throws {
        UserDefaults(suiteName: suite)?.set(try JSONEncoder().encode(keys), forKey: "keys")
    }
}
#endif

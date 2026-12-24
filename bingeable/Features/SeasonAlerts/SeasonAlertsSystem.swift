import FirebaseMessaging
import UIKit
import UserNotifications

/// What the person answered to the iPhone's own question about notifications.
enum NotificationPermission: Equatable {
    case allowed, denied, notAsked
}

/// The device's notifications: permission, and what is on the lock screen.
@MainActor
protocol NotificationCenterServing: AnyObject {
    func permission() async -> NotificationPermission
    /// Shows the iPhone's question. It only ever appears once per install.
    func askForPermission() async
    func deliveredAlerts() async -> [(alert: SeasonAlert, date: Date)]
    func removeDeliveredAlerts()
}

/// Lets the server reach this device.
@MainActor
protocol PushRegistering: AnyObject {
    /// Called with the ID to send to, whenever there is a new one.
    var didReceiveRegistration: ((String) -> Void)? { get set }
    /// Asks Apple, then Google, for that ID.
    func register()
    func unregister()
    /// Called just before Google hears of this device.
    var willReachGoogle: (() -> Void)? { get set }
    /// Has Google delete that ID. Returns whether it did.
    func deleteRegistration() async -> Bool
}

/// The real thing. It asks Apple and Google for nothing before `register()`. Firebase itself may
/// look up its servers when the app opens, and clears what an earlier install had left with Google.
@MainActor
final class SeasonAlertsSystem: NSObject, NotificationCenterServing, PushRegistering {
    /// The app delegate hands it what iOS answers.
    static weak var current: SeasonAlertsSystem?

    var didReceiveRegistration: ((String) -> Void)?
    var willReachGoogle: (() -> Void)?
    /// Returns whether to show an alert that arrives while the app is open.
    private var didArrive: ((SeasonAlert, Date) -> Bool)?
    private var didTap: ((SeasonAlert, Date) -> Void)?

    private let center = UNUserNotificationCenter.current()
    private var isRegistering = false
    private var handToGoogle: ((Data) -> Void)?

    /// - Parameter handToGoogle: What to do with Apple's token instead of giving it to Google.
    init(handToGoogle: ((Data) -> Void)? = nil) {
        self.handToGoogle = handToGoogle
    }

    /// Has to be called before the app has finished launching, or iOS drops the tap that opened it.
    func start(for alerts: SeasonAlerts) {
        didArrive = { [weak alerts] in alerts?.alertDidArrive($0, at: $1) == true }
        didTap = { [weak alerts] in alerts?.alertWasTapped($0, at: $1) }
        Self.current = self
        center.delegate = self
    }

    // MARK: Notifications

    func permission() async -> NotificationPermission {
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral: .allowed
        case .notDetermined: .notAsked
        case .denied: .denied
        @unknown default: .denied
        }
    }

    func askForPermission() async {
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
    }

    func deliveredAlerts() async -> [(alert: SeasonAlert, date: Date)] {
        await center.deliveredNotifications().map { (SeasonAlert(data: $0.request.content.userInfo), $0.date) }
    }

    func removeDeliveredAlerts() {
        center.removeAllDeliveredNotifications()
    }

    // MARK: Registration

    func register() {
        isRegistering = true
        UIApplication.shared.registerForRemoteNotifications()
    }

    func unregister() {
        isRegistering = false
        UIApplication.shared.unregisterForRemoteNotifications()
    }

    func didRegister(deviceToken: Data) {
        // Handing Apple's token over makes Firebase contact Google, so not after `unregister()`.
        guard isRegistering, handToGoogle != nil || FirebaseBootstrap.isConfigured else { return }
        willReachGoogle?()
        if let handToGoogle { return handToGoogle(deviceToken) }
        let messaging = Messaging.messaging()
        messaging.delegate = self
        messaging.apnsToken = deviceToken
        messaging.token { [weak self] token, _ in
            Task { @MainActor [weak self] in self?.receive(token) }
        }
    }

    func deleteRegistration() async -> Bool {
        guard FirebaseBootstrap.isConfigured else { return false }
        // Firebase's own wait can be longer, and other calls are waiting for this one.
        let isDeleted = try? await CatalogTokenDeadline.value(within: .seconds(20)) { @MainActor in
            try await Messaging.messaging().deleteToken()
            return true
        }
        return isDeleted == true
    }

    /// Asks iOS to let the app finish something if it leaves the screen. Call the result when done.
    static func keepRunning() -> () -> Void {
        let extraTime = ExtraTime()
        extraTime.start()
        return extraTime.end
    }

    private final class ExtraTime {
        private var id = UIBackgroundTaskIdentifier.invalid

        func start() { id = UIApplication.shared.beginBackgroundTask { self.end() } }

        func end() {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
    }

    private func receive(_ token: String?) {
        guard isRegistering, let token else { return }
        didReceiveRegistration?(token)
    }
}

extension SeasonAlertsSystem: MessagingDelegate {
    nonisolated func messaging(_ messaging: Messaging, didReceiveRegistrationToken fcmToken: String?) {
        Task { @MainActor in self.receive(fcmToken) }
    }
}

extension SeasonAlertsSystem: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let alert = SeasonAlert(data: notification.request.content.userInfo)
        let date = notification.date
        return await MainActor.run { didArrive?(alert, date) == true ? [.banner, .list, .sound] : [] }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let isTap = response.actionIdentifier == UNNotificationDefaultActionIdentifier
        let alert = SeasonAlert(data: response.notification.request.content.userInfo)
        let date = response.notification.date
        // iOS calls this on the main thread, and wants the answer there too.
        MainActor.assumeIsolated {
            if isTap { didTap?(alert, date) }
        }
        completionHandler()
    }
}

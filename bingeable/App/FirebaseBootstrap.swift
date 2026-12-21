import Foundation

#if canImport(FirebaseCore)
import FirebaseCore
#endif
#if canImport(FirebaseAppCheck)
import FirebaseAppCheck
#endif

enum FirebaseBootstrap {
    private static var didAttemptConfigure = false
    private(set) static var isConfigured = false

#if DEBUG
    static var catalogProjectID: String? {
#if canImport(FirebaseCore)
        if isConfigured { return FirebaseApp.app()?.options.projectID }
#endif
        return nil
    }
#endif

    static func configureIfAvailable() {
        guard !didAttemptConfigure else {
            return
        }
        didAttemptConfigure = true

#if canImport(FirebaseCore)
        installAppCheckProvider()
        for candidate in configurationCandidates() {
            guard let path = Bundle.main.path(forResource: candidate, ofType: "plist") else {
                continue
            }

            if candidate == "GoogleService-Info" {
                FirebaseApp.configure()
                isConfigured = true
                return
            }

            if let options = FirebaseOptions(contentsOfFile: path) {
                FirebaseApp.configure(options: options)
                isConfigured = true
                return
            }

            NSLog("Firebase skipped: unable to parse %@.plist in app bundle.", candidate)
        }

        NSLog("Firebase skipped: no GoogleService-Info plist found in app bundle.")
#endif
    }

    /// App Check's provider must be set before `FirebaseApp.configure`.
    ///
    /// Debug builds use the debug provider. It prints this install's debug token to the
    /// console on first use; register it in the Firebase console for the dev project only.
    /// Never put a debug token in the repository, the scheme, Info.plist or code.
    ///
    /// Release builds use App Attest. The App Attest entitlement and a development team are
    /// added once the owner enrolls in the Apple Developer Program; until then App Attest
    /// can't issue tokens and catalog requests go out without the App Check header.
    private static func installAppCheckProvider() {
#if canImport(FirebaseAppCheck)
#if DEBUG
        AppCheck.setAppCheckProviderFactory(AppCheckDebugProviderFactory())
#else
        AppCheck.setAppCheckProviderFactory(CatalogAppAttestProviderFactory())
#endif
#endif
    }

    private static func configurationCandidates() -> [String] {
        let env = ProcessInfo.processInfo.environment
        if let explicit = env["FIREBASE_CONFIG_NAME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return [explicit, "GoogleService-Info", "GoogleService-Info-Dev", "GoogleService-Info-Prod"]
        }

#if DEBUG
        return ["GoogleService-Info", "GoogleService-Info-Dev", "GoogleService-Info-Prod"]
#else
        return ["GoogleService-Info", "GoogleService-Info-Prod", "GoogleService-Info-Dev"]
#endif
    }
}

#if canImport(FirebaseFirestore)
import FirebaseFirestore

extension FirebaseBootstrap {
    static let firestore: Firestore? = {
        guard isConfigured else { return nil }
        let db = Firestore.firestore()
#if DEBUG
        if AppConfiguration.firestoreUseEmulator {
            let settings = db.settings
            settings.host = "\(AppConfiguration.firestoreEmulatorHost):\(AppConfiguration.firestoreEmulatorPort)"
            settings.isSSLEnabled = false
            db.settings = settings
        }
#endif
        return db
    }()
}
#endif

#if canImport(FirebaseAppCheck)
/// Creates an App Attest provider for each Firebase app (Release builds).
nonisolated final class CatalogAppAttestProviderFactory: NSObject, AppCheckProviderFactory {
    func createProvider(with app: FirebaseApp) -> (any AppCheckProvider)? {
        AppAttestProvider(app: app)
    }
}
#endif

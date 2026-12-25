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

    /// The build copies the right project's file to `GoogleService-Info.plist`. Only Debug builds
    /// can ask for another one.
    private static func configurationCandidates() -> [String] {
#if DEBUG
        let env = ProcessInfo.processInfo.environment
        if let explicit = env["FIREBASE_CONFIG_NAME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return [explicit, "GoogleService-Info", "GoogleService-Info-Dev", "GoogleService-Info-Prod"]
        }

        return ["GoogleService-Info", "GoogleService-Info-Dev", "GoogleService-Info-Prod"]
#else
        return ["GoogleService-Info"]
#endif
    }
}

#if canImport(FirebaseFirestore)
import FirebaseFirestore
import os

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
        FirestoreCacheReset.performIfRequested { clearCache(of: db) }
        return db
    }()

    /// Clears Firestore's disk cache and waits for it. Call it only before `db` is first used:
    /// Firestore stops the app if its settings change after that.
    /// Firestore reports back on its callback queue, normally the main queue this blocks, so
    /// another queue takes the reply.
    static func clearCache(of db: Firestore, timeout: DispatchTimeInterval = .seconds(3)) -> Bool {
        let usualSettings = db.settings
        let settings = db.settings
        settings.dispatchQueue = DispatchQueue(label: "FirebaseBootstrap.clearCache")
        db.settings = settings
        defer { db.settings = usualSettings }

        let failed = OSAllocatedUnfairLock(initialState: false)
        let finished = DispatchSemaphore(value: 0)
        db.clearPersistence { @Sendable error in
            if error != nil { failed.withLock { $0 = true } }
            finished.signal()
        }
        return finished.wait(timeout: .now() + timeout) == .success && !failed.withLock { $0 }
    }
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

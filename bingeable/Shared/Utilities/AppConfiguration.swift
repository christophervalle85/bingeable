import Foundation

enum AppConfiguration {
    // Previews and tests always run Debug builds, so Release doesn't look for them.
    nonisolated static let isRunningInPreviewHost: Bool = {
#if DEBUG
        let environment = ProcessInfo.processInfo.environment
        return environment["XCODE_RUNNING_FOR_PLAYGROUNDS"] == "1"
            || environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
#else
        return false
#endif
    }()
    nonisolated static let isRunningUnderXCTest: Bool = {
#if DEBUG
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
#else
        return false
#endif
    }()

    /// A key for asking TMDB directly while developing. Release never has one: an app's contents
    /// are public.
    nonisolated static var tmdbAPIKey: String? {
#if DEBUG
        if let fromEnvironment = ProcessInfo.processInfo.environment["TMDB_API_KEY"], !fromEnvironment.isEmpty {
            return fromEnvironment
        }

        if let fromInfo = Bundle.main.object(forInfoDictionaryKey: "TMDBApiKey") as? String, !fromInfo.isEmpty {
            return fromInfo
        }
#endif

        return nil
    }

    // MARK: Settings links

    /// The privacy policy page, from the `PRIVACY_POLICY_URL` build setting. Nil until one is set.
    nonisolated static let privacyPolicyURL: URL? = httpsURL(
        linkSetting(infoKey: "PrivacyPolicyURL", debugEnvironmentKey: "PRIVACY_POLICY_URL")
    )

    /// The terms of use page, from the `TERMS_OF_USE_URL` build setting. Nil until one is set.
    nonisolated static let termsURL: URL? = httpsURL(
        linkSetting(infoKey: "TermsOfUseURL", debugEnvironmentKey: "TERMS_OF_USE_URL")
    )

    /// The address Contact support writes to, from the `SUPPORT_EMAIL` build setting. Nil until
    /// one is set.
    nonisolated static let supportEmail: String? = emailAddress(
        linkSetting(infoKey: "SupportEmail", debugEnvironmentKey: "SUPPORT_EMAIL")
    )

    /// The Info.plist value for a Settings link. In Debug builds a launch-environment value
    /// replaces it, so a link can be tried, or left empty to act as unset, without changing
    /// build settings.
    private nonisolated static func linkSetting(infoKey: String, debugEnvironmentKey: String) -> String? {
        let fromInfo = Bundle.main.object(forInfoDictionaryKey: infoKey) as? String
#if DEBUG
        return debugOverride(ProcessInfo.processInfo.environment[debugEnvironmentKey], of: fromInfo)
#else
        return fromInfo
#endif
    }

#if DEBUG
    /// An override that is present wins, even when empty; an absent one leaves the value alone.
    nonisolated static func debugOverride(_ override: String?, of value: String?) -> String? {
        override ?? value
    }
#endif

    /// A web address the app may open: `https` only, with a host and no sign-in details.
    /// Anything else, including an empty value, is treated as unset.
    nonisolated static func httpsURL(_ value: String?) -> URL? {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              raw.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else {
            return nil
        }
        return components.url
    }

    /// A plain `name@domain.tld` address. Anything else, including an empty value, is treated
    /// as unset, so nothing unexpected ends up in a `mailto:` link.
    nonisolated static func emailAddress(_ value: String?) -> String? {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.wholeMatch(of: /[A-Za-z0-9._%+\-]+@[A-Za-z0-9\-]+(\.[A-Za-z0-9\-]+)+/) != nil else {
            return nil
        }
        return raw
    }

    /// A `mailto:` link to `address` with a fixed subject. The body holds the app version and
    /// nothing else.
    nonisolated static func supportMailURL(address: String, versionText: String?) -> URL? {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = address
        var items = [URLQueryItem(name: "subject", value: "Bingeable support")]
        if let versionText, !versionText.isEmpty {
            // Mail bodies break lines with CRLF.
            items.append(URLQueryItem(name: "body", value: "\r\n\r\n\(versionText)"))
        }
        components.queryItems = items
        return components.url
    }

    nonisolated static let tmdbBaseURL = URL(string: "https://api.themoviedb.org/3")!
    nonisolated static let tmdbImageBaseURL = URL(string: "https://image.tmdb.org/t/p")!
    nonisolated static let discoverPreviewDataLoadingEnabled: Bool = {
#if DEBUG
        boolFlag(
            named: "DISCOVER_PREVIEW_DATA_LOADING",
            default: true
        )
#else
        return true
#endif
    }()
    nonisolated static let discoverPreviewUseFixtureRepository: Bool = {
#if DEBUG
        if isRunningInPreviewHost {
            return boolFlag(
                named: "DISCOVER_PREVIEW_USE_FIXTURE_REPOSITORY",
                default: true
            )
        }
#endif
        return false
    }()
    nonisolated static let discoverPreviewDetailHydrationEnabled: Bool = {
#if DEBUG
        if isRunningInPreviewHost {
            return boolFlag(
                named: "DISCOVER_PREVIEW_DETAIL_HYDRATION",
                default: false
            )
        }
#endif
        return true
    }()
    nonisolated static let discoverPreviewHeroEnabled: Bool = {
#if DEBUG
        if isRunningInPreviewHost {
            return boolFlag(
                named: "DISCOVER_PREVIEW_HERO",
                default: true
            )
        }
#endif
        return true
    }()
    nonisolated static let discoverPreviewHeroInteractiveEnabled: Bool = {
#if DEBUG
        if isRunningInPreviewHost {
            return boolFlag(
                named: "DISCOVER_PREVIEW_HERO_INTERACTIVE",
                default: false
            )
        }
#endif
        return true
    }()
    nonisolated static let discoverHeroAutoplayEnabled: Bool = {
#if DEBUG
        if isRunningInPreviewHost {
            return boolFlag(
                named: "DISCOVER_HERO_AUTOPLAY_IN_PREVIEW",
                default: false
            )
        }

        return boolFlag(
            named: "DISCOVER_HERO_AUTOPLAY",
            default: true
        )
#else
        return true
#endif
    }()
    nonisolated static let discoverHeroAutoplayIntervalSeconds: TimeInterval = {
#if DEBUG
        if isRunningInPreviewHost {
            return doubleFlag(
                named: "DISCOVER_HERO_AUTOPLAY_INTERVAL_PREVIEW_SECONDS",
                default: 14
            )
        }

        return doubleFlag(
            named: "DISCOVER_HERO_AUTOPLAY_INTERVAL_SECONDS",
            default: 6
        )
#else
        return 6
#endif
    }()
    nonisolated static let discoverHeroAutoplayIdleThresholdSeconds: TimeInterval = {
#if DEBUG
        if isRunningInPreviewHost {
            return doubleFlag(
                named: "DISCOVER_HERO_AUTOPLAY_IDLE_PREVIEW_SECONDS",
                default: 8
            )
        }

        return doubleFlag(
            named: "DISCOVER_HERO_AUTOPLAY_IDLE_SECONDS",
            default: 6
        )
#else
        return 6
#endif
    }()
    nonisolated static let discoverHeroAutoplayAnimationDurationSeconds: Double = {
#if DEBUG
        if isRunningInPreviewHost {
            return doubleFlag(
                named: "DISCOVER_HERO_AUTOPLAY_ANIMATION_PREVIEW_SECONDS",
                default: 1.1
            )
        }

        return doubleFlag(
            named: "DISCOVER_HERO_AUTOPLAY_ANIMATION_SECONDS",
            default: 0.95
        )
#else
        return 0.95
#endif
    }()
    nonisolated static let firebaseAuthUseEmulator: Bool = {
#if DEBUG
        boolFlag(named: "FIREBASE_AUTH_USE_EMULATOR", default: false)
#else
        return false
#endif
    }()
    nonisolated static let firebaseAuthEmulatorHost: String = {
#if DEBUG
        stringFlag(named: "FIREBASE_AUTH_EMULATOR_HOST", default: "127.0.0.1")
#else
        return "127.0.0.1"
#endif
    }()
    nonisolated static let firebaseAuthEmulatorPort: Int = {
#if DEBUG
        intFlag(named: "FIREBASE_AUTH_EMULATOR_PORT", default: 9099)
#else
        return 9099
#endif
    }()
    nonisolated static let firestoreUseEmulator: Bool = {
#if DEBUG
        boolFlag(named: "FIRESTORE_USE_EMULATOR", default: false)
#else
        return false
#endif
    }()
    nonisolated static let firestoreEmulatorHost: String = {
#if DEBUG
        stringFlag(named: "FIRESTORE_EMULATOR_HOST", default: "127.0.0.1")
#else
        return "127.0.0.1"
#endif
    }()
    nonisolated static let firestoreEmulatorPort: Int = {
#if DEBUG
        intFlag(named: "FIRESTORE_EMULATOR_PORT", default: 8080)
#else
        return 8080
#endif
    }()

    nonisolated static let functionsUseEmulator: Bool = {
#if DEBUG
        boolFlag(named: "FUNCTIONS_USE_EMULATOR", default: false)
#else
        return false
#endif
    }()

    nonisolated static let functionsEmulatorPort: Int = {
#if DEBUG
        intFlag(named: "FUNCTIONS_EMULATOR_PORT", default: 5001)
#else
        return 5001
#endif
    }()

    nonisolated static func makeURLCache() -> URLCache {
        URLCache(memoryCapacity: 50 * 1024 * 1024, diskCapacity: 250 * 1024 * 1024)
    }

    private nonisolated static func boolFlag(
        named key: String,
        default defaultValue: Bool,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        boolean(environment[key]) ?? defaultValue
    }

    nonisolated static func boolean(_ value: String?) -> Bool? {
        guard let rawValue = value?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        switch rawValue.lowercased() {
        case "1", "true", "yes", "on":
            return true
        case "0", "false", "no", "off":
            return false
        default:
            return nil
        }
    }

    private nonisolated static func doubleFlag(named key: String, default defaultValue: Double) -> Double {
        guard let rawValue = ProcessInfo.processInfo.environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawValue.isEmpty,
              let parsed = Double(rawValue),
              parsed.isFinite,
              parsed > 0 else {
            return defaultValue
        }

        return parsed
    }

    private nonisolated static func intFlag(named key: String, default defaultValue: Int) -> Int {
        guard let rawValue = ProcessInfo.processInfo.environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawValue.isEmpty,
              let parsed = Int(rawValue),
              parsed > 0 else {
            return defaultValue
        }

        return parsed
    }

    private nonisolated static func stringFlag(named key: String, default defaultValue: String) -> String {
        guard let rawValue = ProcessInfo.processInfo.environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawValue.isEmpty else {
            return defaultValue
        }

        return rawValue
    }
}

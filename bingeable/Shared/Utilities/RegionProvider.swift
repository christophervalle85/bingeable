import Combine
import Foundation

/// The region Where to watch is shown for. Read at request time, so a change applies to the
/// next lookup without a relaunch.
nonisolated protocol RegionProviding: Sendable {
    var regionCode: String { get }
}

/// The iPhone's own region, ignoring any choice made in the app.
nonisolated struct DeviceRegionProvider: RegionProviding {
    var regionCode: String {
        RegionPreference.deviceRegion
    }
}

/// A region that never changes, for previews and tests.
nonisolated struct FixedRegionProvider: RegionProviding {
    let regionCode: String
}

/// The region chosen in the app, if any, else the iPhone's region. Reads `UserDefaults` on
/// every call, so it follows `RegionSettings` without holding a reference to it.
/// `UserDefaults` is documented as thread-safe but not marked `Sendable`, hence `@unchecked`.
nonisolated struct StoredRegionProvider: RegionProviding, @unchecked Sendable {
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var regionCode: String {
        RegionPreference.storedOverride(in: defaults) ?? RegionPreference.deviceRegion
    }
}

/// Where the region choice is stored. Device-wide, not per account; no value means
/// "use the iPhone's region".
nonisolated enum RegionPreference {
    static let overrideKey = "region.override"

    static var deviceRegion: String {
        Locale.current.region?.identifier ?? ""
    }

    /// The stored choice when it is a valid alpha-2 code. Anything else counts as no choice.
    static func storedOverride(in defaults: UserDefaults) -> String? {
        defaults.string(forKey: overrideKey).flatMap(ShowDetailRefusal.validRegion)
    }
}

/// The region choice for the UI: which region Where to watch uses, and the countries a person
/// can pick from. Writes the key `StoredRegionProvider` reads.
@MainActor
final class RegionSettings: ObservableObject {
    nonisolated struct Country: Identifiable, Hashable, Sendable {
        let code: String
        let name: String

        var id: String { code }
    }

    /// The chosen region, or nil to use the iPhone's region.
    @Published private(set) var override: String?

    private let defaults: UserDefaults
    private let readDeviceRegion: () -> String
    private var localeObserver: AnyCancellable?

    init(
        defaults: UserDefaults = .standard,
        deviceRegion: @escaping () -> String = { RegionPreference.deviceRegion },
        notificationCenter: NotificationCenter = .default
    ) {
        self.defaults = defaults
        self.readDeviceRegion = deviceRegion
        override = RegionPreference.storedOverride(in: defaults)
        // The iPhone's region can change in Settings while the app runs; views that read
        // `effectiveRegion` then update too.
        localeObserver = notificationCenter.publisher(for: NSLocale.currentLocaleDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    /// The iPhone's region code. Can be empty, or a non-country code such as `419`.
    var deviceRegion: String { readDeviceRegion() }

    /// The region Where to watch uses.
    var effectiveRegion: String { override ?? deviceRegion }

    /// Stores `code` as the chosen region, or clears the choice when `code` is nil. Returns false
    /// and changes nothing when `code` isn't a valid alpha-2 region.
    @discardableResult
    func setOverride(_ code: String?) -> Bool {
        guard let code else {
            defaults.removeObject(forKey: RegionPreference.overrideKey)
            if override != nil { override = nil }
            return true
        }
        guard let region = ShowDetailRefusal.validRegion(code) else { return false }
        defaults.set(region, forKey: RegionPreference.overrideKey)
        if override != region { override = region }
        return true
    }

    /// Back to the iPhone's region. Used by the UI-test reset.
    func reset() {
        setOverride(nil)
    }

    /// The region's name in `locale`, falling back to the code.
    nonisolated static func name(for code: String, locale: Locale = .current) -> String {
        locale.localizedString(forRegionCode: code) ?? code
    }

    /// Groupings in `isoRegions` that have alpha-2 codes but aren't places anyone lives.
    nonisolated static let excludedGroupings: Set<String> = ["EU", "EZ", "UN", "QO", "ZZ"]

    /// Every pickable country: alpha-2 codes from `Locale.Region.isoRegions` (numeric area
    /// codes such as `419` are left out), named and sorted for `locale`.
    nonisolated static func countries(locale: Locale = .current) -> [Country] {
        Locale.Region.isoRegions
            .map(\.identifier)
            .filter { ShowDetailRefusal.validRegion($0) == $0 && !excludedGroupings.contains($0) }
            .map { Country(code: $0, name: name(for: $0, locale: locale)) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

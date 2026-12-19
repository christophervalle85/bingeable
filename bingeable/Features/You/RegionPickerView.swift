import SwiftUI

/// Picks the region Where to watch is shown for: the iPhone's own region, or any country.
struct RegionPickerView: View {
    @EnvironmentObject private var regionSettings: RegionSettings
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    /// Built once per screen; the list is a couple of hundred names.
    @State private var countries = RegionSettings.countries()

    private var filtered: [RegionSettings.Country] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return countries }
        return countries.filter {
            $0.name.localizedStandardContains(needle) || $0.code.caseInsensitiveCompare(needle) == .orderedSame
        }
    }

    private var deviceRegionLabel: String {
        let code = regionSettings.deviceRegion
        guard !code.isEmpty else { return "Use iPhone region" }
        return "Use iPhone region (\(RegionSettings.name(for: code)))"
    }

    var body: some View {
        List {
            if query.isEmpty {
                Section {
                    row(
                        title: deviceRegionLabel,
                        flag: RegionFlag.emoji(for: regionSettings.deviceRegion),
                        isSelected: regionSettings.override == nil,
                        identifier: "region-use-device"
                    ) {
                        regionSettings.reset()
                    }
                }
            }

            Section {
                ForEach(filtered) { country in
                    row(
                        title: country.name,
                        flag: RegionFlag.emoji(for: country.code),
                        isSelected: regionSettings.override == country.code,
                        identifier: "region-\(country.code)"
                    ) {
                        regionSettings.setOverride(country.code)
                    }
                }
            } header: {
                if query.isEmpty { Text(verbatim: "All countries") }
            }
        }
        .overlay {
            if filtered.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
        .scrollContentBackground(.hidden)
        .background(WatchGuide.paper.ignoresSafeArea())
        .foregroundStyle(WatchGuide.ink)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: Text(verbatim: "Search countries"))
        .navigationTitle(Text(verbatim: "Region"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbarBackground(WatchGuide.paper, for: .navigationBar)
        .accessibilityIdentifier("region-picker")
    }

    private func row(
        title: String,
        flag: String?,
        isSelected: Bool,
        identifier: String,
        select: @escaping () -> Void
    ) -> some View {
        Button {
            select()
            dismiss()
        } label: {
            HStack(spacing: 10) {
                if let flag {
                    Text(verbatim: flag).accessibilityHidden(true)
                }
                Text(verbatim: title)
                    .foregroundStyle(WatchGuide.ink)
                Spacer(minLength: 8)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(WatchGuide.green)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(isSelected ? WatchGuide.green.opacity(0.08) : Color.white.opacity(0.55))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }
}

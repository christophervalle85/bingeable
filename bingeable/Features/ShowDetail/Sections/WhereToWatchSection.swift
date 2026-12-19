import SwiftUI

/// Streaming services for the viewer's region, opened when listings exist.
struct ShowDetailWhereToWatchSection: View {
    @EnvironmentObject private var appContainer: AppContainer
    @EnvironmentObject private var regionSettings: RegionSettings
    @ObservedObject var viewModel: ShowDetailViewModel
    let selectedServices: Set<Int>
    @State private var watchExpansionOverride: Bool?

    private var watchExpanded: Bool {
        watchExpansionOverride ?? viewModel.whereToWatchStartsOpen
    }

    var body: some View {
        DisclosureGroup(isExpanded: Binding(get: { watchExpanded }, set: { watchExpansionOverride = $0 })) {
            VStack(alignment: .leading, spacing: 12) {
                if viewModel.isLoadingProviders {
                    ProgressView().accessibilityLabel("Checking streaming availability")
                } else if viewModel.providerLookupFailed {
                    Text("Availability couldn’t be checked.")
                    Button("Retry") {
                        Task { await viewModel.loadWatchAvailability(using: appContainer.showRepository, force: true) }
                    }
                } else if case let .regional(country, providers, _)? = viewModel.watchAvailability {
                    regionalProviders(country: country, providers: providers)
                } else if viewModel.watchAvailability == .unconfirmed {
                    Text(verbatim: WhereToWatchCopy.noListings(chosenRegion: regionSettings.override))
                } else {
                    ProgressView().accessibilityLabel("Checking streaming availability")
                }
            }
            .font(.footnote)
            .foregroundStyle(WatchGuide.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 12)
        } label: {
            ShowDetailSectionTitle("Where to watch")
                .accessibilityIdentifier("detail-providers-section")
        }
    }

    private func regionalProviders(country: String, providers: [WatchProvider]) -> some View {
        let name = Locale.current.localizedString(forRegionCode: country) ?? country
        let arranged = WatchServiceGrouping.arrange(providers, subscribedProviderIDs: selectedServices)
        return VStack(alignment: .leading, spacing: 10) {
            if arranged.services.isEmpty && arranged.tvProviders.isEmpty {
                Text("No subscription options listed for \(name).")
            } else {
                Text(name).fontWeight(.semibold)
                if !selectedServices.isEmpty, !arranged.services.contains(where: { $0.isYours(selectedServices) }) {
                    Text("None of your services are listed.")
                }
                ForEach(arranged.services) { group in
                    WatchServiceRow(group: group, isYours: group.isYours(selectedServices))
                }
                if !arranged.tvProviders.isEmpty {
                    Text("With a TV provider")
                        .padding(.top, 4)
                    ForEach(arranged.tvProviders) { group in
                        WatchServiceRow(group: group, isYours: false, muted: true)
                    }
                }
            }
            Text("Streaming data by JustWatch").font(.caption)
        }
    }
}

/// Copy for Where to watch when nothing is listed.
nonisolated enum WhereToWatchCopy {
    /// For a country picked in the You tab, names it; for the iPhone's own region, keeps the
    /// general wording, since that region may not be a country at all.
    static func noListings(chosenRegion: String?, locale: Locale = .current) -> String {
        guard let code = chosenRegion.flatMap(ShowDetailRefusal.validRegion) else {
            return "Streaming availability is unconfirmed for your region."
        }
        return "No streaming data for \(RegionSettings.name(for: code, locale: locale)) yet."
    }
}

/// A service with its logo (or its initial when there's no usable logo) and, when it applies,
/// "One of your services".
private struct WatchServiceRow: View {
    @ScaledMetric(relativeTo: .subheadline) private var logoSize = 32.0
    let group: WatchServiceGroup
    let isYours: Bool
    var muted = false

    var body: some View {
        HStack(spacing: 12) {
            logo
                .frame(width: logoSize, height: logoSize)
                .clipShape(RoundedRectangle(cornerRadius: logoSize * 0.22, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: logoSize * 0.22, style: .continuous)
                        .strokeBorder(WatchGuide.ink.opacity(0.1))
                }
                .opacity(muted ? 0.75 : 1)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(group.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(muted ? WatchGuide.muted : WatchGuide.ink)
                if isYours {
                    Text("One of your services").foregroundStyle(WatchGuide.green)
                }
                if !group.variantNames.isEmpty {
                    Text("Also listed: \(group.variantNames.formatted(.list(type: .and)))")
                        .font(.caption)
                }
            }
        }
        .frame(minHeight: 44, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("detail-provider-\(group.providerIDs.first ?? 0)")
    }

    @ViewBuilder
    private var logo: some View {
        if let path = group.logoPath {
            // 32 pt at up to 2x stays within TMDB's w92 logo size.
            WatchGuideArtwork(path: path, pixelWidth: 92)
        } else {
            ZStack {
                Rectangle().fill(WatchGuide.green.opacity(0.14))
                Text(group.name.prefix(1).uppercased())
                    .font(.system(.subheadline, design: .serif).weight(.semibold))
                    .foregroundStyle(WatchGuide.green)
            }
        }
    }
}

import SwiftUI

/// Streaming services for the viewer's region, opened when listings exist.
struct ShowDetailWhereToWatchSection: View {
    @EnvironmentObject private var appContainer: AppContainer
    @ObservedObject var viewModel: ShowDetailViewModel
    let selectedServices: Set<Int>
    @State private var watchExpansionOverride: Bool?

    private var watchExpanded: Bool {
        watchExpansionOverride ?? (viewModel.watchAvailability?.providers.isEmpty == false)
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
                } else if case let .regional(country, providers, link)? = viewModel.watchAvailability?.prioritizing(selectedServices) {
                    regionalProviders(country: country, providers: providers, link: link)
                } else if viewModel.watchAvailability == .unconfirmed {
                    Text("Streaming availability is unconfirmed for your region.")
                } else {
                    ProgressView().accessibilityLabel("Checking streaming availability")
                }
            }
            .font(.footnote)
            .foregroundStyle(WatchGuide.muted)
            .padding(.bottom, 12)
        } label: {
            ShowDetailSectionTitle("Where to watch")
                .accessibilityIdentifier("detail-providers-section")
        }
    }

    private func regionalProviders(country: String, providers: [WatchProvider], link: URL?) -> some View {
        let name = Locale.current.localizedString(forRegionCode: country) ?? country
        return VStack(alignment: .leading, spacing: 10) {
            if providers.isEmpty {
                Text("No subscription options listed for \(name).")
            } else {
                Text(name).fontWeight(.semibold)
                if !selectedServices.isEmpty, !providers.contains(where: { selectedServices.contains($0.id) }) {
                    Text("None of your services are listed.")
                }
                ForEach(providers) { provider in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(provider.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(WatchGuide.ink)
                        if selectedServices.contains(provider.id) {
                            Text("One of your services").foregroundStyle(WatchGuide.green)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("detail-provider-\(provider.id)")
                }
            }
            if let link {
                Link("View streaming options", destination: link).frame(minHeight: 44)
            }
            Text("Streaming data by JustWatch").font(.caption)
        }
    }
}

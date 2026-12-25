import SwiftUI

/// Sources and the "couldn't refresh" row at the end of the page.
struct ShowDetailFooterSection: View {
    @EnvironmentObject private var appContainer: AppContainer
    @ObservedObject var viewModel: ShowDetailViewModel

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    static func hasContent(_ viewModel: ShowDetailViewModel) -> Bool {
        viewModel.show.sampleSnapshotDate != nil || viewModel.detailLookupFailed
            || viewModel.show.networks?.isEmpty == false || viewModel.show.creators?.isEmpty == false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            credits
#if DEBUG
            if let sampleDate = viewModel.show.sampleSnapshotDate {
                Text("Sample catalog · \(sampleDate.formatted(date: .abbreviated, time: .omitted))")
                    .foregroundStyle(WatchGuide.muted)
            }
#endif
            if viewModel.detailLookupFailed {
                HStack {
                    Text("Show details couldn’t refresh.")
                        .foregroundStyle(WatchGuide.muted)
                    Spacer()
                    Button("Retry") {
                        Task {
                            // A 429 here extends the app-wide hold the Library shares.
                            viewModel.retryHold = appContainer.retryAfterHold
                            await viewModel.load(using: appContainer.showRepository, force: true)
                        }
                    }
                    .frame(minHeight: 44)
                }
            }
        }
        .font(.footnote)
    }

    /// Network and creators, when the detail lists them.
    @ViewBuilder
    private var credits: some View {
        let rows = [
            viewModel.show.networks.flatMap { $0.isEmpty ? nil : (label: $0.count == 1 ? "Network" : "Networks", value: ShowDetailPresentation.names($0.map(\.name))) },
            viewModel.show.creators.flatMap { $0.isEmpty ? nil : (label: "Created by", value: ShowDetailPresentation.names($0.map(\.name))) }
        ].compactMap { $0 }
        if !rows.isEmpty {
            if dynamicTypeSize.isAccessibilitySize {
                ForEach(rows, id: \.label) { row in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.label).foregroundStyle(WatchGuide.muted)
                        Text(row.value).foregroundStyle(WatchGuide.ink)
                    }
                    .accessibilityElement(children: .combine)
                }
            } else {
                Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 6) {
                    ForEach(rows, id: \.label) { row in
                        GridRow {
                            Text(row.label).foregroundStyle(WatchGuide.muted)
                            Text(row.value).foregroundStyle(WatchGuide.ink)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }
}

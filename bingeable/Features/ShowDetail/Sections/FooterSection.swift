import SwiftUI

/// Sources and the "couldn't refresh" row at the end of the page.
struct ShowDetailFooterSection: View {
    @EnvironmentObject private var appContainer: AppContainer
    @ObservedObject var viewModel: ShowDetailViewModel

    static func hasContent(_ viewModel: ShowDetailViewModel) -> Bool {
        viewModel.show.sampleSnapshotDate != nil || viewModel.detailLookupFailed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let sampleDate = viewModel.show.sampleSnapshotDate {
                Text("Sample catalog · \(sampleDate.formatted(date: .abbreviated, time: .omitted))")
                    .foregroundStyle(WatchGuide.muted)
            }
            if viewModel.detailLookupFailed {
                HStack {
                    Text("Show details couldn’t refresh.")
                        .foregroundStyle(WatchGuide.muted)
                    Spacer()
                    Button("Retry") {
                        Task { await viewModel.load(using: appContainer.showRepository, force: true) }
                    }
                    .frame(minHeight: 44)
                }
            }
        }
        .font(.footnote)
    }
}

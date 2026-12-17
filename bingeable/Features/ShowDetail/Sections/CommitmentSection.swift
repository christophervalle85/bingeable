import SwiftUI

/// Verified episodes and listed runtime for the seasons the status line describes.
struct ShowDetailCommitmentSection: View {
    @ObservedObject var viewModel: ShowDetailViewModel

    var body: some View {
        let seasons = viewModel.commitmentSeasons
        let runtimes = seasons.compactMap(\.runtimeMinutes)
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            if viewModel.show.status != .ended, let season = seasons.last {
                Text(seasons.count > 1 ? "Seasons 1–\(season.number)" : "Season \(season.number)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(WatchGuide.muted)
            }
            HStack(alignment: .top, spacing: 18) {
                metric(seasons.reduce(0) { $0 + $1.episodeCount }.formatted(), label: "Episodes")
                if runtimes.count == seasons.count {
                    let minutes = runtimes.reduce(0, +)
                    let duration = Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
                    metric(duration, label: "Listed runtime")
                }
            }
            Divider()
        }
    }

    private func metric(_ value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value).font(.system(.title2, design: .serif))
            Text(label).font(.caption).foregroundStyle(WatchGuide.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

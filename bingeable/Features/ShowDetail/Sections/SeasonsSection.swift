import SwiftUI

/// The collapsed season guide: verified seasons, then episodes by season.
struct ShowDetailSeasonGuideSection: View {
    @EnvironmentObject private var appContainer: AppContainer
    @ObservedObject var viewModel: ShowDetailViewModel

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 12) {
                if viewModel.releasedSeasons.isEmpty {
                    Text(viewModel.isCheckingDetails ? "Checking seasons…" : "No released seasons are listed.")
                        .font(.footnote)
                        .foregroundStyle(WatchGuide.muted)
                }
                ForEach(viewModel.verifiedSeasons) { season in
                    HStack(alignment: .firstTextBaseline) {
                        Text("Season \(season.number)")
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("\(season.episodeCount) episodes")
                            Text("Finale \(DateParsing.mediumDateFormatter.string(from: season.finale))")
                        }
                        .foregroundStyle(WatchGuide.muted)
                    }
                    .font(.footnote)
                }
                episodeExplorer
            }
            .padding(.bottom, 12)
        } label: {
            ShowDetailSectionTitle("Season guide")
        }
    }

    @ViewBuilder
    private var episodeExplorer: some View {
        if !viewModel.releasedSeasons.isEmpty {
            explorer
        }
    }

    private var explorer: some View {
        VStack(alignment: .leading, spacing: 8) {
            Menu {
                ForEach(viewModel.releasedSeasons) { season in
                    Button("Season \(season.seasonNumber)") {
                        Task { await viewModel.selectSeason(season.seasonNumber, using: appContainer.showRepository) }
                    }
                }
            } label: {
                Label("Episodes by season", systemImage: "list.bullet")
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 44)
            }
            .accessibilityLabel("Season selector")

            if let selected = viewModel.selectedSeasonNumber {
                Text("Season \(selected)")
                    .font(.caption.weight(.semibold))
                if viewModel.failedSeasons.contains(selected) {
                    Button("Retry episodes") {
                        Task { await viewModel.selectSeason(selected, using: appContainer.showRepository) }
                    }
                } else if let episodes = viewModel.seasonEpisodesByNumber[selected] {
                    let aired = episodes.filter { $0.airDate.map { $0 <= .now } == true }
                    if aired.isEmpty {
                        Text("No aired episodes are listed.").font(.footnote)
                    }
                    ForEach(aired) { episode in
                        if episode.overview.isEmpty {
                            episodeLabel(episode)
                        } else {
                            DisclosureGroup {
                                Text(episode.overview).font(.footnote).padding(.vertical, 6)
                            } label: {
                                episodeLabel(episode)
                            }
                        }
                    }
                } else {
                    ProgressView().accessibilityLabel("Loading episodes")
                }
            }
        }
    }

    private func episodeLabel(_ episode: ShowEpisode) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("E\(episode.episodeNumber)").foregroundStyle(WatchGuide.muted)
            Text(episode.name)
        }
        .font(.subheadline)
        .frame(minHeight: 44, alignment: .leading)
    }
}

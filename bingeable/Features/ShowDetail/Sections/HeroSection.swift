import SwiftUI

/// The cinematic cover: show image, title, genres, the one-line release status and Save.
struct ShowDetailHeroSection: View {
    @ScaledMetric(relativeTo: .largeTitle) private var titleSize = 48.0
    @ObservedObject var viewModel: ShowDetailViewModel
    @Binding var undo: ShowDetailShelfChange?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Spacer(minLength: 135)
            Text(viewModel.show.name)
                .font(.system(size: titleSize, weight: .regular, design: .serif))
                .tracking(-1.5)
                .accessibilityAddTraits(.isHeader)

            if !viewModel.show.genres.isEmpty {
                Text(viewModel.show.genres.prefix(2).map(\.name).joined(separator: ", "))
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.86))
            }

            Text(releaseDescription)
                .font(.subheadline.weight(.semibold))
            ShowDetailShelfControl(show: viewModel.show, undo: $undo)
                .padding(.top, 7)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: 640, minHeight: 400, alignment: .bottomLeading)
        .padding(.horizontal, 20)
        .padding(.bottom, 22)
        .frame(maxWidth: .infinity)
        .background {
            GeometryReader { proxy in
                WatchGuideArtwork(path: viewModel.heroArtworkPath, wide: true)
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .clipped()
                    .overlay {
                        LinearGradient(stops: [
                            .init(color: .black.opacity(0.13), location: 0),
                            .init(color: .black.opacity(0.38), location: 0.4),
                            .init(color: .black.opacity(0.94), location: 1)
                        ], startPoint: .top, endPoint: .bottom)
                    }
            }
            .accessibilityHidden(true)
        }
    }

    private var releaseDescription: String {
        let show = viewModel.show
        let seasons = Set(viewModel.verifiedSeasons.map(\.number))
        if viewModel.isFullSeries { return "The whole series is out." }
        let seasonFact = WatchGuideRelease.description(for: show, completedSeasons: seasons)
        let lifecycle: String?
        switch show.status {
        case .ended: lifecycle = "Ended"
        case .canceled: lifecycle = "Canceled"
        case .returningSeries, .inProduction: lifecycle = "Ongoing"
        case .planned, .pilot: lifecycle = "Upcoming"
        default: lifecycle = nil
        }
        if !seasons.isEmpty, let seasonFact {
            return [seasonFact, lifecycle].compactMap { $0 }.joined(separator: " · ")
        }
        if let next = show.nextEpisodeAirDate, next > .now {
            return "Next episode \(DateParsing.mediumDateFormatter.string(from: next))"
        }
        return [lifecycle, "Season readiness unconfirmed"].compactMap { $0 }.joined(separator: " · ")
    }
}

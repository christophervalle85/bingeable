import SwiftUI

/// The cinematic cover: show image, title, genres, the one-line release status and Save.
struct ShowDetailHeroSection: View {
    @ScaledMetric(relativeTo: .largeTitle) private var titleSize = 48.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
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

            // A fixed slot, so the cover never changes height when the status settles: one line,
            // or two reserved lines from xLarge, where one line would truncate. At accessibility
            // sizes it wraps freely rather than truncate.
            statusLineSlot(Text(releaseDescription))
                .font(.subheadline.weight(.semibold))
                .minimumScaleFactor(0.85)
                .contentTransition(reduceMotion ? .opacity : .numericText())
                .animation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.45), value: releaseDescription)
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

    @ViewBuilder
    private func statusLineSlot(_ text: Text) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            text.lineLimit(nil)
        } else if dynamicTypeSize >= .xLarge {
            text.lineLimit(2, reservesSpace: true)
        } else {
            text.lineLimit(1)
        }
    }

    private var releaseDescription: String {
        ShowDetailPresentation.statusLine(
            show: viewModel.show,
            verifiedSeasons: Set(viewModel.verifiedSeasons.map(\.number)),
            isFullSeries: viewModel.isFullSeries,
            isChecking: viewModel.isCheckingDetails
        )
    }
}

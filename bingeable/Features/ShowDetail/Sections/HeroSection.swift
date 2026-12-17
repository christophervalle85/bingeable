import NukeUI
import SwiftUI

/// The cover: the show's image edge to edge from the top of the screen (under the status and
/// navigation bars), then the title, one meta line (genres · release status) and Save.
struct ShowDetailHeroSection: View {
    @ScaledMetric(relativeTo: .largeTitle) private var titleSize = 46.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var viewModel: ShowDetailViewModel
    @Binding var undo: ShowDetailShelfChange?
    /// The whole cover's height, including the part under the bars.
    let coverHeight: CGFloat
    /// The status and navigation bars' height, which the image runs under.
    let topInset: CGFloat
    /// A pull-to-refresh is running; the system spinner is hidden behind the cover.
    var isRefreshing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(viewModel.show.name)
                .font(.system(size: titleSize, weight: .regular, design: .serif))
                .tracking(-1.2)
                .accessibilityAddTraits(.isHeader)

            // A fixed slot, so the cover never changes height when the status settles: two
            // reserved lines, enough for long genres and statuses. At accessibility sizes it
            // wraps freely rather than truncate.
            metaLineSlot(metaLine)
                .font(.subheadline)
                .contentTransition(reduceMotion ? .opacity : .numericText())
                .animation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.45), value: releaseDescription)

            ShowDetailShelfControl(show: viewModel.show, undo: $undo)
                .padding(.top, 4)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: 640, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.top, 32)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, minHeight: max(coverHeight - topInset, 0), alignment: .bottom)
        .background(alignment: .top) {
            GeometryReader { proxy in
                ShowDetailCoverArtwork(
                    path: viewModel.heroArtworkPath,
                    isBackdrop: viewModel.heroArtworkIsBackdrop,
                    size: CGSize(width: proxy.size.width, height: proxy.size.height + topInset),
                    topInset: topInset
                )
                .offset(y: -topInset)
            }
            .accessibilityHidden(true)
        }
        .overlay(alignment: .top) {
            if isRefreshing {
                ProgressView()
                    .tint(.white)
                    .padding(.top, 12)
                    // The system refresh control already announces the refresh.
                    .accessibilityHidden(true)
            }
        }
    }

    private var metaLine: Text {
        let genres = viewModel.show.genres.prefix(2).map(\.name).joined(separator: ", ")
        let status = Text(releaseDescription).fontWeight(.semibold).foregroundStyle(.white)
        guard !genres.isEmpty else { return status }
        return Text("\(Text(genres).foregroundStyle(.white.opacity(0.86))) · \(status)")
    }

    @ViewBuilder
    private func metaLineSlot(_ text: Text) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            text.lineLimit(nil)
        } else {
            text.lineLimit(2, reservesSpace: true)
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

/// The cover picture's source, shared by the cover and the collapsed navigation bar so both ask
/// for the same URL (the bar then comes from the memory cache, with no second download).
enum ShowDetailCoverImage {
    /// w1280 for a backdrop wider than 780 px; posters stay at w780, since TMDB serves w1280 for
    /// backdrops only. Nothing before the first real layout pass, when the width can be 0 and
    /// would otherwise start a w780 download and then a w1280 one.
    static func source(path: String?, isBackdrop: Bool, width: CGFloat, scale: CGFloat) -> WatchGuideArtwork.Source {
        guard width > 0 else { return .none }
        let pixelWidth = isBackdrop ? Int(width * scale) : 780
        return WatchGuideArtwork.source(path: path, wide: true, pixelWidth: pixelWidth)
    }
}

/// Behind the navigation bar once the cover has scrolled away: a blurred copy of the cover
/// picture, frosted with paper, so the cover looks like it collapsed into the bar. Frosted light
/// rather than darkened, because the status bar keeps dark text (the app runs in light mode).
struct ShowDetailCollapsedBarBackground: View {
    @Environment(\.displayScale) private var displayScale
    let path: String?
    let isBackdrop: Bool
    let width: CGFloat

    var body: some View {
        ZStack {
            WatchGuide.ink
            switch ShowDetailCoverImage.source(path: path, isBackdrop: isBackdrop, width: width, scale: displayScale) {
            case let .asset(name):
                blurred(Image(name))
            case let .remote(url):
                LazyImage(url: url) { state in
                    if let image = state.image { blurred(image) }
                }
            case .none:
                EmptyView()
            }
        }
        .clipped()
    }

    private func blurred(_ image: Image) -> some View {
        image
            .resizable()
            .scaledToFill()
            .blur(radius: 24, opaque: true)
            .overlay(WatchGuide.paper.opacity(0.6))
    }
}

/// The cover image. A 16:9 backdrop stretched over a tall cover would lose its sides (and the
/// people in them), so the sharp image keeps close to its own shape at the top and fades into a
/// blurred, darkened copy of itself that fills the rest of the cover behind the title.
private struct ShowDetailCoverArtwork: View {
    @Environment(\.displayScale) private var displayScale
    let path: String?
    let isBackdrop: Bool
    let size: CGSize
    let topInset: CGFloat

    /// How much taller than 16:9 the sharp image may be drawn; 1.3 keeps about 77% of a
    /// backdrop's width on a portrait phone.
    private static let backdropStretch: CGFloat = 1.3

    private var sharpHeight: CGFloat {
        guard isBackdrop else { return size.height }
        return min(size.height, size.width * 9 / 16 * Self.backdropStretch)
    }

    var body: some View {
        let source = ShowDetailCoverImage.source(path: path, isBackdrop: isBackdrop, width: size.width, scale: displayScale)
        ZStack(alignment: .top) {
            WatchGuide.ink
            switch source {
            case let .asset(name):
                layers(Image(name))
            case let .remote(url):
                // Nuke, like the rest of the app's artwork: a load cut off by navigation
                // recovers instead of leaving the cover blank.
                LazyImage(url: url) { state in
                    if let image = state.image {
                        layers(image)
                    }
                }
                .onDisappear(.lowerPriority)
            case .none:
                EmptyView()
            }
            // A light touch under the bars for the back button. The status bar keeps dark text
            // (the app runs in light mode), so a heavier scrim would hurt it on bright images.
            LinearGradient(colors: [.black.opacity(0.28), .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: topInset + 48)
            // Carries the title block.
            LinearGradient(stops: [
                .init(color: .clear, location: 0.35),
                .init(color: .black.opacity(0.55), location: 0.7),
                .init(color: .black.opacity(0.82), location: 1)
            ], startPoint: .top, endPoint: .bottom)
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    private func layers(_ image: Image) -> some View {
        ShowDetailCoverLayers(image: image, size: size, sharpHeight: sharpHeight)
    }
}

/// The blurred fill and the sharp image pinned to the top of the cover. Its own top-aligned
/// stack, because a container such as NukeUI's `LazyImage` lays its content out in a centring
/// stack, which would otherwise slide the sharp image down to the middle of the cover.
struct ShowDetailCoverLayers: View {
    let image: Image
    let size: CGSize
    let sharpHeight: CGFloat

    var body: some View {
        ZStack(alignment: .top) {
            image
                .resizable()
                .scaledToFill()
                .frame(width: size.width, height: size.height)
                .blur(radius: 36, opaque: true)
                .overlay(Color.black.opacity(0.3))
                .clipped()
            image
                .resizable()
                .scaledToFill()
                .frame(width: size.width, height: sharpHeight)
                .clipped()
                .mask {
                    LinearGradient(stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: 0.72),
                        .init(color: .clear, location: 1)
                    ], startPoint: .top, endPoint: .bottom)
                }
        }
        .frame(width: size.width, height: size.height, alignment: .top)
    }
}

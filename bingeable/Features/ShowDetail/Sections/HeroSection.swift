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
    /// The screen's width and height, which place the picture and the title.
    let viewport: CGSize
    /// A pull-to-refresh is running; the system spinner is hidden behind the cover.
    var isRefreshing = false

    private var geometry: ShowDetailCoverGeometry {
        ShowDetailCoverGeometry(
            width: viewport.width,
            topInset: topInset,
            viewportHeight: viewport.height,
            isBackdrop: viewModel.heroArtworkIsBackdrop
        )
    }

    var body: some View {
        let geometry = geometry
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
        // Low enough that most of a backdrop shows above the title.
        .padding(.top, max(32, geometry.titleMinTop - topInset))
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, minHeight: max(coverHeight - topInset, 0), alignment: .bottom)
        .background(alignment: .top) {
            GeometryReader { proxy in
                ShowDetailCoverArtwork(
                    path: viewModel.heroArtworkPath,
                    geometry: geometry,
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

/// Where the cover's sharp picture sits and how low the title block starts, in points from the
/// top of the screen.
///
/// A backdrop starts below the status and navigation bars, since the top of a backdrop is often
/// faces that the Dynamic Island and back button would cover; its blurred copy fills the strip
/// under the bars. The title then starts low enough that most of the picture stays clear above
/// it, up to a share of the screen so short phones still show the facts. A poster fills the
/// whole cover from the top.
struct ShowDetailCoverGeometry: Equatable {
    /// How much taller than 16:9 the sharp image may be drawn; 1.3 keeps about 77% of a
    /// backdrop's width on a portrait phone.
    static let backdropStretch: CGFloat = 1.3
    /// The share of the sharp backdrop kept clear of the title block.
    static let clearShare: CGFloat = 0.8
    /// The lowest the title may start, as a share of the screen's height.
    static let maxTitleTopShare: CGFloat = 0.42

    var width: CGFloat
    var topInset: CGFloat
    var viewportHeight: CGFloat
    var isBackdrop: Bool

    var imageTop: CGFloat { isBackdrop ? topInset : 0 }

    private var backdropHeight: CGFloat { width * 9 / 16 * Self.backdropStretch }

    /// The title block's top is at least this far down; 0 for a poster.
    var titleMinTop: CGFloat {
        guard isBackdrop else { return 0 }
        return min(imageTop + backdropHeight * Self.clearShare, viewportHeight * Self.maxTitleTopShare)
    }

    func sharpHeight(coverHeight: CGFloat) -> CGFloat {
        guard isBackdrop else { return coverHeight }
        return min(max(coverHeight - imageTop, 0), backdropHeight)
    }
}

/// The cover image. A 16:9 backdrop stretched over a tall cover would lose its sides (and the
/// people in them), so the sharp image keeps close to its own shape and fades into a blurred,
/// darkened copy of itself that fills the rest of the cover, under the bars and behind the title.
private struct ShowDetailCoverArtwork: View {
    @Environment(\.displayScale) private var displayScale
    let path: String?
    let geometry: ShowDetailCoverGeometry
    let size: CGSize
    let topInset: CGFloat

    private var isBackdrop: Bool { geometry.isBackdrop }
    private var sharpHeight: CGFloat { geometry.sharpHeight(coverHeight: size.height) }

    /// Where the title's darkening starts: a little above the title, never higher than 35%.
    private var shadeStart: CGFloat {
        guard size.height > 0 else { return 0.35 }
        return min(max(0.35, (geometry.titleMinTop - 80) / size.height), 0.6)
    }

    var body: some View {
        // w1280 exists for backdrops only; posters stay at w780. Before the first real layout
        // pass the width can be 0, which would start a w780 download and then a w1280 one.
        let pixelWidth = isBackdrop ? Int(size.width * displayScale) : 780
        let source = size.width > 0 ? WatchGuideArtwork.source(path: path, wide: true, pixelWidth: pixelWidth) : .none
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
                .init(color: .clear, location: shadeStart),
                .init(color: .black.opacity(0.55), location: max(0.7, shadeStart + 0.15)),
                .init(color: .black.opacity(0.82), location: 1)
            ], startPoint: .top, endPoint: .bottom)
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    private func layers(_ image: Image) -> some View {
        ShowDetailCoverLayers(image: image, size: size, sharpHeight: sharpHeight, imageTop: geometry.imageTop)
    }
}

/// The blurred fill and the sharp image placed `imageTop` from the top of the cover. Its own
/// top-aligned stack, because a container such as NukeUI's `LazyImage` lays its content out in a
/// centring stack, which would otherwise slide the sharp image down to the middle of the cover.
struct ShowDetailCoverLayers: View {
    let image: Image
    let size: CGSize
    let sharpHeight: CGFloat
    var imageTop: CGFloat = 0

    /// A sharp image that starts below the bars eases in from the blur instead of a hard edge.
    private var maskStops: [Gradient.Stop] {
        let fadeIn: [Gradient.Stop] = imageTop > 0
            ? [.init(color: .clear, location: 0), .init(color: .black, location: 0.12)]
            : [.init(color: .black, location: 0)]
        return fadeIn + [.init(color: .black, location: 0.72), .init(color: .clear, location: 1)]
    }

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
                    LinearGradient(stops: maskStops, startPoint: .top, endPoint: .bottom)
                }
                .padding(.top, imageTop)
        }
        .frame(width: size.width, height: size.height, alignment: .top)
    }
}

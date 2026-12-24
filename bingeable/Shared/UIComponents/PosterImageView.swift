import NukeUI
import SwiftUI

struct WatchGuideArtwork: View {
    enum Source: Equatable {
        case asset(String)
        case remote(URL)
        case none
    }

    let path: String?
    var wide = false
    /// The width to fetch, in pixels. Wide images use w780, or w1280 above 780 px; TMDB serves
    /// w1280 for backdrops only, so pass more than 780 only for a backdrop path.
    var pixelWidth = 500

    /// Bundled sample art, a TMDB URL for a valid path (see `ArtworkURL`), or nothing.
    static func source(path: String?, wide: Bool, pixelWidth: Int) -> Source {
        if let asset = sampleAsset(path: path, wide: wide) { return .asset(asset) }
        guard let url = ArtworkURL.remote(path: path, pixelWidth: pixelWidth, wide: wide) else { return .none }
        return .remote(url)
    }

    /// The bundled picture for a `sample:` path. Always nil in Release, which has no sample art.
    static func sampleAsset(path: String?, wide: Bool) -> String? {
#if DEBUG
        guard let path, path.hasPrefix("sample:") else { return nil }
        let asset = "sample-" + path.dropFirst("sample:".count)
        return wide ? asset + "-wide" : asset
#else
        return nil
#endif
    }

    var body: some View {
        switch Self.source(path: path, wide: wide, pixelWidth: pixelWidth) {
        case let .asset(name):
            Image(name).resizable().scaledToFill()
        case let .remote(url):
            LazyImage(url: url) { state in
                if let image = state.image {
                    image.resizable().scaledToFill()
                } else {
                    placeholder
                }
            }
            // A card that scrolls off keeps downloading at low priority instead of
            // cancelling. A rebuilt card is a new view whose load starts fresh,
            // sharing the download if it's still running, and an image view that
            // reappears after a failed load loads again (unlike AsyncImage).
            .onDisappear(.lowerPriority)
        case .none:
            placeholder
        }
    }

    private var placeholder: some View {
        ZStack {
            Rectangle().fill(WatchGuide.green.opacity(0.18))
            Image(systemName: "tv").foregroundStyle(WatchGuide.muted)
        }
    }
}

struct PosterImageView: View {
    @Environment(\.displayScale) private var displayScale
    let posterPath: String?
    var width: CGFloat = 64
    var height: CGFloat = 96

    var body: some View {
        WatchGuideArtwork(path: posterPath, pixelWidth: Int(width * min(displayScale, 2)))
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .accessibilityHidden(true)
    }
}

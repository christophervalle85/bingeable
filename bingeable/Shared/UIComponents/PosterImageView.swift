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

    static func source(path: String?, wide: Bool, pixelWidth: Int) -> Source {
        if let path, path.hasPrefix("sample:") {
            let asset = "sample-" + path.dropFirst("sample:".count)
            return .asset(wide ? asset + "-wide" : asset)
        }
        guard let path, !path.isEmpty else { return .none }
        let size = wide
            ? (pixelWidth > 780 ? "w1280" : "w780")
            : (pixelWidth <= 92 ? "w92" : pixelWidth <= 185 ? "w185" : pixelWidth <= 342 ? "w342" : "w500")
        return .remote(AppConfiguration.tmdbImageBaseURL.appendingPathComponent(size)
            .appendingPathComponent(path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))))
    }

    var body: some View {
        switch Self.source(path: path, wide: wide, pixelWidth: pixelWidth) {
        case let .asset(name):
            Image(name).resizable().scaledToFill()
        case let .remote(url):
            AsyncImage(url: url) { image in
                image.resizable().scaledToFill()
            } placeholder: { placeholder }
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

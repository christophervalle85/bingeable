import SwiftUI

struct WatchGuideArtwork: View {
    let path: String?
    var wide = false
    var pixelWidth = 500

    var body: some View {
        if let path, path.hasPrefix("sample:") {
            let asset = "sample-" + path.dropFirst("sample:".count)
            Image(wide ? asset + "-wide" : asset).resizable().scaledToFill()
        } else if let path, !path.isEmpty {
            let size = wide ? "w780" : (pixelWidth <= 92 ? "w92" : pixelWidth <= 185 ? "w185" : pixelWidth <= 342 ? "w342" : "w500")
            let url = AppConfiguration.tmdbImageBaseURL.appendingPathComponent(size)
                .appendingPathComponent(path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
            AsyncImage(url: url) { image in
                image.resizable().scaledToFill()
            } placeholder: { placeholder }
        } else {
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

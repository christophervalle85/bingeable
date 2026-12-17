import NukeUI
import SwiftUI

struct WatchGuideArtwork: View {
    let path: String?
    var wide = false
    var pixelWidth = 500

    var body: some View {
        if let path, path.hasPrefix("sample:") {
            let asset = "sample-" + path.dropFirst("sample:".count)
            Image(wide ? asset + "-wide" : asset).resizable().scaledToFill()
        } else if let url = ArtworkURL.remote(path: path, pixelWidth: pixelWidth, wide: wide) {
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

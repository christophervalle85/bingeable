import CoreImage
import CoreImage.CIFilterBuiltins
import Nuke
import SwiftUI
import UIKit

/// The colour of the cover's bottom edge, which the collapsed navigation bar takes on so the
/// cover appears to scroll straight into the bar.
///
/// The cover's bottom edge is the blurred picture under two black layers: `blurShade` over the
/// whole blur, then the title shade, `titleShadeAtEdge` at the very bottom. The bar repeats that
/// on the average colour of the picture's lower middle (the part the cover's bottom edge shows).
enum ShowDetailCoverTint {
    static let blurShade: CGFloat = 0.3
    static let titleShadeAtEdge: CGFloat = 0.82

    /// What's left of the picture's colour at the cover's bottom edge.
    static var edgeBrightness: CGFloat { (1 - blurShade) * (1 - titleShadeAtEdge) }

    /// How far the bar has taken on the cover colour, 0–1, for a scroll position. It builds up
    /// over the last `fadeDistance` points of the cover passing under the bar, while the cover's
    /// darkest edge is behind it, so there's no moment where the bar visibly switches. Rounded to
    /// 0.05 steps, so the bar redraws at most 20 times across the fade.
    static func barProgress(scrolled: CGFloat, coverHeight: CGFloat, fadeDistance: CGFloat = 80) -> CGFloat {
        guard coverHeight > 0, fadeDistance > 0 else { return 0 }
        let raw = (scrolled - (coverHeight - fadeDistance)) / fadeDistance
        return (min(max(raw, 0), 1) * 20).rounded() / 20
    }

    /// The bar colour for a picture, or nil if it can't be read.
    static func barColor(for image: UIImage) -> Color? {
        guard let average = averageOfLowerMiddle(image) else { return nil }
        return barColor(red: average.red, green: average.green, blue: average.blue)
    }

    static func barColor(red: CGFloat, green: CGFloat, blue: CGFloat) -> Color {
        Color(.sRGB, red: red * edgeBrightness, green: green * edgeBrightness, blue: blue * edgeBrightness)
    }

    /// Loads the cover's own picture (the same URL, so it normally comes from the memory cache)
    /// and returns its bar colour.
    static func barColor(for source: WatchGuideArtwork.Source) async -> Color? {
        switch source {
        case let .asset(name):
            return UIImage(named: name).flatMap(barColor(for:))
        case let .remote(url):
            guard let image = try? await ImagePipeline.shared.image(for: url) else { return nil }
            return barColor(for: image)
        case .none:
            return nil
        }
    }

    /// Blends in sRGB values as they are (no colour management), like SwiftUI's black layers.
    private static let context = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()])

    /// The average of the bottom quarter of the picture's middle half, 0–1 per channel.
    static func averageOfLowerMiddle(_ image: UIImage) -> (red: CGFloat, green: CGFloat, blue: CGFloat)? {
        guard let cgImage = image.cgImage else { return nil }
        let input = CIImage(cgImage: cgImage)
        let extent = input.extent
        // Core Image's origin is the bottom-left corner.
        let region = CGRect(
            x: extent.minX + extent.width * 0.25,
            y: extent.minY,
            width: extent.width * 0.5,
            height: extent.height * 0.25
        )
        let filter = CIFilter.areaAverage()
        filter.inputImage = input
        filter.extent = region
        guard let output = filter.outputImage else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        context.render(
            output,
            toBitmap: &pixel,
            rowBytes: 4,
            bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            format: .RGBA8,
            colorSpace: nil
        )
        return (CGFloat(pixel[0]) / 255, CGFloat(pixel[1]) / 255, CGFloat(pixel[2]) / 255)
    }
}

/// The cover picture's source, shared by the cover and the bar colour so both use one URL.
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

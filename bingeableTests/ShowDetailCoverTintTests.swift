import SwiftUI
import Testing
import UIKit
@testable import bingeable

@MainActor
struct ShowDetailCoverTintTests {
    @Test("The bar is the picture's colour darkened as much as the cover's bottom edge")
    func barMatchesTheCoverEdge() throws {
        let image = solid(UIColor(red: 200 / 255, green: 100 / 255, blue: 50 / 255, alpha: 1))
        let bar = try #require(ShowDetailCoverTint.barColor(for: image))
        let (red, green, blue) = components(bar)
        // 0.7 left after the blur's black layer, 0.18 after the title shade at the edge.
        let left = (1 - ShowDetailCoverTint.blurShade) * (1 - ShowDetailCoverTint.titleShadeAtEdge)
        #expect(abs(left - 0.126) < 0.001)
        #expect(abs(red - 200 / 255 * left) < 0.01)
        #expect(abs(green - 100 / 255 * left) < 0.01)
        #expect(abs(blue - 50 / 255 * left) < 0.01)
    }

    @Test("The colour comes from the bottom of the picture, which is what the cover's edge shows")
    func samplesTheBottom() throws {
        // Red on top, blue along the bottom quarter.
        let image = UIGraphicsImageRenderer(size: CGSize(width: 160, height: 90), format: format).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 160, height: 90))
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 66, width: 160, height: 24))
        }
        let average = try #require(ShowDetailCoverTint.averageOfLowerMiddle(image))
        #expect(average.blue > 0.95)
        #expect(average.red < 0.05)
    }

    @Test("The bar colour builds up over the cover's last 80 pt instead of switching at once")
    func barFadesInWithTheScroll() {
        func progress(_ scrolled: CGFloat) -> CGFloat {
            ShowDetailCoverTint.barProgress(scrolled: scrolled, coverHeight: 500)
        }
        #expect(progress(0) == 0)
        #expect(progress(420) == 0)      // the cover's last 80 pt start passing under the bar
        #expect(progress(460) == 0.5)
        #expect(progress(500) == 1)      // the cover's bottom edge reaches the bar's
        #expect(progress(900) == 1)
        #expect(progress(441) == 0.25)   // rounded to 0.05 steps
        #expect(ShowDetailCoverTint.barProgress(scrolled: 300, coverHeight: 0) == 0)  // before layout
    }

    @Test("The bar asks for the cover's own picture: w1280 backdrops, w780 posters, nothing before layout")
    func coverImageSource() {
        func size(_ source: WatchGuideArtwork.Source) -> String? {
            guard case let .remote(url) = source else { return nil }
            return url.deletingLastPathComponent().lastPathComponent
        }
        #expect(size(ShowDetailCoverImage.source(path: "/b.jpg", isBackdrop: true, width: 440, scale: 3)) == "w1280")
        #expect(size(ShowDetailCoverImage.source(path: "/p.jpg", isBackdrop: false, width: 440, scale: 3)) == "w780")
        #expect(ShowDetailCoverImage.source(path: "/b.jpg", isBackdrop: true, width: 0, scale: 3) == .none)
        #expect(ShowDetailCoverImage.source(path: "sample:arcane", isBackdrop: true, width: 440, scale: 3) == .asset("sample-arcane-wide"))
    }

    private var format: UIGraphicsImageRendererFormat {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        return format
    }

    private func solid(_ color: UIColor) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 16, height: 9), format: format).image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 16, height: 9))
        }
    }

    private func components(_ color: Color) -> (CGFloat, CGFloat, CGFloat) {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return (red, green, blue)
    }
}

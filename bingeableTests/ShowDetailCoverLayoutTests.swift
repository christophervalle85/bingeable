import SwiftUI
import Testing
import UIKit
@testable import bingeable

@MainActor
struct ShowDetailCoverLayoutTests {
    /// NukeUI's `LazyImage` lays out its content in a centring `ZStack`. Inside one, the sharp
    /// image must still sit at the top of the cover with the darkened blur below it.
    @Test("The sharp cover image stays at the top inside a centring container")
    func sharpImageIsPinnedToTop() throws {
        let size = CGSize(width: 60, height: 300)
        let white = Image(uiImage: UIGraphicsImageRenderer(size: CGSize(width: 16, height: 9)).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 16, height: 9))
        })
        let content = ZStack {
            ShowDetailCoverLayers(image: white, size: size, sharpHeight: 100)
        }
        .frame(width: size.width, height: size.height)

        let renderer = ImageRenderer(content: content)
        renderer.scale = 1
        let image = try #require(renderer.cgImage)

        // Sharp white image at the top; the blurred copy under a 30% black overlay below it.
        #expect(try brightness(of: image, x: 30, y: 5) > 240)
        #expect(try brightness(of: image, x: 30, y: 280) < 200)
    }

    @Test("The collapsed bar and the cover ask for one picture: w1280 backdrops, w780 posters, nothing before layout")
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

    /// The red channel of one pixel, 0–255.
    private func brightness(of image: CGImage, x: Int, y: Int) throws -> UInt8 {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try #require(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        // Draw the image so that pixel (x, y), counted from the top, lands on the 1×1 context.
        context.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
        return pixel[0]
    }
}

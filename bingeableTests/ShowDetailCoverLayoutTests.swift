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

    @Test("A lowered sharp image leaves the blur under the bars and starts below them")
    func loweredSharpImageStartsBelowTheBars() throws {
        let size = CGSize(width: 60, height: 300)
        let white = Image(uiImage: UIGraphicsImageRenderer(size: CGSize(width: 16, height: 9)).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 16, height: 9))
        })
        let content = ZStack {
            ShowDetailCoverLayers(image: white, size: size, sharpHeight: 100, imageTop: 80)
        }
        .frame(width: size.width, height: size.height)

        let renderer = ImageRenderer(content: content)
        renderer.scale = 1
        let image = try #require(renderer.cgImage)

        #expect(try brightness(of: image, x: 30, y: 40) < 200)   // blur under the bars
        #expect(try brightness(of: image, x: 30, y: 120) > 240)  // sharp image below them
    }

    @Test("A backdrop starts below the bars and the title starts under most of it")
    func backdropGeometryOnAPortraitPhone() {
        // iPhone 17 Pro Max-like: 440 × 956 pt, about 106 pt of status and navigation bars.
        let geometry = ShowDetailCoverGeometry(width: 440, topInset: 106, viewportHeight: 956, isBackdrop: true)
        let backdrop = 440 * 9 / 16 * ShowDetailCoverGeometry.backdropStretch
        #expect(geometry.imageTop == 106)
        #expect(abs(geometry.titleMinTop - (106 + backdrop * ShowDetailCoverGeometry.clearShare)) < 0.01)
        #expect(geometry.sharpHeight(coverHeight: 700) == backdrop)
    }

    @Test("On a short phone the title never starts below 42% of the screen")
    func titleIsCappedOnShortPhones() {
        // iPhone SE-like: 375 × 667 pt.
        let geometry = ShowDetailCoverGeometry(width: 375, topInset: 64, viewportHeight: 667, isBackdrop: true)
        #expect(abs(geometry.titleMinTop - 667 * ShowDetailCoverGeometry.maxTitleTopShare) < 0.01)
    }

    @Test("A poster fills the cover from the top with no title constraint")
    func posterFillsTheCover() {
        let geometry = ShowDetailCoverGeometry(width: 440, topInset: 106, viewportHeight: 956, isBackdrop: false)
        #expect(geometry.imageTop == 0)
        #expect(geometry.titleMinTop == 0)
        #expect(geometry.sharpHeight(coverHeight: 574) == 574)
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

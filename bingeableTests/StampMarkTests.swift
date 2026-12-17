import SwiftUI
import Testing
import UIKit
@testable import bingeable

/// The header's stamp mark: its star is cut out, so the bar's own colour shows through in both
/// appearances, and the stamp itself uses the icon's rust (lighter in dark appearance).
@MainActor
struct StampMarkTests {
    private struct RGB: Equatable { let r: Int, g: Int, b: Int }

    private func render(_ scheme: ColorScheme, background: Color) throws -> (Int, Int) -> RGB {
        let size = 120
        let renderer = ImageRenderer(content:
            StampMark()
                .frame(width: CGFloat(size), height: CGFloat(size))
                .background(background)
                .environment(\.colorScheme, scheme)
        )
        renderer.scale = 1
        let image = try #require(renderer.cgImage)
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let context = try #require(CGContext(
            data: &pixels, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        return { x, y in
            // CGContext rows run bottom-up.
            let i = ((size - 1 - y) * size + x) * 4
            return RGB(r: Int(pixels[i]), g: Int(pixels[i + 1]), b: Int(pixels[i + 2]))
        }
    }

    private func close(_ a: RGB, _ b: RGB, tolerance: Int = 6) -> Bool {
        abs(a.r - b.r) <= tolerance && abs(a.g - b.g) <= tolerance && abs(a.b - b.b) <= tolerance
    }

    @Test("Light: the star shows the paper behind it; the stamp is the icon's rust")
    func lightCutOut() throws {
        let pixel = try render(.light, background: WatchGuide.paper)
        let paper = RGB(r: 242, g: 238, b: 226)
        #expect(close(pixel(60, 60), paper), "star centre: \(pixel(60, 60))")
        #expect(close(pixel(2, 2), paper), "outside the stamp: \(pixel(2, 2))")
        #expect(close(pixel(36, 36), RGB(r: 173, g: 66, b: 33)), "stamp panel: \(pixel(36, 36))")
    }

    @Test("Dark: the star shows the dark bar behind it; the stamp uses the lighter rust")
    func darkCutOut() throws {
        let pixel = try render(.dark, background: Color(red: 0.1, green: 0.1, blue: 0.1))
        let bar = RGB(r: 26, g: 26, b: 26)
        #expect(close(pixel(60, 60), bar), "star centre: \(pixel(60, 60))")
        #expect(close(pixel(36, 36), RGB(r: 214, g: 102, b: 64)), "stamp panel: \(pixel(36, 36))")
    }
}

import SwiftUI
import Testing
import UIKit
@testable import bingeable

/// The welcome screen's stamps overlap. The living room in front must not hide the moon on the
/// left stamp or the antenna on the right one, at any width the screen uses.
@MainActor
struct WelcomeArtworkTests {
    private struct RGB { let r: Int, g: Int, b: Int }

    /// Reads the colour at a point of a stamp, given in that stamp's own coordinates.
    private func render(width: CGFloat) throws -> (WelcomeArtwork.Stamp, CGPoint) -> RGB {
        let scale = 3
        let board = WelcomeArtwork.board
        // The view draws into the margins on both sides, so give them back before rendering.
        let renderer = ImageRenderer(content: WelcomeArtwork(width: width)
            .padding(.horizontal, WelcomeArtwork.margin)
            .background(WatchGuide.paper))
        renderer.scale = CGFloat(scale)
        let image = try #require(renderer.cgImage)
        let columns = image.width, rows = image.height
        var pixels = [UInt8](repeating: 0, count: columns * rows * 4)
        let context = try #require(CGContext(
            data: &pixels, width: columns, height: rows, bitsPerComponent: 8, bytesPerRow: columns * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: columns, height: rows))
        let fit = min(CGFloat(columns) / board.width, CGFloat(rows) / board.height)
        return { stamp, point in
            let onBoard = point.applying(stamp.transform)
            let x = Int(CGFloat(columns) / 2 + (onBoard.x - board.width / 2) * fit)
            let y = Int(CGFloat(rows) / 2 + (onBoard.y - board.height / 2) * fit)
            let i = (y * columns + x) * 4
            return RGB(r: Int(pixels[i]), g: Int(pixels[i + 1]), b: Int(pixels[i + 2]))
        }
    }

    private func close(_ a: RGB, _ b: RGB, tolerance: Int = 10) -> Bool {
        abs(a.r - b.r) <= tolerance && abs(a.g - b.g) <= tolerance && abs(a.b - b.b) <= tolerance
    }

    @Test("The moon and both ends of the antenna show beside the front stamp",
          arguments: [272, 327, 354, 392, 460] as [CGFloat])
    func nothingHidesTheMoonOrTheAntenna(width: CGFloat) throws {
        let pixel = try render(width: width)
        let sand = RGB(r: 236, g: 208, b: 160), ink = RGB(r: 37, g: 41, b: 33)

        // Along the crescent's bright edge, from its upper tip round to its lower one.
        for point in [CGPoint(x: 120, y: 71), CGPoint(x: 127, y: 82), CGPoint(x: 120, y: 95), CGPoint(x: 98, y: 99)] {
            #expect(close(pixel(.window, point), sand), "moon at \(point): \(pixel(.window, point))")
        }
        for point in [CGPoint(x: 64, y: 50), CGPoint(x: 118, y: 48), CGPoint(x: 78, y: 66), CGPoint(x: 104, y: 65)] {
            #expect(close(pixel(.television, point), ink), "antenna at \(point): \(pixel(.television, point))")
        }
        // The cat, so a blank picture or a hidden front stamp fails too.
        for point in [CGPoint(x: 97, y: 146), CGPoint(x: 110, y: 145)] {
            #expect(close(pixel(.livingRoom, point), ink), "cat at \(point): \(pixel(.livingRoom, point))")
        }
    }
}

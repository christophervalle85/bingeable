import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
@testable import bingeable

enum ProfileTestSupport {
    static func isolatedDefaults() -> UserDefaults {
        let suiteName = "ProfileTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    static func temporaryPhotoStore() -> ProfilePhotoStore {
        ProfilePhotoStore(directory: FileManager.default.temporaryDirectory
            .appending(path: "ProfilePhotoTests-\(UUID().uuidString)", directoryHint: .isDirectory))
    }

    @MainActor
    static func makeStore() -> ProfileSettingsStore {
        ProfileSettingsStore(defaults: isolatedDefaults(), photoStore: temporaryPhotoStore())
    }

    /// A solid image encoded as `type`, optionally carrying a GPS location in its metadata.
    static func image(width: Int, height: Int, type: UTType = .jpeg, withLocation: Bool = false) -> Data {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = context.makeImage()!
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil)!
        var properties: [CFString: Any] = [:]
        if withLocation {
            properties[kCGImagePropertyGPSDictionary] = [
                kCGImagePropertyGPSLatitude: 37.33,
                kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 122.03,
                kCGImagePropertyGPSLongitudeRef: "W"
            ]
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        CGImageDestinationFinalize(destination)
        return output as Data
    }

    static func hasLocation(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return false
        }
        return properties[kCGImagePropertyGPSDictionary] != nil
    }

    @MainActor
    static func waitUntil(timeout: Duration = .seconds(3), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }
}

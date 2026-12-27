import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Decodes, resizes and re-encodes profile photos. Every output is a fresh
/// square JPEG without the source's metadata.
nonisolated enum ProfilePhotoCodec {
    /// Side of the copy shown on this device.
    static let displayPixelSize = 512
    /// Side of the copy stored with the account.
    static let uploadPixelSize = 256
    /// Largest account photo accepted, matching the Firestore rules.
    static let maxUploadBytes = 204_800
    /// Largest side a downloaded photo may declare before it is decoded.
    static let maxDownloadedPixelSide = 4096
    /// Largest photo library file read for a new photo.
    static let maxPickedBytes = 60_000_000
    static let maxPickedPixelSide = 20_000

    enum Failure: Error, Equatable {
        case tooLarge
        case notAnImage
        case notJPEG
        case encodingFailed
    }

    /// A square JPEG at most `side` pixels wide, cropped from the center of any image ImageIO reads.
    static func squareJPEG(from data: Data, side: Int, maxPixelSide: Int) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let size = declaredPixelSize(of: source) else {
            throw Failure.notAnImage
        }
        guard size.width <= maxPixelSide, size.height <= maxPixelSide else { throw Failure.tooLarge }

        // Size the thumbnail so its short side covers the square, then crop.
        let shortSide = max(1, min(size.width, size.height))
        let longSide = max(size.width, size.height)
        let scaledLongSide = Int((Double(min(side, shortSide)) * Double(longSide) / Double(shortSide)).rounded(.up))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, scaledLongSide)
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw Failure.notAnImage
        }
        let cropSide = min(thumbnail.width, thumbnail.height, side)
        let crop = CGRect(
            x: (thumbnail.width - cropSide) / 2,
            y: (thumbnail.height - cropSide) / 2,
            width: cropSide,
            height: cropSide
        )
        guard let square = thumbnail.cropping(to: crop) else { throw Failure.encodingFailed }
        return try encodeJPEG(square, quality: 0.85)
    }

    /// The upload copy: 256 px, re-encoded at lower quality until it fits the rules' size cap.
    static func uploadJPEG(from data: Data) throws -> Data {
        let square = try squareJPEG(from: data, side: uploadPixelSize, maxPixelSide: maxPickedPixelSide)
        if square.count <= maxUploadBytes { return square }
        guard let source = CGImageSourceCreateWithData(square as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw Failure.encodingFailed
        }
        for quality in [0.6, 0.4, 0.2] {
            let smaller = try encodeJPEG(image, quality: quality)
            if smaller.count <= maxUploadBytes { return smaller }
        }
        throw Failure.tooLarge
    }

    /// Checks a photo downloaded from the account before any full decode, then
    /// returns a re-encoded copy of at most 256 px.
    static func validatedDownload(_ data: Data) throws -> Data {
        guard data.count <= maxUploadBytes else { throw Failure.tooLarge }
        guard data.starts(with: [0xFF, 0xD8, 0xFF]) else { throw Failure.notJPEG }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source) as String?,
              type == UTType.jpeg.identifier else {
            throw Failure.notJPEG
        }
        return try squareJPEG(from: data, side: uploadPixelSize, maxPixelSide: maxDownloadedPixelSide)
    }

    static func pixelSize(of data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return declaredPixelSize(of: source)
    }

    private static func declaredPixelSize(of source: CGImageSource) -> (width: Int, height: Int)? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else {
            return nil
        }
        return (width, height)
    }

    private static func encodeJPEG(_ image: CGImage, quality: Double) throws -> Data {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw Failure.encodingFailed
        }
        // Only the pixels are written: no EXIF, GPS or other source metadata.
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw Failure.encodingFailed }
        return output as Data
    }
}

/// Profile photo files on this device, in Application Support/ProfilePhotos.
///
/// File names are `<sha256 of the scope's storage key>-<uuid>.jpg`, so an
/// account's ID never appears in a path.
nonisolated struct ProfilePhotoStore: Sendable {
    let directory: URL

    init(directory: URL? = nil) {
        self.directory = directory ?? URL.applicationSupportDirectory.appending(path: "ProfilePhotos", directoryHint: .isDirectory)
    }

    static func fileNamePrefix(for scope: ProfileScopeKey) -> String {
        fileNamePrefix(forStorageKey: scope.storageKey)
    }

    private static func fileNamePrefix(forStorageKey key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func isValidFileName(_ name: String, for scope: ProfileScopeKey) -> Bool {
        let prefix = Self.fileNamePrefix(for: scope) + "-"
        guard name.hasPrefix(prefix), name.hasSuffix(".jpg") else { return false }
        let id = name.dropFirst(prefix.count).dropLast(".jpg".count)
        return UUID(uuidString: String(id)) != nil
    }

    func url(forFileName name: String) -> URL {
        directory.appending(path: name, directoryHint: .notDirectory)
    }

    /// Resizes a photo chosen on this device to 512 px and writes it. Returns the new file name.
    @concurrent
    func storePickedPhoto(_ data: Data, for scope: ProfileScopeKey) async throws -> String {
        guard data.count <= ProfilePhotoCodec.maxPickedBytes else { throw ProfilePhotoCodec.Failure.tooLarge }
        let jpeg = try ProfilePhotoCodec.squareJPEG(
            from: data,
            side: ProfilePhotoCodec.displayPixelSize,
            maxPixelSide: ProfilePhotoCodec.maxPickedPixelSide
        )
        return try write(jpeg, for: scope)
    }

    /// Validates a photo downloaded from the account and writes a re-encoded copy.
    @concurrent
    func storeDownloadedPhoto(_ data: Data, for scope: ProfileScopeKey) async throws -> String {
        let jpeg = try ProfilePhotoCodec.validatedDownload(data)
        return try write(jpeg, for: scope)
    }

    /// The 256 px copy of a stored photo to send to the account.
    @concurrent
    func uploadData(forFileName name: String, scope: ProfileScopeKey) async throws -> Data {
        guard isValidFileName(name, for: scope) else { throw CocoaError(.fileNoSuchFile) }
        let data = try Data(contentsOf: url(forFileName: name))
        return try ProfilePhotoCodec.uploadJPEG(from: data)
    }

    func delete(fileName name: String) {
        guard !name.contains("/"), name.hasSuffix(".jpg") else { return }
        try? FileManager.default.removeItem(at: url(forFileName: name))
    }

    func deleteAll(for scope: ProfileScopeKey) {
        deleteAll(forStorageKey: scope.storageKey)
    }

    /// Returns whether no photo is left under the key. False if the folder can't be read.
    @discardableResult
    func deleteAll(forStorageKey key: String) -> Bool {
        let prefix = Self.fileNamePrefix(forStorageKey: key) + "-"
        for name in fileNames() where name.hasPrefix(prefix) {
            delete(fileName: name)
        }
        do {
            return try !FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasPrefix(prefix) }
        } catch {
            // The folder is made with the first photo.
            return (error as? CocoaError)?.code == .fileReadNoSuchFile
        }
    }

    func deleteAllFiles() {
        try? FileManager.default.removeItem(at: directory)
    }

    func fileNames() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    }

    private func write(_ jpeg: Data, for scope: ProfileScopeKey) throws -> String {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = "\(Self.fileNamePrefix(for: scope))-\(UUID().uuidString).jpg"
        try jpeg.write(to: url(forFileName: name), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return name
    }
}

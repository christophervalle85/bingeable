import Foundation

/// Builds TMDB image URLs from the poster and backdrop paths we store.
nonisolated enum ArtworkURL {
    private static let allowedExtensions: Set<String> = ["jpg", "jpeg", "png", "webp"]

    /// nil for nil, empty, `sample:` or invalid paths.
    static func remote(path: String?, pixelWidth: Int, wide: Bool) -> URL? {
        guard let path, isValidPath(path) else { return nil }
        return AppConfiguration.tmdbImageBaseURL
            .appending(path: sizeBucket(pixelWidth: pixelWidth, wide: wide))
            .appending(path: String(path.dropFirst()))
    }

    /// The TMDB size bucket for a requested width in pixels.
    ///
    /// w342 stretches 10% past 342 px so that small layout jitter around a 171 pt
    /// card doesn't flip the URL between w342 and w500 mid-load. Wide art above 780 px
    /// (Show Detail's full-width cover) gets w1280, which TMDB serves for backdrops only;
    /// w92 is for streaming-service logos.
    static func sizeBucket(pixelWidth: Int, wide: Bool) -> String {
        if wide { return pixelWidth > 780 ? "w1280" : "w780" }
        if pixelWidth <= 92 { return "w92" }
        if pixelWidth <= 185 { return "w185" }
        if pixelWidth <= 376 { return "w342" }
        return "w500"
    }

    /// The same rule the server applies (`functions/discover-page.js`):
    /// `^/[A-Za-z0-9_-]{1,160}\.(?:jpe?g|png|webp)$`, matched against the whole string.
    static func isValidPath(_ path: String) -> Bool {
        let bytes = Array(path.utf8)
        guard bytes.first == UInt8(ascii: "/"),
              let dot = bytes.lastIndex(of: UInt8(ascii: "."))
        else { return false }

        let name = bytes[1..<dot]
        let fileExtension = String(decoding: bytes[(dot + 1)...], as: UTF8.self)
        return (1...160).contains(name.count)
            && name.allSatisfy(isNameByte)
            && allowedExtensions.contains(fileExtension)
    }

    private static func isNameByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "a")...UInt8(ascii: "z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "_"), UInt8(ascii: "-"):
            return true
        default:
            return false
        }
    }
}

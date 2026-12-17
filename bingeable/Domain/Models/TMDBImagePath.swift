import Foundation

/// TMDB image paths, by the same rule as the catalog functions' `artwork()` check
/// (functions/discover-page.js): "/", 1–160 letters, digits, "_" or "-", then .jpg, .jpeg, .png
/// or .webp. Anything else (URLs, "..", SVG) is never requested. `ArtworkURL` uses this rule too.
nonisolated enum TMDBImagePath {
    static func isValid(_ path: String) -> Bool {
        path.wholeMatch(of: /\/[A-Za-z0-9_-]{1,160}\.(?:jpe?g|png|webp)/) != nil
    }

    /// The path when it's valid, otherwise nil.
    static func validated(_ path: String) -> String? {
        isValid(path) ? path : nil
    }
}

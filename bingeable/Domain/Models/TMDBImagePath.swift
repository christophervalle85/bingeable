import Foundation

/// TMDB image paths, by the same rule as the catalog functions' `artwork()` check
/// (functions/discover-page.js). The rule itself lives in `ArtworkURL.isValidPath`, which also
/// builds the image URLs, so the data layer and the image views can't drift apart.
nonisolated enum TMDBImagePath {
    static func isValid(_ path: String) -> Bool {
        ArtworkURL.isValidPath(path)
    }

    /// The path when it's valid, otherwise nil.
    static func validated(_ path: String) -> String? {
        isValid(path) ? path : nil
    }
}

import Foundation
import Testing
@testable import bingeable

/// R2 in docs/specs/artwork-loading-nuke.md: size buckets, URL shape and path validation for TMDB artwork.
@MainActor
struct ArtworkURLTests {
    private let validPath = "/abc123.jpg"

    // MARK: Size buckets

    @Test("Posters use w92 up to 92 px, w185 up to 185 px, w342 up to 376 px (342 + 10%), then w500", arguments: [
        (0, "w92"), (1, "w92"), (92, "w92"), (93, "w185"), (100, "w185"), (185, "w185"),
        (186, "w342"), (342, "w342"), (376, "w342"),
        (377, "w500"), (500, "w500"), (2000, "w500"),
    ])
    func posterBucket(pixelWidth: Int, expected: String) {
        #expect(ArtworkURL.sizeBucket(pixelWidth: pixelWidth, wide: false) == expected)
    }

    @Test("Wide artwork is w780 up to 780 px, then w1280", arguments: [
        (0, "w780"), (1, "w780"), (185, "w780"), (376, "w780"), (500, "w780"), (780, "w780"),
        (781, "w1280"), (1290, "w1280"), (2000, "w1280"),
    ])
    func wideBucket(pixelWidth: Int, expected: String) {
        #expect(ArtworkURL.sizeBucket(pixelWidth: pixelWidth, wide: true) == expected)
    }

    @Test("The poster URL switches bucket at the same edges", arguments: [
        (185, "w185"), (186, "w342"), (376, "w342"), (377, "w500"),
    ])
    func posterURLUsesBucket(pixelWidth: Int, expected: String) throws {
        let url = try #require(ArtworkURL.remote(path: validPath, pixelWidth: pixelWidth, wide: false))
        #expect(url.absoluteString == "https://image.tmdb.org/t/p/\(expected)/abc123.jpg")
    }

    @Test("The wide URL is w780 up to 780 px", arguments: [1, 185, 377, 780])
    func wideURLUsesW780(pixelWidth: Int) throws {
        let url = try #require(ArtworkURL.remote(path: validPath, pixelWidth: pixelWidth, wide: true))
        #expect(url.absoluteString == "https://image.tmdb.org/t/p/w780/abc123.jpg")
    }

    @Test("A wide URL above 780 px uses w1280", arguments: [781, 1290, 2000])
    func wideURLAbove780UsesW1280(pixelWidth: Int) throws {
        let url = try #require(ArtworkURL.remote(path: validPath, pixelWidth: pixelWidth, wide: true))
        #expect(url.absoluteString == "https://image.tmdb.org/t/p/w1280/abc123.jpg")
    }

    // MARK: URL shape

    @Test("A valid path becomes exactly https://image.tmdb.org/t/p/<bucket>/<file>, with no double slash")
    func validPathURL() throws {
        let url = try #require(ArtworkURL.remote(path: "/kxrtMFXbHPFwXqT2T7GjmGGbBmq.jpg", pixelWidth: 342, wide: false))

        #expect(url.absoluteString == "https://image.tmdb.org/t/p/w342/kxrtMFXbHPFwXqT2T7GjmGGbBmq.jpg")
        #expect(url.scheme == "https")
        #expect(url.host == "image.tmdb.org")
        #expect(url.path == "/t/p/w342/kxrtMFXbHPFwXqT2T7GjmGGbBmq.jpg")
        #expect(url.query == nil)
        #expect(url.fragment == nil)
        #expect(!url.absoluteString.dropFirst("https://".count).contains("//"))
    }

    @Test("The base URL is still AppConfiguration.tmdbImageBaseURL")
    func baseURLMatchesConfiguration() throws {
        let url = try #require(ArtworkURL.remote(path: validPath, pixelWidth: 185, wide: false))
        #expect(url.absoluteString.hasPrefix(AppConfiguration.tmdbImageBaseURL.absoluteString + "/"))
    }

    @Test("Each allowed extension is accepted and kept as written", arguments: ["/a.jpg", "/a.jpeg", "/a.png", "/a.webp"])
    func allowedExtensions(path: String) throws {
        #expect(ArtworkURL.isValidPath(path))
        let url = try #require(ArtworkURL.remote(path: path, pixelWidth: 500, wide: false))
        #expect(url.absoluteString == "https://image.tmdb.org/t/p/w500" + path)
    }

    @Test("Names may use letters, digits, underscore and hyphen, up to 160 characters", arguments: [
        "/A-z_09.png",
        "/" + String(repeating: "a", count: 160) + ".jpg",
        "/x.webp",
    ])
    func allowedNames(path: String) throws {
        #expect(ArtworkURL.isValidPath(path))
        let url = try #require(ArtworkURL.remote(path: path, pixelWidth: 185, wide: true))
        #expect(url.absoluteString == "https://image.tmdb.org/t/p/w780" + path)
    }

    @Test("The host is always image.tmdb.org over https, for every bucket and allowed path", arguments: [
        "/a.jpg", "/a.jpeg", "/a.png", "/a.webp", "/A-z_09.png",
    ], [false, true])
    func hostIsFixed(path: String, wide: Bool) throws {
        for pixelWidth in [1, 185, 186, 376, 377, 4000] {
            let url = try #require(ArtworkURL.remote(path: path, pixelWidth: pixelWidth, wide: wide))
            #expect(url.scheme == "https")
            #expect(url.host == "image.tmdb.org")
            #expect(url.user == nil && url.password == nil && url.port == nil)
        }
    }

    // MARK: No URL

    @Test("nil, empty and sample paths produce no URL", arguments: [nil, "", "sample:x", "sample:the-office"] as [String?])
    func missingOrSamplePath(path: String?) {
        #expect(ArtworkURL.remote(path: path, pixelWidth: 342, wide: false) == nil)
        #expect(ArtworkURL.remote(path: path, pixelWidth: 342, wide: true) == nil)
    }

    @Test("Paths outside the server rule produce no URL", arguments: [
        "/../x.jpg",                                   // traversal
        "/a.jpg?x=1",                                  // query
        "/a.jpg#f",                                    // fragment
        "https://evil.example/a.jpg",                  // absolute URL
        "//evil.example/a.jpg",                        // protocol-relative URL
        "a.jpg",                                       // no leading slash
        "/a.gif",                                      // extension not allowed
        "/a.JPG",                                      // the server rule is case-sensitive
        "/" + String(repeating: "a", count: 161) + ".jpg", // name longer than 160
        "/a b.jpg",                                    // space
        "/.jpg",                                       // empty name
        "/a.jpg.png",                                  // dot inside the name
        "/dir/a.jpg",                                  // nested path
        "/a.jpg/",                                     // trailing slash
        "/a.jpg\n",                                    // trailing newline (ICU `$` would accept it, JS does not)
        "/é.jpg",                                      // non-ASCII letter
        "/",                                           // slash only
    ])
    func invalidPath(path: String) {
        #expect(!ArtworkURL.isValidPath(path))
        #expect(ArtworkURL.remote(path: path, pixelWidth: 342, wide: false) == nil)
        #expect(ArtworkURL.remote(path: path, pixelWidth: 342, wide: true) == nil)
    }

    @Test("sample: paths are not valid remote paths")
    func samplePathIsNotValid() {
        #expect(!ArtworkURL.isValidPath("sample:the-office"))
        #expect(!ArtworkURL.isValidPath(""))
    }
}

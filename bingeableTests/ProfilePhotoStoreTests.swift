import Foundation
import Testing
import UniformTypeIdentifiers
@testable import bingeable

struct ProfilePhotoStoreTests {

    @Test("A picked photo is stored as a square JPEG of at most 512 px without location data")
    func pickedPhotoIsDownsampled() async throws {
        let photos = ProfileTestSupport.temporaryPhotoStore()
        let scope = ProfileScopeKey.signedIn("sam@example.com")
        let picked = ProfileTestSupport.image(width: 1600, height: 1200, withLocation: true)
        #expect(ProfileTestSupport.hasLocation(picked))

        let name = try await photos.storePickedPhoto(picked, for: scope)
        let stored = try Data(contentsOf: photos.url(forFileName: name))
        let size = try #require(ProfilePhotoCodec.pixelSize(of: stored))
        #expect(size.width == 512)
        #expect(size.height == 512)
        #expect(stored.starts(with: [0xFF, 0xD8, 0xFF]))
        #expect(!ProfileTestSupport.hasLocation(stored))
    }

    @Test("A small photo is cropped square and not enlarged")
    func smallPhotoIsNotUpscaled() async throws {
        let photos = ProfileTestSupport.temporaryPhotoStore()
        let name = try await photos.storePickedPhoto(ProfileTestSupport.image(width: 120, height: 300),
                                                     for: .signedIn("sam@example.com"))
        let size = try #require(ProfilePhotoCodec.pixelSize(of: Data(contentsOf: photos.url(forFileName: name))))
        #expect(size.width == 120)
        #expect(size.height == 120)
    }

    @Test("File names use a hash of the scope, never the email", arguments: [
        "sam@example.com",
        "../../Library/Preferences/evil@example.com",
        "a/b\\c:d*e?f\"g<h>i|j@example.com",
        "名前@例え.jp"
    ])
    func fileNamesHideTheEmail(_ email: String) async throws {
        let photos = ProfileTestSupport.temporaryPhotoStore()
        let scope = ProfileScopeKey.signedIn(email)
        let name = try await photos.storePickedPhoto(ProfileTestSupport.image(width: 20, height: 20), for: scope)

        #expect(!name.contains("/"))
        #expect(!name.contains("@"))
        #expect(!name.contains(email))
        #expect(name.hasPrefix(ProfilePhotoStore.fileNamePrefix(for: scope) + "-"))
        #expect(ProfilePhotoStore.fileNamePrefix(for: scope).count == 64)
        #expect(photos.isValidFileName(name, for: scope))
        #expect(!photos.isValidFileName(name, for: .signedIn("other@example.com")))
        #expect(photos.url(forFileName: name).deletingLastPathComponent().standardizedFileURL
                == photos.directory.standardizedFileURL)
    }

    @Test("Data that isn't an image is rejected")
    func rejectsNonImages() async {
        let photos = ProfileTestSupport.temporaryPhotoStore()
        await #expect(throws: ProfilePhotoCodec.Failure.self) {
            try await photos.storePickedPhoto(Data("not an image".utf8), for: .signedIn("sam@example.com"))
        }
        #expect(photos.fileNames().isEmpty)
    }

    @Test("The upload copy is 256 px and within the 200 KB limit")
    func uploadCopyIsSmall() async throws {
        let photos = ProfileTestSupport.temporaryPhotoStore()
        let scope = ProfileScopeKey.signedIn("sam@example.com")
        let name = try await photos.storePickedPhoto(ProfileTestSupport.image(width: 900, height: 900), for: scope)
        let upload = try await photos.uploadData(forFileName: name, scope: scope)
        let size = try #require(ProfilePhotoCodec.pixelSize(of: upload))
        #expect(size.width == 256)
        #expect(upload.count <= ProfilePhotoCodec.maxUploadBytes)
    }

    @Test("A downloaded JPEG is re-encoded at no more than 256 px")
    func acceptsValidDownload() async throws {
        let photos = ProfileTestSupport.temporaryPhotoStore()
        let scope = ProfileScopeKey.signedIn("sam@example.com")
        let download = ProfileTestSupport.image(width: 256, height: 256, withLocation: true)
        let name = try await photos.storeDownloadedPhoto(download, for: scope)
        let stored = try Data(contentsOf: photos.url(forFileName: name))
        #expect(ProfilePhotoCodec.pixelSize(of: stored)?.width == 256)
        #expect(!ProfileTestSupport.hasLocation(stored))
    }

    @Test("Downloaded photos must be small JPEGs with sane dimensions")
    func rejectsUnsafeDownloads() throws {
        let png = ProfileTestSupport.image(width: 64, height: 64, type: .png)
        #expect(throws: ProfilePhotoCodec.Failure.notJPEG) { try ProfilePhotoCodec.validatedDownload(png) }

        // JPEG magic bytes on something that isn't a JPEG.
        var disguised = Data([0xFF, 0xD8, 0xFF])
        disguised.append(png)
        #expect(throws: ProfilePhotoCodec.Failure.self) { try ProfilePhotoCodec.validatedDownload(disguised) }

        var oversized = ProfileTestSupport.image(width: 64, height: 64)
        oversized.append(Data(count: ProfilePhotoCodec.maxUploadBytes))
        #expect(throws: ProfilePhotoCodec.Failure.tooLarge) { try ProfilePhotoCodec.validatedDownload(oversized) }

        let huge = ProfileTestSupport.image(width: 5000, height: 8)
        #expect(huge.count <= ProfilePhotoCodec.maxUploadBytes)
        #expect(throws: ProfilePhotoCodec.Failure.tooLarge) { try ProfilePhotoCodec.validatedDownload(huge) }
    }

    @Test("Deleting by scope leaves other accounts' photos")
    func deleteByScope() async throws {
        let photos = ProfileTestSupport.temporaryPhotoStore()
        let image = ProfileTestSupport.image(width: 20, height: 20)
        _ = try await photos.storePickedPhoto(image, for: .signedIn("a@example.com"))
        let kept = try await photos.storePickedPhoto(image, for: .signedIn("b@example.com"))
        photos.deleteAll(for: .signedIn("a@example.com"))
        #expect(photos.fileNames() == [kept])
        photos.delete(fileName: "../\(kept)")
        #expect(photos.fileNames() == [kept])
    }
}

struct ProfileUsernameTests {

    @Test("Valid usernames", arguments: ["", "abc", "sam_99", "SAM_99", "  padded  ", "___", String(repeating: "a", count: 20)])
    func accepts(_ raw: String) {
        #expect(ProfileUsername.problem(with: raw) == nil)
    }

    @Test("Invalid usernames give a reason", arguments: [
        ("ab", ProfileUsername.Problem.tooShort),
        (String(repeating: "a", count: 21), .tooLong),
        ("sam.99", .invalidCharacters),
        ("sam 99", .invalidCharacters),
        ("sam-99", .invalidCharacters),
        ("sâm", .invalidCharacters),
        ("@sam", .invalidCharacters),
        ("ｓａｍ", .invalidCharacters)
    ])
    func rejects(_ raw: String, problem: ProfileUsername.Problem) {
        #expect(ProfileUsername.problem(with: raw) == problem)
        #expect(ProfileUsername.sanitized(raw).isEmpty)
    }

    @Test("Usernames are stored trimmed and lowercase")
    func normalizes() {
        #expect(ProfileUsername.sanitized("  Sam_99 ") == "sam_99")
    }
}

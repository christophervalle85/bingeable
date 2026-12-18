import Testing
@testable import bingeable

struct ProfileProviderLogoTests {
    @Test(arguments: ProfileProviderOption.curatedOptions)
    func everyServiceHasALoadableLogo(_ provider: ProfileProviderOption) {
        #expect(ArtworkURL.remote(path: provider.logoPath, pixelWidth: 185, wide: false) != nil)
    }

    @Test func logosAreDistinct() {
        let paths = ProfileProviderOption.curatedOptions.compactMap(\.logoPath)
        #expect(paths.count == ProfileProviderOption.curatedOptions.count)
        #expect(Set(paths).count == paths.count)
    }
}

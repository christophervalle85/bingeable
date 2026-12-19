import Testing
@testable import bingeable

struct RegionFlagTests {
    @Test("Alpha-2 codes in any case become flags", arguments: [("US", "🇺🇸"), ("in", "🇮🇳"), (" gb ", "🇬🇧")])
    func flagForCountry(code: String, flag: String) {
        #expect(RegionFlag.emoji(for: code) == flag)
    }

    @Test("Empty, numeric and longer codes have no flag", arguments: ["", "419", "USA", "U1"])
    func noFlagForOtherCodes(code: String) {
        #expect(RegionFlag.emoji(for: code) == nil)
    }
}

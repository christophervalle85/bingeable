import Foundation
import Testing
@testable import bingeable

/// Each streaming service once on Show Detail (spec §5.3).
struct WatchServiceGroupingTests {
    @Test("Netflix and Netflix Standard with Ads are one row")
    func netflixTiersMerge() {
        let groups = WatchServiceGrouping.groups(for: [
            provider(8, "Netflix", logo: "/netflix.jpg"),
            provider(1796, "Netflix Standard with Ads", logo: "/ads.jpg"),
            provider(337, "Disney Plus")
        ])

        #expect(groups.map(\.name) == ["Netflix", "Disney Plus"])
        #expect(groups[0].providerIDs == [8, 1796])
        #expect(groups[0].variantNames == ["Netflix Standard with Ads"])
        #expect(groups[0].logoPath == "/netflix.jpg")
    }

    @Test("HBO Max, its Amazon channel and the older Max ID are one row that matches a 384 subscription")
    func hboMaxMatchesAcrossIDs() {
        let listed = [provider(1825, "HBO Max Amazon Channel", logo: "/channel.jpg"), provider(1899, "HBO Max", logo: "/max.jpg")]
        let groups = WatchServiceGrouping.groups(for: listed)

        #expect(groups.count == 1)
        #expect(groups[0].name == "HBO Max")
        #expect(groups[0].providerIDs == [1825, 1899])
        #expect(groups[0].logoPath == "/max.jpg")
        #expect(groups[0].isYours([384]))
        #expect(!groups[0].isYours([8]))

        let withOld = WatchServiceGrouping.groups(for: [provider(384, "HBO Max"), provider(1899, "HBO Max")])
        #expect(withOld.map(\.providerIDs) == [[384, 1899]])
    }

    @Test("Tier and channel endings fall back to the base name, case-insensitively")
    func suffixFallback() {
        let groups = WatchServiceGrouping.groups(for: [
            provider(531, "Paramount Plus"),
            provider(1853, "Paramount Plus Apple TV Channel"),
            provider(582, "Paramount+ Amazon Channel"),
            provider(9001, "Peacock Premium"),
            provider(9002, "Peacock Premium WITH ADS"),
            provider(9003, "Starz Roku Premium Channel")
        ])

        #expect(groups.map(\.name) == ["Paramount Plus", "Paramount+", "Peacock Premium", "Starz"])
        #expect(groups[0].providerIDs == [531, 1853])
        #expect(groups[2].providerIDs == [9001, 9002])
    }

    @Test("Names are never merged by prefix")
    func noPrefixMatching() {
        let groups = WatchServiceGrouping.groups(for: [provider(2, "Apple TV"), provider(350, "Apple TV+")])
        #expect(groups.count == 2)
    }

    @Test("Spectrum On Demand goes under With a TV provider, and your services come first")
    func tvProviderAndOrdering() {
        let arranged = WatchServiceGrouping.arrange(
            [provider(486, "Spectrum On Demand"), provider(8, "Netflix"), provider(1899, "HBO Max"), provider(1796, "Netflix Standard with Ads")],
            subscribedProviderIDs: [384]
        )

        #expect(arranged.services.map(\.name) == ["HBO Max", "Netflix"])
        #expect(arranged.tvProviders.map(\.providerIDs) == [[486]])
        #expect(arranged.tvProviders.first?.isTVProviderLogin == true)
    }

    @Test("Only TMDB-shaped logo paths are requested")
    func logoPathShape() {
        #expect(WatchServiceGrouping.isValidLogoPath("/pbpMk2JmcoNnQwx5JGpXngfoWtp.jpg"))
        #expect(WatchServiceGrouping.isValidLogoPath("/a-b_c.png"))
        #expect(!WatchServiceGrouping.isValidLogoPath("pbpMk2.jpg"))
        #expect(!WatchServiceGrouping.isValidLogoPath("/../../etc.jpg"))
        #expect(!WatchServiceGrouping.isValidLogoPath("https://example.com/logo.jpg"))
        #expect(!WatchServiceGrouping.isValidLogoPath("/logo.gif"))

        let groups = WatchServiceGrouping.groups(for: [provider(8, "Netflix", logo: "/../x.jpg"), provider(1796, "Netflix Standard with Ads", logo: "/ok.jpg")])
        #expect(groups.first?.logoPath == "/ok.jpg")
        #expect(WatchServiceGrouping.groups(for: [provider(15, "Hulu", logo: "bad")]).first?.logoPath == nil)
    }

    @Test("A repeated ID is listed once")
    func duplicateIDs() {
        let groups = WatchServiceGrouping.groups(for: [provider(8, "Netflix"), provider(8, "Netflix")])
        #expect(groups.map(\.providerIDs) == [[8]])
    }

    private func provider(_ id: Int, _ name: String, logo: String? = nil) -> WatchProvider {
        WatchProvider(id: id, name: name, logoPath: logo)
    }
}

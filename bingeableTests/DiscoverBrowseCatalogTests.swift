import Foundation
import Testing
@testable import bingeable

@MainActor
struct DiscoverBrowseCatalogTests {
    private let drama = "genre-18"
    private let originalPublication = Date(timeIntervalSince1970: 1_796_356_800)

    @Test func coldManifestDoesNotReadPagesAndTheRailLoadsPastFortyEightShows() async throws {
        let source = Source(now: originalPublication)
        defer { source.cleanup() }
        try source.manifest(rows: [row(drama, count: 55, indexes: [1, 2, 3]), row("genre-35", count: 1, indexes: [4])])
        try source.page(drama, index: 0, hash: 1, IDs: Array(1...24))
        try source.page(drama, index: 1, hash: 2, IDs: Array(25...48))
        try source.page(drama, index: 2, hash: 3, IDs: Array(49...55), publishedAt: originalPublication.addingTimeInterval(-100))
        let repository = source.repository()
        let model = DiscoverBrowseViewModel(now: { source.now })
        await model.loadManifest(using: repository)
        let manifest = try #require(model.entry?.manifest)
        #expect(manifest.rows.map(\.id) == [drama, "genre-35"])
        #expect(source.reads == ["discover-v2"])

        for count in [24, 48, 55, 55] {
            await model.loadNextPage(in: drama, using: repository)
            #expect(model.cards(in: manifest.rows[0]).map(\.show.id) == Array(1...count))
        }
        #expect(source.reads == ["discover-v2"] + (0..<3).map { "browse-v2-genre-18-\($0)" })
    }

    @Test func duplicateAcrossPagesDoesNotReplaceExistingCardsAndTheNextPageCanBeRetried() async throws {
        let source = Source(now: originalPublication)
        defer { source.cleanup() }
        try source.manifest(rows: [row(drama, count: 25, indexes: [1, 2])])
        try source.page(drama, index: 0, hash: 1, IDs: Array(1...24))
        try source.page(drama, index: 1, hash: 2, IDs: [24])
        let repository = source.repository()
        let model = DiscoverBrowseViewModel(now: { source.now })
        await model.loadManifest(using: repository)
        let row = try #require(model.entry?.manifest.rows.first)
        await model.loadNextPage(in: drama, using: repository)
        await model.loadNextPage(in: drama, using: repository)
        #expect(model.cards(in: row).map(\.show.id) == Array(1...24))
        #expect(model.rowProgress(drama).errorMessage != nil)
        #expect(model.rowProgress(drama).nextPageIndex == 1)
        await model.loadNextPage(in: drama, using: repository)
        #expect(source.reads.count == 3)

        try source.page(drama, index: 1, hash: 2, IDs: [25])
        await model.loadNextPage(in: drama, using: repository, retry: true)
        #expect(model.cards(in: row).map(\.show.id) == Array(1...25))
        #expect(model.rowProgress(drama).errorMessage == nil)
        #expect(source.reads.count == 4)
    }

    @Test func offlineReopenUsesDiskAndExpiryWithholdsLegacyClaimsWithoutHidingGenrePosters() async throws {
        let source = Source(now: originalPublication)
        defer { source.cleanup() }
        let oldCard = legacyWholeSeries(60, observedAt: originalPublication.addingTimeInterval(-3 * 86_400))
        try source.manifest(rows: [row(drama, count: 1, indexes: [1])], featured: [oldCard])
        try source.page(drama, index: 0, hash: 1, cards: [oldCard], publishedAt: originalPublication.addingTimeInterval(-3 * 86_400))
        let initial = source.repository()
        let model = DiscoverBrowseViewModel(now: { source.now })
        await model.loadManifest(using: initial)
        await model.loadNextPage(in: drama, using: initial)
        let rows = try #require(model.entry?.manifest.rows)
        #expect(model.cards(in: rows[0]).first.flatMap(model.fact) == DiscoverCatalogCard.ReadinessFact(label: "Full series", isVerified: true))

        source.offline = true
        let offline = source.repository()
        let reopened = DiscoverBrowseViewModel(now: { source.now })
        await reopened.loadManifest(using: offline)
        await reopened.loadNextPage(in: drama, using: offline)
        #expect(source.reads == ["discover-v2", "browse-v2-genre-18-0"])
        #expect(reopened.cards(in: rows[0]).map(\.show.id) == [60])
        #expect(reopened.cards(in: rows[0]).first.flatMap(reopened.fact)?.label == "Full series")

        source.now = originalPublication.addingTimeInterval(DiscoverBrowseManifest.lease)
        await reopened.deadlineReached(using: offline)
        #expect(reopened.errorMessage != nil)
        #expect(!reopened.fallsBackToLegacy)
        #expect(reopened.cards(in: rows[0]).map(\.show.id) == [60])
        #expect(reopened.cards(in: rows[0]).first.flatMap(reopened.fact) == nil)
        let featured = try #require(reopened.entry?.manifest.featured.first)
        #expect(reopened.fact(for: featured) == nil)
    }

    @Test func anExpiredReadyPageStillLetsTheNextVerifiedPageLoad() async throws {
        let source = Source(now: originalPublication)
        defer { source.cleanup() }
        let justBeforeExpiry = originalPublication.addingTimeInterval(60)
        try source.manifest(rows: [row("ready", count: 25, indexes: [1, 2]), row(drama, count: 1, indexes: [3])])
        try source.page("ready", index: 0, hash: 1, cards: (1...24).map { verifiedCard($0, expiresAt: justBeforeExpiry) })
        try source.page("ready", index: 1, hash: 2, cards: [verifiedCard(25, expiresAt: originalPublication.addingTimeInterval(180))])
        try source.page(drama, index: 0, hash: 3, cards: [verifiedCard(7, expiresAt: justBeforeExpiry)])
        let repository = source.repository()
        let model = DiscoverBrowseViewModel(now: { source.now })
        await model.loadManifest(using: repository)
        let rows = try #require(model.entry?.manifest.rows)
        await model.loadNextPage(in: "ready", using: repository)
        await model.loadNextPage(in: drama, using: repository)
        #expect(model.cards(in: rows[0]).count == 24)
        #expect(model.deadlines.contains(justBeforeExpiry))
        source.now = justBeforeExpiry
        await model.deadlineReached(using: repository)
        #expect(model.cards(in: rows[0]).isEmpty)
        #expect(model.shouldShow(rows[0]))
        #expect(model.cards(in: rows[1]).map(\.show.id) == [7])
        #expect(model.cards(in: rows[1]).first.flatMap(model.fact) == nil)
        await model.loadNextPage(in: "ready", using: repository)
        #expect(model.cards(in: rows[0]).map(\.show.id) == [25])
        #expect(model.rowProgress("ready").nextPageIndex == 2)
        source.now = originalPublication.addingTimeInterval(180)
        await model.deadlineReached(using: repository)
        #expect(!model.shouldShow(rows[0]))
        #expect(model.shouldShow(rows[1]))
    }

    @Test func browseFactCarriesTheRunningStatusAndMutesAProvedZeroUntilTheDeadline() async throws {
        let source = Source(now: originalPublication)
        defer { source.cleanup() }
        let expiry = originalPublication.addingTimeInterval(60)
        let zero = evidence(whole: false, observedAt: originalPublication, expiresAt: expiry)
            .merging(["fullSeasons": [Int](), "fullSeasonCount": 0, "verifiedSeasonCount": 0, "watchThroughSeason": 0]) { _, new in new }
        try source.manifest(rows: [row(drama, count: 2, indexes: [1])])
        try source.page(drama, index: 0, hash: 1, cards: [verifiedCard(1, expiresAt: expiry), card(2).merging(["readiness": zero]) { _, new in new }])
        let repository = source.repository()
        let model = DiscoverBrowseViewModel(now: { source.now })
        await model.loadManifest(using: repository)
        let row = try #require(model.entry?.manifest.rows.first)
        await model.loadNextPage(in: drama, using: repository)
        #expect(model.cards(in: row).map { model.fact(for: $0) } == [
            DiscoverCatalogCard.ReadinessFact(label: "1 full season", status: "Ongoing", isVerified: true),
            DiscoverCatalogCard.ReadinessFact(label: "No full seasons yet", status: "Ongoing", isVerified: false)
        ])

        source.now = expiry
        await model.deadlineReached(using: repository)
        #expect(model.cards(in: row).map(\.show.id) == [1, 2])
        #expect(model.cards(in: row).allSatisfy { model.fact(for: $0)?.status == nil })
    }

    @Test func readyPageRejectsALaterVerifiedSeasonWithoutSeasonOne() throws {
        let source = Source(now: originalPublication)
        try source.manifest(rows: [row("ready", count: 1, indexes: [1])])
        let data = try #require(source.documents["discover-v2"])
        let row = try #require(DiscoverBrowseManifest.decode(data, asOf: source.now).rows.first)
        let partial = evidence(whole: false, observedAt: source.now, expiresAt: source.now.addingTimeInterval(600))
            .merging(["fullSeasons": [2], "watchThroughSeason": 0]) { _, new in new }
        let laterOnly = card(12).merging(["seasonCount": 2, "readiness": partial]) { _, new in new }
        try source.page("ready", index: 0, hash: 1, cards: [laterOnly])
        let page = try #require(source.documents["browse-v2-ready-0"])
        #expect(throws: DiscoverCatalogError.self) { try DiscoverBrowsePage.decode(page, row: row, index: 0, publishedAt: source.now) }
    }

    @Test func aNewManifestDropsObsoleteCardsAndAnOlderInFlightPageCannotRestoreThem() async throws {
        let source = Source(now: originalPublication)
        defer { source.cleanup() }
        try source.manifest(rows: [row(drama, count: 25, indexes: [1, 2])], featured: [legacyWholeSeries(100, observedAt: originalPublication)])
        try source.page(drama, index: 0, hash: 1, IDs: Array(1...24))
        try source.page(drama, index: 1, hash: 2, IDs: [25])
        let repository = source.repository()
        let model = DiscoverBrowseViewModel(now: { source.now })
        await model.loadManifest(using: repository)
        await model.loadNextPage(in: drama, using: repository)
        let gate = RequestGate()
        source.hold = ("browse-v2-genre-18-1", gate)
        let oldRequest = Task { await model.loadNextPage(in: drama, using: repository) }
        await gate.waitForRequest()
        source.hold = nil
        source.now = originalPublication.addingTimeInterval(20)
        try source.manifest(rows: [row(drama, count: 1, indexes: [3])], featured: [card(100)])
        try source.page(drama, index: 0, hash: 3, IDs: [77])
        await model.loadManifest(using: repository, force: true)
        let replacement = try #require(model.entry?.manifest)
        #expect(model.cards(in: replacement.rows[0]).map(\.show.id) == [77])
        #expect(replacement.featured.first.flatMap(model.fact) == nil)
        await model.loadNextPage(in: drama, using: repository)
        gate.release()
        await oldRequest.value
        #expect(model.cards(in: replacement.rows[0]).map(\.show.id) == [77])
        #expect(model.rowProgress(drama).errorMessage == nil)
    }

    @Test func aChangedPageAutomaticallyRechecksTheManifestAndReloads() async throws {
        let source = Source(now: originalPublication)
        defer { source.cleanup() }
        try source.manifest(rows: [row(drama, count: 1, indexes: [1])])
        let repository = source.repository()
        let model = DiscoverBrowseViewModel(now: { source.now })
        await model.loadManifest(using: repository)
        source.now = originalPublication.addingTimeInterval(1)
        try source.manifest(rows: [row(drama, count: 1, indexes: [2])])
        try source.page(drama, index: 0, hash: 2, IDs: [99])
        await model.loadNextPage(in: drama, using: repository)

        let row = try #require(model.entry?.manifest.rows.first)
        #expect(model.cards(in: row).map(\.show.id) == [99])
        #expect(model.rowProgress(drama).errorMessage == nil)
        #expect(source.reads == ["discover-v2", "browse-v2-genre-18-0", "discover-v2", "browse-v2-genre-18-0"])
    }

    @Test(arguments: [false, true])
    func fourVisibleRowsShareReconciliationEvenWithLateResponses(unchanged: Bool) async throws {
        let source = Source(now: originalPublication)
        defer { source.cleanup() }
        let genres = [18, 35, 80, 9648]
        let ids = genres.map { "genre-\($0)" }
        try source.manifest(rows: ids.map { row($0, count: 1, indexes: [1]) })
        let repository = source.repository()
        let model = DiscoverBrowseViewModel(now: { source.now })
        await model.loadManifest(using: repository)

        var requests: [(RequestGate, Task<Void, Never>)] = []
        for (id, genre) in zip(ids, genres) {
            try source.page(id, index: 0, hash: 2, cards: [card(genre, genreID: genre)])
            let gate = RequestGate()
            source.hold = ("browse-v2-\(id)-0", gate)
            let request = Task { await model.loadNextPage(in: id, using: repository) }
            requests.append((gate, request))
            await gate.waitForRequest()
        }
        source.hold = nil
        if !unchanged {
            source.now.addTimeInterval(1)
            try source.manifest(rows: ids.map { row($0, count: 1, indexes: [2]) })
        }
        for (gate, request) in requests {
            gate.release()
            await request.value
        }

        #expect(source.reads.filter { $0 == "discover-v2" }.count == 2)
        let rows = try #require(model.entry?.manifest.rows)
        for (row, genre) in zip(rows, genres) {
            #expect(source.reads.filter { $0 == "browse-v2-\(row.id)-0" }.count == 2)
            #expect(model.cards(in: row).map(\.show.id) == (unchanged ? [] : [genre]))
            #expect((model.rowProgress(row.id).errorMessage != nil) == unchanged)
        }
    }

    @Test func laterPageReplacementPreservesTheFirstPage() async throws {
        let source = Source(now: originalPublication)
        defer { source.cleanup() }
        try source.manifest(rows: [row(drama, count: 25, indexes: [1, 2])])
        try source.page(drama, index: 0, hash: 1, IDs: Array(1...24))
        let repository = source.repository()
        let model = DiscoverBrowseViewModel(now: { source.now })
        await model.loadManifest(using: repository)
        await model.loadNextPage(in: drama, using: repository)
        source.now.addTimeInterval(1)
        try source.manifest(rows: [row(drama, count: 25, indexes: [1, 3])])
        try source.page(drama, index: 1, hash: 3, IDs: [25])
        await model.loadNextPage(in: drama, using: repository)
        let row = try #require(model.entry?.manifest.rows.first)
        #expect(model.cards(in: row).map(\.show.id) == Array(1...25))
        #expect(source.reads == ["discover-v2", "browse-v2-genre-18-0", "browse-v2-genre-18-1",
                                 "discover-v2", "browse-v2-genre-18-1"])
    }

    @Test(arguments: [false, true])
    func missingPageChecksWhetherRowOrManifestWasRemoved(missingManifest: Bool) async throws {
        let source = Source(now: originalPublication)
        defer { source.cleanup() }
        try source.manifest(rows: [row(drama, count: 1, indexes: [1])])
        let repository = source.repository()
        let model = DiscoverBrowseViewModel(now: { source.now })
        await model.loadManifest(using: repository)
        try source.manifest(rows: [])
        if missingManifest { source.documents["discover-v2"] = nil }
        await model.loadNextPage(in: drama, using: repository)
        #expect(model.fallsBackToLegacy == missingManifest)
        #expect(model.entry?.manifest.rows.isEmpty == (missingManifest ? nil : true))
        #expect(model.rowProgress(drama).errorMessage == nil)
        #expect(source.reads == ["discover-v2", "browse-v2-genre-18-0", "discover-v2"])
    }

    @Test func failedReconciliationBlocksRowRetryUntilTheIndexReturns() async throws {
        let source = Source(now: originalPublication)
        defer { source.cleanup() }
        try source.manifest(rows: [row(drama, count: 1, indexes: [1])])
        let repository = source.repository()
        let model = DiscoverBrowseViewModel(now: { source.now })
        await model.loadManifest(using: repository)
        source.now.addTimeInterval(1)
        source.failures["discover-v2"] = DiscoverCatalogError.unreachable
        await model.loadNextPage(in: drama, using: repository)
        await model.loadNextPage(in: drama, using: repository, retry: true)
        #expect(model.errorMessage != nil)
        #expect(model.entry?.lastCheckedAt == originalPublication)
        #expect(source.reads == ["discover-v2", "browse-v2-genre-18-0", "discover-v2", "discover-v2"])

        source.failures.removeAll()
        try source.page(drama, index: 0, hash: 1, IDs: [99], publishedAt: originalPublication)
        await model.reconnected(using: repository)
        #expect(model.errorMessage == nil)
        #expect(model.rowProgress(drama).nextPageIndex == 1)
        #expect(Array(source.reads.suffix(2)) == ["discover-v2", "browse-v2-genre-18-0"])
    }

    @Test(arguments: ["digest", "configuration", "permission", "cancelled"])
    func nonTransientErrorsNeverStartRecovery(_ issue: String) async throws {
        let source = Source(now: originalPublication)
        defer { source.cleanup() }
        try source.manifest(rows: [row(drama, count: 1, indexes: [1])])
        let repository = source.repository()
        let model = DiscoverBrowseViewModel(now: { source.now })
        await model.loadManifest(using: repository)
        let key = "browse-v2-genre-18-0"
        switch issue {
        case "digest":
            try source.page(drama, index: 0, hash: 1, IDs: [1])
            let page = try #require(source.documents[key])
            source.documents[key] = Data(String(decoding: page, as: UTF8.self)
                .replacingOccurrences(of: digest(1), with: String(repeating: "z", count: 64)).utf8)
        case "configuration": source.failures[key] = DiscoverCatalogError.unavailable
        case "permission": source.failures[key] = NSError(domain: "FIRFirestoreErrorDomain", code: 7)
        default: source.failures[key] = CancellationError()
        }
        await model.loadNextPage(in: drama, using: repository)
        source.now.addTimeInterval(600)
        await model.deadlineReached(using: repository)
        await model.reconnected(using: repository)
        #expect(source.reads == ["discover-v2", key])
        #expect(!model.rowProgress(drama).isLoading)
        #expect((model.rowProgress(drama).errorMessage == nil) == (issue == "cancelled"))
    }

    @Test(arguments: [false, true])
    func failedRowRecoversWithUnchangedIndexOnReconnectionOrForeground(foreground: Bool) async throws {
        let source = Source(now: originalPublication)
        defer { source.cleanup() }
        try source.manifest(rows: [row(drama, count: 1, indexes: [1])])
        try source.page(drama, index: 0, hash: 1, IDs: [99])
        let repository = source.repository()
        let model = DiscoverBrowseViewModel(now: { source.now })
        await model.loadManifest(using: repository)
        source.failures["browse-v2-genre-18-0"] = DiscoverCatalogError.unreachable
        source.failures["discover-v2"] = DiscoverCatalogError.unreachable
        await model.loadNextPage(in: drama, using: repository)
        await model.loadManifest(using: repository, force: true)
        #expect(model.errorMessage != nil)
        source.failures.removeAll()
        if foreground {
            await model.setActive(false, using: repository)
            source.now.addTimeInterval(60)
            await model.deadlineReached(using: repository)
            #expect(source.reads.count == 3)
            await model.setActive(true, using: repository)
        } else {
            await model.reconnected(using: repository)
        }
        #expect(model.errorMessage == nil)
        #expect(model.rowProgress(drama).errorMessage == nil)
        #expect(model.rowProgress(drama).nextPageIndex == 1)
        #expect(source.reads == ["discover-v2", "browse-v2-genre-18-0", "discover-v2", "discover-v2", "browse-v2-genre-18-0"])
    }

    @Test func mismatchReportedOffscreenReconcilesWhenTheRowReturns() async throws {
        let source = Source(now: originalPublication)
        defer { source.cleanup() }
        try source.manifest(rows: [row(drama, count: 1, indexes: [1])])
        let repository = source.repository()
        let model = DiscoverBrowseViewModel(now: { source.now })
        await model.loadManifest(using: repository)
        try source.manifest(rows: [row(drama, count: 1, indexes: [2])])
        try source.page(drama, index: 0, hash: 2, IDs: [99])
        let gate = RequestGate()
        source.hold = ("browse-v2-genre-18-0", gate)
        let request = Task { await model.loadNextPage(in: drama, using: repository) }
        await gate.waitForRequest()
        model.setVisible(false, in: drama)
        source.hold = nil
        gate.release()
        await request.value
        #expect(source.reads.count == 2)
        model.setVisible(true, in: drama)
        await model.loadNextPage(in: drama, using: repository)
        #expect(source.reads == ["discover-v2", "browse-v2-genre-18-0", "discover-v2", "browse-v2-genre-18-0"])
        #expect(model.rowProgress(drama).nextPageIndex == 1)
    }

    @Test func anOffscreenRowWaitsForDemand() async throws {
        let source = Source(now: originalPublication)
        defer { source.cleanup() }
        try source.manifest(rows: [row(drama, count: 1, indexes: [1])])
        try source.page(drama, index: 0, hash: 1, IDs: [99])
        let repository = source.repository()
        let model = DiscoverBrowseViewModel(now: { source.now })
        await model.loadManifest(using: repository)
        source.failures["browse-v2-genre-18-0"] = DiscoverCatalogError.unreachable
        await model.loadNextPage(in: drama, using: repository)
        model.setVisible(false, in: drama)
        source.failures.removeAll()
        source.now.addTimeInterval(60)
        await model.deadlineReached(using: repository)
        await model.reconnected(using: repository)
        #expect(source.reads.count == 2)
        model.setVisible(true, in: drama)
        await model.loadNextPage(in: drama, using: repository)
        #expect(source.reads.count == 2)
        source.now.addTimeInterval(60)
        await model.deadlineReached(using: repository)
        #expect(model.rowProgress(drama).nextPageIndex == 1)
    }

    @Test func demandDuringAFailedRefreshSurvivesAnUnchangedIndexOnReconnect() async throws {
        let source = Source(now: originalPublication)
        defer { source.cleanup() }
        try source.manifest(rows: [row(drama, count: 1, indexes: [1])])
        try source.page(drama, index: 0, hash: 1, IDs: [99])
        let repository = source.repository()
        let model = DiscoverBrowseViewModel(now: { source.now })
        await model.loadManifest(using: repository)
        let gate = RequestGate()
        source.hold = ("discover-v2", gate)
        source.failures["discover-v2"] = DiscoverCatalogError.unreachable
        let refresh = Task { await model.loadManifest(using: repository, force: true) }
        await gate.waitForRequest()
        model.setVisible(true, in: drama)
        // The release runs on the main actor once the page demand suspends.
        Task { @MainActor in gate.release() }
        await model.loadNextPage(in: drama, using: repository)
        _ = await refresh.value
        #expect(model.errorMessage != nil)
        #expect(source.reads == ["discover-v2", "discover-v2"])

        source.hold = nil
        source.failures.removeAll()
        await model.reconnected(using: repository)
        #expect(model.errorMessage == nil)
        #expect(source.reads == ["discover-v2", "discover-v2", "discover-v2", "browse-v2-genre-18-0"])
        let row = try #require(model.entry?.manifest.rows.first)
        #expect(model.cards(in: row).map(\.show.id) == [99])
    }

    @Test(arguments: [false, true])
    func manualRetryDuringAnotherRowsReplacementIsNotLost(permissionDenied: Bool) async throws {
        let source = Source(now: originalPublication)
        defer { source.cleanup() }
        let comedy = "genre-35"
        let comedyPage = "browse-v2-genre-35-0"
        let dramaPage = "browse-v2-genre-18-0"
        try source.manifest(rows: [row(drama, count: 1, indexes: [1]), row(comedy, count: 1, indexes: [3])])
        try source.page(drama, index: 0, hash: permissionDenied ? 1 : 2, IDs: [99])
        if permissionDenied { source.failures[dramaPage] = NSError(domain: "FIRFirestoreErrorDomain", code: 7) }
        try source.page(comedy, index: 0, hash: 3, cards: [card(35, genreID: 35)])
        let repository = source.repository()
        let model = DiscoverBrowseViewModel(now: { source.now })
        await model.loadManifest(using: repository)
        await model.loadNextPage(in: drama, using: repository)
        try #require(model.rowProgress(drama).errorMessage != nil)
        source.failures[comedyPage] = DiscoverCatalogError.unreachable
        await model.loadNextPage(in: comedy, using: repository)
        source.failures[comedyPage] = nil

        let gate = RequestGate()
        source.hold = (comedyPage, gate)
        let refresh = Task { await model.loadManifest(using: repository, force: true) }
        await gate.waitForRequest()
        source.hold = nil
        if permissionDenied {
            source.failures[dramaPage] = nil
        } else {
            source.now.addTimeInterval(1)
            try source.manifest(rows: [row(drama, count: 1, indexes: [2]), row(comedy, count: 1, indexes: [3])])
        }
        Task { @MainActor in gate.release() }
        await model.loadNextPage(in: drama, using: repository, retry: true)
        _ = await refresh.value
        #expect(model.rowProgress(drama).errorMessage == nil)
        #expect(model.rowProgress(drama).nextPageIndex == 1)
        #expect(model.rowProgress(comedy).nextPageIndex == 1)
        #expect(source.reads.filter { $0 == "discover-v2" }.count == (permissionDenied ? 2 : 4))
        #expect(source.reads.filter { $0 == dramaPage }.count == (permissionDenied ? 2 : 3))
        #expect(source.reads.filter { $0 == comedyPage }.count == 2)
    }

    @Test func aSuccessfulIndexReadDoesNotRefillAnUnresolvedRowBudget() async throws {
        let source = Source(now: originalPublication)
        defer { source.cleanup() }
        try source.manifest(rows: [row(drama, count: 1, indexes: [1])])
        try source.page(drama, index: 0, hash: 1, IDs: [1])
        let repository = source.repository()
        let model = DiscoverBrowseViewModel(now: { source.now })
        await model.loadManifest(using: repository)
        let page = "browse-v2-genre-18-0"
        source.failures[page] = DiscoverCatalogError.unreachable
        await model.loadNextPage(in: drama, using: repository)
        await model.reconnected(using: repository)
        source.failures["discover-v2"] = DiscoverCatalogError.unreachable
        await model.loadManifest(using: repository, force: true)
        source.failures["discover-v2"] = nil
        await model.reconnected(using: repository)
        #expect(model.errorMessage == nil)
        #expect(model.rowProgress(drama).errorMessage != nil)
        for _ in 0..<5 { await model.reconnected(using: repository) }
        #expect(source.reads.filter { $0 == page }.count == 4)
        source.failures.removeAll()
        await model.loadNextPage(in: drama, using: repository, retry: true)
        #expect(model.rowProgress(drama).nextPageIndex == 1)
        #expect(model.rowProgress(drama).errorMessage == nil)
    }

    @Test(arguments: [false, true])
    func automaticAttemptsAreBoundedAndManualRetryRemainsAvailable(flapping: Bool) async throws {
        let source = Source(now: originalPublication)
        defer { source.cleanup() }
        try source.manifest(rows: [row(drama, count: 1, indexes: [1])])
        let repository = source.repository()
        let model = DiscoverBrowseViewModel(jitter: { 0 }, now: { source.now })
        source.failures["discover-v2"] = DiscoverCatalogError.unreachable
        await model.loadManifest(using: repository)
        for (attempt, delay) in [15.0, 60.0, 300.0].enumerated() {
            if flapping {
                await model.reconnected(using: repository)
            } else {
                source.now.addTimeInterval(delay - 1)
                await model.deadlineReached(using: repository)
                #expect(source.reads.count == attempt + 1)
                source.now.addTimeInterval(1)
                await model.deadlineReached(using: repository)
            }
            #expect(source.reads.count == attempt + 2)
        }
        source.failures.removeAll()
        for _ in 0..<5 { await model.reconnected(using: repository) }
        source.now.addTimeInterval(600)
        await model.deadlineReached(using: repository)
        #expect(source.reads.count == 4)
        #expect(model.errorMessage != nil)
        await model.loadManifest(using: repository, force: true)
        #expect(source.reads.count == 5)
        #expect(model.errorMessage == nil)
    }

    @Test func onlyAnExplicitlyUnpublishedManifestReturnsToTheLegacyCatalog() async throws {
        let source = Source(now: originalPublication)
        defer { source.cleanup() }
        try source.manifest(rows: [row(drama, count: 1, indexes: [1])])
        let repository = source.repository()
        let model = DiscoverBrowseViewModel(now: { source.now })
        await model.loadManifest(using: repository)
        source.documents["discover-v2"] = Data("malformed".utf8)
        await model.loadManifest(using: repository, force: true)
        #expect(model.entry != nil)
        #expect(!model.fallsBackToLegacy)
        source.documents["discover-v2"] = nil
        await model.loadManifest(using: repository, force: true)
        #expect(model.entry == nil)
        #expect(model.fallsBackToLegacy)
        #expect(source.repository().cachedManifest() == nil)
    }

    @Test(arguments: ["../discover-v1", "genre-018", "genre-1000000", "ready/1"])
    func manifestRejectsRawPathsAndNoncanonicalIDs(_ unsafe: String) throws {
        let source = Source(now: originalPublication)
        try source.manifest(rows: [row(unsafe, count: 1, indexes: [1])])
        let data = try #require(source.documents["discover-v2"])
        #expect(throws: (any Error).self) { try DiscoverBrowseManifest.decode(data, asOf: source.now) }
    }

    @Test(arguments: ["digest", "count", "duplicate", "membership", "bytes", "future"])
    func malformedPagesAreRejectedBeforeDisplay(_ issue: String) throws {
        let source = Source(now: originalPublication)
        try source.manifest(rows: [row(drama, count: 2, indexes: [1])])
        let data = try #require(source.documents["discover-v2"])
        let row = try #require(DiscoverBrowseManifest.decode(data, asOf: source.now).rows.first)
        let cards: [[String: Any]] = switch issue {
        case "count": [card(1)]
        case "duplicate": [card(1), card(1)]
        case "membership": [card(1), card(2, genreID: 35)]
        case "bytes": [card(1), card(2).merging(["overview": String(repeating: "a", count: 262_145)]) { _, new in new }]
        default: [card(1), card(2)]
        }
        let date = issue == "future" ? source.now.addingTimeInterval(10) : source.now
        try source.page(drama, index: 0, hash: issue == "digest" ? 2 : 1, cards: cards, publishedAt: date)
        let page = try #require(source.documents["browse-v2-genre-18-0"])
        #expect(throws: (any Error).self) { try DiscoverBrowsePage.decode(page, row: row, index: 0, publishedAt: source.now) }
    }

    @Test func routineCheckDoesNotStrandAnOverdueRowRetry() async throws {
        let source = Source(now: originalPublication)
        defer { source.cleanup() }
        try source.manifest(rows: [row(drama, count: 1, indexes: [1])])
        try source.page(drama, index: 0, hash: 1, IDs: [99])
        let repository = source.repository()
        let model = DiscoverBrowseViewModel(jitter: { 0 }, now: { source.now })
        await model.loadManifest(using: repository)
        source.now.addTimeInterval(6 * 3600 - 15)
        source.failures["browse-v2-genre-18-0"] = DiscoverCatalogError.unreachable
        await model.loadNextPage(in: drama, using: repository)
        source.now.addTimeInterval(15)
        source.failures["discover-v2"] = DiscoverCatalogError.unreachable
        await model.deadlineReached(using: repository)
        #expect(model.deadlines.contains(source.now.addingTimeInterval(15)))
        source.failures.removeAll()
        source.now.addTimeInterval(15)
        await model.deadlineReached(using: repository)
        #expect(model.rowProgress(drama).nextPageIndex == 1)
        #expect(source.reads.count == 5)
    }

    @Test(arguments: [false, true])
    func resumeLoadsQueuedDemandAlongsideNetworkFailures(deadlineInterrupts: Bool) async throws {
        let source = Source(now: originalPublication)
        defer { source.cleanup() }
        let comedy = "genre-35"
        try source.manifest(rows: [row(drama, count: 1, indexes: [1]), row(comedy, count: 1, indexes: [2])])
        try source.page(drama, index: 0, hash: 1, IDs: [99])
        try source.page(comedy, index: 0, hash: 2, cards: [card(35, genreID: 35)])
        let repository = source.repository()
        let model = DiscoverBrowseViewModel(now: { source.now })
        await model.loadManifest(using: repository)
        source.failures["browse-v2-genre-18-0"] = DiscoverCatalogError.unreachable
        await model.loadNextPage(in: drama, using: repository)
        model.suspend()
        await model.loadNextPage(in: comedy, using: repository)
        #expect(source.reads.count == 2)
        source.failures.removeAll()
        if deadlineInterrupts {
            let gate = RequestGate()
            source.hold = ("browse-v2-genre-18-0", gate)
            let activation = Task { await model.setActive(true, using: repository) }
            await gate.waitForRequest()
            activation.cancel()
            await model.visibleDeadlineReached(using: repository)
            source.hold = nil
            gate.release()
            await activation.value
        } else {
            await model.setActive(true, using: repository)
        }
        #expect(model.rowProgress(drama).nextPageIndex == 1)
        #expect(model.rowProgress(comedy).nextPageIndex == 1)
        #expect(source.reads.count == 4)
    }

    @Test func pendingDeadlineCanBeTheFirstCallbackAfterNavigation() async throws {
        let source = Source(now: originalPublication)
        defer { source.cleanup() }
        try source.manifest(rows: [row(drama, count: 1, indexes: [1])])
        let repository = source.repository()
        let model = DiscoverBrowseViewModel(now: { source.now })
        await model.loadManifest(using: repository)
        model.suspend()
        source.now.addTimeInterval(6 * 3600)
        await model.deadlineReached(using: repository)
        #expect(source.reads.count == 1)
        await model.visibleDeadlineReached(using: repository)
        try source.page(drama, index: 0, hash: 1, IDs: [99], publishedAt: originalPublication)
        await model.loadNextPage(in: drama, using: repository)
        #expect(source.reads == ["discover-v2", "discover-v2", "browse-v2-genre-18-0"])
        #expect(model.rowProgress(drama).nextPageIndex == 1)
    }

    @Test func pausedFirstReadCanStillReconcileANewerPublication() async throws {
        let source = Source(now: originalPublication)
        defer { source.cleanup() }
        try source.manifest(rows: [row(drama, count: 1, indexes: [1])])
        let repository = source.repository()
        let model = DiscoverBrowseViewModel(now: { source.now })
        await model.loadManifest(using: repository)
        model.suspend()
        await model.loadNextPage(in: drama, using: repository)
        source.now.addTimeInterval(1)
        try source.manifest(rows: [row(drama, count: 1, indexes: [2])])
        try source.page(drama, index: 0, hash: 2, IDs: [99])
        await model.setActive(true, using: repository)
        #expect(model.rowProgress(drama).nextPageIndex == 1)
        #expect(source.reads.count == 4)
    }

    @Test func cancelledActivationCannotResumeAHiddenScreen() async throws {
        let source = Source(now: originalPublication)
        defer { source.cleanup() }
        try source.manifest(rows: [row(drama, count: 1, indexes: [1])])
        let repository = source.repository()
        let model = DiscoverBrowseViewModel(now: { source.now })
        await model.loadManifest(using: repository)
        model.suspend()
        source.now.addTimeInterval(6 * 3600)
        let stale = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await model.setActive(true, using: repository)
        }
        await stale.value
        await model.deadlineReached(using: repository)
        #expect(source.reads == ["discover-v2"])
    }

    private func row(_ id: String, count: Int, indexes: [Int]) -> [String: Any] {
        ["id": id, "title": id == "ready" ? "Ready to binge" : "Genre", "count": count, "pages": indexes.map(digest)]
    }

    private func legacyWholeSeries(_ id: Int, observedAt: Date) -> [String: Any] {
        card(id).merging(["readiness": evidence(whole: true, observedAt: observedAt)]) { _, new in new }
    }

    private func verifiedCard(_ id: Int, expiresAt: Date) -> [String: Any] {
        card(id).merging(["readiness": evidence(whole: false, observedAt: originalPublication, expiresAt: expiresAt)]) { _, new in new }
    }

    private func evidence(whole: Bool, observedAt: Date, expiresAt: Date? = nil) -> [String: Any] {
        ["ruleVersion": 1, "lifecycle": whole ? "ended" : "ongoing", "fullSeasons": [1], "fullSeasonCount": 1,
         "verifiedSeasonCount": 1, "watchThroughSeason": 1, "fullSeries": whole,
         "sourceObservedAt": observedAt.ISO8601Format(), "verifiedAt": observedAt.ISO8601Format(),
         "expiresAt": expiresAt?.ISO8601Format() as Any]
    }
}

private func digest(_ number: Int) -> String { String(format: "%064x", number) }

private func card(_ id: Int, genreID: Int = 18) -> [String: Any] {
    ["showID": id, "name": "Show \(id)", "genres": [["id": genreID, "name": "Genre"]], "seasonCount": 1]
}

@MainActor
private final class Source {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var now: Date
    var offline = false
    var failures: [String: Error] = [:]
    var documents: [String: Data] = [:]
    var reads: [String] = []
    var hold: (document: String, gate: RequestGate)?

    init(now: Date) { self.now = now }

    func repository() -> FirestoreDiscoverBrowseRepository {
        FirestoreDiscoverBrowseRepository(directory: directory, now: { self.now }) { document in
            self.reads.append(document)
            if self.offline { throw URLError(.notConnectedToInternet) }
            let data = self.documents[document]
            if let hold = self.hold, hold.document == document { await hold.gate.pauseRequest() }
            if let error = self.failures[document] { throw error }
            guard let data else { throw DiscoverCatalogError.unpublished }
            return data
        }
    }

    func cleanup() { try? FileManager.default.removeItem(at: directory) }

    func manifest(rows: [[String: Any]], featured: [[String: Any]] = []) throws {
        documents["discover-v2"] = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 2, "publishedAt": now.ISO8601Format(), "rows": rows, "featured": featured
        ])
    }

    func page(_ row: String, index: Int, hash: Int, IDs: [Int], publishedAt: Date? = nil) throws {
        try page(row, index: index, hash: hash, cards: IDs.map { card($0) }, publishedAt: publishedAt)
    }

    func page(_ row: String, index: Int, hash: Int, cards: [[String: Any]], publishedAt: Date? = nil) throws {
        documents["browse-v2-\(row)-\(index)"] = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "digest": digest(hash), "publishedAt": (publishedAt ?? now).ISO8601Format(), "cards": cards
        ])
    }
}

@MainActor
private final class RequestGate {
    private var started: CheckedContinuation<Void, Never>?
    private var paused: CheckedContinuation<Void, Never>?

    func waitForRequest() async {
        if paused == nil { await withCheckedContinuation { started = $0 } }
    }

    func pauseRequest() async {
        await withCheckedContinuation { continuation in
            paused = continuation
            started?.resume()
            started = nil
        }
    }

    func release() {
        paused?.resume()
        paused = nil
    }
}

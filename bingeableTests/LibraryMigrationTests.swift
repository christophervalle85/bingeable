import Foundation
import SwiftData
import Testing
@testable import bingeable

struct LibraryMigrationTests {
    @Test("Saved shows survive the upgrade to per-account libraries")
    @MainActor
    func upgradePreservesExistingLibrary() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("library.store")

        try seedOriginalLibrary(at: url)
        try checkUpgradedLibrary(at: url)
        try checkUpgradedLibrary(at: url)
    }

    @MainActor
    private func seedOriginalLibrary(at url: URL) throws {
        let container = try ModelContainer(
            for: OriginalLibrary.TrackedShowEntity.self, RecentSearchEntity.self,
            configurations: ModelConfiguration(url: url)
        )
        container.mainContext.insert(OriginalLibrary.TrackedShowEntity(id: 1, shelf: .waiting))
        container.mainContext.insert(OriginalLibrary.TrackedShowEntity(id: 2, shelf: .watching))
        try container.mainContext.save()
    }

    @MainActor
    private func checkUpgradedLibrary(at url: URL) throws {
        let container = try ModelContainer(
            for: TrackedShowEntity.self, RecentSearchEntity.self,
            configurations: ModelConfiguration(url: url)
        )
        let store = LibraryStore(context: container.mainContext)
        #expect(store.items.count == 2)
        #expect(store.shelf(for: 1) == .waiting)
        #expect(store.shelf(for: 2) == .watching)
        #expect(Set(store.items.compactMap(\.scopedShowID)) == ["guest#1", "guest#2"])
        store.setActiveScope("another-user")
        #expect(store.items.isEmpty)
    }
}

// Mirrors the on-disk model used before libraries were scoped to an account.
private enum OriginalLibrary {
    @Model
    final class TrackedShowEntity {
        @Attribute(.unique) var showID: Int
        var shelfRawValue: String
        var name: String
        var posterPath: String?
        var overview: String
        var addedAt: Date
        var updatedAt: Date

        init(id: Int, shelf: LibraryShelf) {
            showID = id
            shelfRawValue = shelf.rawValue
            name = "Saved show \(id)"
            overview = ""
            addedAt = .now
            updatedAt = .now
        }
    }
}

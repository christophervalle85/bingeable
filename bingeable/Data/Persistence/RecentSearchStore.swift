import Foundation
import Combine
import SwiftData

@MainActor
protocol RecentSearchPersisting: AnyObject {
    func recentShows() -> [Show]
    func record(show: Show)
    func clearAll()
}

@MainActor
final class RecentSearchStore: ObservableObject, RecentSearchPersisting {
    @Published private(set) var items: [RecentSearchEntity] = []

    nonisolated static let defaultMaxEntries = 8

    /// Nil until storage opens.
    private var context: ModelContext?
    private let maxEntries: Int
    private let writer: LibraryWriter

    init(
        context: ModelContext?, maxEntries: Int = RecentSearchStore.defaultMaxEntries, writer: LibraryWriter? = nil
    ) {
        self.context = context
        self.maxEntries = maxEntries
        self.writer = writer ?? LibraryWriter()
        refresh()
    }

    /// Goes on with another store.
    func use(_ context: ModelContext) {
        self.context = context
        items = []
        refresh()
    }

    func refresh() {
        let descriptor = FetchDescriptor<RecentSearchEntity>(
            sortBy: [SortDescriptor(\RecentSearchEntity.updatedAt, order: .reverse)]
        )

        do {
            items = try context?.fetch(descriptor) ?? []
        } catch {
            // What was read before still stands.
            NSLog("Unable to fetch recent searches: %@", LibraryWriter.describe(error))
        }
    }

    func recentShows() -> [Show] {
        items.map(mapShow(from:))
    }

    func record(show: Show) {
        write { context in
            if let existing = items.first(where: { $0.showID == show.id }) {
                existing.name = show.name
                existing.posterPath = show.posterPath
                existing.overview = show.overview
                existing.updatedAt = .now
            } else {
                context.insert(
                    RecentSearchEntity(
                        showID: show.id,
                        name: show.name,
                        posterPath: show.posterPath,
                        overview: show.overview
                    )
                )
            }
        }
        pruneOverflowIfNeeded()
    }

    func clearAll() {
        write { context in
            for item in items { context.delete(item) }
        }
    }

    private func pruneOverflowIfNeeded() {
        guard items.count > maxEntries else {
            return
        }

        write { context in
            for overflowItem in items.dropFirst(maxEntries) { context.delete(overflowItem) }
        }
    }

    /// Recent searches are a convenience, so a failure is only logged.
    private func write(_ change: (ModelContext) -> Void) {
        guard let context else { return }
        do {
            try writer.write(to: context) { change(context) }
        } catch {
            NSLog("Unable to save recent searches: %@", LibraryWriter.describe(error))
        }

        refresh()
    }

    private func mapShow(from entity: RecentSearchEntity) -> Show {
        Show(
            id: entity.showID,
            name: entity.name,
            posterPath: entity.posterPath,
            overview: entity.overview,
            genres: [],
            status: nil,
            lastAirDate: nil,
            nextEpisodeAirDate: nil,
            airedEpisodeCount: nil
        )
    }
}

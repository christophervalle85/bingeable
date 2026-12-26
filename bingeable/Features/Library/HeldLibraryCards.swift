import Foundation

/// The cards whose bookmark was tapped in the Library. Each keeps its place until the person leaves
/// the Library, removed or saved again, so a wrong tap can be put right where it was made.
struct HeldLibraryCards {
    struct Card: Equatable {
        let item: LibraryViewModel.GuideItem
        let group: LibraryViewModel.GuideGroup
        /// Among the cards of its group when it was tapped.
        let index: Int
    }

    private(set) var cards: [Card] = []

    /// Keeps a show's card where it is in `sections`, which are the ones on the screen.
    mutating func hold(_ showID: Int, in sections: [LibraryViewModel.GuideSection]) {
        guard !cards.contains(where: { $0.item.id == showID }) else { return }
        for section in sections {
            guard let index = section.items.firstIndex(where: { $0.id == showID }) else { continue }
            cards.append(Card(item: section.items[index], group: section.group, index: index))
            return
        }
    }

    mutating func letGo() {
        cards = []
    }

    /// `sections` with the held cards in their places.
    func placed(in sections: [LibraryViewModel.GuideSection]) -> [LibraryViewModel.GuideSection] {
        guard !cards.isEmpty else { return sections }
        let heldIDs = Set(cards.map(\.item.id))
        var groups = Dictionary(uniqueKeysWithValues: sections.map { section in
            (section.group, section.items.filter { !heldIDs.contains($0.id) })
        })
        for card in cards.sorted(by: { $0.index < $1.index }) {
            let end = groups[card.group]?.count ?? 0
            groups[card.group, default: []].insert(card.item, at: min(card.index, end))
        }
        return LibraryViewModel.GuideGroup.allCases.compactMap { group in
            guard let items = groups[group], !items.isEmpty else { return nil }
            return LibraryViewModel.GuideSection(group: group, items: items)
        }
    }
}

import Foundation

/// What a season alert is about. Its data comes from outside the app, so only whole, positive
/// numbers count.
nonisolated struct SeasonAlert: Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case starts, ready, several }

    /// Where a tap leads.
    enum Destination: Equatable, Sendable {
        case show(Int, season: Int?)
        case library
    }

    /// Nil when the alert can't be read. It still opens the Library.
    let kind: Kind?
    let showIDs: [Int]
    let season: Int?
    /// The tag of the device key it was sent for. Nil if it names none.
    let recipient: String?

    init(data: [AnyHashable: Any]) {
        recipient = data["to"] as? String
        let kind = (data["kind"] as? String).flatMap(Kind.init)
        switch kind {
        case .starts, .ready:
            if let show = Self.number(data["show"]), let season = Self.number(data["season"]) {
                (self.kind, showIDs, self.season) = (kind, [show], season)
                return
            }
        case .several:
            let parts = (data["shows"] as? String)?.split(separator: ",", omittingEmptySubsequences: false) ?? []
            let shows = parts.prefix(Self.mostShows + 1).compactMap { Self.number(String($0)) }
            if !shows.isEmpty, shows.count == parts.count, parts.count <= Self.mostShows {
                (self.kind, showIDs, season) = (kind, shows, nil)
                return
            }
        case nil:
            break
        }
        (self.kind, showIDs, season) = (nil, [], nil)
    }

    var destination: Destination {
        switch kind {
        case .starts, .ready: showIDs.first.map { .show($0, season: season) } ?? .library
        case .several, nil: .library
        }
    }

    private static let mostShows = 50

    private static func number(_ value: Any?) -> Int? {
        guard let text = value as? String, (1...9).contains(text.utf8.count),
              text.utf8.allSatisfy({ (48...57).contains($0) }), let number = Int(text), number > 0 else { return nil }
        return number
    }
}

/// A show that was named in an alert that reached this device.
nonisolated struct ArrivedSeasonAlert: Codable, Equatable, Sendable {
    let kind: SeasonAlert.Kind
    let season: Int?
    let arrivedAt: Date
}

import Foundation

/// Air dates are days without a time, stored as midnight UTC. For a person each one begins at
/// their own midnight.
nonisolated enum AirDay {
    /// When the day of `airDate` begins where the person is.
    static func start(of airDate: Date, in timeZone: TimeZone = .current) -> Date {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        var local = Calendar(identifier: .gregorian)
        local.timeZone = timeZone
        let day = utc.dateComponents([.year, .month, .day], from: airDate)
        return local.date(from: day).map(local.startOfDay) ?? airDate
    }

    /// The first moment an episode with this date counts as out: not before the person's own day,
    /// and not before the day has begun in UTC, which the rest of the schedule goes by.
    static func release(of airDate: Date, in timeZone: TimeZone = .current) -> Date {
        max(airDate, start(of: airDate, in: timeZone))
    }

    /// Whether an episode with this date is out.
    static func isOut(_ airDate: Date, asOf now: Date, in timeZone: TimeZone = .current) -> Bool {
        release(of: airDate, in: timeZone) <= now
    }

    /// How many days from the person's today to the day of `airDate`. Negative once it has passed.
    static func days(from now: Date, to airDate: Date, in timeZone: TimeZone = .current) -> Int {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        var local = Calendar(identifier: .gregorian)
        local.timeZone = timeZone
        // Counted in UTC, where every day is as long. Where the clocks go forward at midnight, a
        // local day can begin at 1 AM, and the next one would be less than a day away.
        guard let today = utc.date(from: local.dateComponents([.year, .month, .day], from: now)) else { return 0 }
        return utc.dateComponents([.day], from: today, to: utc.startOfDay(for: airDate)).day ?? 0
    }
}

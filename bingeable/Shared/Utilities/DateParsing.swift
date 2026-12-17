import Foundation

enum DateParsing {
    private nonisolated static let tmdbDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        return formatter
    }()

    nonisolated static func parseTMDBDate(_ value: String?) -> Date? {
        guard let value, value.utf8.count == 10, let date = tmdbDateFormatter.date(from: value),
              tmdbDateFormatter.string(from: date) == value else { return nil }
        return date
    }

    /// "12/22/2026" in the US: numeric, four-digit year, in the order the user's locale uses.
    /// UTC, like `mediumDateFormatter`, because TMDB air dates carry no time.
    static let numericDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.setLocalizedDateFormatFromTemplate("Mdyyyy")
        return formatter
    }()

    static let mediumDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()
}

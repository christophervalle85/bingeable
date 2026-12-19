import Foundation

/// The handle shown with "@". Every account has one: it's chosen once, right after sign-up,
/// it's unique, and it can't change afterwards.
///
/// `problem(with:)` follows the same rules as the server for a new username, plus a short
/// word filter that only the app applies.
nonisolated enum ProfileUsername {
    static let minLength = 3
    static let maxLength = 20

    /// Names nobody can take. Keep in step with the server's list.
    static let reservedNames: Set<String> = [
        "admin", "bingeable", "support", "help", "root", "null", "undefined", "me", "you",
        "settings", "moderator", "mod", "mods", "team", "staff", "official",
        // Streaming services
        "netflix", "hulu", "hbo", "hbomax", "primevideo", "prime", "amazon", "appletv", "disney",
        "disneyplus", "peacock", "paramount", "paramountplus"
    ]

    /// Names can't start with these. Keep in step with the server's list.
    static let reservedPrefixes = ["bingeable", "official", "admin", "support", "staff"]

    enum Problem: Equatable, Sendable {
        case tooShort
        case tooLong
        case invalidCharacters
        case mustStartWithLetter
        case endsWithUnderscore
        case doubleUnderscore
        case reserved
        case notAllowed

        var message: String {
            switch self {
            case .tooShort:
                return "Use at least \(ProfileUsername.minLength) characters"
            case .tooLong:
                return "Use \(ProfileUsername.maxLength) characters or fewer"
            case .invalidCharacters:
                return "Use letters, numbers and _"
            case .mustStartWithLetter:
                return "Must start with a letter"
            case .endsWithUnderscore:
                return "Can't end with _"
            case .doubleUnderscore:
                return "Can't have two _ in a row"
            case .reserved:
                return "That name is reserved"
            case .notAllowed:
                return "That name isn't allowed"
            }
        }
    }

    /// What the field shows as someone types: lowercase, with spaces and a leading "@" removed.
    /// Other characters stay, so the field can say why they don't work.
    static func typed(_ raw: String) -> String {
        var value = raw.lowercased().filter { !$0.isWhitespace }
        while value.hasPrefix("@") { value.removeFirst() }
        return value
    }

    /// Trims, drops a leading "@" and lowercases what was typed.
    static func normalized(_ raw: String) -> String {
        typed(raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Why a typed username can't be claimed, or nil when it can.
    static func problem(with raw: String) -> Problem? {
        let value = normalized(raw)
        guard !value.isEmpty else { return .tooShort }
        guard value.unicodeScalars.allSatisfy(isAllowed) else { return .invalidCharacters }
        guard let first = value.unicodeScalars.first, ("a"..."z").contains(first) else {
            return .mustStartWithLetter
        }
        if value.count < minLength { return .tooShort }
        if value.count > maxLength { return .tooLong }
        if value.hasSuffix("_") { return .endsWithUnderscore }
        if value.contains("__") { return .doubleUnderscore }
        if reservedNames.contains(value) || reservedPrefixes.contains(where: value.hasPrefix) {
            return .reserved
        }
        if WordFilter.containsBlockedWord(value.replacingOccurrences(of: "_", with: "")) {
            return .notAllowed
        }
        return nil
    }

    /// Whether a username received from the account has the stored shape. Older accounts can
    /// have names made before the current rules, so only the basic shape is checked.
    static func isStoredShape(_ value: String) -> Bool {
        (minLength...maxLength).contains(value.count) && value.unicodeScalars.allSatisfy(isAllowed)
    }

    /// The stored form of a username from the account, or "" when it isn't one.
    static func sanitized(_ raw: String) -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return isStoredShape(value) ? value : ""
    }

    private static func isAllowed(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) || scalar == "_"
    }
}

/// The optional name shown big on the You tab.
nonisolated enum ProfileDisplayName {
    /// What the app accepts. The account allows longer names, so synced ones are kept up to
    /// `storedMaxLength`.
    static let maxLength = 30
    static let storedMaxLength = 64

    enum Problem: Equatable, Sendable {
        case tooLong
        case multipleLines
        case atSign
        case hiddenCharacters
        case link
        case notAllowed

        var message: String {
            switch self {
            case .tooLong:
                return "Use \(ProfileDisplayName.maxLength) characters or fewer."
            case .multipleLines:
                return "Keep your name on one line."
            case .atSign:
                return "Names can't include @."
            case .hiddenCharacters:
                return "Remove the hidden or special characters."
            case .link:
                return "Names can't include links."
            case .notAllowed:
                return "That name isn't allowed."
            }
        }
    }

    private static let atSigns: Set<Character> = ["@", "\u{FF20}", "\u{FE6B}"]
    private static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        ProfileHiddenCharacters.isHidden(scalar)
    }
    private static let linkPattern = /(?i)(https?|www\.|\.(com|net|org|io|co|app|tv|gg|me|ly|xyz|info|link|site|online|shop|biz)\b)/

    /// Trimmed, with each run of spaces turned into one.
    static func normalized(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = ""
        var lastWasSpace = false
        for character in trimmed {
            let isSpace = character.unicodeScalars.allSatisfy {
                $0.properties.generalCategory == .spaceSeparator || $0 == "\t"
            }
            if isSpace {
                if !lastWasSpace { result.append(" ") }
                lastWasSpace = true
            } else {
                result.append(character)
                lastWasSpace = false
            }
        }
        return result
    }

    /// Why a typed name can't be saved, or nil when it can. An empty name is fine: it means
    /// no name, and the You tab shows the username instead.
    static func problem(with raw: String) -> Problem? {
        let value = normalized(raw)
        guard !value.isEmpty else { return nil }
        let scalars = value.unicodeScalars
        if scalars.contains(where: { CharacterSet.newlines.contains($0) }) { return .multipleLines }
        if value.contains(where: atSigns.contains) { return .atSign }
        if scalars.contains(where: isHidden) { return .hiddenCharacters }
        // The account counts UTF-16 units, so a short run of flags can still be too long there.
        if value.count > maxLength || value.utf16.count > storedMaxLength { return .tooLong }
        if value.contains(linkPattern) { return .link }
        let words = value.lowercased().split(whereSeparator: { $0 == " " })
        if words.contains(where: { WordFilter.containsBlockedWord(String($0)) }) { return .notAllowed }
        return nil
    }
}

/// Characters a profile text field refuses because they don't show, or change how the text
/// around them shows.
nonisolated enum ProfileHiddenCharacters {
    /// Joiners that build emoji and some scripts' letters; other format characters are refused.
    private static let allowedFormatScalars: Set<Unicode.Scalar> = ["\u{200C}", "\u{200D}"]

    /// The server's own list of format characters. Unicode's format category covers all of
    /// them today; the list is checked as well so an older Unicode table can't let one through.
    private static let serverFormatRanges: [ClosedRange<UInt32>] = [
        0x00AD...0x00AD, 0x0600...0x0605, 0x061C...0x061C, 0x06DD...0x06DD, 0x070F...0x070F,
        0x0890...0x0891, 0x08E2...0x08E2, 0x180E...0x180E, 0x200B...0x200B, 0x200E...0x200F,
        0x202A...0x202E, 0x2060...0x2064, 0x2066...0x206F, 0xFEFF...0xFEFF, 0xFFF9...0xFFFB,
        0x110BD...0x110BD, 0x110CD...0x110CD, 0x13430...0x1343F, 0x1BCA0...0x1BCA3,
        0x1D173...0x1D17A, 0xE0001...0xE0001, 0xE0020...0xE007F
    ]

    /// Control and format characters (zero-width, bidi, soft hyphen, tags) and line or
    /// paragraph separators, except the two joiners. With `allowingLineFeed`, "\n" passes.
    static func isHidden(_ scalar: Unicode.Scalar, allowingLineFeed: Bool = false) -> Bool {
        if allowingLineFeed, scalar == "\n" { return false }
        if serverFormatRanges.contains(where: { $0.contains(scalar.value) }) { return true }
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: return true
        case .format: return !allowedFormatScalars.contains(scalar)
        default: return false
        }
    }
}

/// The optional few lines shown under the handle on the You tab.
nonisolated enum ProfileBio {
    /// Characters as people count them.
    static let maxLength = 150
    /// The account's limit, in UTF-16 units.
    static let storedMaxLength = 300
    static let maxLineBreaks = 2
    /// The account refuses a run of more accent marks than this on one letter.
    static let maxCombiningRun = 5
    /// The counter under the field appears from this many characters.
    static let counterThreshold = 120

    enum Problem: Equatable, Sendable {
        case tooLong
        case tooManyLines
        case hiddenCharacters
        case stackedMarks
        case notAllowed

        var message: String {
            switch self {
            case .tooLong:
                return "Use \(ProfileBio.maxLength) characters or fewer."
            case .tooManyLines:
                return "Keep your bio to \(ProfileBio.maxLineBreaks + 1) lines."
            case .hiddenCharacters:
                return "Remove the hidden or special characters."
            case .stackedMarks:
                return "Remove the stacked accent marks."
            case .notAllowed:
                return "Your bio has a word that isn't allowed."
            }
        }
    }

    /// What gets saved: Windows and old Mac line breaks become "\n", each line loses its
    /// trailing spaces, three or more line breaks in a row become two, and the whole is trimmed.
    static func normalized(_ raw: String) -> String {
        var scalars: [Unicode.Scalar] = []
        var previousWasCarriageReturn = false
        for scalar in raw.unicodeScalars {
            defer { previousWasCarriageReturn = scalar == "\r" }
            if scalar == "\r" {
                scalars.append("\n")
            } else if scalar == "\n", previousWasCarriageReturn {
                continue
            } else {
                scalars.append(scalar)
            }
        }
        let lines = String(String.UnicodeScalarView(scalars))
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> Substring in
                var line = Substring(line)
                while let last = line.unicodeScalars.last, isSpace(last) {
                    line = Substring(line.unicodeScalars.dropLast())
                }
                return line
            }
        var result = ""
        var breaks = 0
        for (index, line) in lines.enumerated() {
            if index > 0 { breaks += 1 }
            if line.isEmpty { continue }
            if !result.isEmpty { result += String(repeating: "\n", count: min(breaks, 2)) }
            result += line
            breaks = 0
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Why a typed bio can't be saved, or nil when it can. An empty bio is fine: it means none.
    static func problem(with raw: String) -> Problem? {
        let value = normalized(raw)
        guard !value.isEmpty else { return nil }
        let scalars = value.unicodeScalars
        if scalars.contains(where: { ProfileHiddenCharacters.isHidden($0, allowingLineFeed: true) }) {
            return .hiddenCharacters
        }
        if scalars.count(where: { $0 == "\n" }) > maxLineBreaks { return .tooManyLines }
        if longestCombiningRun(in: scalars) > maxCombiningRun { return .stackedMarks }
        if value.count > maxLength || value.utf16.count > storedMaxLength { return .tooLong }
        let words = value.lowercased().split(whereSeparator: { $0.isWhitespace })
        if words.contains(where: { WordFilter.containsBlockedWord(String($0)) }) { return .notAllowed }
        return nil
    }

    /// Characters as counted against `maxLength`, after tidying.
    static func length(of raw: String) -> Int {
        normalized(raw).count
    }

    private static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "\t" || scalar.properties.generalCategory == .spaceSeparator
    }

    private static func longestCombiningRun(in scalars: String.UnicodeScalarView) -> Int {
        var longest = 0
        var run = 0
        for scalar in scalars {
            switch scalar.properties.generalCategory {
            case .nonspacingMark, .spacingMark, .enclosingMark:
                run += 1
                longest = max(longest, run)
            default:
                run = 0
            }
        }
        return longest
    }
}

/// A short list of slurs and obvious profanity, matched with common letter swaps. Only the
/// app applies it.
nonisolated enum WordFilter {
    private static let blocked = [
        "fuck", "shit", "cunt", "bitch", "whore", "slut", "porn", "nigger", "nigga",
        "faggot", "retard"
    ]

    private static let swaps: [Character: Character] = [
        "0": "o", "1": "i", "3": "e", "4": "a", "5": "s", "$": "s"
    ]

    /// Lowercases, undoes the swaps, drops anything that isn't a letter, then looks for a
    /// blocked word anywhere in what's left.
    static func containsBlockedWord(_ text: String) -> Bool {
        let folded = String(text.lowercased().compactMap { character -> Character? in
            let swapped = swaps[character] ?? character
            return swapped.isLetter ? swapped : nil
        })
        return blocked.contains(where: folded.contains)
    }
}

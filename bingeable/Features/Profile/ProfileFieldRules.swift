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
    /// Joiners that build emoji and some scripts' letters; other format characters are refused.
    private static let allowedFormatScalars: Set<Unicode.Scalar> = ["\u{200C}", "\u{200D}"]

    /// Control and format characters (zero-width, bidi, soft hyphen) and line or paragraph
    /// separators, except the two joiners.
    private static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: true
        case .format: !allowedFormatScalars.contains(scalar)
        default: false
        }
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

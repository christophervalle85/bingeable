import Foundation

/// Checks for Create account, run before anything is sent. Sign in only checks that the
/// fields aren't empty.
nonisolated enum SignUpRules {
    static let minPasswordLength = 8
    static let maxPasswordLength = 64
    /// The reset server's limit. Only long runs of combined emoji reach it within 64 characters.
    static let maxPasswordBytes = 1_024
    static let maxEmailLength = 254
    /// The part of the email before "@" is only checked against the password from this length.
    static let minEmailNameLength = 4

    // MARK: Email

    enum EmailProblem: Equatable, Sendable {
        case missing
        case badShape

        var message: String {
            switch self {
            case .missing: "Enter your email."
            case .badShape: "Enter an email like name@example.com."
            }
        }
    }

    private static let emailShape = /^[^\s@]+@[^\s@]+\.[^\s@.]{2,}$/

    static func normalizedEmail(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func emailProblem(_ raw: String) -> EmailProblem? {
        let email = normalizedEmail(raw)
        if email.isEmpty { return .missing }
        guard email.count <= maxEmailLength, email.wholeMatch(of: emailShape) != nil else { return .badShape }
        return nil
    }

    /// What comes after "@", in lowercase. Nil unless the email has the right shape.
    static func emailDomain(_ raw: String) -> String? {
        let email = normalizedEmail(raw)
        guard emailProblem(email) == nil else { return nil }
        return email.split(separator: "@").last?.lowercased()
    }

    /// The email as accounts have it, whichever way it was typed: in lower case, with an international
    /// domain in its ASCII form. Whatever can't be converted only gets the lower case.
    static func accountEmail(_ raw: String) -> String {
        convertedEmail(raw) ?? normalizedEmail(raw).lowercased()
    }

    /// The same, but nil for what can't be an email.
    static func convertedEmail(_ raw: String) -> String? {
        // Lower case first: a few letters would turn into another domain otherwise.
        let email = normalizedEmail(raw).lowercased()
        guard let domain = emailDomain(email), let name = EmailDomainChecker.asciiName(domain) else { return nil }
        return email.dropLast(domain.count) + name
    }

    // MARK: Password

    enum PasswordProblem: Equatable, Sendable {
        case tooShort
        case tooLong
        /// Few enough characters, but too many bytes for the server.
        case tooManyBytes
        case common
        case containsEmailName

        var message: String {
            switch self {
            case .tooShort: "Use at least \(SignUpRules.minPasswordLength) characters."
            case .tooLong: "Use \(SignUpRules.maxPasswordLength) characters or fewer."
            case .tooManyBytes: "That password is too long. Try a shorter one."
            case .common: "That password is too common. Try something less guessable."
            case .containsEmailName: "Don't use your email's name in your password."
            }
        }
    }

    enum PasswordStrength: Equatable, Sendable {
        case tooShort
        case fine
        case strong

        var label: String {
            switch self {
            case .tooShort: "Too short"
            case .fine: "Fine"
            case .strong: "Strong"
            }
        }
    }

    /// Any characters are allowed, spaces and emoji included. Nothing is trimmed.
    static func passwordProblem(_ password: String, email: String) -> PasswordProblem? {
        if password.count < minPasswordLength { return .tooShort }
        if password.count > maxPasswordLength { return .tooLong }
        if password.utf8.count > maxPasswordBytes { return .tooManyBytes }
        let lowered = password.lowercased()
        if commonPasswords.contains(lowered) { return .common }
        let name = normalizedEmail(email).lowercased().split(separator: "@", maxSplits: 1).first.map(String.init) ?? ""
        if name.count >= minEmailNameLength, lowered.contains(name) { return .containsEmailName }
        return nil
    }

    /// A rough guide shown under the field: length counts most, then variety.
    static func strength(_ password: String) -> PasswordStrength {
        guard password.count >= minPasswordLength else { return .tooShort }
        if commonPasswords.contains(password.lowercased()) { return .fine }
        var kinds = 0
        if password.contains(where: \.isLowercase) { kinds += 1 }
        if password.contains(where: \.isUppercase) { kinds += 1 }
        if password.contains(where: \.isNumber) { kinds += 1 }
        if password.contains(where: { !$0.isLetter && !$0.isNumber }) { kinds += 1 }
        return password.count >= 16 || (password.count >= 12 && kinds >= 3) ? .strong : .fine
    }

    /// A short list of the passwords people pick most, compared without case.
    static let commonPasswords: Set<String> = [
        "password", "password1", "password12", "password123", "passw0rd", "p@ssw0rd", "p@ssword",
        "12345678", "123456789", "1234567890", "12341234", "11111111", "00000000", "87654321",
        "qwerty12", "qwerty123", "qwertyuiop", "1q2w3e4r", "1qaz2wsx", "asdfghjk", "asdf1234",
        "abcd1234", "abc12345", "iloveyou", "iloveyou1", "sunshine", "princess", "football",
        "baseball", "basketball", "superman", "trustno1", "welcome1", "welcome123", "letmein1",
        "dragon12", "monkey12", "starwars", "whatever", "computer", "internet", "changeme",
        "bingeable", "bingeable1", "netflix1", "netflix123"
    ]
}

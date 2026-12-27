import Foundation

/// Finds the address someone probably meant, such as gmail.com for gmial.com.
nonisolated enum EmailTypo {
    /// Only longer names: near a short one, such as aol.com, are too many other real domains.
    private static let suggested = [
        "gmail.com", "yahoo.com", "hotmail.com", "outlook.com", "icloud.com",
        "comcast.net", "verizon.net", "sbcglobal.net", "protonmail.com"
    ]
    /// Real domains with mail servers, most of them a letter or two away from the ones above.
    private static let correct = Set(suggested).union([
        "mail.com", "ymail.com", "email.com", "googlemail.com", "rocketmail.com", "fastmail.com", "cloud.com",
        "mailo.com", "hmail.com", "qmail.com", "imail.com", "gail.com", "pmail.com"
    ])
    private static let maxDistance = 2

    /// The same address at the domain that was probably meant, or nil.
    static func suggestion(for rawEmail: String) -> String? {
        guard let domain = SignUpRules.emailDomain(rawEmail), !correct.contains(domain), !isCountryDomain(domain) else { return nil }
        let closest = suggested
            .map { (domain: $0, distance: distance(from: domain, to: $0)) }
            .min { $0.distance < $1.distance }
        guard let closest, closest.distance <= maxDistance else { return nil }
        return SignUpRules.normalizedEmail(rawEmail).prefix { $0 != "@" } + "@" + closest.domain
    }

    /// Endings of two letters belong to countries, and yahoo.ca and gmail.co exist. ".cm" and
    /// ".om" are left out, because they are mostly a mistyped ".com".
    private static func isCountryDomain(_ domain: String) -> Bool {
        guard let ending = domain.split(separator: ".").last else { return false }
        return ending.count == 2 && ending != "cm" && ending != "om"
    }

    /// How many letters have to be added, dropped, replaced or swapped with the next one.
    static func distance(from first: String, to second: String) -> Int {
        let first = Array(first), second = Array(second)
        guard !first.isEmpty, !second.isEmpty else { return max(first.count, second.count) }
        var rows = [Array(0...second.count)]
        for i in 1...first.count {
            var row = [i]
            for j in 1...second.count {
                let replaced = rows[i - 1][j - 1] + (first[i - 1] == second[j - 1] ? 0 : 1)
                var best = min(rows[i - 1][j] + 1, row[j - 1] + 1, replaced)
                if i > 1, j > 1, first[i - 1] == second[j - 2], first[i - 2] == second[j - 1] {
                    best = min(best, rows[i - 2][j - 2] + 1)
                }
                row.append(best)
            }
            rows.append(row)
        }
        return rows[first.count][second.count]
    }
}

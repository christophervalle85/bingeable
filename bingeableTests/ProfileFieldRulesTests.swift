import Foundation
import Testing
@testable import bingeable

/// The same table as the server's username rules: `^[a-z][a-z0-9_]{1,18}[a-z0-9]$`, no "__",
/// and the reserved names and prefixes.
struct ProfileUsernameRuleTests {
    @Test("Usernames the server accepts", arguments: [
        "abc", "sam_99", "SAM_99", "  padded  ", "@sam", "a1_b2", "x9z",
        "a" + String(repeating: "b", count: 19),
        "helper", "rooted", "youtube", "maxine", "max", "teaspoon", "modern", "model", "teamster", "team_sam"
    ])
    func accepts(_ raw: String) {
        #expect(ProfileUsername.problem(with: raw) == nil)
    }

    @Test("Usernames refused, with the reason shown", arguments: [
        ("", ProfileUsername.Problem.tooShort),
        ("ab", .tooShort),
        ("a" + String(repeating: "b", count: 20), .tooLong),
        ("sam.99", .invalidCharacters),
        ("sam-99", .invalidCharacters),
        ("sâm", .invalidCharacters),
        ("ｓａｍ", .invalidCharacters),
        ("sam!", .invalidCharacters),
        ("9lives", .mustStartWithLetter),
        ("_sam", .mustStartWithLetter),
        ("sam_", .endsWithUnderscore),
        ("sa__m", .doubleUnderscore),
        ("admin", .reserved),
        ("bingeable", .reserved),
        ("support", .reserved),
        ("help", .reserved),
        ("root", .reserved),
        ("null", .reserved),
        ("undefined", .reserved),
        ("settings", .reserved),
        ("moderator", .reserved),
        ("staff", .reserved),
        ("official", .reserved),
        ("netflix", .reserved),
        ("disneyplus", .reserved),
        ("bingeable_fan", .reserved),
        ("officialsam", .reserved),
        ("admin2", .reserved),
        ("supportdesk", .reserved),
        ("staffpick", .reserved),
        ("mod", .reserved),
        ("mods", .reserved),
        ("team", .reserved),
        ("prime", .reserved),
        ("fuck_it", .notAllowed),
        ("sh1tshow", .notAllowed),
        ("b1tch_99", .notAllowed)
    ])
    func rejects(_ raw: String, problem: ProfileUsername.Problem) {
        #expect(ProfileUsername.problem(with: raw) == problem)
    }

    @Test("Typing lowercases and drops spaces and a leading @, keeping other characters to explain")
    func typing() {
        #expect(ProfileUsername.typed("@Sam Lee") == "samlee")
        #expect(ProfileUsername.typed("Sam.99") == "sam.99")
    }

    @Test("Stored usernames keep the older basic shape, so existing names still show")
    func storedShape() {
        #expect(ProfileUsername.sanitized("  Sam_99 ") == "sam_99")
        #expect(ProfileUsername.sanitized("9lives") == "9lives")
        #expect(ProfileUsername.sanitized("sam_") == "sam_")
        #expect(ProfileUsername.sanitized("Not Valid!") == "")
        #expect(ProfileUsername.sanitized("ab") == "")
    }

    @Test("Messages")
    func messages() {
        #expect(ProfileUsername.Problem.invalidCharacters.message == "Use letters, numbers and _")
        #expect(ProfileUsername.Problem.mustStartWithLetter.message == "Must start with a letter")
        #expect(ProfileUsername.Problem.reserved.message == "That name is reserved")
    }
}

struct ProfileDisplayNameRuleTests {
    @Test("Names that are fine", arguments: [
        "", "Sam", "  Sam   Lee  ", "José María", "O'Brien-Smith", "Dr. Who", "山田太郎", "Sam 🍿",
        "👨‍👩‍👧 family", "می‌خواهم", String(repeating: "n", count: 30)
    ])
    func accepts(_ raw: String) {
        #expect(ProfileDisplayName.problem(with: raw) == nil)
    }

    @Test("Names refused, with the reason", arguments: [
        (String(repeating: "n", count: 31), ProfileDisplayName.Problem.tooLong),
        (String(repeating: "🇺🇸", count: 30), .tooLong),
        ("Sam\nLee", .multipleLines),
        ("Sam\u{2028}Lee", .multipleLines),
        ("Sam\u{2029}Lee", .multipleLines),
        ("sam@home", .atSign),
        ("sam＠home", .atSign),
        ("sam﹫home", .atSign),
        ("Sam\u{200B}Lee", .hiddenCharacters),
        ("Sam\u{202E}Lee", .hiddenCharacters),
        ("Sam\u{00AD}Lee", .hiddenCharacters),
        ("Sam\u{0007}", .hiddenCharacters),
        ("http://sam", .link),
        ("visit www.sam", .link),
        ("sam.com", .link),
        ("Sam Shit", .notAllowed),
        ("F4ck Fuck", .notAllowed)
    ])
    func rejects(_ raw: String, problem: ProfileDisplayName.Problem) {
        #expect(ProfileDisplayName.problem(with: raw) == problem)
    }

    @Test("Spaces are trimmed and runs of them collapse")
    func normalizes() {
        #expect(ProfileDisplayName.normalized("  Sam \u{00A0}  Lee ") == "Sam Lee")
    }

    @Test("Words are checked one at a time, so names that only meet across a space are fine")
    func wordBoundaries() {
        #expect(ProfileDisplayName.problem(with: "Ash It") == nil)
    }
}

struct UsernameMessageTests {
    @Test("Availability results map to the field's status", arguments: [
        (UsernameAvailability.available, UsernameCheck.available, "Available"),
        (.yours, .yours, "That\u{2019}s yours"),
        (.taken, .taken, "That username is taken. Try another.")
    ])
    func availability(_ result: UsernameAvailability, check: UsernameCheck, message: String) {
        #expect(UsernameCheck(result) == check)
        #expect(check.message == message)
    }

    @Test("Errors map to the field's status", arguments: [
        (UsernameServiceError.taken, UsernameCheck.taken),
        (.offline, .offline),
        (.unavailable, .failed),
        (.failed, .failed)
    ])
    func errors(_ error: UsernameServiceError, check: UsernameCheck) {
        #expect(UsernameCheck(error) == check)
    }

    @Test("A refused read or write means the name is taken")
    func firestoreErrors() {
        let domain = UsernameServiceError.firestoreErrorDomain
        #expect(UsernameServiceError.from(NSError(domain: domain, code: 7)) == .taken)
        #expect(UsernameServiceError.from(NSError(domain: domain, code: 14)) == .offline)
        #expect(UsernameServiceError.from(NSError(domain: domain, code: 13)) == .failed)
        #expect(UsernameServiceError.from(URLError(.notConnectedToInternet)) == .offline)
    }

    @Test("Statuses with nothing to say", arguments: [UsernameCheck.idle, .checking])
    func silent(_ check: UsernameCheck) {
        #expect(check.message == nil)
    }
}

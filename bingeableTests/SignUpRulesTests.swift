import Foundation
import Testing
@testable import bingeable

struct SignUpRuleTests {
    @Test("Email shapes", arguments: [
        ("sam@example.com", nil),
        ("  sam@example.com  ", nil),
        ("sam.lee+tv@mail.example.co.uk", nil),
        ("", SignUpRules.EmailProblem.missing),
        ("   ", .missing),
        ("sam", .badShape),
        ("sam@example", .badShape),
        ("sam@@example.com", .badShape),
        ("sam lee@example.com", .badShape),
        ("@example.com", .badShape),
        ("sam@example.c", .badShape),
        (String(repeating: "a", count: 250) + "@x.co", .badShape)
    ] as [(String, SignUpRules.EmailProblem?)])
    func email(_ raw: String, problem: SignUpRules.EmailProblem?) {
        #expect(SignUpRules.emailProblem(raw) == problem)
    }

    @Test("Password rules", arguments: [
        ("correct horse", "sam@example.com", nil),
        ("  spaced  ", "sam@example.com", nil),
        ("🍿🍿🍿🍿🍿🍿🍿🍿", "sam@example.com", nil),
        ("short", "sam@example.com", SignUpRules.PasswordProblem.tooShort),
        ("1234567", "sam@example.com", .tooShort),
        (String(repeating: "a", count: 65), "sam@example.com", .tooLong),
        (String(repeating: "👨‍👩‍👧‍👦", count: 65), "sam@example.com", .tooLong),
        // 25 bytes each: 1,000 fit in the 1,024 allowed, 1,025 don't.
        (String(repeating: "👨‍👩‍👧‍👦", count: 40), "sam@example.com", nil),
        (String(repeating: "👨‍👩‍👧‍👦", count: 41), "sam@example.com", .tooManyBytes),
        ("password", "sam@example.com", .common),
        ("PASSWORD1", "sam@example.com", .common),
        ("qwerty123", "sam@example.com", .common),
        ("chris2024!", "chris@example.com", .containsEmailName),
        ("xxCHRISxx", "chris@example.com", .containsEmailName),
        // Under four characters, the email's name isn't checked.
        ("samsamsam", "sam@example.com", nil)
    ] as [(String, String, SignUpRules.PasswordProblem?)])
    func password(_ password: String, email: String, problem: SignUpRules.PasswordProblem?) {
        #expect(SignUpRules.passwordProblem(password, email: email) == problem)
    }

    @Test("The two length limits have their own messages")
    func lengthMessages() {
        #expect(SignUpRules.PasswordProblem.tooLong.message == "Use 64 characters or fewer.")
        #expect(SignUpRules.PasswordProblem.tooManyBytes.message == "That password is too long. Try a shorter one.")
    }

    @Test("Passwords are never trimmed")
    func notTrimmed() {
        #expect(SignUpRules.passwordProblem("  abcd  ", email: "") == nil, "Eight characters with the spaces")
    }

    @Test("Strength line", arguments: [
        ("abc", SignUpRules.PasswordStrength.tooShort),
        ("tvshows1", .fine),
        ("password", .fine),
        ("Binge-2024-tv", .strong),
        ("a long quiet evening", .strong)
    ])
    func strength(_ password: String, strength: SignUpRules.PasswordStrength) {
        #expect(SignUpRules.strength(password) == strength)
        #expect(["Too short", "Fine", "Strong"].contains(strength.label))
    }
}

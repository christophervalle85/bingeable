import Foundation
import Testing
@testable import bingeable

struct ProfileBioTests {
    @Test("Saving tidies the bio", arguments: [
        ("  Watching everything  ", "Watching everything"),
        ("\n\nFirst line\n", "First line"),
        ("One\n\n\n\nTwo", "One\n\nTwo"),
        ("One   \nTwo\t", "One\nTwo"),
        ("One \n  \n \n Two", "One\n\n Two"),
        ("Windows\r\nline\rbreaks", "Windows\nline\nbreaks"),
        ("\u{3000}Wide spaces\u{2003}", "Wide spaces"),
        ("", "")
    ])
    func normalization(raw: String, expected: String) {
        #expect(ProfileBio.normalized(raw) == expected)
    }

    @Test("Bios that are fine", arguments: [
        "",
        "Crime dramas and slow cooking shows",
        "Line one\nLine two\nLine three",
        "Ask me about @sam's list",
        "Family 👩‍👩‍👧 nights",
        "ZWNJ\u{200C}stays",
        "Accents: e\u{301}\u{301}\u{301}\u{301}\u{301}",
        String(repeating: "a", count: 150),
        String(repeating: "🇫🇷", count: 75)
    ])
    func accepted(bio: String) {
        #expect(ProfileBio.problem(with: bio) == nil)
    }

    @Test("Bios refused, with the reason", arguments: [
        ("Bell\u{0007}", ProfileBio.Problem.hiddenCharacters),
        ("Null\u{0000}char", .hiddenCharacters),
        ("Tab\tinside", .hiddenCharacters),
        ("Next\u{0085}line", .hiddenCharacters),
        ("Line\u{2028}separator", .hiddenCharacters),
        ("Paragraph\u{2029}separator", .hiddenCharacters),
        ("Zero\u{200B}width", .hiddenCharacters),
        ("Bidi \u{202E}override", .hiddenCharacters),
        ("Isolate \u{2066}x", .hiddenCharacters),
        ("Soft\u{00AD}hyphen", .hiddenCharacters),
        ("Byte\u{FEFF}order", .hiddenCharacters),
        ("Tag \u{E0041}letter", .hiddenCharacters),
        ("Mongolian\u{180E}separator", .hiddenCharacters),
        ("One\nTwo\nThree\nFour", .tooManyLines),
        ("Zalgo e\u{301}\u{302}\u{303}\u{304}\u{305}\u{306}", .stackedMarks),
        (String(repeating: "a", count: 151), .tooLong),
        (String(repeating: "🇫🇷", count: 76), .tooLong),
        ("Watch this sh1t", .notAllowed),
        ("Pure 5h1t", .notAllowed)
    ])
    func refused(bio: String, problem: ProfileBio.Problem) {
        #expect(ProfileBio.problem(with: bio) == problem)
    }

    @Test("Limits count characters as people see them and the account's UTF-16 units")
    func lengthLimits() {
        let flags = String(repeating: "🇯🇵", count: 75)
        #expect(flags.count == 75)
        #expect(flags.utf16.count == 300)
        #expect(ProfileBio.problem(with: flags) == nil)
        #expect(ProfileBio.problem(with: flags + "a") == .tooLong)
        #expect(ProfileBio.length(of: "  Hi  ") == 2)
    }

    @Test("A long run of blank lines is tidied rather than refused")
    func blankLinesCollapseBeforeTheLineCheck() {
        #expect(ProfileBio.problem(with: "One\n\n\n\n\nTwo") == nil)
        #expect(ProfileBio.problem(with: "One\n\nTwo\nThree") == .tooManyLines)
    }

    @Test("Words are checked one at a time, so words that only meet across a space are fine")
    func wordFilterPerWord() {
        #expect(ProfileBio.problem(with: "this hit show") == nil)
    }

    @Test("Messages")
    func messages() {
        #expect(ProfileBio.Problem.tooLong.message == "Use 150 characters or fewer.")
        #expect(ProfileBio.Problem.tooManyLines.message == "Keep your bio to 3 lines.")
    }
}

struct ProfileGenreOptionTests {
    @Test("The curated list has twelve named TV genres")
    func curatedList() {
        #expect(ProfileGenreOption.curatedOptions.count == 12)
        #expect(ProfileGenreOption.curatedOptions.allSatisfy { !$0.name.isEmpty })
        #expect(Set(ProfileGenreOption.curatedIDs).count == ProfileGenreOption.curatedIDs.count)
        #expect(ProfileGenreOption.name(for: 10765) == "Sci-Fi & Fantasy")
        #expect(ProfileGenreOption.name(for: 10762) == nil, "Kids is left out")
    }

    @Test("Sanitizing keeps curated ids once each, in order, and at most five")
    func sanitized() {
        #expect(ProfileGenreOption.sanitized([35, 99999, 18, 35, 80, 16, 37, 9648]) == [35, 18, 80, 16, 37])
        #expect(ProfileGenreOption.sanitized([]) == [])
    }
}

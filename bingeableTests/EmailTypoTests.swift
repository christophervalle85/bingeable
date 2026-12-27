import Testing
@testable import bingeable

struct EmailTypoTests {
    @Test("Close misses", arguments: [
        ("sam.rivera@gmial.com", "sam.rivera@gmail.com"),
        ("  Sam.Rivera+tv@GMIAL.com ", "Sam.Rivera+tv@gmail.com"),
        ("sam@gmail.con", "sam@gmail.com"),
        ("sam@gmial.con", "sam@gmail.com"),
        ("sam@gmail.cm", "sam@gmail.com"),
        ("sam@gmai.com", "sam@gmail.com"),
        ("sam@yahooo.com", "sam@yahoo.com"),
        ("sam@hotnail.com", "sam@hotmail.com"),
        ("sam@outlok.com", "sam@outlook.com"),
        ("sam@iclould.com", "sam@icloud.com"),
        ("sam@comcast.nte", "sam@comcast.net")
    ])
    func suggests(_ email: String, meant: String) {
        #expect(EmailTypo.suggestion(for: email) == meant)
    }

    @Test("Real domains and far misses are left alone", arguments: [
        "sam@gmail.com", "sam@GMAIL.com", "sam@icloud.com",
        // One or two letters from gmail.com, but real.
        "sam@mail.com", "sam@ymail.com", "sam@email.com", "sam@gmail.co", "sam@mailo.com", "sam@hmail.com",
        "sam@qmail.com", "sam@imail.com", "sam@gail.com", "sam@pmail.com",
        // Yahoo and Hotmail in other countries.
        "sam@yahoo.ca", "sam@yahoo.ro", "sam@hotmail.no", "sam@yahoo.co.uk", "sam@hotmail.fr",
        "sam@example.com", "sam@bingeable.app", "sam@gmails-shows.com", "sam@aol.con"
    ])
    func leavesAlone(_ email: String) {
        #expect(EmailTypo.suggestion(for: email) == nil)
    }

    @Test("Nothing is suggested for what isn't an email yet", arguments: ["", "sam", "sam@", "sam@gmail", "gmial.com"])
    func notAnEmail(_ text: String) {
        #expect(EmailTypo.suggestion(for: text) == nil)
    }

    @Test("Two neighbours swapped count once", arguments: [
        ("gmail.com", "gmail.com", 0), ("gmial.com", "gmail.com", 1), ("gmal.com", "gmail.com", 1),
        ("gmaill.com", "gmail.com", 1), ("gnail.con", "gmail.com", 2), ("", "abc", 3), ("abc", "", 3)
    ])
    func distance(_ first: String, _ second: String, distance: Int) {
        #expect(EmailTypo.distance(from: first, to: second) == distance)
    }
}

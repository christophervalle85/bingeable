import dnssd
import Foundation
import Synchronization
import Testing
@testable import bingeable

struct EmailDomainCheckerTests {
    private static let mailServer = Data([0, 10, 2, 109, 120, 0])
    private static let noServer = Data([0, 0, 0])
    private static let something = DNSAnswer.records([Data([1, 2, 3, 4])])

    private func verdict(on domain: String = "shows.example", _ dns: FakeDNS) async -> EmailDomainVerdict {
        // The time limit never passes here.
        await EmailDomainChecker(dns: dns, sleep: { _ in try await Task.sleep(for: .seconds(60)) }).verdict(on: domain)
    }

    // MARK: Refused

    @Test("A name that doesn't exist is refused")
    func noSuchDomain() async {
        #expect(await verdict(.missing()) == .notFound)
    }

    @Test("A domain whose only mail server is \".\" takes no email, even with an address")
    func nullMailServer() async {
        let dns = FakeDNS(mail: .records([Self.noServer]), address: Self.something, ipv4Address: Self.something,
                          zone: Self.something, root: Self.something)
        #expect(await verdict(dns) == .takesNoMail)
    }

    @Test("Endings that never get email are refused without asking", arguments: [
        "mac.local", "app.localhost", "sam.invalid", "wiki.internal", "1.168.192.in-addr.arpa", "MAC.LOCAL"
    ])
    func endingsWithoutMail(_ domain: String) async {
        let dns = FakeDNS.working
        #expect(await verdict(on: domain, dns) == .notFound)
        #expect(dns.asked.isEmpty)
    }

    // MARK: Accepted

    @Test("One real mail server is enough, whatever the other answers are")
    func mailServer() async {
        #expect(await verdict(FakeDNS(mail: .records([Self.mailServer]))) == .accepted)
        #expect(await verdict(FakeDNS(mail: .records([Self.noServer, Self.mailServer]))) == .accepted)
    }

    @Test("Without mail servers, either kind of address settles it, with no wait for the rest",
          arguments: [DNSQuestion.Kind.address, .ipv4Address])
    func addressOnly(_ kind: DNSQuestion.Kind) {
        var answers = EmailDomainAnswers()
        answers.add(.noRecords, to: DNSQuestion(name: "shows.example", kind: .mail))
        #expect(answers.verdict == nil)
        answers.add(Self.something, to: DNSQuestion(name: "shows.example", kind: kind))
        #expect(answers.verdict == .accepted)
    }

    /// The system reports a failed question as "no records". So this is a domain without an address
    /// whose mail servers couldn't be asked for, one whose servers are all down while its zone is
    /// still remembered, and one that is nothing but a zone. They can't be told apart.
    @Test("A domain that only answers as a zone is accepted")
    func onlyTheZone() async {
        let dns = FakeDNS(mail: .noRecords, address: .noRecords, ipv4Address: .noRecords,
                          zone: Self.something, root: Self.something)
        #expect(await verdict(dns) == .accepted)
        let withoutMailAnswer = FakeDNS(mail: .some(nil), address: .noRecords, ipv4Address: .noRecords,
                                        zone: Self.something, root: Self.something)
        #expect(await verdict(withoutMailAnswer) == .accepted)
    }

    @Test("With a mail server, a name isn't missing")
    func missingButForMail() async {
        #expect(await verdict(.missing(mail: .records([Self.mailServer]))) == .accepted)
        #expect(await verdict(.missing(mail: .some(nil))) == .accepted)
    }

    @Test("When the domain's own servers fail, it isn't missing")
    func serverFailure() async {
        #expect(await verdict(.missing(address: .noRecords)) == .accepted)
        #expect(await verdict(.missing(address: .some(nil))) == .accepted)
    }

    @Test("A server that denies the name only when asked for IPv6 isn't believed")
    func deniesIPv6() async {
        #expect(await verdict(.missing(ipv4Address: Self.something)) == .accepted)
        #expect(await verdict(.missing(ipv4Address: .some(nil))) == .accepted)
    }

    @Test("A name with a zone isn't missing")
    func missingButForZone() async {
        #expect(await verdict(.missing(zone: Self.something)) == .accepted)
        #expect(await verdict(.missing(zone: .some(nil))) == .accepted)
    }

    @Test("Offline, everything looks missing, the root too, and is accepted")
    func offline() async {
        #expect(await verdict(.missing(root: .noRecords)) == .accepted)
        #expect(await verdict(.missing(root: .some(nil))) == .accepted)
    }

    @Test("What can't be a domain name is accepted without asking", arguments: ["b..com", "a/b.com", "a\\032b.com", "ex ample.com"])
    func notAName(_ domain: String) async {
        let dns = FakeDNS.missing()
        #expect(await verdict(on: domain, dns) == .accepted)
        #expect(dns.asked.isEmpty)
    }

    // MARK: Time and cancelling

    @Test("After two seconds in all it is accepted, and the questions end", .timeLimit(.minutes(1)))
    func timeLimit() async {
        let dns = FakeDNS(address: .noSuchName)
        let waits = Mutex<[Duration]>([])
        let checker = EmailDomainChecker(dns: dns) { duration in waits.withLock { $0.append(duration) } }
        #expect(await checker.verdict(on: "slow.example") == .accepted)
        #expect(waits.withLock { $0 } == [.seconds(2)], "One limit for everything")
        #expect(dns.running == 0)
    }

    @Test("Once it is settled, the other questions end", .timeLimit(.minutes(1)))
    func endsTheRest() async {
        let dns = FakeDNS(mail: .records([Self.mailServer]))
        #expect(await verdict(dns) == .accepted)
        #expect(dns.running == 0)
    }

    @Test("Cancelling ends every question", .timeLimit(.minutes(1)))
    func cancelling() async {
        let dns = FakeDNS()
        let task = Task { await verdict(dns) }
        while dns.running < 5 { await Task.yield() }
        task.cancel()
        _ = await task.value
        #expect(dns.running == 0)
    }

    /// This computer's own name is known without a network.
    @Test("A question that is cancelled before it starts gets no answer", .timeLimit(.minutes(1)))
    func cancelledBeforeItStarts() async {
        let question = DNSQuestion(name: "localhost", kind: .ipv4Address)
        #expect(await SystemDNS().answer(to: question) == .records([Data([127, 0, 0, 1])]))
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await SystemDNS().answer(to: question)
        }
        #expect(await cancelled.value == nil)
    }

    // MARK: Names and codes

    @Test("International domains are asked about in ASCII", arguments: [
        ("bücher.de", "xn--bcher-kva.de"),
        ("BÜCHER.de", "xn--bcher-kva.de"),
        ("пример.рф", "xn--e1afmkfd.xn--p1ai"),
        ("Gmail.com", "gmail.com")
    ])
    func international(_ domain: String, name: String) async {
        let dns = FakeDNS.working
        #expect(await verdict(on: domain, dns) == .accepted)
        #expect(Set(dns.asked.map(\.name)) == [name, ""], "The domain, and the root")
    }

    @Test("The same code means a missing name only while the system still asks for IPv6")
    func codes() {
        let nothing = DNSServiceErrorType(kDNSServiceErr_NoSuchRecord)
        let ipv6 = UInt16(kDNSServiceType_AAAA), ipv4 = UInt16(kDNSServiceType_A), mail = UInt16(kDNSServiceType_MX)
        #expect(DNSAnswer(error: nothing, type: ipv6, kind: .address) == .noSuchName)
        #expect(DNSAnswer(error: nothing, type: ipv4, kind: .address) == .noRecords)
        #expect(DNSAnswer(error: nothing, type: ipv4, kind: .ipv4Address) == .noRecords)
        #expect(DNSAnswer(error: nothing, type: mail, kind: .mail) == .noRecords)
        for code in [kDNSServiceErr_Timeout, kDNSServiceErr_Refused, kDNSServiceErr_ServiceNotRunning,
                     kDNSServiceErr_NoRouter, kDNSServiceErr_PolicyDenied, kDNSServiceErr_Unknown] {
            #expect(DNSAnswer(error: DNSServiceErrorType(code), type: ipv6, kind: .address) == nil)
        }
    }

    @MainActor
    @Test("Tests never look a real domain up")
    func practiceChecker() async {
        let checker = AppContainer().emailDomainChecker
        #expect(checker is UITestEmailDomainChecker)
        #expect(await checker.verdict(on: "example.com") == .accepted)
        #expect(await checker.verdict(on: "totally-fake.zz") == .notFound)
    }
}

/// Answers from a list. A question that isn't on it waits until it is cancelled.
private nonisolated final class FakeDNS: DNSAsking {
    /// A name that doesn't exist, except for the answers given. `.some(nil)` is none at all.
    static func missing(
        mail: DNSAnswer?? = .noRecords, address: DNSAnswer?? = .noSuchName, ipv4Address: DNSAnswer?? = .noRecords,
        zone: DNSAnswer?? = .noRecords, root: DNSAnswer?? = .records([Data([1])])
    ) -> FakeDNS {
        FakeDNS(mail: mail, address: address, ipv4Address: ipv4Address, zone: zone, root: root)
    }
    static var working: FakeDNS {
        FakeDNS(mail: .records([Data([0, 10, 2, 109, 120, 0])]), address: .noRecords, ipv4Address: .noRecords,
                zone: .noRecords, root: .noRecords)
    }

    private let mail, address, ipv4Address, zone, root: DNSAnswer??
    private let log = Mutex((asked: [DNSQuestion](), running: 0))

    var asked: [DNSQuestion] { log.withLock { $0.asked } }
    var running: Int { log.withLock { $0.running } }

    init(
        mail: DNSAnswer?? = nil, address: DNSAnswer?? = nil, ipv4Address: DNSAnswer?? = nil,
        zone: DNSAnswer?? = nil, root: DNSAnswer?? = nil
    ) {
        self.mail = mail
        self.address = address
        self.ipv4Address = ipv4Address
        self.zone = zone
        self.root = root
    }

    func answer(to question: DNSQuestion) async -> DNSAnswer? {
        log.withLock {
            $0.asked.append(question)
            $0.running += 1
        }
        defer { log.withLock { $0.running -= 1 } }
        let listed = switch question.kind {
        case .mail: mail
        case .address: address
        case .ipv4Address: ipv4Address
        case .zone: question.name.isEmpty ? root : zone
        }
        if let listed { return listed }
        try? await Task.sleep(for: .seconds(60))
        return nil
    }
}

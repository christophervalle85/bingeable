import Foundation

nonisolated enum EmailDomainVerdict: Equatable, Sendable {
    /// Also whenever the answers leave room for doubt.
    case accepted
    case notFound
    /// The domain says itself that it takes no email.
    case takesNoMail
}

nonisolated protocol EmailDomainChecking: Sendable {
    /// Whether email to the domain could arrive. Cancelling ends the lookup.
    func verdict(on domain: String) async -> EmailDomainVerdict
}

/// Looks a domain up from this device. Nothing about it is logged or kept.
nonisolated struct EmailDomainChecker: EmailDomainChecking {
    /// For everything it asks together.
    static let limit = Duration.seconds(2)
    /// Endings that nobody has an email address at.
    private static let endingsWithoutMail: Set<String> = ["local", "localhost", "invalid", "internal", "arpa"]

    private let dns: any DNSAsking
    private let sleep: @Sendable (Duration) async throws -> Void

    init(
        dns: any DNSAsking = SystemDNS(),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.dns = dns
        self.sleep = sleep
    }

    private enum Event: Sendable {
        case answer(DNSQuestion, DNSAnswer?)
        case timeIsUp
    }

    func verdict(on domain: String) async -> EmailDomainVerdict {
        guard let name = Self.asciiName(domain) else { return .accepted }
        if let ending = name.split(separator: ".").last, Self.endingsWithoutMail.contains(String(ending)) {
            return .notFound
        }

        let questions = EmailDomainAnswers.questions(about: name)
        return await withTaskGroup(of: Event.self) { group in
            defer { group.cancelAll() }
            for question in questions {
                group.addTask { .answer(question, await dns.answer(to: question)) }
            }
            group.addTask {
                try? await sleep(Self.limit)
                return .timeIsUp
            }

            var answers = EmailDomainAnswers()
            var waitingFor = questions.count
            for await event in group {
                guard case let .answer(question, answer) = event else { break }
                answers.add(answer, to: question)
                if let verdict = answers.verdict { return verdict }
                waitingFor -= 1
                if waitingFor == 0 { break }
            }
            return .accepted
        }
    }

    /// The name as it is looked up: "bücher.de" is "xn--bcher-kva.de". Nil if it can't be one.
    static func asciiName(_ domain: String) -> String? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = domain
        guard let name = components.encodedHost?.lowercased(), name.utf8.count <= 253 else { return nil }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        let isName = labels.allSatisfy { label in
            (1...63).contains(label.utf8.count)
                && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        }
        return isName ? name : nil
    }
}

/// What is known about a domain so far.
nonisolated struct EmailDomainAnswers {
    private var mail: DNSAnswer?
    private var address: DNSAnswer?
    private var ipv4Address: DNSAnswer?
    private var zone: DNSAnswer?
    /// Answers even when the domain doesn't, unless lookups don't work at all.
    private var root: DNSAnswer?

    static func questions(about name: String) -> [DNSQuestion] {
        [
            DNSQuestion(name: name, kind: .mail),
            DNSQuestion(name: name, kind: .address),
            DNSQuestion(name: name, kind: .ipv4Address),
            DNSQuestion(name: name, kind: .zone),
            DNSQuestion(name: "", kind: .zone)
        ]
    }

    mutating func add(_ answer: DNSAnswer?, to question: DNSQuestion) {
        switch question.kind {
        case .mail: mail = answer
        case .address: address = answer
        case .ipv4Address: ipv4Address = answer
        case .zone where question.name.isEmpty: root = answer
        case .zone: zone = answer
        }
    }

    /// Nil until the answers settle it.
    var verdict: EmailDomainVerdict? {
        switch mail {
        case let .records(servers):
            return servers.count == 1 && Self.namesNoServer(servers[0]) ? .takesNoMail : .accepted
        case .noRecords:
            break
        case .noSuchName, nil:
            return nil
        }
        // Without mail servers of its own, a domain takes email at its address.
        if Self.hasRecords(address) || Self.hasRecords(ipv4Address) { return .accepted }
        // "Nothing there" is also what the system says when a server fails or the device is offline,
        // so one such answer proves nothing. A name counts as missing only if no question about it
        // found anything, and the one for IPv6 ended the way it does for a missing name. IPv4 is
        // asked for as well, because some servers deny a name that only has no IPv6. The root
        // makes it likely that lookups work, although its answer can be a remembered one.
        let isMissing = address == .noSuchName && ipv4Address == .noRecords && zone == .noRecords
        return isMissing && Self.hasRecords(root) ? .notFound : nil
    }

    private static func hasRecords(_ answer: DNSAnswer?) -> Bool {
        if case .records = answer { true } else { false }
    }

    /// A single mail server called "." says that the domain takes no email. Two bytes of
    /// priority come first, and "." is one zero byte.
    private static func namesNoServer(_ record: Data) -> Bool {
        record.count == 3 && record.last == 0
    }
}

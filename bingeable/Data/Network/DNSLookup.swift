import dnssd
import Foundation
import Synchronization

/// One question for the domain name system.
nonisolated struct DNSQuestion: Hashable, Sendable {
    enum Kind: Sendable {
        /// The servers that take the domain's email.
        case mail
        /// An IPv6 address or, if the name exists without one, an IPv4 address.
        case address
        case ipv4Address
        /// The record at the top of a domain that has name servers of its own.
        case zone
    }

    /// In ASCII, without a final dot. Empty for the root of all domains.
    let name: String
    let kind: Kind
}

nonisolated enum DNSAnswer: Equatable, Sendable {
    /// What each record holds, as it was sent.
    case records([Data])
    /// The system says this about a name without such records, about one that doesn't exist, and
    /// also when a server failed or the device is offline.
    case noRecords
    /// Only for `.address`. The system says this when it is offline too.
    case noSuchName

    /// What an answer without records means, or nil if it was no answer.
    ///
    /// The system has one code for "no such name" and "no such record". They differ in the type:
    /// it only goes on from IPv6 to IPv4 for a name that may exist.
    init?(error: DNSServiceErrorType, type: UInt16, kind: DNSQuestion.Kind) {
        switch Int(error) {
        case kDNSServiceErr_NoSuchRecord, kDNSServiceErr_NoSuchName:
            self = kind == .address && Int(type) == kDNSServiceType_AAAA ? .noSuchName : .noRecords
        default:
            return nil
        }
    }
}

nonisolated protocol DNSAsking: Sendable {
    /// Nil if no answer came. Cancelling ends the question at once.
    func answer(to question: DNSQuestion) async -> DNSAnswer?
}

/// Asks through the system, so the person's own DNS settings and VPN apply.
nonisolated struct SystemDNS: DNSAsking {
    func answer(to question: DNSQuestion) async -> DNSAnswer? {
        let query = SystemDNSQuery(question)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { query.start($0) }
        } onCancel: {
            query.finish(nil)
        }
    }
}

/// One question on its way. The lock guards who is waiting; the rest is only used on the queue.
private nonisolated final class SystemDNSQuery: @unchecked Sendable {
    private struct Waiting {
        var continuation: CheckedContinuation<DNSAnswer?, Never>?
        var isOver = false
    }

    private static let queue = DispatchQueue(label: "com.kovalle.bingeable.dns", qos: .userInitiated)

    private let question: DNSQuestion
    private let waiting = Mutex(Waiting())
    private var service: DNSServiceRef?
    private var records: [Data] = []

    init(_ question: DNSQuestion) {
        self.question = question
    }

    func start(_ continuation: CheckedContinuation<DNSAnswer?, Never>) {
        let isOver = waiting.withLock { waiting in
            if !waiting.isOver { waiting.continuation = continuation }
            return waiting.isOver
        }
        if isOver {
            continuation.resume(returning: nil)
        } else {
            Self.queue.async { self.ask() }
        }
    }

    /// Never waits for the queue, so a system that hangs can't hold up the answer.
    func finish(_ answer: DNSAnswer?) {
        let continuation = waiting.withLock { waiting in
            defer { waiting = Waiting(isOver: true) }
            return waiting.continuation
        }
        continuation?.resume(returning: answer)
        Self.queue.async { self.close() }
    }

    private func ask() {
        guard !waiting.withLock({ $0.isOver }) else { return }
        guard let attributes = DNSServiceAttributeCreate() else { return finish(nil) }
        defer { DNSServiceAttributeDeallocate(attributes) }
        if question.kind == .address,
           DNSServiceAttributeSetAAAAPolicy(attributes, kDNSServiceAAAAPolicyFallback) != kDNSServiceErr_NoError {
            return finish(nil)
        }

        // The system holds this query until `close()`.
        let context = Unmanaged.passRetained(self)
        var opened: DNSServiceRef?
        let error = withUnsafeMutablePointer(to: &opened) { pointer in
            pointer.withMemoryRebound(to: DNSServiceRef.self, capacity: 1) {
                DNSServiceQueryRecordWithAttribute(
                    // Without the flag, the system keeps quiet about a name that doesn't exist.
                    $0, DNSServiceFlags(kDNSServiceFlagsReturnIntermediates), 0,
                    question.name + ".", UInt16(question.kind.recordType), UInt16(kDNSServiceClass_IN), attributes,
                    { _, flags, _, error, _, type, _, length, bytes, _, context in
                        guard let context else { return }
                        let data = bytes.map { Data(bytes: $0, count: Int(length)) } ?? Data()
                        Unmanaged<SystemDNSQuery>.fromOpaque(context).takeUnretainedValue()
                            .receive(data, type: type, error: error, flags: flags)
                    },
                    context.toOpaque()
                )
            }
        }
        guard error == kDNSServiceErr_NoError, let opened else {
            context.release()
            return finish(nil)
        }
        service = opened
        if DNSServiceSetDispatchQueue(opened, Self.queue) != kDNSServiceErr_NoError { finish(nil) }
    }

    private func receive(_ data: Data, type: UInt16, error: DNSServiceErrorType, flags: DNSServiceFlags) {
        guard error == kDNSServiceErr_NoError else {
            return finish(DNSAnswer(error: error, type: type, kind: question.kind))
        }
        // Also told about: records that are gone, and the other name an alias leads to.
        if flags & kDNSServiceFlagsAdd != 0, question.kind.accepts(type) { records.append(data) }
        if flags & kDNSServiceFlagsMoreComing == 0, !records.isEmpty { finish(.records(records)) }
    }

    private func close() {
        guard let service else { return }
        self.service = nil
        DNSServiceRefDeallocate(service)
        Unmanaged.passUnretained(self).release()
    }
}

private nonisolated extension DNSQuestion.Kind {
    var recordType: Int {
        switch self {
        case .mail: kDNSServiceType_MX
        case .address: kDNSServiceType_AAAA
        case .ipv4Address: kDNSServiceType_A
        case .zone: kDNSServiceType_SOA
        }
    }

    func accepts(_ type: UInt16) -> Bool {
        Int(type) == recordType || (self == .address && Int(type) == kDNSServiceType_A)
    }
}

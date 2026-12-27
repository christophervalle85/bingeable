#if DEBUG
/// Stands in for the domain lookup in tests, previews and runs with local emulators. It asks
/// nobody, and refuses only `totally-fake.zz`.
nonisolated struct UITestEmailDomainChecker: EmailDomainChecking {
    func verdict(on domain: String) async -> EmailDomainVerdict {
        domain == "totally-fake.zz" ? .notFound : .accepted
    }
}
#endif

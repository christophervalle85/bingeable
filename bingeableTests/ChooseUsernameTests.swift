import Foundation
import Testing
@testable import bingeable

@MainActor
struct ChooseUsernameModelTests {
    let uid = "uid-sam"
    let scope = ProfileScopeKey.signedIn("sam@example.com")

    private func makeModel(
        _ service: FakeUsernameService,
        store: ProfileSettingsStore? = nil,
        gate: AccountUsernameGate? = nil
    ) -> ChooseUsernameModel {
        let gate = gate ?? AccountUsernameGate()
        gate.begin(uid: uid, knownUsername: "")
        return ChooseUsernameModel(uid: uid, scope: scope, service: service,
                                   store: store ?? ProfileTestSupport.makeStore(), gate: gate,
                                   sleep: { _ in })
    }

    private func type(_ text: String, into model: ChooseUsernameModel) async {
        model.username = text
        model.usernameDidChange()
        await model.pendingCheck?.value
    }

    @Test("Typing lowercases the name and checks it once the typing pauses")
    func checksAfterTyping() async {
        let service = FakeUsernameService()
        let model = makeModel(service)
        await type("@Sam_99", into: model)
        #expect(model.username == "sam_99")
        #expect(service.checked == ["sam_99"])
        #expect(model.check == .available)
        #expect(model.check.message == "Available")
        #expect(model.canContinue)
    }

    @Test("A name that breaks the rules says why and isn't sent for checking")
    func invalidNameIsNotChecked() async {
        let service = FakeUsernameService()
        let model = makeModel(service)
        await type("9lives", into: model)
        #expect(model.check == .invalid(.mustStartWithLetter))
        #expect(model.check.message == "Must start with a letter")
        #expect(service.checked.isEmpty)
        #expect(!model.canContinue)
    }

    @Test("Taken and offline checks show their status")
    func checkResults() async {
        let service = FakeUsernameService()
        service.availability = .success(.taken)
        let model = makeModel(service)
        await type("sam_99", into: model)
        #expect(model.check == .taken)
        #expect(model.check.message == "Taken")
        #expect(!model.canContinue)

        service.availability = .failure(.offline)
        await type("sam_98", into: model)
        #expect(model.check == .offline)
        #expect(model.isOffline)
        #expect(model.canContinue, "The claim makes the final call")
    }

    @Test("A claim refused as permission denied shows Taken and checks again")
    func refusedClaimShowsTaken() async {
        let service = FakeUsernameService()
        service.claimError = UsernameServiceError.from(
            NSError(domain: UsernameServiceError.firestoreErrorDomain, code: UsernameServiceError.permissionDeniedCode)
        )
        let store = ProfileTestSupport.makeStore()
        let gate = AccountUsernameGate()
        let model = makeModel(service, store: store, gate: gate)
        await type("sam_99", into: model)
        service.availability = .success(.taken)

        #expect(await model.claim() == false)
        #expect(model.claimMessage == "That username is taken.")
        #expect(model.check == .taken)
        await model.pendingCheck?.value
        #expect(service.checked == ["sam_99", "sam_99"], "Checked again after the refusal")
        #expect(store.storedSettings(for: scope)?.username ?? "" == "")
        #expect(gate.status == .checking)
    }

    @Test("Offline claims say a connection is needed")
    func offlineClaim() async {
        let service = FakeUsernameService()
        service.claimError = .offline
        let model = makeModel(service)
        await type("sam_99", into: model)
        #expect(await model.claim() == false)
        #expect(model.claimMessage == ChooseUsernameModel.offlineMessage)
        #expect(model.isOffline)
    }

    @Test("A successful claim stores the username, lets the account in and saves the name")
    func successfulClaim() async throws {
        let service = FakeUsernameService()
        let store = ProfileTestSupport.makeStore()
        let gate = AccountUsernameGate()
        let model = makeModel(service, store: store, gate: gate)
        await type("Sam_99", into: model)
        model.displayName = "  Sam   Lee "
        #expect(await model.claim())
        #expect(service.claims == ["sam_99"])
        let saved = try #require(store.storedSettings(for: scope))
        #expect(saved.username == "sam_99")
        #expect(saved.displayName == "Sam Lee")
        #expect(saved.accountUID == uid)
        #expect(gate.status == .satisfied)
        #expect(gate.claimedUsername(for: uid) == "sam_99")
    }

    @Test("A display name that breaks the rules blocks Continue")
    func badDisplayNameBlocks() async {
        let service = FakeUsernameService()
        let model = makeModel(service)
        await type("sam_99", into: model)
        model.displayName = "sam@home"
        #expect(model.displayNameProblem == .atSign)
        #expect(!model.canContinue)
        #expect(await model.claim() == false)
        #expect(service.claims.isEmpty)
    }
}

@MainActor
struct AccountUsernameGateTests {
    @Test("A signed-in account without a username sees Choose your username")
    func signedInWithoutUsernameIsAsked() {
        let gate = AccountUsernameGate()
        let service = FakeProfileService()
        let controller = ProfileSyncController(service: service, store: ProfileTestSupport.makeStore(), usernameGate: gate)
        controller.authStateDidChange(.signedIn(uid: "uid-sam", email: "sam@example.com"))
        #expect(gate.status == .checking)
        #expect(LaunchGateView.screen(for: .signedIn(uid: "uid-sam", email: "sam@example.com"), gate: gate.status)
                == .accountCheck)

        service.send(ProfileDocumentSnapshot(profile: RemoteProfile(displayName: "Sam"), isFromCache: false,
                                             hasPendingWrites: false))
        #expect(gate.status == .required)
        #expect(LaunchGateView.screen(for: .signedIn(uid: "uid-sam", email: "sam@example.com"), gate: gate.status)
                == .chooseUsername(uid: "uid-sam", email: "sam@example.com"))
    }

    @Test("An account with a username goes straight to the app")
    func accountWithUsernameEntersApp() {
        let gate = AccountUsernameGate()
        let service = FakeProfileService()
        let controller = ProfileSyncController(service: service, store: ProfileTestSupport.makeStore(), usernameGate: gate)
        controller.authStateDidChange(.signedIn(uid: "uid-sam", email: "sam@example.com"))
        service.send(ProfileDocumentSnapshot(profile: RemoteProfile(username: "sam_99"), isFromCache: true,
                                             hasPendingWrites: false))
        #expect(gate.status == .satisfied)
        #expect(LaunchGateView.screen(for: .signedIn(uid: "uid-sam", email: nil), gate: gate.status) == .app)

        controller.authStateDidChange(.signedOut)
        #expect(gate.status == .notRequired)
    }

    @Test("A cached copy without a username asks only after a short wait")
    func cachedCopyWaits() async {
        let sleeper = ManualGateSleep()
        let gate = AccountUsernameGate(sleep: { _ in await sleeper.wait() })
        gate.begin(uid: "uid-sam", knownUsername: "")
        gate.accountReported(username: "", fromServer: false, uid: "uid-sam")
        #expect(gate.status == .checking)
        await sleeper.release()
        #expect(await ProfileTestSupport.waitUntil { gate.status == .required })
    }

    @Test("Guests and signed-out sessions are never asked", arguments: [
        AccountUsernameGate.Status.notRequired, .checking, .required, .satisfied
    ])
    func guestsAreNeverAsked(status: AccountUsernameGate.Status) {
        #expect(LaunchGateView.screen(for: .guestLocal, gate: status) == .app)
        #expect(LaunchGateView.screen(for: .signedOut, gate: status) == .auth)
    }

    @Test("Without profile sync, nobody is held at the gate")
    func syncUnavailable() {
        let gate = AccountUsernameGate()
        let controller = ProfileSyncController(service: NoopProfileSyncService(), store: ProfileTestSupport.makeStore(),
                                               usernameGate: gate)
        controller.authStateDidChange(.signedIn(uid: "uid-sam", email: nil))
        #expect(gate.status == .notRequired)
    }
}

// MARK: - Fakes

@MainActor
final class FakeUsernameService: UsernameServicing {
    var availability: Result<UsernameAvailability, UsernameServiceError> = .success(.available)
    var claimError: UsernameServiceError?
    private(set) var checked: [String] = []
    private(set) var claims: [String] = []

    func availability(of name: String, for _: String) async throws(UsernameServiceError) -> UsernameAvailability {
        checked.append(name)
        return try availability.get()
    }

    func claim(_ name: String, for _: String) async throws(UsernameServiceError) {
        if let claimError { throw claimError }
        claims.append(name)
    }
}

@MainActor
private final class FakeProfileService: ProfileSyncServicing {
    private var onChange: (@MainActor (Result<ProfileDocumentSnapshot, Error>) -> Void)?

    func send(_ snapshot: ProfileDocumentSnapshot) { onChange?(.success(snapshot)) }

    func observeProfile(
        for _: String, onChange: @escaping @MainActor (Result<ProfileDocumentSnapshot, Error>) -> Void
    ) throws -> ProfileObservation {
        self.onChange = onChange
        return ProfileObservation { [weak self] in self?.onChange = nil }
    }

    func write(_: ProfileUpload, for _: String, documentExists _: Bool) async throws {}
    func uploadIfAbsent(_: ProfileUpload, for _: String) async throws -> Bool { false }
    func fetchPhoto(for _: String) async throws -> Data? { nil }
}

private actor ManualGateSleep {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isReleased = false

    func wait() async {
        if isReleased { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        isReleased = true
        let held = waiters
        waiters = []
        held.forEach { $0.resume() }
    }
}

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
struct ChooseUsernameRaceTests {
    let uid = "uid-sam"
    let scope = ProfileScopeKey.signedIn("sam@example.com")

    private func makeModel(_ service: any UsernameServicing) -> ChooseUsernameModel {
        let gate = AccountUsernameGate(sleep: { _ in try await Task.sleep(for: .seconds(60)) })
        gate.begin(uid: uid, knownUsername: "")
        return ChooseUsernameModel(uid: uid, scope: scope, service: service, store: ProfileTestSupport.makeStore(),
                                   gate: gate, sleep: { _ in })
    }

    @Test("A refused claim for a name that still looks free says it couldn't be saved, not Taken")
    func refusedButFree() async {
        let service = FakeUsernameService()
        service.claimError = .taken
        let model = makeModel(service)
        model.username = "sam_99"
        model.usernameDidChange()
        await model.pendingCheck?.value
        #expect(await model.claim() == false)
        #expect(model.claimMessage == ChooseUsernameModel.takenMessage)
        await model.pendingCheck?.value
        #expect(model.check == .available)
        #expect(model.claimMessage == "Couldn't save that name. Try again.")
    }

    @Test("A check for a name that has since changed is dropped")
    func staleCheckIsDropped() async {
        let service = GatedUsernameService()
        let model = makeModel(service)
        model.username = "sam_99"
        model.usernameDidChange()
        #expect(await ProfileTestSupport.waitUntil { service.waiting == 1 })
        model.username = "sam_98"
        model.usernameDidChange()
        #expect(await ProfileTestSupport.waitUntil { service.waiting == 2 })
        service.answer(0, .taken)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(model.check == .checking, "The answer for sam_99 doesn't land on sam_98")
        service.answer(1, .available)
        await model.pendingCheck?.value
        #expect(model.check == .available)
    }

    @Test("Claiming while a check runs cancels the check")
    func claimCancelsCheck() async {
        let service = GatedUsernameService()
        let model = makeModel(service)
        model.username = "sam_99"
        model.usernameDidChange()
        #expect(await ProfileTestSupport.waitUntil { service.waiting == 1 })
        #expect(model.canContinue)
        #expect(await model.claim())
        #expect(model.pendingCheck == nil)
        service.answer(0, .taken)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(model.check != .taken)
    }

    @Test("Until the server has answered for the account, Continue stays off")
    func unconfirmedAccountCantClaim() async {
        let service = FakeUsernameService()
        let model = makeModel(service)
        model.isAccountConfirmed = false
        model.username = "sam_99"
        model.usernameDidChange()
        await model.pendingCheck?.value
        #expect(model.check == .available)
        #expect(!model.canContinue)
        #expect(model.isOffline)
        #expect(await model.claim() == false)
        #expect(service.claims.isEmpty)
        model.isAccountConfirmed = true
        #expect(model.canContinue)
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
                == .accountCheck(email: "sam@example.com"))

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

    @Test("An unfinished deletion wins over every username state", arguments: [
        AccountUsernameGate.Status.notRequired, .checking, .required, .satisfied
    ])
    func unfinishedDeletionWins(status: AccountUsernameGate.Status) {
        let state = SessionManager.AuthState.signedIn(uid: "uid-sam", email: "sam@example.com")
        #expect(LaunchGateView.screen(for: state, gate: status, deletion: .unfinished)
                == .unfinishedDeletion(email: "sam@example.com"))
        #expect(LaunchGateView.screen(for: .signedOut, gate: status, deletion: .unfinished) == .auth)
        #expect(LaunchGateView.screen(for: .guestLocal, gate: status, deletion: .unfinished) == .app)
    }

    @Test("While the account may have been deleted elsewhere, no username is asked for")
    func checkingDeletionNeverAsks() {
        let state = SessionManager.AuthState.signedIn(uid: "uid-sam", email: nil)
        #expect(LaunchGateView.screen(for: state, gate: .required, deletion: .checking) == .accountCheck(email: nil))
        #expect(LaunchGateView.screen(for: state, gate: .satisfied, deletion: .checking) == .app)
    }

    @Test("The message about an unfinished deletion points to where the account can be deleted again")
    func deleteAgainPlaces() {
        #expect(LaunchGateView.Screen.app.deleteAgain == .inSettings)
        #expect(LaunchGateView.Screen.chooseUsername(uid: "uid-sam", email: nil).deleteAgain == .below)
        #expect(LaunchGateView.Screen.auth.deleteAgain == nil)
        #expect(LaunchGateView.Screen.accountCheck(email: nil).deleteAgain == nil)
        #expect(LaunchGateView.Screen.unfinishedDeletion(email: nil).deleteAgain == nil)
        #expect(IncompleteDeletionBanner.text(.inSettings).hasSuffix("You can delete it again in Settings."))
        #expect(IncompleteDeletionBanner.text(.below).hasSuffix("You can delete it again below."))
    }

    @Test("A listener failure shows the screen in its offline state")
    func listenerFailure() {
        let gate = AccountUsernameGate(sleep: { _ in try await Task.sleep(for: .seconds(60)) })
        gate.begin(uid: "uid-sam", knownUsername: "")
        gate.listenerFailed(uid: "uid-sam")
        #expect(gate.status == .required)
        #expect(!gate.hasServerCopy)
    }

    @Test("Signing out from Choose your username ends the gate")
    func signOutEndsGate() {
        let gate = AccountUsernameGate()
        let service = FakeProfileService()
        let controller = ProfileSyncController(service: service, store: ProfileTestSupport.makeStore(), usernameGate: gate)
        controller.authStateDidChange(.signedIn(uid: "uid-sam", email: "sam@example.com"))
        service.send(ProfileDocumentSnapshot(profile: nil, isFromCache: false, hasPendingWrites: false))
        #expect(gate.status == .required)
        #expect(gate.hasServerCopy)
        controller.authStateDidChange(.signedOut)
        #expect(gate.status == .notRequired)
        #expect(gate.uid == nil)
        #expect(!gate.hasServerCopy)
    }

    @Test("With no server copy, the wait ends on Choose your username, offline")
    func graceWithoutAnyCopy() async {
        let sleeper = ManualGateSleep()
        let gate = AccountUsernameGate(sleep: { _ in await sleeper.wait() })
        gate.begin(uid: "uid-sam", knownUsername: "")
        #expect(gate.status == .checking)
        await sleeper.release()
        #expect(await ProfileTestSupport.waitUntil { gate.status == .required })
        #expect(!gate.hasServerCopy)
    }

    @Test("A server copy inside the wait cancels it")
    func serverCopyCancelsGrace() async {
        let sleeper = ManualGateSleep()
        let gate = AccountUsernameGate(sleep: { _ in await sleeper.wait() })
        gate.begin(uid: "uid-sam", knownUsername: "")
        gate.accountReported(username: "", fromServer: false, uid: "uid-sam")
        gate.accountReported(username: "sam_99", fromServer: true, uid: "uid-sam")
        #expect(gate.status == .satisfied)
        await sleeper.release()
        try? await Task.sleep(for: .milliseconds(30))
        #expect(gate.status == .satisfied)
    }

    @Test("A server copy without a username overrides one known on this device")
    func serverOverridesKnownUsername() {
        let gate = AccountUsernameGate()
        gate.begin(uid: "uid-sam", knownUsername: "sam_99")
        #expect(gate.status == .satisfied)
        gate.accountReported(username: "", fromServer: false, uid: "uid-sam")
        #expect(gate.status == .satisfied, "A cached copy doesn't")
        gate.accountReported(username: "", fromServer: true, uid: "uid-sam")
        #expect(gate.status == .required)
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

/// Holds each availability check until the test answers it.
@MainActor
final class GatedUsernameService: UsernameServicing {
    private var waiters: [CheckedContinuation<UsernameAvailability, Never>?] = []
    var waiting: Int { waiters.count }

    func availability(of _: String, for _: String) async throws(UsernameServiceError) -> UsernameAvailability {
        await withCheckedContinuation { waiters.append($0) }
    }

    func claim(_: String, for _: String) async throws(UsernameServiceError) {}

    func answer(_ index: Int, _ result: UsernameAvailability) {
        waiters[index]?.resume(returning: result)
        waiters[index] = nil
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

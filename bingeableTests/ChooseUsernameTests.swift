import Foundation
import Testing
@testable import bingeable

@MainActor
struct ChooseUsernameModelTests {
    let uid = "uid-sam"
    let scope = ProfileScopeKey.signedIn("uid-sam")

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
        #expect(model.check.message == "That username is taken. Try another.")
        #expect(!model.canContinue)

        service.availability = .failure(.offline)
        await type("sam_98", into: model)
        #expect(model.check == .offline)
        #expect(model.isOffline)
        #expect(model.canContinue, "Continue checks again")
    }

    @Test("Continue goes on with a name that was just checked, without asking again")
    func confirmsACheckedName() async {
        let service = FakeUsernameService()
        let model = makeModel(service)
        await type("sam_99", into: model)
        #expect(await model.confirm())
        #expect(service.checked == ["sam_99"])
        #expect(service.claims.isEmpty, "Nothing is claimed yet")
    }

    @Test("Continue checks a name that has no answer yet, and stops unless it is free")
    func confirmChecksFirst() async {
        let service = FakeUsernameService()
        service.availability = .failure(.offline)
        let model = makeModel(service)
        await type("sam_99", into: model)
        #expect(await model.confirm() == false)
        #expect(model.isOffline)
        service.availability = .success(.taken)
        #expect(await model.confirm() == false)
        #expect(model.check == .taken)
        #expect(await model.confirm() == false)
        #expect(service.checked.count == 3, "A taken name isn't asked about again")
        service.availability = .success(.available)
        await type("sam_98", into: model)
        #expect(await model.confirm())
    }

    @Test("A claim refused as permission denied shows Taken")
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

        #expect(await model.claim("sam_99") == false)
        #expect(service.checked == ["sam_99", "sam_99"], "Checked again after the refusal")
        #expect(model.check == .taken)
        #expect(model.claimMessage == nil, "The line under the field says it")
        #expect(store.storedSettings(for: scope)?.username ?? "" == "")
        #expect(gate.status == .checking)
    }

    @Test("Claims that got no answer say why, and can be sent again")
    func unansweredClaims() async {
        let service = FakeUsernameService()
        service.claimError = .offline
        let model = makeModel(service)
        await type("sam_99", into: model)
        #expect(await model.claim("sam_99") == false)
        #expect(model.claimMessage == ChooseUsernameModel.offlineMessage)
        service.claimError = .failed
        #expect(await model.claim("sam_99") == false)
        #expect(model.claimMessage == ChooseUsernameModel.failedMessage)
        service.claimError = nil
        #expect(await model.claim("sam_99"))
        #expect(model.claimMessage == nil)
    }

    @Test("A successful claim stores the username and keeps the account's name")
    func successfulClaim() async throws {
        let service = FakeUsernameService()
        let store = ProfileTestSupport.makeStore()
        let gate = AccountUsernameGate()
        store.applySynced(ProfileSettings(displayName: "Sam Lee", avatarStyle: .classic, bio: "",
                                          subscribedProviderIDs: []), scope: scope)
        let model = makeModel(service, store: store, gate: gate)
        await type("Sam_99", into: model)
        #expect(await model.claim("sam_99"))
        #expect(service.claims == ["sam_99"])
        let saved = try #require(store.storedSettings(for: scope))
        #expect(saved.username == "sam_99")
        #expect(saved.displayName == "Sam Lee")
        #expect(saved.accountUID == uid)
        #expect(gate.status == .satisfied)
        #expect(gate.claimedUsername(for: uid) == "sam_99")
    }

    @Test("A claim whose answer was lost counts once the server says the name is this account's")
    func lostAnswer() async {
        let service = FakeUsernameService()
        service.claimError = .offline
        let gate = AccountUsernameGate()
        let store = ProfileTestSupport.makeStore()
        let model = makeModel(service, store: store, gate: gate)
        await type("sam_99", into: model)
        #expect(await model.claim("sam_99") == false)
        // A username can't be claimed twice, so the server refuses the second try.
        service.claimError = .taken
        service.availability = .success(.yours)
        #expect(await model.claim("sam_99"))
        #expect(gate.claimedUsername(for: uid) == "sam_99")
        #expect(store.storedSettings(for: scope)?.username == "sam_99")
    }
}

@MainActor
struct ChooseUsernameRaceTests {
    let uid = "uid-sam"
    let scope = ProfileScopeKey.signedIn("uid-sam")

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
        #expect(await model.claim("sam_99") == false)
        #expect(model.check == .available)
        #expect(model.claimMessage == "Your profile wasn\u{2019}t created. Try again.")
        #expect(model.canContinue)
    }

    @Test("A refused claim is only called Taken if the server says whose the name is", arguments: [
        (UsernameServiceError.taken, nil),
        (.offline, "You\u{2019}re offline. Creating your profile needs a connection."),
        (.failed, "Your profile wasn\u{2019}t created. Try again.")
    ])
    func refusedThenNoAnswer(_ error: UsernameServiceError, message: String?) async {
        let service = FakeUsernameService()
        service.claimError = .taken
        let model = makeModel(service)
        model.username = "sam_99"
        model.usernameDidChange()
        await model.pendingCheck?.value
        service.availability = .failure(error)
        #expect(await model.claim("sam_99") == false)
        #expect((model.check == .taken) == (error == .taken))
        #expect(model.claimMessage == message)
    }

    @Test("A name edited while Continue checks it doesn't go on")
    func editedWhileConfirming() async {
        let service = GatedUsernameService()
        let model = makeModel(service)
        model.username = "sam_99"
        model.usernameDidChange()
        let confirmation = Task { await model.confirm() }
        #expect(await ProfileTestSupport.waitUntil { model.isConfirming && service.waiting >= 1 })
        let asked = service.waiting
        model.username = "sam_98"
        model.usernameDidChange()
        #expect(await ProfileTestSupport.waitUntil { service.waiting == asked + 1 })
        for index in 0..<service.waiting { service.answer(index, .available) }
        #expect(await confirmation.value == false)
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
        #expect(await model.claim("sam_99"))
        #expect(model.pendingCheck == nil)
        service.answer(0, .taken)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(model.check != .taken)
    }

    @Test("A claim answered after signing out saves nothing on the device")
    func answeredAfterSignOut() async {
        let gate = AccountUsernameGate()
        gate.begin(uid: uid, knownUsername: "")
        let store = ProfileTestSupport.makeStore()
        let service = FakeUsernameService()
        service.onClaim = { gate.end() }
        let model = ChooseUsernameModel(uid: uid, scope: scope, service: service, store: store, gate: gate)
        #expect(await model.claim("sam_99") == false)
        #expect(service.claims == ["sam_99"])
        #expect(store.storedSettings(for: scope) == nil)
        #expect(gate.status == .notRequired)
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
        #expect(await model.confirm() == false)
        #expect(await model.claim("sam_99") == false)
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

    @Test("The app stays when only the account's email changes; another account is checked")
    func emailChangeStaysInTheApp() {
        let gate = AccountUsernameGate()
        let service = FakeProfileService()
        let controller = ProfileSyncController(service: service, store: ProfileTestSupport.makeStore(), usernameGate: gate)
        func show(_ state: SessionManager.AuthState) -> LaunchGateView.Screen {
            controller.authStateDidChange(state)
            return LaunchGateView.screen(for: state, gate: gate.status)
        }
        _ = show(.signedIn(uid: "uid-sam", email: "sam@example.com"))
        service.send(ProfileDocumentSnapshot(profile: RemoteProfile(username: "sam_99"), isFromCache: false,
                                             hasPendingWrites: false))
        #expect(show(.signedIn(uid: "uid-sam", email: "sam.new@example.com")) == .app)
        #expect(show(.signedIn(uid: "uid-sam", email: nil)) == .app)
        #expect(gate.hasServerCopy)
        #expect(show(.signedIn(uid: "uid-kim", email: "sam@example.com")) == .accountCheck(email: "sam@example.com"))
    }

    @Test("Set up your profile follows a picked name and stays through its claim until it is done")
    func setUpProfileFollowsAPickedName() {
        let state = SessionManager.AuthState.signedIn(uid: "uid-sam", email: nil)
        let gate = AccountUsernameGate()
        func screen(deletion: SessionManager.AccountDeletionState = .none) -> LaunchGateView.Screen {
            LaunchGateView.screen(for: state, gate: gate.status, isSettingUpProfile: gate.isSettingUpProfile,
                                  deletion: deletion)
        }
        gate.begin(uid: "uid-sam", knownUsername: "")
        gate.beginProfileSetUp(uid: "uid-sam")
        #expect(!gate.isSettingUpProfile, "Not before the account is known to have no username")
        gate.accountReported(username: "", fromServer: true, uid: "uid-sam")
        gate.beginProfileSetUp(uid: "someone-else")
        #expect(screen() == .chooseUsername(uid: "uid-sam", email: nil))
        gate.beginProfileSetUp(uid: "uid-sam")
        #expect(screen() == .setUpProfile(uid: "uid-sam", email: nil))
        #expect(screen(deletion: .checking) == .accountCheck(email: nil))
        #expect(screen(deletion: .unfinished) == .unfinishedDeletion(email: nil))
        gate.endProfileSetUp(uid: "uid-sam")
        #expect(screen() == .chooseUsername(uid: "uid-sam", email: nil), "Back")

        gate.beginProfileSetUp(uid: "uid-sam")
        gate.willClaim("sam_99", uid: "uid-sam")
        gate.didClaim("sam_99", uid: "uid-sam")
        gate.accountReported(username: "sam_99", fromServer: true, uid: "uid-sam")
        #expect(screen() == .setUpProfile(uid: "uid-sam", email: nil), "The profile still has to be saved")
        gate.endProfileSetUp(uid: "someone-else")
        #expect(gate.isSettingUpProfile)
        gate.endProfileSetUp(uid: "uid-sam")
        #expect(screen() == .app)
    }

    @Test("Set up your profile doesn't outlive the session it belongs to")
    func setUpProfileEndsWithTheSession() {
        let gate = AccountUsernameGate()
        func pick() {
            gate.begin(uid: "uid-sam", knownUsername: "")
            gate.accountReported(username: "", fromServer: true, uid: "uid-sam")
            gate.beginProfileSetUp(uid: "uid-sam")
        }
        pick()
        #expect(gate.isSettingUpProfile)
        gate.begin(uid: "uid-sam", knownUsername: "")
        #expect(!gate.isSettingUpProfile, "The next launch asks for the username again")
        pick()
        gate.end()
        #expect(!gate.isSettingUpProfile)
    }

    @Test("The account's copy arriving before the claim's answer keeps Set up your profile open")
    func copyArrivesBeforeTheAnswer() {
        let gate = AccountUsernameGate()
        gate.begin(uid: "uid-sam", knownUsername: "")
        gate.accountReported(username: "", fromServer: true, uid: "uid-sam")
        gate.beginProfileSetUp(uid: "uid-sam")
        gate.willClaim("sam_99", uid: "uid-sam")
        gate.accountReported(username: "sam_99", fromServer: true, uid: "uid-sam")
        #expect(gate.status == .satisfied)
        #expect(gate.claimedUsername(for: "uid-sam") == "sam_99")
        #expect(gate.isSettingUpProfile)

        gate.endProfileSetUp(uid: "uid-sam")
        gate.didClaim("sam_99", uid: "uid-sam")
        gate.accountReported(username: "sam_99", fromServer: true, uid: "uid-sam")
        #expect(!gate.isSettingUpProfile, "The late answer doesn't bring it back")
    }

    @Test("A username chosen on another device goes straight to the app")
    func usernameFromAnotherDevice() {
        let gate = AccountUsernameGate()
        gate.begin(uid: "uid-sam", knownUsername: "")
        gate.accountReported(username: "", fromServer: true, uid: "uid-sam")
        gate.beginProfileSetUp(uid: "uid-sam")
        gate.willClaim("sam_99", uid: "uid-sam")
        gate.accountReported(username: "sam_lee", fromServer: true, uid: "uid-sam")
        #expect(gate.status == .satisfied)
        #expect(!gate.isSettingUpProfile)
    }

    @Test("A name claimed here before going back still leads to Set up your profile")
    func earlierClaimTurnsUp() {
        let gate = AccountUsernameGate()
        gate.begin(uid: "uid-sam", knownUsername: "")
        gate.accountReported(username: "", fromServer: true, uid: "uid-sam")
        gate.beginProfileSetUp(uid: "uid-sam")
        gate.willClaim("sam_99", uid: "uid-sam")
        gate.endProfileSetUp(uid: "uid-sam")
        gate.beginProfileSetUp(uid: "uid-sam")
        gate.willClaim("sam_lee", uid: "uid-sam")
        gate.endProfileSetUp(uid: "uid-sam")
        gate.accountReported(username: "sam_99", fromServer: true, uid: "uid-sam")
        #expect(gate.status == .satisfied)
        #expect(gate.isSettingUpProfile)
        #expect(gate.claimedUsername(for: "uid-sam") == "sam_99")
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
        #expect(LaunchGateView.Screen.setUpProfile(uid: "uid-sam", email: nil).deleteAgain == nil)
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
    /// Runs before a claim is answered.
    var onClaim: () -> Void = {}
    private(set) var checked: [String] = []
    private(set) var claims: [String] = []

    func availability(of name: String, for _: String) async throws(UsernameServiceError) -> UsernameAvailability {
        checked.append(name)
        return try availability.get()
    }

    func claim(_ name: String, for _: String) async throws(UsernameServiceError) {
        onClaim()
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

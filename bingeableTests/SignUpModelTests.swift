import Foundation
import Testing
@testable import bingeable

@MainActor
struct SignUpModelTests {
    private let uid = "uid-sam"
    private let scope = ProfileScopeKey.signedIn("sam@example.com")
    private let service = FakeUsernameService()
    private let store = ProfileTestSupport.makeStore()
    private let gate = AccountUsernameGate()

    /// An account that the server says has no username.
    private func makeModel() -> SignUpModel {
        gate.begin(uid: uid, knownUsername: "")
        gate.accountReported(username: "", fromServer: true, uid: uid)
        let username = ChooseUsernameModel(uid: uid, scope: scope, service: service, store: store, gate: gate,
                                           sleep: { _ in })
        return SignUpModel(username: username, store: store, gate: gate)
    }

    private func choose(_ name: String, in model: SignUpModel) async {
        model.username.username = name
        model.username.usernameDidChange()
        await model.username.pendingCheck?.value
        await model.continueToProfile()
    }

    private func create(_ model: SignUpModel) async {
        await model.createProfile(currentScope: { scope })
    }

    @Test("Continue reserves nothing; Create profile saves the username and the profile")
    func createsAtTheEnd() async throws {
        let model = makeModel()
        await choose("sam_99", in: model)
        let profile = try #require(model.profile)
        #expect(gate.isSettingUpProfile)
        #expect(profile.displayName == "sam_99")
        #expect(service.claims.isEmpty)
        #expect(store.storedSettings(for: scope)?.username ?? "" == "")

        profile.bio = "Heists."
        await create(model)
        #expect(service.claims == ["sam_99"])
        let saved = try #require(store.storedSettings(for: scope))
        #expect(saved.username == "sam_99")
        #expect(saved.displayName.isEmpty, "Only filled in, so not a name of its own")
        #expect(saved.profileBio == "Heists.")
        #expect(!gate.isSettingUpProfile)
        #expect(gate.status == .satisfied)
    }

    @Test("Going back changes the username, and a name that was only filled in follows it")
    func goingBack() async throws {
        let model = makeModel()
        await choose("sam_99", in: model)
        model.profile?.bio = "Heists."
        model.goBack()
        #expect(!gate.isSettingUpProfile)
        #expect(model.username.username == "sam_99", "Ready to edit")
        await choose("sam_lee", in: model)
        #expect(model.profile?.displayName == "sam_lee")
        #expect(model.profile?.bio == "Heists.", "What was filled in is kept")
        await create(model)
        #expect(service.claims == ["sam_lee"], "The first name is never taken")
        #expect(store.storedSettings(for: scope)?.username == "sam_lee")
        #expect(store.storedSettings(for: scope)?.displayName == "")
    }

    @Test("A display name of its own stays when the username changes")
    func ownNameStays() async {
        let model = makeModel()
        await choose("sam_99", in: model)
        model.profile?.displayName = "Sam Rivera"
        model.goBack()
        await choose("sam_lee", in: model)
        #expect(model.profile?.displayName == "Sam Rivera")
        await create(model)
        #expect(store.storedSettings(for: scope)?.displayName == "Sam Rivera")
    }

    @Test("A username someone else took meanwhile leads back to choosing one, with the draft kept")
    func takenMeanwhile() async {
        let model = makeModel()
        await choose("sam_99", in: model)
        model.profile?.bio = "Heists."
        service.claimError = .taken
        service.availability = .success(.taken)
        await create(model)
        #expect(!gate.isSettingUpProfile)
        #expect(gate.status == .required)
        #expect(model.username.check == .taken)
        #expect(store.storedSettings(for: scope)?.profileBio ?? "" == "", "No half-made profile")

        service.claimError = nil
        service.availability = .success(.available)
        await choose("sam_98", in: model)
        #expect(model.profile?.bio == "Heists.")
        await create(model)
        #expect(service.claims == ["sam_98"])
        #expect(store.storedSettings(for: scope)?.profileBio == "Heists.")
    }

    @Test("Without a connection the page stays, says why, and going back clears that")
    func offline() async {
        let model = makeModel()
        await choose("sam_99", in: model)
        service.claimError = .offline
        await create(model)
        #expect(gate.isSettingUpProfile)
        #expect(!model.isCreating)
        #expect(model.canGoBack)
        #expect(model.message == ChooseUsernameModel.offlineMessage)
        model.goBack()
        #expect(model.message == nil)
    }

    /// How far the person got after the answer to the claim of `sam_99` was lost.
    enum Progress: CaseIterable {
        case wentBack, pickedAnother, triedAnother, triedATakenOne
    }

    @Test("A username that was saved after all is shown before anything is created with it", arguments: Progress.allCases)
    func lostAnswerThenAnotherName(_ progress: Progress) async {
        let model = makeModel()
        await choose("sam_99", in: model)
        model.profile?.bio = "Heists."
        service.claimError = .offline
        await create(model)
        model.goBack()
        if progress != .wentBack { await choose("sam_lee", in: model) }
        if progress == .triedAnother || progress == .triedATakenOne {
            // The rules refuse a second username.
            service.claimError = .taken
            if progress == .triedATakenOne { service.availability = .success(.taken) }
            await create(model)
            #expect(gate.isSettingUpProfile == (progress == .triedAnother))
        }

        gate.accountReported(username: "sam_99", fromServer: true, uid: uid)
        #expect(gate.isSettingUpProfile, "The profile still has to be saved")
        await create(model)
        #expect(gate.isSettingUpProfile, "Not under a name the person hasn't seen")
        #expect(model.message == "Your username was already saved as @sam_99.")
        #expect(model.username.username == "sam_99")
        #expect(model.profile?.displayName == "sam_99")
        #expect(!model.canGoBack)

        await create(model)
        #expect(!gate.isSettingUpProfile)
        #expect(service.claims.isEmpty, "None was sent again")
        #expect(store.storedSettings(for: scope)?.profileBio == "Heists.")
        #expect(store.storedSettings(for: scope)?.displayName == "")
    }

    @Test("The first name turning up while another one is being claimed keeps the page and its draft")
    func firstNameTurnsUpDuringTheNextClaim() async {
        let model = makeModel()
        await choose("sam_99", in: model)
        model.profile?.bio = "Heists."
        service.claimError = .offline
        await create(model)
        model.goBack()
        await choose("sam_lee", in: model)
        service.claimError = .taken
        service.availability = .success(.taken)
        service.onClaim = { [gate, uid] in
            gate.accountReported(username: "sam_99", fromServer: true, uid: uid)
            model.accountChanged()
        }
        await create(model)
        #expect(gate.isSettingUpProfile)
        #expect(model.message == "Your username was already saved as @sam_99.")
        #expect(model.profile?.bio == "Heists.")
    }

    @Test("A name saved after all isn't mentioned if it is the one on the page")
    func lostAnswerSameName() async {
        let model = makeModel()
        await choose("sam_99", in: model)
        service.claimError = .offline
        await create(model)
        gate.accountReported(username: "sam_99", fromServer: true, uid: uid)
        model.accountChanged()
        #expect(model.message != "Your username was already saved as @sam_99.")
        await create(model)
        #expect(!gate.isSettingUpProfile)
        #expect(gate.status == .satisfied)
    }

    @Test("A photo that can't be used leaves the profile to finish, without a way back or a second claim")
    func photoFailsAfterTheClaim() async {
        let model = makeModel()
        await choose("sam_99", in: model)
        model.profile?.choosePhoto(Data("not a picture".utf8))
        await create(model)
        #expect(model.profile?.photoErrorMessage != nil)
        #expect(gate.isSettingUpProfile)
        #expect(!model.canGoBack, "The username is this account's now")
        model.goBack()
        #expect(gate.isSettingUpProfile)

        model.profile?.removePhoto()
        await create(model)
        #expect(service.claims == ["sam_99"])
        #expect(!gate.isSettingUpProfile)
    }

    @Test("A profile with a mistake in it doesn't claim the username")
    func mistakeComesFirst() async {
        let model = makeModel()
        await choose("sam_99", in: model)
        model.profile?.displayName = "sam@home"
        await create(model)
        #expect(service.claims.isEmpty)
        #expect(gate.isSettingUpProfile)
    }

    @Test("A page rebuilt without what was typed starts over at the username")
    func startsOver() async {
        let first = makeModel()
        await choose("sam_99", in: first)
        first.start()
        #expect(gate.isSettingUpProfile, "Nothing was lost")
        let username = ChooseUsernameModel(uid: uid, scope: scope, service: service, store: store, gate: gate)
        SignUpModel(username: username, store: store, gate: gate).start()
        #expect(!gate.isSettingUpProfile)
        #expect(gate.status == .required)
    }

    @Test("A page rebuilt before the first name turns up lets the account into the app")
    func rebuiltThenNameTurnsUp() async {
        let first = makeModel()
        await choose("sam_99", in: first)
        service.claimError = .offline
        await create(first)
        let username = ChooseUsernameModel(uid: uid, scope: scope, service: service, store: store, gate: gate)
        let rebuilt = SignUpModel(username: username, store: store, gate: gate)
        rebuilt.start()
        gate.accountReported(username: "sam_99", fromServer: true, uid: uid)
        rebuilt.accountChanged()
        #expect(gate.status == .satisfied)
        #expect(!gate.isSettingUpProfile, "There is no draft left to finish")
    }

    @Test("A name that isn't free doesn't go on")
    func takenAtOnce() async {
        let model = makeModel()
        service.availability = .success(.taken)
        await choose("sam_99", in: model)
        #expect(model.profile == nil)
        #expect(!gate.isSettingUpProfile)
    }
}

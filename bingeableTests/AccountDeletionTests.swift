import Combine
import Foundation
import SwiftData
import SwiftUI
import Testing
import UIKit
@testable import bingeable

private let email = "viewer@example.com"
private let uid = "uid_viewer@example.com"
private let account = SessionManager.AuthState.signedIn(uid: uid, email: email)
private let requestKey = "session.deletionRequested"
private let abandonedKey = "session.deletionAbandoned"
private let missingKey = "session.missingDocument"
private let resetKey = "session.pendingCheck"
private let removalKey = "session.accountToRemove"

/// The answer about a library that won't open.
private let consentKey = "library.confirmedRemoval"
private func authError(_ code: Int) -> NSError { NSError(domain: "FIRAuthErrorDomain", code: code) }
private let userNotFound = authError(17011)
private let offlineError = NSError(
    domain: "FIRAuthErrorDomain", code: 17020, userInfo: [NSUnderlyingErrorKey: URLError(.notConnectedToInternet)]
)

/// Deleting an account on this device, through the app's real wiring and local stores.
@MainActor
struct AccountDeletionTests {
    // MARK: - Finishing

    @Test("Refreshes the token, asks the server, signs out, wipes, then a new guest identity can start")
    func order() async throws {
        let device = try await Device.signedIn()
        var steps: [String] = []
        let watch = device.session.accountEnded.sink { ended in
            #expect(device.auth.current == nil)
            #expect(device.auth.anonymousSignInCount == 0)
            #expect(device.record(requestKey) != nil, "Dropped only once the data is gone.")
            steps.append("wipe \(ended.reason)")
        }
        defer { watch.cancel() }
        var identity: Task<Void, Error>?
        device.service.onDelete = {
            #expect(device.auth.idTokenRequests == ["\(uid)+forced"])
            #expect(device.record(requestKey)?["uid"] as? String == uid, "Saved before the request is sent.")
            #expect(device.record(requestKey).map { Set($0.keys) } == ["uid", "savedAt"])
            #expect(device.auth.signOutCount == 0)
            #expect(device.session.authState == account)
            // Something on screen asks for a catalog identity meanwhile.
            identity = Task { try await device.session.ensureCatalogIdentity() }
            await settle()
            steps.append("post")
        }

        try await device.delete()
        try await identity?.value

        #expect(steps == ["post", "wipe deleted"])
        #expect(device.service.tokens == ["id-\(uid)"])
        #expect(device.auth.anonymousSignInCount == 1)
        #expect(device.session.authState == .signedOut)
        #expect(device.session.accountDeletion == .none)
        #expect(device.record(requestKey) == nil)
        #expect(device.record(removalKey) == nil)
        try device.expectWiped()
    }

    @Test("Closed while its data was being removed, the next launch removes the rest")
    func removalIsPickedUpAgain() async throws {
        let first = try await Device.signedIn()
        try first.auth.signOut()
        await settle()
        first.defaults.set(["uid": uid, "email": email], forKey: removalKey)

        let device = try first.relaunch()
        try device.expectWiped()
        #expect(device.record(removalKey) == nil)
        #expect(device.session.authState == .signedOut)
    }

    @Test("Until the data is known to be gone, every launch asks for it to be removed")
    func removalIsRemembered() async throws {
        let auth = FakeAuthAdapter()
        let defaults = ProfileTestSupport.isolatedDefaults()
        let session = SessionManager(defaults: defaults, authAdapter: auth, isProtectedDataAvailable: { true })
        try await session.signIn(email: email, password: "password")
        await settle()
        // Nothing confirms the removal, as when it fails.
        try await session.deleteAccount(using: FakeAccountDeletionService())
        #expect(defaults.dictionary(forKey: removalKey) as NSDictionary? == ["uid": uid, "requestedHere": true])

        for isRemoved in [false, true] {
            let next = SessionManager(defaults: defaults, authAdapter: auth, isProtectedDataAvailable: { true })
            var ended: [EndedAccount] = []
            let watch = next.accountEnded.sink { ended.append($0) }
            next.resumeRemovingDeletedAccountData()
            #expect(ended == [EndedAccount(uid: uid, reason: .deleted, wasRequestedHere: true)])
            if isRemoved { next.deletedAccountDataWasRemoved(uid: uid) }
            watch.cancel()
        }
        #expect(defaults.dictionary(forKey: removalKey) == nil)
    }

    @Test("Launched before the first unlock, the removal is picked up once saved data can be read",
          arguments: [true, false])
    func removalAfterUnlock(isNotified: Bool) async throws {
        let defaults = ProfileTestSupport.isolatedDefaults()
        var isUnlocked = false
        let session = SessionManager(
            defaults: defaults, authAdapter: FakeAuthAdapter(), isProtectedDataAvailable: { isUnlocked }
        )
        var ended: [EndedAccount] = []
        let watch = session.accountEnded.sink { ended.append($0) }
        defer { watch.cancel() }
        session.resumeRemovingDeletedAccountData()
        #expect(ended.isEmpty)

        // The saved record becomes readable with the unlock. Older versions saved the email too.
        defaults.set(["uid": uid, "email": email], forKey: removalKey)
        isUnlocked = true
        let account = EndedAccount(uid: uid, reason: .deleted)
        if isNotified {
            NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
            #expect(await ProfileTestSupport.waitUntil { !ended.isEmpty })
        } else {
            session.noteProtectedDataAvailability()
        }
        #expect(ended.allSatisfy { $0 == account } && !ended.isEmpty)
    }

    @Test("A removal that failed while the device was locked is tried again at every unlock until it works")
    func removalAfterLaterUnlock() async throws {
        let defaults = ProfileTestSupport.isolatedDefaults()
        defaults.set(["uid": uid, "email": email], forKey: removalKey)
        let session = SessionManager(
            defaults: defaults, authAdapter: FakeAuthAdapter(), isProtectedDataAvailable: { true }
        )
        var count = 0
        let watch = session.accountEnded.sink { _ in count += 1 }
        defer { watch.cancel() }
        func unlock() {
            NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        }
        unlock()
        #expect(await ProfileTestSupport.waitUntil { count == 1 })
        unlock()
        #expect(await ProfileTestSupport.waitUntil { count == 2 })
        session.deletedAccountDataWasRemoved(uid: uid)
        unlock()
        await settle()
        try await Task.sleep(for: .milliseconds(50))
        #expect(count == 2)
    }

    @Test("The welcome screen is told once, also after a relaunch")
    func notice() async throws {
        let device = try await Device.signedIn()
        #expect(!device.session.showsAccountDeletedNotice)
        try await device.delete()
        #expect(device.session.showsAccountDeletedNotice)

        let relaunched = try device.relaunch()
        #expect(relaunched.session.showsAccountDeletedNotice)
        relaunched.session.dismissAccountDeletedNotice()
        let again = try relaunched.relaunch()
        #expect(!again.session.showsAccountDeletedNotice)
    }

    @Test("Signing in or going on as a guest puts the notice away", arguments: [true, false])
    func noticeEnds(asGuest: Bool) async throws {
        let device = try await Device.signedIn()
        try await device.delete()
        if asGuest {
            device.session.continueAsGuest()
        } else {
            try await device.session.signIn(email: "new@example.com", password: "password")
            await settle()
        }
        #expect(!device.session.showsAccountDeletedNotice)
    }

    @Test("Until the server answers, the account stays on screen and nothing treats it as deleted elsewhere")
    func heldWhileRunning() async throws {
        let device = try await Device.signedIn()
        var states: [SessionManager.AuthState] = []
        let watch = device.session.$authState.dropFirst().sink { states.append($0) }
        defer { watch.cancel() }
        let requests = device.auth.idTokenRequests.count
        device.service.onDelete = {
            // The account's own listeners see its data go first.
            device.profile.send(.server(nil))
            device.profileStore.toggleProvider(337, for: device.scope)
            await settle()
            #expect(device.record(missingKey) == nil)
            #expect(device.session.accountDeletion == .none, "The screen that started it stays up.")
            #expect(device.appContainer.usernameGate.status == .satisfied)
            #expect(device.profile.writes.isEmpty)
            #expect(device.profile.uploads.isEmpty)
            #expect(states.isEmpty)
        }
        try await device.delete()
        #expect(states == [.signedOut])
        #expect(device.auth.idTokenRequests.count == requests + 1)
        try device.expectWiped()
    }

    @Test("A pending password reset check for the account goes with it")
    func dropsResetRecord() async throws {
        let device = try await Device.signedIn()
        device.defaults.set(["uid": uid, "savedAt": Date()], forKey: resetKey)
        let relaunched = try device.relaunch()
        #expect(relaunched.record(resetKey) != nil)
        try await relaunched.delete()
        #expect(relaunched.record(resetKey) == nil)
    }

    // MARK: - Nothing was deleted

    @Test("Offline stops before anything is sent")
    func offline() async throws {
        let device = try await Device.signedIn()
        device.auth.idTokenErrors = [offlineError]
        device.defaults.set(uid, forKey: consentKey)
        await #expect(throws: AccountDeletionError.offline) { try await device.delete() }
        #expect(device.service.tokens.isEmpty)
        #expect(device.defaults.string(forKey: consentKey) == nil)
        #expect(device.record(requestKey) == nil)
        #expect(device.session.authState == account)
        #expect(device.session.accountDeletion == .none)
        try device.expectUnsentEdits()
    }

    @Test("A refusal before anything ran leaves the account as it was", arguments: [
        AccountDeletionError.rateLimited(retryAfter: 40), .unavailable, .notAllowed, .invalidRequest, .unauthorized
    ])
    func refused(error: AccountDeletionError) async throws {
        let device = try await Device.signedIn()
        device.service.errors = [error]
        device.defaults.set(uid, forKey: consentKey)
        await #expect(throws: error) { try await device.delete() }
        await settle()
        #expect(device.record(requestKey) == nil)
        #expect(device.defaults.string(forKey: consentKey) == nil)
        #expect(device.session.authState == account)
        #expect(device.session.accountDeletion == .none)
        try device.expectUnsentEdits()
    }

    @Test("A function that isn't deployed or public counts as nothing deleted, and the person stays in the app",
          arguments: [403, 404])
    func notDeployed(status: Int) async throws {
        let device = try await Device.signedIn()
        let client = AccountDeletionClient(
            endpoint: { URL(string: "https://delete.example/deleteAccount") },
            send: { request in
                let url = try #require(request.url)
                let response = try #require(
                    HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)
                )
                return (Data("<html><title>Error</title></html>".utf8), response)
            },
            appCheckToken: { nil }
        )
        await #expect(throws: AccountDeletionError.unavailable) {
            try await device.session.deleteAccount(using: client)
        }
        await settle()
        #expect(AccountDeletionError.unavailable.nothingWasDeleted)
        #expect(device.record(requestKey) == nil)
        #expect(device.session.accountDeletion == .none)
        #expect(device.screen == .app)
        try device.expectUnsentEdits()
        #expect(try device.relaunch().screen == .app)
    }

    @Test("Without an answer to the token request, the deletion gives up and the auth queue goes on")
    func tokenTimeLimit() async throws {
        let device = try await Device.signedIn(deletionTokenTimeout: .milliseconds(20))
        device.auth.holdsIDToken = true
        await #expect(throws: AccountDeletionError.unavailable) { try await device.delete() }
        #expect(device.service.tokens.isEmpty)
        #expect(device.record(requestKey) == nil)
        #expect(device.session.accountDeletion == .none)
        #expect(device.session.authState == account)
        try await device.session.signIn(email: "other@example.com", password: "password")
        await settle()
        #expect(device.session.authState == .signedIn(uid: "uid_other@example.com", email: "other@example.com"))
        device.auth.releaseIDToken()
    }

    @Test("Without a signed-in account nothing is sent", arguments: [true, false])
    func noAccount(asGuest: Bool) async throws {
        let device = try Device()
        if asGuest { device.session.continueAsGuest() }
        try await device.session.ensureCatalogIdentity()
        await #expect(throws: AccountDeletionError.unauthorized) { try await device.delete() }
        #expect(device.service.tokens.isEmpty)
    }

    // MARK: - Unfinished

    @Test("An unfinished deletion leaves the account signed in and says so", arguments: [
        AccountDeletionError.incomplete, .unconfirmed
    ])
    func unfinished(error: AccountDeletionError) async throws {
        let device = try await Device.signedIn()
        device.service.errors = [error]
        device.defaults.set(uid, forKey: consentKey)
        await #expect(throws: error) { try await device.delete() }
        await settle()
        #expect(device.defaults.string(forKey: consentKey) == uid, "It may still get through.")
        #expect(device.session.authState == account)
        #expect(device.session.accountDeletion == .unfinished)
        #expect(device.record(requestKey) != nil)
        #expect(!device.session.showsAccountDeletedNotice)
        try device.expectUnsentEdits()

        // The document may be gone already. That asks for no username and uploads nothing.
        device.profile.send(.server(nil))
        await settle()
        #expect(device.record(missingKey) == nil)
        #expect(device.profile.uploads.isEmpty && device.profile.writes.isEmpty)
        #expect(device.screen == .unfinishedDeletion(email: email))

        try await device.delete()
        #expect(device.session.authState == .signedOut)
        try device.expectWiped()
    }

    @Test("An unfinished deletion survives a relaunch and a sign-out, until another account signs in")
    func unfinishedSurvives() async throws {
        let first = try await Device.signedIn()
        first.service.errors = [.incomplete]
        first.defaults.set(uid, forKey: consentKey)
        try? await first.delete()

        let device = try first.relaunch()
        #expect(device.session.accountDeletion == .unfinished)
        #expect(device.screen == .unfinishedDeletion(email: email))
        device.library.offline = false
        await settle()
        #expect(device.library.snapshot().upsertCalls.isEmpty)

        try await device.session.signOut()
        await settle()
        #expect(device.session.accountDeletion == .none)
        #expect(device.record(requestKey) != nil)

        try await device.session.signIn(email: email, password: "password")
        await settle()
        #expect(device.session.accountDeletion == .unfinished)

        try await device.session.signOut()
        try await device.session.signIn(email: "other@example.com", password: "password")
        await settle()
        #expect(device.record(requestKey) == nil)
        #expect(device.session.accountDeletion == .none)
    }

    enum Request: CaseIterable { case now, earlier, elsewhere }

    @Test("Only a deletion asked for on this device counts as such", arguments: Request.allCases)
    func requestedHere(request: Request) async throws {
        var device = try await Device.signedIn()
        if request == .earlier {
            // Sent, and then the app was closed before the answer.
            device.defaults.set(["uid": uid, "savedAt": device.clock.date], forKey: requestKey)
            device = try device.relaunch()
        }
        var ended: [EndedAccount] = []
        let watch = device.session.accountEnded.sink { ended.append($0) }
        defer { watch.cancel() }
        device.auth.idTokenErrors = [userNotFound]
        switch request {
        case .now:
            // It was deleted somewhere else just before.
            try await device.delete()
        case .earlier:
            await device.session.recheckSessionIfNeeded()
        case .elsewhere:
            device.app.scenePhaseDidChange(.active)
            device.profile.send(.server(nil))
        }
        #expect(await ProfileTestSupport.waitUntil { ended.contains { $0.reason == .deleted } })
        #expect(ended.last?.wasRequestedHere == (request != .elsewhere))
    }

    @Test("Signing in again after a session ended lets the account's shows stay")
    func signedInAgain() async throws {
        let device = try await Device.signedIn()
        try await device.session.signOut()
        await settle()
        device.defaults.set([uid, "uid-other"], forKey: "library.endedAccounts")
        try await device.session.signIn(email: email, password: "password")
        await settle()
        #expect(device.defaults.stringArray(forKey: "library.endedAccounts") == ["uid-other"])
    }

    @Test("A refusal that also ends the session takes the answer about the library back")
    func refusedAndSignedOut() async throws {
        let device = try await Device.signedIn()
        device.defaults.set(uid, forKey: consentKey)
        device.auth.idTokenErrors = [authError(17021)]
        await #expect(throws: AccountDeletionError.unauthorized) { try await device.delete() }
        #expect(device.defaults.string(forKey: consentKey) == nil)
    }

    @Test("A guest identity doesn't clear an unfinished deletion")
    func guestKeepsRecord() async throws {
        let device = try await Device.signedIn()
        device.service.errors = [.incomplete]
        try? await device.delete()
        try await device.session.signOut()
        try await device.session.ensureCatalogIdentity()
        await settle()
        #expect(device.record(requestKey) != nil)
        #expect(device.session.accountDeletion == .none)
    }

    @Test("A refused retry doesn't hide that an earlier try is unfinished")
    func refusedRetry() async throws {
        let device = try await Device.signedIn()
        device.service.errors = [.incomplete, .rateLimited(retryAfter: 5)]
        try? await device.delete()
        var states: [SessionManager.AccountDeletionState] = []
        let watch = device.session.$accountDeletion.dropFirst().sink { states.append($0) }
        defer { watch.cancel() }
        await #expect(throws: AccountDeletionError.rateLimited(retryAfter: 5)) { try await device.delete() }
        #expect(device.session.accountDeletion == .unfinished)
        #expect(device.record(requestKey) != nil)
        #expect(states.isEmpty, "The screen doesn't change during a retry.")
    }

    // MARK: - Unfinished, but the account is still there

    @Test("Closed before the request left, a deletion is given up after two hours", arguments: [true, false])
    func forgottenRequest(byActivation: Bool) async throws {
        let first = try await Device.signedIn()
        first.defaults.set(["uid": uid, "savedAt": first.clock.date], forKey: requestKey)
        first.defaults.set(uid, forKey: consentKey)
        let device = try first.relaunch()
        #expect(device.screen == .unfinishedDeletion(email: email))

        device.clock.advance(SessionManager.deletionRequestLifetime - 1)
        await device.session.recheckSessionIfNeeded()
        #expect(device.screen == .unfinishedDeletion(email: email))
        #expect(device.record(requestKey) != nil)
        #expect(device.defaults.string(forKey: consentKey) == uid)

        device.clock.advance(1)
        let requests = device.auth.idTokenRequests.count
        if byActivation {
            device.app.scenePhaseDidChange(.active)
            #expect(await ProfileTestSupport.waitUntil { device.session.accountDeletion == .none })
        } else {
            let (connection, online) = AsyncStream.makeStream(of: Bool.self)
            let scheduler = SessionCheckScheduler(
                session: device.session, connection: { connection }, sleep: { _ in try await Task.sleep(for: .seconds(60)) }
            )
            // Offline when the app becomes active, then connected again.
            device.auth.idTokenErrors = [offlineError]
            scheduler.scenePhaseDidChange(.active)
            #expect(await ProfileTestSupport.waitUntil { device.auth.idTokenRequests.count == requests + 1 })
            await settle()
            #expect(device.session.accountDeletion == .unfinished)
            online.yield(false)
            online.yield(true)
            #expect(await ProfileTestSupport.waitUntil { device.session.accountDeletion == .none })
        }
        #expect(device.record(requestKey) == nil)
        #expect(device.defaults.string(forKey: consentKey) == nil)
        #expect(device.session.authState == account)
        #expect(device.screen == .app)
        try device.expectUnsentEdits()

        // The app works again: what waited on this device is sent.
        #expect(device.profile.writes.isEmpty)
        device.library.offline = false
        device.profile.send(.server(device.remote))
        #expect(await ProfileTestSupport.waitUntil { !device.profile.writes.isEmpty })
    }

    @Test("A lost reply followed by refusals is given up two hours after the reply was lost")
    func lostReplyThenRefusals() async throws {
        let device = try await Device.signedIn()
        device.service.errors = [.unconfirmed, .unavailable, .rateLimited(retryAfter: 5)]
        device.service.onDelete = { device.clock.advance(60) }
        try? await device.delete()
        let lostAt = device.clock.date
        #expect(device.record(requestKey)?["savedAt"] as? Date == lostAt)
        for _ in 0..<2 { try? await device.delete() }
        #expect(device.record(requestKey)?["savedAt"] as? Date == lostAt, "A refusal starts no new wait.")

        device.clock.advance(SessionManager.deletionRequestLifetime - 121)
        await device.session.recheckSessionIfNeeded()
        #expect(device.session.accountDeletion == .unfinished)
        device.clock.advance(1)
        device.app.scenePhaseDidChange(.active)
        #expect(await ProfileTestSupport.waitUntil { device.session.accountDeletion == .none })
        #expect(device.record(requestKey) == nil)
        #expect(device.screen == .app)
    }

    @Test("Given up, an account without a username is asked for one", arguments: [true, false])
    func givenUpWithoutUsername(hadUsername: Bool) async throws {
        let device: Device
        if hadUsername {
            // The deletion got as far as the document and the username.
            device = try await Device.signedIn()
        } else {
            device = try Device()
            try await device.session.signUp(email: email, password: "password")
            await settle()
            device.profile.send(.server(nil))
            #expect(device.screen == .chooseUsername(uid: uid, email: email))
        }
        device.service.errors = [.unconfirmed]
        try? await device.delete()
        device.profile.send(.server(nil))
        #expect(device.screen == .unfinishedDeletion(email: email))

        device.clock.advance(SessionManager.deletionRequestLifetime)
        device.app.scenePhaseDidChange(.active)
        #expect(await ProfileTestSupport.waitUntil { device.screen == .chooseUsername(uid: uid, email: email) })
        #expect(device.record(requestKey) == nil)
    }

    @Test("Given up, the app says once that the deletion never finished", arguments: [true, false])
    func givenUpNotice(hadUsername: Bool) async throws {
        let first = try await Device.signedIn()
        first.service.errors = [.unconfirmed]
        try? await first.delete()
        if !hadUsername { first.profile.send(.server(nil)) }
        #expect(!first.session.showsIncompleteDeletionNotice, "Deletion didn't finish already says so.")

        first.clock.advance(SessionManager.deletionRequestLifetime)
        await first.session.recheckSessionIfNeeded()
        #expect(first.session.showsIncompleteDeletionNotice)
        #expect(first.screen == (hadUsername ? .app : .chooseUsername(uid: uid, email: email)))

        let device = try first.relaunch()
        #expect(device.session.showsIncompleteDeletionNotice, "Kept until it is dismissed.")
        device.session.dismissIncompleteDeletionNotice()
        #expect(!device.session.showsIncompleteDeletionNotice)
        #expect(device.record(abandonedKey) == nil)
        #expect(try !device.relaunch().session.showsIncompleteDeletionNotice)
    }

    @Test("Only the account it is about sees that notice, and another account ends it")
    func givenUpNoticeBelongsToItsAccount() async throws {
        let device = try await Device.signedIn()
        device.service.errors = [.unconfirmed]
        try? await device.delete()
        device.clock.advance(SessionManager.deletionRequestLifetime)
        await device.session.recheckSessionIfNeeded()

        try await device.session.signOut()
        await settle()
        #expect(!device.session.showsIncompleteDeletionNotice)
        device.session.continueAsGuest()
        #expect(!device.session.showsIncompleteDeletionNotice)
        device.session.exitGuestLocal()
        try await device.session.signIn(email: email, password: "password")
        await settle()
        #expect(device.session.showsIncompleteDeletionNotice)

        try await device.session.signOut()
        try await device.session.signIn(email: "other@example.com", password: "password")
        await settle()
        #expect(!device.session.showsIncompleteDeletionNotice)
        #expect(device.record(abandonedKey) == nil)
    }

    @Test("Deleting again after giving up hides the notice, and finishing ends it")
    func givenUpNoticeAndNewAttempt() async throws {
        let device = try await Device.signedIn()
        device.service.errors = [.unconfirmed, .rateLimited(retryAfter: 5), .incomplete]
        try? await device.delete()
        device.clock.advance(SessionManager.deletionRequestLifetime)
        await device.session.recheckSessionIfNeeded()

        try? await device.delete()
        #expect(device.session.showsIncompleteDeletionNotice, "Refused: still true.")
        try? await device.delete()
        #expect(device.session.accountDeletion == .unfinished)
        #expect(!device.session.showsIncompleteDeletionNotice)
        try await device.delete()
        #expect(!device.session.showsIncompleteDeletionNotice)
        #expect(device.record(abandonedKey) == nil)
    }

    @Test("The notice can be dismissed while a new attempt runs, and stays away if that is refused")
    func givenUpNoticeDismissedDuringAttempt() async throws {
        let device = try await Device.signedIn()
        device.service.errors = [.unconfirmed, .rateLimited(retryAfter: 5)]
        try? await device.delete()
        device.clock.advance(SessionManager.deletionRequestLifetime)
        await device.session.recheckSessionIfNeeded()
        #expect(device.session.showsIncompleteDeletionNotice)

        device.service.onDelete = {
            device.session.dismissIncompleteDeletionNotice()
            #expect(!device.session.showsIncompleteDeletionNotice)
        }
        try? await device.delete()
        #expect(!device.session.showsIncompleteDeletionNotice)
        #expect(device.record(abandonedKey) == nil)
    }

    @Test("The message leaves by itself only while the app is open and no assistive navigation is on")
    func givenUpNoticeTime() {
        let text = IncompleteDeletionBanner.text(.inSettings)
        #expect(DropInNotice.timeLeft(for: text, isAppActive: true, usesAssistiveNavigation: false) == .seconds(8))
        #expect(DropInNotice.timeLeft(for: text, isAppActive: false, usesAssistiveNavigation: false) == nil)
        #expect(DropInNotice.timeLeft(for: text, isAppActive: true, usesAssistiveNavigation: true) == nil)
    }

    @Test("If the clock was set back, the two hours start again")
    func clockSetBack() async throws {
        let device = try await Device.signedIn()
        device.service.errors = [.unconfirmed]
        try? await device.delete()
        device.clock.advance(-86_400)
        await device.session.recheckSessionIfNeeded()
        #expect(device.record(requestKey)?["savedAt"] as? Date == device.clock.date)
        #expect(device.session.accountDeletion == .unfinished)
        device.clock.advance(SessionManager.deletionRequestLifetime)
        await device.session.recheckSessionIfNeeded()
        #expect(device.session.accountDeletion == .none)
    }

    @Test("A check doesn't give up a deletion that is being tried again, waiting or running")
    func checkDuringRetry() async throws {
        let device = try await Device.signedIn()
        device.service.errors = [.unconfirmed, .unavailable]
        try? await device.delete()
        let savedAt = try #require(device.record(requestKey)?["savedAt"] as? Date)
        device.clock.advance(SessionManager.deletionRequestLifetime)

        var states: [SessionManager.AccountDeletionState] = []
        let watch = device.session.$accountDeletion.sink { states.append($0) }
        defer { watch.cancel() }
        device.auth.holdsIDToken = true
        let check = Task { await device.session.recheckSessionIfNeeded() }
        #expect(await ProfileTestSupport.waitUntil { device.auth.isIDTokenHeld })
        // Tapped while the check waits for its answer.
        let retry = Task { try await device.delete() }
        await settle()
        device.service.onDelete = { await device.session.recheckSessionIfNeeded() }
        device.auth.releaseIDToken()
        await check.value
        await #expect(throws: AccountDeletionError.unavailable) { try await retry.value }
        await settle()
        #expect(device.service.tokens.count == 2)
        #expect(states == [.unfinished])
        #expect(device.screen == .unfinishedDeletion(email: email))
        #expect(device.record(requestKey)?["savedAt"] as? Date == savedAt)

        // With no attempt left, the next check gives it up.
        await device.session.recheckSessionIfNeeded()
        #expect(device.session.accountDeletion == .none)
        #expect(device.screen == .app)
    }

    @Test("Without an answer from Firebase, an old deletion stays unfinished")
    func oldRequestOffline() async throws {
        let device = try await Device.signedIn()
        device.service.errors = [.unconfirmed]
        try? await device.delete()
        device.clock.advance(SessionManager.deletionRequestLifetime * 10)
        device.auth.idTokenErrors = [offlineError]
        await device.session.recheckSessionIfNeeded()
        #expect(device.session.accountDeletion == .unfinished)
    }

    // MARK: - A lost reply

    @Test("A lost reply is settled by Firebase saying the account is gone", arguments: [
        AccountDeletionError.unconfirmed, .incomplete, .unauthorized
    ])
    func lostReply(error: AccountDeletionError) async throws {
        let device = try await Device.signedIn()
        device.service.errors = [error]
        device.service.onDelete = { device.auth.idTokenErrors = [userNotFound] }
        try await device.delete()
        await settle()
        #expect(device.session.authState == .signedOut)
        #expect(device.session.showsAccountDeletedNotice)
        #expect(device.record(requestKey) == nil)
        try device.expectWiped()
    }

    @Test("If the account turns out to be gone before the request, only the clean-up is left")
    func alreadyGone() async throws {
        let device = try await Device.signedIn()
        device.auth.idTokenErrors = [userNotFound]
        try await device.delete()
        await settle()
        #expect(device.service.tokens.isEmpty)
        #expect(device.session.authState == .signedOut)
        try device.expectWiped()
    }

    @Test("Closed before the reply, the next launch finds the account gone")
    func relaunchFinishes() async throws {
        let first = try await Device.signedIn()
        first.service.errors = [.unconfirmed]
        try? await first.delete()
        first.auth.idTokenErrors = [userNotFound]

        let device = try first.relaunch()
        device.app.scenePhaseDidChange(.active)
        #expect(await ProfileTestSupport.waitUntil { device.session.authState == .signedOut })
        #expect(device.session.showsAccountDeletedNotice)
        #expect(device.record(requestKey) == nil)
        try device.expectWiped()
    }

    @Test("If signing out fails after the account is gone, trying again finishes")
    func signOutFails() async throws {
        let device = try await Device.signedIn()
        device.auth.signOutError = offlineError
        await #expect(throws: AccountDeletionError.incomplete) { try await device.delete() }
        #expect(device.session.accountDeletion == .unfinished)
        try device.expectUnsentEdits()

        device.auth.signOutError = nil
        device.auth.idTokenErrors = [userNotFound]
        try await device.delete()
        await settle()
        #expect(device.service.tokens.count == 1)
        try device.expectWiped()
    }
}

/// The account's other devices, and sessions Firebase ends by itself.
@MainActor
struct AccountDeletedElsewhereTests {
    // MARK: - Deleted on another device

    @Test("When the document goes, the account is checked at once, wiped and signed out")
    func deletedElsewhere() async throws {
        let device = try await Device.signedIn()
        device.app.scenePhaseDidChange(.active)
        device.auth.idTokenErrors = [userNotFound]
        device.profile.send(.server(nil))
        #expect(device.session.accountDeletion == .checking)
        #expect(await ProfileTestSupport.waitUntil { device.session.authState == .signedOut })
        #expect(device.auth.idTokenRequests == ["\(uid)+forced"])
        #expect(device.session.showsAccountDeletedNotice)
        #expect(device.record(missingKey) == nil)
        #expect(device.profile.uploads.isEmpty && device.profile.writes.isEmpty)
        try device.expectWiped()
    }

    @Test("The account can outlast its document for a moment, so a pass is checked again")
    func outlastsDocument() async throws {
        let device = try await Device.signedIn()
        device.profile.send(.server(nil))
        await device.session.recheckSessionIfNeeded()
        #expect(device.session.authState == account)
        #expect(device.session.accountDeletion == .checking)

        device.clock.advance(5)
        device.auth.idTokenErrors = [userNotFound]
        await device.session.recheckSessionIfNeeded()
        await settle()
        #expect(device.session.authState == .signedOut)
        try device.expectWiped()
    }

    @Test("While checking, no username is asked for or cleared, and nothing is uploaded")
    func quietWhileChecking() async throws {
        let device = try await Device.signedIn()
        let calls = device.library.failedCalls
        device.profile.send(.server(nil))
        device.library.offline = false
        device.profileStore.toggleProvider(337, for: device.scope)
        // A cached copy, and the same news again, change nothing.
        device.profile.send(ProfileDocumentSnapshot(profile: nil, isFromCache: true, hasPendingWrites: false))
        device.profile.send(.server(nil))
        try await Task.sleep(for: .milliseconds(50))

        #expect(device.record(missingKey)?["savedAt"] as? Date == device.clock.date)
        #expect(device.appContainer.usernameGate.status == .satisfied)
        #expect(device.screen == .app)
        #expect(device.profileStore.storedSettings(for: device.scope)?.username == "viewer")
        #expect(device.profile.uploads.isEmpty && device.profile.writes.isEmpty)
        #expect(device.library.snapshot().upsertCalls.isEmpty)
        #expect(device.library.failedCalls == calls)
        try device.expectUnsentEdits()
    }

    @Test("If the account is still there after the window, the app works as it did before")
    func accountIsAlive() async throws {
        let device = try await Device.signedIn()
        device.profile.send(.server(nil))
        device.library.offline = false
        device.clock.advance(SessionManager.deletionCheckWindow - 1)
        await device.session.recheckSessionIfNeeded()
        #expect(device.session.accountDeletion == .checking)

        device.clock.advance(1)
        await device.session.recheckSessionIfNeeded()
        #expect(device.session.accountDeletion == .none)
        #expect(device.session.authState == account)
        #expect(device.appContainer.usernameGate.status == .required)
        #expect(await ProfileTestSupport.waitUntil { !device.profile.writes.isEmpty })
        #expect(await ProfileTestSupport.waitUntil { !device.library.snapshot().upsertCalls.isEmpty })
        // The same news again starts nothing new.
        device.profile.send(.server(nil))
        #expect(device.session.accountDeletion == .none)

        // It is still checked until no deletion can be running.
        #expect(device.record(missingKey) != nil)
        device.clock.advance(SessionManager.sessionCheckMargin)
        await device.session.recheckSessionIfNeeded()
        #expect(device.record(missingKey) == nil)
        #expect(device.session.authState == account)
    }

    @Test("If the document comes back, the check ends and unsent edits go")
    func documentReturns() async throws {
        let device = try await Device.signedIn()
        device.profile.send(.server(nil))
        #expect(device.session.accountDeletion == .checking)
        device.profile.writeError = nil
        device.profile.send(.server(device.remote))
        #expect(device.session.accountDeletion == .none)
        #expect(device.record(missingKey) == nil)
        #expect(device.appContainer.usernameGate.status == .satisfied)
        #expect(await ProfileTestSupport.waitUntil { !device.profile.writes.isEmpty })
        #expect(device.profile.writes.first?.upload.displayName == "Edited")
        #expect(device.profileStore.storedSettings(for: device.scope)?.username == "viewer")
    }

    @Test("Closed during the check, the next launch goes on with it")
    func survivesRelaunch() async throws {
        let first = try await Device.signedIn()
        first.profile.send(.server(nil))
        #expect(first.session.accountDeletion == .checking)

        let device = try first.relaunch()
        #expect(device.session.accountDeletion == .checking)
        device.auth.idTokenErrors = [userNotFound]
        device.app.scenePhaseDidChange(.active)
        #expect(await ProfileTestSupport.waitUntil { device.session.authState == .signedOut })
        try device.expectWiped()
    }

    @Test("A device that was closed knows the account by its confirmed username")
    func closedDevice() async throws {
        let device = try (await Device.signedIn()).relaunch()
        device.profile.send(ProfileDocumentSnapshot(profile: device.remote, isFromCache: true, hasPendingWrites: false))
        #expect(device.session.accountDeletion == .none)
        device.profile.send(.server(nil))
        #expect(device.session.accountDeletion == .checking)
    }

    @Test("A new account without a document is not checked, and is asked for a username")
    func newAccount() async throws {
        let device = try Device()
        try await device.session.signUp(email: email, password: "password")
        await settle()
        // Only the server's copy says anything, and a cached one doesn't count as seen.
        device.profile.send(ProfileDocumentSnapshot(profile: RemoteProfile(), isFromCache: true, hasPendingWrites: false))
        device.profile.send(.server(nil))
        await settle()
        #expect(device.record(missingKey) == nil)
        #expect(device.session.accountDeletion == .none)
        #expect(device.session.authState == account)
        #expect(device.auth.idTokenRequests.isEmpty)
        #expect(device.screen == .chooseUsername(uid: uid, email: email))
    }

    // MARK: - What never wipes

    enum NotDeleted: CaseIterable, Sendable {
        case disabled, invalidToken, expired
        case offline, networkFailure, internalError, appCheck, noAnswer, workingRefresh
        case cachedSnapshot, pendingSnapshot, listenerError, refusedDeletion

        var tokenError: NSError? {
            switch self {
            case .disabled: authError(17005)
            case .invalidToken: authError(17017)
            case .expired: authError(17021)
            case .offline: offlineError
            case .networkFailure: authError(17020)
            case .internalError: authError(17999)
            // The same code in another domain says nothing about the account.
            case .appCheck: NSError(domain: "com.firebase.appCheck", code: 17011)
            default: nil
            }
        }

        var endsSession: Bool { [.disabled, .invalidToken, .expired].contains(self) }
        var hasSignal: Bool { ![.cachedSnapshot, .pendingSnapshot, .listenerError, .refusedDeletion].contains(self) }
    }

    @Test("Without Firebase saying the account is gone, unsent edits always stay", arguments: NotDeleted.allCases)
    func neverWipes(reason: NotDeleted) async throws {
        let device = try await Device.signedIn(sessionCheckTimeout: reason == .noAnswer ? .milliseconds(20) : .seconds(5))
        try device.expectUnsentEdits()
        if let error = reason.tokenError { device.auth.idTokenErrors = [error] }
        device.auth.holdsIDToken = reason == .noAnswer
        switch reason {
        case .cachedSnapshot:
            device.profile.send(ProfileDocumentSnapshot(profile: nil, isFromCache: true, hasPendingWrites: false))
        case .pendingSnapshot:
            device.profile.send(ProfileDocumentSnapshot(profile: nil, isFromCache: false, hasPendingWrites: true))
        case .listenerError:
            device.profile.fail(NSError(domain: "FIRFirestoreErrorDomain", code: 7))
        case .refusedDeletion:
            device.service.errors = [.unauthorized]
            await #expect(throws: AccountDeletionError.unauthorized) { try await device.delete() }
        default:
            device.profile.send(.server(nil))
        }
        #expect((device.record(missingKey) != nil) == reason.hasSignal)
        await device.session.recheckSessionIfNeeded()
        await settle()

        try device.expectUnsentEdits()
        #expect(device.session.authState == (reason.endsSession ? .signedOut : account))
        #expect(!device.session.showsAccountDeletedNotice)
        #expect(!device.defaults.bool(forKey: FirestoreCacheReset.key))
        if reason.endsSession { #expect(device.record(missingKey) == nil) }
        device.auth.releaseIDToken()
    }

    // MARK: - Signed out by Firebase

    @Test("An unexplained sign-out keeps unsent edits, drops what the account has, and shows no message")
    func unexplainedSignOut() async throws {
        let device = try await Device.signedIn()
        device.auth.setCurrentAndNotify(nil)
        await settle()
        #expect(device.session.authState == .signedOut)
        #expect(!device.session.showsAccountDeletedNotice)
        try device.expectUnsentEdits()
        #expect(try !device.rowIDs(of: uid).contains(Device.confirmedID))
        try device.expectOthersKept()
        #expect(device.auth.signedOutTokenRequests == [uid], "Asked why, once.")
    }

    @Test("Signed out by Firebase before the app asked anything, a deleted account is still found and wiped")
    func reasonAfterSignOut() async throws {
        let device = try (await Device.signedIn()).relaunch()
        device.auth.signedOutTokenError = userNotFound
        device.auth.setCurrentAndNotify(nil)
        #expect(await ProfileTestSupport.waitUntil { device.session.showsAccountDeletedNotice })
        #expect(device.auth.idTokenRequests.isEmpty)
        #expect(device.auth.signedOutTokenRequests == [uid])
        #expect(device.session.authState == .signedOut)
        try device.expectWiped()
    }

    @Test("Any other reason, or none, wipes nothing", arguments: [17005, 17017, 17021, 17020, 17999])
    func otherReasonAfterSignOut(code: Int) async throws {
        let device = try await Device.signedIn()
        device.auth.signedOutTokenError = authError(code)
        device.auth.setCurrentAndNotify(nil)
        #expect(await ProfileTestSupport.waitUntil { device.auth.signedOutTokenRequests == [uid] })
        await settle()
        #expect(!device.session.showsAccountDeletedNotice)
        #expect(!device.defaults.bool(forKey: FirestoreCacheReset.key))
        #expect(device.record(removalKey) == nil)
        try device.expectUnsentEdits()
    }

    @Test("When the app's own check already gave a final reason, Firebase isn't asked again",
          arguments: [17005, 17017, 17021], [true, false])
    func reasonAlreadyKnown(code: Int, firebaseSignsOut: Bool) async throws {
        let device = try await Device.signedIn()
        device.auth.staleTokenErrorsSignOut = firebaseSignsOut
        device.auth.idTokenErrors = [authError(code)]
        device.profile.send(.server(nil))
        await device.session.recheckSessionIfNeeded()
        await settle()
        #expect(device.session.authState == .signedOut)
        #expect(device.auth.signedOutTokenRequests.isEmpty)
        #expect(!device.session.showsAccountDeletedNotice)
        try device.expectUnsentEdits()

        // That was about the old session only.
        try await device.session.signIn(email: email, password: "password")
        await settle()
        device.auth.setCurrentAndNotify(nil)
        #expect(await ProfileTestSupport.waitUntil { device.auth.signedOutTokenRequests == [uid] })
    }

    @Test("An account that signed in again before its turn isn't asked about")
    func signedInAgainBeforeAsking() async throws {
        let device = try await Device.signedIn()
        device.auth.signedOutTokenError = userNotFound
        device.auth.holdsEmailSignIn = true
        // The sign-in is ahead in the queue.
        let signIn = Task { try await device.session.signIn(email: email, password: "password") }
        await device.auth.waitForHeldEmailSignIn()
        device.auth.setCurrentAndNotify(nil)
        await settle()
        device.auth.releaseEmailSignIn()
        try await signIn.value
        await settle()
        #expect(device.auth.signedOutTokenRequests.isEmpty)
        #expect(device.session.authState == account)
        try device.expectUnsentEdits()
    }

    @Test("Signing out by hand keeps every row, as before")
    func ordinarySignOut() async throws {
        let device = try await Device.signedIn()
        try await device.session.signOut()
        await settle()
        #expect(device.session.authState == .signedOut)
        #expect(try device.rowIDs(of: uid).contains(Device.confirmedID))
        #expect(!device.session.showsAccountDeletedNotice)
        #expect(device.auth.signedOutTokenRequests.isEmpty)
    }

    @Test("A catalog request that finds the account gone wipes it too")
    func foundByCatalogRequest() async throws {
        let device = try await Device.signedIn()
        device.auth.idTokenErrors = [userNotFound]
        _ = try? await device.session.catalogIDToken(forceRefresh: false)
        await settle()
        #expect(device.session.authState == .signedOut)
        #expect(device.session.showsAccountDeletedNotice)
        try device.expectWiped()
    }

    @Test("An answer that arrives after the sign-out still wipes the account it is about")
    func lateAnswer() async throws {
        let device = try await Device.signedIn(sessionCheckTimeout: .milliseconds(20))
        device.auth.staleTokenErrorsSignOut = false
        device.auth.holdsIDToken = true
        device.auth.idTokenErrors = [userNotFound]
        device.profile.send(.server(nil))
        await device.session.recheckSessionIfNeeded()
        device.auth.setCurrentAndNotify(nil)
        await settle()
        #expect(device.session.authState == .signedOut)
        #expect(!device.session.showsAccountDeletedNotice)
        try device.expectUnsentEdits()

        device.auth.releaseIDToken()
        #expect(await ProfileTestSupport.waitUntil { device.session.showsAccountDeletedNotice })
        try device.expectWiped()
    }

    @Test("A late answer about one account leaves the account signed in since alone")
    func lateAnswerAfterAnotherSignIn() async throws {
        let device = try await Device.signedIn(sessionCheckTimeout: .milliseconds(20))
        device.auth.staleTokenErrorsSignOut = false
        device.auth.holdsIDToken = true
        device.auth.idTokenErrors = [userNotFound]
        device.profile.send(.server(nil))
        await device.session.recheckSessionIfNeeded()
        device.auth.setCurrentAndNotify(nil)
        try await device.session.signIn(email: "other@example.com", password: "password")
        await settle()

        device.auth.releaseIDToken()
        #expect(await ProfileTestSupport.waitUntil { (try? device.rowIDs(of: uid).isEmpty) == true })
        try device.expectWiped()
        #expect(device.session.authState == .signedIn(uid: "uid_other@example.com", email: "other@example.com"))
        #expect(!device.session.showsAccountDeletedNotice)

        // Nor does it say anything about that account when its own session ends.
        device.auth.setCurrentAndNotify(nil)
        await settle()
        #expect(device.session.authState == .signedOut)
        #expect(!device.session.showsAccountDeletedNotice)
        try device.expectOthersKept()
    }

    @Test("A guest identity that no longer exists is not a deleted account")
    func anonymousUserGone() async throws {
        let device = try Device()
        try await device.session.ensureCatalogIdentity()
        await settle()
        device.auth.idTokenErrors = [userNotFound]
        _ = try? await device.session.catalogIDToken(forceRefresh: false)
        await settle()
        #expect(!device.session.showsAccountDeletedNotice)
        try device.expectOthersKept()
    }

    // MARK: - App wiring

    @Test("A launch sends no unsent profile edit before the account's copy was seen, and a newer copy wins",
          arguments: [false, true])
    func launchWaitsForTheAccountsCopy(startsPaused: Bool) async throws {
        let first = try await Device.signedIn()
        if startsPaused {
            // A deletion that turns out not to have happened, released before any snapshot.
            first.defaults.set(["uid": uid, "savedAt": first.clock.date], forKey: requestKey)
            first.clock.advance(SessionManager.deletionRequestLifetime)
        }
        let device = try first.relaunch()
        #expect(device.session.accountDeletion == (startsPaused ? .unfinished : .none))
        if startsPaused {
            await device.session.recheckSessionIfNeeded()
            #expect(device.session.accountDeletion == .none)
        }
        // Offline first, Firestore reports what it has on disk.
        device.profile.send(ProfileDocumentSnapshot(profile: device.remote, isFromCache: true, hasPendingWrites: false))
        try await Task.sleep(for: .milliseconds(100))
        #expect(device.profile.writes.isEmpty && device.profile.uploads.isEmpty)
        try device.expectUnsentEdits()

        // Another device has changed the profile since the edit was made.
        let newer = RemoteProfile(
            displayName: "Newer", username: "viewer", providerIDs: [337], updatedAt: Date(timeIntervalSinceNow: 60)
        )
        device.profile.send(.server(newer))
        try await Task.sleep(for: .milliseconds(100))
        #expect(device.profile.writes.isEmpty)
        #expect(device.profileStore.storedSettings(for: device.scope)?.displayName == "Newer")
        #expect(device.profileStore.storedSettings(for: device.scope)?.hasUnsyncedChanges == false)
    }

    @Test("Becoming active starts the checks for a saved record")
    func activationStartsChecks() async throws {
        let first = try await Device.signedIn()
        first.defaults.set(["uid": uid, "savedAt": first.clock.date], forKey: resetKey)
        let device = try first.relaunch()
        await settle()
        #expect(device.auth.idTokenRequests.isEmpty)
        device.app.scenePhaseDidChange(.active)
        #expect(await ProfileTestSupport.waitUntil { device.auth.idTokenRequests == ["\(uid)+forced"] })
    }
}

/// The signed-in account gets another email. It is still the same account.
@MainActor
struct AccountEmailChangeTests {
    private static let newEmail = "viewer.new@example.com"

    private func changeEmail(_ device: Device) async throws {
        device.auth.signInUID = uid
        try await device.session.signIn(email: Self.newEmail, password: "password")
        await settle()
        #expect(device.session.authState == .signedIn(uid: uid, email: Self.newEmail))
    }

    @Test("The app stays on its tabs and keeps syncing, with everything that wasn't sent")
    func staysInTheApp() async throws {
        let device = try await Device.signedIn()
        var screens: [LaunchGateView.Screen] = []
        let watch = device.appContainer.usernameGate.$status.combineLatest(device.session.$authState)
            .sink { screens.append(LaunchGateView.screen(for: $1, gate: $0)) }
        defer { watch.cancel() }
        let fetches = device.library.snapshot().fetchCalls

        try await changeEmail(device)

        #expect(screens.count > 1 && screens.allSatisfy { $0 == .app })
        #expect(device.profile.observedUserIDs == [uid])
        #expect(device.profile.cancellations == 0)
        #expect(device.library.snapshot().fetchCalls == fetches)
        #expect(device.profileStore.currentScope == device.scope)
        #expect(device.profileStore.currentSettings.displayName == "Edited")
        try device.expectUnsentEdits()
        try device.expectOthersKept()

        // Opened again, it is still there, and goes to the same account.
        let next = try device.relaunch()
        try next.expectUnsentEdits()
        next.profile.writeError = nil
        next.profile.send(.server(next.remote))
        #expect(await ProfileTestSupport.waitUntil { !next.profile.writes.isEmpty })
        #expect(next.profile.writes.map(\.userID) == [uid])
        #expect(next.profile.writes.first?.upload.displayName == "Edited")
    }

    @Test("An unfinished deletion stays unfinished, and removes the account's profile once it is done")
    func unfinishedDeletion() async throws {
        let device = try await Device.signedIn()
        device.service.errors = [.incomplete]
        try? await device.delete()
        #expect(device.screen == .unfinishedDeletion(email: email))

        try await changeEmail(device)
        #expect(device.session.accountDeletion == .unfinished)
        #expect(device.screen == .unfinishedDeletion(email: Self.newEmail))
        #expect(device.profile.writes.isEmpty)

        try await device.delete()
        try device.expectWiped()
    }

    @Test("A change of email keeps the library, the profile, the photo and unsent edits on the device", arguments: [
        true, false
    ])
    func keepsEverything(needsTypedPassword: Bool) async throws {
        let device = try await Device.signedIn()
        let service = FakeEmailService()
        let new = EmailSessionFixture.newAddress
        device.auth.skipsEventsForSameAccount = true
        device.auth.signInUID = uid
        if needsTypedPassword { device.auth.signInErrors = [new: [offlineError]] }
        service.onCall = {
            // The server ends the sessions before it answers.
            device.auth.setCurrentAndNotify(nil)
            await settle()
        }

        let result = try await device.session.confirmEmail(
            code: "12345678", for: EmailSessionFixture.changeChallenge, using: service
        )
        await settle()
        #expect(device.screen == .app)
        try device.expectUnsentEdits()
        if needsTypedPassword {
            #expect(result == .signInNeeded(.network))
            #expect(try await device.session.finishEmailChange(password: "password") == .changed)
            await settle()
        } else {
            #expect(result == .changed)
        }

        #expect(device.session.authState == .signedIn(uid: uid, email: new))
        #expect(device.screen == .app)
        try device.expectUnsentEdits()
        #expect(try device.rowIDs(of: uid) == Device.unsentIDs.union([Device.confirmedID]))
        try device.expectOthersKept()
    }

    @Test("Closing the app while a change waits for the password signs out and keeps the local data", arguments: [
        true, false
    ])
    func relaunchDuringUnfinishedChange(oldUserIsStillThere: Bool) async throws {
        let device = try await Device.signedIn()
        device.auth.skipsEventsForSameAccount = true
        device.auth.signInUID = uid
        device.auth.signInErrors = [EmailSessionFixture.newAddress: [offlineError]]
        let service = FakeEmailService()
        service.onCall = {
            if !oldUserIsStillThere { device.auth.setCurrentAndNotify(nil) }
        }
        #expect(try await device.session.confirmEmail(
            code: "12345678", for: EmailSessionFixture.changeChallenge, using: service
        ) == .signInNeeded(.network))
        #expect(device.session.isEmailChangeWaitingForPassword)

        let relaunched = try device.relaunch()
        await settle()
        #expect(!relaunched.session.isEmailChangeWaitingForPassword)
        #expect(relaunched.session.authState == (oldUserIsStillThere ? account : .signedOut))
        // The server ended the old session, which Firebase says once it's asked.
        if oldUserIsStillThere { relaunched.auth.idTokenErrors = [authError(17021)] }
        await relaunched.session.recheckSessionIfNeeded()
        await settle()
        #expect(relaunched.session.authState == .signedOut)
        try relaunched.expectUnsentEdits()
        try relaunched.expectOthersKept()
    }
}

/// Lets main-actor work already queued by auth listeners run.
@MainActor
private func settle() async {
    for _ in 0..<50 { await Task.yield() }
}

private extension ProfileDocumentSnapshot {
    static func server(_ profile: RemoteProfile?) -> ProfileDocumentSnapshot {
        ProfileDocumentSnapshot(profile: profile, isFromCache: false, hasPendingWrites: false)
    }
}

@MainActor
private final class FakeAccountDeletionService: AccountDeleting {
    /// Thrown, in order, by the next calls.
    var errors: [AccountDeletionError] = []
    var onDelete: @MainActor () async throws -> Void = {}
    private(set) var tokens: [String] = []

    @MainActor
    func deleteAccount(idToken: String) async throws {
        tokens.append(idToken)
        try await onDelete()
        if !errors.isEmpty { throw errors.removeFirst() }
    }
}

/// The whole app over fake services, with unsent edits for the account, and rows of a guest and
/// of another account.
@MainActor
private final class Device {
    static let confirmedID = 1
    static let unsentIDs: Set<Int> = [2, 3]

    let auth: FakeAuthAdapter
    let defaults: UserDefaults
    let clock: WallClock
    let container: ModelContainer
    let profileStore: ProfileSettingsStore
    let service = FakeAccountDeletionService()
    let library = MockLibrarySyncService()
    let profile = FakeProfileSyncService()
    let session: SessionManager
    let appContainer: AppContainer
    let app: bingeableApp
    let scope = ProfileScopeKey.signedIn(uid)
    let otherScope = ProfileScopeKey.signedIn("uid_other@example.com")
    let remote = RemoteProfile(displayName: "Viewer", username: "viewer", providerIDs: [8])

    init(
        relaunching other: Device? = nil, sessionCheckTimeout: Duration = .seconds(5),
        deletionTokenTimeout: Duration = .seconds(20)
    ) throws {
        auth = other?.auth ?? FakeAuthAdapter()
        defaults = other?.defaults ?? ProfileTestSupport.isolatedDefaults()
        let clock = other?.clock ?? WallClock()
        self.clock = clock
        profileStore = other?.profileStore ?? ProfileTestSupport.makeStore()
        container = try other?.container ?? ModelContainer(
            for: TrackedShowEntity.self, RecentSearchEntity.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        session = SessionManager(
            defaults: defaults, authAdapter: auth, isProtectedDataAvailable: { true },
            date: { clock.date }, sessionCheckTimeout: sessionCheckTimeout, deletionTokenTimeout: deletionTokenTimeout
        )
        // Every upload fails, so edits stay unsent until a test goes online.
        library.offline = true
        profile.writeError = offlineError
        if other == nil {
            for id in [21, 22] { Self.insert(id, scope: "guest", state: nil, into: container) }
            for id in [31, 32] { Self.insert(id, scope: "uid_other@example.com", state: "pendingEdit", into: container) }
            profileStore.applySynced(ProfileSettings(
                displayName: "Other", avatarStyle: .classic, bio: "", subscribedProviderIDs: [8],
                accountUID: "uid_other@example.com", hasUnsyncedChanges: true
            ), scope: otherScope)
        }
        appContainer = AppContainer(sessionManager: session, librarySyncService: library, profileSyncService: profile)
        app = bingeableApp(
            libraryStorage: LibraryStorage(open: container, defaults: defaults), appContainer: appContainer,
            profileSettingsStore: profileStore, defaults: defaults
        )
    }

    /// Signed in to an account the server has a document for, with library and profile edits and
    /// a photo that haven't been sent.
    static func signedIn(
        sessionCheckTimeout: Duration = .seconds(5), deletionTokenTimeout: Duration = .seconds(20)
    ) async throws -> Device {
        let device = try Device(sessionCheckTimeout: sessionCheckTimeout, deletionTokenTimeout: deletionTokenTimeout)
        insert(confirmedID, scope: uid, state: "confirmed", into: device.container)
        for id in unsentIDs {
            insert(id, scope: uid, state: id == 2 ? "pendingCreate" : "pendingRemoval", into: device.container)
        }
        try device.container.mainContext.save()
        try await device.session.signIn(email: email, password: "password")
        await settle()
        device.profile.send(.server(device.remote))
        let photo = try await device.profileStore.photoStore.storePickedPhoto(
            ProfileTestSupport.image(width: 40, height: 40), for: device.scope
        )
        var edited = try #require(device.profileStore.storedSettings(for: device.scope))
        edited.displayName = "Edited"
        edited.photoFileName = photo
        edited.hasUnsyncedChanges = true
        edited.hasUnsyncedPhoto = true
        device.profileStore.applySynced(edited, scope: device.scope)
        #expect(await ProfileTestSupport.waitUntil { device.library.failedCalls > 0 })
        #expect(device.session.authState == account)
        return device
    }

    /// The app closed and opened again, with the same Firebase user and storage.
    func relaunch() throws -> Device { try Device(relaunching: self) }

    func delete() async throws { try await session.deleteAccount(using: service) }

    func record(_ key: String) -> [String: Any]? { defaults.dictionary(forKey: key) }

    var screen: LaunchGateView.Screen {
        LaunchGateView.screen(
            for: session.authState, gate: appContainer.usernameGate.status, deletion: session.accountDeletion
        )
    }

    func rowIDs(of scope: String) throws -> Set<Int> {
        Set(try container.mainContext.fetch(FetchDescriptor<TrackedShowEntity>())
            .filter { $0.scopeID == scope }.map(\.showID))
    }

    func expectUnsentEdits(sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(try rowIDs(of: uid).isSuperset(of: Self.unsentIDs), sourceLocation: sourceLocation)
        let settings = profileStore.storedSettings(for: scope)
        #expect(settings?.hasUnsyncedChanges == true, sourceLocation: sourceLocation)
        #expect(settings?.displayName == "Edited", sourceLocation: sourceLocation)
        let photo = try #require(settings?.photoFileName, sourceLocation: sourceLocation)
        #expect(profileStore.photoStore.fileNames().contains(photo), sourceLocation: sourceLocation)
    }

    func expectWiped(sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(try rowIDs(of: uid).isEmpty, sourceLocation: sourceLocation)
        #expect(profileStore.storedSettings(for: scope) == nil, sourceLocation: sourceLocation)
        #expect(profileStore.photoStore.fileNames().isEmpty, sourceLocation: sourceLocation)
        #expect(defaults.bool(forKey: FirestoreCacheReset.key), sourceLocation: sourceLocation)
        try expectOthersKept(sourceLocation: sourceLocation)
    }

    func expectOthersKept(sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(try rowIDs(of: "guest") == [21, 22], sourceLocation: sourceLocation)
        #expect(try rowIDs(of: "uid_other@example.com") == [31, 32], sourceLocation: sourceLocation)
        #expect(profileStore.storedSettings(for: otherScope)?.displayName == "Other", sourceLocation: sourceLocation)
    }

    private static func insert(_ id: Int, scope: String, state: String?, into container: ModelContainer) {
        let row = TrackedShowEntity(
            showID: id, scopeID: scope, shelf: .waiting, name: "Show \(id)", posterPath: nil, overview: ""
        )
        row.cloudSyncState = state
        container.mainContext.insert(row)
    }
}

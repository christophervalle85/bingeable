import Foundation
import Testing
@testable import bingeable

/// When the server is told about this device and when it is told to forget it, whoever signs in or
/// out, whatever fails, and wherever the app is stopped. And where a tapped alert leads.
@MainActor
struct SeasonAlertsTests {
    private typealias Phone = SeasonAlertsTestPhone

    private func guestPhone(_ ids: [Int] = [1, 2], server: FakeSeasonAlertsServer? = nil) async throws -> Phone {
        let phone = try Phone(server: server)
        phone.session.continueAsGuest()
        await phone.turn()
        ids.forEach { phone.save($0) }
        await phone.open()
        return phone
    }

    private func accountPhone(_ name: String = "ana", _ ids: [Int] = [1, 2]) async throws -> Phone {
        let phone = try Phone()
        try await phone.session.signIn(email: "\(name)@example.com", password: "password")
        await phone.turn()
        ids.forEach { phone.save($0) }
        await phone.open()
        return phone
    }

    // MARK: - The question

    @Test("The question comes up until it is answered, also on a new device with an old one's backup, and never again", arguments: [
        NotificationPermission.allowed, .denied
    ])
    func asksUntilAnswered(_ answer: NotificationPermission) async throws {
        let phone = try Phone(permission: .notAsked)
        phone.center.reply = .notAsked
        await phone.alerts.askIfNeverAnswered()
        #expect(phone.center.questions == 1)
        #expect(phone.alerts.permission == .notAsked)
        #expect(!phone.alerts.isOn)
        // What the app saved comes along, what iOS was told doesn't.
        let restored = try phone.relaunched()
        phone.center.reply = answer
        await restored.alerts.askIfNeverAnswered()
        #expect(phone.center.questions == 2)
        #expect(restored.alerts.isOn == (answer == .allowed))
        await restored.alerts.askIfNeverAnswered()
        await (try phone.relaunched()).alerts.askIfNeverAnswered()
        #expect(phone.center.questions == 2)
    }

    @Test("Nobody is asked who has answered before", arguments: [NotificationPermission.allowed, .denied])
    func answeredBefore(_ permission: NotificationPermission) async throws {
        let phone = try Phone(permission: permission)
        await phone.alerts.askIfNeverAnswered()
        #expect(phone.center.questions == 0)
    }

    @Test("Where alerts aren't available there is no question, no call and no registration, and a tap does nothing")
    func unavailable() async throws {
        let phone = try Phone(permission: .notAsked, isAvailable: false)
        await phone.alerts.askIfNeverAnswered()
        #expect(phone.center.questions == 0)
        phone.center.answer = .allowed
        await phone.continueAsGuest()
        phone.save(1)
        await phone.open()
        phone.alerts.connectionDidReturn()
        phone.alerts.alertWasTapped(ready(1, to: "0123456789abcdef"), at: phone.clock.now)
        #expect(!phone.alerts.alertDidArrive(ready(1, to: "0123456789abcdef"), at: phone.clock.now))
        await phone.finish()
        #expect(phone.server.calls.isEmpty)
        #expect(phone.push.log.isEmpty)
        #expect(phone.alerts.tap == nil)
        #expect(phone.keychain.saved == nil)
    }

    @Test("Only a build that uses the catalog functions has alerts, and never a test, preview or fixture run", arguments: [
        (true, false, false, true), (false, false, false, false), (true, true, false, false), (true, false, true, false)
    ])
    func builds(usesCatalog: Bool, localOnly: Bool, underTest: Bool, expected: Bool) {
        #expect(AppContainer.hasSeasonAlerts(
            showDetailUsesCatalog: usesCatalog, localOnly: localOnly, runningUnderXCTest: underTest
        ) == expected)
        #expect(!AppContainer().hasSeasonAlerts)
    }

    @Test("Firebase leaves the app delegate and the registration to the app, and the question names it")
    func infoPlist() {
        #expect(Bundle.main.object(forInfoDictionaryKey: "FirebaseMessagingAutoInitEnabled") as? Bool == false)
        #expect(Bundle.main.object(forInfoDictionaryKey: "FirebaseAppDelegateProxyEnabled") as? Bool == false)
        // The iPhone's question starts with it.
        #expect(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String == "Bingeable")
    }

    // MARK: - The first set

    @Test("Nobody is contacted before there is permission, a person in the app and a saved show")
    func nothingEarly() async throws {
        let phone = try Phone(permission: .denied)
        phone.session.continueAsGuest()
        await phone.turn()
        phone.save(1)
        await phone.open()
        #expect(phone.push.log.isEmpty)

        let empty = try await guestPhone([])
        #expect(empty.push.log.isEmpty)

        let welcome = try Phone()
        welcome.save(1)
        await welcome.open()
        #expect(welcome.push.log.isEmpty)

        let choosingUsername = try Phone()
        try await choosingUsername.session.signIn(email: "ana@example.com", password: "password")
        await choosingUsername.turn()
        choosingUsername.save(1)
        await choosingUsername.open(isInApp: false)
        #expect(choosingUsername.push.log.isEmpty)

        for phone in [phone, empty, welcome, choosingUsername] {
            #expect(phone.server.calls.isEmpty)
            #expect(phone.keychain.saved?.current == nil)
        }
        empty.save(5)
        await empty.finish()
        #expect(empty.push.log == ["register"])
        #expect(empty.lists == [[5]])
    }

    @Test("A set says who, where and what, and is sent once however often nothing changes")
    func firstSet() async throws {
        let phone = try await guestPhone()
        let sent = try #require(phone.server.sets.first)
        #expect(sent.deviceKey == phone.keychain.saved?.current?.value)
        #expect(sent.registration == "fcm-1")
        #expect(sent.timeZone == "America/New_York")
        #expect(sent.shows.map(\.savedAt) == [phone.clock.now, phone.clock.now])
        #expect(sent.replaces == nil)
        #expect(phone.keychain.saved?.current?.owner == .guest)
        await phone.reopen(afterHours: 1)
        phone.library.refresh()
        await phone.finish()
        #expect(phone.server.callCount == 1)
    }

    @Test("Without a registration nothing is sent and the switch stays on; the next opening tries again")
    func noRegistration() async throws {
        let phone = try Phone()
        phone.push.registration = nil
        await phone.continueAsGuest()
        phone.save(1)
        await phone.open()
        #expect(phone.server.calls.isEmpty)
        #expect(phone.keychain.saved?.current == nil)
        #expect(phone.alerts.isOn)
        phone.push.registration = "fcm-1"
        await phone.reopen()
        #expect(phone.lists == [[1]])
    }

    @Test("Before storage opens the list isn't known, so nothing is sent")
    func storageClosed() async throws {
        let phone = try Phone(isStorageOpen: false)
        await phone.continueAsGuest()
        phone.save(1)
        await phone.open()
        #expect(phone.server.calls.isEmpty)
        phone.openStorage()
        await phone.reopen()
        #expect(phone.lists == [[1]])
    }

    @Test("While the library can't be opened, the full list isn't replaced by the few shows saved meanwhile, or by none")
    func libraryCannotBeOpened() async throws {
        let phone = try await guestPhone([1, 2])
        phone.closeStorage()
        phone.library.remove(showID: 1)
        phone.library.remove(showID: 2)
        await phone.reopen(afterHours: 25)
        phone.save(7)
        await phone.reopen(afterHours: 25)
        #expect(phone.lists == [[1, 2]])
        #expect(phone.server.callCount == 1)
        phone.openStorage()
        phone.save(1, 2)
        await phone.finish()
        #expect(phone.lists == [[1, 2, 7]])
    }

    @Test("While the library can't be opened, turning alerts off, signing in and signing out still delete the list", arguments: [
        "off", "sign in", "sign out"
    ])
    func endsWithoutLibrary(_ change: String) async throws {
        let phone = change == "sign out" ? try await accountPhone() : try await guestPhone()
        #expect(phone.server.records.count == 1)
        phone.closeStorage()
        switch change {
        case "off": _ = phone.alerts.setOn(false)
        case "sign in": try await phone.signIn("ana")
        default: try await phone.signOut()
        }
        await phone.finish()
        #expect(phone.server.records.isEmpty)
        #expect(phone.server.calls.last == .remove)
        #expect(phone.keychain.saved?.toRemove == [])
    }

    // MARK: - Later sets

    @Test("Saving and removing shows sends the whole list again, once for changes made together")
    func libraryChanges() async throws {
        let phone = try await guestPhone([1])
        phone.save(2, 3)
        phone.library.remove(showID: 1)
        await phone.finish()
        #expect(phone.server.calls == [.set(shows: [1]), .set(shows: [2, 3])])
        #expect(Set(phone.server.sets.map(\.deviceKey)).count == 1)
        phone.library.remove(showID: 2)
        phone.library.remove(showID: 3)
        await phone.finish()
        #expect(phone.server.calls.last == .set(shows: []))
    }

    @Test("Once a day at opening, after a new zone and after a new registration, it is sent again")
    func otherReasons() async throws {
        let phone = try await guestPhone([1])
        await phone.reopen(afterHours: 25)
        #expect(phone.server.callCount == 2)

        phone.clock.timeZone = "Asia/Tokyo"
        NotificationCenter.default.post(name: .NSSystemTimeZoneDidChange, object: nil)
        await phone.finish()
        #expect(phone.server.sets.last?.timeZone == "Asia/Tokyo")
        #expect(phone.server.callCount == 3)

        phone.push.didReceiveRegistration?("fcm-2")
        await phone.finish()
        #expect(phone.server.sets.last?.registration == "fcm-2")
        #expect(phone.server.callCount == 4)
        #expect(Set(phone.server.sets.map(\.deviceKey)).count == 1)
    }

    @Test("A new zone counts at the next opening too")
    func zoneChangedWhileClosed() async throws {
        let phone = try await guestPhone([1])
        phone.clock.timeZone = "Europe/Lisbon"
        let again = try phone.relaunched()
        await again.open()
        #expect(phone.server.sets.map(\.timeZone) == ["America/New_York", "Europe/Lisbon"])
    }

    @Test("A password reset sends a set at once, also when the app was closed right after it")
    func passwordReset() async throws {
        let phone = try await accountPhone()
        #expect(phone.server.callCount == 1)
        phone.server.isOffline = true
        _ = try await phone.session.finishPasswordReset(
            PasswordResetSubmission(email: "ana@example.com", challengeID: "c", ticket: "t", newPassword: "new password"),
            using: FakePasswordResetService()
        )
        await phone.alerts.worker?.value
        #expect(phone.server.callCount == 2)
        phone.server.isOffline = false
        let again = try phone.relaunched()
        await again.open()
        #expect(phone.server.callCount == 3)
        #expect(Set(phone.server.sets.map(\.deviceKey)).count == 1)
    }

    @Test("A set that was on its way during a password reset doesn't pass for the one after it")
    func passwordResetDuringSet() async throws {
        let phone = try await accountPhone()
        phone.server.holds = true
        phone.save(3)
        await phone.finishUntilHeld()
        _ = try await phone.session.finishPasswordReset(
            PasswordResetSubmission(email: "ana@example.com", challengeID: "c", ticket: "t", newPassword: "new password"),
            using: FakePasswordResetService()
        )
        phone.server.release()
        await phone.finish()
        #expect(phone.server.calls == [.set(shows: [1, 2]), .set(shows: [1, 2, 3]), .set(shows: [1, 2, 3])])
    }

    // MARK: - The switch

    @Test("After turning alerts off, a guest with shows also reads where those are")
    func wordsAfterTurningOff() {
        func text(_ farewell: SeasonAlerts.Farewell, hasGuestShows: Bool, deviceName: String = "iPhone") -> String {
            farewell.message(hasGuestShows: hasGuestShows, deviceName: deviceName)
        }
        let deleted = "Season alerts are off. Your list of shows was deleted from Bingeable\u{2019}s servers."
        let later = "Season alerts are off. Your list of shows will be deleted from Bingeable\u{2019}s servers the next time you open Bingeable with a connection."
        #expect(text(.done(wasGuest: true), hasGuestShows: true) == deleted + " Your saved shows are still on this iPhone.")
        #expect(text(.waitingForConnection(wasGuest: true), hasGuestShows: true, deviceName: "iPad")
            == later + " Your saved shows are still on this iPad.")
        #expect(text(.done(wasGuest: true), hasGuestShows: false) == deleted)
        #expect(text(.waitingForConnection(wasGuest: true), hasGuestShows: false) == later)
        for hasGuestShows in [true, false] {
            #expect(text(.done(wasGuest: false), hasGuestShows: hasGuestShows) == "Season alerts are off.")
            #expect(text(.waitingForConnection(wasGuest: false), hasGuestShows: hasGuestShows)
                == "Season alerts are off. This finishes the next time you open Bingeable with a connection.")
        }
    }

    @Test("Only a guest whose shows are kept on the device has shows that are still there")
    func guestShowsThatStay() {
        let guest = LibraryStore.guestScopeID
        #expect(SeasonAlertsSection.hasGuestShows(scopeID: guest, count: 1, place: .library))
        #expect(SeasonAlertsSection.hasGuestShows(scopeID: guest, count: 1, place: .newerShows))
        #expect(!SeasonAlertsSection.hasGuestShows(scopeID: guest, count: 1, place: .memory))
        #expect(!SeasonAlertsSection.hasGuestShows(scopeID: guest, count: 1, place: nil))
        #expect(!SeasonAlertsSection.hasGuestShows(scopeID: guest, count: 0, place: .library))
        #expect(!SeasonAlertsSection.hasGuestShows(scopeID: "ana", count: 1, place: .library))
    }

    @Test("What the scrambled code is for, as a guest and with an account")
    func wordsAboutTheScrambledCode() {
        let start = "After you turn alerts off, sign in or sign out, a scrambled code stays for about two days. It stops a late message from this "
        let end = " Deleting your account doesn\u{2019}t add one."
        #expect(StoredDataView.scrambledCode(isGuest: true, deviceName: "iPhone") == start + "iPhone from putting your list back." + end)
        #expect(StoredDataView.scrambledCode(isGuest: false, deviceName: "iPad") == start + "iPad from turning alerts back on." + end)
    }

    @Test("Off removes the record and stops pushes; on again starts a new one with a new key")
    func offAndOn() async throws {
        let phone = try await guestPhone()
        #expect(!phone.alerts.setOn(false))
        #expect(!phone.alerts.isOn)
        await phone.finish()
        #expect(phone.server.records.isEmpty)
        #expect(phone.alerts.farewell == .done(wasGuest: true))
        #expect(phone.push.log == ["register", "unregister", "delete"])
        phone.save(3)
        await phone.reopen(afterHours: 25)
        #expect(phone.server.records.isEmpty)
        #expect(phone.server.callCount == 2)
        phone.alerts.settingsDidClose()
        #expect(phone.alerts.farewell == nil)

        #expect(!phone.alerts.setOn(true))
        await phone.finish()
        #expect(phone.lists == [[1, 2, 3]])
        #expect(phone.server.sets[0].deviceKey != phone.server.sets[1].deviceKey)
        #expect(phone.push.log == ["register", "unregister", "delete", "register"])
    }

    @Test("Off, on and off again at once still says that the list was deleted")
    func quickTaps() async throws {
        let phone = try await guestPhone()
        _ = phone.alerts.setOn(false)
        await phone.finishUntilHeld()
        #expect(phone.server.records.isEmpty)
        // Too quick for a new list.
        _ = phone.alerts.setOn(true)
        #expect(phone.alerts.farewell == nil)
        _ = phone.alerts.setOn(false)
        await phone.finish()
        #expect(phone.server.callCount == 2)
        #expect(phone.alerts.farewell == .done(wasGuest: true))
        phone.alerts.settingsDidClose()
        await phone.reopen()
        #expect(phone.alerts.farewell == nil)
    }

    @Test("Turned off offline, it says so, and keeps trying until the server confirms, also after a relaunch")
    func offWhileOffline() async throws {
        let phone = try await guestPhone()
        phone.server.isOffline = true
        _ = phone.alerts.setOn(false)
        await phone.finish()
        #expect(phone.alerts.farewell == .waitingForConnection(wasGuest: true))
        phone.alerts.settingsDidClose()
        #expect(phone.alerts.farewell == .waitingForConnection(wasGuest: true))

        let again = try phone.relaunched()
        await again.open()
        #expect(!again.alerts.isOn)
        #expect(again.alerts.farewell == .waitingForConnection(wasGuest: true))
        phone.server.isOffline = false
        again.alerts.connectionDidReturn()
        await again.finish()
        #expect(phone.server.records.isEmpty)
        #expect(again.alerts.farewell == .done(wasGuest: true))
        #expect(again.keychain.saved?.toRemove == [])
        let count = phone.server.callCount
        await again.reopen()
        #expect(phone.server.callCount == count)
    }

    @Test("Off and on again offline ends with one record, whatever the server had done already", arguments: [true, false])
    func offAndOnOffline(answerWasLost: Bool) async throws {
        let phone = try await guestPhone()
        if answerWasLost { phone.server.losesAnswers = true } else { phone.server.isOffline = true }
        _ = phone.alerts.setOn(false)
        await phone.finish()
        _ = phone.alerts.setOn(true)
        await phone.finish()
        phone.server.isOffline = false
        phone.server.losesAnswers = false
        phone.alerts.connectionDidReturn()
        await phone.finish()
        await phone.reopen()
        #expect(phone.lists == [[1, 2]])
        #expect(phone.server.records.keys.first == phone.keychain.saved?.current?.value)
        #expect(phone.keychain.saved?.toRemove == [])
    }

    @Test("Off while a set is on its way: the removal follows it")
    func offDuringSet() async throws {
        let phone = try Phone()
        phone.server.holds = true
        await phone.continueAsGuestHeld(saving: 1)
        #expect(phone.server.calls == [.set(shows: [1])])
        _ = phone.alerts.setOn(false)
        await phone.finishUntilHeld()
        #expect(phone.server.calls == [.set(shows: [1])])
        phone.server.release()
        await phone.finish()
        #expect(phone.server.calls == [.set(shows: [1]), .remove])
        #expect(phone.server.records.isEmpty)
    }

    @Test("Someone who turned alerts off without ever having had any is told nothing was deleted")
    func offWithoutRecord() async throws {
        let phone = try await guestPhone([])
        _ = phone.alerts.setOn(false)
        await phone.finish()
        #expect(phone.alerts.farewell == nil)
        #expect(phone.server.calls.isEmpty)
    }

    @Test("Never answered: a tap asks, and yes turns the switch on")
    func neverAnswered() async throws {
        let phone = try Phone(permission: .notAsked)
        await phone.continueAsGuest()
        phone.save(1)
        await phone.open()
        #expect(!phone.alerts.isOn)
        #expect(!phone.alerts.setOn(true))
        await phone.turn()
        await phone.finish()
        #expect(phone.center.questions == 1)
        #expect(phone.alerts.isOn)
        #expect(phone.lists == [[1]])
    }

    @Test("Blocked: a tap leads to the iPhone's Settings, and allowing it there turns the switch on, also one that was off")
    func blocked() async throws {
        let phone = try await guestPhone([1])
        _ = phone.alerts.setOn(false)
        await phone.finish()
        phone.center.answer = .denied
        await phone.reopen()
        #expect(phone.alerts.setOn(true))
        #expect(!phone.alerts.isOn)
        #expect(phone.center.questions == 0)
        phone.center.answer = .allowed
        await phone.reopen()
        #expect(phone.alerts.isOn)
        #expect(phone.lists == [[1]])
    }

    @Test("Permission withdrawn in the iPhone's Settings removes the record at the next opening, also from the welcome screen", arguments: [true, false])
    func permissionWithdrawn(onWelcomeScreen: Bool) async throws {
        let phone = try await guestPhone()
        if onWelcomeScreen { try await phone.signOut() }
        #expect(phone.server.records.count == 1)
        phone.center.answer = .denied
        let again = try phone.relaunched()
        await again.open()
        #expect(phone.server.records.isEmpty)
        #expect(again.push.log == ["unregister", "delete"])
        #expect(!again.alerts.isOn)
        #expect(again.alerts.farewell == nil)
    }

    // MARK: - People

    @Test("A guest who signs in: the account's record takes the guest's place, with the account's shows, and added shows follow")
    func guestSignsIn() async throws {
        let phone = try await guestPhone([1, 2])
        let guestKey = try #require(phone.keychain.saved?.current)
        try await phone.session.signIn(email: "ana@example.com", password: "password")
        await phone.turn()
        phone.save(3)
        await phone.finish()
        #expect(phone.server.calls == [.set(shows: [1, 2]), .set(shows: [3])])
        #expect(phone.server.sets.last?.replaces == guestKey.value)
        #expect(phone.server.records.count == 1)
        #expect(phone.keychain.saved?.current?.owner == .account(uid: "uid_ana@example.com"))
        #expect(phone.keychain.saved?.toRemove == [])
        #expect(!phone.push.log.contains("unregister"))
        phone.save(1, 2)
        await phone.finish()
        #expect(phone.server.calls.last == .set(shows: [1, 2, 3]))
        #expect(phone.server.records.count == 1)
        #expect(phone.server.sets.last?.replaces == nil)
    }

    @Test("A guest who signs in to an account without shows: the guest's list goes, and no new one is made")
    func guestSignsInWithoutShows() async throws {
        let phone = try await guestPhone([1, 2])
        try await phone.signIn("ana")
        #expect(phone.server.calls == [.set(shows: [1, 2]), .remove])
        #expect(phone.server.records.isEmpty)
        #expect(phone.keychain.saved?.current == nil)
        // The same at a launch where only the old key is left.
        let next = try await guestPhone([1])
        next.server.isOffline = true
        try await next.signIn("ben")
        next.server.isOffline = false
        let again = try next.relaunched()
        await again.turn()
        await again.open()
        #expect(next.server.calls.suffix(1) == [.remove])
        #expect(next.server.records.isEmpty)
        #expect(again.push.log.isEmpty)
    }

    @Test("Guest's shows added to the account reach its list, and are a guest's again if that account is gone before it got them")
    func addedShowsFollow() async throws {
        let phone = try await guestPhone([1, 2])
        let sync = MockLibrarySyncService()
        phone.library.configure(syncService: sync)
        try await phone.signIn("ana")
        #expect(phone.server.calls.last == .remove)
        #expect(await ProfileTestSupport.waitUntil { phone.library.canClearGuestShows })
        sync.offline = true
        phone.library.addGuestShows(try #require(phone.library.guestShowsToAskAbout()))
        await phone.finish()
        #expect(phone.server.calls.last == .set(shows: [1, 2]))

        try await phone.signOut()
        #expect(phone.server.records.isEmpty)
        #expect(phone.library.removeAllRows(ofAccount: "uid_ana@example.com", wasDeletedHere: false))
        await phone.continueAsGuest()
        #expect(phone.lists == [[1, 2]])
    }

    @Test("A guest who signs in and stops before reaching the app: the guest's list goes anyway")
    func signInWithoutReachingTheApp() async throws {
        let phone = try await guestPhone()
        phone.alerts.isInAppDidChange(false)
        try await phone.session.signIn(email: "ana@example.com", password: "password")
        phone.save(3)
        await phone.finish()
        #expect(phone.server.calls == [.set(shows: [1, 2]), .remove])
        #expect(phone.server.records.isEmpty)
    }

    @Test("Leaving guest mode keeps the guest's alerts, and coming back goes on with the same key")
    func guestLeaves() async throws {
        let phone = try await guestPhone()
        try await phone.signOut()
        let away = try phone.relaunched()
        await away.open()
        #expect(phone.server.records.count == 1)
        #expect(phone.server.callCount == 1)
        await away.continueAsGuest()
        #expect(phone.server.callCount == 1)
        #expect(!away.push.log.contains("unregister"))
    }

    @Test("Signing out stops pushes, clears the alerts on the lock screen and removes the record", arguments: [false, true])
    func signOut(forced: Bool) async throws {
        let phone = try await accountPhone()
        phone.center.delivered = [(ready(1, to: phone.tag), phone.clock.now), (ready(2, to: nil), phone.clock.now)]
        await phone.reopen()
        #expect(phone.alerts.arrived.keys.sorted() == [1])
        if forced { phone.auth.setCurrentAndNotify(nil) } else { try await phone.session.signOut() }
        await phone.turn()
        #expect(phone.push.log.contains("unregister"))
        #expect(phone.center.delivered.isEmpty)
        #expect(phone.alerts.arrived.isEmpty)
        await phone.finish()
        #expect(phone.server.records.isEmpty)
        #expect(phone.keychain.saved?.current == nil)
    }

    @Test("Signing out doesn't wait for the server, and the removal is made up for at the next launch")
    func signOutOffline() async throws {
        let phone = try await accountPhone()
        phone.server.holds = true
        try await phone.session.signOut()
        await phone.turn()
        #expect(phone.session.authState == .signedOut)
        await phone.finishUntilHeld()
        #expect(phone.push.log.last == "unregister")
        #expect((phone.background.started, phone.background.ended) == (1, 0))
        // Stopped with the call still out.
        let again = try phone.relaunched()
        phone.server.holds = false
        await again.open()
        #expect(phone.server.records.isEmpty)
        #expect(again.keychain.saved?.toRemove == [])
    }

    @Test("An account that ended while the app was closed is noticed at launch")
    func endedWhileClosed() async throws {
        let phone = try await accountPhone()
        phone.center.delivered = [(ready(1, to: phone.tag), phone.clock.now)]
        let again = try phone.relaunched()
        phone.auth.setCurrentAndNotify(nil)
        await again.turn()
        await again.open()
        #expect(phone.server.records.isEmpty)
        #expect(phone.center.delivered.isEmpty)
    }

    @Test("While an account is being deleted nothing is sent, and once it is gone its record goes")
    func deletion() async throws {
        let phone = try await accountPhone()
        let service = HeldDeletion()
        let deletion = Task { try await phone.session.deleteAccount(using: service) }
        #expect(await ProfileTestSupport.waitUntil { service.isHeld })
        phone.save(3)
        await phone.finish()
        #expect(phone.server.callCount == 1)
        service.release()
        try await deletion.value
        await phone.finish()
        #expect(phone.session.authState == .signedOut)
        #expect(phone.server.calls.last == .remove)
        #expect(phone.server.records.isEmpty)
    }

    @Test("Ana signs out and Ben goes on as a guest: this device isn't reachable again before Ana's record is gone")
    func twoPeople() async throws {
        let phone = try await accountPhone("ana", [1, 2])
        phone.server.isOffline = true
        try await phone.signOut()
        await phone.continueAsGuest()
        phone.save(7)
        await phone.finish()
        #expect(phone.push.log == ["register", "unregister", "delete"])
        #expect(phone.server.records.count == 1)
        phone.server.isOffline = false
        phone.alerts.connectionDidReturn()
        await phone.finish()
        #expect(phone.lists == [[7]])
        #expect(phone.push.log == ["register", "unregister", "delete", "register"])
        #expect(phone.server.calls.suffix(2) == [.remove, .set(shows: [7])])
        #expect(phone.server.sets.last?.replaces == nil)
    }

    @Test("Ana, then Ben, then Ana again, all offline: only Ana's own shows end up on the server")
    func threeSignIns() async throws {
        let phone = try await accountPhone("ana", [1])
        phone.server.isOffline = true
        try await phone.signOut()
        try await phone.signIn("ben")
        phone.save(2)
        await phone.finish()
        try await phone.signOut()
        try await phone.signIn("ana")
        phone.server.isOffline = false
        await phone.reopen()
        await phone.reopen()
        #expect(phone.lists == [[1]])
        #expect(phone.keychain.saved?.toRemove == [])
        #expect(phone.keychain.saved?.current?.owner == .account(uid: "uid_ana@example.com"))
    }

    @Test("Before the device's first unlock nobody is known, so no key is given up")
    func beforeFirstUnlock() async throws {
        let ana = SeasonAlertsKeys.Key(owner: .account(uid: "uid_ana@example.com"))
        let phone = try Phone(isUnlocked: false, oldKeys: SeasonAlertsKeys(current: ana, person: ana.owner))
        phone.defaults.set(true, forKey: "seasonAlerts.isInstalled")
        phone.save(1)
        await phone.open(isInApp: false)
        #expect(phone.keychain.saved?.current == ana)
        phone.unlock()
        // Firebase has the account, but the app hasn't heard of it yet.
        phone.auth.pendingReload = AuthSessionUser(uid: "uid_ana@example.com", email: "ana@example.com")
        phone.alerts.protectedDataDidBecomeAvailable()
        #expect(phone.keychain.saved?.current == ana)
        await phone.finish()
        #expect(phone.session.authState == .signedIn(uid: "uid_ana@example.com", email: "ana@example.com"))
        #expect(phone.keychain.saved?.current == ana)
        #expect(phone.server.calls.isEmpty)
    }

    @Test("A keychain that can't be read or written sends nothing it couldn't take back")
    func lockedKeychain() async throws {
        let phone = try Phone()
        phone.keychain.isLocked = true
        await phone.continueAsGuest()
        phone.save(1)
        await phone.open()
        #expect(phone.server.calls.isEmpty)
        phone.keychain.isLocked = false
        await phone.reopen()
        #expect(phone.lists == [[1]])

        let readBefore = try await guestPhone([])
        #expect(readBefore.keychain.saved != nil)
        readBefore.keychain.isLocked = true
        readBefore.save(1)
        await readBefore.finish()
        #expect(readBefore.server.calls.isEmpty)

        phone.keychain.isLocked = true
        _ = phone.alerts.setOn(false)
        await phone.finish()
        // Nothing was deleted, so it isn't said either.
        #expect(phone.server.records.count == 1)
        #expect(phone.alerts.farewell == .waitingForConnection(wasGuest: true))
        phone.keychain.isLocked = false
        await phone.reopen()
        #expect(phone.server.records.isEmpty)
        #expect(phone.alerts.farewell == .done(wasGuest: true))
    }

    @Test("If the change of person can't be saved, the next one's shows don't go out under the old key")
    func lockedKeychainDuringSignIn() async throws {
        let phone = try await accountPhone("ana", [1])
        phone.keychain.isLocked = true
        try await phone.signOut()
        try await phone.signIn("ben")
        phone.save(9)
        await phone.reopen()
        #expect(phone.server.calls == [.set(shows: [1])])
        phone.keychain.isLocked = false
        await phone.reopen()
        #expect(phone.lists == [[9]])
        #expect(phone.server.sets[0].deviceKey != phone.server.sets[1].deviceKey)
    }

    @Test("After the app was deleted and installed again, the old record is removed and a new key is made")
    func reinstalled() async throws {
        let phone = try await guestPhone([1, 2])
        let old = try #require(phone.keychain.saved?.current)
        let again = try phone.relaunched(reinstalled: true)
        await again.open()
        #expect(phone.server.removed == [old.value])
        #expect(phone.server.records.isEmpty)
        await again.continueAsGuest()
        #expect(phone.server.records.count == 1)
        #expect(again.keychain.saved?.current != nil)
        #expect(again.keychain.saved?.current != old)
    }

    // MARK: - Stopped at each step

    @Test("Stopped before the answer to the first set, the next launch sends it again under the same key", arguments: [true, false])
    func stoppedDuringSet(serverGotIt: Bool) async throws {
        let phone = try Phone()
        if serverGotIt { phone.server.losesAnswers = true } else { phone.server.isOffline = true }
        await phone.continueAsGuest()
        phone.save(1)
        await phone.open()
        let key = try #require(phone.keychain.saved?.current)
        phone.server.losesAnswers = false
        phone.server.isOffline = false
        let again = try phone.relaunched()
        await again.open()
        #expect(phone.server.records.keys.sorted() == [key.value])
        #expect(again.keychain.saved?.current == key)
    }

    @Test("Stopped right after signing in, the guest's record still goes", arguments: [true, false])
    func stoppedAfterSignIn(answerWasLost: Bool) async throws {
        let phone = try await guestPhone([1])
        if answerWasLost { phone.server.losesAnswers = true } else { phone.server.isOffline = true }
        try await phone.signIn("ana")
        phone.save(2)
        await phone.finish()
        phone.server.losesAnswers = false
        phone.server.isOffline = false
        let again = try phone.relaunched()
        await again.turn()
        await again.open()
        #expect(phone.lists == [[2]])
        #expect(again.keychain.saved?.toRemove == [])
        #expect(phone.server.records.keys.first == again.keychain.saved?.current?.value)
    }

    @Test("Stopped between changing a show and telling the server, the next launch tells it")
    func stoppedBeforeSet() async throws {
        let phone = try await guestPhone([1])
        phone.save(2)
        let again = try phone.relaunched()
        await again.open()
        #expect(phone.lists == [[1, 2]])
    }

    // MARK: - Answers

    @Test("A key the server doesn't take any more is replaced and the set sent again, once")
    func keyUsed() async throws {
        let phone = try await guestPhone([1])
        let first = try #require(phone.keychain.saved?.current?.value)
        phone.server.setErrors = [.keyUsed]
        phone.save(2)
        await phone.finish()
        #expect(phone.server.callCount == 3)
        #expect(phone.server.sets[1].deviceKey == first)
        #expect(phone.server.sets[2].deviceKey != first)
        #expect(phone.server.sets[2].deviceKey == phone.keychain.saved?.current?.value)

        // The server may still have something under it.
        #expect(phone.server.sets[2].replaces == first)
        #expect(phone.keychain.saved?.toRemove == [])

        phone.server.setErrors = [.keyUsed, .keyUsed]
        phone.save(3)
        await phone.finish()
        #expect(phone.server.callCount == 5)
        phone.save(4)
        await phone.finish()
        #expect(phone.server.callCount == 5)
        await phone.reopen()
        #expect(phone.lists == [[1, 2, 3, 4]])
        #expect(phone.keychain.saved?.toRemove == [])
        #expect(phone.alerts.isOn)
    }

    @Test("A busy server is left alone for as long as it says, also after a relaunch", arguments: [nil, 1_800])
    func busy(retryAfter: TimeInterval?) async throws {
        let phone = try await guestPhone([1])
        phone.server.setErrors = [.busy(retryAfter: retryAfter)]
        phone.save(2)
        await phone.finish()
        #expect(phone.server.callCount == 2)
        phone.save(3)
        await phone.finish()
        phone.alerts.connectionDidReturn()
        await phone.reopen()
        phone.clock.now += (retryAfter ?? 60) - 1
        let again = try phone.relaunched()
        await again.open()
        #expect(phone.server.callCount == 2)
        #expect(phone.alerts.isOn)

        phone.clock.now += 1
        await phone.clock.longWaits.releaseAll()
        await phone.finish()
        #expect(phone.server.callCount == 3)
        #expect(phone.lists == [[1, 2, 3]])
    }

    @Test("A busy server doesn't hold back a removal, which keeps its own time")
    func busyRemoval() async throws {
        let phone = try await guestPhone([1])
        phone.server.setErrors = [.busy(retryAfter: 600)]
        phone.server.removeErrors = [.busy(retryAfter: 30)]
        phone.save(2)
        await phone.finish()
        _ = phone.alerts.setOn(false)
        await phone.finish()
        #expect(phone.server.calls.last == .remove)
        #expect(phone.server.records.count == 1)
        await phone.reopen()
        #expect(phone.server.callCount == 3)
        phone.clock.now += 30
        await phone.clock.longWaits.releaseAll()
        await phone.finish()
        #expect(phone.server.records.isEmpty)
    }

    @Test("Off, failing or not deployed: tried again at the next opening, not before", arguments: [
        SeasonAlertsError.unavailable, .unauthenticated
    ])
    func unavailable(_ error: SeasonAlertsError) async throws {
        let phone = try await guestPhone([1])
        phone.server.setErrors = [error]
        phone.save(2)
        await phone.finish()
        phone.save(3)
        phone.alerts.connectionDidReturn()
        await phone.finish()
        #expect(phone.server.callCount == 2)
        await phone.reopen()
        #expect(phone.lists == [[1, 2, 3]])
    }

    @Test("Another email for the same account changes nothing: the server is still left alone")
    func emailChange() async throws {
        let phone = try SeasonAlertsTestPhone()
        await phone.open()
        try await phone.signIn("ana")
        phone.save(1)
        await phone.finish()
        phone.server.setErrors = [.unavailable]
        phone.save(2)
        await phone.finish()
        let calls = phone.server.calls

        phone.auth.signInUID = "uid_ana@example.com"
        try await phone.signIn("ana.new")
        #expect(phone.session.authState == .signedIn(uid: "uid_ana@example.com", email: "ana.new@example.com"))
        #expect(phone.server.calls == calls)
        #expect(phone.lists == [[1]])
    }

    @Test("Without a connection it is sent when that returns")
    func offline() async throws {
        let phone = try await guestPhone([1])
        phone.server.isOffline = true
        phone.save(2)
        await phone.finish()
        phone.server.isOffline = false
        phone.alerts.connectionDidReturn()
        await phone.finish()
        #expect(phone.lists == [[1, 2]])
    }

    @Test("An invalid list isn't sent again until something changes")
    func invalid() async throws {
        let phone = try await guestPhone([1])
        phone.server.setErrors = [.invalid]
        phone.save(2)
        await phone.finish()
        await phone.reopen(afterHours: 25)
        let again = try phone.relaunched()
        await again.open()
        #expect(phone.server.callCount == 2)
        again.save(3)
        await again.finish()
        #expect(phone.lists == [[1, 2, 3]])
    }

    @Test("A refused account isn't sent again, but the next person's is")
    func refused() async throws {
        let phone = try await accountPhone("ana", [1])
        phone.server.setErrors = [.refused]
        phone.save(2)
        await phone.finish()
        phone.save(3)
        await phone.reopen(afterHours: 25)
        #expect(phone.server.callCount == 2)
        try await phone.signOut()
        try await phone.signIn("ben")
        phone.save(9)
        await phone.finish()
        #expect(phone.lists == [[9]])
    }

    // MARK: - A call that was already out

    enum Event: CaseIterable { case opening, connection, signInRenewed }

    private func fire(_ event: Event, on phone: Phone) async throws {
        switch event {
        case .opening: await phone.alerts.didBecomeActive(isOpening: true)
        case .connection: phone.alerts.connectionDidReturn()
        case .signInRenewed:
            _ = try await phone.session.finishPasswordReset(
                PasswordResetSubmission(email: "ana@example.com", challengeID: "c", ticket: "t", newPassword: "new password"),
                using: FakePasswordResetService()
            )
        }
    }

    @Test("A set that fails after something changed for the better holds up nothing", arguments: Event.allCases, [
        SeasonAlertsError.noAnswer, .unavailable, .refused
    ])
    func setFailsLate(event: Event, error: SeasonAlertsError) async throws {
        let phone = try await accountPhone("ana", [1])
        phone.server.holds = true
        phone.server.setErrors = [error]
        phone.save(2)
        await phone.finishUntilHeld()
        #expect(phone.server.callCount == 2)
        try await fire(event, on: phone)
        phone.server.release()
        await phone.finish()
        #expect(phone.server.callCount == 3)
        #expect(phone.lists == [[1, 2]])
    }

    @Test("A guest's set that fails after signing in doesn't hold up the account's")
    func setFailsAfterSignIn() async throws {
        let phone = try await guestPhone([1])
        phone.server.holds = true
        phone.server.setErrors = [.refused]
        phone.save(2)
        await phone.finishUntilHeld()
        try await phone.session.signIn(email: "ana@example.com", password: "password")
        await phone.turn()
        phone.save(7)
        phone.server.release()
        await phone.finish()
        #expect(phone.lists == [[7]])
    }

    @Test("A removal that fails after the connection returned or the app was opened again is repeated", arguments: [true, false])
    func removalFailsLate(opening: Bool) async throws {
        let phone = try await guestPhone([1])
        phone.server.holds = true
        phone.server.removeErrors = [.noAnswer]
        _ = phone.alerts.setOn(false)
        await phone.finishUntilHeld()
        #expect(phone.server.calls.last == .remove)
        try await fire(opening ? .opening : .connection, on: phone)
        phone.server.release()
        await phone.finish()
        #expect(phone.server.callCount == 3)
        #expect(phone.server.records.isEmpty)
        #expect(phone.alerts.farewell == .done(wasGuest: true))
    }

    @Test("A wait the server asks for counts whatever happened meanwhile")
    func busyLate() async throws {
        let phone = try await guestPhone([1])
        phone.server.holds = true
        phone.server.setErrors = [.busy(retryAfter: 86_400)]
        phone.save(2)
        await phone.finishUntilHeld()
        for event in [Event.opening, .connection] { try await fire(event, on: phone) }
        phone.server.release()
        await phone.finish()
        #expect(phone.server.callCount == 2)
        await phone.reopen(afterHours: 23)
        phone.alerts.connectionDidReturn()
        await phone.finish()
        #expect(phone.server.callCount == 2)
        await phone.reopen(afterHours: 1)
        #expect(phone.lists == [[1, 2]])
    }

    @Test("A set that arrives after its removal is removed again, two minutes later or at an opening after that", arguments: [true, false])
    func setArrivesLate(closedMeanwhile: Bool) async throws {
        let phone = try Phone()
        phone.server.isSlow = true
        await phone.continueAsGuest()
        phone.save(1)
        await phone.open()
        phone.server.isSlow = false
        _ = phone.alerts.setOn(false)
        await phone.finish()
        #expect(phone.server.calls == [.set(shows: [1]), .remove])
        phone.server.saveLate()
        #expect(phone.server.records.count == 1)
        // Too early: it could still be on its way.
        await phone.reopen()
        #expect(phone.server.callCount == 2)
        #expect(phone.alerts.farewell == .waitingForConnection(wasGuest: true))

        phone.clock.now += SeasonAlerts.secondRemovalDelay
        var last = phone
        if closedMeanwhile {
            last = try phone.relaunched()
            await last.open()
        } else {
            await phone.clock.longWaits.releaseAll()
            await phone.finish()
        }
        #expect(phone.server.records.isEmpty)
        #expect(last.keychain.saved?.toRemoveAgain == [])
        // Nobody saw that it was waiting if the app was closed.
        #expect(last.alerts.farewell == (closedMeanwhile ? nil : .done(wasGuest: true)))
        await last.reopen(afterHours: 1)
        #expect(phone.server.calls == [.set(shows: [1]), .remove, .remove])
    }

    @Test("Stopped with a set still out, its key is removed twice; with every set answered, once", arguments: [true, false])
    func stoppedWithSetOut(isAnswered: Bool) async throws {
        let phone = try Phone()
        phone.server.holds = !isAnswered
        await phone.continueAsGuestHeld(saving: 1)
        let again = try phone.relaunched()
        phone.server.holds = false
        await again.open()
        _ = again.alerts.setOn(false)
        await again.finish()
        await again.reopen(afterHours: 1)
        #expect(phone.server.calls.filter { $0 == .remove }.count == (isAnswered ? 1 : 2))
        #expect(again.keychain.saved?.unconfirmed == [])
    }

    @Test("Somebody signs out, or in and out again, while the tokens for a set are fetched: the list stays here", arguments: [true, false])
    func signInChangesBeforeSending(comesBack: Bool) async throws {
        let phone = try await accountPhone("ana", [1])
        let fetchesTokens = phone.server.fetchesTokens
        phone.server.fetchesTokens = {
            phone.server.fetchesTokens = fetchesTokens
            try? await phone.session.signOut()
            await phone.turn()
            if comesBack {
                try? await phone.session.signIn(email: "ana@example.com", password: "password")
                await phone.turn()
            }
        }
        phone.save(2)
        await phone.finish()
        if comesBack {
            // Signing out ended the old record.
            #expect(phone.lists == [[1, 2]])
            #expect(phone.server.sets.count == 2)
            #expect(phone.server.sets[1].deviceKey != phone.server.sets[0].deviceKey)
        } else {
            #expect(phone.server.calls == [.set(shows: [1]), .remove])
        }
        #expect(phone.keychain.saved?.unconfirmed == [])
    }

    @Test("A list isn't sent with the sign-in of an account Firebase has and the app doesn't know of yet", arguments: [true, false])
    func otherFirebaseUser(asGuest: Bool) async throws {
        let phone = try await asGuest ? guestPhone([1]) : accountPhone("ana", [1])
        phone.server.fetchesTokens = {
            phone.server.fetchesTokens = nil
            phone.auth.pendingReload = AuthSessionUser(uid: "uid-ben", email: "ben@example.com")
        }
        phone.save(2)
        await phone.finish()
        #expect(!phone.server.calls.contains(.set(shows: [1, 2])))
    }

    // MARK: - Google's registration

    @Test("Without a connection the registration is deleted when that returns, or at the next launch", arguments: [true, false])
    func registrationDeletedLater(atLaunch: Bool) async throws {
        let phone = try await accountPhone()
        phone.push.isOffline = true
        try await phone.signOut()
        #expect(phone.push.log == ["register", "unregister", "delete failed"])
        #expect(phone.server.records.isEmpty)
        var last = phone
        if atLaunch {
            last = try phone.relaunched()
            await last.open()
            #expect(last.push.log == ["delete"])
        } else {
            phone.push.isOffline = false
            phone.alerts.connectionDidReturn()
            await phone.finish()
            #expect(phone.push.log.suffix(2) == ["delete failed", "delete"])
        }
        let log = last.push.log
        await last.reopen(afterHours: 25)
        #expect(last.push.log == log)
        #expect(last.keychain.saved?.registrationToDelete == nil)
    }

    @Test("The next person isn't registered before the registration of the one before is deleted")
    func registrationOfTwoPeople() async throws {
        let phone = try await accountPhone("ana", [1])
        phone.push.isOffline = true
        try await phone.signOut()
        try await phone.signIn("ben")
        phone.save(7)
        await phone.finish()
        #expect(phone.server.records.isEmpty)
        #expect(phone.push.log.filter { $0 == "register" }.count == 1)
        phone.push.isOffline = false
        phone.push.registration = "fcm-2"
        phone.alerts.connectionDidReturn()
        await phone.finish()
        #expect(phone.push.log.suffix(2) == ["delete", "register"])
        #expect(phone.server.records.values.map(\.registration) == ["fcm-2"])
    }

    @Test("Turned on again before it could be deleted, the registration stays")
    func registrationKept() async throws {
        let phone = try await guestPhone([1])
        phone.push.isOffline = true
        phone.server.isOffline = true
        _ = phone.alerts.setOn(false)
        await phone.finish()
        _ = phone.alerts.setOn(true)
        await phone.finish()
        phone.push.isOffline = false
        phone.server.isOffline = false
        await phone.reopen()
        #expect(!phone.push.log.contains("delete"))
        #expect(phone.lists == [[1]])
        #expect(phone.server.records.count == 1)
    }

    @Test("Google is asked to delete a registration it may have made, but not when it never heard of the device", arguments: [true, false])
    func registrationNeverSeen(googleWasAsked: Bool) async throws {
        let phone = try Phone()
        phone.push.registration = googleWasAsked ? "fcm-1" : nil
        phone.push.isAnswered = false
        await phone.continueAsGuest()
        phone.save(1)
        await phone.open()
        #expect(phone.server.calls.isEmpty)
        _ = phone.alerts.setOn(false)
        await phone.finish()
        await phone.reopen()
        #expect(phone.push.log == ["register", "unregister"] + (googleWasAsked ? ["delete"] : []))
        #expect((phone.background.started, phone.background.ended) == (googleWasAsked ? (1, 1) : (0, 0)))
        #expect(phone.server.calls.isEmpty)
        #expect(phone.alerts.farewell == nil)
    }

    @Test("Apple's token doesn't reach Google once alerts are off")
    func appleTokenAfterUnregister() {
        var handedOver: [Data] = []
        let system = SeasonAlertsSystem { handedOver.append($0) }
        var announcements = 0
        system.willReachGoogle = { announcements += 1 }
        system.didRegister(deviceToken: Data([0]))
        system.register()
        system.didRegister(deviceToken: Data([1]))
        system.unregister()
        system.didRegister(deviceToken: Data([2]))
        #expect(handedOver == [Data([1])])
        #expect(announcements == 1)
    }

    @Test("A registration that failed is tried again when the connection returns, and one that worked isn't")
    func registersWhenConnected() async throws {
        let phone = try Phone()
        phone.push.registration = nil
        await phone.continueAsGuest()
        phone.save(1)
        await phone.open()
        phone.push.registration = "fcm-1"
        phone.alerts.connectionDidReturn()
        await phone.finish()
        #expect(phone.lists == [[1]])
        phone.alerts.connectionDidReturn()
        await phone.finish()
        #expect(phone.push.log == ["register", "register"])
    }

    @Test("Time in the background is asked for while something is being deleted, and only then")
    func background() async throws {
        let phone = try await accountPhone()
        phone.save(3)
        await phone.finish()
        #expect(phone.background.started == 0)
        try await phone.signOut()
        #expect(phone.server.records.isEmpty)
        #expect(phone.background.started > 0)
        #expect(phone.background.started == phone.background.ended)
    }

    // MARK: - A new key that has to wait

    @Test("While the server is too busy for a new key, the same person's old one goes on, and is replaced after that")
    func oldKeyStaysInUse() async throws {
        let phone = try await guestPhone([1])
        let old = phone.tag
        phone.server.isOffline = true
        _ = phone.alerts.setOn(false)
        await phone.finish()
        phone.server.isOffline = false
        phone.server.setErrors = [.busy(retryAfter: 86_400)]
        _ = phone.alerts.setOn(true)
        phone.alerts.connectionDidReturn()
        await phone.finish()
        await phone.reopen(afterHours: 1)
        #expect(!phone.server.calls.suffix(1).contains(.remove))
        #expect(phone.server.records.count == 1)
        #expect(phone.alerts.alertDidArrive(ready(1, to: old), at: phone.clock.now))
        await phone.reopen(afterHours: 24)
        #expect(phone.server.records.keys.first == phone.keychain.saved?.current?.value)
        #expect(phone.server.records.count == 1)
        #expect(phone.keychain.saved?.toRemove == [])
    }

    @Test("Off, or somebody else signing in, ends the old key at once, however long a new one has to wait", arguments: [true, false])
    func oldKeyEndsAtOnce(signsIn: Bool) async throws {
        let phone = try await guestPhone([1])
        phone.server.setErrors = [.busy(retryAfter: 86_400)]
        phone.save(2)
        await phone.finish()
        if signsIn {
            try await phone.signIn("ana")
            phone.save(7)
        } else {
            _ = phone.alerts.setOn(false)
        }
        await phone.finish()
        #expect(phone.server.records.isEmpty)
    }

    @Test("One odd row doesn't keep the other shows from getting alerts")
    func oddRows() async throws {
        let phone = try await guestPhone([])
        phone.save(1)
        phone.save(2, at: Date(timeIntervalSince1970: -5))
        phone.save(3, at: .distantPast)
        phone.save(4, at: Date(timeIntervalSince1970: .infinity))
        phone.save(0, -7, .max)
        await phone.finish()
        let shows = try #require(phone.server.sets.last).shows
        #expect(shows.map(\.id).sorted() == [1, 2, 3, 4])
        #expect(shows.allSatisfy { (0...9_007_199_254_740_991).contains($0.savedAtMilliseconds) })
        #expect(shows.first { $0.id == 3 }?.savedAtMilliseconds == 0)
    }

    // MARK: - Alerts that arrive

    @Test("A tap opens the show, or the Library, once")
    func tap() async throws {
        let phone = try await guestPhone()
        let tag = try #require(phone.tag)
        phone.alerts.alertWasTapped(ready(1, to: tag), at: phone.clock.now)
        #expect(phone.alerts.followTap() == .show(1, season: 2))
        #expect(phone.alerts.followTap() == nil)
        phone.alerts.alertWasTapped(SeasonAlert(data: ["kind": "several", "shows": "1,2", "to": tag]), at: phone.clock.now)
        #expect(phone.alerts.followTap() == .library)
        phone.alerts.alertWasTapped(SeasonAlert(data: ["show": "drop", "to": tag]), at: phone.clock.now)
        #expect(phone.alerts.followTap() == .library)
    }

    @Test("A tap that opened the app waits for the guest who left to come back")
    func tapWaits() async throws {
        let phone = try await guestPhone()
        try await phone.signOut()
        let again = try phone.relaunched()
        again.alerts.alertWasTapped(ready(1, to: phone.tag), at: phone.clock.now)
        await again.open()
        #expect(again.alerts.tap != nil)
        await again.continueAsGuest()
        #expect(again.alerts.followTap() == .show(1, season: 2))
    }

    @Test("A tap on one person's alert leads nowhere once another is signed in", arguments: [true, false])
    func tapForSomebodyElse(wasGuest: Bool) async throws {
        let phone = wasGuest ? try await guestPhone() : try await accountPhone()
        phone.alerts.alertWasTapped(ready(1, to: phone.tag), at: phone.clock.now)
        #expect(phone.alerts.tap != nil)
        if !wasGuest { try await phone.signOut() }
        try await phone.signIn("ben")
        #expect(phone.alerts.followTap() == nil)
        #expect(phone.alerts.tap == nil)
    }

    @Test("An alert for somebody else, or one that doesn't say, opens nothing and is no news", arguments: [true, false])
    func alertForSomebodyElse(wasGuest: Bool) async throws {
        let phone = wasGuest ? try await guestPhone() : try await accountPhone()
        let before = phone.tag
        // Kept by iOS although it was asked to clear it, or sent just before the change.
        if !wasGuest { try await phone.signOut() }
        try await phone.signIn("ben")
        phone.save(1)
        await phone.finish()
        for tag in [before, nil, "", "0123456789abcdef"] {
            phone.center.delivered = [(ready(1, to: tag), phone.clock.now)]
            await phone.alerts.didBecomeActive(isOpening: false)
            phone.alerts.alertWasTapped(ready(1, to: tag), at: phone.clock.now)
            #expect(!phone.alerts.alertDidArrive(ready(1, to: tag), at: phone.clock.now))
            #expect(phone.alerts.tap == nil)
            #expect(phone.alerts.arrived.isEmpty)
        }
        phone.alerts.alertWasTapped(ready(1, to: phone.tag), at: phone.clock.now)
        #expect(phone.alerts.followTap() == .show(1, season: 2))
    }

    @Test("The same person's alert still opens its show after alerts were turned off, and on again under a new key")
    func tapAfterNewKey() async throws {
        let phone = try await accountPhone()
        let before = phone.tag
        _ = phone.alerts.setOn(false)
        await phone.finish()
        phone.alerts.alertWasTapped(ready(1, to: before), at: phone.clock.now)
        #expect(phone.alerts.followTap() == .show(1, season: 2))
        _ = phone.alerts.setOn(true)
        await phone.finish()
        #expect(phone.tag != before)
        let again = try phone.relaunched()
        await again.open()
        again.alerts.alertWasTapped(ready(1, to: before), at: phone.clock.now)
        #expect(again.alerts.followTap() == .show(1, season: 2))
    }

    @Test("An alert that comes late, after signing out or turning alerts off, isn't shown")
    func lateAlert() async throws {
        let phone = try await accountPhone()
        let alert = ready(1, to: phone.tag)
        #expect(phone.alerts.alertDidArrive(alert, at: phone.clock.now))
        _ = phone.alerts.setOn(false)
        #expect(!phone.alerts.alertDidArrive(alert, at: phone.clock.now))
        _ = phone.alerts.setOn(true)
        try await phone.signOut()
        #expect(!phone.alerts.alertDidArrive(alert, at: phone.clock.now))
        phone.alerts.alertWasTapped(alert, at: phone.clock.now)
        #expect(phone.alerts.tap == nil)
    }

    @Test("Shows named in alerts are remembered for a week, shown, tapped or found on the lock screen, across launches")
    func arrivals() async throws {
        let phone = try await guestPhone()
        let start = phone.clock.now
        let tag = try #require(phone.tag)
        #expect(phone.alerts.alertDidArrive(ready(1, to: tag), at: start))
        phone.alerts.alertWasTapped(ready(2, to: tag), at: start)
        phone.center.delivered = [(SeasonAlert(data: ["kind": "several", "shows": "1,3", "to": tag]), start.addingTimeInterval(86_400))]
        let again = try phone.relaunched()
        await again.reopen(afterHours: 25)
        #expect(again.alerts.arrived == [
            1: ArrivedSeasonAlert(kind: .several, season: nil, arrivedAt: start.addingTimeInterval(86_400)),
            2: ArrivedSeasonAlert(kind: .ready, season: 2, arrivedAt: start),
            3: ArrivedSeasonAlert(kind: .several, season: nil, arrivedAt: start.addingTimeInterval(86_400))
        ])
        phone.center.delivered = []
        again.clock.now = start.addingTimeInterval(7 * 86_400 + 1)
        #expect(again.alerts.alertDidArrive(ready(4, to: tag), at: again.clock.now))
        #expect(again.alerts.arrived.keys.sorted() == [1, 3, 4])
    }

    // MARK: - New updates

    @Test("An alert is news until the show's page is opened, for seven days", arguments: [
        (0, "Season 2 is out", "Season 2 starts soon"), (1, "Season 2 is out", "Season 2 has started"),
        (6, "Season 2 is out", "Season 2 has started"), (7, nil, nil)
    ] as [(Int, String?, String?)])
    func news(days: Int, whenReady: String?, whenStarting: String?) {
        let zone = TimeZone(identifier: "America/New_York")!
        let arrived = Date(timeIntervalSince1970: 1_797_170_400)
        let now = arrived.addingTimeInterval(Double(days) * 86_400)
        func news(_ kind: SeasonAlert.Kind, season: Int? = 2, openedAt: Date? = nil) -> LibraryNews? {
            LibraryNews.arrived(
                ArrivedSeasonAlert(kind: kind, season: season, arrivedAt: arrived), about: Self.show(1), openedAt: openedAt,
                asOf: now, timeZone: zone
            )
        }
        #expect(news(.ready)?.caption == whenReady)
        #expect(news(.starts)?.caption == whenStarting)
        #expect(news(.several, season: nil)?.caption == (days < 7 ? "Has an update" : nil))
        #expect(news(.ready, openedAt: arrived.addingTimeInterval(-60))?.caption == whenReady)
        #expect(news(.ready, openedAt: arrived.addingTimeInterval(1)) == nil)
        #expect(LibraryNews.arrived(nil, about: Self.show(1), openedAt: nil, asOf: now, timeZone: zone) == nil)
    }

    @Test("A show an alert named is listed once, under New updates, until it is opened")
    func listedOnce() {
        let viewModel = LibraryViewModel()
        let shows = [1, 2].map {
            TrackedShow(id: $0, shelf: .waiting, addedAt: .now, updatedAt: .now, name: "Show \($0)", posterPath: nil, overview: "")
        }
        viewModel.seed([:], tracked: shows)
        viewModel.arrivedAlerts = [
            1: ArrivedSeasonAlert(kind: .ready, season: 3, arrivedAt: .now), 9: ArrivedSeasonAlert(kind: .ready, season: 1, arrivedAt: .now)
        ]
        let sections = viewModel.guideSections
        #expect(sections.first?.group == .newUpdates)
        #expect(sections.first?.items.map(\.id) == [1])
        #expect(sections.first?.items.first?.release == "Season 3 is out")
        #expect(sections.flatMap(\.items).map(\.id).sorted() == [1, 2])
        viewModel.showWasOpened(1)
        #expect(!viewModel.guideSections.contains { $0.group == .newUpdates })
    }

    @Test("A season that was moved, or lost its date, after its alert isn't said to have started", arguments: [
        (nil, true, false), (20, true, false), (1, true, true), (-1, true, true), (20, false, true), (nil, false, true)
    ] as [(Int?, Bool, Bool)])
    func movedAfterAlert(startsIn days: Int?, checkedSince: Bool, isNews: Bool) {
        let now = Date.now
        let arrived = now.addingTimeInterval(-3 * 86_400)
        let firstDay = days.flatMap { Self.airDate(daysFromToday: $0, now: now) }
        let show = Self.show(1, startsOn: firstDay, checkedAt: checkedSince ? now.addingTimeInterval(-60) : arrived.addingTimeInterval(-60))
        let viewModel = LibraryViewModel()
        let saved = TrackedShow(id: 1, shelf: .waiting, addedAt: .now, updatedAt: .now, name: "Show 1", posterPath: nil, overview: "")
        viewModel.seed([1: LibraryReadinessEntry(
            show: show, completedSeasons: [], latestCompletedOn: nil, seasonsVerifiedAt: nil, lastCheckedAt: now,
            savedState: .notYet, savedRelease: ""
        )], tracked: [saved])
        viewModel.arrivedAlerts = [1: ArrivedSeasonAlert(kind: .starts, season: 2, arrivedAt: arrived)]
        let news = viewModel.guideSections.first { $0.group == .newUpdates }?.items.first
        #expect((news != nil) == isNews)
        if days == nil || days == 20 { #expect(news?.release == (isNews ? "Season 2 has started" : nil)) }
        // Every episode being out is another matter.
        viewModel.arrivedAlerts = [1: ArrivedSeasonAlert(kind: .ready, season: 1, arrivedAt: arrived)]
        #expect(viewModel.guideSections.first?.group == .newUpdates)
    }

    /// An air date as TMDB gives it: midnight UTC, here counted from the person's own today. Adding
    /// days to the time now would be a day off in the evening west of Greenwich.
    private static func airDate(daysFromToday days: Int, now: Date) -> Date? {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        let today = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: now)
        return utc.date(from: today).flatMap { utc.date(byAdding: .day, value: days, to: $0) }
    }

    private static func show(_ id: Int, startsOn firstDay: Date? = nil, checkedAt: Date? = nil) -> Show {
        Show(
            id: id, name: "Show \(id)", posterPath: nil, overview: "", genres: [], status: nil, lastAirDate: nil,
            nextEpisodeAirDate: nil, airedEpisodeCount: nil, seasons: [
                ShowSeason(seasonNumber: 1, name: "Season 1", airDate: .now.addingTimeInterval(-400 * 86_400), episodeCount: 8),
                ShowSeason(seasonNumber: 2, name: "Season 2", airDate: firstDay, episodeCount: nil)
            ], evidenceFetchedAt: checkedAt
        )
    }

    private func ready(_ id: Int, to tag: String?) -> SeasonAlert {
        var data = ["kind": "ready", "show": String(id), "season": "2"]
        data["to"] = tag
        return SeasonAlert(data: data)
    }
}

private extension SeasonAlertsTestPhone {
    /// Up to a first set that the server is holding.
    func continueAsGuestHeld(saving id: Int) async {
        session.continueAsGuest()
        await turn()
        save(id)
        await alerts.didBecomeActive(isOpening: true)
        alerts.isInAppDidChange(true)
        await finishUntilHeld()
    }
}

@MainActor
private final class HeldDeletion: AccountDeleting {
    private var gate: CheckedContinuation<Void, Never>?
    var isHeld: Bool { gate != nil }

    @MainActor func deleteAccount(idToken _: String) async throws {
        await withCheckedContinuation { gate = $0 }
    }

    func release() { gate?.resume() }
}

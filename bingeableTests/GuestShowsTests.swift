import CoreData
import Foundation
import SQLite3
import SwiftData
import SwiftUI
import Testing
import UIKit
@testable import bingeable

/// Shows saved without an account, once someone signs in: added to the account or deleted, in one
/// save, on a real library file.
@MainActor
struct GuestShowsTests {
    private let uid = "uid-a"

    // MARK: - Adding

    @Test("Adding gives the account the shows it lacks, and leaves its own copies as they are")
    func add() async throws {
        let device = try Device()
        try device.insert(1, .watching, day: 2)
        try device.insert(2, .finished, day: 9)
        let sync = MockLibrarySyncService()
        sync.seedRemote([Device.tracked(2, .waiting, day: 1), Device.tracked(3, .waiting, day: 1)], for: uid)
        let store = try await device.signIn(uid, sync: sync)

        let shows = try #require(store.askAboutGuestShows())
        #expect(shows.count == 2)
        store.addGuestShows(shows)
        #expect(store.failedChange == nil)
        #expect(try device.saved() == [
            Saved(uid, 1, .watching, "pendingAdd", day: 2), Saved(uid, 2, .waiting, "pendingAdd", day: 1),
            Saved(uid, 3, .waiting, "confirmed", day: 1)
        ])

        #expect(await ProfileTestSupport.waitUntil { store.items.allSatisfy { $0.cloudSyncState == "confirmed" } })
        #expect(sync.remoteByUser[uid] == [
            1: Device.tracked(1, .watching, day: 2), 2: Device.tracked(2, .waiting, day: 1),
            3: Device.tracked(3, .waiting, day: 1)
        ])
        // Also show 2, as the account may have lost it since it was read.
        #expect(Set(sync.snapshot().upsertCalls.map(\.showID)) == [1, 2])
    }

    @Test("Rows without a proper scope are a guest's too, each show counts once, and its newest row is the one added")
    func olderRows() async throws {
        let old = try Device()
        try old.insert(1, .waiting, day: 3, scope: "guest")
        try old.insert(1, .finished, day: 5, scope: "")
        try old.insert(1, .waiting, day: 4, scope: "  ")
        try old.insert(2, .watching, day: 1, scope: "signed_out")
        try old.insert(3, .watching, day: 1, scope: " ")
        let device = try old.relaunched(clearingKeys: ["#1", " #3"])
        let store = try await device.signIn(uid, sync: MockLibrarySyncService())

        let shows = try #require(store.askAboutGuestShows())
        #expect(shows.count == 3)
        store.addGuestShows(shows)
        #expect(try device.saved() == [
            Saved(uid, 1, .finished, "pendingAdd", day: 5), Saved(uid, 2, .watching, "pendingAdd", day: 1),
            Saved(uid, 3, .watching, "pendingAdd", day: 1)
        ])
        #expect(try device.savedKeys() == ["uid-a#1", "uid-a#2", "uid-a#3"])
    }

    @Test("A show the account was about to lose comes back as the guest had it", arguments: [2, 20])
    func pendingRemoval(guestDay: Int) async throws {
        let device = try Device()
        try device.insert(1, .finished, day: guestDay)
        try device.insert(1, .waiting, day: 10, addedDay: 1, scope: uid, state: "pendingRemoval")
        let sync = MockLibrarySyncService()
        sync.seedRemote([Device.tracked(1, .waiting, day: 1)], for: uid)
        let store = try await device.signIn(uid, sync: sync, paused: true)
        #expect(store.items.isEmpty)
        #expect(store.askAboutGuestShows() == nil)
        // Offline, so that the removal is still waiting.
        sync.offline = true
        store.setUploadsPaused(scopeID: nil)
        store.addGuestShows(try #require(store.askAboutGuestShows()))
        #expect(try device.saved() == [
            Saved(uid, 1, .finished, "pendingAdd", day: max(guestDay, 10), addedDay: 1)
        ])
        #expect(try device.savedKeys() == ["uid-a#1"])

        sync.offline = false
        store.reconnect(scopeID: uid)
        #expect(await ProfileTestSupport.waitUntil { store.items.first?.cloudSyncState == "confirmed" })
        #expect(sync.remoteByUser[uid]?[1]?.shelf == .finished)
    }

    @Test("A show the account has an unsent change to, but no longer the show, isn't lost")
    func pendingEdit() async throws {
        let device = try Device()
        try device.insert(1, .finished, day: 2)
        try device.insert(1, .watching, day: 10, scope: uid, state: "pendingEdit")
        let sync = MockLibrarySyncService()
        let store = try await device.signIn(uid, sync: sync, paused: true)
        sync.offline = true
        store.setUploadsPaused(scopeID: nil)
        store.addGuestShows(try #require(store.askAboutGuestShows()))
        #expect(try device.saved() == [Saved(uid, 1, .watching, "pendingAdd", day: 10)])

        sync.offline = false
        store.reconnect(scopeID: uid)
        #expect(await ProfileTestSupport.waitUntil { sync.remoteByUser[uid] == [1: Device.tracked(1, .watching, day: 10)] })
        #expect(await ProfileTestSupport.waitUntil { store.items.first?.cloudSyncState == "confirmed" })
    }

    /// A guest's show the account has too, or had when it was last read, added while offline.
    private func addShowInBoth(
        accountState: String, accountShelf: LibraryShelf = .waiting, accountDay: Int = 3
    ) async throws -> (device: Device, sync: MockLibrarySyncService, store: LibraryStore) {
        let device = try Device()
        try device.insert(1, .finished, day: 5)
        let sync = MockLibrarySyncService()
        sync.seedRemote([Device.tracked(1, .waiting, day: 3)], for: uid)
        let store = try await device.signIn(uid, sync: sync, paused: true)
        if accountState != "confirmed" {
            try device.delete(1)
            try device.insert(1, .finished, day: 5)
            try device.insert(1, accountShelf, day: accountDay, addedDay: 3, scope: uid, state: accountState)
            store.refresh()
        }
        sync.offline = true
        store.setUploadsPaused(scopeID: nil)
        store.addGuestShows(try #require(store.askAboutGuestShows()))
        #expect(store.failedChange == nil)
        return (device, sync, store)
    }

    @Test("A show in both lists isn't lost when the account no longer has it", arguments: [false, true])
    func accountLostTheShow(afterRelaunch: Bool) async throws {
        let before = try await addShowInBoth(accountState: "confirmed")
        let device = afterRelaunch ? try before.device.relaunched() : before.device
        let sync = afterRelaunch ? MockLibrarySyncService() : before.sync
        sync.seedRemote([], for: uid)
        sync.offline = false
        let store = afterRelaunch ? try await device.signIn(uid, sync: sync) : before.store
        if !afterRelaunch { store.reconnect(scopeID: uid) }
        #expect(await ProfileTestSupport.waitUntil {
            sync.remoteByUser[uid]?.isEmpty == false && store.items.first?.cloudSyncState == "confirmed"
        })
        #expect(sync.remoteByUser[uid] == [1: Device.tracked(1, .waiting, day: 3)])
        #expect(try device.saved() == [Saved(uid, 1, .waiting, "confirmed", day: 3)])
        withExtendedLifetime(before) {}
    }

    @Test(
        "A show in both lists is a guest's again when the account turns out to be gone",
        arguments: ["confirmed", "pendingCreate", "pendingEdit", "pendingRemoval", "pendingAddRemoval"], [true, false]
    )
    func inBothThenAccountDeleted(accountState: String, atNextLaunch: Bool) async throws {
        let (device, _, store) = try await addShowInBoth(accountState: accountState)
        let last = atNextLaunch ? try device.relaunched() : device
        if atNextLaunch {
            try LibraryMerge.removeRows(ofDeletedAccounts: [uid], requestedHere: [], from: last.container.mainContext)
        } else {
            store.setActiveScope("guest")
            #expect(store.removeAllRows(ofAccount: uid, wasDeletedHere: false))
        }
        // One the account was about to lose was added as the guest had it.
        let wasRemoved = ["pendingRemoval", "pendingAddRemoval"].contains(accountState)
        #expect(try last.saved() == [Saved("guest", 1, wasRemoved ? .finished : .waiting, nil, day: wasRemoved ? 5 : 3, addedDay: 3)])
    }

    @Test("A show in both lists that is removed after adding is gone everywhere")
    func inBothThenRemoved() async throws {
        let (device, sync, store) = try await addShowInBoth(accountState: "confirmed")
        store.remove(showID: 1)
        sync.offline = false
        store.reconnect(scopeID: uid)
        #expect(await ProfileTestSupport.waitUntil { try! device.saved().isEmpty })
        #expect(sync.remoteByUser[uid]?.isEmpty == true)
        #expect(store.items.isEmpty)
    }

    @Test("A show in both lists stays exactly as the account has it")
    func inBothUnchanged() async throws {
        let (device, sync, store) = try await addShowInBoth(accountState: "confirmed")
        #expect(store.trackedShow(for: 1) == Device.tracked(1, .waiting, day: 3))
        sync.offline = false
        store.setUploadsPaused(scopeID: nil)
        store.reconnect(scopeID: uid)
        #expect(await ProfileTestSupport.waitUntil { store.items.first?.cloudSyncState == "confirmed" })
        #expect(sync.remoteByUser[uid] == [1: Device.tracked(1, .waiting, day: 3)])
        #expect(try device.saved() == [Saved(uid, 1, .waiting, "confirmed", day: 3)])
    }

    @Test("An unsent move of a show in both lists still reaches the account")
    func inBothWithUnsentMove() async throws {
        let (device, sync, store) = try await addShowInBoth(accountState: "pendingEdit", accountShelf: .watching, accountDay: 10)
        #expect(store.shelf(for: 1) == .watching)
        sync.offline = false
        store.reconnect(scopeID: uid)
        #expect(await ProfileTestSupport.waitUntil {
            sync.remoteByUser[uid]?[1]?.shelf == .watching && store.items.first?.cloudSyncState == "confirmed"
        })
        #expect(sync.remoteByUser[uid]?[1]?.updatedAt == Device.day(10))
        #expect(try device.saved() == [Saved(uid, 1, .watching, "confirmed", day: 10, addedDay: 3)])
    }

    @Test("A show removed and saved again before adding is kept, on the shelf the account has it on")
    func inBothSavedAgain() async throws {
        let device = try Device()
        try device.insert(1, .finished, day: 5)
        let sync = MockLibrarySyncService()
        sync.seedRemote([Device.tracked(1, .waiting, day: 3)], for: uid)
        let store = try await device.signIn(uid, sync: sync, paused: true)
        sync.offline = true
        store.remove(showID: 1)
        store.upsert(show: Device.show(1), shelf: .watching)
        #expect(store.items.first?.cloudSyncState == "pendingCreate")
        store.setUploadsPaused(scopeID: nil)
        store.addGuestShows(try #require(store.askAboutGuestShows()))
        #expect(store.shelf(for: 1) == .watching)

        sync.offline = false
        store.reconnect(scopeID: uid)
        #expect(await ProfileTestSupport.waitUntil { store.items.first?.cloudSyncState == "confirmed" })
        #expect(sync.remoteByUser[uid] == [1: Device.tracked(1, .waiting, day: 3)])
        #expect(store.trackedShow(for: 1) == Device.tracked(1, .waiting, day: 3))
    }

    @Test("A show never counts as changed before it was added, which the account would refuse", arguments: [nil, "pendingRemoval"])
    func datesInOrder(accountState: String?) async throws {
        let device = try Device()
        try device.insert(1, .finished, day: 2, addedDay: 5)
        if accountState != nil { try device.insert(1, .waiting, day: 3, scope: uid, state: accountState) }
        let sync = MockLibrarySyncService()
        let store = try await device.signIn(uid, sync: sync, paused: true)
        sync.offline = true
        store.setUploadsPaused(scopeID: nil)
        store.addGuestShows(try #require(store.askAboutGuestShows()))
        #expect(try device.saved() == [Saved(uid, 1, .finished, "pendingAdd", day: 5, addedDay: accountState == nil ? 5 : 3)])
    }

    @Test("Whether the account has a show is read again when it is added")
    func accountRowNotSeenYet() async throws {
        let device = try Device()
        try device.insert(1, .finished, day: 5)
        let store = try await device.signIn(uid, sync: MockLibrarySyncService())
        let shows = try #require(store.askAboutGuestShows())
        try device.insert(1, .waiting, day: 1, scope: uid, state: "confirmed")
        #expect(store.items.isEmpty)
        store.addGuestShows(shows)
        #expect(try device.saved() == [Saved(uid, 1, .waiting, "pendingAdd", day: 1)])
    }

    @Test("Shows that couldn't be sent are sent when the connection is back or the app is opened again")
    func sentLater() async throws {
        let device = try Device()
        try device.insert(1, .watching, day: 2)
        let sync = MockLibrarySyncService()
        let store = try await device.signIn(uid, sync: sync)
        sync.offline = true
        store.addGuestShows(try #require(store.askAboutGuestShows()))
        #expect(await ProfileTestSupport.waitUntil { sync.failedCalls > 0 })

        sync.offline = false
        try await Task.sleep(for: .milliseconds(50))
        #expect(sync.remoteByUser[uid] == nil)
        // What the app does at both moments.
        store.retryAccountLoad()
        #expect(await ProfileTestSupport.waitUntil { store.items.first?.cloudSyncState == "confirmed" })
        #expect(sync.remoteByUser[uid]?.keys.sorted() == [1])
        #expect(sync.snapshot().fetchCalls.count == 1)
    }

    @Test("A copy that reaches the account in the meantime wins, older or newer", arguments: [1, 9], [true, false])
    func accountCopyAppears(day: Int, foundByReading: Bool) async throws {
        let device = try Device()
        try device.insert(1, .finished, day: 5)
        let sync = MockLibrarySyncService()
        let store = try await device.signIn(uid, sync: sync)
        sync.offline = true
        store.addGuestShows(try #require(store.askAboutGuestShows()))
        #expect(await ProfileTestSupport.waitUntil { sync.failedCalls > 0 })
        #expect(try device.saved() == [Saved(uid, 1, .finished, "pendingAdd", day: 5)])

        let other = Device.tracked(1, .watching, day: day)
        sync.seedRemote([other], for: uid)
        sync.offline = false
        if foundByReading { store.reconnect(scopeID: uid) } else { store.setUploadsPaused(scopeID: nil) }
        #expect(await ProfileTestSupport.waitUntil { store.trackedShow(for: 1) == other })
        #expect(sync.remoteByUser[uid] == [1: other])
        #expect(try device.saved() == [Saved(uid, 1, .watching, "confirmed", day: day)])
        #expect(sync.snapshot().upsertCalls.isEmpty == foundByReading)
    }

    @Test("An added show that is moved before it was sent still gives way to the account's own, but one that is removed is gone", arguments: [true, false])
    func changedBeforeSending(removes: Bool) async throws {
        let device = try Device()
        try device.insert(1, .finished, day: 5)
        let sync = MockLibrarySyncService()
        let store = try await device.signIn(uid, sync: sync)
        sync.offline = true
        store.addGuestShows(try #require(store.askAboutGuestShows()))
        if removes { store.remove(showID: 1) } else { store.move(showID: 1, to: .watching) }
        #expect(try device.saved().first?.state == (removes ? "pendingAddRemoval" : "pendingAdd"))

        sync.seedRemote([Device.tracked(1, .waiting, day: 6)], for: uid)
        sync.offline = false
        store.reconnect(scopeID: uid)
        #expect(await ProfileTestSupport.waitUntil {
            sync.remoteByUser[uid]?[1]?.shelf == (removes ? nil : .waiting) && store.shelf(for: 1) == (removes ? nil : .waiting)
        })
        if !removes { #expect(sync.remoteByUser[uid] == [1: Device.tracked(1, .waiting, day: 6)]) }
    }

    @Test("A move isn't lost when the show had reached the account without an answer, or before the answer came", arguments: [true, false])
    func movedAfterSending(answerIsLost: Bool) async throws {
        let device = try Device()
        try device.insert(1, .finished, day: 5)
        let sync = MockLibrarySyncService()
        let store = try await device.signIn(uid, sync: sync)
        var isHeld = true
        if answerIsLost { sync.offline = true } else {
            sync.beforeWriteReturns = { while isHeld { try? await Task.sleep(for: .milliseconds(1)) } }
        }
        store.addGuestShows(try #require(store.askAboutGuestShows()))
        if answerIsLost {
            #expect(await ProfileTestSupport.waitUntil { sync.failedCalls > 0 })
            sync.seedRemote([Device.tracked(1, .finished, day: 5)], for: uid)
        } else {
            #expect(await ProfileTestSupport.waitUntil { sync.snapshot().upsertCalls.count == 1 })
        }
        store.move(showID: 1, to: .watching)
        #expect(try device.saved().first?.state == "pendingAdd")
        sync.offline = false
        isHeld = false
        if answerIsLost { store.reconnect(scopeID: uid) }
        #expect(await ProfileTestSupport.waitUntil {
            sync.remoteByUser[uid]?[1]?.shelf == .watching && store.items.first?.cloudSyncState == "confirmed"
        })
        #expect(sync.snapshot().upsertCalls.count == (answerIsLost ? 1 : 2))
    }

    @Test("Moved after a send whose answer was lost, the show keeps the move when the next launch reads the account's older copy")
    func movedBeforeNextLaunch() async throws {
        let device = try Device()
        try device.insert(1, .watching, day: 6, addedDay: 5, scope: uid, state: "pendingAdd")
        let sync = MockLibrarySyncService()
        sync.seedRemote([Device.tracked(1, .finished, day: 5)], for: uid)
        let store = try await device.signIn(uid, sync: sync)
        #expect(store.items.first?.shelf == .watching)
        #expect(await ProfileTestSupport.waitUntil {
            sync.remoteByUser[uid]?[1]?.shelf == .watching && store.items.first?.cloudSyncState == "confirmed"
        })
    }

    @Test("A show is only added to an account that lacks it")
    func mutation() {
        let mine = Device.tracked(1, .finished, day: 5)
        #expect(LibraryMutation.add(mine).result(against: nil) == mine)
        for day in [1, 9] {
            let theirs = Device.tracked(1, .waiting, day: day)
            #expect(LibraryMutation.add(mine).result(against: theirs) == theirs)
        }
        // Moved since it was sent, and since the answer to that was lost.
        var moved = mine
        (moved.shelf, moved.updatedAt) = (.watching, Device.day(6))
        #expect(LibraryMutation.add(moved).result(against: mine) == moved)
        #expect(LibraryMutation.add(mine).result(against: moved) == moved)
        #expect(LibraryMutation.add(mine).showID == 1)
    }

    // MARK: - Starting fresh

    @Test("Starting fresh deletes the shows that were counted, and nothing else")
    func delete() async throws {
        let device = try Device()
        try device.insert(1, .watching, day: 2)
        try device.insert(1, .watching, day: 1, scope: "")
        try device.insert(2, .finished, day: 2)
        try device.insert(2, .waiting, day: 1, scope: "uid-b", state: "pendingEdit")
        let sync = MockLibrarySyncService()
        sync.seedRemote([Device.tracked(2, .waiting, day: 1)], for: uid)
        let store = try await device.signIn(uid, sync: sync)

        let shows = try #require(store.askAboutGuestShows())
        #expect(shows.count == 2)
        store.deleteGuestShows(shows)
        #expect(store.failedChange == nil)
        #expect(try device.saved() == [
            Saved(uid, 2, .waiting, "confirmed", day: 1), Saved("uid-b", 2, .waiting, "pendingEdit", day: 1)
        ])
        try await Task.sleep(for: .milliseconds(50))
        #expect(sync.snapshot().upsertCalls.isEmpty && sync.snapshot().removeCalls.isEmpty)
    }

    @Test("If the shows aren't the ones that were counted, neither answer does anything, and it is asked again", arguments: [true, false], [true, false])
    func otherShows(adds: Bool, isOneMore: Bool) async throws {
        let device = try Device()
        try device.insert(1, .watching, day: 2)
        try device.insert(2, .finished, day: 2)
        let store = try await device.signIn(uid, sync: MockLibrarySyncService())
        let shows = try #require(store.askAboutGuestShows())
        if isOneMore { try device.insert(7, .waiting, day: 3) } else { try device.delete(2) }
        let before = try device.saved()
        var cleared = 0
        store.didClearGuestShows = { _ in cleared += 1 }

        if adds { store.addGuestShows(shows) } else { store.deleteGuestShows(shows) }
        #expect(try device.saved() == before)
        #expect(store.failedChange == nil)
        #expect(cleared == 0)

        let again = try #require(store.askAboutGuestShows())
        #expect(again.count == (isOneMore ? 3 : 1))
        if adds { store.addGuestShows(again) } else { store.deleteGuestShows(again) }
        #expect(try !device.saved().contains { $0.scopeID == "guest" })
        #expect(cleared == 1)
    }

    // MARK: - The account is deleted before they were sent

    @Test(
        "Shows that never reached a deleted account are a guest's again, unless it was deleted from this device",
        arguments: [true, false], [true, false]
    )
    func accountDeleted(wasDeletedHere: Bool, inTheLibraryInUse: Bool) async throws {
        let device = try Device()
        try device.insert(1, .watching, day: 2)
        let sync = MockLibrarySyncService()
        let store = try await device.signIn(uid, sync: sync)
        sync.offline = true
        store.addGuestShows(try #require(store.askAboutGuestShows()))
        #expect(try device.saved() == [Saved(uid, 1, .watching, "pendingAdd", day: 2)])
        store.setActiveScope("guest")
        try device.insert(2, .waiting, day: 5, scope: uid, state: "pendingAdd")
        try device.insert(2, .finished, day: 1)
        try device.insert(6, .finished, day: 1)
        try device.insert(6, .waiting, day: 5, scope: uid, state: "pendingAdd")
        try device.insert(3, .waiting, day: 5, scope: uid, state: "confirmed")
        try device.insert(4, .waiting, day: 5, scope: uid, state: "pendingCreate")
        try device.insert(5, .waiting, day: 5, scope: "uid-b", state: "pendingAdd")

        if inTheLibraryInUse {
            #expect(store.removeAllRows(ofAccount: uid, wasDeletedHere: wasDeletedHere))
        } else {
            try LibraryMerge.removeRows(
                ofDeletedAccounts: [uid, "uid-c"], requestedHere: wasDeletedHere ? [uid] : ["uid-c"],
                from: device.container.mainContext
            )
            store.refresh()
        }
        let kept = [
            Saved("guest", 2, .finished, nil, day: 1), Saved("guest", 6, .finished, nil, day: 1),
            Saved("uid-b", 5, .waiting, "pendingAdd", day: 5)
        ]
        #expect(try device.saved() == (wasDeletedHere ? [] : [Saved("guest", 1, .watching, nil, day: 2)]) + kept)
        #expect(try device.savedKeys() == (wasDeletedHere ? [] : ["guest#1"]) + ["guest#2", "uid-b#5", "guest#6"])
        #expect(store.items.map(\.showID).sorted() == (wasDeletedHere ? [2, 6] : [1, 2, 6]))

        // The next account is asked about them like about any other guest's shows.
        store.setActiveScope("uid-c")
        #expect(await ProfileTestSupport.waitUntil { store.canClearGuestShows || sync.failedCalls > 0 })
        sync.offline = false
        store.reconnect(scopeID: "uid-c")
        #expect(await ProfileTestSupport.waitUntil { store.canClearGuestShows })
        #expect(store.askAboutGuestShows()?.count == (wasDeletedHere ? 2 : 3))
    }

    enum Change: CaseIterable { case move, saveAgain, removeAndSaveAgain, remove, addOverRemoval }

    @Test(
        "An added show that was changed before it was sent is a guest's again too, but not one that was removed",
        arguments: Change.allCases, [true, false]
    )
    func changedThenAccountDeleted(_ change: Change, atNextLaunch: Bool) async throws {
        let device = try Device()
        try device.insert(1, .waiting, day: 2)
        if change == .addOverRemoval { try device.insert(1, .finished, day: 3, scope: uid, state: "pendingRemoval") }
        let sync = MockLibrarySyncService()
        let store = try await device.signIn(uid, sync: sync, paused: true)
        sync.offline = true
        store.setUploadsPaused(scopeID: nil)
        store.addGuestShows(try #require(store.askAboutGuestShows()))
        switch change {
        case .move: store.move(showID: 1, to: .watching)
        case .saveAgain: store.upsert(show: Device.show(1), shelf: .watching)
        case .removeAndSaveAgain:
            store.remove(showID: 1)
            store.upsert(show: Device.show(1), shelf: .watching)
        case .remove: store.remove(showID: 1)
        case .addOverRemoval: break
        }
        // Read again meanwhile, as when the app comes back.
        sync.offline = false
        sync.beforeWriteReturns = nil
        store.setUploadsPaused(scopeID: uid)
        store.reconnect(scopeID: uid)
        #expect(await ProfileTestSupport.waitUntil { sync.snapshot().fetchCalls.count == 2 })
        try await Task.sleep(for: .milliseconds(20))

        let last = atNextLaunch ? try device.relaunched() : device
        if atNextLaunch {
            try LibraryMerge.removeRows(ofDeletedAccounts: [uid], requestedHere: [], from: last.container.mainContext)
        } else {
            store.setActiveScope("guest")
            #expect(store.removeAllRows(ofAccount: uid, wasDeletedHere: false))
        }
        let saved = try last.saved()
        #expect(saved.map(\.scopeID) == (change == .remove ? [] : ["guest"]))
        #expect(saved.first?.shelf == (change == .remove ? nil : change == .addOverRemoval ? .waiting : .watching))
        #expect(saved.first?.state == nil)
        #expect(sync.snapshot().upsertCalls.isEmpty)
    }

    @Test("An added show that reached the account goes with it, also if it was moved since", arguments: [true, false])
    func sentThenAccountDeleted(movedWhileSending: Bool) async throws {
        let device = try Device()
        try device.insert(1, .waiting, day: 2)
        let sync = MockLibrarySyncService()
        let store = try await device.signIn(uid, sync: sync)
        var isHeld = movedWhileSending
        sync.beforeWriteReturns = { while isHeld { try? await Task.sleep(for: .milliseconds(1)) } }
        store.addGuestShows(try #require(store.askAboutGuestShows()))
        #expect(await ProfileTestSupport.waitUntil { sync.snapshot().upsertCalls.count == 1 })
        if !movedWhileSending {
            #expect(await ProfileTestSupport.waitUntil { store.items.first?.cloudSyncState == "confirmed" })
        }
        // The answer to the first one still comes. The move doesn't get through.
        sync.offline = true
        store.move(showID: 1, to: .watching)
        isHeld = false
        #expect(await ProfileTestSupport.waitUntil { sync.failedCalls > 0 })
        #expect(try device.saved().first?.state == "pendingEdit")
        store.setActiveScope("guest")
        #expect(store.removeAllRows(ofAccount: uid, wasDeletedHere: false))
        #expect(try device.saved().isEmpty)
    }

    @Test("Deleting the account on this device takes a changed show too, as its sheet says")
    func changedThenDeletedHere() async throws {
        let device = try Device()
        try device.insert(1, .waiting, day: 2)
        let sync = MockLibrarySyncService()
        let store = try await device.signIn(uid, sync: sync)
        sync.offline = true
        store.addGuestShows(try #require(store.askAboutGuestShows()))
        store.move(showID: 1, to: .watching)
        store.setActiveScope("guest")
        #expect(store.removeAllRows(ofAccount: uid, wasDeletedHere: true))
        #expect(try device.saved().isEmpty)
    }

    @Test("Of the same show from two deleted accounts, only the one changed last is a guest's again")
    func twoAccountsDeleted() throws {
        let device = try Device()
        for id in 1...6 {
            try device.insert(id, .finished, day: id % 2 == 0 ? 9 : 5, scope: uid, state: "pendingAdd")
            try device.insert(id, .waiting, day: 7, scope: "uid-b", state: "pendingAdd")
        }
        try LibraryMerge.removeRows(ofDeletedAccounts: [uid, "uid-b"], requestedHere: [], from: device.container.mainContext)
        #expect(try device.saved() == (1...6).map {
            $0 % 2 == 0 ? Saved("guest", $0, .finished, nil, day: 9) : Saved("guest", $0, .waiting, nil, day: 7)
        })
    }

    @Test("An account that is gone while its shows are being sent stops the sending, not the app", arguments: [true, false])
    func goneWhileSending(wasDeletedHere: Bool) async throws {
        let device = try Device()
        for id in 1...4 { try device.insert(id, .watching, day: 2) }
        let sync = MockLibrarySyncService()
        let store = try await device.signIn(uid, sync: sync)
        var isHeld = true
        sync.beforeWriteReturns = { while isHeld { try? await Task.sleep(for: .milliseconds(1)) } }
        store.addGuestShows(try #require(store.askAboutGuestShows()))
        #expect(await ProfileTestSupport.waitUntil { sync.snapshot().upsertCalls.count == 1 })
        store.setActiveScope("guest")
        #expect(store.removeAllRows(ofAccount: uid, wasDeletedHere: wasDeletedHere))
        isHeld = false
        try await Task.sleep(for: .milliseconds(100))
        #expect(sync.snapshot().upsertCalls.count == 1)
        #expect(store.items.count == (wasDeletedHere ? 0 : 4))
    }

    @Test("A show that comes and goes in the account while another is being sent isn't sent")
    func removedWhileSending() async throws {
        let device = try Device()
        for id in 1...3 { try device.insert(id, .watching, day: 9 - id) }
        let sync = MockLibrarySyncService()
        let store = try await device.signIn(uid, sync: sync)
        store.setLiveLibraryVisible(true, for: UUID())
        #expect(await ProfileTestSupport.waitUntil { !sync.observations.isEmpty })
        sync.send([])
        #expect(await ProfileTestSupport.waitUntil { store.canClearGuestShows })
        var isHeld = true
        sync.beforeWriteReturns = { while isHeld { try? await Task.sleep(for: .milliseconds(1)) } }
        store.addGuestShows(try #require(store.askAboutGuestShows()))
        #expect(await ProfileTestSupport.waitUntil { sync.snapshot().upsertCalls.map(\.showID) == [1] })
        sync.send([Device.tracked(2, .waiting, day: 1)])
        sync.send([])
        #expect(await ProfileTestSupport.waitUntil { store.items.map(\.showID).sorted() == [1, 3] })
        isHeld = false
        #expect(await ProfileTestSupport.waitUntil { sync.snapshot().upsertCalls.count > 1 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(sync.snapshot().upsertCalls.map(\.showID) == [1, 3])
    }

    // MARK: - Failures

    @Test("Either answer that can't be saved changes nothing, is told, and is asked again at the next sign-in", arguments: [true, false])
    func failedSave(adds: Bool) async throws {
        let device = try Device()
        try device.insert(1, .watching, day: 2)
        try device.insert(2, .finished, day: 9)
        try device.insert(4, .finished, day: 1)
        try device.insert(4, .waiting, day: 3, scope: uid, state: "pendingRemoval")
        let sync = MockLibrarySyncService()
        sync.seedRemote([Device.tracked(2, .waiting, day: 1)], for: uid)
        let store = try await device.signIn(uid, sync: sync)
        #expect(await ProfileTestSupport.waitUntil { !sync.snapshot().removeCalls.isEmpty })
        var cleared = 0
        store.didClearGuestShows = { _ in cleared += 1 }
        let before = try device.saved()

        device.saveError = CocoaError(.fileWriteOutOfSpace)
        let shows = try #require(store.askAboutGuestShows())
        if adds { #expect(!store.addGuestShows(shows)) } else { store.deleteGuestShows(shows) }
        #expect(store.failedChange?.kind == (adds ? .addGuestShows : .deleteGuestShows))
        #expect(store.failedChange?.isDeviceFull == true)
        #expect(!device.container.mainContext.hasChanges)
        #expect(try device.saved() == before)
        #expect(store.shelf(for: 1) == nil)
        #expect(cleared == 0)

        // Saving something else later must not bring any of it along.
        device.saveError = nil
        store.upsert(show: Device.show(9), shelf: .waiting)
        #expect(try device.saved().filter { $0.scopeID == "guest" } == before.filter { $0.scopeID == "guest" })
        #expect(store.askAboutGuestShows() == nil)

        store.setActiveScope("guest")
        store.setActiveScope(uid)
        #expect(await ProfileTestSupport.waitUntil { store.canClearGuestShows })
        let again = try #require(store.askAboutGuestShows())
        #expect(again.count == 3)
        if adds { store.addGuestShows(again) } else { store.deleteGuestShows(again) }
        #expect(try !device.saved().contains { $0.scopeID == "guest" })
        #expect(store.shelf(for: 1) == (adds ? .watching : nil))
        #expect(cleared == 1)
    }

    @Test("After an answer that couldn't be saved it is asked again when the app comes back from the background, once", arguments: [true, false])
    func askedAgainAfterFailedSave(adds: Bool) async throws {
        let device = try Device()
        try device.insert(1, .watching, day: 2)
        let store = try await device.signIn(uid, sync: MockLibrarySyncService())
        device.saveError = CocoaError(.fileWriteOutOfSpace)
        let shows = try #require(store.askAboutGuestShows())
        if adds { store.addGuestShows(shows) } else { store.deleteGuestShows(shows) }
        device.saveError = nil

        // Control Center, for one, makes the app inactive without closing it.
        store.appDidBecomeActive()
        #expect(store.guestShowsToAskAbout() == nil)
        store.appDidEnterBackground()
        #expect(store.guestShowsToAskAbout() == nil)
        store.appDidBecomeActive()
        #expect(store.askAboutGuestShows()?.count == 1)

        // Closed without an answer this time.
        store.appDidEnterBackground()
        store.appDidBecomeActive()
        #expect(store.guestShowsToAskAbout() == nil)
    }

    @Test("Closing the question, or an answer that worked, doesn't bring it back at a return")
    func notAskedAgain() async throws {
        let device = try Device()
        try device.insert(1, .watching, day: 2)
        let store = try await device.signIn(uid, sync: MockLibrarySyncService())
        let shows = try #require(store.askAboutGuestShows())
        store.appDidEnterBackground()
        store.appDidBecomeActive()
        #expect(store.hasAskedAboutGuestShows)
        #expect(store.addGuestShows(shows))
        store.appDidEnterBackground()
        store.appDidBecomeActive()
        #expect(store.hasAskedAboutGuestShows)
    }

    @Test("After one account's answer couldn't be saved, another that closes the question isn't asked again at a return")
    func failedSaveOfAnotherAccount() async throws {
        let device = try Device()
        try device.insert(1, .watching, day: 2)
        let store = try await device.signIn(uid, sync: MockLibrarySyncService())
        device.saveError = CocoaError(.fileWriteOutOfSpace)
        #expect(!store.addGuestShows(try #require(store.askAboutGuestShows())))
        device.saveError = nil

        store.setActiveScope("uid-b")
        #expect(await ProfileTestSupport.waitUntil { store.canClearGuestShows })
        #expect(store.askAboutGuestShows() != nil)
        store.appDidEnterBackground()
        store.appDidBecomeActive()
        #expect(store.hasAskedAboutGuestShows)
        #expect(store.guestShowsToAskAbout() == nil)
    }

    /// Needs the path of a small, empty disk in `SMALL_DISK`. Fills it, then makes space again.
    @Test(
        "On a full disk neither answer does anything, and both work once there is space",
        .enabled(if: ProcessInfo.processInfo.environment["SMALL_DISK"] != nil), arguments: [true, false]
    )
    func fullDisk(adds: Bool) async throws {
        let disk = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["SMALL_DISK"]))
        let device = try Device(in: disk)
        for id in 1...40 { try device.insert(id, .watching, day: 2) }
        let store = try await device.signIn(uid, sync: MockLibrarySyncService())
        let shows = try #require(store.askAboutGuestShows())
        let filler = try Filler(in: disk)
        for _ in 0..<2 {
            if adds { store.addGuestShows(shows) } else { store.deleteGuestShows(shows) }
            #expect(store.failedChange?.isDeviceFull == true)
            #expect(store.items.isEmpty)
        }
        filler.remove()
        #expect(try device.saved().filter { $0.scopeID == "guest" }.count == 40)
        if adds { store.addGuestShows(shows) } else { store.deleteGuestShows(shows) }
        #expect(store.failedChange == nil)
        #expect(try device.saved().map(\.scopeID) == Array(repeating: uid, count: adds ? 40 : 0))
    }

    @Test("The messages say what didn't happen and when it is asked again")
    func messages() {
        func text(_ kind: LibraryStore.FailedChange.Kind, isDeviceFull: Bool) -> String {
            LibraryStore.FailedChange(kind: kind, isDeviceFull: isDeviceFull).message(deviceName: "iPhone")
        }
        #expect(text(.addGuestShows, isDeviceFull: true)
            == "Couldn\u{2019}t add your shows. Your iPhone may be full. You\u{2019}ll be asked again the next time you open Bingeable.")
        #expect(text(.deleteGuestShows, isDeviceFull: false)
            == "Couldn\u{2019}t delete the shows. You\u{2019}ll be asked again the next time you open Bingeable.")
    }

    // MARK: - Closing the app

    @Test("Closed before answering, nothing has changed and the next launch asks again")
    func closedBeforeAnswering() async throws {
        let device = try Device()
        try device.insert(1, .watching, day: 2)
        let store = try await device.signIn(uid, sync: MockLibrarySyncService())
        let before = try device.saved()
        #expect(store.askAboutGuestShows()?.count == 1)
        #expect(try device.saved() == before)

        let next = try device.relaunched()
        let nextStore = try await next.signIn(uid, sync: MockLibrarySyncService())
        #expect(nextStore.askAboutGuestShows()?.count == 1)
    }

    @Test("Closed right after adding, the next launch sends the shows without asking again")
    func closedAfterAdding() async throws {
        let device = try Device()
        try device.insert(1, .watching, day: 2)
        let offline = MockLibrarySyncService()
        let store = try await device.signIn(uid, sync: offline)
        offline.offline = true
        store.addGuestShows(try #require(store.askAboutGuestShows()))

        let next = try device.relaunched()
        let sync = MockLibrarySyncService()
        let nextStore = try await next.signIn(uid, sync: sync)
        #expect(nextStore.askAboutGuestShows() == nil)
        #expect(await ProfileTestSupport.waitUntil { sync.remoteByUser[uid] == [1: Device.tracked(1, .watching, day: 2)] })
        #expect(await ProfileTestSupport.waitUntil { nextStore.items.first?.cloudSyncState == "confirmed" })
    }

    // MARK: - When it is asked

    @Test("Not asked before the account's own shows were read, such as offline")
    func accountNotRead() async throws {
        let device = try Device()
        try device.insert(1, .watching, day: 2)
        let sync = MockLibrarySyncService()
        sync.offline = true
        let store = device.makeStore()
        #expect(store.askAboutGuestShows() == nil, "Still a guest.")
        store.setActiveScope(uid)
        store.configure(syncService: sync)
        #expect(await ProfileTestSupport.waitUntil { sync.failedCalls > 0 })
        #expect(!store.canClearGuestShows)
        #expect(store.askAboutGuestShows() == nil)

        sync.offline = false
        store.reconnect(scopeID: uid)
        #expect(await ProfileTestSupport.waitUntil { store.canClearGuestShows })
        #expect(store.askAboutGuestShows()?.count == 1)
    }

    @Test("Not asked while the account's shows can't be saved here, or the account may be gone")
    func onHold() async throws {
        let device = try Device()
        try device.insert(1, .watching, day: 2)
        let sync = MockLibrarySyncService()
        let store = try await device.signIn(uid, sync: sync)
        store.setUploadsPaused(scopeID: uid)
        #expect(store.askAboutGuestShows() == nil)
        store.setUploadsPaused(scopeID: "uid-b")
        #expect(store.canClearGuestShows)

        store.setLiveLibraryVisible(true, for: UUID())
        device.saveError = CocoaError(.fileWriteUnknown)
        sync.send([Device.tracked(5, .waiting, day: 1)])
        #expect(store.askAboutGuestShows() == nil)
        device.saveError = nil
        store.retryAfterFailedSave()
        sync.send([Device.tracked(5, .waiting, day: 1)])
        #expect(store.askAboutGuestShows()?.count == 1)
    }

    @Test("Closing the question changes nothing, and coming back to the app doesn't ask again")
    func closed() async throws {
        let device = try Device()
        try device.insert(1, .watching, day: 2)
        let sync = MockLibrarySyncService()
        let store = try await device.signIn(uid, sync: sync)
        let before = try device.saved()
        #expect(store.askAboutGuestShows() != nil)
        // What the app does each time it becomes active, and after a renewed sign-in.
        store.retryAfterFailedSave()
        store.retryAccountLoad()
        store.reconnect(scopeID: uid)
        #expect(await ProfileTestSupport.waitUntil { sync.snapshot().fetchCalls.count == 2 })
        #expect(store.askAboutGuestShows() == nil)
        #expect(try device.saved() == before)

        store.setActiveScope("signed_out")
        store.setActiveScope(uid)
        #expect(await ProfileTestSupport.waitUntil { store.canClearGuestShows })
        #expect(store.askAboutGuestShows() != nil)
        store.guestShowsQuestionWasWithdrawn()
        #expect(store.askAboutGuestShows() != nil)
    }

    @Test("It counts as asked once it is on screen, not before")
    func countsOnceOnScreen() async throws {
        let device = try Device()
        try device.insert(1, .watching, day: 2)
        let store = try await device.signIn(uid, sync: MockLibrarySyncService())
        #expect(store.guestShowsToAskAbout()?.count == 1)
        #expect(store.guestShowsToAskAbout()?.count == 1)
        store.guestShowsQuestionWasShown()
        #expect(store.guestShowsToAskAbout() == nil)
    }

    @Test("Nothing to ask when the shows on the device are the account's own or another account's")
    func noGuestShows() async throws {
        let device = try Device()
        try device.insert(1, .watching, day: 2, scope: uid, state: "pendingCreate")
        try device.insert(2, .watching, day: 2, scope: "uid-b", state: "confirmed")
        let store = try await device.signIn(uid, sync: MockLibrarySyncService())
        #expect(store.askAboutGuestShows() == nil)
    }

    @Test("An answer given for one account does nothing in the next one", arguments: [true, false])
    func secondAccount(adds: Bool) async throws {
        let device = try Device()
        try device.insert(1, .watching, day: 2)
        let store = try await device.signIn(uid, sync: MockLibrarySyncService())
        let shows = try #require(store.askAboutGuestShows())
        let before = try device.saved()

        store.setActiveScope("uid-b")
        #expect(await ProfileTestSupport.waitUntil { store.canClearGuestShows })
        if adds { store.addGuestShows(shows) } else { store.deleteGuestShows(shows) }
        #expect(try device.saved() == before)

        store.addGuestShows(try #require(store.askAboutGuestShows()))
        #expect(try device.saved().map(\.scopeID) == ["uid-b"])
        store.setActiveScope(uid)
        #expect(await ProfileTestSupport.waitUntil { store.canClearGuestShows })
        #expect(store.askAboutGuestShows() == nil)
    }

    @Test("An answer waits for the account if it may have been deleted since the question")
    func pausedAfterAsking() async throws {
        let device = try Device()
        try device.insert(1, .watching, day: 2)
        let store = try await device.signIn(uid, sync: MockLibrarySyncService())
        let shows = try #require(store.askAboutGuestShows())
        store.setUploadsPaused(scopeID: uid)
        store.addGuestShows(shows)
        #expect(try device.saved().map(\.scopeID) == ["guest"])
        store.setUploadsPaused(scopeID: nil)
        #expect(store.askAboutGuestShows() != nil)
    }

    @Test("On screen it counts as asked, isn't repeated once closed, and comes back if it has to be asked again")
    func onScreen() async throws {
        let device = try Device()
        try device.insert(1, .watching, day: 2)
        let store = try await device.signIn(uid, sync: MockLibrarySyncService())
        let window = try QuestionWindow(store)
        #expect(await ProfileTestSupport.waitUntil { window.isAsking })
        #expect(store.hasAskedAboutGuestShows)
        window.close()
        #expect(await ProfileTestSupport.waitUntil { !window.isAsking })
        try await Task.sleep(for: .milliseconds(1_500))
        #expect(!window.isAsking)

        store.guestShowsQuestionWasWithdrawn()
        #expect(await ProfileTestSupport.waitUntil { window.isAsking })
    }

    @Test("It waits until someone has finished typing, and still counts as not asked")
    func whileTyping() async throws {
        let device = try Device()
        try device.insert(1, .watching, day: 2)
        let store = try await device.signIn(uid, sync: MockLibrarySyncService())
        let window = try QuestionWindow(store, isTyping: true)
        try await Task.sleep(for: .milliseconds(1_500))
        #expect(window.field.isFirstResponder)
        #expect(!window.isAsking)
        #expect(!store.hasAskedAboutGuestShows)
        window.field.resignFirstResponder()
        #expect(await ProfileTestSupport.waitUntil { window.isAsking })
    }

    @Test("It waits for a page that mustn't be interrupted, and until that has slid away")
    func whilePageIsOpen() async throws {
        let device = try Device()
        try device.insert(1, .watching, day: 2)
        let store = try await device.signIn(uid, sync: MockLibrarySyncService())
        let window = try QuestionWindow(store, isPageOpen: true)
        try await Task.sleep(for: .milliseconds(1_500))
        #expect(!window.isAsking)
        #expect(!store.hasAskedAboutGuestShows)
        window.page.isOpen = false
        try await Task.sleep(for: .milliseconds(900))
        #expect(!window.isAsking)
        #expect(await ProfileTestSupport.waitUntil { window.isAsking })
    }

    @Test("With nothing to ask it looks once, and doesn't keep looking")
    func nothingToAsk() async throws {
        let device = try Device()
        try device.insert(1, .watching, day: 2, scope: uid, state: "pendingCreate")
        let store = try await device.signIn(uid, sync: MockLibrarySyncService())
        let window = try QuestionWindow(store, isTyping: true)
        try await Task.sleep(for: .milliseconds(500))
        let reads = device.reads
        try await Task.sleep(for: .milliseconds(2_500))
        #expect(device.reads == reads)
        withExtendedLifetime(window) {}
    }

    @Test("Asked only of a signed-in account in the app, with the library itself open")
    func whereItIsAsked() {
        func canBeAsked(
            on screen: LaunchGateView.Screen = .app,
            for state: SessionManager.AuthState = .signedIn(uid: "uid-a", email: nil),
            deletion: SessionManager.AccountDeletionState = .none,
            place: LibraryStorage.Place? = .library, problem: LibraryStorage.Problem? = nil
        ) -> Bool {
            GuestShowsQuestion.canBeAsked(on: screen, for: state, deletion: deletion, place: place, problem: problem)
        }
        #expect(canBeAsked())
        #expect(!canBeAsked(for: .guestLocal))
        #expect(!canBeAsked(on: .auth, for: .signedOut))
        #expect(!canBeAsked(on: .accountCheck(email: nil)))
        #expect(!canBeAsked(on: .chooseUsername(uid: "uid-a", email: nil)))
        #expect(!canBeAsked(on: .setUpProfile(uid: "uid-a", email: nil)))
        #expect(!canBeAsked(deletion: .checking))
        #expect(!canBeAsked(deletion: .unfinished))
        #expect(!canBeAsked(place: .newerShows))
        #expect(!canBeAsked(place: .memory))
        #expect(!canBeAsked(place: nil))
        #expect(!canBeAsked(problem: .unreadable))
        #expect(!canBeAsked(problem: .full))
    }

    @Test("The questions, for one show and for several")
    func words() {
        let add = GuestShowsQuestion.add(count: 12, deviceName: "iPhone")
        #expect(add.title == "Add your current shows to your account?")
        #expect(add.text == "You saved 12 shows on this iPhone before you signed in.")
        #expect([add.confirm, add.other] == ["Add 12 shows", "Start fresh"])
        let delete = GuestShowsQuestion.delete(count: 12, deviceName: "iPhone")
        #expect(delete.title == "Delete 12 shows from this iPhone?")
        #expect(delete.text == "They were saved here without an account, and they won\u{2019}t be in yours. Any that are already in your account stay there. If this is someone else\u{2019}s iPhone, they may be that person\u{2019}s shows. You can\u{2019}t undo this.")
        #expect([delete.confirm, delete.other] == ["Delete 12 shows", "Go back"])

        let addOne = GuestShowsQuestion.add(count: 1, deviceName: "iPad")
        #expect(addOne.title == "Add your current show to your account?")
        #expect(addOne.text == "You saved 1 show on this iPad before you signed in.")
        #expect(addOne.confirm == "Add 1 show")
        let deleteOne = GuestShowsQuestion.delete(count: 1, deviceName: "iPad")
        #expect(deleteOne.title == "Delete 1 show from this iPad?")
        #expect(deleteOne.text == "It was saved here without an account, and it won\u{2019}t be in yours. If it\u{2019}s already in your account, it stays there. If this is someone else\u{2019}s iPad, it may be that person\u{2019}s show. You can\u{2019}t undo this.")
        #expect(deleteOne.confirm == "Delete 1 show")
    }
}

private extension LibraryStore {
    /// Puts the question on screen, if there is one.
    func askAboutGuestShows() -> GuestShows? {
        guard let shows = guestShowsToAskAbout() else { return nil }
        guestShowsQuestionWasShown()
        return shows
    }
}

/// A window that asks about a guest's shows, with a text field.
@MainActor
private final class QuestionWindow {
    final class Page {
        var isOpen = false
    }

    let field = UITextField()
    let page = Page()
    private let window: UIWindow

    init(_ store: LibraryStore, isTyping: Bool = false, isPageOpen: Bool = false) throws {
        let page = page
        page.isOpen = isPageOpen
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        let content = UIHostingController(
            rootView: Color.clear
                .guestShowsQuestion(isAllowed: true, isNoticeShown: false, isPageOpen: { page.isOpen }, didAdd: {})
                .environmentObject(store)
        )
        content.view.addSubview(field)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        window.rootViewController = content
        if isTyping { field.becomeFirstResponder() }
    }

    isolated deinit {
        window.isHidden = true
        window.rootViewController = nil
    }

    var isAsking: Bool { window.rootViewController?.presentedViewController != nil }
    func close() { window.rootViewController?.dismiss(animated: false) }
}

/// What one row says once it is on disk.
private struct Saved: Equatable, CustomStringConvertible {
    let scopeID: String
    let showID: Int
    let shelf: LibraryShelf
    let state: String?
    let updatedAt: Date
    let addedAt: Date

    init(_ scopeID: String, _ showID: Int, _ shelf: LibraryShelf, _ state: String?, day: Int, addedDay: Int? = nil) {
        self.scopeID = scopeID
        self.showID = showID
        self.shelf = shelf
        self.state = state
        updatedAt = Device.day(day)
        addedAt = Device.day(addedDay ?? day)
    }

    init(_ row: TrackedShowEntity) {
        scopeID = row.scopeID
        showID = row.showID
        shelf = row.shelf
        state = row.cloudSyncState
        updatedAt = row.updatedAt
        addedAt = row.addedAt
    }

    var description: String { "\(scopeID)#\(showID) \(shelf) \(state ?? "-") \(updatedAt)" }
}

/// A library file, and whether saving to it works.
@MainActor
private final class Device {
    let url: URL
    let container: ModelContainer
    var saveError: Error?
    private(set) var reads = 0
    private let disk: URL?

    init(in disk: URL? = nil) throws {
        url = (disk ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("GuestShowsTests-\(UUID().uuidString)/default.store")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        container = try LibraryFileAccess().open(url)
        self.disk = disk
    }

    /// A copy of the files as they are now, with the first library still open, which is what is
    /// left when the app is stopped.
    private init(copying other: URL, clearingKeys keys: [String]) throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("GuestShowsTests-\(UUID().uuidString)/default.store")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        for suffix in ["", "-wal", "-shm"] where FileManager.default.fileExists(atPath: other.path + suffix) {
            try FileManager.default.copyItem(atPath: other.path + suffix, toPath: url.path + suffix)
        }
        // Rows from before there were keys. They can't be made here: two without one would be merged.
        if !keys.isEmpty {
            var database: OpaquePointer?
            defer { sqlite3_close(database) }
            try #require(sqlite3_open(url.path, &database) == SQLITE_OK)
            let list = keys.map { "'\($0)'" }.joined(separator: ",")
            let clear = "UPDATE ZTRACKEDSHOWENTITY SET ZSCOPEDSHOWID = NULL WHERE ZSCOPEDSHOWID IN (\(list))"
            try #require(sqlite3_exec(database, clear, nil, nil, nil) == SQLITE_OK)
            try #require(sqlite3_changes(database) == keys.count)
        }
        container = try LibraryFileAccess().open(url)
        disk = nil
    }

    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

    func relaunched(clearingKeys keys: [String] = []) throws -> Device { try Device(copying: url, clearingKeys: keys) }

    func makeStore() -> LibraryStore {
        let disk = disk
        return LibraryStore(context: container.mainContext, writer: LibraryWriter(
            save: { [unowned self] context in
                if let saveError { throw saveError }
                try context.save()
            },
            fetch: { [unowned self] context, descriptor in
                reads += 1
                return try context.fetch(descriptor)
            },
            isDeviceFull: { disk.map(LibraryFileAccess.hasNoSpace) ?? false }
        ))
    }

    /// A store whose account was read.
    func signIn(_ uid: String, sync: MockLibrarySyncService, paused: Bool = false) async throws -> LibraryStore {
        let store = makeStore()
        if paused { store.setUploadsPaused(scopeID: uid) }
        store.setActiveScope(uid)
        store.configure(syncService: sync)
        try #require(await ProfileTestSupport.waitUntil {
            sync.snapshot().fetchCalls.count == 1 && (paused || store.canClearGuestShows)
        })
        try await Task.sleep(for: .milliseconds(20))
        return store
    }

    func insert(
        _ id: Int, _ shelf: LibraryShelf, day: Int, addedDay: Int? = nil, scope: String = "guest", state: String? = nil
    ) throws {
        let row = TrackedShowEntity(
            showID: id, shelf: shelf, name: "Show \(id)", posterPath: nil, overview: "",
            addedAt: Self.day(addedDay ?? day), updatedAt: Self.day(day)
        )
        row.scopeID = scope
        row.scopedShowID = TrackedShowEntity.makeScopedShowID(scopeID: scope, showID: id)
        row.cloudSyncState = state
        container.mainContext.insert(row)
        try container.mainContext.save()
    }

    func delete(_ id: Int) throws {
        try container.mainContext.delete(model: TrackedShowEntity.self, where: #Predicate { $0.showID == id })
        try container.mainContext.save()
    }

    /// What a relaunch would find.
    private func rows() throws -> [TrackedShowEntity] {
        try ModelContext(LibraryFileAccess().open(url)).fetch(FetchDescriptor<TrackedShowEntity>())
    }

    func saved() throws -> [Saved] {
        try rows().map(Saved.init).sorted { ($0.scopeID, $0.showID) < ($1.scopeID, $1.showID) }
    }

    func savedKeys() throws -> [String?] {
        try rows().sorted { $0.showID < $1.showID }.map(\.scopedShowID)
    }

    nonisolated static func day(_ number: Int) -> Date { Date(timeIntervalSince1970: 1_790_000_000 + Double(number) * 86_400) }

    static func tracked(_ id: Int, _ shelf: LibraryShelf, day: Int) -> TrackedShow {
        TrackedShow(
            id: id, shelf: shelf, addedAt: Self.day(day), updatedAt: Self.day(day), name: "Show \(id)",
            posterPath: nil, overview: ""
        )
    }

    static func show(_ id: Int) -> Show {
        Show(
            id: id, name: "Show \(id)", posterPath: nil, overview: "", genres: [], status: nil,
            lastAirDate: nil, nextEpisodeAirDate: nil, airedEpisodeCount: nil
        )
    }
}

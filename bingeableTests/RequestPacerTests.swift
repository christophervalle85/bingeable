import Foundation
import Testing
@testable import bingeable

/// A clock the pacer reads, moved only by the test or by `AdvancingSleep`.
private final class PacerClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ start: Date) { value = start }
    var now: Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
}

/// A sleep that returns at once and moves the clock forward by the time asked for, so a run of
/// sequential requests plays out in simulated time. Records every duration.
private final class AdvancingSleep: @unchecked Sendable {
    private let lock = NSLock()
    private let clock: PacerClock
    private var durations: [TimeInterval] = []
    init(_ clock: PacerClock) { self.clock = clock }

    var requested: [TimeInterval] { lock.withLock { durations } }

    var sleep: @Sendable (UInt64) async throws -> Void {
        { [self] nanoseconds in
            let seconds = Double(nanoseconds) / 1e9
            lock.withLock { durations.append(seconds) }
            clock.advance(seconds)
        }
    }
}

/// A repository that answers everything at once and counts calls.
private actor CountingRepository: ShowRepository {
    private(set) var calls: [String] = []

    func trendingShows() async throws -> [Show] { calls.append("trending"); return [] }
    func popularShows() async throws -> [Show] { calls.append("popular"); return [] }
    func searchShows(query _: String) async throws -> [Show] { calls.append("search"); return [] }
    func showDetail(showID _: Int) async throws -> Show { calls.append("detail"); throw CatalogShowDetailError.notFound }
    func refreshShowDetail(showID _: Int) async throws -> ShowDetailRefresh {
        calls.append("refreshDetail")
        throw CatalogShowDetailError.notFound
    }
    func watchProviders(showID _: Int) async throws -> [WatchProvider] { calls.append("providers"); return [] }
    func watchAvailability(showID _: Int) async throws -> WatchAvailability { calls.append("availability"); return .unconfirmed }
    func seasonEpisodes(showID _: Int, seasonNumber _: Int) async throws -> [ShowEpisode] { calls.append("season"); return [] }
    func seasonEpisodes(showID _: Int, seasonNumbers _: [Int]) async -> [Int: [ShowEpisode]] { calls.append("seasons"); return [:] }
    func seasonEpisodesUnlessRefused(showID _: Int, seasonNumbers _: [Int]) async throws -> [Int: [ShowEpisode]] {
        calls.append("seasonsUnlessRefused")
        return [:]
    }
    func clearCache() async { calls.append("clearCache") }
}

@Suite(.timeLimit(.minutes(1)))
struct RequestPacerTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private let burst = RequestPacer.libraryBurst
    private let rate = RequestPacer.libraryRatePerSecond
    private var interval: TimeInterval { 1 / rate }

    /// Sends `count` requests one after another and returns the time each was let through.
    private func sendTimes(_ pacer: RequestPacer, clock: PacerClock, count: Int) async throws -> [Date] {
        var times: [Date] = []
        for _ in 0..<count {
            try await pacer.acquire()
            times.append(clock.now)
        }
        return times
    }

    private func makePacer(_ clock: PacerClock, _ sleep: @escaping @Sendable (UInt64) async throws -> Void) -> RequestPacer {
        RequestPacer(now: { clock.now }, sleep: sleep)
    }

    @Test("The Library's pacing stays under the server's per-install limit of a burst of 10 and 2 a second")
    func defaultsStayUnderTheServerLimit() {
        #expect(burst < 10)
        #expect(rate < 2)
    }

    @Test("A full bucket lets the burst through without waiting")
    func burstGoesStraightThrough() async throws {
        let clock = PacerClock(start)
        let sleep = AdvancingSleep(clock)
        let times = try await sendTimes(makePacer(clock, sleep.sleep), clock: clock, count: burst)
        #expect(sleep.requested.isEmpty)
        #expect(times.allSatisfy { $0 == start })
    }

    @Test("After the burst, requests are spaced at the rate")
    func afterTheBurstRequestsFollowTheRate() async throws {
        let clock = PacerClock(start)
        let sleep = AdvancingSleep(clock)
        let times = try await sendTimes(makePacer(clock, sleep.sleep), clock: clock, count: burst + 20)
        #expect(sleep.requested.count == 20)
        for (earlier, later) in zip(times.dropFirst(burst - 1), times.dropFirst(burst)) {
            #expect(abs(later.timeIntervalSince(earlier) - interval) < 0.001)
        }
    }

    @Test("Any stretch of time sees at most the burst plus the rate, and the server's own bucket never runs dry")
    func neverMoreThanBurstPlusRate() async throws {
        let clock = PacerClock(start)
        let sleep = AdvancingSleep(clock)
        let pacer = makePacer(clock, sleep.sleep)
        // Bursts with idle gaps in between, the way passes arrive.
        var times = try await sendTimes(pacer, clock: clock, count: 25)
        clock.advance(3)
        times += try await sendTimes(pacer, clock: clock, count: 12)
        clock.advance(20)
        times += try await sendTimes(pacer, clock: clock, count: 30)

        // Dates near 8e8 s round to about 0.1 µs, and the pacer adds an interval per request,
        // so allow a millisecond's worth of slack. A real overrun is a whole request.
        let slack = 1e-3
        for i in times.indices {
            for j in times.indices where j > i {
                let allowed = Double(burst) + times[j].timeIntervalSince(times[i]) * rate + slack
                #expect(Double(j - i + 1) <= allowed, "requests \(i)...\(j)")
            }
        }

        // The server's token bucket (request-guard.js INSTALL: burst 10, 2 a second).
        var tokens = 10.0
        var last = times[0]
        for time in times {
            tokens = min(10, tokens + time.timeIntervalSince(last) * 2)
            last = time
            tokens -= 1
            #expect(tokens >= -slack, "request at \(time.timeIntervalSince(start)) s")
        }
    }

    @Test("Idle time refills the bucket only up to the burst")
    func idleRefillsOnlyToTheBurst() async throws {
        let clock = PacerClock(start)
        let sleep = AdvancingSleep(clock)
        let pacer = makePacer(clock, sleep.sleep)
        _ = try await sendTimes(pacer, clock: clock, count: burst)
        clock.advance(3_600)
        _ = try await sendTimes(pacer, clock: clock, count: burst)
        #expect(sleep.requested.isEmpty)
        _ = try await sendTimes(pacer, clock: clock, count: 1)
        #expect(sleep.requested.count == 1)
        #expect(abs((sleep.requested.first ?? 0) - interval) < 0.001)
    }

    @Test("Concurrent callers past the burst each wait one more interval than the last")
    func concurrentCallersQueue() async throws {
        let clock = PacerClock(start)
        let sleeper = ManualSleeper()
        let pacer = makePacer(clock, sleeper.sleep)
        let extra = 4
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<(burst + extra) {
                group.addTask { try await pacer.acquire() }
            }
            await sleeper.waitForRequests(extra)
            let waits = await sleeper.requested.map { Double($0) / 1e9 }.sorted()
            #expect(waits.count == extra)
            for (index, wait) in waits.enumerated() {
                #expect(abs(wait - Double(index + 1) * interval) < 0.001)
            }
            await sleeper.releaseAll()
            try await group.waitForAll()
        }
    }

    @Test("Waiting callers are given slots in the order they arrived")
    func waitersKeepArrivalOrder() async throws {
        let clock = PacerClock(start)
        let sleeper = ManualSleeper()
        let pacer = makePacer(clock, sleeper.sleep)
        for _ in 0..<burst { try await pacer.acquire() }

        // Each caller is let in only after the one before it is waiting.
        var waiters: [Task<Void, Error>] = []
        for arrival in 1...4 {
            waiters.append(Task { try await pacer.acquire() })
            await sleeper.waitForRequests(arrival)
        }
        let waits = await sleeper.requested.map { Double($0) / 1e9 }
        #expect(waits.count == 4)
        for (index, wait) in waits.enumerated() {
            #expect(abs(wait - Double(index + 1) * interval) < 0.001, "arrival \(index + 1)")
        }
        await sleeper.releaseAll()
        for waiter in waiters { try await waiter.value }
    }

    @Test("A cancelled wait throws CancellationError, and its slot stays spent")
    func cancelledWaitThrows() async throws {
        let clock = PacerClock(start)
        let sleeper = ManualSleeper()
        let pacer = makePacer(clock, sleeper.sleep)
        for _ in 0..<burst { try await pacer.acquire() }

        let waiting = Task { try await pacer.acquire() }
        await sleeper.waitForRequests(1)
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }

        // The next caller queues behind the cancelled slot.
        let next = Task { try await pacer.acquire() }
        await sleeper.waitForRequests(2)
        let wait = Double(try #require(await sleeper.requested.last)) / 1e9
        #expect(abs(wait - 2 * interval) < 0.001)
        await sleeper.releaseAll()
        try await next.value
    }

    @Test("PacedShowRepository paces detail and season calls only")
    func pacedRepositoryPacesDetailAndSeasons() async throws {
        let clock = PacerClock(start)
        let sleep = AdvancingSleep(clock)
        // A burst of one: every paced call after the first waits.
        let pacer = RequestPacer(burst: 1, perSecond: 1, now: { clock.now }, sleep: sleep.sleep)
        let base = CountingRepository()
        let paced = PacedShowRepository(base: base, pacer: pacer)

        _ = try? await paced.showDetail(showID: 1)
        _ = try? await paced.refreshShowDetail(showID: 1)
        _ = try await paced.seasonEpisodes(showID: 1, seasonNumber: 1)
        _ = await paced.seasonEpisodes(showID: 1, seasonNumbers: [1, 2])
        _ = try await paced.seasonEpisodesUnlessRefused(showID: 1, seasonNumbers: [1, 2])
        #expect(sleep.requested.count == 4)

        _ = try await paced.trendingShows()
        _ = try await paced.popularShows()
        _ = try await paced.searchShows(query: "x")
        _ = try await paced.watchProviders(showID: 1)
        _ = try await paced.watchAvailability(showID: 1)
        await paced.clearCache()
        #expect(sleep.requested.count == 4)

        // Every call reached the repository it wraps.
        #expect(await base.calls == [
            "detail", "refreshDetail", "season", "seasons", "seasonsUnlessRefused",
            "trending", "popular", "search", "providers", "availability", "clearCache",
        ])
    }

    @Test("A paced call cancelled while waiting doesn't reach the repository")
    func cancelledPacedCallIsNotSent() async throws {
        let clock = PacerClock(start)
        let sleeper = ManualSleeper()
        let pacer = RequestPacer(burst: 1, perSecond: 1, now: { clock.now }, sleep: sleeper.sleep)
        let base = CountingRepository()
        let paced = PacedShowRepository(base: base, pacer: pacer)
        _ = try await paced.seasonEpisodes(showID: 1, seasonNumber: 1)

        let waiting = Task { try await paced.seasonEpisodes(showID: 1, seasonNumber: 2) }
        await sleeper.waitForRequests(1)
        waiting.cancel()
        _ = try? await waiting.value
        #expect(await base.calls == ["season"])
    }
}

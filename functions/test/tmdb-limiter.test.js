"use strict";

const assert = require("node:assert/strict");
const test = require("node:test");
const {createTMDBLimiter} = require("../tmdb-limiter");

/**
 * A fake clock. `sleep(ms)` resolves only when `advance` reaches its time;
 * `advance(ms)` fires timers in order, letting promise chains settle between
 * them. Nothing here waits on real time.
 */
function fakeClock(start = 0) {
  let time = start;
  let seq = 0;
  const timers = [];
  const settle = () => new Promise(resolve => setImmediate(resolve));
  return {
    now: () => time,
    sleep: ms => new Promise(resolve => timers.push({at: time + Math.max(0, ms), seq: seq++, resolve})),
    async advance(ms) {
      const until = time + ms;
      await settle();
      for (;;) {
        timers.sort((a, b) => a.at - b.at || a.seq - b.seq);
        if (!timers.length || timers[0].at > until) break;
        const timer = timers.shift();
        time = Math.max(time, timer.at);
        timer.resolve();
        await settle();
      }
      time = until;
      await settle();
    },
  };
}

// Runs `count` parallel requests through the limiter. Each granted call lasts
// `holdMs` of fake time. Returns when every request has settled.
async function burst(limiter, clock, {count, holdMs = 0, runMs = 5000}) {
  const starts = [];
  let active = 0;
  let maxActive = 0;
  const requests = Array.from({length: count}, async () => {
    const asked = clock.now();
    const permit = await limiter.acquire();
    if (!permit.ok) return {ok: false, waited: clock.now() - asked};
    starts.push(clock.now());
    active++;
    maxActive = Math.max(maxActive, active);
    if (holdMs) await clock.sleep(holdMs);
    active--;
    permit.release();
    return {ok: true, waited: starts.at(-1) - asked};
  });
  await clock.advance(runMs);
  const results = await Promise.all(requests);
  return {results, starts, maxActive};
}

// The most starts inside any window [t, t + 1000).
function busiestSecond(starts) {
  return Math.max(0, ...starts.map(t => starts.filter(s => s >= t && s < t + 1000).length));
}

test("AC14: 50 parallel misses at 2.5/s: starts are 400 ms apart and the rest are refused within 1 s", async () => {
  const clock = fakeClock(1_000_000);
  const limiter = createTMDBLimiter({perSecond: 2.5, inFlight: 2, now: clock.now, sleep: clock.sleep});
  const {results, starts, maxActive} = await burst(limiter, clock, {count: 50, holdMs: 50});
  assert.deepEqual(starts.map(t => t - 1_000_000), [0, 400, 800]);
  assert.equal(results.filter(r => !r.ok).length, 47);
  assert.ok(results.every(r => r.waited <= 1000), "nobody waits more than 1 s");
  assert.ok(maxActive <= 2);
  assert.ok(busiestSecond(starts) <= Math.ceil(2.5));
  assert.deepEqual(limiter.stats(), {active: 0, waiting: 0});
});

test("AC14: the production rate of 1/s admits one call a second", async () => {
  const clock = fakeClock();
  const limiter = createTMDBLimiter({perSecond: 1, inFlight: 2, now: clock.now, sleep: clock.sleep});
  const {results, starts} = await burst(limiter, clock, {count: 50});
  // Slot 0 now, slot 1000 exactly at the 1 s limit; nothing else.
  assert.deepEqual(starts, [0, 1000]);
  assert.equal(results.filter(r => !r.ok).length, 48);
  assert.equal(busiestSecond(starts), 1);
});

test("AC14: no more than tmdbInFlight calls run at once, and a waiter gets a freed permit", async () => {
  const clock = fakeClock();
  // A high rate, so only the in-flight limit decides.
  const limiter = createTMDBLimiter({perSecond: 100, inFlight: 2, now: clock.now, sleep: clock.sleep});
  const {results, starts, maxActive} = await burst(limiter, clock, {count: 50, holdMs: 300});
  assert.equal(maxActive, 2);
  // Two calls at a time, 300 ms each, within the 1 s wait: 4 pairs start.
  assert.equal(starts.length, 8);
  assert.ok(starts.every(t => t <= 1000));
  assert.equal(results.filter(r => !r.ok).length, 42);
  assert.ok(results.every(r => r.waited <= 1000));
  assert.deepEqual(limiter.stats(), {active: 0, waiting: 0});
});

test("AC14: over a longer run the rate holds and permits are reused", async () => {
  const clock = fakeClock();
  const limiter = createTMDBLimiter({perSecond: 2.5, inFlight: 2, now: clock.now, sleep: clock.sleep});
  const starts = [];
  const pending = [];
  // A request every 100 ms for 10 s, each call taking 150 ms.
  for (let i = 0; i < 100; i++) {
    pending.push((async () => {
      const permit = await limiter.acquire();
      if (!permit.ok) return false;
      starts.push(clock.now());
      await clock.sleep(150);
      permit.release();
      return true;
    })());
    await clock.advance(100);
  }
  await clock.advance(5000);
  await Promise.all(pending);
  for (let i = 1; i < starts.length; i++) assert.ok(starts[i] - starts[i - 1] >= 400, "spacing at " + i);
  assert.ok(starts.length <= 2.5 * 11 + 1, String(starts.length));
  assert.ok(starts.length >= 2.5 * 9, String(starts.length));
  assert.ok(busiestSecond(starts) <= 3);
});

test("release is idempotent and a refused request holds nothing", async () => {
  const clock = fakeClock();
  const limiter = createTMDBLimiter({perSecond: 1, inFlight: 1, maxWaitMs: 0, now: clock.now, sleep: clock.sleep});
  const first = await limiter.acquire();
  assert.equal(first.ok, true);
  const refused = limiter.acquire();
  await clock.advance(0);
  assert.deepEqual(await refused, {ok: false});
  first.release();
  first.release();
  assert.deepEqual(limiter.stats(), {active: 0, waiting: 0});
  // The rate still applies: the next slot is 1 s after the first.
  const early = limiter.acquire();
  await clock.advance(0);
  assert.deepEqual(await early, {ok: false});
  await clock.advance(1000);
  assert.equal((await limiter.acquire()).ok, true);
});

test("the limiter refuses bad settings", () => {
  for (const options of [{perSecond: 0, inFlight: 2}, {perSecond: NaN, inFlight: 2}, {perSecond: 1, inFlight: 0},
    {perSecond: 1, inFlight: 1.5}, {perSecond: 1, inFlight: 2, maxWaitMs: -1}, undefined]) {
    assert.throws(() => createTMDBLimiter(options), TypeError, JSON.stringify(options));
  }
});

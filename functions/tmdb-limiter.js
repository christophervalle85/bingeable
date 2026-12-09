"use strict";

const {setTimeout: sleepFor} = require("node:timers/promises");

// Default sleep: a timer that doesn't keep the process alive.
const unrefSleep = ms => sleepFor(ms, undefined, {ref: false});

/**
 * Per-instance limit on outbound TMDB calls from Search (threat model C3).
 *
 * - Rate: call starts are spaced at least 1000 / `perSecond` ms apart, with
 *   no burst, so no 1-second window holds more than ceil(`perSecond`) starts
 *   and the long-run rate never exceeds `perSecond`.
 * - Concurrency: at most `inFlight` calls hold a permit at once (a permit is
 *   counted from the moment it's granted, including its wait for a slot).
 *
 * `acquire()` waits at most `maxWaitMs` in total for both. It resolves to
 * `{ok: true, release}` (call `release()` once the call has finished; extra
 * calls are ignored) or `{ok: false}` when no permit was available in time;
 * nothing is held in that case. Waiters are served first come, first served.
 * The limit lives in memory, so it holds per instance only; the hourly and
 * daily budgets and the shared breaker cover the whole project.
 */
function createTMDBLimiter({perSecond, inFlight, maxWaitMs = 1000, now = Date.now, sleep = unrefSleep} = {}) {
  if (!(Number.isFinite(perSecond) && perSecond > 0)) throw new TypeError("perSecond must be positive");
  if (!Number.isSafeInteger(inFlight) || inFlight < 1) throw new TypeError("inFlight must be a positive integer");
  if (!Number.isFinite(maxWaitMs) || maxWaitMs < 0) throw new TypeError("maxWaitMs must be non-negative");
  const interval = 1000 / perSecond;
  let active = 0;
  let nextSlot = -Infinity;
  const waiters = [];

  // Hands a freed permit to the oldest waiter, or returns it to the pool.
  function releaseOne() {
    while (waiters.length) {
      const waiter = waiters.shift();
      if (waiter.grant()) return;
    }
    active--;
  }

  // Resolves true once a released permit is handed over, false at `deadline`.
  function waitForPermit(deadline) {
    return new Promise(resolve => {
      let settled = false;
      const waiter = {grant: () => {
        if (settled) return false;
        settled = true;
        resolve(true);
        return true;
      }};
      waiters.push(waiter);
      sleep(Math.max(0, deadline - now())).then(() => {
        if (settled) return;
        settled = true;
        const index = waiters.indexOf(waiter);
        if (index >= 0) waiters.splice(index, 1);
        resolve(false);
      });
    });
  }

  return {
    async acquire() {
      const deadline = now() + maxWaitMs;
      if (active < inFlight && !waiters.length) active++;
      else if (!await waitForPermit(deadline)) return {ok: false};
      const at = now();
      const slot = Math.max(at, nextSlot);
      if (slot > deadline) {
        releaseOne();
        return {ok: false};
      }
      nextSlot = slot + interval;
      if (slot > at) await sleep(slot - at);
      let released = false;
      return {ok: true, release() {
        if (released) return;
        released = true;
        releaseOne();
      }};
    },
    /** For tests and diagnostics: permits held and requests waiting. */
    stats: () => ({active, waiting: waiters.length}),
  };
}

module.exports = {createTMDBLimiter};

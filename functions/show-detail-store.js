"use strict";

const {randomUUID} = require("node:crypto");

const SECOND = 1000;
const MINUTE = 60 * SECOND;
const HOUR = 60 * MINUTE;
const DAY = 24 * HOUR;
const LEASE_MS = 15 * SECOND;
const FAILURE_BACKOFF = 5 * SECOND;
const BREAKER_MS = 10 * MINUTE;
const PURGE_AFTER = 7 * DAY;

// Misses only. Cache hits never touch these counters.
const LIMITS = Object.freeze({peerPerMinute: 60, perHour: 1000, perDay: 3000, perSecond: 5});

// The daily catalog worker runs at 12:00 UTC on the same TMDB key.
const WINDOW_START = (11 * 60 + 55) * MINUTE;
const WINDOW_END = (12 * 60 + 15) * MINUTE;

const CACHE = "catalogDetailCache";
const BUDGETS = "catalogDetailBudgets";

/** Milliseconds until the worker window closes, or 0 outside it. */
function workerWindowWait(now) {
  const offset = ((now % DAY) + DAY) % DAY;
  return offset >= WINDOW_START && offset < WINDOW_END ? WINDOW_END - offset : 0;
}

function counterForWindow(snapshot, now, duration) {
  const previous = snapshot.data();
  const window = Math.floor(now / duration);
  // As in search-store.js: never move a counter's window backwards (clock skew).
  if (previous && previous.window >= window && Number.isSafeInteger(previous.count)) return previous;
  return {window, count: 0};
}

const untilNextWindow = (now, duration) => (Math.floor(now / duration) + 1) * duration - now;

/**
 * Firestore store for Show Detail. `keys` are already-hashed document IDs.
 * Each entry holds either a projected `payload` or `notFound: true`, plus
 * `fetchedAt`, `expiresAt` and `purgeAt`. A lease (`token`, `leaseUntil`) is
 * layered on top without erasing the previous payload, so a failed refresh can
 * still serve it as stale.
 */
function createShowDetailStore(db) {
  const cacheRef = key => db.collection(CACHE).doc(key);
  const budgetRef = name => db.collection(BUDGETS).doc(name);

  // Fenced like finish: only the current, unexpired lease holder may release.
  // Returns the number of keys released.
  function releaseOwned({token, keys, now, backoff}) {
    return db.runTransaction(async tx => {
      const snapshots = await tx.getAll(...keys.map(cacheRef));
      let released = 0;
      keys.forEach((key, i) => {
        const entry = snapshots[i].data();
        if (!entry || entry.token !== token || !(entry.leaseUntil > now)) return;
        const {token: _token, leaseUntil: _lease, ...rest} = entry;
        tx.set(cacheRef(key), backoff ? {...rest, retryAt: now + FAILURE_BACKOFF} : rest);
        released++;
      });
      return released;
    });
  }

  return {
    /**
     * Claims every key that needs a fetch, as one miss. `requests` is a list
     * of `{key, fresh(entry, now)}`. Returns one of:
     * - `{state: "hit", entries}` when every key is fresh;
     * - `{state: "wait"}` when another caller holds a lease on any key;
     * - `{state: "unavailable", entries}` during a recent failure's backoff;
     * - `{state: "limited", reason, retryAfterMs}` when a limit refuses the miss;
     * - `{state: "owner", token, owned, entries}` for an admitted miss.
     * `entries` maps each key to its stored document, or undefined.
     */
    async claim({requests, peerBucket, now}) {
      if (!Array.isArray(requests) || !requests.length) throw new Error("Nothing to claim");
      if (typeof peerBucket !== "string" || !/^[a-f0-9]{3}$/.test(peerBucket)) throw new Error("Invalid peer bucket");
      return db.runTransaction(async tx => {
        const refs = requests.map(request => cacheRef(request.key));
        const snapshots = await tx.getAll(...refs);
        const entries = new Map(requests.map((request, i) => [request.key, snapshots[i].data()]));
        const needed = requests.filter(request => {
          const entry = entries.get(request.key);
          return !(entry?.expiresAt > now && request.fresh(entry, now));
        });
        if (!needed.length) return {state: "hit", entries};
        if (needed.some(request => entries.get(request.key)?.leaseUntil > now)) return {state: "wait"};
        if (needed.some(request => entries.get(request.key)?.retryAt > now)) return {state: "unavailable", entries};

        const refusals = [];
        const windowWait = workerWindowWait(now);
        if (windowWait) refusals.push({reason: "window", retryAfterMs: windowWait});
        const peerRef = budgetRef("peer-" + peerBucket);
        const names = ["second", "hour", "day", "breaker"];
        const [peerSnapshot, secondSnapshot, hourSnapshot, daySnapshot, breakerSnapshot] =
          await tx.getAll(peerRef, ...names.map(budgetRef));
        const breakerUntil = breakerSnapshot.data()?.retryAt;
        if (breakerUntil > now) refusals.push({reason: "breaker", retryAfterMs: breakerUntil - now});
        const counters = [
          {ref: peerRef, reason: "peer", duration: MINUTE, limit: LIMITS.peerPerMinute, snapshot: peerSnapshot},
          {ref: budgetRef("second"), reason: "burst", duration: SECOND, limit: LIMITS.perSecond, snapshot: secondSnapshot},
          {ref: budgetRef("hour"), reason: "hour", duration: HOUR, limit: LIMITS.perHour, snapshot: hourSnapshot},
          {ref: budgetRef("day"), reason: "day", duration: DAY, limit: LIMITS.perDay, snapshot: daySnapshot},
        ].map(counter => ({...counter, value: counterForWindow(counter.snapshot, now, counter.duration)}));
        for (const counter of counters) {
          if (counter.value.count >= counter.limit) {
            refusals.push({reason: counter.reason, retryAfterMs: untilNextWindow(now, counter.duration)});
          }
        }
        // A refused miss writes nothing. Report the refusal that clears last.
        if (refusals.length) {
          const longest = refusals.reduce((a, b) => (b.retryAfterMs > a.retryAfterMs ? b : a));
          return {state: "limited", reason: longest.reason, retryAfterMs: longest.retryAfterMs};
        }

        const token = randomUUID();
        for (const counter of counters) tx.set(counter.ref, {window: counter.value.window, count: counter.value.count + 1});
        for (const request of needed) {
          const ref = cacheRef(request.key);
          if (entries.get(request.key)) tx.update(ref, {token, leaseUntil: now + LEASE_MS});
          else tx.set(ref, {token, leaseUntil: now + LEASE_MS, purgeAt: new Date(now + PURGE_AFTER)});
        }
        return {state: "owner", token, owned: needed.map(request => request.key), entries};
      });
    },

    /**
     * Writes fetched entries that this token still owns. Each document is
     * replaced on its own, so a lost lease on one key never blocks another.
     * Returns the keys written.
     */
    async finish({token, writes, now}) {
      return db.runTransaction(async tx => {
        const snapshots = await tx.getAll(...writes.map(write => cacheRef(write.key)));
        const written = [];
        writes.forEach((write, i) => {
          const entry = snapshots[i].data();
          if (!entry || entry.token !== token || !(entry.leaseUntil > now)) return;
          tx.set(cacheRef(write.key), {...write.fields, purgeAt: new Date(now + PURGE_AFTER)});
          written.push(write.key);
        });
        return written;
      });
    },

    /**
     * Releases owned leases after a failed fetch and backs the keys off
     * briefly. The previous payload stays, so it can be served as stale.
     */
    fail({token, keys, now}) {
      return releaseOwned({token, keys, now, backoff: true});
    },

    /**
     * Releases owned leases without a backoff, for when the fetch succeeded
     * but the cache write did not. Waiters can claim again at once.
     */
    release({token, keys, now}) {
      return releaseOwned({token, keys, now, backoff: false});
    },

    /** Stops all misses for 10 minutes after TMDB answers 429. */
    async tripBreaker({now}) {
      const ref = budgetRef("breaker");
      return db.runTransaction(async tx => {
        const current = (await tx.get(ref)).data()?.retryAt;
        const retryAt = now + BREAKER_MS;
        if (!(current >= retryAt)) tx.set(ref, {retryAt});
      });
    },
  };
}

module.exports = {createShowDetailStore, workerWindowWait, LIMITS, LEASE_MS, FAILURE_BACKOFF, BREAKER_MS, PURGE_AFTER,
  CACHE, BUDGETS};

"use strict";

const {randomUUID} = require("node:crypto");
const {CONTROL} = require("./catalog-store");

const SECOND = 1000;
const MINUTE = 60 * SECOND;
const HOUR = 60 * MINUTE;
const DAY = 24 * HOUR;
const LEASE_MS = 15 * SECOND;
const FAILURE_BACKOFF = 5 * SECOND;
const BREAKER_MS = 10 * MINUTE;
const PURGE_AFTER = 7 * DAY;

// Misses only. Cache hits never touch these counters.
const LIMITS = Object.freeze({peerPerMinute: 60, installPerHour: 60, perHour: 1000, perDay: 3000, perSecond: 5});

// New-install pool (spec Layer 3). Misses from new installs (ID token
// auth_time under 24 h old) may use at most NEW_INSTALL_SHARE of each hourly
// and daily window, rounded down. Everyone else (established installs, and
// callers without a verified uid, which only exist outside enforce mode) is
// limited only by the window total, so they may also use whatever part of the
// new-install share is unused. Freshly minted accounts can therefore never
// take more than 25% of the upstream budget established users rely on.
// The `hour` and `day` documents count every miss (the true upstream totals);
// `hour-new` and `day-new` count the new-install subset of the same window.
// The per-second burst limit is a TMDB rate guard, not a budget, and has no
// new-install share.
const NEW_INSTALL_SHARE = 0.25;
const NEW_INSTALL_LIMITS = Object.freeze({hour: Math.floor(LIMITS.perHour * NEW_INSTALL_SHARE),
  day: Math.floor(LIMITS.perDay * NEW_INSTALL_SHARE)});
const POOLS = new Set(["new", "established"]);
const BUCKET = /^[a-f0-9]{3}$/;

// The catalog worker uses the same TMDB key. In production it does work only
// in its 12:00 UTC slot, which this window covers. In development it also runs
// at 00:00, 06:00 and 18:00 UTC with no window here; that is accepted for
// development.
const WINDOW_START = (11 * 60 + 55) * MINUTE;
const WINDOW_END = (12 * 60 + 15) * MINUTE;

const CACHE = "catalogDetailCache";
const BUDGETS = "catalogDetailBudgets";
// One document per cached finished show, keyed by show ID. The catalog job
// records `changedAt` on it from TMDB's changes feed.
const SHOWS_INDEX = "catalogDetailShows";
// The job's feed coverage changes at most once per catalog run (every 6 hours
// in development, daily elsewhere); re-read it every 10 minutes.
const COVERAGE_CACHE_MS = 10 * MINUTE;
const coverageCache = new WeakMap();

const validShowID = id => Number.isSafeInteger(id) && id > 0;
const millis = value => (typeof value?.toMillis === "function" ? value.toMillis() :
  value instanceof Date ? value.getTime() : value);

function readIndex(snapshot) {
  const data = snapshot?.data();
  if (!data) return undefined;
  return {...data, changedAt: Number.isFinite(data.changedAt) ? data.changedAt : undefined};
}

function parseCoverage(control) {
  const from = Date.parse(control?.detailCoverageFrom);
  const through = Date.parse(control?.detailCheckedThrough);
  return Number.isFinite(from) && Number.isFinite(through) && from < through ? {from, through} : null;
}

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
  const indexRef = showID => db.collection(SHOWS_INDEX).doc(String(showID));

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
     * of `{key, fresh(entry, now, index)}`. `companions` are keys claimed
     * alongside a miss (unless another caller leases them), never on their
     * own and at no extra cost. With `showID`, the show's change index
     * document is read in the same transaction and passed to `fresh`.
     * `peerBucket` is the caller's network bucket (3 hex). `installBucket`
     * (3 hex, or null/undefined without a verified uid) adds a per-install
     * hourly miss cap. `pool` is "new" for a new install's miss and
     * "established" (the default) otherwise; see NEW_INSTALL_SHARE.
     * Returns one of:
     * - `{state: "hit", entries, index}` when every key is fresh;
     * - `{state: "wait"}` when another caller holds a lease on any key;
     * - `{state: "unavailable", entries, index}` during a recent failure's backoff;
     * - `{state: "limited", reason, retryAfterMs, entries, index}` when a limit
     *   refuses the miss (the entries let the caller serve a stale copy);
     * - `{state: "owner", token, owned, entries, index}` for an admitted miss.
     * `entries` maps each key to its stored document, or undefined.
     */
    async claim({requests, companions = [], showID, peerBucket, installBucket = null, pool = "established", now}) {
      if (!Array.isArray(requests) || !requests.length) throw new Error("Nothing to claim");
      if (typeof peerBucket !== "string" || !BUCKET.test(peerBucket)) throw new Error("Invalid peer bucket");
      if (installBucket !== null && (typeof installBucket !== "string" || !BUCKET.test(installBucket))) {
        throw new Error("Invalid install bucket");
      }
      if (!POOLS.has(pool)) throw new Error("Invalid pool");
      if (!Array.isArray(companions)) throw new Error("Invalid companions");
      if (showID !== undefined && !validShowID(showID)) throw new Error("Invalid show ID");
      const keys = [...new Set([...requests.map(request => request.key), ...companions])];
      return db.runTransaction(async tx => {
        const refs = keys.map(cacheRef);
        const snapshots = await tx.getAll(...refs, ...(showID === undefined ? [] : [indexRef(showID)]));
        const entries = new Map(keys.map((key, i) => [key, snapshots[i].data()]));
        const index = showID === undefined ? undefined : readIndex(snapshots[keys.length]);
        const needed = requests.filter(request => {
          const entry = entries.get(request.key);
          return !(entry?.expiresAt > now && request.fresh(entry, now, index));
        });
        if (!needed.length) return {state: "hit", entries, index};
        if (needed.some(request => entries.get(request.key)?.leaseUntil > now)) return {state: "wait"};
        if (needed.some(request => entries.get(request.key)?.retryAt > now)) return {state: "unavailable", entries, index};

        const refusals = [];
        const windowWait = workerWindowWait(now);
        if (windowWait) refusals.push({reason: "window", retryAfterMs: windowWait});
        const peerRef = budgetRef("peer-" + peerBucket);
        const installRef = installBucket === null ? null : budgetRef("install-" + installBucket);
        const names = ["second", "hour", "day", "hour-new", "day-new", "breaker"];
        const [peerSnapshot, secondSnapshot, hourSnapshot, daySnapshot, hourNewSnapshot, dayNewSnapshot,
          breakerSnapshot, installSnapshot] =
          await tx.getAll(peerRef, ...names.map(budgetRef), ...(installRef ? [installRef] : []));
        const breakerUntil = breakerSnapshot.data()?.retryAt;
        if (breakerUntil > now) refusals.push({reason: "breaker", retryAfterMs: breakerUntil - now});
        const counters = [
          {ref: peerRef, reason: "peer", duration: MINUTE, limit: LIMITS.peerPerMinute, snapshot: peerSnapshot},
          ...(installRef ? [{ref: installRef, reason: "install", duration: HOUR, limit: LIMITS.installPerHour,
            snapshot: installSnapshot}] : []),
          {ref: budgetRef("second"), reason: "burst", duration: SECOND, limit: LIMITS.perSecond, snapshot: secondSnapshot},
          {ref: budgetRef("hour"), reason: "hour", duration: HOUR, limit: LIMITS.perHour, snapshot: hourSnapshot},
          {ref: budgetRef("day"), reason: "day", duration: DAY, limit: LIMITS.perDay, snapshot: daySnapshot},
        ].map(counter => ({...counter, value: counterForWindow(counter.snapshot, now, counter.duration)}));
        for (const counter of counters) {
          if (counter.value.count >= counter.limit) {
            refusals.push({reason: counter.reason, retryAfterMs: untilNextWindow(now, counter.duration)});
          }
        }
        // The new-install share, counted in the same windows as the totals.
        const poolCounters = [
          {ref: budgetRef("hour-new"), window: "hour", duration: HOUR, snapshot: hourNewSnapshot,
            total: counters.find(counter => counter.reason === "hour").value},
          {ref: budgetRef("day-new"), window: "day", duration: DAY, snapshot: dayNewSnapshot,
            total: counters.find(counter => counter.reason === "day").value},
        ].map(counter => {
          const value = counterForWindow(counter.snapshot, now, counter.duration);
          // A subset counter from another window than its total counts as empty.
          const fresh = value.window === counter.total.window ? Math.min(value.count, counter.total.count) : 0;
          return {...counter, value: {window: counter.total.window, count: fresh}};
        });
        if (pool === "new") {
          for (const counter of poolCounters) {
            if (counter.value.count >= NEW_INSTALL_LIMITS[counter.window]) {
              refusals.push({reason: counter.window === "hour" ? "newInstallHour" : "newInstallDay",
                retryAfterMs: untilNextWindow(now, counter.duration)});
            }
          }
        }
        // A refused miss writes nothing. Report the refusal that clears last.
        if (refusals.length) {
          const longest = refusals.reduce((a, b) => (b.retryAfterMs > a.retryAfterMs ? b : a));
          return {state: "limited", reason: longest.reason, retryAfterMs: longest.retryAfterMs, entries, index};
        }

        const token = randomUUID();
        const owned = needed.map(request => request.key);
        // A companion rides along with this miss unless someone else holds it.
        for (const key of companions) {
          if (!owned.includes(key) && !(entries.get(key)?.leaseUntil > now)) owned.push(key);
        }
        for (const counter of counters) tx.set(counter.ref, {window: counter.value.window, count: counter.value.count + 1});
        if (pool === "new") {
          for (const counter of poolCounters) tx.set(counter.ref, {window: counter.value.window, count: counter.value.count + 1});
        }
        for (const key of owned) {
          const ref = cacheRef(key);
          if (entries.get(key)) tx.update(ref, {token, leaseUntil: now + LEASE_MS});
          else tx.set(ref, {token, leaseUntil: now + LEASE_MS, purgeAt: new Date(now + PURGE_AFTER)});
        }
        return {state: "owner", token, owned, entries, index};
      });
    },

    /**
     * Writes fetched entries that this token still owns. Each document is
     * replaced on its own, so a lost lease on one key never blocks another.
     * `fields.purgeAt` (milliseconds) sets the entry's TTL; it defaults to 7
     * days. With `index` ({showID, seasons, languages, purgeAt}), and once at
     * least one entry is written, the show's change index document is created
     * or extended in the same transaction. It keeps any recorded `changedAt`,
     * and its purgeAt never moves earlier. Returns the keys written.
     */
    async finish({token, writes, now, index}) {
      if (index !== undefined && (!validShowID(index?.showID) || !Number.isFinite(index.purgeAt))) {
        throw new Error("Invalid show index update");
      }
      return db.runTransaction(async tx => {
        const snapshots = await tx.getAll(...writes.map(write => cacheRef(write.key)),
          ...(index ? [indexRef(index.showID)] : []));
        const written = [];
        writes.forEach((write, i) => {
          const entry = snapshots[i].data();
          if (!entry || entry.token !== token || !(entry.leaseUntil > now)) return;
          const purgeAt = Number.isFinite(write.fields.purgeAt) ? write.fields.purgeAt : now + PURGE_AFTER;
          tx.set(cacheRef(write.key), {...write.fields, purgeAt: new Date(purgeAt)});
          written.push(write.key);
        });
        if (index && written.length) {
          const current = snapshots[writes.length].data() ?? {};
          const union = (old, added) => [...new Set([...(Array.isArray(old) ? old : []), ...added])]
            .sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
          const purgeAt = Math.max(index.purgeAt, millis(current.purgeAt) || 0);
          tx.set(indexRef(index.showID), {...current, showID: index.showID,
            seasons: union(current.seasons, index.seasons), languages: union(current.languages, index.languages),
            purgeAt: new Date(purgeAt)});
        }
        return written;
      });
    },

    /**
     * The changes feed's coverage, as `{from, through}` milliseconds, or null.
     * Cached per database for 10 minutes of the caller's clock.
     */
    async readCoverage({now}) {
      const cached = coverageCache.get(db);
      if (cached && now >= cached.at && now - cached.at < COVERAGE_CACHE_MS) return cached.value;
      const value = parseCoverage((await db.doc(CONTROL).get()).data());
      coverageCache.set(db, {at: now, value});
      return value;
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
      return tripTMDBBreaker(db, {now});
    },
  };
}

// ---- Shared TMDB 429 breaker --------------------------------------------------
// One document, `catalogDetailBudgets/breaker` = {retryAt: epoch ms}, that
// Show Detail checks inside its claim and Catalog Search reads before a miss.
// While `retryAt > now`, misses don't call TMDB. Either function trips it
// when TMDB answers 429.

const breakerRef = db => db.collection(BUDGETS).doc("breaker");

/** The breaker's `retryAt` (epoch ms), or null when none is recorded. */
async function readTMDBBreaker(db) {
  const retryAt = (await breakerRef(db).get()).data()?.retryAt;
  return Number.isFinite(retryAt) ? retryAt : null;
}

/**
 * Opens the breaker until `now + durationMs` (10 minutes by default). An
 * already longer opening is never shortened. `transaction` is passed to
 * runTransaction as its options: Search passes {maxAttempts: 1}, so its own
 * retry loop is the only one; Show Detail passes none and keeps the SDK
 * default.
 */
function tripTMDBBreaker(db, {now, durationMs = BREAKER_MS, transaction}) {
  if (!Number.isFinite(now) || !Number.isSafeInteger(durationMs) || durationMs < 1) {
    throw new TypeError("Invalid breaker trip");
  }
  const ref = breakerRef(db);
  const write = async tx => {
    const current = (await tx.get(ref)).data()?.retryAt;
    const retryAt = now + durationMs;
    if (!(current >= retryAt)) tx.set(ref, {retryAt});
  };
  return transaction ? db.runTransaction(write, transaction) : db.runTransaction(write);
}

module.exports = {createShowDetailStore, readTMDBBreaker, tripTMDBBreaker, workerWindowWait, SHOWS_INDEX, COVERAGE_CACHE_MS, LIMITS, NEW_INSTALL_LIMITS,
  NEW_INSTALL_SHARE, LEASE_MS, FAILURE_BACKOFF, BREAKER_MS, PURGE_AFTER,
  CACHE, BUDGETS};

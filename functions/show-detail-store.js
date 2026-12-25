"use strict";

const {randomUUID} = require("node:crypto");
const {CONTROL} = require("./catalog-store");
const {readCatalogShows} = require("./catalog-cards");
const {DETAIL_LIMITS, validateDetailLimits} = require("./catalog-projects");

const SECOND = 1000;
const MINUTE = 60 * SECOND;
const HOUR = 60 * MINUTE;
const DAY = 24 * HOUR;
const LEASE_MS = 15 * SECOND;
const FAILURE_BACKOFF = 5 * SECOND;
const BREAKER_MS = 10 * MINUTE;
const PURGE_AFTER = 7 * DAY;

// Limits count misses only; cache hits never touch these counters. The values
// are per project, in catalog-projects.js.
//
// Pools. A new install's misses (ID token auth_time under 24 h old) and an
// unverified caller's (no verified uid, which only happens outside enforce
// mode) may each use at most their own share of the hourly and daily totals,
// rounded down. Established installs have no share of their own: they may use
// whatever the other two leave. So neither fresh accounts nor callers with no
// account can use up what established users rely on.
// The `hour` and `day` documents count every miss (the true upstream totals);
// `hour-new`, `day-new`, `hour-unverified` and `day-unverified` count one
// pool's part of the same window. The per-second burst limit is a TMDB rate
// guard, not a budget, and has no shares.
const POOLS = new Set(["new", "established", "unverified"]);
const POOL_REASONS = {new: {hour: "newInstallHour", day: "newInstallDay"},
  unverified: {hour: "unverifiedHour", day: "unverifiedDay"}};
const BUCKET = /^[a-f0-9]{3}$/;

const CACHE = "catalogDetailCache";
const BUDGETS = "catalogDetailBudgets";
// One document per cached finished show, keyed by show ID. The catalog job
// records `changedAt` on it from TMDB's changes feed.
const SHOWS_INDEX = "catalogDetailShows";
// The job's feed coverage changes at most once per catalog run; re-read it
// every 10 minutes.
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

// A budget document holds one counter, except a network's, which holds its
// minute and its hour (the same field names as Search's network documents).
const COUNTER = Object.freeze({window: "window", count: "count"});
const HOUR_COUNTER = Object.freeze({window: "hourWindow", count: "hourCount"});

// `fields` names where the window and its count are stored in the document.
function counterForWindow(data, now, duration, fields = COUNTER) {
  const window = Math.floor(now / duration);
  // As in search-store.js: never move a counter's window backwards (clock skew).
  if (data && data[fields.window] >= window && Number.isSafeInteger(data[fields.count])) {
    return {window: data[fields.window], count: data[fields.count]};
  }
  return {window, count: 0};
}

const untilNextWindow = (now, duration) => (Math.floor(now / duration) + 1) * duration - now;

/**
 * Firestore store for Show Detail. `keys` are already-hashed document IDs.
 * Each entry holds either a projected `payload` or `notFound: true`, plus
 * `fetchedAt`, `expiresAt` and `purgeAt`. A lease (`token`, `leaseUntil`) is
 * layered on top without erasing the previous payload, so a failed refresh can
 * still serve it as stale. `limits` is checked by validateDetailLimits and
 * defaults to the closed project's. `showEvidence` is the project's caption
 * setting, the same one Search gets.
 */
function createShowDetailStore(db, {limits = DETAIL_LIMITS, showEvidence = false} = {}) {
  if (typeof showEvidence !== "boolean") throw new Error("Show Detail showEvidence must be a boolean");
  const limit = validateDetailLimits(limits);
  const poolTotals = {
    new: {hour: Math.floor(limit.perHour * limit.newInstallShare), day: Math.floor(limit.perDay * limit.newInstallShare)},
    unverified: {hour: Math.floor(limit.perHour * limit.unverifiedShare),
      day: Math.floor(limit.perDay * limit.unverifiedShare)},
  };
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
     * `peerBucket` is the caller's network bucket (3 hex), with a minute and
     * an hourly miss cap. `wideBucket` (3 hex, or null for IPv4) is the wider
     * IPv6 network around it, with an hourly cap of its own. `installBucket`
     * (3 hex, or null without a verified uid) adds a per-install hourly miss
     * cap. `pool` is "new" or "established" for a verified caller and
     * "unverified" (the default without an install bucket) otherwise; see
     * POOLS.
     * Returns one of:
     * - `{state: "hit", entries, index}` when every key is fresh;
     * - `{state: "wait"}` when another caller holds a lease on any key;
     * - `{state: "unavailable", entries, index}` during a recent failure's backoff;
     * - `{state: "limited", reason, retryAfterMs, entries, index}` when a limit
     *   refuses the miss (the entries let the caller serve a stale copy);
     * - `{state: "owner", token, owned, entries, index}` for an admitted miss.
     * `entries` maps each key to its stored document, or undefined.
     */
    async claim({requests, companions = [], showID, peerBucket, wideBucket = null, installBucket = null,
      pool = installBucket === null ? "unverified" : "established", now}) {
      if (!Array.isArray(requests) || !requests.length) throw new Error("Nothing to claim");
      if (typeof peerBucket !== "string" || !BUCKET.test(peerBucket)) throw new Error("Invalid peer bucket");
      if (wideBucket !== null && (typeof wideBucket !== "string" || !BUCKET.test(wideBucket))) {
        throw new Error("Invalid wide bucket");
      }
      if (installBucket !== null && (typeof installBucket !== "string" || !BUCKET.test(installBucket))) {
        throw new Error("Invalid install bucket");
      }
      if (!POOLS.has(pool)) throw new Error("Invalid pool");
      // Only a verified caller has an install; an unverified one has none.
      if ((pool === "unverified") !== (installBucket === null)) throw new Error("Invalid pool for this caller");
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
        const peerRef = budgetRef("peer-" + peerBucket);
        const wideRef = wideBucket === null ? null : budgetRef("wide-" + wideBucket);
        const installRef = installBucket === null ? null : budgetRef("install-" + installBucket);
        const poolRefs = pool === "established" ? [] : ["hour-" + pool, "day-" + pool].map(budgetRef);
        const [breaker, peer, second, hour, day, ...rest] = (await tx.getAll(budgetRef("breaker"), peerRef,
          ...["second", "hour", "day"].map(budgetRef), ...poolRefs,
          ...(installRef ? [installRef] : []), ...(wideRef ? [wideRef] : []))).map(snapshot => snapshot.data());
        if (breaker?.retryAt > now) refusals.push({reason: "breaker", retryAfterMs: breaker.retryAt - now});
        const counters = [
          {ref: peerRef, reason: "peer", duration: MINUTE, limit: limit.peerPerMinute, data: peer},
          {ref: peerRef, reason: "peerHour", duration: HOUR, limit: limit.peerPerHour, data: peer, fields: HOUR_COUNTER},
          ...(wideRef ? [{ref: wideRef, reason: "wideHour", duration: HOUR, limit: limit.widePerHour, data: rest.at(-1)}] : []),
          ...(installRef ? [{ref: installRef, reason: "install", duration: HOUR, limit: limit.installPerHour,
            data: rest[poolRefs.length]}] : []),
          {ref: budgetRef("second"), reason: "burst", duration: SECOND, limit: limit.perSecond, data: second},
          {ref: budgetRef("hour"), reason: "hour", duration: HOUR, limit: limit.perHour, data: hour},
          {ref: budgetRef("day"), reason: "day", duration: DAY, limit: limit.perDay, data: day},
        ].map(counter => ({...counter, value: counterForWindow(counter.data, now, counter.duration, counter.fields)}));
        // The caller's pool, counted in the same windows as the totals.
        poolRefs.forEach((ref, i) => {
          const period = i === 0 ? "hour" : "day";
          const {duration, value: total} = counters.find(counter => counter.reason === period);
          const value = counterForWindow(rest[i], now, duration);
          // A pool counter from another window than its total counts as empty.
          const used = value.window === total.window ? Math.min(value.count, total.count) : 0;
          counters.push({ref, reason: POOL_REASONS[pool][period], duration, limit: poolTotals[pool][period],
            value: {window: total.window, count: used}});
        });
        for (const counter of counters) {
          if (counter.value.count >= counter.limit) {
            refusals.push({reason: counter.reason, retryAfterMs: untilNextWindow(now, counter.duration)});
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
        // One write per document: a network's two counters share one.
        const updates = new Map();
        for (const {ref, value, fields = COUNTER} of counters) {
          const update = updates.get(ref.path) ?? {ref, data: {}};
          Object.assign(update.data, {[fields.window]: value.window, [fields.count]: value.count + 1});
          updates.set(ref.path, update);
        }
        for (const {ref, data} of updates.values()) tx.set(ref, data);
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

    /** Our catalog's rows for recommended shows, as Search reads them. */
    readShows: ids => readCatalogShows(db, ids, {showEvidence}),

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
// when TMDB answers 429, and so does the catalog job, which doesn't read it.
// The season alert checks trip it and stop while it's open.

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
 * retry loop is the only one; Show Detail and the catalog job pass none and
 * keep the SDK default.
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

module.exports = {createShowDetailStore, readTMDBBreaker, tripTMDBBreaker, SHOWS_INDEX, COVERAGE_CACHE_MS,
  LEASE_MS, FAILURE_BACKOFF, BREAKER_MS, PURGE_AFTER, CACHE, BUDGETS};

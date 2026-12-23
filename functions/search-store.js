"use strict";

const {randomUUID} = require("node:crypto");
const {CONTROL, SHOWS, WORK, showPath, workPath} = require("./catalog-store");
const {allowedAdmissions} = require("./catalog-capacity");

const {servingContext} = require("./discover-page");
const {withTransientRetry} = require("./firestore-retry");
const {SEARCH_LIMITS, validateSearchLimits} = require("./catalog-projects");
const {readTMDBBreaker, tripTMDBBreaker} = require("./show-detail-store");

const MINUTE = 60000;
const HOUR = 60 * MINUTE;
const LEASE_MS = 10000;
const POSITIVE_TTL = 15 * MINUTE;
const EMPTY_TTL = 2 * MINUTE;
const FAILURE_BACKOFF = 5000;

const DAY = 24 * HOUR;
const HEX = /^[a-f0-9]+$/;
const BUCKET = /^[a-f0-9]{3}$/;
const POOLS = new Set(["new", "established", "unverified"]);
const MAX_PROBES = 3;
// One SDK attempt per runTransaction call. The SDK's own retries (default 5)
// include RESOURCE_EXHAUSTED, which it backs off for up to 60 s: past the
// function's 20 s timeout. So the outer loop (withTransientRetry, at most 3
// attempts within the claim's 3 s) is the only retry policy, and it never
// retries RESOURCE_EXHAUSTED.
const TRANSACTION = Object.freeze({maxAttempts: 1});
// The outer loop's backoff: full jitter up to 500 ms before the second
// attempt and up to 1 s before the third. Two transactions that abort each
// other need that spread to stop colliding again (the SDK's own spacing,
// which used to do this, is gone with maxAttempts 1).
const RETRY_BACKOFF = Object.freeze({baseMs: 500, maxMs: 1000});
// After every probed shard refused a pool, the same pool is refused on this
// instance for this long without probing again (refused claims stay cheap).
const REFUSAL_MEMORY_MS = 5000;
const SHARD_REASONS = new Set(["upstream", "upstreamDay", "newInstall", "unverified"]);
// Clock skew allowed between instances when reading the shared breaker.
const BREAKER_SKEW_MS = 60000;

const count = value => (Number.isSafeInteger(value) && value > 0 ? value : 0);

// A fixed window's stored state: the stored window if it's current (or ahead,
// with clock skew: never move a window backwards), otherwise the current one
// with every listed count at 0. Missing or malformed counts read as 0.
function windowed(data, windowField, countFields, now, duration) {
  const window = Math.floor(now / duration);
  const stored = data?.[windowField];
  if (Number.isSafeInteger(stored) && stored >= window) {
    return {window: stored, counts: Object.fromEntries(countFields.map(field => [field, count(data[field])]))};
  }
  return {window, counts: Object.fromEntries(countFields.map(field => [field, 0]))};
}

// The newTitles admission counter: `{window, count}`.
function counterForWindow(snapshot, now, duration) {
  const previous = snapshot.data();
  const window = Math.floor(now / duration);
  if (previous && previous.window >= window) return previous;
  return {window, count: 0};
}

/**
 * Shard `i` of `n`'s share of `total`: the shares add up to exactly `total`,
 * and the first `total % n` shards get one more.
 */
function shardCap(total, i, n) {
  return Math.floor(total / n) + (i < total % n ? 1 : 0);
}

// What a cache entry alone decides: a fresh result, someone else's lease, or a
// recent failure's backoff. Anything else (no entry, an expired one) is a miss.
function servable(entry, now) {
  if (entry?.expiresAt > now && Array.isArray(entry.matches)) return {state: "hit", matches: entry.matches};
  if (entry?.leaseUntil > now) return {state: "wait"};
  if (entry?.retryAt > now) return {state: "unavailable", retryAfterMs: entry.retryAt - now};
  return null;
}

/**
 * `admissionThreshold` is required: the catalog size at which Search stops
 * adding the shows it finds. 0 means Search never adds one.
 * Transient Firestore errors are retried (firestore-retry.js); `sleep`,
 * `onRetry` and `retryBudget` are passed through to withTransientRetry, and
 * `onFailure({code})` is called when an operation fails for good.
 */
function createSearchStore(db, {admissionThreshold, limits = SEARCH_LIMITS, random = Math.random, sleep, onRetry,
  onFailure, retryBudget, contentionBudgetMs, clock = Date.now, showEvidence = false} = {}) {
  if (!(Number.isSafeInteger(admissionThreshold) && admissionThreshold >= 0)) {
    throw new Error("Search admissionThreshold must be a non-negative integer");
  }
  if (typeof showEvidence !== "boolean") throw new Error("Search showEvidence must be a boolean");
  const limit = validateSearchLimits(limits);
  if (typeof random !== "function") throw new TypeError("random must be a function");
  const shards = limit.shards;
  // Each pool's hour and day totals. Established callers have no pool cap of
  // their own: they may use whatever the other pools leave.
  const poolTotals = {
    new: {hour: Math.floor(limit.upstreamPerHour * limit.newInstallShare),
      day: Math.floor(limit.upstreamPerDay * limit.newInstallShare)},
    unverified: {hour: Math.floor(limit.upstreamPerHour * limit.unverifiedShare),
      day: Math.floor(limit.upstreamPerDay * limit.unverifiedShare)},
  };
  const cacheRef = key => db.collection("catalogSearchCache").doc(key);
  const budgetRef = name => db.collection("catalogSearchBudgets").doc(name);
  if (contentionBudgetMs !== undefined && !(Number.isSafeInteger(contentionBudgetMs) && contentionBudgetMs >= 0)) {
    throw new TypeError("contentionBudgetMs must be a non-negative integer");
  }
  const retryOptions = {clock, ...RETRY_BACKOFF,
    ...(sleep ? {sleep} : {}), ...(onRetry ? {onRetry} : {}), ...(retryBudget !== undefined ? {retryBudget} : {}),
    ...(contentionBudgetMs !== undefined ? {contentionBudgetMs} : {}),
  };
  // The latest breaker `retryAt` this instance has read or written.
  let breakerOpenUntil = null;
  // pool -> {reason, from, until}: a recent refusal by every probed shard
  // (caller time). Checked before any transaction, so the network limits
  // aren't consulted for it; nothing is counted either.
  const refusedPools = new Map();
  // `onFailure({code})` hears about every Firestore operation that still
  // failed after its retries (code is the gRPC code, or "none").
  const retry = async (fn, extra) => {
    try {
      return await withTransientRetry(fn, {...retryOptions, ...extra});
    } catch (error) {
      onFailure?.({code: error?.code ?? "none"});
      throw error;
    }
  };

  // One claim transaction against one shard. Returns a claim result, or
  // `{state: "shardFull", reason}` when only this shard refuses (commits
  // nothing, so the caller can try the next).
  async function claimOnShard(tx, {ref, token, clientKey, wideBucket, installBucket, pool, now, shard}) {
    // `now` is this attempt's time (see claim), so a retry that runs late
    // checks windows and writes its lease against the time it commits.
    const entry = (await tx.get(ref)).data();
    if (entry?.token === token && entry.leaseUntil > now) return {state: "owner", token};
    const settled = servable(entry, now);
    if (settled) return settled;

    // 4,096 fixed network, /48 and install buckets bound the stored counters.
    // Callers sharing a bucket share its allowance.
    const clientRef = budgetRef("client-" + clientKey.slice(0, 3));
    const wideRef = wideBucket === null ? null : budgetRef("wide-" + wideBucket);
    const installRef = installBucket === null ? null : budgetRef("install-" + installBucket);
    const shardRef = budgetRef("upstream-shard-" + shard);
    const [clientSnapshot, shardSnapshot, ...callerSnapshots] = await tx.getAll(clientRef, shardRef,
      ...(installRef ? [installRef] : []), ...(wideRef ? [wideRef] : []));
    const clientData = clientSnapshot.data();
    const minute = windowed(clientData, "window", ["count"], now, MINUTE);
    const networkHour = windowed(clientData, "hourWindow", ["hourCount"], now, HOUR);
    const install = installRef ? windowed(callerSnapshots[0].data(), "window", ["count"], now, HOUR) : null;
    const wide = wideRef ? windowed(callerSnapshots.at(-1).data(), "window", ["count"], now, HOUR) : null;
    // The caller's own limits: no other shard would change these answers.
    if (minute.counts.count >= limit.networkPerMinute) return {state: "limited", reason: "network"};
    if (networkHour.counts.hourCount >= limit.networkPerHour) return {state: "limited", reason: "networkHour"};
    if (wide && wide.counts.count >= limit.widePerHour) return {state: "limited", reason: "wideHour"};
    if (install && install.counts.count >= limit.installPerHour) return {state: "limited", reason: "install"};

    const shardData = shardSnapshot.data();
    const hour = windowed(shardData, "hourWindow", ["hourCount", "newHourCount", "unverifiedHourCount"], now, HOUR);
    const day = windowed(shardData, "dayWindow", ["dayCount", "newDayCount", "unverifiedDayCount"], now, DAY);
    if (hour.counts.hourCount >= shardCap(limit.upstreamPerHour, shard, shards)) return {state: "shardFull", reason: "upstream"};
    if (day.counts.dayCount >= shardCap(limit.upstreamPerDay, shard, shards)) return {state: "shardFull", reason: "upstreamDay"};
    const poolReason = pool === "new" ? "newInstall" : "unverified";
    if (pool !== "established" && (hour.counts[pool + "HourCount"] >= shardCap(poolTotals[pool].hour, shard, shards) ||
        day.counts[pool + "DayCount"] >= shardCap(poolTotals[pool].day, shard, shards))) {
      return {state: "shardFull", reason: poolReason};
    }

    tx.set(clientRef, {window: minute.window, count: minute.counts.count + 1,
      hourWindow: networkHour.window, hourCount: networkHour.counts.hourCount + 1});
    if (wideRef) tx.set(wideRef, {window: wide.window, count: wide.counts.count + 1});
    if (installRef) tx.set(installRef, {window: install.window, count: install.counts.count + 1});
    const next = {hourWindow: hour.window, ...hour.counts, dayWindow: day.window, ...day.counts};
    next.hourCount += 1;
    next.dayCount += 1;
    if (pool !== "established") {
      next[pool + "HourCount"] += 1;
      next[pool + "DayCount"] += 1;
    }
    tx.set(shardRef, next);
    tx.set(ref, {token, leaseUntil: now + LEASE_MS, purgeAt: new Date(now + 24 * HOUR)});
    return {state: "owner", token};
  }

  // Token-fenced replacement of a lease. `settledBy` records the token that
  // wrote the result, so a retry after a commit that did go through (an
  // ambiguous DEADLINE_EXCEEDED) still reports success.
  // `fieldsAt(at)` builds the replacement for the attempt's time `at`: the
  // caller's `now` plus the real time spent so far, read at each attempt.
  async function replaceOwned(key, token, now, fieldsAt) {
    const ref = cacheRef(key);
    const startedAt = clock();
    return retry(() => db.runTransaction(async tx => {
      const at = now + Math.max(0, clock() - startedAt);
      const entry = (await tx.get(ref)).data();
      if (entry?.settledBy === token) return true;
      if (!entry || entry.token !== token || entry.leaseUntil <= at) return false;
      tx.set(ref, {...fieldsAt(at), settledBy: token, purgeAt: new Date(at + 24 * HOUR)});
      return true;
    }, TRANSACTION), {startedAt});
  }

  // A breaker further out than one full opening (plus skew) wasn't written
  // by a trip; it counts as closed, so a bad write can't block misses forever.
  function breakerUntil(retryAt, now) {
    return Number.isFinite(retryAt) && retryAt <= now + limit.breakerMs + BREAKER_SKEW_MS ? retryAt : null;
  }

  return {
    /**
     * `clientKey` is a hex hash of the caller's network; its first 3 hex pick
     * the network bucket (per-minute and per-hour caps). `wideBucket` (3 hex,
     * or null for IPv4) is the wider IPv6 network around it, with an hourly
     * cap of its own. `installBucket` (3 hex) is set only for a verified
     * caller and adds the per-install hourly cap. `pool` is "new" or
     * "established" for a verified caller and "unverified" (the default
     * without an install bucket) otherwise.
     *
     * The global budget is split over `limits.shards` documents, each capped
     * at its exact share of the hour and day totals and of each pool's share.
     * A claim starts at a random shard (never derived from the caller or the
     * query) and tries at most 3 in turn, one transaction each; a full shard
     * commits nothing. While the shared TMDB breaker is open a miss is
     * refused with reason "breaker". Returns hit, wait, unavailable, owner or
     * `{state: "limited", reason}`.
     */
    async claim({key, clientKey, wideBucket = null, installBucket = null,
      pool = installBucket === null ? "unverified" : "established", now}) {
      if (typeof clientKey !== "string" || clientKey.length < 3 || !HEX.test(clientKey)) throw new Error("Invalid client key");
      if (wideBucket !== null && (typeof wideBucket !== "string" || !BUCKET.test(wideBucket))) {
        throw new Error("Invalid wide bucket");
      }
      if (installBucket !== null && (typeof installBucket !== "string" || !BUCKET.test(installBucket))) {
        throw new Error("Invalid install bucket");
      }
      if (!POOLS.has(pool)) throw new Error("Invalid pool");
      // Only a verified caller has an install; an unverified one has none.
      if ((pool === "unverified") !== (installBucket === null)) throw new Error("Invalid pool for this caller");
      const ref = cacheRef(key);
      // One time limit for the whole claim: the plain read, the breaker read
      // and every shard probe share it.
      const startedAt = clock();
      const timed = fn => retry(fn, {startedAt});
      // Plain read first: hits and wait polls take no transaction or lock.
      // The handler has already spent its step-6 token (guard.admit()).
      const seen = servable((await timed(() => ref.get())).data(), now);
      if (seen) return seen;
      // Every probed shard refused this pool a moment ago: refuse again at
      // once, for the cost of the plain read above.
      const remembered = refusedPools.get(pool);
      if (remembered && remembered.until > now && remembered.from <= now) {
        return {state: "limited", reason: remembered.reason};
      }
      // Show Detail's TMDB 429 breaker, shared: while it's open a miss is
      // refused before any budget is spent, and hits (above) are still served.
      // An opening this instance has already seen skips the read.
      if (!(breakerOpenUntil > now)) breakerOpenUntil = breakerUntil(await timed(() => readTMDBBreaker(db)), now);
      if (breakerOpenUntil > now) return {state: "limited", reason: "breaker"};
      // One token per claim, made before any retry: a retried transaction
      // that finds its own lease (the earlier commit went through) carries on
      // as the owner without counting the miss again.
      const token = randomUUID();
      const first = Math.min(shards - 1, Math.floor(random() * shards));
      let refusal;
      for (let probe = 0; probe < Math.min(MAX_PROBES, shards); probe++) {
        const shard = (first + probe) % shards;
        const result = await timed(() => db.runTransaction(tx => claimOnShard(tx, {ref, token, clientKey, wideBucket,
          installBucket, pool, shard, now: now + Math.max(0, clock() - startedAt)}), TRANSACTION));
        if (result.state !== "shardFull") return result;
        refusal = result.reason;
      }
      if (SHARD_REASONS.has(refusal)) {
        // Never past the window that refused: the next hour (or UTC day, for
        // the daily cap) starts with fresh counts.
        const period = refusal === "upstreamDay" ? DAY : HOUR;
        const windowEnd = (Math.floor(now / period) + 1) * period;
        refusedPools.set(pool, {reason: refusal, from: now, until: Math.min(now + REFUSAL_MEMORY_MS, windowEnd)});
      }
      return {state: "limited", reason: refusal};
    },

    finish({key, token, matches, now}) {
      return replaceOwned(key, token, now, at => ({
        matches, expiresAt: at + (matches.length ? POSITIVE_TTL : EMPTY_TTL),
      }));
    },

    /** Releases the lease after a failed fill, with a 5 s backoff. */
    fail({key, token, now}) {
      return replaceOwned(key, token, now, at => ({retryAt: at + FAILURE_BACKOFF}));
    },

    /**
     * Releases the lease with no backoff, after a refusal that wasn't the
     * page's fault (the TMDB rate limit, the breaker): the next caller makes
     * a fresh claim instead of getting 503. The miss stays counted.
     */
    release({key, token, now}) {
      return replaceOwned(key, token, now, () => ({}));
    },

    /**
     * Opens the shared TMDB breaker (Show Detail's document) for
     * `limits.breakerMs` after TMDB answered a search with 429. Never
     * shortens a longer opening.
     */
    async tripBreaker({now}) {
      await retry(() => tripTMDBBreaker(db, {now, durationMs: limit.breakerMs, transaction: TRANSACTION}));
      breakerOpenUntil = Math.max(breakerOpenUntil ?? 0, now + limit.breakerMs);
    },

    async readShows(ids) {
      if (!ids.length) return [];
      const paths = [CONTROL, ...ids.map(showPath), ...ids.map(workPath)];
      const [control, ...documents] = await db.getAll(...paths.map(path => db.doc(path)));
      return ids.map((id, index) => {
        const row = documents[index].data();
        if (!row) return undefined;
        const work = documents[ids.length + index].data();
        // The fence, lease included, comes from the stored row alone.
        return {...row, servingContext: servingContext(row, work, control.data(), {showEvidence})};
      });
    },

    // Only admit missing TMDB matches. The scheduled worker owns all evidence.
    // Returns a status for info-level logging; a full catalog or a failed
    // count is an expected outcome, not an error.
    async admitMissing(ids, now) {
      const candidates = [...new Set(ids)].slice(0, 4);
      if (!candidates.length) return {status: "none", admitted: 0, refused: 0};
      // Search adds no shows in this project: no read, no write.
      if (admissionThreshold === 0) return {status: "disabled", admitted: 0, refused: candidates.length};
      const budget = budgetRef("newTitles");
      // Safe to retry: a retry after a commit finds the work records it made
      // and admits nothing more.
      return retry(() => db.runTransaction(async tx => {
        const counter = counterForWindow(await tx.get(budget), now, 6 * HOUR);
        const remaining = 12 - counter.count;
        if (remaining <= 0) return {status: "budget_exhausted", admitted: 0, refused: 0};
        const refs = [...candidates.map(id => db.doc(workPath(id))), ...candidates.map(id => db.doc(showPath(id)))];
        const snapshots = await tx.getAll(...refs);
        const existing = candidates.filter((_, i) => snapshots[i].exists || snapshots[candidates.length + i].exists);
        const unknown = candidates.filter(id => !existing.includes(id));
        if (!unknown.length) return {status: "none", admitted: 0, refused: 0};
        let workCount;
        let showCount;
        try {
          // Sequential, so no aggregate read is still in flight at commit.
          workCount = (await tx.get(db.collection(WORK).count())).data().count;
          showCount = (await tx.get(db.collection(SHOWS).count())).data().count;
          if (![workCount, showCount].every(count => Number.isSafeInteger(count) && count >= 0)) {
            throw new Error("Invalid catalog count");
          }
        } catch {
          return {status: "count_failed", admitted: 0, refused: unknown.length};
        }
        const allowed = allowedAdmissions({ids: unknown, existing, workCount, showCount,
          threshold: admissionThreshold}).slice(0, remaining);
        const refused = unknown.length - allowed.length;
        if (!allowed.length) return {status: "catalog_full", admitted: 0, refused, workCount, showCount};
        const additions = snapshots.slice(0, candidates.length)
            .filter((_, i) => allowed.includes(candidates[i])).map(snapshot => snapshot.ref);
        for (const ref of additions) tx.create(ref, {dueAt: new Date(now).toISOString()});
        tx.set(budget, {window: counter.window, count: counter.count + additions.length});
        return {status: "admitted", admitted: additions.length, refused};
      }, TRANSACTION));
    },
  };
}

module.exports = {createSearchStore, shardCap};

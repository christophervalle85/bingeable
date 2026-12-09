"use strict";

const {randomUUID} = require("node:crypto");
const {CONTROL, SHOWS, WORK, showPath, workPath} = require("./catalog-store");
const {allowedAdmissions} = require("./catalog-capacity");

const {servingContext} = require("./discover-page");
const {withTransientRetry} = require("./firestore-retry");

const MINUTE = 60000;
const HOUR = 60 * MINUTE;
const LEASE_MS = 10000;
const POSITIVE_TTL = 15 * MINUTE;
const EMPTY_TTL = 2 * MINUTE;
const FAILURE_BACKOFF = 5000;

// Misses only. Cache hits never touch these counters.
const LIMITS = Object.freeze({clientPerMinute: 6, installPerHour: 10, upstreamPerHour: 100});
// New-install pool, as in show-detail-store.js: `upstream` counts every miss,
// `upstream-new` the misses from new installs (ID token auth_time under 24 h).
// New installs may use at most 25% of the hourly upstream budget (rounded
// down); everyone else is limited only by the total, including any unused
// part of the new-install share.
const NEW_INSTALL_SHARE = 0.25;
const NEW_INSTALL_LIMIT = Math.floor(LIMITS.upstreamPerHour * NEW_INSTALL_SHARE);
const HEX = /^[a-f0-9]+$/;
const BUCKET = /^[a-f0-9]{3}$/;

function counterForWindow(snapshot, now, duration) {
  const previous = snapshot.data();
  const window = Math.floor(now / duration);
  if (previous && previous.window >= window) return previous;
  return {window, count: 0};
}

// What a cache entry alone decides: a fresh result, someone else's lease, or a
// recent failure's backoff. Anything else (no entry, an expired one) is a miss.
function servable(entry, now) {
  if (entry?.expiresAt > now && Array.isArray(entry.matches)) return {state: "hit", matches: entry.matches};
  if (entry?.leaseUntil > now) return {state: "wait"};
  if (entry?.retryAt > now) return {state: "unavailable"};
  return null;
}

/**
 * A null `admissionThreshold` (production) admits as before. With a threshold,
 * Search shares the catalog size limit with the scheduled worker.
 * Transient Firestore errors are retried (firestore-retry.js); `sleep`,
 * `onRetry` and `retryBudget` are passed through to withTransientRetry.
 */
function createSearchStore(db, {admissionThreshold = null, sleep, onRetry, retryBudget} = {}) {
  if (admissionThreshold !== null && !(Number.isSafeInteger(admissionThreshold) && admissionThreshold >= 0)) {
    throw new Error("Search admissionThreshold must be null or a non-negative integer");
  }
  const cacheRef = key => db.collection("catalogSearchCache").doc(key);
  const budgetRef = name => db.collection("catalogSearchBudgets").doc(name);
  const retryOptions = {
    ...(sleep ? {sleep} : {}), ...(onRetry ? {onRetry} : {}), ...(retryBudget !== undefined ? {retryBudget} : {}),
  };
  const retry = fn => withTransientRetry(fn, retryOptions);

  // Token-fenced replacement of a lease. `settledBy` records the token that
  // wrote the result, so a retry after a commit that did go through (an
  // ambiguous DEADLINE_EXCEEDED) still reports success.
  async function replaceOwned(key, token, now, fields) {
    const ref = cacheRef(key);
    return retry(() => db.runTransaction(async tx => {
      const entry = (await tx.get(ref)).data();
      if (entry?.settledBy === token) return true;
      if (!entry || entry.token !== token || entry.leaseUntil <= now) return false;
      tx.set(ref, {...fields, settledBy: token, purgeAt: new Date(now + 24 * HOUR)});
      return true;
    }));
  }

  return {
    /**
     * `clientKey` is a hex hash of the caller's network; its first 3 hex pick
     * the per-minute client bucket. `installBucket` (3 hex, or null/undefined
     * without a verified uid) adds the per-install hourly cap. `pool` is "new"
     * for a new install's miss, "established" (default) otherwise.
     * A refusal is `{state: "limited", reason}`.
     */
    async claim({key, clientKey, installBucket = null, pool = "established", now}) {
      if (typeof clientKey !== "string" || clientKey.length < 3 || !HEX.test(clientKey)) throw new Error("Invalid client key");
      if (installBucket !== null && (typeof installBucket !== "string" || !BUCKET.test(installBucket))) {
        throw new Error("Invalid install bucket");
      }
      if (pool !== "new" && pool !== "established") throw new Error("Invalid pool");
      const ref = cacheRef(key);
      // Plain read first: hits and wait polls take no transaction or lock.
      // The handler has already spent its step-6 token (guard.admit()).
      const seen = servable((await retry(() => ref.get())).data(), now);
      if (seen) return seen;
      // One token per claim, made before any retry: a retried transaction
      // that finds its own lease (the earlier commit went through) carries on
      // as the owner without counting the miss again.
      const token = randomUUID();
      return retry(() => db.runTransaction(async tx => {
        const entry = (await tx.get(ref)).data();
        if (entry?.token === token && entry.leaseUntil > now) return {state: "owner", token};
        const settled = servable(entry, now);
        if (settled) return settled;

        // Use 4096 fixed client and install buckets to put an upper bound on
        // stored counters. Callers sharing a bucket share its miss allowance.
        const clientRef = budgetRef("client-" + clientKey.slice(0, 3));
        const installRef = installBucket === null ? null : budgetRef("install-" + installBucket);
        const globalRef = budgetRef("upstream");
        const newRef = budgetRef("upstream-new");
        const [clientSnapshot, globalSnapshot, newSnapshot, installSnapshot] =
          await tx.getAll(clientRef, globalRef, newRef, ...(installRef ? [installRef] : []));
        const client = counterForWindow(clientSnapshot, now, MINUTE);
        const global = counterForWindow(globalSnapshot, now, HOUR);
        const storedNew = counterForWindow(newSnapshot, now, HOUR);
        // A subset counter from another window than the total counts as empty.
        const fresh = {window: global.window,
          count: storedNew.window === global.window ? Math.min(storedNew.count, global.count) : 0};
        const install = installRef ? counterForWindow(installSnapshot, now, HOUR) : null;
        if (client.count >= LIMITS.clientPerMinute) return {state: "limited", reason: "client"};
        if (install && install.count >= LIMITS.installPerHour) return {state: "limited", reason: "install"};
        if (global.count >= LIMITS.upstreamPerHour) return {state: "limited", reason: "upstream"};
        if (pool === "new" && fresh.count >= NEW_INSTALL_LIMIT) return {state: "limited", reason: "newInstall"};

        tx.set(clientRef, {...client, count: client.count + 1});
        if (installRef) tx.set(installRef, {window: install.window, count: install.count + 1});
        tx.set(globalRef, {...global, count: global.count + 1});
        if (pool === "new") tx.set(newRef, {window: fresh.window, count: fresh.count + 1});
        tx.set(ref, {token, leaseUntil: now + LEASE_MS, purgeAt: new Date(now + 24 * HOUR)});
        return {state: "owner", token};
      }));
    },

    finish({key, token, matches, now}) {
      return replaceOwned(key, token, now, {
        matches, expiresAt: now + (matches.length ? POSITIVE_TTL : EMPTY_TTL),
      });
    },

    fail({key, token, now}) {
      return replaceOwned(key, token, now, {retryAt: now + FAILURE_BACKOFF});
    },

    async readShows(ids) {
      if (!ids.length) return [];
      const paths = [CONTROL, ...ids.map(showPath), ...ids.map(workPath)];
      const [control, ...documents] = await db.getAll(...paths.map(path => db.doc(path)));
      return ids.map((id, index) => {
        const row = documents[index].data();
        if (!row) return undefined;
        const work = documents[ids.length + index].data();
        return {...row, servingContext: servingContext(row, work, control.data())};
      });
    },

    // Only admit missing TMDB matches. The scheduled worker owns all evidence.
    // Returns a status for info-level logging; a full catalog or a failed
    // count is an expected outcome, not an error.
    async admitMissing(ids, now) {
      const candidates = [...new Set(ids)].slice(0, 4);
      if (!candidates.length) return {status: "none", admitted: 0, refused: 0};
      const budget = budgetRef("newTitles");
      // Safe to retry: a retry after a commit finds the work records it made
      // and admits nothing more.
      return retry(() => db.runTransaction(async tx => {
        const counter = counterForWindow(await tx.get(budget), now, 6 * HOUR);
        const remaining = 12 - counter.count;
        if (remaining <= 0) return {status: "budget_exhausted", admitted: 0, refused: 0};
        let additions;
        let refused = 0;
        if (admissionThreshold === null) {
          const snapshots = await tx.getAll(...candidates.map(id => db.doc(workPath(id))));
          additions = snapshots.filter(snapshot => !snapshot.exists).slice(0, remaining).map(snapshot => snapshot.ref);
        } else {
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
          refused = unknown.length - allowed.length;
          if (!allowed.length) return {status: "catalog_full", admitted: 0, refused, workCount, showCount};
          additions = snapshots.slice(0, candidates.length)
              .filter((_, i) => allowed.includes(candidates[i])).map(snapshot => snapshot.ref);
        }
        if (!additions.length) return {status: "none", admitted: 0, refused};
        for (const ref of additions) tx.create(ref, {dueAt: new Date(now).toISOString()});
        tx.set(budget, {window: counter.window, count: counter.count + additions.length});
        return {status: "admitted", admitted: additions.length, refused};
      }));
    },
  };
}

module.exports = {createSearchStore, LIMITS, NEW_INSTALL_LIMIT, NEW_INSTALL_SHARE};

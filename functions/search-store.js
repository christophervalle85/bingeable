"use strict";

const {randomUUID} = require("node:crypto");
const {CONTROL, SHOWS, WORK, showPath, workPath} = require("./catalog-store");
const {allowedAdmissions} = require("./catalog-capacity");

const {servingContext} = require("./discover-page");

const MINUTE = 60000;
const HOUR = 60 * MINUTE;
const LEASE_MS = 10000;
const POSITIVE_TTL = 15 * MINUTE;
const EMPTY_TTL = 2 * MINUTE;
const FAILURE_BACKOFF = 5000;

function counterForWindow(snapshot, now, duration) {
  const previous = snapshot.data();
  const window = Math.floor(now / duration);
  if (previous && previous.window >= window) return previous;
  return {window, count: 0};
}

// A null `admissionThreshold` (production) admits as before. With a threshold,
// Search shares the catalog size limit with the scheduled worker.
function createSearchStore(db, {admissionThreshold = null} = {}) {
  if (admissionThreshold !== null && !(Number.isSafeInteger(admissionThreshold) && admissionThreshold >= 0)) {
    throw new Error("Search admissionThreshold must be null or a non-negative integer");
  }
  const cacheRef = key => db.collection("catalogSearchCache").doc(key);
  const budgetRef = name => db.collection("catalogSearchBudgets").doc(name);

  async function replaceOwned(key, token, now, fields) {
    const ref = cacheRef(key);
    return db.runTransaction(async tx => {
      const entry = (await tx.get(ref)).data();
      if (!entry || entry.token !== token || entry.leaseUntil <= now) return false;
      tx.set(ref, {...fields, purgeAt: new Date(now + 24 * HOUR)});
      return true;
    });
  }

  return {
    async claim({key, clientKey, now}) {
      const ref = cacheRef(key);
      return db.runTransaction(async tx => {
        const entry = (await tx.get(ref)).data();
        if (entry?.expiresAt > now && Array.isArray(entry.matches)) return {state: "hit", matches: entry.matches};
        if (entry?.leaseUntil > now) return {state: "wait"};
        if (entry?.retryAt > now) return {state: "unavailable"};

        // Use 4096 fixed client buckets to put an upper bound on stored counters.
        // Clients sharing an address or bucket share its miss allowance.
        const clientRef = budgetRef("client-" + clientKey.slice(0, 3));
        const globalRef = budgetRef("upstream");
        const [clientSnapshot, globalSnapshot] = await tx.getAll(clientRef, globalRef);
        const client = counterForWindow(clientSnapshot, now, MINUTE);
        const global = counterForWindow(globalSnapshot, now, HOUR);
        if (client.count >= 6 || global.count >= 100) return {state: "limited"};

        const token = randomUUID();
        tx.set(clientRef, {...client, count: client.count + 1});
        tx.set(globalRef, {...global, count: global.count + 1});
        tx.set(ref, {token, leaseUntil: now + LEASE_MS, purgeAt: new Date(now + 24 * HOUR)});
        return {state: "owner", token};
      });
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
      return db.runTransaction(async tx => {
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
      });
    },
  };
}

module.exports = {createSearchStore};

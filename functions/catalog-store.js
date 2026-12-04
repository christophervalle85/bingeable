"use strict";

const {randomUUID} = require("node:crypto");
const {DISCOVER_PATH, rankedIDs, buildDiscoverPage} = require("./discover-page");

// All worker state is server-only. Staging uses alternating slots so a failed
// refresh cannot overwrite the active evidence, or accumulate daily generations.
const CONTROL = "catalogJobs/sixHour";
const SHOWS = "shows";
const WORK = "catalogReadinessWork";
const documentPath = (collection, id) => collection + "/" + String(id);
const showPath = (id) => documentPath(SHOWS, id);
const workPath = (id) => documentPath(WORK, id);
const evidencePath = (id, slot, key) => workPath(id) + "/evidence/" + slot + "-" + key;

function chunks(values, size) {
  const result = [];
  for (let i = 0; i < values.length; i += size) result.push(values.slice(i, i + size));
  return result;
}

function timestampMs(value) {
  return typeof value?.toMillis === "function" ? value.toMillis() : new Date(value ?? 0).getTime();
}

function catalogStore(driver) {
  return {
    async acquire(now) {
      const token = randomUUID();
      return driver.transaction(async (tx) => {
        const control = await tx.get(CONTROL) || {};
        if (control.leaseUntil > now || control.lastRun >= now) return null;
        // Longer than the scheduled function's 540-second timeout. A stolen
        // lease also fences an old invocation's writes and cursor advancement.
        tx.patch(CONTROL, {token, leaseUntil: new Date(Date.parse(now) + 600000).toISOString()});
        return {token, control};
      });
    },
    async apply(token, changes, publication) {
      return driver.transaction(async (tx) => {
        const control = await tx.get(CONTROL);
        if (control?.token !== token) throw new Error("Catalog worker lease lost");
        if (publication) {
          const existing = await tx.get(showPath(publication.id));
          if (timestampMs(existing?.updatedAt) > Date.parse(publication.observedAt)) return false;
        }
        for (const [path, fields] of changes) tx.patch(path, fields);
        return true;
      });
    },
    async publishDiscoverPage(token, ranking, publishedAt) {
      const ids = rankedIDs(ranking);
      return driver.transaction(async tx => {
        const control = await tx.get(CONTROL);
        if (control?.token !== token) throw new Error("Catalog worker lease lost");
        const previous = await tx.get(DISCOVER_PATH);
        if (previous && timestampMs(previous.publishedAt) >= Date.parse(publishedAt)) return "newer_page";
        const rows = ids.length ? await tx.getAll(ids.map(showPath)) : [];
        const page = buildDiscoverPage(ids, rows, publishedAt);
        if (!page) return "no_publishable_cards";
        tx.replace(DISCOVER_PATH, page);
        return "published";
      });
    },
    readShow: (id) => driver.read(showPath(id)),
    readWork: (id) => driver.read(workPath(id)),
    readEvidence: (id, slot, key) => driver.read(evidencePath(id, slot, key)),
    // Include newly staged shows, whose first coherent public record may
    // still be waiting for another tick's season budget.
    async knownShows(ids) {
      const tracked = new Set(await driver.known(WORK, ids));
      const missing = ids.filter((id) => !tracked.has(id));
      if (missing.length) for (const id of await driver.known(SHOWS, missing)) tracked.add(id);
      return [...tracked];
    },
    due: (now, limit) => driver.due(WORK, now, limit),
    scan: (after, limit) => driver.scan(SHOWS, after, limit),
  };
}

function createFirestoreCatalogStore(db) {
  const {FieldPath} = require("firebase-admin/firestore");
  const documentID = FieldPath.documentId();
  return catalogStore({
    read: async (path) => (await db.doc(path).get()).data(),
    transaction: (body) => db.runTransaction((t) => body({
      get: async (path) => (await t.get(db.doc(path))).data(),
      getAll: async paths => (await t.getAll(...paths.map(path => db.doc(path)))).map(doc => doc.data()),
      patch: (path, data) => t.set(db.doc(path), data, {mergeFields: Object.keys(data)}),
      replace: (path, data) => t.set(db.doc(path), data),
    })),
    async known(collection, ids) {
      const found = [];
      for (const group of chunks(ids, 30)) {
        const snap = await db.collection(collection).where(documentID, "in", group.map(String)).select().get();
        found.push(...snap.docs.map((doc) => Number(doc.id)));
      }
      return found;
    },
    async due(collection, now, limit) {
      const snap = await db.collection(collection)
          .where("dueAt", ">=", "").where("dueAt", "<=", now).orderBy("dueAt").limit(limit).get();
      return snap.docs.map((doc) => ({id: Number(doc.id), ...doc.data()}));
    },
    async scan(collection, after, limit) {
      let query = db.collection(collection).orderBy(documentID).limit(limit).select();
      if (after) query = query.startAfter(after);
      return (await query.get()).docs.map((doc) => doc.id);
    },
  });
}

// Uses the same state transitions and patch semantics as the Firestore store.
// Transactions run in order, including when tests start overlapping invocations.
function createMemoryCatalogStore({shows = []} = {}) {
  const docs = new Map(shows.map((show) => [showPath(show.showID), structuredClone(show)]));
  let previous = Promise.resolve();
  const read = (path) => structuredClone(docs.get(path));
  const entries = (collection) => [...docs.entries()].filter(([key]) =>
    key.startsWith(collection + "/") && key.split("/").length === 2);
  return {...catalogStore({
    read,
    transaction(body) {
      const execute = async () => {
        const changes = [];
        const result = await body({get: read, getAll: paths => paths.map(read),
          patch: (path, fields) => changes.push([path, fields, false]),
          replace: (path, fields) => changes.push([path, fields, true])});
        for (const [path, fields, replace] of changes) {
          docs.set(path, {...(replace ? {} : docs.get(path)), ...structuredClone(fields)});
        }
        return result;
      };
      const next = previous.then(execute);
      previous = next.catch(() => {});
      return next;
    },
    known: (collection, ids) => ids.filter((id) => docs.has(documentPath(collection, id))),
    due: (collection, now, limit) => entries(collection)
        .filter(([, row]) => typeof row.dueAt === "string" && row.dueAt <= now)
        .sort(([a, x], [b, y]) => x.dueAt.localeCompare(y.dueAt) || a.localeCompare(b))
        .slice(0, limit).map(([key, value]) => ({id: Number(key.split("/")[1]), ...structuredClone(value)})),
    scan: (collection, after, limit) => entries(collection).map(([key]) => key.split("/")[1])
        .filter((id) => !after || id > after).sort().slice(0, limit),
  }), readDiscoverPage: () => read(DISCOVER_PATH)};
}

module.exports = {createFirestoreCatalogStore, createMemoryCatalogStore, CONTROL, showPath, workPath, evidencePath};

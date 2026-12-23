"use strict";

const {isDeepStrictEqual} = require("node:util");
const {randomUUID} = require("node:crypto");
const {BROWSE_MANIFEST_PATH, MAX_BROWSE_SHOWS, BROWSE_SHOW_FIELDS, BROWSE_WORK_FIELDS,
  BrowseOverflow, buildBrowseCatalog, planBrowseUpdate} = require("./discover-browse");
const {DISCOVER_PATH, rankedIDs, buildDiscoverPage, servingContext} = require("./discover-page");
const {allowedAdmissions} = require("./catalog-capacity");
const {mergeMeasure, mergeSettled} = require("./catalog-feed");
const {projectSettings} = require("./catalog-projects");

// All worker state is server-only. Staging uses alternating slots so a failed
// refresh cannot overwrite the active evidence, or accumulate daily generations.
const CONTROL = "catalogJobs/sixHour";
const SHOWS = "shows";
const WORK = "catalogReadinessWork";
const documentPath = (collection, id) => collection + "/" + String(id);
const showPath = (id) => documentPath(SHOWS, id);
const workPath = (id) => documentPath(WORK, id);
const evidencePath = (id, slot, key) => workPath(id) + "/evidence/" + slot + "-" + key;
// Show Detail's change index: one document per cached finished show.
const DETAIL_SHOWS = "catalogDetailShows";
const detailShowPath = (id) => documentPath(DETAIL_SHOWS, id);
const DETAIL_LOOKUP_SIZE = 100;

function chunks(values, size) {
  const result = [];
  for (let i = 0; i < values.length; i += size) result.push(values.slice(i, i + size));
  return result;
}

function timestampMs(value) {
  return typeof value?.toMillis === "function" ? value.toMillis() : new Date(value ?? 0).getTime();
}

const validCount = value => Number.isSafeInteger(value) && value >= 0;

function catalogStore(driver) {
  return {
    // Null when another run holds the lease or this slot already ran; `skip`,
    // when given, gets the reason as `skip.reason`.
    async acquire(now, skip) {
      const token = randomUUID();
      return driver.transaction(async (tx) => {
        const control = await tx.get(CONTROL) || {};
        const reason = control.leaseUntil > now ? "lease_held" : control.lastRun >= now ? "already_ran" : null;
        if (reason) {
          if (skip) skip.reason = reason;
          return null;
        }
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
    // Queue new titles only while the catalog is below `threshold`. Existence,
    // size and every write share one transaction, fenced by the lease token.
    // `extraWrites` is written even when nothing is admitted; pass a function
    // to derive those writes from the admission result.
    // `limit` caps how many this call may admit; reaching it is not "catalog_full".
    async admit(token, ids, {threshold, now, extraWrites = [], limit} = {}) {
      if (!validCount(threshold)) throw new Error("Invalid admission threshold");
      if (limit !== undefined && !(Number.isSafeInteger(limit) && limit > 0)) throw new Error("Invalid admission limit");
      if (typeof now !== "string" || Number.isNaN(Date.parse(now))) throw new Error("Invalid admission time");
      if (!Array.isArray(ids)) throw new Error("Invalid admission IDs");
      if (!Array.isArray(extraWrites) && typeof extraWrites !== "function") throw new Error("Invalid extra writes");
      const candidates = [...new Set(ids)].filter(id => Number.isSafeInteger(id) && id > 0);
      return driver.transaction(async tx => {
        const control = await tx.get(CONTROL);
        if (control?.token !== token) throw new Error("Catalog worker lease lost");
        const documents = candidates.length ?
          await tx.getAll([...candidates.map(workPath), ...candidates.map(showPath)]) : [];
        const existing = new Set(candidates.filter((_, i) => documents[i] || documents[candidates.length + i]));
        const unknown = candidates.filter(id => !existing.has(id));
        let workCount = null;
        let showCount = null;
        let skippedReason = null;
        try {
          // Sequential, so no aggregate read is still in flight at commit.
          workCount = await tx.count(WORK);
          showCount = await tx.count(SHOWS);
          if (!validCount(workCount) || !validCount(showCount)) throw new Error("Invalid catalog count");
        } catch {
          // Admission is optional. Never let a failed count block the caller.
          workCount = null;
          showCount = null;
          skippedReason = "count_failed";
        }
        const admitted = skippedReason ? [] :
          allowedAdmissions({ids: unknown, existing, workCount, showCount, threshold, limit});
        // Only a catalog with no room is full. A positive `limit` always admits
        // at least one unknown ID when room remains.
        if (!skippedReason && unknown.length && threshold - Math.max(workCount, showCount) <= 0) {
          skippedReason = "catalog_full";
        }
        const refused = unknown.filter(id => !admitted.includes(id));
        const result = {admitted, refused, workCount, showCount, skippedReason};
        const extra = typeof extraWrites === "function" ? extraWrites({...result}) : extraWrites;
        if (!Array.isArray(extra)) throw new Error("Invalid extra writes");
        for (const id of admitted) tx.patch(workPath(id), {dueAt: now});
        for (const [path, fields] of extra) tx.patch(path, fields);
        return result;
      });
    },
    readCampaign: path => driver.read(path),
    async countCampaignRequest(token, path, completed, limit) {
      return driver.transaction(async tx => {
        const [control, ledger] = await tx.getAll([CONTROL, path]);
        if (control?.token !== token || ledger?.status !== "running" || ledger.limit !== limit) {
          throw new Error("Inactive verification campaign");
        }
        const {requestsUsed, completedRequests} = ledger;
        if (!Number.isInteger(requestsUsed) || !Number.isInteger(completedRequests) ||
            completedRequests < 0 || requestsUsed < completedRequests || requestsUsed > limit) {
          throw new Error("Invalid verification counters");
        }
        if (completed) {
          if (completedRequests === requestsUsed) throw new Error("No reserved request");
          tx.patch(path, {completedRequests: completedRequests + 1});
        } else {
          if (requestsUsed >= limit) throw new Error("Verification request limit reached");
          tx.patch(path, {requestsUsed: requestsUsed + 1});
        }
      });
    },
    // `showEvidence` on either publish fences captions by each show's own lease.
    async publishDiscoverPage(token, ranking, publishedAt, metadata = [], {showEvidence = false} = {}) {
      return driver.transaction(async tx => {
        const control = await tx.get(CONTROL);
        if (control?.token !== token) throw new Error("Catalog worker lease lost");
        const previous = await tx.get(DISCOVER_PATH);
        if (previous && timestampMs(previous.publishedAt) >= Date.parse(publishedAt)) return "newer_page";
        if (ranking === null && (!previous || previous.schemaVersion !== 1 || !Array.isArray(previous.cards))) {
          return "no_publishable_cards";
        }
        const ids = rankedIDs(ranking ?? previous.cards.map(card => card.showID));
        const fallback = new Map((ranking === null ? previous.cards : metadata).map(card => [card.showID, card]));
        const paths = [...ids.map(showPath), ...ids.map(workPath)];
        const documents = paths.length ? await tx.getAll(paths) : [];
        const contexts = [];
        const rows = ids.map((id, i) => {
          const row = documents[i];
          contexts.push(servingContext(row, documents[ids.length + i], control, {showEvidence}));
          if (row?.showID === id && typeof row.name === "string" && row.name.trim()) return row;
          // Reusing rank or display metadata never reuses a previous readiness claim.
          const safe = fallback.get(id);
          if (!safe) return undefined;
          const {showID, name, overview, posterPath, backdropPath, genres, seasonCount, episodeCount,
            voteAverage, voteCount, lastAirDate} = safe;
          return {showID, name, overview, posterPath, backdropPath, genres, seasonCount, episodeCount,
            voteAverage, voteCount, lastAirDate};
        });
        const page = buildDiscoverPage(ids, rows, publishedAt, contexts);
        if (!page) return "no_publishable_cards";
        if (ranking === null && isDeepStrictEqual({...page, publishedAt: previous.publishedAt}, previous)) {
          return "unchanged_page";
        }
        tx.replace(DISCOVER_PATH, page);
        return "published";
      });
    },
    async publishBrowseCatalog(token, publishedAt, {showEvidence = false} = {}) {
      if (!driver.allowBrowse()) throw new Error("Browsing catalog is off for this project");
      const reads = {controlReads: 0, showReads: 0, workReads: 0};
      try {
        return await driver.transaction(async tx => {
          const [control, previous, featuredPage] = await tx.getAll([CONTROL, BROWSE_MANIFEST_PATH, DISCOVER_PATH]);
          reads.controlReads += 3;
          if (!token || control?.token !== token) throw new Error("Catalog worker lease lost");
          if (previous && timestampMs(previous.publishedAt) >= Date.parse(publishedAt)) {
            return {status: "newer_page", ...reads, writes: 0, deletes: 0};
          }
          const documents = await tx.browseShows();
          reads.showReads += documents.length;
          if (documents.length > MAX_BROWSE_SHOWS) throw new BrowseOverflow("shows");
          const shows = documents.filter(({id, row}) => row && id === String(row.showID)).map(({row}) => row);
          // Read private fences only for rows that could affirm readiness.
          const ids = shows.filter(row => Number.isSafeInteger(row.showID) && row.showID > 0 &&
            (row.readiness || row.readinessV2)).map(row => row.showID);
          const work = ids.length ? await tx.getAll(ids.map(workPath), BROWSE_WORK_FIELDS) : [];
          reads.workReads += work.length;
          const works = new Map(ids.map((id, i) => [id, work[i]]));
          const built = buildBrowseCatalog({shows, works, control, featuredPage, publishedAt, showEvidence});
          if (!built.titleCount) return {status: "no_publishable_cards", ...reads, writes: 0, deletes: 0};
          const {changed, obsolete, bytes, totalBytes, previousPages} = planBrowseUpdate(previous, built);
          for (const [path, page] of changed) tx.replace(path, page);
          for (const path of obsolete) tx.remove(path);
          tx.replace(BROWSE_MANIFEST_PATH, built.manifest);
          // The IDs on screen ride in the publish's own transaction, behind
          // the same lease check. The report carries counts only.
          if (showEvidence) tx.patch(CONTROL, {browseVisible: built.visibleIDs});
          return {status: "published", ...reads, writes: changed.size + 1 + (showEvidence ? 1 : 0), deletes: obsolete.length,
            titles: built.titleCount, skipped: documents.length - built.titleCount,
            shelves: built.manifest.rows.length, pages: built.pages.size, bytes, totalBytes, previousPages,
            captions: built.captions, ...(showEvidence ? {evidence: built.evidence} : {})};
        });
      } catch (error) {
        if (!(error instanceof BrowseOverflow)) throw error;
        return {status: "overflow", limit: error.limit, ...reads, writes: 0, deletes: 0};
      }
    },
    // Best-effort measurement record, in its own transaction (never the feed
    // checkpoint's): per day, the larger of the stored and the new largest
    // validated total_results, and whether the 12:00 shadow settle confirmed
    // the day (once true, it stays true). Newest four days each. Fenced by the lease.
    async recordFeedMeasure(token, observed, settled = {}) {
      return driver.transaction(async tx => {
        const control = await tx.get(CONTROL);
        if (control?.token !== token) throw new Error("Catalog worker lease lost");
        const fields = {feedMeasure: mergeMeasure(control.feedMeasure, observed),
          feedMeasureSettled: mergeSettled(control.feedMeasureSettled, settled)};
        tx.patch(CONTROL, fields);
        return fields;
      });
    },
    readShow: (id) => driver.read(showPath(id)),
    // Records `changedAt` (milliseconds) on the Show Detail index documents of
    // these changed IDs, fenced by the worker lease. Reads at most 100 index
    // documents per getAll; never moves an existing changedAt earlier. Makes no
    // TMDB request. Returns how many IDs matched a cached finished show.
    async expireDetailShows(token, ids, changedAt) {
      if (!Number.isSafeInteger(changedAt) || changedAt < 0) throw new Error("Invalid detail change time");
      const candidates = [...new Set(Array.isArray(ids) ? ids : [])].filter(id => Number.isSafeInteger(id) && id > 0);
      if (!candidates.length) return 0;
      return driver.transaction(async (tx) => {
        const control = await tx.get(CONTROL);
        if (control?.token !== token) throw new Error("Catalog worker lease lost");
        let matched = 0;
        const updates = [];
        for (const group of chunks(candidates, DETAIL_LOOKUP_SIZE)) {
          const documents = await tx.getAll(group.map(detailShowPath));
          documents.forEach((document, i) => {
            if (!document) return;
            matched++;
            if (!(document.changedAt >= changedAt)) updates.push(detailShowPath(group[i]));
          });
        }
        for (const path of updates) tx.patch(path, {changedAt});
        return matched;
      });
    },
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
    // How many work rows are due at or before `before`, with no limit.
    countDue: (before) => driver.countDue(WORK, before),
    scan: (after, limit) => driver.scan(SHOWS, after, limit),
  };
}

function createFirestoreCatalogStore(db) {
  const {FieldPath} = require("firebase-admin/firestore");
  const documentID = FieldPath.documentId();
  return catalogStore({
    allowBrowse: () => projectSettings(db.projectId).publishBrowse ||
      (db.projectId.startsWith("demo-") && /^127\.0\.0\.1:\d+$/.test(process.env.FIRESTORE_EMULATOR_HOST ?? "")),
    read: async (path) => (await db.doc(path).get()).data(),
    transaction: (body) => db.runTransaction((t) => body({
      get: async (path) => (await t.get(db.doc(path))).data(),
      // An aggregate read inside the transaction; it costs about one read.
      count: async (collection) => (await t.get(db.collection(collection).count())).data().count,
      getAll: async (paths, fieldMask) => {
        const refs = paths.map(path => db.doc(path));
        const snapshots = fieldMask ? await t.getAll(...refs, {fieldMask}) : await t.getAll(...refs);
        return snapshots.map(doc => doc.data());
      },
      browseShows: async () => {
        const query = db.collection(SHOWS).select(...BROWSE_SHOW_FIELDS).limit(MAX_BROWSE_SHOWS + 1);
        return (await t.get(query)).docs.map(doc => ({id: doc.id, row: doc.data()}));
      },
      remove: path => t.delete(db.doc(path)),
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
    // The same range as `due`, as an aggregate count: about one read per 1000 rows.
    async countDue(collection, before) {
      const snap = await db.collection(collection)
          .where("dueAt", ">=", "").where("dueAt", "<=", before).count().get();
      return snap.data().count;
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
// `countError` makes every count fail, to exercise the count_failed path.
// `dueCountError` makes only countDue fail.
function createMemoryCatalogStore({shows = [], countError = null, dueCountError = null} = {}) {
  const docs = new Map(shows.map((show) => [showPath(show.showID), structuredClone(show)]));
  let previous = Promise.resolve();
  const read = (path) => structuredClone(docs.get(path));
  const entries = (collection) => [...docs.entries()].filter(([key]) =>
    key.startsWith(collection + "/") && key.split("/").length === 2);
  return {...catalogStore({
    allowBrowse: () => true,
    read,
    transaction(body) {
      const execute = async () => {
        const changes = [];
        const result = await body({get: read, getAll: paths => paths.map(read),
          count: async collection => {
            if (countError) throw countError;
            return entries(collection).length;
          },
          browseShows: () => entries(SHOWS).slice(0, MAX_BROWSE_SHOWS + 1)
              .map(([path, row]) => ({id: path.split("/")[1], row})),
          remove: path => changes.push([path, null]),
          patch: (path, fields) => changes.push([path, fields, false]),
          replace: (path, fields) => changes.push([path, fields, true])});
        for (const [path, fields, replace] of changes) {
          if (fields === null) docs.delete(path);
          else docs.set(path, {...(replace ? {} : docs.get(path)), ...structuredClone(fields)});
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
    async countDue(collection, before) {
      if (dueCountError) throw dueCountError;
      return entries(collection).filter(([, row]) => typeof row.dueAt === "string" && row.dueAt <= before).length;
    },
    scan: (collection, after, limit) => entries(collection).map(([key]) => key.split("/")[1])
        .filter((id) => !after || id > after).sort().slice(0, limit),
  }), readDiscoverPage: () => read(DISCOVER_PATH), readDocument: read};
}

module.exports = {createFirestoreCatalogStore, createMemoryCatalogStore, CONTROL, SHOWS, WORK,
  showPath, workPath, evidencePath, DETAIL_SHOWS, detailShowPath};

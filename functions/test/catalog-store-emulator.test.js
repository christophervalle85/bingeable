"use strict";

// store.admit and the ranking call against the Firestore driver. Counts run as
// aggregate reads inside a real Firestore transaction. Emulator only.
const assert = require("node:assert/strict");
const {randomBytes} = require("node:crypto");
const test = require("node:test");
const {Firestore} = require("firebase-admin/firestore");
const {CONTROL, createFirestoreCatalogStore, workPath, showPath} = require("../catalog-store");
const {runCatalogJob} = require("../catalog-job");
const {DISCOVER_PATH} = require("../discover-page");

const offline = /^127\.0\.0\.1:\d+$/.test(process.env.FIRESTORE_EMULATOR_HOST ?? "");
const NOW = "2026-12-05T12:00:00.000Z";
const LATER = "2099-01-01T00:00:00.000Z";
const ids = (from, count) => Array.from({length: count}, (_, i) => from + i);

test("store.admit counts both collections inside a Firestore transaction", {
  skip: offline ? false : "Set FIRESTORE_EMULATOR_HOST to a loopback Firestore emulator",
}, async t => {
  const databases = [];
  t.after(() => Promise.all(databases.map(db => db.terminate())));
  async function catalog(writes) {
    const db = new Firestore({projectId: "demo-admit-" + randomBytes(5).toString("hex")});
    databases.push(db);
    for (let i = 0; i < writes.length; i += 400) {
      const batch = db.batch();
      for (const [path, data] of writes.slice(i, i + 400)) batch.set(db.doc(path), data);
      await batch.commit();
    }
    return {db, store: createFirestoreCatalogStore(db)};
  }
  const parked = list => list.map(id => [workPath(id), {dueAt: LATER}]);
  const exists = async (db, path) => (await db.doc(path).get()).exists;
  const workSize = async db => (await db.collection("catalogReadinessWork").count().get()).data().count;

  await t.test("at 948 of 950 it admits 2, refuses 3 and then reports a full catalog", async () => {
    // Evidence subdocuments are not catalog entries and must not be counted.
    const {db, store} = await catalog([...parked(ids(1, 948)), ["catalogReadinessWork/1/evidence/a-show", {x: 1}]]);
    const {token} = await store.acquire(NOW);
    const first = await store.admit(token, ids(2001, 5), {threshold: 950, now: NOW});
    assert.deepEqual(first, {admitted: [2001, 2002], refused: [2003, 2004, 2005], workCount: 948, showCount: 0,
      skippedReason: null});
    assert.deepEqual((await db.doc(workPath(2001)).get()).data(), {dueAt: NOW});
    assert.equal(await exists(db, workPath(2003)), false);
    assert.equal(await workSize(db), 950);
    const full = await store.admit(token, [2003], {threshold: 950, now: NOW});
    assert.deepEqual(full, {admitted: [], refused: [2003], workCount: 950, showCount: 0, skippedReason: "catalog_full"});
    assert.equal(await workSize(db), 950);
  });

  await t.test("the larger count decides and known IDs in either collection are skipped", async () => {
    const shows = ids(1, 947).map(id => [showPath(id), {showID: id, name: "Show " + id}]);
    const {db, store} = await catalog([...shows, ...parked([3001])]);
    const {token} = await store.acquire(NOW);
    const result = await store.admit(token, [5, 3001, 3002, 3003, 3004], {threshold: 950, now: NOW});
    assert.deepEqual(result, {admitted: [3002, 3003, 3004], refused: [], workCount: 1, showCount: 947,
      skippedReason: null});
    assert.equal(await exists(db, workPath(5)), false);
    assert.deepEqual((await db.doc(workPath(3001)).get()).data(), {dueAt: LATER});
  });

  await t.test("extra writes land when nothing is admitted, and a lost lease writes nothing", async () => {
    const {db, store} = await catalog(parked(ids(1, 950)));
    const {token} = await store.acquire(NOW);
    const full = await store.admit(token, [4001], {threshold: 950, now: NOW,
      extraWrites: [[CONTROL, {genreIntake: {next: 1}}]]});
    assert.equal(full.skippedReason, "catalog_full");
    assert.deepEqual((await db.doc(CONTROL).get()).data().genreIntake, {next: 1});

    const {store: roomy, db: roomyDB} = await catalog(parked(ids(1, 10)));
    await roomy.acquire(NOW);
    await assert.rejects(roomy.admit("stale-token", [4001], {threshold: 950, now: NOW,
      extraWrites: [[CONTROL, {genreIntake: {next: 2}}]]}), /lease lost/);
    assert.equal(await exists(roomyDB, workPath(4001)), false);
    assert.equal((await roomyDB.doc(CONTROL).get()).data().genreIntake, undefined);
  });

  await t.test("a full ranking run on the Firestore driver queues 2 of 5 and records the report", async () => {
    const {db, store} = await catalog([...parked(ids(1, 948)), [CONTROL, {scanDone: true}]]);
    const ranked = ids(2001, 5);
    const source = {
      remainingRequests: 100,
      async listChanges({page}) { return {page, total_pages: 1, results: []}; },
      async discoverRanking() {
        this.remainingRequests = 0;
        return {ids: ranked, complete: true, metadata: ranked.map(id => ({showID: id, name: "Ranked " + id}))};
      },
      async show(id) { throw new Error("No show request expected for " + id); },
      async season(id) { throw new Error("No season request expected for " + id); },
    };
    const run = await runCatalogJob({store, source, now: NOW, admissionThreshold: 950});
    assert.deepEqual(run.admissions, {admitted: 2, refused: 3, skippedReason: null, workCount: 948, showCount: 0});
    assert.equal(await workSize(db), 950);
    assert.equal(run.discoverPage, "published");
    assert.deepEqual((await db.doc(DISCOVER_PATH).get()).data().cards.map(card => card.showID), ranked);
    const control = (await db.doc(CONTROL).get()).data();
    assert.equal(control.lastRun, NOW);
    assert.equal(control.token, null);
  });
});

test("store.expireDetailShows flags indexed shows on the Firestore driver", {
  skip: offline ? false : "Set FIRESTORE_EMULATOR_HOST to a loopback Firestore emulator",
}, async t => {
  const {detailShowPath} = require("../catalog-store");
  const {createShowDetailStore} = require("../show-detail-store");
  const db = new Firestore({projectId: "demo-detail-index-" + randomBytes(5).toString("hex")});
  t.after(() => db.terminate());
  const store = createFirestoreCatalogStore(db);
  const batch = db.batch();
  // 150 indexed shows, so the lookup spans two getAll groups of at most 100.
  for (const id of ids(1, 150)) batch.set(db.doc(detailShowPath(id)), {showID: id, seasons: [1], languages: ["en-US"]});
  batch.set(db.doc(detailShowPath(500)), {showID: 500, changedAt: 9e12});
  await batch.commit();
  const {token} = await store.acquire(NOW);

  await t.test("matches only indexed IDs, sets changedAt and creates nothing", async () => {
    const changed = Date.parse(NOW);
    const matched = await store.expireDetailShows(token, [...ids(1, 150), 151, 152, 500, -1, 1.5], changed);
    assert.equal(matched, 151);
    assert.equal((await db.doc(detailShowPath(150)).get()).data().changedAt, changed);
    assert.deepEqual((await db.doc(detailShowPath(1)).get()).data().seasons, [1]);
    assert.equal((await db.doc(detailShowPath(151)).get()).exists, false);
    assert.equal((await db.doc(detailShowPath(500)).get()).data().changedAt, 9e12, "never moved earlier");
    assert.equal(await store.expireDetailShows(token, [], changed), 0);
  });

  await t.test("a lost lease writes nothing", async () => {
    await assert.rejects(store.expireDetailShows("stale-token", [1], Date.parse(NOW) + 1), /lease lost/);
    assert.equal((await db.doc(detailShowPath(1)).get()).data().changedAt, Date.parse(NOW));
  });

  await t.test("the Show Detail store reads a recorded changedAt and the job's coverage", async () => {
    const detail = createShowDetailStore(db);
    const claim = await detail.claim({requests: [{key: "k".repeat(64), fresh: () => true}], showID: 1,
      peerBucket: "abc", now: Date.parse(NOW) - 6 * 3600000}); // Outside the 11:55-12:15 worker window.
    assert.equal(claim.state, "owner");
    assert.equal(claim.index.changedAt, Date.parse(NOW));
    await store.apply(token, [[CONTROL, {detailCoverageFrom: "2026-12-01T00:00:00.000Z",
      detailCheckedThrough: "2026-12-05T00:00:00.000Z"}]]);
    assert.deepEqual(await detail.readCoverage({now: 1}), {from: Date.parse("2026-12-01T00:00:00Z"),
      through: Date.parse("2026-12-05T00:00:00Z")});
  });
});

test("change flags and Show Detail finishes on one index document never lose each other's writes", {
  skip: offline ? false : "Set FIRESTORE_EMULATOR_HOST to a loopback Firestore emulator",
}, async t => {
  const {detailShowPath} = require("../catalog-store");
  const {createShowDetailStore} = require("../show-detail-store");
  const db = new Firestore({projectId: "demo-detail-race-" + randomBytes(5).toString("hex")});
  t.after(() => db.terminate());
  const store = createFirestoreCatalogStore(db);
  const detail = createShowDetailStore(db);
  await db.doc(detailShowPath(700)).set({showID: 700, seasons: [1], languages: ["en-US"]});
  const {token} = await store.acquire(NOW);
  const at = Date.parse("2026-12-05T06:00:00Z");

  await t.test("concurrent flags keep the latest changedAt", async () => {
    // The emulator may reject a losing transaction outright; the job counts
    // that as a failed lookup. Whatever committed, the latest time wins.
    const times = [1000, 3000, 2000];
    const results = await Promise.all(times.map(changedAt => store.expireDetailShows(token, [700], changedAt)
      .then(matched => matched, () => "rejected")));
    const committed = times.filter((_, i) => results[i] !== "rejected");
    assert.ok(committed.length >= 1, JSON.stringify(results));
    for (const result of results) if (result !== "rejected") assert.equal(result, 1);
    assert.equal((await db.doc(detailShowPath(700)).get()).data().changedAt, Math.max(...committed));
    await store.expireDetailShows(token, [700], 3000);
  });

  await t.test("a flag racing a finish keeps both the change and the new season", async () => {
    const claim = await detail.claim({requests: [{key: "a".repeat(64), fresh: () => true}], showID: 700,
      peerBucket: "abc", now: at});
    assert.equal(claim.state, "owner");
    // Retry a rejected loser once on its own; neither write may erase the other.
    const retry = run => run().catch(() => run());
    await Promise.all([
      retry(() => store.expireDetailShows(token, [700], 5000)),
      retry(() => detail.finish({token: claim.token, now: at, writes: [{key: "a".repeat(64),
        fields: {v: 2, payload: {id: 700}, finished: true, fetchedAt: at, expiresAt: at + 1, purgeAt: at + 9}}],
      index: {showID: 700, seasons: [4], languages: ["fr-FR"], purgeAt: at + 9}})),
    ]);
    const stored = (await db.doc(detailShowPath(700)).get()).data();
    assert.equal(stored.changedAt, 5000);
    assert.deepEqual(stored.seasons, [1, 4]);
    assert.deepEqual(stored.languages, ["en-US", "fr-FR"]);
  });

  await t.test("an invalid change time is refused before any write", async () => {
    for (const changedAt of [NaN, -1, 1.5, "1000", undefined]) {
      await assert.rejects(store.expireDetailShows(token, [700], changedAt), /Invalid detail change time/);
    }
    assert.equal((await db.doc(detailShowPath(700)).get()).data().changedAt, 5000);
  });
});

test("with showEvidence both publishes fence by each show's lease and the browse publish saves the on-screen list", {
  skip: offline ? false : "Set FIRESTORE_EMULATOR_HOST to a loopback Firestore emulator",
}, async t => {
  const {BROWSE_MANIFEST_PATH} = require("../discover-browse");
  const db = new Firestore({projectId: "demo-evidence-" + randomBytes(5).toString("hex")});
  t.after(() => db.terminate());
  const store = createFirestoreCatalogStore(db);
  const DAY = 86400000;
  const refreshed = new Date(Date.parse(NOW) - 3 * DAY).toISOString();
  const show = (id, fields = {}) => ({schemaVersion: 1, showID: id, name: "Show " + id, seasonCount: 3, status: "returning",
    genres: [{id: 18, name: "Drama"}], posterPath: "/poster.jpg", readinessV2: {
      ruleVersion: 2, fullSeasons: [1], seasonProofs: [{seasonNumber: 1, observedAt: refreshed}], lifecycle: "ongoing",
      verifiedAt: refreshed, sourceObservedAt: refreshed, expiresAt: null, verifiedSeasonCount: 1, fullSeries: false,
      watchThroughSeason: 1, fullSeasonCount: null, label: "Season 1 complete"}, ...fields});
  const listed = {active: {proofVersion: 2}, window: {startDate: "2026-12-04", endDate: "2026-12-04"}};
  const batch = db.batch();
  // Stored as a Firestore Timestamp: aired the day before the refresh, so a 48 h lease that is over.
  batch.set(db.doc(showPath(1)), show(1, {lastAirDate: new Date(Date.parse(refreshed) - DAY)}));
  // Idle: a 9-day lease.
  batch.set(db.doc(showPath(2)), show(2));
  for (const id of [1, 2]) batch.set(db.doc(workPath(id)), listed);
  batch.set(db.doc(CONTROL), {feedCurrent: false, lastChangeGap: {from: "2026-12-04", through: "2026-12-05", observedThrough: NOW}});
  await batch.commit();
  const controlDoc = async () => (await db.doc(CONTROL).get()).data();
  const later = ms => new Date(Date.parse(NOW) + ms).toISOString();
  const {token} = await store.acquire(NOW);

  const off = await store.publishBrowseCatalog(token, NOW);
  assert.equal(off.status, "published");
  assert.deepEqual([off.captions.shown, off.captions.window], [0, 2]);
  assert.equal(off.evidence, undefined);
  assert.equal(Object.hasOwn(await controlDoc(), "browseVisible"), false);

  const on = await store.publishBrowseCatalog(token, later(1), {showEvidence: true});
  assert.equal(on.status, "published");
  assert.deepEqual(on.evidence, {tiers: {airing: 1, open: 1, closed: 0}, expired: 1});
  assert.deepEqual([on.captions.shown, on.captions.expired, on.captions.window, on.captions.cutoff], [1, 1, 0, 0]);
  const state = await controlDoc();
  assert.deepEqual([...state.browseVisible].sort(), [1, 2]);
  // The list rides with the publish; the lease and the rest of the control document are untouched.
  assert.equal(state.token, token);
  assert.equal(state.feedCurrent, false);
  assert.ok(!JSON.stringify((await db.doc(BROWSE_MANIFEST_PATH).get()).data()).includes("browseVisible"));

  assert.equal(await store.publishDiscoverPage(token, [1, 2], later(2), [], {showEvidence: true}), "published");
  const cards = (await db.doc(DISCOVER_PATH).get()).data().cards;
  assert.equal(cards[0].readinessV2, null);
  assert.equal(cards[1].readinessV2.label, "Season 1 complete");
  assert.equal(cards[1].readinessV2.expiresAt, later(2 + 2 * DAY));
  assert.equal(await store.publishDiscoverPage(token, [1, 2], later(3)), "published");
  assert.equal((await db.doc(DISCOVER_PATH).get()).data().cards[1].readinessV2, null);

  // A run that lost its lease saves no list.
  await db.doc(showPath(3)).set(show(3));
  await assert.rejects(store.publishBrowseCatalog("stale-token", later(4), {showEvidence: true}), /lease lost/);
  assert.deepEqual([...(await controlDoc()).browseVisible].sort(), [1, 2]);
});

test("a continued refresh commits all season parts before both Discover publications", {
  skip: offline ? false : "Set FIRESTORE_EMULATOR_HOST to a loopback Firestore emulator",
}, async t => {
  const {title, tmdb} = require("./evidence-fixture.cjs");
  const {BROWSE_MANIFEST_PATH} = require("../discover-browse");
  const db = new Firestore({projectId: "demo-continuation-" + randomBytes(5).toString("hex")});
  t.after(() => db.terminate());
  const store = createFirestoreCatalogStore(db);
  // Two batches of twenty seasons, then one season in the extra pass.
  const seasons = Array.from({length: 41}, () => ({episodes: 1, airDate: "2025-01-01"}));
  const world = tmdb({titles: [title(42, {status: "Ended", seasons})], ranking: [42]});
  const report = await world.run(store, NOW, {publishBrowse: true, continueVisible: true});
  assert.deepEqual(report.errors, []);
  assert.equal(report.refresh.extraRequests, 1);
  const work = await store.readWork(42);
  assert.equal(work.stage, null);
  assert.equal(Object.keys(work.active.parts).length, 41);
  assert.equal((await store.readShow(42)).readinessV2.fullSeries, true);
  for (const path of [DISCOVER_PATH, BROWSE_MANIFEST_PATH]) {
    assert.equal((await db.doc(path).get()).data().publishedAt, NOW);
  }
});

test("store.countDue counts work rows due at or before a time on the Firestore driver", {
  skip: offline ? false : "Set FIRESTORE_EMULATOR_HOST to a loopback Firestore emulator",
}, async t => {
  const db = new Firestore({projectId: "demo-count-due-" + randomBytes(5).toString("hex")});
  t.after(() => db.terminate());
  const store = createFirestoreCatalogStore(db);
  const before = "2026-12-04T12:00:00.000Z";
  const batch = db.batch();
  // Three late rows (one exactly at the bound), one due later, one parked
  // without a time, one far ahead, and an evidence subdocument that is not a row.
  for (const [id, dueAt] of [[1, "2026-12-01T00:00:00.000Z"], [2, "2026-12-03T00:00:00.000Z"], [3, before],
    [4, "2026-12-05T00:00:00.000Z"], [5, null], [6, LATER]]) {
    batch.set(db.doc(workPath(id)), {dueAt});
  }
  batch.set(db.doc(workPath(1) + "/evidence/a-show"), {dueAt: "2026-11-01T00:00:00.000Z"});
  await batch.commit();
  assert.equal(await store.countDue(before), 3);
  assert.equal(await store.countDue("2026-11-30T00:00:00.000Z"), 0);
  assert.equal(await store.countDue(NOW), 4);
  // The same range as store.due, without its limit.
  assert.equal((await store.due(NOW, 60)).length, 4);
});

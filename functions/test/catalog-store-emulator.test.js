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

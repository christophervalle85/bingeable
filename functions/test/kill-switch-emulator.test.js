"use strict";

const assert = require("node:assert/strict");
const {randomBytes} = require("node:crypto");
const test = require("node:test");
const {Firestore} = require("firebase-admin/firestore");
const {createKillSwitch, readKillSwitchDoc, tripKillSwitch, KILL_SWITCH_DOC, REFRESH_MS, STALE_LIMIT_MS} =
  require("../kill-switch");

const host = process.env.FIRESTORE_EMULATOR_HOST;
const offline = /^127\.0\.0\.1:\d+$/.test(host ?? "");
const tick = () => new Promise(resolve => setImmediate(resolve));
const INTERVAL = "2026-12-01T08:00:00Z";
const NOW = Date.parse("2026-12-07T10:00:00Z");
// The emulator can be slow on a busy machine; the read timeouts have their own unit tests.
const PATIENT = {readTimeoutMs: 60_000, coldReadTimeoutMs: 60_000};

test("the catalog kill switch against the local Firestore emulator (AC7, AC8)", {
  skip: offline ? false : "Set FIRESTORE_EMULATOR_HOST to a loopback Firestore emulator",
}, async t => {
  const databases = [];
  t.after(() => Promise.all(databases.map(db => db.terminate())));
  const fresh = () => {
    const db = new Firestore({projectId: "demo-kill-" + randomBytes(5).toString("hex")});
    databases.push(db);
    return db;
  };

  await t.test("a cold instance reads the document first; a set switch is seen after one refresh", async () => {
    const db = fresh();
    let reads = 0;
    const killSwitch = createKillSwitch({...PATIENT, readDoc: () => { reads++; return readKillSwitchDoc(db); }});
    // No document: both functions on.
    assert.equal(await killSwitch.isOff("showDetail", 0), false);
    assert.equal(await killSwitch.isOff("searchCatalog", 1), false);
    assert.equal(reads, 1);
    await db.doc(KILL_SWITCH_DOC).set({showDetail: true, searchCatalog: false});
    assert.equal(await killSwitch.isOff("showDetail", REFRESH_MS - 1), false);
    // The refresh starts here and answers from the last value...
    assert.equal(await killSwitch.isOff("showDetail", REFRESH_MS), false);
    while (killSwitch.state().reading) await tick();
    // ...and the next call sees the switch.
    assert.equal(await killSwitch.isOff("showDetail", REFRESH_MS + 1), true);
    assert.equal(await killSwitch.isOff("searchCatalog", REFRESH_MS + 1), false);
    assert.equal(reads, 2);
    // A new instance reads it before serving its first request.
    const cold = createKillSwitch({...PATIENT, readDoc: () => readKillSwitchDoc(db)});
    assert.equal(await cold.isOff("showDetail", 0), true);
  });

  await t.test("a read failure keeps the last value for 5 minutes, then fails closed", async () => {
    const db = fresh();
    let broken = false;
    const failures = [];
    const killSwitch = createKillSwitch({
      ...PATIENT,
      readDoc: () => (broken ? Promise.reject(Object.assign(new Error("unavailable"), {code: 14})) : readKillSwitchDoc(db)),
      log: {readFailed: failure => failures.push(failure)},
    });
    assert.equal(await killSwitch.isOff("showDetail", 0), false);
    broken = true;
    assert.equal(await killSwitch.isOff("showDetail", STALE_LIMIT_MS), false);
    while (killSwitch.state().reading) await tick();
    assert.equal(await killSwitch.isOff("showDetail", STALE_LIMIT_MS + 1), true);
    assert.deepEqual(failures, [{reason: "error", code: 14}]);
  });

  await t.test("the budget writer merges into the document and an operator's clear sticks for the month", async () => {
    const db = fresh();
    const ref = db.doc(KILL_SWITCH_DOC);
    await ref.set({showDetail: false, searchCatalog: false, runbookNote: "cleared by operator"});
    assert.deepEqual(await tripKillSwitch(db, {costAmount: 25.5, costIntervalStart: INTERVAL}, {thresholdAmount: 25, now: () => NOW}),
      {action: "tripped", reason: null});
    const tripped = (await ref.get()).data();
    assert.equal(tripped.showDetail, true);
    assert.equal(tripped.searchCatalog, true);
    assert.equal(tripped.runbookNote, "cleared by operator");
    assert.equal(tripped.trippedAt.toMillis(), NOW);
    assert.equal(tripped.trippedCostAmount, 25.5);
    assert.equal(tripped.trippedInterval, INTERVAL);
    // The kill switch reads the tripped document as off for both functions.
    const killSwitch = createKillSwitch({...PATIENT, readDoc: () => readKillSwitchDoc(db)});
    assert.equal(await killSwitch.isOff("showDetail", 0), true);
    assert.equal(await killSwitch.isOff("searchCatalog", 0), true);

    // The runbook's clear: switches false, clearedForInterval copied from
    // trippedInterval (here written with fractional seconds).
    await ref.set({showDetail: false, searchCatalog: false, clearedForInterval: "2026-12-01T08:00:00.000Z"}, {merge: true});
    assert.deepEqual(await tripKillSwitch(db, {costAmount: 40, costIntervalStart: INTERVAL}, {thresholdAmount: 25, now: () => NOW + 1}),
      {action: "skipped", reason: "cleared_for_interval"});
    const cleared = (await ref.get()).data();
    assert.equal(cleared.showDetail, false);
    assert.equal(cleared.trippedAt.toMillis(), NOW);
    // Next month's notification trips it again.
    assert.equal((await tripKillSwitch(db, {costAmount: 26, costIntervalStart: "2027-01-01T08:00:00Z"},
      {thresholdAmount: 25, now: () => NOW + 2})).action, "tripped");
    assert.equal((await ref.get()).data().showDetail, true);
  });

  await t.test("concurrent duplicate notifications write the trip once", async () => {
    const db = fresh();
    const results = await Promise.all([1, 2, 3].map(i =>
      tripKillSwitch(db, {costAmount: 25 + i, costIntervalStart: INTERVAL}, {thresholdAmount: 25, now: () => NOW + i})));
    assert.equal(results.filter(r => r.action === "tripped").length, 1);
    assert.equal(results.filter(r => r.reason === "already_tripped").length, 2);
  });
});

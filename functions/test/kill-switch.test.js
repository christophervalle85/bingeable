"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const {createKillSwitch, parseSwitches, readKillSwitchDoc, tripKillSwitch, KILL_SWITCH_DOC, REFRESH_MS, STALE_LIMIT_MS,
  READ_TIMEOUT_MS, COLD_READ_TIMEOUT_MS, COLD_RETRY_MS} = require("../kill-switch");

// A readDoc whose answers the test controls: `doc` is returned, `fail` makes
// the next reads reject, `hold` makes them wait for release().
function fakeDoc(initial) {
  const fake = {doc: initial, fail: false, hold: false, reads: 0, waiting: []};
  fake.readDoc = () => {
    fake.reads += 1;
    if (fake.fail) return Promise.reject(Object.assign(new Error("unavailable"), {code: 14}));
    if (!fake.hold) return Promise.resolve(fake.doc);
    return new Promise(resolve => fake.waiting.push(() => resolve(fake.doc)));
  };
  fake.release = () => fake.waiting.splice(0).forEach(resolve => resolve());
  return fake;
}

const tick = () => new Promise(resolve => setImmediate(resolve));

test("the switch lives in config/catalogKillSwitch and refreshes every 30 s with a 5 minute failure window", () => {
  assert.equal(KILL_SWITCH_DOC, "config/catalogKillSwitch");
  assert.equal(REFRESH_MS, 30_000);
  assert.equal(STALE_LIMIT_MS, 300_000);
});

test("documents parse to switches; a missing doc or field is on, anything but false is off", () => {
  assert.deepEqual(parseSwitches(null), {showDetail: false, searchCatalog: false});
  assert.deepEqual(parseSwitches(undefined), {showDetail: false, searchCatalog: false});
  assert.deepEqual(parseSwitches({}), {showDetail: false, searchCatalog: false});
  assert.deepEqual(parseSwitches({showDetail: true}), {showDetail: true, searchCatalog: false});
  assert.deepEqual(parseSwitches({showDetail: false, searchCatalog: true}), {showDetail: false, searchCatalog: true});
  assert.deepEqual(parseSwitches({showDetail: "false", searchCatalog: 0}), {showDetail: true, searchCatalog: true});
  assert.equal(parseSwitches("on"), null);
  assert.equal(parseSwitches([true]), null);
});

test("a cold instance awaits its first read before answering, and shares it", async () => {
  const fake = fakeDoc({showDetail: true});
  fake.hold = true;
  const killSwitch = createKillSwitch({readDoc: fake.readDoc});
  let settled = false;
  const first = killSwitch.isOff("showDetail", 0).then(value => { settled = true; return value; });
  const second = killSwitch.isOff("searchCatalog", 10);
  await tick();
  assert.equal(settled, false, "answered before the first read finished");
  fake.release();
  assert.equal(await first, true);
  assert.equal(await second, false);
  assert.equal(fake.reads, 1);
});

test("a switch set in Firestore is seen within 30 s plus one read, with no reads in between", async () => {
  const fake = fakeDoc({showDetail: false, searchCatalog: false});
  const killSwitch = createKillSwitch({readDoc: fake.readDoc});
  assert.equal(await killSwitch.isOff("showDetail", 0), false);
  fake.doc = {showDetail: true, searchCatalog: true};
  for (const at of [1, 10_000, 29_999]) {
    assert.equal(await killSwitch.isOff("showDetail", at), false);
  }
  assert.equal(fake.reads, 1);
  // The call that starts the refresh answers from the last value; the next
  // call after the read sees the new one.
  assert.equal(await killSwitch.isOff("showDetail", 30_000), false);
  assert.equal(fake.reads, 2);
  await tick();
  assert.equal(await killSwitch.isOff("showDetail", 30_001), true);
  assert.equal(await killSwitch.isOff("searchCatalog", 30_002), true);
  assert.equal(fake.reads, 2);
  // Only an operator clears it; the next refresh picks that up the same way.
  fake.doc = {showDetail: false, searchCatalog: true};
  assert.equal(await killSwitch.isOff("showDetail", 59_999), true);
  assert.equal(await killSwitch.isOff("showDetail", 60_000), true);
  await tick();
  assert.equal(await killSwitch.isOff("showDetail", 60_001), false);
  assert.equal(await killSwitch.isOff("searchCatalog", 60_001), true);
});

test("a warm instance never waits for a refresh: calls during it answer from the last value, sharing one read", async () => {
  const fake = fakeDoc({});
  const killSwitch = createKillSwitch({readDoc: fake.readDoc});
  await killSwitch.isOff("showDetail", 0);
  fake.hold = true;
  fake.doc = {showDetail: true};
  const settled = [];
  const during = [killSwitch.isOff("showDetail", 30_000), killSwitch.isOff("showDetail", 30_000),
    killSwitch.isOff("searchCatalog", 45_000), killSwitch.isOff("showDetail", 60_000)].map((p, i) =>
    p.then(value => { settled.push(i); return value; }));
  await tick();
  // Every call answered while the read is still held.
  assert.deepEqual(settled.sort(), [0, 1, 2, 3]);
  assert.deepEqual(await Promise.all(during), [false, false, false, false]);
  assert.equal(fake.reads, 2);
  assert.equal(killSwitch.state().reading, true);
  fake.release();
  await tick();
  assert.equal(killSwitch.state().reading, false);
  assert.equal(await killSwitch.isOff("showDetail", 59_999), true);
  assert.equal(fake.reads, 2);
});

test("on read failure the last value holds for 5 minutes, then every function is off", async () => {
  const failures = [];
  const fake = fakeDoc({showDetail: false, searchCatalog: true});
  const killSwitch = createKillSwitch({readDoc: fake.readDoc, log: {readFailed: event => failures.push(event)}});
  assert.equal(await killSwitch.isOff("showDetail", 0), false);
  fake.fail = true;
  for (let at = 30_000; at <= STALE_LIMIT_MS; at += 30_000) {
    assert.equal(await killSwitch.isOff("showDetail", at), false, `at ${at}`);
    assert.equal(await killSwitch.isOff("searchCatalog", at), true, `at ${at}`);
    await tick();
  }
  assert.equal(failures.length, 10);
  assert.deepEqual(failures[0], {reason: "error", code: 14});
  assert.equal(await killSwitch.isOff("showDetail", STALE_LIMIT_MS + 1), true);
  assert.equal(await killSwitch.isOff("showDetail", STALE_LIMIT_MS + 30_000), true);
  // Past the limit the value is unusable, so a call waits for the read: a
  // successful one restores the stored value at once.
  fake.fail = false;
  assert.equal(await killSwitch.isOff("showDetail", STALE_LIMIT_MS + 60_000), false);
});

test("an instance idle past the stale limit re-reads before answering instead of failing closed", async () => {
  const fake = fakeDoc({showDetail: false});
  const killSwitch = createKillSwitch({readDoc: fake.readDoc});
  assert.equal(await killSwitch.isOff("showDetail", 0), false);
  fake.hold = true;
  let settled = false;
  const late = killSwitch.isOff("showDetail", STALE_LIMIT_MS + 10_000).then(value => { settled = true; return value; });
  await tick();
  assert.equal(settled, false, "answered from a value past the stale limit");
  fake.release();
  assert.equal(await late, false);
  assert.equal(fake.reads, 2);
});

test("if the first read fails the instance is off until a later read succeeds", async () => {
  const fake = fakeDoc({});
  fake.fail = true;
  const killSwitch = createKillSwitch({readDoc: fake.readDoc});
  assert.equal(await killSwitch.isOff("showDetail", 0), true);
  // No retry storm: without a usable value, a failed read is retried after a
  // 1 s backoff, not on every request.
  assert.equal(await killSwitch.isOff("showDetail", 999), true);
  assert.equal(fake.reads, 1);
  fake.fail = false;
  assert.equal(await killSwitch.isOff("showDetail", 1_000), false);
  assert.equal(fake.reads, 2);
  // With a value, refreshes go back to every 30 s.
  assert.equal(await killSwitch.isOff("showDetail", 2_000), false);
  assert.equal(fake.reads, 2);
});

// ---- Cold start with a slow first read (fake timers) -------------------------

// A readDoc whose answers arrive after the given delays, on the mocked clock.
function slowDoc(t, steps) {
  const fake = {reads: 0};
  fake.readDoc = () => {
    const {delay, doc} = steps[Math.min(fake.reads, steps.length - 1)];
    fake.reads += 1;
    return new Promise(resolve => setTimeout(() => resolve(doc), delay));
  };
  return fake;
}

// Lets promise callbacks and the read's own scheduling run between ticks.
async function advance(t, ms) {
  await tick();
  t.mock.timers.tick(ms);
  await tick();
}

test("cold-start timeouts: 5 s while no value exists, 2 s for refreshes, retry after 1 s", () => {
  assert.equal(COLD_READ_TIMEOUT_MS, 5_000);
  assert.equal(READ_TIMEOUT_MS, 2_000);
  assert.equal(COLD_RETRY_MS, 1_000);
});

test("a cold first read taking 2.5 s answers from that read instead of failing closed", async t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  const failures = [];
  const fake = slowDoc(t, [{delay: 2_500, doc: {showDetail: false, searchCatalog: false}}]);
  const killSwitch = createKillSwitch({readDoc: fake.readDoc, log: {readFailed: failure => failures.push(failure)}});
  let answer;
  const pending = killSwitch.isOff("showDetail", 0).then(value => { answer = value; });
  await advance(t, 2_000);
  assert.equal(answer, undefined, "answered before the read finished");
  await advance(t, 500);
  await pending;
  assert.equal(answer, false);
  assert.deepEqual(failures, []);
  assert.equal(fake.reads, 1);
});

test("a cold read slower than 5 s fails closed, then its late result is applied without another read", async t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  const failures = [];
  const fake = slowDoc(t, [{delay: 6_000, doc: {showDetail: false, searchCatalog: false}}]);
  const killSwitch = createKillSwitch({readDoc: fake.readDoc, log: {readFailed: failure => failures.push(failure)}});
  const first = killSwitch.isOff("showDetail", 0);
  await advance(t, 5_000);
  assert.equal(await first, true);
  assert.deepEqual(failures, [{reason: "timeout", code: null}]);
  await advance(t, 1_000);
  // The late answer is in: on, with no second read and no 30 s wait.
  assert.equal(await killSwitch.isOff("showDetail", 6_000), false);
  assert.equal(fake.reads, 1);
  assert.equal(failures.length, 1);
});

test("a late result never overwrites a newer read's value", async t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  const fake = slowDoc(t, [{delay: 8_000, doc: {showDetail: false}}, {delay: 10, doc: {showDetail: true}}]);
  const killSwitch = createKillSwitch({readDoc: fake.readDoc});
  const first = killSwitch.isOff("showDetail", 0);
  await advance(t, 5_000);
  assert.equal(await first, true);
  // The cold retry, 1 s later, answers quickly with the switch on.
  const second = killSwitch.isOff("showDetail", 6_000);
  await advance(t, 10);
  assert.equal(await second, true);
  assert.equal(fake.reads, 2);
  // The first read lands afterwards with an older value: ignored.
  await advance(t, 3_000);
  assert.equal(await killSwitch.isOff("showDetail", 6_100), true);
  assert.equal(fake.reads, 2);
});

test("a warm refresh still times out after 2 s and keeps the last value", async t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  const failures = [];
  const fake = slowDoc(t, [{delay: 0, doc: {}}, {delay: 3_000, doc: {showDetail: true}}]);
  const killSwitch = createKillSwitch({readDoc: fake.readDoc, log: {readFailed: failure => failures.push(failure)}});
  const cold = killSwitch.isOff("showDetail", 0);
  await advance(t, 0);
  assert.equal(await cold, false);
  assert.equal(await killSwitch.isOff("showDetail", REFRESH_MS), false);
  await advance(t, 2_000);
  assert.deepEqual(failures, [{reason: "timeout", code: null}]);
  assert.equal(killSwitch.state().reading, false);
  // The late refresh result still lands.
  await advance(t, 1_000);
  assert.equal(await killSwitch.isOff("showDetail", REFRESH_MS + 3_000), true);
});

test("a readDoc that throws synchronously, or returns malformed data, counts as a failed read", async () => {
  const failures = [];
  const throwing = createKillSwitch({readDoc: () => { throw new Error("boom"); },
    log: {readFailed: event => failures.push(event)}});
  assert.equal(await throwing.isOff("showDetail", 0), true);
  const malformed = createKillSwitch({readDoc: async () => "on", log: {readFailed: event => failures.push(event)}});
  assert.equal(await malformed.isOff("searchCatalog", 0), true);
  assert.deepEqual(failures, [{reason: "error", code: null}, {reason: "malformed", code: null}]);
});

test("a read that never answers times out and fails closed", async () => {
  const failures = [];
  const killSwitch = createKillSwitch({readDoc: () => new Promise(() => {}), readTimeoutMs: 20, coldReadTimeoutMs: 20,
    log: {readFailed: event => failures.push(event)}});
  assert.equal(await killSwitch.isOff("showDetail", 0), true);
  assert.deepEqual(failures, [{reason: "timeout", code: null}]);
  assert.equal(killSwitch.state().reading, false);
});

test("a clock that moves backwards triggers a read instead of stalling refreshes", async () => {
  const fake = fakeDoc({});
  const killSwitch = createKillSwitch({readDoc: fake.readDoc});
  await killSwitch.isOff("showDetail", 100_000);
  fake.doc = {showDetail: true};
  assert.equal(await killSwitch.isOff("showDetail", 50_000), false);
  assert.equal(fake.reads, 2);
  await tick();
  assert.equal(await killSwitch.isOff("showDetail", 50_001), true);
});

test("unknown switch names and bad options are programming errors", async () => {
  const killSwitch = createKillSwitch({readDoc: async () => ({})});
  await assert.rejects(killSwitch.isOff("discover", 0), TypeError);
  await assert.rejects(killSwitch.isOff("showDetail", NaN), TypeError);
  assert.throws(() => createKillSwitch({}), TypeError);
  assert.throws(() => createKillSwitch({readDoc: async () => ({}), refreshMs: 0}), TypeError);
});

// ---- Firestore reader and the budget shutoff's writer ----------------------

// A fake Admin Firestore holding one document, with a transaction that
// records its writes the way Firestore's merge would apply them.
function fakeDb(initial) {
  const db = {data: initial, writes: [], transactions: 0, paths: []};
  const snapshot = () => ({exists: db.data !== undefined, data: () => (db.data === undefined ? undefined : {...db.data})});
  db.doc = path => { db.paths.push(path); return {path, get: async () => snapshot()}; };
  db.runTransaction = async fn => {
    db.transactions += 1;
    return fn({
      get: async () => snapshot(),
      set: (target, data, options) => {
        db.writes.push({path: target.path, data, options});
        db.data = options?.merge ? {...db.data, ...data} : data;
      },
    });
  };
  return db;
}

const INTERVAL = "2026-12-01T08:00:00Z";
const NOW = Date.parse("2026-12-07T10:00:00Z");

test("readKillSwitchDoc reads config/catalogKillSwitch and maps a missing document to null", async () => {
  const present = fakeDb({showDetail: true});
  assert.deepEqual(await readKillSwitchDoc(present), {showDetail: true});
  assert.deepEqual(present.paths, [KILL_SWITCH_DOC]);
  assert.equal(await readKillSwitchDoc(fakeDb(undefined)), null);
});

test("tripKillSwitch merges both switches on with the trip details, keeping other fields", async () => {
  const db = fakeDb({note: "operator note", clearedForInterval: "2026-11-01T07:00:00Z", showDetail: false});
  const result = await tripKillSwitch(db, {costAmount: 31.5, costIntervalStart: INTERVAL}, {thresholdAmount: 25, now: () => NOW});
  assert.deepEqual(result, {action: "tripped", reason: null});
  assert.equal(db.writes.length, 1);
  const [write] = db.writes;
  assert.equal(write.path, KILL_SWITCH_DOC);
  assert.deepEqual(write.options, {merge: true});
  assert.deepEqual(write.data, {showDetail: true, searchCatalog: true, trippedAt: new Date(NOW), trippedCostAmount: 31.5,
    trippedInterval: INTERVAL});
  assert.equal(db.data.note, "operator note");
  assert.equal(db.data.clearedForInterval, "2026-11-01T07:00:00Z");
  // Never writes false, whatever was there.
  for (const value of Object.values(write.data)) assert.notEqual(value, false);
});

test("a missing document is created on by the writer", async () => {
  const db = fakeDb(undefined);
  assert.equal((await tripKillSwitch(db, {costAmount: 25, costIntervalStart: INTERVAL}, {thresholdAmount: 25, now: () => NOW})).action, "tripped");
  assert.equal(db.data.showDetail, true);
  assert.equal(db.data.searchCatalog, true);
});

test("clearedForInterval for this interval stops the writer, compared as instants not strings", async () => {
  for (const cleared of [INTERVAL, "2026-12-01T08:00:00.000Z", "2026-12-01T00:00:00-08:00", new Date(INTERVAL),
    {toMillis: () => Date.parse(INTERVAL)}]) {
    const db = fakeDb({showDetail: false, searchCatalog: false, clearedForInterval: cleared});
    const result = await tripKillSwitch(db, {costAmount: 99, costIntervalStart: "2026-12-01T08:00:00.000Z"}, {thresholdAmount: 25, now: () => NOW});
    assert.deepEqual(result, {action: "skipped", reason: "cleared_for_interval"}, String(cleared));
    assert.equal(db.writes.length, 0);
  }
});

test("an unparseable or different clearedForInterval does not stop the writer", async () => {
  for (const cleared of ["not a date", "", 0, null, {}, "2026-11-01T07:00:00Z", {toMillis: () => NaN}]) {
    const db = fakeDb({showDetail: false, searchCatalog: false, clearedForInterval: cleared});
    const result = await tripKillSwitch(db, {costAmount: 30, costIntervalStart: INTERVAL}, {thresholdAmount: 25, now: () => NOW});
    assert.equal(result.action, "tripped", JSON.stringify(cleared));
    assert.equal(db.data.showDetail, true);
  }
});

test("duplicate messages for a tripped interval keep the first trippedAt; a new interval trips again", async () => {
  const db = fakeDb(undefined);
  await tripKillSwitch(db, {costAmount: 26, costIntervalStart: INTERVAL}, {thresholdAmount: 25, now: () => NOW});
  const duplicate = await tripKillSwitch(db, {costAmount: 27, costIntervalStart: "2026-12-01T08:00:00.000Z"},
    {thresholdAmount: 25, now: () => NOW + 3_600_000});
  assert.deepEqual(duplicate, {action: "skipped", reason: "already_tripped"});
  assert.equal(db.writes.length, 1);
  assert.deepEqual(db.data.trippedAt, new Date(NOW));
  // An operator who sets a switch false without clearedForInterval sees it re-tripped.
  db.data = {...db.data, showDetail: false};
  assert.equal((await tripKillSwitch(db, {costAmount: 28, costIntervalStart: INTERVAL}, {thresholdAmount: 25, now: () => NOW})).action, "tripped");
  assert.equal(db.data.showDetail, true);
  const next = await tripKillSwitch(db, {costAmount: 40, costIntervalStart: "2027-01-01T08:00:00Z"}, {thresholdAmount: 25, now: () => NOW});
  assert.equal(next.action, "tripped");
  assert.equal(db.data.trippedInterval, "2027-01-01T08:00:00Z");
});

test("the writer rejects a malformed interval or amount before touching Firestore", async () => {
  const db = fakeDb(undefined);
  await assert.rejects(tripKillSwitch(db, {costAmount: 1, costIntervalStart: "soon"}, {thresholdAmount: 25}), TypeError);
  await assert.rejects(tripKillSwitch(db, {costAmount: 1, costIntervalStart: Date.parse(INTERVAL)}, {thresholdAmount: 25}),
    TypeError);
  await assert.rejects(tripKillSwitch(db, {costAmount: "1", costIntervalStart: INTERVAL}, {thresholdAmount: 25}), TypeError);
  for (const thresholdAmount of [undefined, 0, -1, NaN, "25"]) {
    await assert.rejects(tripKillSwitch(db, {costAmount: 30, costIntervalStart: INTERVAL}, {thresholdAmount}), TypeError);
  }
  assert.equal(db.transactions, 0);
});

test("a clear without clearedAtCost holds for the rest of the month, whatever the cost", async () => {
  for (const clearedAtCost of [undefined, null, "30", NaN, {}]) {
    const db = fakeDb({showDetail: false, searchCatalog: false, clearedForInterval: INTERVAL,
      ...(clearedAtCost === undefined ? {} : {clearedAtCost})});
    for (const costAmount of [26, 60, 5000]) {
      assert.deepEqual(await tripKillSwitch(db, {costAmount, costIntervalStart: INTERVAL}, {thresholdAmount: 25, now: () => NOW}),
        {action: "skipped", reason: "cleared_for_interval"}, `${String(clearedAtCost)} at ${costAmount}`);
    }
    assert.equal(db.writes.length, 0);
  }
});

test("a clear with clearedAtCost holds until cost reaches clearedAtCost + threshold, then trips again", async () => {
  const db = fakeDb({showDetail: false, searchCatalog: false, clearedForInterval: INTERVAL, clearedAtCost: 30});
  const at = costAmount => tripKillSwitch(db, {costAmount, costIntervalStart: INTERVAL}, {thresholdAmount: 25, now: () => NOW});
  assert.equal((await at(31)).reason, "cleared_for_interval");
  assert.equal((await at(54.99)).reason, "cleared_for_interval");
  assert.equal(db.writes.length, 0);
  assert.deepEqual(await at(55), {action: "tripped", reason: "rearmed"});
  assert.equal(db.data.showDetail, true);
  assert.equal(db.data.searchCatalog, true);
  assert.equal(db.data.trippedCostAmount, 55);
  // The operator's fields stay; later messages for the month are duplicates.
  assert.equal(db.data.clearedAtCost, 30);
  assert.equal(db.data.clearedForInterval, INTERVAL);
  assert.deepEqual(await at(70), {action: "skipped", reason: "already_tripped"});
  assert.equal(db.writes.length, 1);
  // A clearedAtCost from another month's clear doesn't apply.
  const other = fakeDb({showDetail: false, searchCatalog: false, clearedForInterval: "2026-11-01T07:00:00Z", clearedAtCost: 1000});
  assert.equal((await tripKillSwitch(other, {costAmount: 26, costIntervalStart: INTERVAL},
    {thresholdAmount: 25, now: () => NOW})).action, "tripped");
});

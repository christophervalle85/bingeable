"use strict";

const assert = require("node:assert/strict");
const test = require("node:test");
const {createRollingLimits, networkLimits} = require("../rolling-limits");
const {memoryFirestore, START} = require("./password-reset-fixture.cjs");

const HOUR = 3_600_000;
const DAY = 24 * HOUR;
const LIMITS = "someLimits";

function setUp(options) {
  const db = memoryFirestore();
  const limits = createRollingLimits(db, {collection: LIMITS, idFor: (scope, key) => scope + "-" + key, ...options});
  /** Reads `list` at `at`, then does `act` with it. Resolves to the wait. */
  const use = (list, at, act = () => {}) => db.runTransaction(async tx => {
    const read = await limits.read(tx, list, at);
    act(read);
    return read.wait;
  });
  const record = (list, at) => use(list, at, read => read.record());
  const stored = async id => (await db.doc(`${LIMITS}/${id}`).get()).data();
  return {db, use, record, stored};
}

test("a limit waits for the longest of its windows and opens exactly when that ends", async () => {
  const h = setUp();
  const list = [{scope: "a", key: "1", windows: [[HOUR, 2], [DAY, 3]]}];
  for (const at of [START, START + 10]) assert.equal(await h.record(list, at), 0);
  assert.equal(await h.use(list, START + 20), HOUR - 20);
  assert.equal(await h.use(list, START + HOUR - 1), 1);
  assert.equal(await h.record(list, START + HOUR), 0);
  assert.equal(await h.use(list, START + 2 * HOUR), DAY - 2 * HOUR);
  assert.equal(await h.use(list, START + DAY), 0);
});

test("a document holds only times, and is kept as long as its limit says", async () => {
  const month = {scope: "month", key: "1", windows: [[30 * DAY, 6]], purgeMs: 30 * DAY};
  for (const [options, purge] of [[{}, DAY], [{purgeMs: 2 * DAY}, 2 * DAY]]) {
    const h = setUp(options);
    await h.record([{scope: "day", key: "1", windows: [[DAY, 6]]}, month], START);
    const [day, long] = [await h.stored("day-1"), await h.stored("month-1")];
    assert.deepEqual([Object.keys(day).sort(), day.at, day.purgeAt.toMillis()], [["at", "purgeAt"], [START], START + purge]);
    assert.equal(long.purgeAt.toMillis(), START + 30 * DAY);
  }
});

test("times older than the longest window are dropped, and one record can be taken back", async () => {
  const h = setUp();
  const list = [{scope: "a", key: "1", windows: [[HOUR, 5]]}];
  for (const at of [START, START + 5, START + HOUR]) await h.record(list, at);
  assert.deepEqual((await h.stored("a-1")).at, [START + 5, START + HOUR]);
  for (let i = 0; i < 2; i++) await h.use(list, START + HOUR, read => read.takeBack(START + HOUR));
  assert.deepEqual((await h.stored("a-1")).at, [START + 5]);
});

test("an IPv6 network has a second limit for its /48, three times as high", () => {
  const windows = [[HOUR, 10]];
  assert.deepEqual(networkLimits("ask", "203.0.113.1", windows), [{scope: "network", key: "ask 203.0.113.1", windows}]);
  assert.deepEqual(networkLimits("ask", null, windows), [{scope: "network", key: "ask unknown", windows}]);
  assert.deepEqual(networkLimits("ask", "2001:db8:1:2::/64", windows).map(({key, windows}) => [key, windows]),
    [["ask 2001:db8:1:2::/64", windows], ["ask 2001:db8:1::/48", [[HOUR, 30]]]]);
});

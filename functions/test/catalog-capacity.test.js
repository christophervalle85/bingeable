const assert = require("node:assert/strict");
const {test} = require("node:test");

const {allowedAdmissions} = require("../catalog-capacity");
const {CONTROL, createMemoryCatalogStore, workPath} = require("../catalog-store");

const NOW = "2026-12-05T12:00:00.000Z";
const range = (start, count) => Array.from({length: count}, (_, i) => start + i);

test("allowedAdmissions uses the larger of the two counts", () => {
  const ids = [1, 2, 3, 4, 5];
  assert.deepEqual(allowedAdmissions({ids, existing: [], workCount: 947, showCount: 900, threshold: 950}), [1, 2, 3]);
  assert.deepEqual(allowedAdmissions({ids, existing: [], workCount: 900, showCount: 947, threshold: 950}), [1, 2, 3]);
});

test("allowedAdmissions admits exactly threshold - size when fewer slots remain", () => {
  assert.deepEqual(allowedAdmissions({ids: [10, 11, 12, 13, 14], existing: [], workCount: 948, showCount: 948,
    threshold: 950}), [10, 11]);
});

test("allowedAdmissions skips existing, duplicate and invalid IDs in input order", () => {
  const ids = [5, 5, 0, -1, 1.5, "7", 3, 2, 3, 9];
  assert.deepEqual(allowedAdmissions({ids, existing: new Set([3]), workCount: 0, showCount: 0, threshold: 950}),
    [5, 2, 9]);
  // Existing IDs do not use up a slot.
  assert.deepEqual(allowedAdmissions({ids: [3, 4, 6], existing: [3], workCount: 949, showCount: 0, threshold: 950}),
    [4]);
});

test("allowedAdmissions admits nothing at or above the threshold or without one", () => {
  const base = {ids: [1, 2], existing: [], workCount: 950, showCount: 10};
  assert.deepEqual(allowedAdmissions({...base, threshold: 950}), []);
  assert.deepEqual(allowedAdmissions({...base, workCount: 980, threshold: 950}), []);
  assert.deepEqual(allowedAdmissions({...base, showCount: 951, workCount: 0, threshold: 950}), []);
  assert.deepEqual(allowedAdmissions({...base, workCount: 0, threshold: null}), []);
  assert.deepEqual(allowedAdmissions({...base, workCount: 0, threshold: undefined}), []);
});

test("allowedAdmissions rejects malformed thresholds and counts", () => {
  assert.throws(() => allowedAdmissions({ids: [1], existing: [], workCount: 0, showCount: 0, threshold: -1}));
  assert.throws(() => allowedAdmissions({ids: [1], existing: [], workCount: 0, showCount: 0, threshold: "950"}));
  assert.throws(() => allowedAdmissions({ids: [1], existing: [], workCount: NaN, showCount: 0, threshold: 950}));
});

async function leasedStore({shows = 0, work = 0, countError = null} = {}) {
  // Show IDs start at 1; work-only IDs start at 100000 so the two sets can differ.
  const store = createMemoryCatalogStore({countError,
    shows: range(1, shows).map(showID => ({showID, name: "Show " + showID}))});
  const {token} = await store.acquire(NOW);
  const queued = range(100000, work).map(id => [workPath(id), {dueAt: "2026-12-06T00:00:00.000Z"}]);
  for (let i = 0; i < queued.length; i += 300) await store.apply(token, queued.slice(i, i + 300));
  return {store, token};
}

test("store.admit skips IDs known in either collection and writes dueAt = now", async () => {
  const {store, token} = await leasedStore({shows: 3, work: 2});
  // 2 has a show only; 100001 has a work record only.
  const result = await store.admit(token, [2, 100001, 500, 501, 500], {threshold: 950, now: NOW});
  assert.deepEqual(result, {admitted: [500, 501], refused: [], workCount: 2, showCount: 3, skippedReason: null});
  assert.deepEqual(await store.readWork(500), {dueAt: NOW});
  assert.deepEqual(await store.readWork(501), {dueAt: NOW});
  assert.equal(await store.readWork(2), undefined, "a known show is not re-queued here");
  assert.deepEqual(await store.readWork(100001), {dueAt: "2026-12-06T00:00:00.000Z"});
});

test("store.admit stops at the threshold", async () => {
  const {store, token} = await leasedStore({shows: 10, work: 948});
  const result = await store.admit(token, [600, 601, 602, 603, 604], {threshold: 950, now: NOW});
  assert.deepEqual(result.admitted, [600, 601]);
  assert.deepEqual(result.refused, [602, 603, 604]);
  assert.equal(result.workCount, 948);
  assert.equal(result.showCount, 10);
  assert.equal(result.skippedReason, null);
  assert.equal(await store.readWork(602), undefined);

  const full = await store.admit(token, [602], {threshold: 950, now: NOW});
  assert.deepEqual(full, {admitted: [], refused: [602], workCount: 950, showCount: 10, skippedReason: "catalog_full"});
  assert.equal(await store.readWork(602), undefined);
});

test("store.admit writes extraWrites when it admits nothing", async () => {
  const {store, token} = await leasedStore({shows: 5});
  const result = await store.admit(token, [700], {threshold: 5, now: NOW,
    extraWrites: [[CONTROL, {genreIntake: {next: 1}}]]});
  assert.deepEqual(result.admitted, []);
  assert.equal(result.skippedReason, "catalog_full");
  const control = await store.readCampaign(CONTROL);
  assert.deepEqual(control.genreIntake, {next: 1});
  assert.equal(await store.readWork(700), undefined);
});

test("store.admit can derive extraWrites from the admission result", async () => {
  const {store, token} = await leasedStore({work: 1});
  let seen;
  await store.admit(token, [800, 801], {threshold: 2, now: NOW, extraWrites: result => {
    seen = result;
    return [[CONTROL, {lastAdmitted: result.admitted.length}]];
  }});
  assert.deepEqual(seen, {admitted: [800], refused: [801], workCount: 1, showCount: 0, skippedReason: null});
  assert.equal((await store.readCampaign(CONTROL)).lastAdmitted, 1);
});

test("store.admit makes no writes after the lease token changes", async () => {
  const {store, token} = await leasedStore();
  await store.apply(token, [[CONTROL, {token: "successor"}]]);
  await assert.rejects(store.admit(token, [900], {threshold: 950, now: NOW,
    extraWrites: [[CONTROL, {genreIntake: {next: 2}}]]}), /lease lost/);
  assert.equal(await store.readWork(900), undefined);
  const control = await store.readCampaign(CONTROL);
  assert.equal(control.genreIntake, undefined);
  assert.equal(control.token, "successor");
});

test("store.admit reports count_failed without throwing or admitting", async () => {
  const {store, token} = await leasedStore({shows: 1, countError: new Error("aggregate unavailable")});
  const result = await store.admit(token, [1, 950, 951], {threshold: 950, now: NOW,
    extraWrites: [[CONTROL, {genreIntake: {next: 3}}]]});
  assert.deepEqual(result, {admitted: [], refused: [950, 951], workCount: null, showCount: null,
    skippedReason: "count_failed"});
  assert.equal(await store.readWork(950), undefined);
  assert.deepEqual((await store.readCampaign(CONTROL)).genreIntake, {next: 3});
});

test("store.admit still checks the lease when the count would fail", async () => {
  const {store, token} = await leasedStore({countError: new Error("aggregate unavailable")});
  await store.apply(token, [[CONTROL, {token: "successor"}]]);
  await assert.rejects(store.admit(token, [1], {threshold: 950, now: NOW}), /lease lost/);
});

test("store.admit rejects malformed options before reading", async () => {
  const {store, token} = await leasedStore();
  await assert.rejects(store.admit(token, [1], {threshold: null, now: NOW}), /threshold/);
  await assert.rejects(store.admit(token, [1], {threshold: 950}), /time/);
  await assert.rejects(store.admit(token, "1", {threshold: 950, now: NOW}), /IDs/);
  assert.equal(await store.readWork(1), undefined);
});

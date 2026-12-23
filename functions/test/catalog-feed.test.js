"use strict";

// Phase 1 change-feed measurement (CATALOG_FEED_MEASURE). Offline: fake
// sources and the in-memory store only.

const assert = require("node:assert/strict");
const net = require("node:net");
const {after, test} = require("node:test");

let networkAttempts = 0;
const originalConnect = net.Socket.prototype.connect;
const originalFetch = globalThis.fetch;
function blockNetwork() {
  networkAttempts++;
  throw new Error("The offline feed measurement tests attempted a network request");
}
net.Socket.prototype.connect = blockNetwork;
globalThis.fetch = blockNetwork;
after(() => {
  net.Socket.prototype.connect = originalConnect;
  globalThis.fetch = originalFetch;
  assert.equal(networkAttempts, 0);
});

const {createFeedMeasure, measureReport, finishFeedMeasure, mergeMeasure, mergeSettled, shadowPlan, validatedTotal,
  checkPage, REJECT_REASONS, SHADOW_MAX_PAGES} = require("../catalog-feed");
const {runCatalogJob} = require("./catalog-job-fixture.cjs");
const {CONTROL, createMemoryCatalogStore} = require("../catalog-store");
const {DISCOVER_PATH} = require("../discover-page");
const {BROWSE_MANIFEST_PATH} = require("../discover-browse");

const page = (number, totalPages, totalResults, ids) =>
  ({page: number, total_pages: totalPages, total_results: totalResults, results: ids.map(id => ({id}))});
// `count` distinct IDs from `base`.
const idsFrom = (base, count) => Array.from({length: count}, (_, i) => base + i);
// A self-consistent page of a day with `total` results: 100 rows on every page
// but the last.
function dayPage(number, total, base = 1) {
  const pages = Math.ceil(total / 100);
  const rows = number < pages ? 100 : total - 100 * (pages - 1);
  return page(number, pages, total, idsFrom(base + (number - 1) * 100, Math.max(0, rows)));
}

test("only a well-formed, self-consistent page within the day limits has a validated total", () => {
  assert.equal(validatedTotal(page(1, 1, 2, [1, 2]), 1), 2);
  assert.equal(validatedTotal(page(2, 40, 4000, idsFrom(1, 100)), 2), 4000);
  assert.equal(validatedTotal(page(40, 40, 3950, idsFrom(1, 50)), 40), 3950);
  assert.equal(validatedTotal(page(2, 2, 150, idsFrom(1, 30)), 2), 150);
  assert.equal(validatedTotal(page(1, 0, 0, []), 1), 0);
  for (const [data, number, reason] of [
    [page(1, 41, 10, [1]), 1, "cap"], // more pages than a day allows
    [page(1, 1, 4001, [1]), 1, "cap"], // more results than a day allows
    [page(1, 1, 1, [0]), 1, "malformed"], // an invalid ID
    [page(1, 1, 1, [1.5]), 1, "malformed"],
    [{...page(1, 1, 1, [1]), results: Array.from({length: 500}, (_, i) => ({id: i + 1}))}, 1, "malformed"],
    [page(2, 2, 2, [1]), 1, "malformed"], // not the requested page
    [page(3, 2, 2, [1]), 3, "malformed"], // past the last page
    [{page: 1, total_pages: 1, results: [{id: 1}]}, 1, "malformed"], // no total_results
    [{...page(1, 1, 1, [1]), total_results: "1"}, 1, "malformed"],
    [{...page(1, 1, 1, [1]), total_pages: -1}, 1, "malformed"],
    // Pages that contradict themselves.
    [page(1, 1, 3900, [1, 2]), 1, "over_total"], // the reviewer's example: one page can't hold 3900
    [page(1, 0, 5, []), 1, "zero_mismatch"], // no pages but some results
    [page(1, 1, 0, []), 1, "zero_mismatch"], // a page but no results: how a real empty day may look
    [page(1, 1, 1, [1, 2]), 1, "over_total"], // more rows than results
    [page(1, 2, 150, idsFrom(1, 50)), 1, "not_full"], // a page before the last that isn't full
    [page(1, 2, 150, idsFrom(1, 101)), 1, "not_full"],
    [page(2, 2, 150, idsFrom(1, 101)), 2, "not_full"], // a last page over 100 rows
    [page(2, 3, 300, idsFrom(1, 101)), 2, "not_full"],
    [null, 1, "malformed"], [undefined, 1, "malformed"], ["page", 1, "malformed"], [{results: "x"}, 1, "malformed"],
  ]) {
    const label = JSON.stringify(data)?.slice(0, 80);
    assert.equal(validatedTotal(data, number), null, label);
    assert.deepEqual(checkPage(data, number), {reason}, label);
    assert.ok(REJECT_REASONS.includes(reason));
  }
  assert.deepEqual(checkPage(page(1, 1, 2, [1, 2]), 1), {total: 2});
});

test("the stored records keep the max per day (or a confirmation once made) for the newest four days", () => {
  const stored = {"2026-12-01": 10, "2026-12-02": 500, "2026-12-03": 30, "2026-12-04": 40,
    "2026-1-5": 9, "__proto__": 1, "2026-12-06T00:00": 3, "2026-11-30": -1, "2026-11-29": "7"};
  const merged = mergeMeasure(stored, {"2026-12-02": 400, "2026-12-04": 45, "2026-12-05": 7, "bad": 99});
  assert.deepEqual(merged, {"2026-12-05": 7, "2026-12-04": 45, "2026-12-03": 30, "2026-12-02": 500});
  assert.deepEqual(mergeMeasure(null, {"2026-12-05": 1}), {"2026-12-05": 1});
  assert.deepEqual(mergeMeasure(["x"], null), {});
  const settled = mergeSettled({"2026-12-01": true, "2026-12-02": true, "2026-12-03": false, "2026-12-04": "true",
    "2026-1-1": true}, {"2026-12-02": false, "2026-12-03": true, "2026-12-05": false, "bad": true, "2026-12-06": 1});
  assert.deepEqual(settled, {"2026-12-05": false, "2026-12-03": true, "2026-12-02": true, "2026-12-01": true});
  assert.deepEqual(mergeSettled(null, null), {});
});

test("observe records only validated pages for valid day strings, and never throws", () => {
  const measure = createFeedMeasure({feedMeasure: {"2026-12-04": 50, "not-a-day": 99}});
  measure.observe("2026-12-04", 1, dayPage(1, 40));
  measure.observe("2026-12-04", 1, page(1, 41, 4100, [1]));
  measure.observe("2026-12-05", 1, dayPage(1, 120));
  measure.observe("2026-12-05", 2, page(2, 2, 110, idsFrom(1, 10)));
  measure.observe("2026-12-05", 1, page(1, 1, 5000, [1]));
  measure.observe("2026-12-05", 1, page(1, 1, 3900, [1, 2]));
  measure.observe("2026-12-05T00", 1, page(1, 1, 9, idsFrom(1, 9)));
  measure.observe("2026-12-06", 1, {get results() { throw new Error("hostile getter"); }});
  assert.deepEqual(Object.fromEntries(measure.observed), {"2026-12-04": 40, "2026-12-05": 120});
  assert.equal(measure.maxObserved("2026-12-04"), 50);
  assert.equal(measure.maxObserved("2026-12-05"), 120);
  assert.equal(measure.maxObserved("2026-12-06"), null);
});

test("observe counts each read page it rejects under one fixed reason, and nothing for bad day strings", () => {
  const measure = createFeedMeasure(null);
  const report = measureReport(measure);
  assert.deepEqual(report.rejectedPages, {malformed: 0, cap: 0, zero_mismatch: 0, over_total: 0, not_full: 0});
  measure.observe(YESTERDAY, 1, page(1, 1, 2, [1, 2])); // valid: not counted
  measure.observe(YESTERDAY, 1, page(1, 1, 0, [])); // empty day
  measure.observe(YESTERDAY, 1, page(1, 0, 5, []));
  measure.observe(YESTERDAY, 1, page(1, 2, 150, idsFrom(1, 50)));
  measure.observe(YESTERDAY, 1, page(1, 1, 3900, [1, 2]));
  measure.observe(YESTERDAY, 1, page(1, 41, 4100, idsFrom(1, 100)));
  measure.observe(YESTERDAY, 1, {results: "x"});
  measure.observe("not-a-day", 1, page(1, 1, 0, [])); // never inspected
  measure.observe(YESTERDAY, 1, {get results() { throw new Error("hostile getter"); }}); // not countable
  // The report shares the live tally, so it is current even if the run stops early.
  assert.deepEqual(report.rejectedPages, {malformed: 1, cap: 1, zero_mismatch: 2, over_total: 1, not_full: 1});
  assert.deepEqual(Object.fromEntries(measure.observed), {[YESTERDAY]: 2});
  assert.deepEqual(Object.keys(measureReport().rejectedPages), REJECT_REASONS);
});

test("the 12:00 run settles yesterday; the 18:00 run may retry it, then re-reads the day before", () => {
  const at = hour => `2026-12-05T${String(hour).padStart(2, "0")}:01:00.000Z`;
  assert.deepEqual(shadowPlan(at(0)), []);
  assert.deepEqual(shadowPlan(at(6)), []);
  assert.deepEqual(shadowPlan(at(12)), [{day: "2026-12-04", kind: "settle"}]);
  assert.deepEqual(shadowPlan("2026-12-05T17:59:59.000Z"), [{day: "2026-12-04", kind: "settle"}]);
  assert.deepEqual(shadowPlan(at(18)), [{day: "2026-12-04", kind: "retry"}, {day: "2026-12-03", kind: "reread"}]);
  assert.deepEqual(shadowPlan("2027-01-01T18:00:00.000Z"),
    [{day: "2026-12-31", kind: "retry"}, {day: "2026-12-30", kind: "reread"}]);
});

// ---- Test 16: ordering, slow sources, maxObserved and failed writes ---------

const TODAY = "2026-12-05";
const YESTERDAY = "2026-12-04";
const DAY_BEFORE = "2026-12-03";
const NOON = TODAY + "T12:00:00.000Z";
const EVENING = TODAY + "T18:00:00.000Z";

// Replaces the clock that ctx.hasTime reads, for one test.
function fakeClock(t) {
  const original = performance.now;
  let now = 0;
  performance.now = () => now;
  t.after(() => { performance.now = original; });
  return {advance: ms => { now += ms; }};
}

// One stored show so both pages publish, no due work, and stored records.
async function measureStore(feedMeasure, extra = {}) {
  const store = createMemoryCatalogStore({shows: [{showID: 1, name: "Show 1", genres: [{id: 35, name: "Comedy"}]}]});
  const {token} = await store.acquire("2026-12-01T00:00:00.000Z");
  await store.apply(token, [[CONTROL, {token: null, leaseUntil: null, scanDone: true,
    ...(feedMeasure ? {feedMeasure} : {}), ...extra}]]);
  return store;
}

// Today's list is one clean page; other days come from `days(day, page)`.
// `onDay` runs, and is awaited, before each of those other days' pages.
function feedSource({days, today = number => page(number, 1, 3, [7, 8, 9]), onDay = () => {},
  onDiscover = () => {}}) {
  const calls = [];
  return {
    calls,
    remainingRequests: 200,
    async listChanges({startDate, endDate, page: number}) {
      assert.equal(startDate, endDate);
      calls.push([startDate, number]);
      this.remainingRequests--;
      if (startDate === TODAY) return today(number);
      await onDay(startDate, number);
      return days(startDate, number);
    },
    async discover() {
      this.remainingRequests -= 2;
      onDiscover();
      return [];
    },
  };
}

async function control(store) {
  return store.readDocument(CONTROL);
}

test("16: shadow passes run after both publishes and before the lease release", async () => {
  const store = await measureStore();
  const seen = [];
  const source = feedSource({days: (_, number) => dayPage(number, 150), onDay: async () => {
    // Errors thrown here would only end the pass, so record and check afterwards.
    const [discover, manifest, lease] = await Promise.all([store.readDocument(DISCOVER_PATH),
      store.readDocument(BROWSE_MANIFEST_PATH), control(store)]);
    seen.push({discover: discover?.publishedAt, browse: manifest?.publishedAt, leaseHeld: lease.token !== null,
      released: lease.lastRun === NOON});
  }});
  const run = await runCatalogJob({store, source, now: NOON, publishBrowse: true, feedMeasure: true});
  assert.equal(run.discoverPage, "published");
  assert.equal(run.browseCatalog.status, "published");
  assert.deepEqual(seen, [1, 2].map(() => ({discover: NOON, browse: NOON, leaseHeld: true, released: false})));
  assert.equal((await control(store)).token, null);
});

test("16: a slow shadow pass stops for time; both pages still publish and the lease is released", async t => {
  const clock = fakeClock(t);
  const store = await measureStore({[YESTERDAY]: 500, "2026-12-01": 5, "2026-12-02": 6, [DAY_BEFORE]: 7});
  // Each of yesterday's pages takes 150 s; the job's deadline is 480 s.
  const source = feedSource({days: (_, number) => dayPage(number, 450), onDay: () => clock.advance(150000)});
  const run = await runCatalogJob({store, source, now: NOON, publishBrowse: true, feedMeasure: true});
  assert.equal(run.discoverPage, "published");
  assert.equal(run.browseCatalog.status, "published");
  assert.deepEqual(run.errors, []);
  // Pages 1-3 started with 42 s to spare; page 4 did not.
  assert.deepEqual(source.calls, [[TODAY, 1], [YESTERDAY, 1], [YESTERDAY, 2], [YESTERDAY, 3]]);
  assert.deepEqual(run.feedPasses, [{day: YESTERDAY, kind: "settle", pages: 3, consistent: false, confirmed: false,
    stopped: "no_time", totalResults: [450, 450], distinctIDs: 300, knownListed: null, maxObserved: 500,
    ageSeconds: null, date: null}]);
  const after = await control(store);
  assert.equal(after.token, null);
  assert.equal(after.leaseUntil, null);
  assert.equal(after.lastRun, NOON);
  // The stored 500 is kept over the pass's 450; today's 3 is added; the oldest day is dropped.
  assert.deepEqual(after.feedMeasure, {[TODAY]: 3, [YESTERDAY]: 500, [DAY_BEFORE]: 7, "2026-12-02": 6});
  // An unfinished settle is recorded as not confirmed.
  assert.deepEqual(after.feedMeasureSettled, {[YESTERDAY]: false});
  assert.equal(run.feedMeasure.maxObservedWritten, true);
  assert.equal(run.feedMeasure.observedDays, 2);
});

test("16: when the run's own work used the time, the shadow pass makes no request and the run still finishes", async t => {
  const clock = fakeClock(t);
  const store = await measureStore();
  const source = feedSource({days: () => assert.fail("no shadow request expected"), onDiscover: () => clock.advance(450000)});
  const run = await runCatalogJob({store, source, now: NOON, publishBrowse: true, feedMeasure: true});
  assert.equal(run.discoverPage, "published");
  assert.equal(run.browseCatalog.status, "published");
  assert.deepEqual(run.feedPasses, [{day: YESTERDAY, kind: "settle", pages: 0, consistent: false, confirmed: false,
    stopped: "no_time", totalResults: null, distinctIDs: 0, knownListed: 0, maxObserved: null, ageSeconds: null,
    date: null}]);
  assert.equal((await control(store)).token, null);
  assert.deepEqual((await control(store)).feedMeasure, {[TODAY]: 3});
});

test("16: maxObserved ignores invalid and self-contradicting pages and keeps the max of valid ones", async () => {
  const store = await measureStore({[DAY_BEFORE]: 9});
  const source = feedSource({days: (day, number) => day === YESTERDAY ?
    // Over the 40-page day limit: invalid, never recorded, and the pass stops.
    page(number, 41, 4100, [1]) :
    // The day before: one valid page of 7.
    page(number, 1, 7, idsFrom(1, 7))});
  const run = await runCatalogJob({store, source, now: EVENING, publishBrowse: true, feedMeasure: true});
  assert.deepEqual(run.feedPasses.map(({kind, day, pages, stopped, consistent, maxObserved}) =>
    ({kind, day, pages, stopped, consistent, maxObserved})), [
    {kind: "retry", day: YESTERDAY, pages: 1, stopped: "invalid_page", consistent: false, maxObserved: null},
    // The stored 9 is larger than this pass's 7.
    {kind: "reread", day: DAY_BEFORE, pages: 1, stopped: "complete", consistent: true, maxObserved: 9},
  ]);
  assert.deepEqual((await control(store)).feedMeasure, {[TODAY]: 3, [DAY_BEFORE]: 9});

  // A page that contradicts itself (3900 results on a single page of 2 rows)
  // is read, but its total never counts.
  const inflated = feedSource({days: () => page(1, 1, 3900, [1, 2])});
  const second = await runCatalogJob({store, source: inflated, now: TODAY + "T18:30:00.000Z", feedMeasure: true});
  assert.ok(second.feedPasses.every(pass => pass.maxObserved === null || pass.maxObserved === 9));
  assert.deepEqual((await control(store)).feedMeasure, {[TODAY]: 3, [DAY_BEFORE]: 9});
});

test("16: a failed maxObserved write is counted and fails neither the feed step, the publishes nor the release", async () => {
  const store = await measureStore();
  store.recordFeedMeasure = async () => { throw Object.assign(new Error("private database details"), {code: 10}); };
  const source = feedSource({days: (_, number) => page(number, 1, 2, [1, 2])});
  const run = await runCatalogJob({store, source, now: NOON, publishBrowse: true, feedMeasure: true});
  assert.deepEqual(run.errors, []);
  assert.equal(run.changePages, 1);
  assert.equal(run.discoverPage, "published");
  assert.equal(run.feedMeasure.maxObservedFailures, 1);
  assert.equal(run.feedMeasure.maxObservedWritten, false);
  assert.equal(run.feedPasses[0].consistent, true);
  const after = await control(store);
  assert.equal(after.feedMeasure, undefined);
  // The feed checkpoint still finished today's list.
  assert.equal(after.feedCurrent, true);
  assert.equal(after.token, null);
  assert.ok(!JSON.stringify(run).includes("private"));
});

test("16: a lease stolen during a shadow pass fences the measure record; the run fails at release as before", async () => {
  const store = await measureStore({[YESTERDAY]: 1});
  const outcomes = [];
  const record = store.recordFeedMeasure.bind(store);
  store.recordFeedMeasure = (...args) => record(...args).then(
    value => { outcomes.push("written"); return value; },
    error => { outcomes.push(error.message); throw error; });
  let stolen = false;
  const source = feedSource({days: (_, number) => dayPage(number, 150), onDay: async () => {
    if (stolen) return;
    stolen = true;
    const {token} = await control(store);
    await store.apply(token, [[CONTROL, {token: "another-worker"}]]);
  }});
  await assert.rejects(runCatalogJob({store, source, now: NOON, feedMeasure: true}), /Catalog worker lease lost/);
  assert.deepEqual(outcomes, ["Catalog worker lease lost"]);
  const after = await control(store);
  assert.deepEqual(after.feedMeasure, {[YESTERDAY]: 1});
  assert.equal(after.feedMeasureSettled, undefined);
  assert.equal(after.token, "another-worker");

  // The same fence, seen through the measurement report: one counted failure.
  const fresh = await measureStore({[YESTERDAY]: 1});
  const lease = await fresh.acquire(NOON);
  await fresh.apply(lease.token, [[CONTROL, {token: "another-worker"}]]);
  const ctx = {...lease, store: fresh, now: NOON, hasTime: () => true, source: feedSource({days: (_, n) => dayPage(n, 150)}),
    stats: {feedMeasure: measureReport(), feedPasses: []}, feedMeasure: createFeedMeasure(lease.control)};
  const read = async (source, cursor, observe) => {
    const data = await source.listChanges({startDate: cursor.day, endDate: cursor.day, page: cursor.page});
    observe(cursor.day, cursor.page, data);
    return {data, reason: null};
  };
  await finishFeedMeasure(ctx, read);
  assert.equal(ctx.stats.feedMeasure.maxObservedFailures, 1);
  assert.equal(ctx.stats.feedMeasure.maxObservedWritten, false);
  assert.deepEqual((await control(fresh)).feedMeasure, {[YESTERDAY]: 1});
});

test("16: a shadow pass that throws is counted; the next pass and the release still run", async () => {
  const store = await measureStore();
  const source = feedSource({days: (_, number) => page(number, 1, 1, [number])});
  // The first shadow page's header read throws outright.
  let metaReads = 0;
  Object.defineProperty(source, "lastChangeListMeta", {get() {
    metaReads++;
    if (metaReads === 1) throw new Error("private header failure");
    return {age: 30, date: "2026-12-05T18:00:00.000Z"};
  }});
  const run = await runCatalogJob({store, source, now: EVENING, feedMeasure: true});
  assert.equal(run.feedMeasure.passErrors, 1);
  assert.deepEqual(run.feedPasses.map(({kind, consistent, ageSeconds, date}) => ({kind, consistent, ageSeconds, date})),
    [{kind: "reread", consistent: true, ageSeconds: [30, 30], date: "2026-12-05T18:00:00.000Z"}]);
  assert.deepEqual(run.errors, []);
  assert.equal((await control(store)).token, null);
  assert.ok(!JSON.stringify(run).includes("private"));
});

test("shadow passes share one 25-page allowance per run and use only leftover requests", async () => {
  const store = await measureStore();
  const source = feedSource({days: (_, number) => dayPage(number, 2000)});
  const run = await runCatalogJob({store, source, now: EVENING, feedMeasure: true});
  assert.equal(SHADOW_MAX_PAGES, 25);
  assert.deepEqual(run.feedPasses.map(({kind, pages, stopped, consistent}) => ({kind, pages, stopped, consistent})), [
    {kind: "retry", pages: 20, stopped: "complete", consistent: true},
    {kind: "reread", pages: 5, stopped: "page_cap", consistent: false},
  ]);
  // Leftover requests only: with 3 left after the regular work, the pass stops at 3.
  const tight = feedSource({days: (_, number) => dayPage(number, 2000)});
  tight.remainingRequests = 6;
  const short = await runCatalogJob({store, source: tight, now: TODAY + "T18:30:00.000Z", feedMeasure: true});
  assert.equal(tight.remainingRequests, 0);
  assert.deepEqual(short.feedPasses.map(({pages, stopped}) => ({pages, stopped})),
    [{pages: 3, stopped: "no_requests"}, {pages: 0, stopped: "no_requests"}]);
});

// ---- The 18:00 retry runs only when the 12:00 settle didn't confirm ---------

test("a confirmed 12:00 settle is recorded; the 18:00 run then skips the retry and gives the re-read the pages", async () => {
  const store = await measureStore();
  const source = feedSource({days: (_, number) => dayPage(number, 2000)});
  const noon = await runCatalogJob({store, source, now: NOON, feedMeasure: true});
  assert.deepEqual(noon.feedPasses.map(({kind, consistent, confirmed, distinctIDs, maxObserved}) =>
    ({kind, consistent, confirmed, distinctIDs, maxObserved})),
  [{kind: "settle", consistent: true, confirmed: true, distinctIDs: 2000, maxObserved: 2000}]);
  assert.deepEqual((await control(store)).feedMeasureSettled, {[YESTERDAY]: true});
  source.calls.length = 0;
  const evening = await runCatalogJob({store, source, now: EVENING, feedMeasure: true});
  assert.deepEqual(evening.feedPasses, [
    {day: YESTERDAY, kind: "retry", pages: 0, consistent: null, confirmed: null, stopped: "not_needed",
      totalResults: null, distinctIDs: 0, knownListed: null, maxObserved: 2000, ageSeconds: null, date: null},
    {day: DAY_BEFORE, kind: "reread", pages: 20, consistent: true, confirmed: true, stopped: "complete",
      totalResults: [2000, 2000], distinctIDs: 2000, knownListed: 1, maxObserved: 2000, ageSeconds: null, date: null},
  ]);
  // No request for yesterday at 18:00.
  assert.ok(!source.calls.some(([day]) => day === YESTERDAY));
  // An 18:00 run never changes the 12:00 record.
  assert.deepEqual((await control(store)).feedMeasureSettled, {[YESTERDAY]: true});
});

test("an unconfirmed 12:00 settle (rule 3 fails) leads to an 18:00 retry", async () => {
  // A consistent settle whose distinct IDs fall short of the largest total
  // seen for the day (rule 3): the stored 2100 beats the pass's 2000.
  const store = await measureStore({[YESTERDAY]: 2100});
  const source = feedSource({days: (_, number) => dayPage(number, 2000)});
  const noon = await runCatalogJob({store, source, now: NOON, feedMeasure: true});
  assert.deepEqual(noon.feedPasses.map(({consistent, confirmed}) => ({consistent, confirmed})),
    [{consistent: true, confirmed: false}]);
  assert.deepEqual((await control(store)).feedMeasureSettled, {[YESTERDAY]: false});
  source.calls.length = 0;
  const evening = await runCatalogJob({store, source, now: EVENING, feedMeasure: true});
  assert.deepEqual(evening.feedPasses.map(({kind, pages, stopped}) => ({kind, pages, stopped})),
    [{kind: "retry", pages: 20, stopped: "complete"}, {kind: "reread", pages: 5, stopped: "page_cap"}]);
  assert.equal(source.calls.filter(([day]) => day === YESTERDAY).length, 20);
});

test("duplicate IDs fail rule 3: a consistent settle with fewer distinct IDs than its total is not confirmed", async () => {
  const store = await measureStore();
  const source = feedSource({days: (_, number) => ({...dayPage(number, 150), results:
    number === 1 ? idsFrom(1, 100).map(id => ({id})) : idsFrom(51, 50).map(id => ({id}))})});
  const noon = await runCatalogJob({store, source, now: NOON, feedMeasure: true});
  assert.deepEqual(noon.feedPasses.map(({consistent, confirmed, distinctIDs, maxObserved}) =>
    ({consistent, confirmed, distinctIDs, maxObserved})), [{consistent: true, confirmed: false, distinctIDs: 100,
    maxObserved: 150}]);
  assert.deepEqual((await control(store)).feedMeasureSettled, {[YESTERDAY]: false});
});

test("rejectedPages counts pages from the regular reader and the shadow passes alike", async () => {
  const store = await measureStore();
  // Today reads as a real empty day (1 page, 0 results): the regular reader
  // accepts it, the measure rejects it as zero_mismatch.
  const source = feedSource({
    today: number => page(number, 1, 0, []),
    days: (_, number) => number === 1 ?
      page(1, 2, 150, idsFrom(1, 50)) : // not full before the last page
      page(2, 2, 250, idsFrom(101, 50)), // 250 can't fit in 2 pages
  });
  const run = await runCatalogJob({store, source, now: NOON, publishBrowse: true, feedMeasure: true});
  assert.deepEqual(run.errors, []);
  assert.deepEqual(source.calls, [[TODAY, 1], [YESTERDAY, 1], [YESTERDAY, 2]]);
  assert.deepEqual(run.feedMeasure.rejectedPages,
    {malformed: 0, cap: 0, zero_mismatch: 1, over_total: 1, not_full: 1});
  assert.equal(run.feedMeasure.observedDays, 0);
  assert.equal(run.feedPasses[0].confirmed, false);
  // Nothing validated, but the settle outcome is still recorded.
  const after = await control(store);
  assert.deepEqual(after.feedMeasure, {});
  assert.deepEqual(after.feedMeasureSettled, {[YESTERDAY]: false});
  // The run log carries it as a plain object.
  assert.deepEqual(JSON.parse(JSON.stringify(run.feedMeasure)).rejectedPages, run.feedMeasure.rejectedPages);
});

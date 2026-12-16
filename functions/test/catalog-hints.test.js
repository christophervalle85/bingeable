"use strict";

// The change list as a hint (CATALOG_SHOW_EVIDENCE): finished days only, each
// page once, no gap and no replay. Offline: the real source adapter over a
// local callback and the in-memory store.

const assert = require("node:assert/strict");
const net = require("node:net");
const {after, test} = require("node:test");

let networkAttempts = 0;
const originalConnect = net.Socket.prototype.connect;
const originalFetch = globalThis.fetch;
function blockNetwork() {
  networkAttempts++;
  throw new Error("The offline change hint tests attempted a network request");
}
net.Socket.prototype.connect = blockNetwork;
globalThis.fetch = blockNetwork;
after(() => {
  net.Socket.prototype.connect = originalConnect;
  globalThis.fetch = originalFetch;
  assert.equal(networkAttempts, 0);
});

const {CONTROL, createMemoryCatalogStore, workPath, showPath, detailShowPath} = require("../catalog-store");
const {DAY, HOUR, plus, dayOf, page, emptyPage, idsFrom, tmdb, listRequests, tracked, seed} = require("./evidence-fixture.cjs");

const TODAY = "2026-12-10";
const YESTERDAY = "2026-12-09";
const at = (hour, minute = 1, day = TODAY) =>
  `${day}T${String(hour).padStart(2, "0")}:${String(minute).padStart(2, "0")}:00.000Z`;
// A full day of `pages` pages of 100 unknown IDs.
const fullDay = pages => (_day, number) => page(number, pages, pages * 100, idsFrom(900000 + number * 100, 100));
const control = store => store.readDocument(CONTROL);
const HINT_KEYS = ["requests", "pages", "days", "daysSkipped", "failedPages", "droppedRows", "totals"];

test("AC8: only finished days are read, yesterday from 06:00 UTC, and no page twice", async () => {
  const store = createMemoryCatalogStore();
  const world = tmdb({feed: fullDay(17)});
  const runs = [at(18, 1, YESTERDAY), at(0), at(5, 59), at(6), at(12), at(18), at(0, 1, "2026-12-11"), at(6, 1, "2026-12-11")];
  const seen = new Set();
  const perRun = [];
  for (const now of runs) {
    const report = await world.run(store, now);
    assert.deepEqual(report.errors, [], now);
    const requests = listRequests(world.take());
    perRun.push(requests.map(request => request.day + "#" + request.page));
    assert.ok(requests.length <= 12, now);
    assert.equal(report.hints.requests, requests.length, now);
    for (const {day, end, page: number} of requests) {
      assert.equal(end, day, "one day per request");
      assert.ok(day < now.slice(0, 10), now + " read " + day);
      // A day is readable only from 6 h after it ended.
      assert.ok(Date.parse(day) + DAY + 6 * HOUR <= Date.parse(now), now + " read " + day + " too early");
      const key = day + "#" + number;
      assert.ok(!seen.has(key), key + " requested twice");
      seen.add(key);
    }
    // The old reader's cursor is kept at its fresh value for a rollback.
    assert.deepEqual((await control(store)).feed, {day: now.slice(0, 10), page: 1, open: true}, now);
  }
  const span = (day, from, to) => idsFrom(from, to - from + 1).map(number => day + "#" + number);
  assert.deepEqual(perRun, [
    span("2026-12-08", 1, 12), // 12-09 18:01: the newest settled day, 12 pages a run
    span("2026-12-08", 13, 17), // 12-10 00:01: finishes it; 12-09 has not settled
    [], // 05:59
    span(YESTERDAY, 1, 12), // 06:01
    span(YESTERDAY, 13, 17), // 12:01
    [], // 18:01: the cursor rests on today
    [], // 12-11 00:01
    span(TODAY, 1, 12), // 12-11 06:01
  ]);
  assert.deepEqual((await control(store)).hintFeed, {day: TODAY, page: 13, tries: 0});
});

test("AC9: disagreeing totals, a null ID and a page past the end leave no gap, repair, error or replay", async () => {
  const observedAt = at(4);
  const store = createMemoryCatalogStore();
  await seed(store, at(5), tracked(7, observedAt));
  const pages = {
    1: page(1, 3, 250, idsFrom(900000, 100)),
    2: page(2, 3, 230, [7, ...idsFrom(900100, 99)]),
    // Says there is a fourth page, and lists a deleted item.
    3: {page: 3, total_pages: 4, total_results: 240, results: [{id: null}, {id: 900200}, {id: 900201}]},
    4: page(4, 3, 230, []),
  };
  const world = tmdb({feed: (day, number) => day === YESTERDAY ? pages[number] : emptyPage(number)});
  const report = await world.run(store, at(6));
  assert.deepEqual(listRequests(world.take()).map(request => [request.day, request.page]),
    [[YESTERDAY, 1], [YESTERDAY, 2], [YESTERDAY, 3], [YESTERDAY, 4]]);
  assert.deepEqual(report.errors, []);
  assert.equal(report.changeGaps, 0);
  assert.equal(report.recoveryQueued, 0);
  assert.equal(report.changeFeedDiagnostic, undefined);
  assert.deepEqual(report.hints, {requests: 4, pages: 4, days: 1, daysSkipped: 0, failedPages: 0, droppedRows: 1,
    totals: [{day: YESTERDAY, min: 230, max: 250, distinct: 3}]});
  const state = await control(store);
  assert.equal(state.lastChangeGap, undefined);
  assert.equal(state.repair, undefined);
  assert.equal(state.feedCurrent, undefined);
  assert.deepEqual(state.hintFeed, {day: TODAY, page: 1, tries: 0});
  // The listed show was hinted all the same.
  assert.deepEqual((await store.readWork(7)).window, {startDate: YESTERDAY, endDate: YESTERDAY});
  // The next run does not go back to the day.
  await world.run(store, at(12));
  assert.deepEqual(listRequests(world.take()), []);
});

test("AC10: a failed page keeps the cursor, a second failed run skips the day, and an old cursor jumps forward", async () => {
  for (const failure of [500, {page: 2, total_pages: 3, total_results: 250, results: "not rows"}, {page: 2}, null]) {
    const store = createMemoryCatalogStore();
    const world = tmdb({feed: (day, number) => day === YESTERDAY && number === 2 ? failure : fullDay(3)(day, number)});
    const first = await world.run(store, at(6));
    assert.deepEqual(listRequests(world.take()).map(request => request.page), [1, 2]);
    assert.deepEqual((await control(store)).hintFeed, {day: YESTERDAY, page: 2, tries: 1});
    assert.deepEqual([first.hints.failedPages, first.hints.daysSkipped, first.hints.pages], [1, 0, 1]);
    assert.deepEqual(first.errors, []);
    // The same page once more; then the day is given up and the run stops reading.
    const second = await world.run(store, at(12));
    assert.deepEqual(listRequests(world.take()).map(request => [request.day, request.page]), [[YESTERDAY, 2]]);
    assert.deepEqual((await control(store)).hintFeed, {day: TODAY, page: 1, tries: 0});
    assert.deepEqual([second.hints.failedPages, second.hints.daysSkipped, second.hints.days], [1, 1, 0]);
    assert.deepEqual(second.errors, ["Change list day skipped"]);
    const state = await control(store);
    assert.equal(state.lastChangeGap, undefined);
    assert.equal(state.repair, undefined);
  }
  // A page that recovers on the retry carries on from there.
  let fail = true;
  const store = createMemoryCatalogStore();
  const world = tmdb({feed: (day, number) => fail && number === 2 ? 503 : fullDay(3)(day, number)});
  await world.run(store, at(6));
  world.take();
  fail = false;
  const recovered = await world.run(store, at(12));
  assert.deepEqual(listRequests(world.take()).map(request => request.page), [2, 3]);
  assert.deepEqual([recovered.hints.daysSkipped, recovered.hints.days], [0, 1]);

  // A cursor more than three days back starts again three days back.
  const stale = createMemoryCatalogStore();
  await seed(stale, at(5), [[CONTROL, {hintFeed: {day: "2026-11-30", page: 5, tries: 1}}]]);
  const old = tmdb({feed: fullDay(2)});
  const jumped = await old.run(stale, at(6));
  assert.deepEqual(listRequests(old.take()).map(request => [request.day, request.page]),
    [["2026-12-07", 1], ["2026-12-07", 2], ["2026-12-08", 1], ["2026-12-08", 2], [YESTERDAY, 1], [YESTERDAY, 2]]);
  assert.equal(jumped.hints.daysSkipped, 7);
  assert.deepEqual((await control(stale)).hintFeed, {day: TODAY, page: 1, tries: 0});
});

test("AC19: a stored cursor this reader could not have written is reset to yesterday's first page", async () => {
  const bad = [undefined, null, "x", 7, [], {}, {day: 5, page: 1, tries: 0}, {day: "2026-13-45", page: 1, tries: 0},
    {day: "2026-02-30", page: 1, tries: 0}, {day: YESTERDAY + "T00:00:00Z", page: 1, tries: 0},
    {day: "2026-12-11", page: 1, tries: 0}, {day: "9999-12-31", page: 1, tries: 0},
    {day: "2026-12-08", page: 41, tries: 0}, {day: "2026-12-08", page: 0, tries: 0}, {day: "2026-12-08", page: 1.5, tries: 0},
    {day: "2026-12-08", page: "2", tries: 0}, {day: "2026-12-08", page: 1e9, tries: 0}, {day: "2026-12-08", page: 2, tries: 3},
    {day: "2026-12-08", page: 2, tries: -1}, {day: "2026-12-08", page: 2}];
  for (const hintFeed of bad) {
    const store = createMemoryCatalogStore();
    if (hintFeed !== undefined) await seed(store, at(5), [[CONTROL, {hintFeed}]]);
    const world = tmdb({feed: fullDay(1)});
    await world.run(store, at(6), {requestLimit: 5});
    assert.deepEqual(listRequests(world.take()).map(request => [request.day, request.page]), [[YESTERDAY, 1]],
      JSON.stringify(hintFeed));
  }
  // Valid cursors are used as they are; one resting on today reads nothing.
  for (const [hintFeed, expected] of [[{day: "2026-12-08", page: 40, tries: 2}, ["2026-12-08", 40]],
    [{day: "2026-12-07", page: 3, tries: 0}, ["2026-12-07", 3]], [{day: TODAY, page: 1, tries: 0}, null]]) {
    const store = createMemoryCatalogStore();
    await seed(store, at(5), [[CONTROL, {hintFeed}]]);
    const world = tmdb({feed: fullDay(40)});
    await world.run(store, at(6), {requestLimit: 5});
    assert.deepEqual(listRequests(world.take()).map(request => [request.day, request.page]), expected ? [expected] : [],
      JSON.stringify(hintFeed));
  }
});

test("AC19: a list that claims a billion pages costs 12 requests a run and its day closes at page 40", async () => {
  const store = createMemoryCatalogStore();
  await seed(store, at(5), [...tracked(7, at(4)), ...tracked(8, at(4))]);
  const world = tmdb({feed: (_day, number) => {
    // Page 3 has 600 rows: show 7 inside the first 499, show 8 beyond them.
    const ids = number === 3 ? [...idsFrom(900000, 498), 7, ...idsFrom(910000, 100), 8] : idsFrom(900000 + number * 100, 100);
    return page(number, 1e9, 1e11, ids);
  }});
  const runs = [at(6), at(12), at(18), at(0, 1, "2026-12-11")];
  const requested = [];
  for (const now of runs) {
    const report = await world.run(store, now);
    const requests = listRequests(world.take());
    assert.ok(requests.length <= 12, now);
    assert.deepEqual(report.errors, []);
    requested.push(...requests.map(request => [request.day, request.page]));
    // A total past the day limit is not a validated count.
    assert.deepEqual(report.hints.totals, []);
    if (now === runs[0]) assert.equal(report.hints.droppedRows, 101);
  }
  assert.deepEqual(requested, idsFrom(1, 40).map(number => [YESTERDAY, number]));
  // Closed at page 40; 12-10 is not settled at 12-11 00:01.
  assert.deepEqual((await control(store)).hintFeed, {day: TODAY, page: 1, tries: 0});
  assert.ok((await store.readWork(7)).window);
  assert.equal((await store.readWork(8)).window, undefined);
  // With little budget left the reader takes one page in five, and none with no budget.
  for (const [requestLimit, pages] of [[200, 12], [30, 6], [5, 1], [1, 1], [0, 0]]) {
    const fresh = createMemoryCatalogStore();
    const other = tmdb({feed: fullDay(40)});
    await other.run(fresh, at(6), {requestLimit});
    assert.equal(listRequests(other.take()).length, pages, String(requestLimit));
  }
});

test("AC19: a day ends at the first page with no usable ID, whatever page count it claims", async () => {
  for (const results of [[], [{id: null}, {id: "7"}, {id: -1}, {id: 1.5}, null, "x"]]) {
    const store = createMemoryCatalogStore();
    await seed(store, at(5), tracked(7, at(4)));
    // Page 2 of a claimed 30 has nothing usable; the pages after it would list show 7.
    const world = tmdb({feed: (day, number) => day !== YESTERDAY ? emptyPage(number) :
      number === 2 ? {page: 2, total_pages: 30, total_results: 3000, results} : page(number, 30, 3000, number === 1 ?
        idsFrom(900000, 100) : [7])});
    const report = await world.run(store, at(6));
    assert.deepEqual(listRequests(world.take()).map(request => [request.day, request.page]), [[YESTERDAY, 1], [YESTERDAY, 2]]);
    assert.deepEqual((await control(store)).hintFeed, {day: TODAY, page: 1, tries: 0});
    assert.deepEqual([report.hints.pages, report.hints.days, report.hints.failedPages, report.hints.droppedRows],
      [2, 1, 0, results.length]);
    assert.deepEqual(report.errors, []);
    assert.equal((await store.readWork(7)).window, undefined);
  }
});

test("AC11/AC23: a listing brings a check forward to max(now, refresh + 24 h), unless a settled check already covered the day", async () => {
  const now = at(6);
  const settledAt = plus(TODAY + "T00:00:00.000Z", 6 * HOUR); // 6 h after yesterday ended
  const recent = plus(now, -2 * HOUR);
  const old = plus(now, -3 * DAY);
  const overdue = plus(now, -HOUR);
  const store = createMemoryCatalogStore();
  await seed(store, at(5, 59), [
    ...tracked(1, recent), // refreshed 2 h ago
    ...tracked(2, old), // refreshed 3 days ago, next due in 4
    ...tracked(3, old, {work: {dueAt: overdue, refreshDueAt: overdue}}), // already due earlier than the hint
    ...tracked(4, old, {work: {lastCheck: {through: YESTERDAY, at: settledAt}}}), // checked after the day settled
    ...tracked(5, old, {work: {lastCheck: {through: YESTERDAY, at: plus(settledAt, -1)}}}), // checked 1 ms too early
    ...tracked(6, old, {work: {lastCheck: {through: "2026-12-08", at: now}}}), // checked, but not through this day
    ...tracked(8, old, {work: {lastCheck: {through: TODAY, at: "not a time"}}}),
    [workPath(9), {dueAt: plus(now, 5 * DAY)}], // admitted, never refreshed
  ]);
  const before = await store.readWork(4);
  // One list request and nothing else: the listing's own writes are what is left to see.
  const world = tmdb({feed: (_day, number) => page(number, 2, 110, [1, 2, 3, 4, 5, 6, 8, 9, 1, ...idsFrom(900000, 92)])});
  const report = await world.run(store, now, {requestLimit: 1});
  assert.deepEqual(listRequests(world.take()).map(request => [request.day, request.page]), [[YESTERDAY, 1]]);
  assert.equal(report.attempted, 0);
  const window = {startDate: YESTERDAY, endDate: YESTERDAY};
  const work = async id => { const {window, windowAt, dueAt} = await store.readWork(id); return {window, windowAt, dueAt}; };
  assert.deepEqual(await work(1), {window, windowAt: now, dueAt: plus(recent, DAY)});
  assert.deepEqual(await work(2), {window, windowAt: now, dueAt: now});
  assert.deepEqual(await work(3), {window, windowAt: now, dueAt: overdue});
  // Already covered: nothing written at all.
  assert.deepEqual(await store.readWork(4), before);
  assert.deepEqual(await work(5), {window, windowAt: now, dueAt: now});
  assert.deepEqual(await work(6), {window, windowAt: now, dueAt: now});
  assert.deepEqual(await work(8), {window, windowAt: now, dueAt: now});
  assert.deepEqual(await work(9), {window, windowAt: now, dueAt: now});
  // The age schedule is left alone: an irrelevant edit goes back to it.
  assert.equal((await store.readWork(2)).refreshDueAt, plus(old, 7 * DAY));
  assert.equal(report.changeSlotsUsed, 0);

  // The day's second page lists the same shows again: no write for any of them.
  const snapshot = await Promise.all([1, 2, 3, 4, 5, 6, 8, 9].map(id => store.readWork(id)));
  const again = plus(now, 6 * HOUR);
  const second = await world.run(store, again, {requestLimit: 1});
  assert.deepEqual(listRequests(world.take()).map(request => [request.day, request.page]), [[YESTERDAY, 2]]);
  assert.equal(second.attempted, 0);
  assert.deepEqual(await Promise.all([1, 2, 3, 4, 5, 6, 8, 9].map(id => store.readWork(id))), snapshot);
});

test("AC13: with the switch on the gap repair writes nothing and nothing is measured, even with feedMeasure", async () => {
  const observedAt = at(4);
  const gap = {from: "2026-12-08", through: TODAY, observedThrough: at(5)};
  const repair = {through: at(5), after: null};
  const store = createMemoryCatalogStore();
  await seed(store, at(5), [...tracked(1, observedAt), ...tracked(2, observedAt),
    [CONTROL, {lastChangeGap: gap, repair, feedCurrent: false}]]);
  const shows = await Promise.all([1, 2].map(id => store.readShow(id)));
  const works = await Promise.all([1, 2].map(id => store.readWork(id)));
  const world = tmdb({feed: fullDay(17)});
  // 12:01 and 18:01 are the slots the shadow passes ran in.
  for (const now of [at(12), at(18)]) {
    const report = await world.run(store, now, {feedMeasure: true, publishBrowse: true});
    assert.deepEqual(report.errors, [], now);
    assert.equal(Object.hasOwn(report, "feedMeasure"), false);
    assert.equal(Object.hasOwn(report, "feedPasses"), false);
    assert.equal(report.recoveryQueued, 0);
    assert.equal(report.changeGaps, 0);
    assert.ok(listRequests(world.take()).length <= 12, now);
    const state = await control(store);
    assert.deepEqual(state.repair, repair);
    assert.deepEqual(state.lastChangeGap, gap);
    assert.equal(state.feedCurrent, false);
    assert.equal(state.feedMeasure, undefined);
    assert.equal(state.feedMeasureSettled, undefined);
    // The repair scan would have forced both shows and withdrawn their summaries.
    assert.deepEqual(await Promise.all([1, 2].map(id => store.readShow(id))), shows);
    assert.deepEqual(await Promise.all([1, 2].map(id => store.readWork(id))), works);
    // AC17's log fields: no card is hidden for a list-wide reason.
    assert.equal(report.browseCatalog.captions.cutoff, 0);
    assert.equal(report.browseCatalog.captions.window, 0);
    assert.equal(report.browseCatalog.captions.shown, 2);
  }
  // The same store with the switch never turned on measures as before.
  const off = createMemoryCatalogStore();
  const measured = await tmdb({feed: fullDay(1)}).run(off, at(12), {showEvidence: false, feedMeasure: true});
  assert.ok(Object.hasOwn(measured, "feedMeasure") && Array.isArray(measured.feedPasses));
  assert.equal(Object.hasOwn(measured, "hints"), false);
  assert.equal(Object.hasOwn(measured, "evidence"), false);
});

test("AC25: the first run with the switch off records a gap through its start and removes the hint cursor", async () => {
  const observedAt = at(4);
  const store = createMemoryCatalogStore();
  await seed(store, at(5), tracked(1, observedAt));
  const world = tmdb({feed: fullDay(2)});
  await world.run(store, at(6), {publishBrowse: true});
  await world.run(store, at(12), {publishBrowse: true});
  world.take();
  const on = await control(store);
  assert.ok(on.hintFeed);
  assert.equal(on.lastChangeGap, undefined);
  assert.ok((await store.readDiscoverPage()) !== undefined);

  const rollbackAt = at(18);
  // One request each: the list page, and no budget left to refresh the show the repair scan queues.
  const rollback = await world.run(store, rollbackAt, {showEvidence: false, publishBrowse: true, requestLimit: 1});
  const requests = listRequests(world.take());
  // The old reader starts on today's first page.
  assert.deepEqual([requests[0].day, requests[0].page], [TODAY, 1]);
  const state = await control(store);
  assert.equal(state.hintFeed, null);
  assert.deepEqual(state.lastChangeGap, {from: TODAY, through: TODAY, observedThrough: rollbackAt});
  assert.equal(rollback.changeGaps, 1);
  assert.deepEqual(rollback.errors, ["Missing TV change coverage from " + TODAY + " through " + TODAY]);
  assert.equal(Object.hasOwn(rollback, "hints"), false);
  // The old fence no longer vouches for evidence from before the rollback.
  assert.equal(rollback.browseCatalog.captions.cutoff + rollback.browseCatalog.captions.pendingRefresh, 1);
  assert.equal(rollback.browseCatalog.captions.shown, 0);

  // The next run with it off finds no hint cursor and records nothing more.
  const next = await world.run(store, at(0, 1, "2026-12-11"), {showEvidence: false, requestLimit: 1});
  assert.equal(next.changeGaps, 0);
  assert.deepEqual(next.errors, []);
  assert.equal((await control(store)).lastChangeGap.observedThrough, rollbackAt);

  // Without a hint cursor, a run with the switch off records no gap when pages agree.
  const never = createMemoryCatalogStore();
  await seed(never, at(5), tracked(1, observedAt));
  const plain = await tmdb({feed: fullDay(2)}).run(never, at(18), {showEvidence: false});
  assert.equal(plain.changeGaps, 0);
  assert.deepEqual(plain.errors, []);
  const untouched = await control(never);
  assert.equal(untouched.lastChangeGap, undefined);
  assert.equal(Object.hasOwn(untouched, "hintFeed"), false);
});

test("AC22: a listing does not bring a failing show forward, but still marks it", async () => {
  const parked = plus(at(6), 6 * DAY);
  const store = createMemoryCatalogStore();
  await seed(store, at(5), [
    ...tracked(7, at(4), {work: {dueAt: parked, refreshDueAt: parked, failures: 3}}), // parked a week after a 404
    ...tracked(8, at(4), {work: {dueAt: plus(at(6), 3 * HOUR), refreshDueAt: plus(at(6), 3 * HOUR), failures: 1}}),
    ...tracked(9, plus(at(6), -3 * DAY), {work: {dueAt: parked, refreshDueAt: parked}}), // not failing
    // The schedule sweep is past these IDs this run.
    [CONTROL, {scheduleSweep: {after: "5000"}}]]);
  const world = tmdb({feed: (day, number) => day === YESTERDAY ? page(number, 1, 3, [7, 8, 9]) : emptyPage(number)});
  const report = await world.run(store, at(6), {requestLimit: 1});
  assert.deepEqual(report.errors, []);
  assert.equal(report.attempted, 0);
  const window = {startDate: YESTERDAY, endDate: YESTERDAY};
  for (const [id, dueAt, failures] of [[7, parked, 3], [8, plus(at(6), 3 * HOUR), 1], [9, at(6), 0]]) {
    const work = await store.readWork(id);
    assert.deepEqual([work.dueAt, work.failures, work.window, work.windowAt], [dueAt, failures, window, at(6)], String(id));
  }
  // The retry time itself was not touched either.
  assert.equal((await store.readWork(7)).refreshDueAt, parked);
});

test("AC19: a stored cursor on today always starts the day at its first page", async () => {
  for (const hintFeed of [{day: TODAY, page: 40, tries: 2}, {day: TODAY, page: 7, tries: 0}, {day: TODAY, page: 1, tries: 1}]) {
    const store = createMemoryCatalogStore();
    await seed(store, at(5), [[CONTROL, {hintFeed}]]);
    const world = tmdb({feed: fullDay(3)});
    // Today is not read, and the stored cursor is put right at once.
    await world.run(store, at(12));
    assert.deepEqual(listRequests(world.take()), [], JSON.stringify(hintFeed));
    assert.deepEqual((await control(store)).hintFeed, {day: TODAY, page: 1, tries: 0});
    // Once the day has settled it is read from page 1.
    await world.run(store, at(6, 1, "2026-12-11"));
    assert.deepEqual(listRequests(world.take()).map(request => [request.day, request.page]),
      [[TODAY, 1], [TODAY, 2], [TODAY, 3]], JSON.stringify(hintFeed));
  }
});

test("a storage failure while reading hints costs the run its hints only", async () => {
  const store = createMemoryCatalogStore();
  await seed(store, at(5), tracked(7, at(4)));
  const knownShows = store.knownShows.bind(store);
  let calls = 0;
  store.knownShows = async ids => {
    if (++calls === 2) throw new Error("storage is down: shows/7");
    return knownShows(ids);
  };
  const world = tmdb({feed: (_day, number) => page(number, 3, 300, number === 2 ? [7] : idsFrom(900000 + number * 100, 100))});
  const report = await world.run(store, at(6), {publishBrowse: true});
  assert.deepEqual(report.errors, ["Change hints unavailable"]);
  assert.ok(!JSON.stringify(report).includes("storage is down"));
  // Page 1 was accounted for; page 2 was not, so the cursor stays on it and no window was set.
  assert.deepEqual(listRequests(world.take()).map(request => request.page), [1, 2]);
  assert.deepEqual((await control(store)).hintFeed, {day: YESTERDAY, page: 2, tries: 0});
  assert.deepEqual([report.hints.requests, report.hints.pages, report.hints.failedPages], [2, 1, 0]);
  assert.equal((await store.readWork(7)).window, undefined);
  // The rest of the run went ahead.
  assert.deepEqual([report.discoverPage, report.browseCatalog.status], ["published", "published"]);
  // The next run asks for the same page again and finishes the day.
  await world.run(store, at(12));
  assert.deepEqual(listRequests(world.take()).map(request => request.page), [2, 3]);
  assert.deepEqual((await store.readWork(7)).window, {startDate: YESTERDAY, endDate: YESTERDAY});
});

test("AC25: a rollback run that cannot record its gap stops, and the next one records it", async () => {
  const store = createMemoryCatalogStore();
  await seed(store, at(5), tracked(7, at(4)));
  const world = tmdb({feed: fullDay(1)});
  await world.run(store, at(6));
  world.take();
  const cursor = (await control(store)).hintFeed;
  assert.deepEqual(cursor, {day: TODAY, page: 1, tries: 0});
  const apply = store.apply.bind(store);
  let refuse = true;
  store.apply = async (token, writes) => {
    if (refuse && writes.some(([path, fields]) => path === CONTROL && fields.hintFeed === null)) throw new Error("write refused");
    return apply(token, writes);
  };
  await assert.rejects(world.run(store, at(12), {showEvidence: false, requestLimit: 1}), /write refused/);
  // Nothing was read or published under the old fence, and the cursor is still there to be found.
  assert.deepEqual(world.take(), []);
  let state = await control(store);
  assert.deepEqual(state.hintFeed, cursor);
  assert.equal(state.lastChangeGap, undefined);
  refuse = false;
  const report = await world.run(store, at(18), {showEvidence: false, requestLimit: 1});
  state = await control(store);
  assert.equal(state.hintFeed, null);
  assert.equal(state.lastChangeGap.observedThrough, at(18));
  assert.equal(report.changeGaps, 1);
});

test("AC25: a rollback on a later UTC day records its gap through that run's start", async () => {
  const store = createMemoryCatalogStore();
  await seed(store, at(5), tracked(7, at(4)));
  const world = tmdb({feed: fullDay(1)});
  await world.run(store, at(18));
  world.take();
  assert.deepEqual((await control(store)).hintFeed, {day: TODAY, page: 1, tries: 0});
  // Two days later, the first run with the switch off.
  const later = at(12, 1, "2026-12-12");
  const report = await world.run(store, later, {showEvidence: false, requestLimit: 1});
  const state = await control(store);
  assert.equal(state.hintFeed, null);
  assert.deepEqual(state.lastChangeGap, {from: "2026-12-12", through: "2026-12-12", observedThrough: later});
  assert.equal(report.changeGaps, 1);
  assert.ok(report.errors.includes("Missing TV change coverage from 2026-12-12 through 2026-12-12"));
  // The old reader catches up from the day of the last run with the switch on, and the
  // show's caption is fenced until its next refresh.
  assert.deepEqual(listRequests(world.take()).map(request => [request.day, request.page]), [[TODAY, 1]]);
  assert.deepEqual(state.feed, {day: "2026-12-11", page: 1, open: false});
  assert.equal(state.feedCurrent, false);
  // The gap repair has already queued the show, so its caption is held back.
  assert.equal(report.recoveryQueued, 1);
  const {captionReason} = require("../discover-page");
  assert.equal(captionReason(await store.readShow(7), await store.readWork(7), state, later), "pendingRefresh");
});

test("AC27: the hint report holds fixed names and validated numbers, never TMDB text or IDs", async () => {
  const store = createMemoryCatalogStore();
  await seed(store, at(5), [...tracked(424242, at(4)), [CONTROL, {hintFeed: {day: "2026-12-05", page: 1, tries: 0}}]]);
  const totals = {"2026-12-07": [150, 160, 150], "2026-12-08": ["EVIL-TOTAL", -1, 4001, 1.5, 1e9], [YESTERDAY]: [0]};
  const world = tmdb({feed: (day, number) => {
    const values = totals[day];
    return {page: number, total_pages: values.length, total_results: values[number - 1], status_message: "EVIL-TEXT",
      results: [{id: 424242, name: "EVIL-NAME", status: "EVIL-STATUS"}, {id: "EVIL-ID"}, {id: 777001}]};
  }});
  const report = await world.run(store, at(6));
  assert.deepEqual(Object.keys(report.hints), HINT_KEYS);
  assert.deepEqual(report.hints.totals, [{day: "2026-12-07", min: 150, max: 160, distinct: 2},
    {day: YESTERDAY, min: 0, max: 0, distinct: 1}]);
  assert.ok(report.hints.totals.length <= 4);
  assert.equal(report.hints.droppedRows, 9);
  assert.equal(report.hints.daysSkipped, 2);
  const logged = JSON.stringify(report);
  for (const text of ["EVIL", "424242", "777001"]) assert.ok(!logged.includes(text), text);
  for (const [key, value] of Object.entries(report.hints)) {
    if (key !== "totals") assert.ok(Number.isSafeInteger(value) && value >= 0, key);
  }
  for (const entry of report.hints.totals) {
    assert.deepEqual(Object.keys(entry), ["day", "min", "max", "distinct"]);
    assert.match(entry.day, /^\d{4}-\d{2}-\d{2}$/);
  }
  assert.deepEqual(Object.keys(report.evidence), ["visibleSlotsUsed", "rescheduled", "failingAttempted"]);
});

test("AC28: a run that lost its lease moves no cursor and sets no window", async () => {
  const store = createMemoryCatalogStore();
  await seed(store, at(5), tracked(7, at(4)));
  const world = tmdb({feed: (_day, number) => page(number, 3, 300, [7, ...idsFrom(900000, 99)])});
  // Another worker takes the lease while the first page's shows are being looked up.
  const knownShows = store.knownShows.bind(store);
  let stolen = false;
  store.knownShows = async ids => {
    if (!stolen) {
      stolen = true;
      const {token} = await control(store);
      await store.apply(token, [[CONTROL, {token: "another-worker"}]]);
    }
    return knownShows(ids);
  };
  await assert.rejects(world.run(store, at(6), {publishBrowse: true}), /lease lost/);
  // The run stops there: the one list page, and no request after it.
  const requests = world.take();
  assert.equal(requests.length, 1);
  assert.deepEqual(listRequests(requests).map(request => request.page), [1]);
  const state = await control(store);
  // Only the run's opening write, made while it still held the lease.
  assert.deepEqual(state.hintFeed, {day: YESTERDAY, page: 1, tries: 0});
  assert.equal(state.token, "another-worker");
  assert.equal(Object.hasOwn(state, "scheduleSweep"), false);
  assert.equal(Object.hasOwn(state, "browseVisible"), false);
  assert.equal((await store.readWork(7)).window, undefined);
});

test("with the switch on the list still marks Show Detail changes but vouches for no day", async () => {
  const store = createMemoryCatalogStore();
  await seed(store, at(5), [[detailShowPath(7), {showID: 7}], [showPath(7), {showID: 7, name: "Show 7"}],
    [CONTROL, {detailCoverageFrom: "2026-12-01T00:00:00.000Z", detailCheckedThrough: "2026-12-09T00:00:00.000Z",
      detailCoverageDay: {day: "2026-12-08", ok: true, next: 18}}]]);
  const world = tmdb({feed: (_day, number) => page(number, 2, 101, number === 1 ? [7, ...idsFrom(900000, 99)] : [900100])});
  const report = await world.run(store, at(6), {detailChangeInvalidation: true});
  assert.deepEqual(report.detailChanges, {pagesChecked: 2, matched: 1, failures: 0});
  const state = await control(store);
  assert.equal(state.detailCoverageFrom, null);
  assert.equal(state.detailCheckedThrough, null);
  assert.deepEqual(state.detailCoverageDay, {day: YESTERDAY, ok: false, next: 3});
  assert.equal((await store.readDocument(detailShowPath(7))).changedAt, Date.parse(TODAY));
  // Without Show Detail invalidation the stale coverage is cleared all the same.
  const plain = createMemoryCatalogStore();
  await seed(plain, at(5), [[CONTROL, {detailCoverageFrom: "2026-12-01T00:00:00.000Z",
    detailCheckedThrough: "2026-12-09T00:00:00.000Z"}]]);
  await tmdb().run(plain, at(6));
  assert.equal((await control(plain)).detailCheckedThrough, null);
  assert.equal(dayOf(at(6), -1), YESTERDAY);
});

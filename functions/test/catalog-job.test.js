const assert = require("node:assert/strict");
const net = require("node:net");
const {after, test} = require("node:test");

// Each node:test file runs in its own process. Block real transport before
// loading the worker so a regression cannot send requests during these tests.
let networkAttempts = 0;
const originalConnect = net.Socket.prototype.connect;
const originalFetch = globalThis.fetch;
function blockNetwork() {
  networkAttempts++;
  throw new Error("The offline catalog worker attempted a network request");
}
net.Socket.prototype.connect = blockNetwork;
globalThis.fetch = blockNetwork;
after(() => {
  net.Socket.prototype.connect = originalConnect;
  globalThis.fetch = originalFetch;
  assert.equal(networkAttempts, 0);
});

const {runCatalogJob} = require("./catalog-job-fixture.cjs");
const {runHealth} = require("../run-health");
const {CONTROL, workPath, showPath: showPathOf, createMemoryCatalogStore} = require("../catalog-store");
const {createCatalogSource} = require("../catalog-source");
const pilot = require("../../bingeable/Data/Repositories/pilot-catalog.json");
const breakingBad = 1396;
const severance = 95396;

class RecordedSource {
  constructor(ids) {
    this.catalog = new Map(pilot.titles.map((title) => [title.show.id, structuredClone(title)]));
    this.discovered = ids;
    this.edits = new Map();
    this.calls = [];
    this.remainingRequests = 100;
  }

  record(type, id, season) {
    assert.ok(this.remainingRequests > 0, "source request budget exhausted");
    this.remainingRequests--;
    this.calls.push({type, id, season});
  }

  async discover() {
    this.record("discover");
    return this.discovered;
  }

  async listChanges({page}) {
    this.record("listChanges");
    return {page, total_pages: 1, results: [...this.edits.keys()].map((id) => ({id}))};
  }

  async changes(id) {
    this.record("changes", id);
    return this.edits.get(id);
  }

  async show(id) {
    this.record("show", id);
    return structuredClone(this.catalog.get(id).show);
  }

  async season(id, number) {
    this.record("season", id, number);
    const found = this.catalog.get(id).seasons.find((row) => row.season_number === number);
    assert.ok(found, `unrecorded season ${number} for show ${id}`);
    return structuredClone(found);
  }

  // The body of one batched `/tv/{id}?append_to_response=season/a,...` request,
  // built from the recorded per-season captures. Not a `seasons()` method: this
  // class stays a source without batch support.
  batchBody(id, numbers) {
    this.record("seasons", id, numbers);
    const body = structuredClone(this.catalog.get(id).show);
    // The pilot capture has no season ids. TMDB's own listing does, and an
    // appended season without a resolvable id is re-requested on its own.
    body.seasons = body.seasons.map(row => ({...row, id: id * 1000 + row.season_number}));
    for (const number of numbers) {
      const found = this.catalog.get(id).seasons.find((row) => row.season_number === number);
      assert.ok(found, `unrecorded season ${number} for show ${id}`);
      body["season/" + number] = structuredClone(found);
    }
    return body;
  }

  nextRun() {
    this.calls.length = 0;
    this.remainingRequests = 100;
  }
}

// A real fetch Response, so batched requests stream their body.
const fixtureResponse = (body, status = 200) => new Response(JSON.stringify(body), {status});
// The season numbers of a batched request, or null for any other request.
function appendedSeasons(url) {
  const append = url.searchParams.get("append_to_response");
  return append ? append.split(",").map(key => Number(/^season\/(\d+)$/.exec(key)[1])) : null;
}

const capturedAt = new Date(pilot.captured_at);
function hoursAfterCapture(hours) {
  return new Date(capturedAt.getTime() + hours * 60 * 60 * 1000);
}

// Every attempted title ends with exactly one outcome.
function assertOutcomes(run, label) {
  const {attempted, published, deferred, failed, unchanged, outOfBudget, parked} = run;
  assert.equal(published + deferred + failed + unchanged + outOfBudget + parked, attempted,
    (label ? label + ": " : "") + JSON.stringify({attempted, published, deferred, failed, unchanged, outOfBudget, parked}));
}

test("Firebase schedules a catalog run every 6 hours UTC", () => {
  const {syncCatalogScheduled} = require("../index");
  const trigger = syncCatalogScheduled.__endpoint.scheduleTrigger;
  assert.equal(trigger.schedule, "0 */6 * * *");
  assert.equal(trigger.timeZone, "Etc/UTC");
});

test("a project's runs per day decide which 6-hour slots do any work", () => {
  const {scheduledRunAllowed} = require("../catalog-job");
  const slot = hour => `2026-12-07T${String(hour).padStart(2, "0")}:00:00Z`;
  for (const [runsPerDay, hours] of [[4, [0, 6, 12, 18]], [2, [0, 12]], [1, [12]]]) {
    const ran = [0, 6, 12, 18].filter(hour => scheduledRunAllowed({runsPerDay, scheduleTime: slot(hour)}).run);
    assert.deepEqual(ran, hours, runsPerDay + " a day");
  }
  assert.deepEqual(scheduledRunAllowed({runsPerDay: 1, scheduleTime: slot(6)}), {run: false, slotHour: 6});
  // A missing or unsupported rate is a mistake in the settings, not a skip.
  for (const runsPerDay of [undefined, null, 0, 3, 8, "4"]) {
    assert.throws(() => scheduledRunAllowed({runsPerDay, scheduleTime: slot(12)}), /runsPerDay/, String(runsPerDay));
  }
  const daily = (scheduleTime, now) => scheduledRunAllowed({runsPerDay: 1, scheduleTime, now: new Date(now)}).run;
  // scheduleTime wins over the clock: a late start still belongs to its slot.
  assert.equal(daily(slot(6), slot(12)), false);
  assert.equal(daily(slot(12), "2026-12-07T13:59:00Z"), true);
  // Without a usable scheduleTime, the clock's 6-hour slot decides.
  for (const scheduleTime of [undefined, null, "", "not a time", 12]) {
    assert.equal(daily(scheduleTime, "2026-12-07T12:00:30Z"), true, String(scheduleTime));
    assert.equal(daily(scheduleTime, "2026-12-07T17:59:59Z"), true, String(scheduleTime));
    assert.equal(daily(scheduleTime, "2026-12-07T18:00:00Z"), false, String(scheduleTime));
    assert.equal(daily(scheduleTime, "2026-12-07T06:10:00Z"), false, String(scheduleTime));
  }
  assert.equal(daily(undefined, NaN), false, "no usable time never runs");
});

test("scheduled job publishes Breaking Bad — Full series and Severance — 2 full seasons", async (t) => {
  const records = new RecordedSource([breakingBad, severance]);
  const requests = [];
  // Exercise the production source adapter too. This callback serves only
  // local JSON and fails the test for an unrecorded URL.
  const source = createCatalogSource({apiKey: "offline-fixture", fetchImpl: async (url) => {
    const path = url.pathname;
    requests.push(path);
    let body;
    if (path === "/3/tv/changes") {
      body = await records.listChanges({page: Number(url.searchParams.get("page"))});
    } else if (["/3/trending/tv/week", "/3/tv/popular"].includes(path)) {
      body = {results: records.discovered.map((id) => ({id}))};
    } else {
      const route = /^\/3\/tv\/(\d+)(?:\/season\/(\d+))?$/.exec(path);
      assert.ok(route, `Unexpected catalog URL: ${path}`);
      const [, id, season] = route;
      const batch = appendedSeasons(url);
      if (batch) body = records.batchBody(Number(id), batch);
      else body = season ? await records.season(Number(id), Number(season)) : await records.show(Number(id));
    }
    return fixtureResponse(body);
  }});
  const store = createMemoryCatalogStore();
  const run = await runCatalogJob({store, source, now: capturedAt});
  assert.deepEqual(run.errors, []);
  assert.equal(run.changeFeedDiagnostic, undefined);
  assert.equal(run.published, 2);
  const page = await store.readDiscoverPage();
  assert.equal(run.discoverPage, "published");
  assert.deepEqual(page.cards.map(card => [card.showID, card.readiness.label]),
      [[breakingBad, "Full series"], [severance, "2 full seasons"]]);
  assert.equal(requests.filter(path => path === "/3/trending/tv/week").length, 1);
  assert.equal(requests.filter(path => path === "/3/tv/popular").length, 1);
  assert.equal(requests.length, records.calls.length + 2); // The two ranking requests are the only calls outside the recorded catalog.
  // One batch per show for its aired seasons (was one request per season).
  assert.equal(run.seasonBatchRequests, 2);
  assert.equal(run.seasonsFetched, 7);
  assert.equal(run.missingAppendedSeasons, 0);

  const ended = (await store.readShow(breakingBad)).readiness;
  const ongoing = (await store.readShow(severance)).readiness;

  assert.deepEqual(ended.fullSeasons, [1, 2, 3, 4, 5]);
  assert.equal(ended.fullSeasonCount, 5);
  assert.equal(ended.watchThroughSeason, 5);
  assert.equal(ended.lifecycle, "ended");
  assert.equal(ended.fullSeries, true);
  assert.equal(ended.label, "Full series");
  assert.equal(ended.expiresAt, null);
  assert.deepEqual(ongoing.fullSeasons, [1, 2]);
  assert.equal(ongoing.fullSeasonCount, null);
  assert.equal(ongoing.watchThroughSeason, 2);
  assert.equal(ongoing.lifecycle, "ongoing");
  assert.equal(ongoing.fullSeries, false);
  assert.equal(ongoing.label, "2 full seasons");
  assert.ok(Date.parse(ongoing.expiresAt) > capturedAt.getTime());
  t.diagnostic(`${pilot.captured_at} • Breaking Bad: ${ended.label} • Severance: ${ongoing.label} • 0 network calls`);
});

test("a year of elapsed time cannot invalidate a verified ended series", async () => {
  const source = new RecordedSource([breakingBad]);
  const store = createMemoryCatalogStore();
  await runCatalogJob({store, source, now: capturedAt});
  const initial = (await store.readShow(breakingBad)).readiness;
  source.nextRun();
  // It remains popular and continues to appear in discovery.
  await runCatalogJob({store, source, now: hoursAfterCapture(24 * 365)});
  assert.deepEqual((await store.readShow(breakingBad)).readiness, initial);
  assert.deepEqual(source.calls.filter((call) => call.id === breakingBad), []);
});

test("posters leave readiness alone and a relevant season change is rechecked", async () => {
  const source = new RecordedSource([breakingBad]);
  const store = createMemoryCatalogStore();
  await runCatalogJob({store, source, now: capturedAt});
  const original = (await store.readShow(breakingBad)).readiness;

  source.nextRun();
  source.edits.set(breakingBad, {relevant: false, changedAt: hoursAfterCapture(5).toISOString()});
  await runCatalogJob({store, source, now: hoursAfterCapture(6)});
  assert.deepEqual((await store.readShow(breakingBad)).readiness, original);
  assert.deepEqual(source.calls.filter((call) => call.id === breakingBad).map((call) => call.type), ["changes"]);

  source.nextRun();
  source.edits.set(breakingBad, {relevant: true, changedAt: hoursAfterCapture(11).toISOString()});
  const title = source.catalog.get(breakingBad);
  title.seasons.at(-1).episodes.at(-1).episode_type = "standard";
  await runCatalogJob({store, source, now: hoursAfterCapture(12)});
  const corrected = (await store.readShow(breakingBad)).readiness;
  assert.equal(corrected.fullSeries, false);
  assert.equal(corrected.label, "4 full seasons");
  assert.deepEqual(corrected.fullSeasons, [1, 2, 3, 4]);
});

test("an interrupted season inventory resumes without publishing a partial series", async () => {
  const source = new RecordedSource([breakingBad]);
  const store = createMemoryCatalogStore();
  source.remainingRequests = 5;
  await runCatalogJob({store, source, now: capturedAt});
  assert.ok(source.calls.length <= 5);
  const readSeasons = source.calls.filter((call) => call.type === "season").map((call) => call.season);
  assert.ok(readSeasons.length > 0 && readSeasons.length < 5);
  assert.notEqual((await store.readShow(breakingBad))?.readiness?.fullSeries, true);

  source.nextRun();
  await runCatalogJob({store, source, now: hoursAfterCapture(6)});
  const completed = (await store.readShow(breakingBad)).readiness;
  assert.equal(completed.fullSeries, true);
  assert.equal(completed.label, "Full series");
  assert.ok(source.calls.filter((call) => call.type === "season")
      .every((call) => !readSeasons.includes(call.season)));
});

test("a truncated explicitly queued refresh retains only independently verified seasons and recovers after a relevant edit", async () => {
  const source = new RecordedSource([severance]);
  const store = createMemoryCatalogStore();
  await runCatalogJob({store, source, now: capturedAt});
  const original = (await store.readShow(severance)).readiness;
  const {token} = await store.acquire(hoursAfterCapture(1).toISOString());
  const due = hoursAfterCapture(30).toISOString();
  await store.apply(token, [[workPath(severance), {dueAt: due, refreshDueAt: due, forceSeasonRefresh: true}],
    [CONTROL, {token: null, leaseUntil: null}]]);
  const episodes = source.catalog.get(severance).seasons[1].episodes;
  const last = episodes.pop();
  source.nextRun();
  const incomplete = await runCatalogJob({store, source, now: hoursAfterCapture(30)});
  assert.equal(incomplete.failed, 0);
  assert.equal(incomplete.published, 1);
  const partial = (await store.readShow(severance)).readinessV2;
  assert.deepEqual(partial.fullSeasons, [1]);
  assert.equal(partial.fullSeasonCount, null);

  episodes.push(last);
  source.nextRun();
  source.edits.set(severance, {relevant: true, changedAt: hoursAfterCapture(35).toISOString()});
  const retry = await runCatalogJob({store, source, now: hoursAfterCapture(36)});
  assert.equal(retry.published, 1);
  const restored = (await store.readShow(severance)).readiness;
  assert.equal(restored.label, "2 full seasons");
  assert.ok(Date.parse(restored.verifiedAt) > Date.parse(original.verifiedAt));
});

test("a relevant change followed by an episode from a different series cannot restore Full series", async () => {
  const source = new RecordedSource([breakingBad]);
  const store = createMemoryCatalogStore();
  await runCatalogJob({store, source, now: capturedAt});
  source.nextRun();
  source.edits.set(breakingBad, {relevant: true, changedAt: hoursAfterCapture(5).toISOString()});
  source.catalog.get(breakingBad).seasons.at(-1).episodes.at(-1).show_id = severance;
  const broken = await runCatalogJob({store, source, now: hoursAfterCapture(6)});
  assert.equal(broken.failed, 0);
  assert.equal(broken.published, 1);
  const updated = (await store.readShow(breakingBad)).readiness;
  assert.deepEqual(updated.fullSeasons, [1, 2, 3, 4]);
  assert.equal(updated.fullSeries, false);
  assert.equal(updated.fullSeasonCount, null);
});

test("the paginated change feed resumes across runs and catches an edit on a later page", async () => {
  const source = new RecordedSource([breakingBad]);
  const store = createMemoryCatalogStore();
  await runCatalogJob({store, source, now: capturedAt});
  const windows = [];
  source.listChanges = async (window) => {
    source.record("listChanges");
    windows.push(window);
    return {page: window.page, total_pages: 14, total_results: 14, results: [{id: window.page === 14 ? breakingBad : window.page}]};
  };
  source.edits.set(breakingBad, {relevant: true, changedAt: hoursAfterCapture(5).toISOString()});
  source.catalog.get(breakingBad).show.status = "Returning Series";
  source.nextRun();
  await runCatalogJob({store, source, now: hoursAfterCapture(6)});
  const firstPages = windows.length;
  assert.ok(firstPages > 0 && firstPages < 14);
  assert.equal((await store.readShow(breakingBad)).readiness.fullSeries, true);
  source.nextRun();
  await runCatalogJob({store, source, now: hoursAfterCapture(12)});
  assert.equal(windows[firstPages].page, windows[firstPages - 1].page + 1);
  assert.equal(windows[firstPages].startDate, windows[0].startDate);
  assert.equal(windows.at(-1).page, 14);
  assert.equal((await store.readShow(breakingBad)).readiness.lifecycle, "ongoing");
});

test("contradictory pages restart once, then checkpoint an open day and a precise coverage gap", async () => {
  const day = "2026-12-04";
  const calls = [];
  const source = createCatalogSource({apiKey: "offline-fixture", fetchImpl: async (url) => {
    const page = Number(url.searchParams.get("page"));
    let body = {results: []};
    if (url.pathname === "/3/tv/changes") {
      calls.push(page);
      body = page === 1 ?
        {page, total_pages: 3, total_results: 283, results: Array.from({length: 100}, (_, i) => ({id: i + 1}))} :
        {page, total_pages: 1, total_results: 8, results: []};
    }
    return new Response(JSON.stringify(body));
  }});
  const store = createMemoryCatalogStore();
  const run = await runCatalogJob({store, source, now: day + "T04:21:00Z"});
  assert.deepEqual(calls, [1, 2, 1, 2]);
  assert.deepEqual(run.errors, ["Missing TV change coverage from " + day + " through " + day]);
  assert.equal(run.changePages, 2);
  assert.equal(run.changeGaps, 1);
  assert.deepEqual(run.changeFeedDiagnostic, {
    reason: "page_out_of_range", day, requestedPage: 2, restarted: true, returnedPage: 2,
    previousTotalPages: 3, previousTotalResults: 283, totalPages: 1, totalResults: 8, itemCount: 0,
  });
  const next = await runCatalogJob({store, source, now: day + "T10:21:00Z"});
  assert.deepEqual(calls, [1, 2, 1, 2, 1, 2, 1, 2]);
  assert.deepEqual(next.changeFeedDiagnostic, run.changeFeedDiagnostic);
  const {control} = await store.acquire(day + "T16:21:00Z");
  assert.deepEqual(control.feed, {day, page: 1, open: true});
  assert.deepEqual(control.lastChangeGap, {from: day, through: day, observedThrough: day + "T10:21:00.000Z"});
});

test("the feed report distinguishes upstream HTTP 416, transport and malformed data without logging raw input", async () => {
  const secret = "sensitive-fixture-marker";
  const day = "2026-12-04";
  const noPage = {day, requestedPage: 1, restarted: false, returnedPage: null, previousTotalPages: null,
    totalPages: null, totalResults: null, itemCount: null};
  const failures = [
    [async () => ({ok: false, status: 416}), {...noPage, reason: "http_error", httpStatus: 416}],
    [async (url) => { throw new TypeError("fetch failed for " + url); }, {...noPage, reason: "request_failed"}],
    [async () => new Response("{" + secret), {...noPage, reason: "invalid_json"}],
    [async () => new Response(JSON.stringify({page: secret, total_pages: secret, total_results: secret,
      results: [{id: secret}]})), {...noPage, reason: "invalid_page", itemCount: 1}],
  ];
  for (const [fail, expected] of failures) {
    const source = createCatalogSource({apiKey: secret, fetchImpl: async url =>
      url.pathname === "/3/tv/changes" ? fail(url) : {ok: true, json: () => ({results: []})}});
    const run = await runCatalogJob({store: createMemoryCatalogStore(), source, now: day});
    const isTransient = expected.reason === "request_failed";
    assert.deepEqual(run.errors, [isTransient ? "Change feed unavailable" :
      "Missing TV change coverage from " + day + " through " + day]);
    assert.deepEqual(run.changeFeedDiagnostic, {...expected, restarted: !isTransient});
    assert.ok(!JSON.stringify(run).includes(secret));
  }
});

test("a feed storage failure identifies the operation and does not advance the page", async () => {
  const day = "2026-12-04";
  for (const reason of ["storage_read_failed", "checkpoint_failed"]) {
    const store = createMemoryCatalogStore();
    const apply = store.apply.bind(store);
    function failed() { throw Object.assign(new Error("private database details"), {status: 503}); }
    if (reason === "storage_read_failed") store.knownShows = failed;
    else store.apply = (token, writes) => writes.some(([, fields]) => fields.feed) ? failed() : apply(token, writes);
    const run = await runCatalogJob({store, source: new RecordedSource([]), now: day});
    assert.deepEqual(run.errors, ["Change feed unavailable"]);
    assert.equal(run.changePages, 0);
    assert.deepEqual(run.changeFeedDiagnostic, {reason, day, requestedPage: 1, returnedPage: 1,
      previousTotalPages: null, totalPages: 1, totalResults: null, itemCount: 0, restarted: false});
    const {control} = await store.acquire(day + "T06:00:00Z");
    assert.equal(control.feed, undefined);
  }
});

test("an unreadable advertised page fences omitted titles even if its replay is smaller and consistent", async () => {
  for (const reason of ["http_error", "invalid_json", "invalid_page"]) {
    const source = new RecordedSource([breakingBad]);
    const store = createMemoryCatalogStore();
    await runCatalogJob({store, source, now: capturedAt});
    source.nextRun();
    source.discovered = [];
    source.catalog.get(breakingBad).seasons.at(-1).episodes.at(-1).episode_type = "standard";
    source.edits.set(breakingBad, {relevant: false, changedAt: null});
    const pages = [];
    source.listChanges = async ({page}) => {
      source.record("listChanges");
      pages.push(page);
      if (pages.length === 1) return {page, total_pages: 2, total_results: 2, results: [{id: 1}]};
      if (page === 1) return {page, total_pages: 1, total_results: 1, results: [{id: 1}]};
      if (reason === "http_error") throw Object.assign(new Error("private response"), {status: 416});
      if (reason === "invalid_json") throw new SyntaxError("private payload");
      return {page, total_pages: 2, total_results: 2, results: [null, {id: breakingBad}]};
    };
    const run = await runCatalogJob({store, source, now: hoursAfterCapture(4)});
    assert.deepEqual(pages, [1, 2, 1]);
    assert.equal(run.changeGaps, 1);
    assert.equal(run.changeFeedDiagnostic.reason, reason);
    assert.equal(run.changeFeedDiagnostic.previousTotalResults, 2);
    assert.equal((await store.readShow(breakingBad)).readiness.fullSeries, false);
    // The valid ID on the rejected page was queued. It was absent from the replay.
    assert.equal(source.calls.some(call => call.type === "changes"), reason === "invalid_page");
  }
});

test("ordinary legacy continuations lacking recorded totals replay without inventing a coverage gap", async () => {
  const store = createMemoryCatalogStore();
  const {token} = await store.acquire(capturedAt.toISOString());
  const day = capturedAt.toISOString().slice(0, 10);
  await store.apply(token, [[CONTROL, {feed: {day, page: 2, open: true}, token: null, leaseUntil: null}]]);
  const source = new RecordedSource([]);
  const pages = [];
  source.listChanges = async ({page}) => {
    source.record("listChanges");
    pages.push(page);
    return {page, total_pages: 2, total_results: 2, results: [{id: page}]};
  };
  const run = await runCatalogJob({store, source, now: hoursAfterCapture(1)});
  assert.deepEqual(pages, [2, 1, 2]);
  assert.deepEqual(run.errors, []);
  assert.equal(run.changeGaps, 0);
});

test("a new series header with pre-gap season parts cannot exempt a title from repair", async () => {
  const store = createMemoryCatalogStore();
  const source = new RecordedSource([breakingBad]);
  await runCatalogJob({store, source, now: capturedAt});
  const work = await store.readWork(breakingBad);
  const {token} = await store.acquire(hoursAfterCapture(1).toISOString());
  const cutoff = hoursAfterCapture(2).toISOString();
  const day = cutoff.slice(0, 10);
  await store.apply(token, [
    [workPath(breakingBad), {active: {...work.active, observedAt: hoursAfterCapture(3).toISOString()}}],
    [CONTROL, {repair: {through: cutoff, after: null}, lastChangeGap: {from: day, through: day, observedThrough: cutoff},
      token: null, leaseUntil: null}],
  ]);
  source.nextRun();
  source.catalog.get(breakingBad).seasons.at(-1).episodes.at(-1).episode_type = "standard";
  const run = await runCatalogJob({store, source, now: hoursAfterCapture(4)});
  assert.equal(run.recoveryQueued, 1);
  assert.deepEqual(source.calls.filter(call => call.type === "season").map(call => call.season), [1, 2, 3, 4, 5]);
  assert.deepEqual((await store.readShow(breakingBad)).readiness.fullSeasons, [1, 2, 3, 4]);
});

async function assertChangeDuringStaging(changedAt) {
  const source = new RecordedSource([breakingBad]);
  const store = createMemoryCatalogStore();
  await runCatalogJob({store, source, now: capturedAt});
  const firstGap = hoursAfterCapture(1).toISOString();
  const day = firstGap.slice(0, 10);
  const {token} = await store.acquire(firstGap);
  await store.apply(token, [[CONTROL, {repair: {through: firstGap, after: null},
    lastChangeGap: {from: day, through: day, observedThrough: firstGap}, token: null, leaseUntil: null}]]);
  source.nextRun();
  source.remainingRequests = 5;
  await runCatalogJob({store, source, now: hoursAfterCapture(2)});
  const fetched = source.calls.filter(call => call.type === "season").map(call => call.season);
  assert.ok(fetched.length && fetched.length < 5);

  source.nextRun();
  source.edits.set(breakingBad, {relevant: true, changedAt});
  source.catalog.get(breakingBad).seasons[0].episodes.at(-1).episode_type = "standard";
  await runCatalogJob({store, source, now: hoursAfterCapture(3)});
  assert.ok(!source.calls.some(call => call.type === "season" && fetched.includes(call.season)));
  assert.equal((await store.readShow(breakingBad)).readiness.label, null);
  assert.equal((await store.readWork(breakingBad)).dueAt, hoursAfterCapture(3).toISOString());

  source.nextRun();
  source.edits.clear();
  await runCatalogJob({store, source, now: hoursAfterCapture(4)});
  assert.deepEqual((await store.readShow(breakingBad)).readiness.fullSeasons, [2, 3, 4, 5]);
}
test("an undated edit during a long repair keeps its staged seasons and rechecks the title", async () => {
  await assertChangeDuringStaging(null);
});

test("a first-seen edit stamped at the time of an earlier season fetch still requires a fresh generation", async () => {
  await assertChangeDuringStaging(hoursAfterCapture(2).toISOString());
});

test("a future change timestamp cannot suppress the next real edit, including with an old poisoned watermark", async () => {
  for (const storedByOldWorker of [false, true]) {
    const store = createMemoryCatalogStore();
    const source = new RecordedSource([breakingBad]);
    await runCatalogJob({store, source, now: capturedAt});
    const future = hoursAfterCapture(48).toISOString();
    const real = hoursAfterCapture(5).toISOString();
    if (storedByOldWorker) {
      const {token} = await store.acquire(hoursAfterCapture(1).toISOString());
      await store.apply(token, [[workPath(breakingBad), {lastChangeAt: future}], [CONTROL, {token: null, leaseUntil: null}]]);
    } else {
      source.nextRun();
      source.edits.set(breakingBad, {relevant: true, changedAt: future});
      await runCatalogJob({store, source, now: hoursAfterCapture(2)});
      assert.ok(!(await store.readWork(breakingBad)).lastChangeAt);
    }
    source.nextRun();
    source.edits.set(breakingBad, {relevant: true, changedAt: real});
    source.catalog.get(breakingBad).seasons[0].episodes.at(-1).episode_type = "standard";
    await runCatalogJob({store, source, now: hoursAfterCapture(6)});
    assert.equal((await store.readWork(breakingBad)).lastChangeAt, real);
    assert.deepEqual((await store.readShow(breakingBad)).readiness.fullSeasons, [2, 3, 4, 5]);
  }
});

test("an unverifiable legacy change watermark is replaced once after downtime", async () => {
  for (const oldHours of [1, 48]) {
    const source = new RecordedSource([breakingBad]);
    const store = createMemoryCatalogStore();
    await runCatalogJob({store, source, now: capturedAt});
    const {token} = await store.acquire(hoursAfterCapture(1).toISOString());
    await store.apply(token, [[workPath(breakingBad), {lastChangeAt: hoursAfterCapture(oldHours).toISOString()}],
      [CONTROL, {token: null, leaseUntil: null}]]);
    source.nextRun();
    const real = hoursAfterCapture(oldHours === 48 ? 5 : 1).toISOString();
    source.edits.set(breakingBad, {relevant: true, changedAt: real});
    source.catalog.get(breakingBad).seasons[0].episodes.at(-1).episode_type = "standard";
    const resumed = hoursAfterCapture(54);
    await runCatalogJob({store, source, now: resumed});
    assert.ok(source.calls.some(call => call.type === "season"));
    const work = await store.readWork(breakingBad);
    assert.equal(work.lastChangeAt, real);
    assert.equal(work.lastChangeObservedAt, resumed.toISOString());
    assert.deepEqual((await store.readShow(breakingBad)).readiness.fullSeasons, [2, 3, 4, 5]);

    source.nextRun();
    await runCatalogJob({store, source, now: hoursAfterCapture(55)});
    assert.ok(source.calls.some(call => call.type === "changes"));
    assert.ok(!source.calls.some(call => call.type === "season"));
  }
});

test("a stalled invocation cannot overwrite a newer completed refresh", {timeout: 5000}, async () => {
  const first = new RecordedSource([breakingBad]);
  const second = new RecordedSource([breakingBad]);
  second.catalog.get(breakingBad).show.status = "Returning Series";
  const store = createMemoryCatalogStore();
  const paused = Promise.withResolvers();
  const resume = Promise.withResolvers();
  const show = first.show.bind(first);
  first.show = async (id) => {
    paused.resolve();
    await resume.promise;
    return show(id);
  };
  const oldRun = runCatalogJob({store, source: first, now: capturedAt}).catch((error) => error);
  await paused.promise;
  try {
    await runCatalogJob({store, source: second, now: hoursAfterCapture(6)});
    const newer = (await store.readShow(breakingBad)).readiness;
    assert.equal(newer.lifecycle, "ongoing");
    assert.equal(newer.fullSeries, false);
    resume.resolve();
    const outcome = await oldRun;
    if (outcome instanceof Error) assert.match(outcome.message, /lease/i);
    assert.deepEqual((await store.readShow(breakingBad)).readiness, newer);
  } finally {
    resume.resolve();
    await oldRun;
  }
});

test("a lost historical change window resumes live coverage and rechecks the catalog in bounded batches", async () => {
  const arcane = 94605;
  const source = new RecordedSource([breakingBad, arcane]);
  const store = createMemoryCatalogStore();
  await runCatalogJob({store, source, now: capturedAt});
  assert.equal((await store.readShow(breakingBad)).readiness.fullSeries, true);
  assert.equal((await store.readShow(arcane)).readiness.fullSeries, true);

  // During an outage a show changes and drops out of discovery. The current
  // feed alone cannot recover it once the older date is unavailable.
  source.discovered = [];
  source.catalog.get(breakingBad).show.status = "Returning Series";
  const outageDay = hoursAfterCapture(24 * 30).toISOString().slice(0, 10);
  const windows = [];
  source.listChanges = async ({startDate, page}) => {
    source.record("listChanges");
    windows.push(startDate);
    if (startDate < outageDay) throw Object.assign(new Error("History unavailable"), {status: 410});
    return {page, total_pages: 1, results: []};
  };
  let queued = 0;
  for (let tick = 0; tick < 4; tick++) {
    source.nextRun();
    const result = await runCatalogJob({store, source, now: hoursAfterCapture(24 * 30 + tick * 6), titleLimit: 1});
    assert.equal(result.changeGaps, tick === 0 ? 1 : 0);
    queued += result.recoveryQueued;
    assert.ok(result.attempted <= 1);
  }
  assert.equal(queued, 2);
  assert.ok(windows.some((day) => day < outageDay));
  assert.ok(windows.includes(outageDay));
  const updated = (await store.readShow(breakingBad)).readiness;
  assert.equal(updated.lifecycle, "ongoing");
  assert.equal(updated.fullSeries, false);
  const ended = (await store.readShow(arcane)).readiness;
  assert.equal(ended.fullSeries, true);
  assert.ok(Date.parse(ended.verifiedAt) > capturedAt.getTime());
});

test("authentication and temporary failures retry the same historical change window", async () => {
  for (const status of [401, 503]) {
    const source = new RecordedSource([breakingBad]);
    const store = createMemoryCatalogStore();
    await runCatalogJob({store, source, now: capturedAt});
    const original = (await store.readShow(breakingBad)).readiness;
    const windows = [];
    source.listChanges = async ({startDate, page}) => {
      source.record("listChanges");
      windows.push({startDate, page});
      throw Object.assign(new Error("Change feed unavailable"), {status});
    };
    for (const hours of [24 * 30, 24 * 30 + 6]) {
      source.nextRun();
      const result = await runCatalogJob({store, source, now: hoursAfterCapture(hours)});
      assert.equal(result.changeGaps, 0);
      assert.equal(result.recoveryQueued, 0);
      assert.deepEqual(source.calls.filter((item) => item.id === breakingBad), []);
    }
    const firstDay = pilot.captured_at.slice(0, 10);
    assert.deepEqual(windows, [{startDate: firstDay, page: 1}, {startDate: firstDay, page: 1}]);
    assert.deepEqual((await store.readShow(breakingBad)).readiness, original);
  }
});

test("a malformed regular season header cannot be dropped to manufacture a complete series", async () => {
  const source = new RecordedSource([breakingBad]);
  const store = createMemoryCatalogStore();
  source.catalog.get(breakingBad).show.seasons.push({season_number: -1, episode_count: 1});
  const result = await runCatalogJob({store, source, now: capturedAt});
  assert.equal(result.failed, 1);
  assert.equal(result.published, 0);
  assert.notEqual((await store.readShow(breakingBad))?.readiness?.fullSeries, true);
});

test("a relevant change also invalidates a previously known zero season count", async () => {
  const source = new RecordedSource([severance]);
  const store = createMemoryCatalogStore();
  const title = source.catalog.get(severance);
  title.show.seasons = title.show.seasons.slice(0, 1);
  title.show.number_of_seasons = 1;
  title.show.number_of_episodes = title.show.seasons[0].episode_count;
  title.seasons = title.seasons.slice(0, 1);
  title.seasons[0].episodes.at(-1).air_date = "2026-12-05";
  await runCatalogJob({store, source, now: capturedAt});
  const previous = (await store.readShow(severance)).readiness;
  assert.equal(previous.fullSeasonCount, 0);

  source.nextRun();
  source.edits.set(severance, {relevant: true, changedAt: hoursAfterCapture(5).toISOString()});
  source.show = async () => { throw Object.assign(new Error("Unavailable"), {status: 503}); };
  const run = await runCatalogJob({store, source, now: hoursAfterCapture(6)});
  assert.equal(run.failed, 1);
  assert.equal(run.published, 0);
  const invalidated = (await store.readShow(severance)).readiness;
  assert.equal(invalidated.fullSeasonCount, null);
  assert.equal(invalidated.verifiedAt, previous.verifiedAt);
});

test("an unavailable individual history range refreshes the series while temporary errors retry", async () => {
  for (const status of [410, 422, 401, 503]) {
    const source = new RecordedSource([breakingBad]);
    const store = createMemoryCatalogStore();
    await runCatalogJob({store, source, now: capturedAt});
    const oldDay = pilot.captured_at.slice(0, 10);
    source.catalog.get(breakingBad).show.status = "Returning Series";
    source.listChanges = async ({startDate, page}) => {
      source.record("listChanges");
      return {page, total_pages: 1, results: startDate === oldDay ? [{id: breakingBad}] : []};
    };
    const windows = [];
    source.changes = async (id, window) => {
      source.record("changes", id);
      windows.push(window);
      throw Object.assign(new Error("Unavailable series history"), {status});
    };
    source.nextRun();
    const first = await runCatalogJob({store, source, now: hoursAfterCapture(24)});
    assert.equal(first.changeGaps, 0); // The global feed was fully readable.
    assert.equal(windows.length, 1);
    const permanent = [410, 422].includes(status);
    if (permanent) {
      assert.equal(first.published, 1);
      assert.equal((await store.readShow(breakingBad)).readiness.lifecycle, "ongoing");
    } else {
      assert.equal(first.published, 0);
      assert.ok(!source.calls.some((call) => call.type === "show"));
      source.changes = async (id, window) => {
        windows.push(window);
        return {relevant: true, changedAt: hoursAfterCapture(20).toISOString()};
      };
    }
    source.nextRun();
    await runCatalogJob({store, source, now: hoursAfterCapture(30)});
    assert.equal(windows.length, permanent ? 1 : 2);
    if (!permanent) assert.deepEqual(windows[1], windows[0]);
    assert.equal((await store.readShow(breakingBad)).readiness.lifecycle, "ongoing");
  }
});

test("a gap restarts unpublished staging so pre-gap episodes cannot verify a series", async () => {
  const source = new RecordedSource([breakingBad]);
  const store = createMemoryCatalogStore();
  source.remainingRequests = 5;
  await runCatalogJob({store, source, now: capturedAt});
  assert.ok(source.calls.some((call) => call.season === 1));
  assert.equal(await store.readShow(breakingBad), undefined);

  const latest = source.catalog.get(breakingBad);
  latest.show.status = "Returning Series";
  latest.seasons[0].episodes.at(-1).episode_type = "standard";
  const oldDay = pilot.captured_at.slice(0, 10);
  source.listChanges = async ({startDate, page}) => {
    source.record("listChanges");
    if (startDate === oldDay) throw Object.assign(new Error("Unavailable page"), {status: 410});
    return {page, total_pages: 1, results: []};
  };
  source.nextRun();
  const result = await runCatalogJob({store, source, now: hoursAfterCapture(24)});
  assert.equal(result.changeGaps, 1);
  assert.ok(source.calls.some((call) => call.type === "show"));
  assert.ok(source.calls.some((call) => call.season === 1));
  const current = (await store.readShow(breakingBad)).readiness;
  assert.equal(current.lifecycle, "ongoing");
  assert.deepEqual(current.fullSeasons, [2, 3, 4, 5]);
  assert.equal(current.fullSeries, false);
});

// Shared catalog size limit (genre-discovery-intake phases 1 and 1b).
// The ranking source spends its whole budget on the ranking, so no title is
// refreshed and every assertion is about admission and publishing alone.
const {DISCOVER_PATH} = require("../discover-page");
const {BROWSE_MANIFEST_PATH} = require("../discover-browse");

const LIMIT_TIME = "2026-12-05T12:00:00.000Z";
const LATER = "2099-01-01T00:00:00.000Z";
const range = (start, count) => Array.from({length: count}, (_, i) => start + i);
const rankedShow = id => ({showID: id, name: "Ranked " + id, overview: "From the ranking", posterPath: "/r" + id + ".jpg",
  voteAverage: 7, voteCount: 100});

class RankingSource {
  constructor(ids) {
    this.ids = ids;
    this.calls = [];
    this.remainingRequests = 100;
  }
  async listChanges({page}) {
    this.calls.push("listChanges");
    return {page, total_pages: 1, results: []};
  }
  async discoverRanking() {
    this.calls.push("discoverRanking");
    this.remainingRequests = 0;
    return {ids: this.ids, complete: true, metadata: this.ids.map(rankedShow)};
  }
  async show(id) { throw new Error("No show request expected for " + id); }
  async season(id) { throw new Error("No season request expected for " + id); }
}

// Writes fixture documents under a short-lived lease, then releases it
// without recording a run.
async function seedCatalog(store, writes, at = "2026-12-01T00:00:00.000Z") {
  const lease = await store.acquire(at);
  await store.apply(lease.token, writes);
  await store.apply(lease.token, [[CONTROL, {token: null, leaseUntil: null}]]);
}
const parkedWork = ids => ids.map(id => [workPath(id), {dueAt: LATER}]);

test("ranking at 948 of 950 queues exactly 2 of 5 unknown titles and still lists all 5 on Discover", async () => {
  const store = createMemoryCatalogStore();
  await seedCatalog(store, [...parkedWork(range(1, 948)), [CONTROL, {scanDone: true}]]);
  const ranked = range(2001, 5);
  const run = await runCatalogJob({store, source: new RankingSource(ranked), now: LIMIT_TIME, admissionThreshold: 950});
  assert.deepEqual(run.admissions, {admitted: 2, refused: 3, skippedReason: null, workCount: 948, showCount: 0});
  const queued = [];
  for (const id of ranked) {
    const work = await store.readWork(id);
    if (work) {
      assert.equal(work.dueAt, LIMIT_TIME);
      queued.push(id);
    }
  }
  assert.equal(queued.length, 2);
  // Seeded work is untouched.
  assert.equal((await store.readWork(948)).dueAt, LATER);
  assert.equal(run.discoverPage, "published");
  const page = await store.readDiscoverPage();
  assert.deepEqual(page.cards.map(card => card.showID), ranked);
  for (const card of page.cards) {
    assert.equal(card.name, "Ranked " + card.showID);
    assert.equal(card.readiness, undefined);
    assert.equal(card.readinessV2, undefined);
  }
});

test("a failing catalog count queues nothing, reports count_failed and still publishes the new ranking", async () => {
  const store = createMemoryCatalogStore({countError: new Error("count unavailable")});
  await seedCatalog(store, [[CONTROL, {scanDone: true}],
    [DISCOVER_PATH, {schemaVersion: 1, publishedAt: "2026-12-04T12:00:00.000Z", cards: [rankedShow(3001)]}]]);
  const ranked = range(2001, 5);
  const run = await runCatalogJob({store, source: new RankingSource(ranked), now: LIMIT_TIME, admissionThreshold: 950});
  assert.equal(run.admissions.admitted, 0);
  assert.equal(run.admissions.skippedReason, "count_failed");
  assert.ok(!run.errors.includes("Discovery unavailable"), run.errors.join("; "));
  for (const id of ranked) assert.equal(await store.readWork(id), undefined);
  assert.equal(run.discoverPage, "published");
  const page = await store.readDiscoverPage();
  assert.equal(page.publishedAt, LIMIT_TIME);
  assert.deepEqual(page.cards.map(card => card.showID), ranked);
  // The run finished normally and released its lease.
  const control = await store.readCampaign(CONTROL);
  assert.equal(control.lastRun, LIMIT_TIME);
  assert.equal(control.token, null);
});

test("an admission transaction that throws still publishes the new ranking under the size limit", async () => {
  const store = createMemoryCatalogStore();
  await seedCatalog(store, [[CONTROL, {scanDone: true}],
    [DISCOVER_PATH, {schemaVersion: 1, publishedAt: "2026-12-04T12:00:00.000Z", cards: [rankedShow(3001)]}]]);
  // Models a commit that fails after a swallowed count error inside real Firestore.
  store.admit = async () => { throw new Error("transaction aborted"); };
  const ranked = range(2001, 5);
  const run = await runCatalogJob({store, source: new RankingSource(ranked), now: LIMIT_TIME, admissionThreshold: 950});
  assert.equal(run.admissions.skippedReason, "admit_failed");
  assert.ok(run.errors.includes("Ranking admissions failed"));
  assert.ok(!run.errors.includes("Discovery unavailable"), run.errors.join("; "));
  for (const id of ranked) assert.equal(await store.readWork(id), undefined);
  const page = await store.readDiscoverPage();
  assert.equal(page.publishedAt, LIMIT_TIME);
  assert.deepEqual(page.cards.map(card => card.showID), ranked);
  assert.equal((await store.readCampaign(CONTROL)).token, null);
});

test("seedLegacy still queues existing legacy shows when the catalog is at 950", async () => {
  const shows = range(1, 950).map(id => ({showID: id, name: "Legacy " + id}));
  const store = createMemoryCatalogStore({shows});
  const ranked = range(2001, 3);
  const run = await runCatalogJob({store, source: new RankingSource(ranked), now: LIMIT_TIME, admissionThreshold: 950});
  assert.equal(run.admissions.admitted, 0);
  assert.equal(run.admissions.skippedReason, "catalog_full");
  assert.equal(run.admissions.showCount, 950);
  for (const id of ranked) assert.equal(await store.readWork(id), undefined);
  // seedLegacy scans 100 document IDs in string order (was 8).
  const scanned = range(1, 950).map(String).sort().slice(0, 100).map(Number);
  for (const id of scanned) assert.equal((await store.readWork(id))?.dueAt, LIMIT_TIME, "legacy show " + id);
  // Only one batch per run: "2" sorts after the first 100.
  assert.equal(await store.readWork(2), undefined);
});

test("seedLegacy queues up to 100 legacy shows per run, keeps existing queue entries and then stops", async () => {
  const {LEGACY_SCAN_SIZE} = require("../catalog-job");
  assert.equal(LEGACY_SCAN_SIZE, 100);
  const shows = range(1, 250).map(id => ({showID: id, name: "Legacy " + id}));
  const store = createMemoryCatalogStore({shows});
  // Already queued or parked shows keep their entries untouched.
  const existing = [[workPath(5), {dueAt: LATER, marker: "kept"}], [workPath(200), {dueAt: null, marker: "parked"}]];
  await seedCatalog(store, existing);
  const order = range(1, 250).map(String).sort();
  const reports = [];
  const at = run => new Date(Date.parse(LIMIT_TIME) + run * 6 * 3600000).toISOString();
  for (let run = 0; run < 4; run++) {
    const report = await runCatalogJob({store, source: new RankingSource([]), now: at(run)});
    reports.push(report);
    const control = await store.readCampaign(CONTROL);
    if (run < 2) {
      assert.equal(control.scanDone, false, "run " + run);
      assert.equal(control.scanAfter, order[(run + 1) * 100 - 1], "run " + run);
    } else {
      assert.equal(control.scanDone, true, "run " + run);
      assert.equal(control.scanAfter, order.at(-1), "run " + run);
    }
    const queued = [];
    for (const id of range(1, 250)) if (!(await store.readWork(id))?.marker && await store.readWork(id)) queued.push(String(id));
    const expected = order.slice(0, Math.min(250, (run + 1) * 100)).filter(id => !["5", "200"].includes(id));
    assert.deepEqual(queued.sort(), expected.sort(), "run " + run);
  }
  assert.deepEqual(await store.readWork(5), {dueAt: LATER, marker: "kept"});
  assert.deepEqual(await store.readWork(200), {dueAt: null, marker: "parked"});
  // Queueing reads Firestore only: no TMDB request beyond the feed and ranking.
  for (const report of reports) assert.equal(report.attempted, 0);
});

test("seedLegacy with exactly 100 legacy shows ends on the following run", async () => {
  const store = createMemoryCatalogStore({shows: range(1, 100).map(id => ({showID: id, name: "Legacy " + id}))});
  await runCatalogJob({store, source: new RankingSource([]), now: LIMIT_TIME});
  let control = await store.readCampaign(CONTROL);
  assert.equal(control.scanDone, false);
  assert.equal(control.scanAfter, range(1, 100).map(String).sort().at(-1));
  await runCatalogJob({store, source: new RankingSource([]), now: "2026-12-05T18:00:00.000Z"});
  control = await store.readCampaign(CONTROL);
  assert.equal(control.scanDone, true);
  for (const id of range(1, 100)) assert.equal((await store.readWork(id))?.dueAt, LIMIT_TIME);
});

test("with a limit of 0, ranking admissions add nothing and the ranking is still published", async () => {
  const store = createMemoryCatalogStore();
  const ranked = range(2001, 5);
  const run = await runCatalogJob({store, source: new RankingSource(ranked), now: LIMIT_TIME, admissionThreshold: 0});
  assert.deepEqual(run.admissions, {admitted: 0, refused: 5, skippedReason: "catalog_full", workCount: 0, showCount: 0});
  for (const id of ranked) assert.equal(await store.readWork(id), undefined);
  assert.equal(run.discoverPage, "published");
});

test("the job refuses to start without a size limit, so a missing one never means unlimited", async () => {
  const store = {acquire: async () => assert.fail("no lease is taken")};
  for (const admissionThreshold of [undefined, null, -1, 1.5, Infinity, "950"]) {
    await assert.rejects(runCatalogJob({store, source: {}, admissionThreshold}), /admissionThreshold/, String(admissionThreshold));
  }
});

test("with 950 shows a popular new show is refused and reported, and both Discover publishes still happen", async () => {
  const comedy = {id: 35, name: "Comedy"};
  const shows = range(1, 950).map(id => ({showID: id, name: "Show " + id, genres: [comedy], voteAverage: 8, voteCount: 100,
    posterPath: "/p.jpg"}));
  const store = createMemoryCatalogStore({shows});
  await seedCatalog(store, [...parkedWork(range(1, 950)), [CONTROL, {scanDone: true}]]);
  const run = await runCatalogJob({store, source: new RankingSource([2001, 1, 2]), now: LIMIT_TIME,
    publishBrowse: true, admissionThreshold: 950});
  assert.deepEqual(run.admissions, {admitted: 0, refused: 1, skippedReason: "catalog_full", workCount: 950, showCount: 950});
  assert.equal(await store.readWork(2001), undefined);
  assert.equal(run.discoverPage, "published");
  assert.equal(run.browseCatalog.status, "published");
  assert.ok(run.browseCatalog.titles >= 950, String(run.browseCatalog.titles));
  assert.deepEqual(run.errors, []);
});

test("Browse headroom is recorded with full-rewrite figures after a publish and cleared otherwise", async () => {
  const comedy = {id: 35, name: "Comedy"};
  const shows = range(1, 53).map(id => ({showID: id, name: "Show " + id, voteCount: id, genres: [comedy],
    posterPath: "/poster.jpg"}));
  const store = createMemoryCatalogStore({shows});
  const read = path => store.readCampaign(path);
  async function storedBrowse() {
    const manifest = await read(BROWSE_MANIFEST_PATH);
    let totalBytes = Buffer.byteLength(JSON.stringify(manifest));
    let pages = 0;
    for (const row of manifest.rows) {
      for (let i = 0; i < row.pages.length; i++) {
        totalBytes += Buffer.byteLength(JSON.stringify(await read("catalogPages/browse-v2-" + row.id + "-" + i)));
        pages++;
      }
    }
    return {pages, totalBytes};
  }

  const first = await runCatalogJob({store, source: new RankingSource([1, 2, 3]), now: LIMIT_TIME,
    publishBrowse: true, admissionThreshold: 950});
  assert.equal(first.browseCatalog.status, "published");
  const firstStored = await storedBrowse();
  assert.ok(firstStored.pages >= 3);
  assert.deepEqual((await read(CONTROL)).browseHeadroom, {status: "published", pages: firstStored.pages,
    previousPages: 0, totalBytes: firstStored.totalBytes, at: LIMIT_TIME});

  // A quiet second day rewrites little, but headroom still reports every page.
  const second = "2026-12-06T12:00:00.000Z";
  const run = await runCatalogJob({store, source: new RankingSource([1, 2, 3]), now: second,
    publishBrowse: true, admissionThreshold: 950});
  assert.equal(run.browseCatalog.status, "published");
  const secondStored = await storedBrowse();
  assert.deepEqual((await read(CONTROL)).browseHeadroom, {status: "published", pages: secondStored.pages,
    previousPages: firstStored.pages, totalBytes: secondStored.totalBytes, at: second});
  assert.ok(secondStored.totalBytes >= run.browseCatalog.bytes);

  // A thrown publish clears the figures.
  const third = "2026-12-07T12:00:00.000Z";
  store.publishBrowseCatalog = async () => { throw new Error("publisher unavailable"); };
  const failed = await runCatalogJob({store, source: new RankingSource([1, 2, 3]), now: third,
    publishBrowse: true, admissionThreshold: 950});
  assert.ok(failed.errors.includes("Browse catalog publication failed"));
  assert.deepEqual((await read(CONTROL)).browseHeadroom, {status: "failed", pages: null, previousPages: null,
    totalBytes: null, at: third});
});

test("Browse headroom keeps null figures after overflow, newer_page and no_publishable_cards", async () => {
  const comedy = {id: 35, name: "Comedy"};
  const many = range(1, 1001).map(id => ({showID: id, name: "Show " + id, genres: [comedy]}));
  const cases = [
    ["overflow", createMemoryCatalogStore({shows: many}), []],
    ["newer_page", createMemoryCatalogStore({shows: many.slice(0, 3)}),
      [[BROWSE_MANIFEST_PATH, {schemaVersion: 2, publishedAt: LATER, rows: []}]]],
    ["no_publishable_cards", createMemoryCatalogStore(), []],
  ];
  for (const [status, store, writes] of cases) {
    await seedCatalog(store, [...writes, [CONTROL, {scanDone: true}]]);
    const run = await runCatalogJob({store, source: new RankingSource([5001]), now: LIMIT_TIME,
      publishBrowse: true, admissionThreshold: 950});
    assert.equal(run.browseCatalog.status, status);
    assert.deepEqual((await store.readCampaign(CONTROL)).browseHeadroom, {status, pages: null, previousPages: null,
      totalBytes: null, at: LIMIT_TIME}, status);
  }
});

// ---- Genre discovery intake (genre-discovery-intake phase 4) ----
// Written from the spec's "Proposed behavior", "Errors" and "Tests" sections.
// Every source is a local fake; the network block at the top of this file
// fails the run if anything reaches real transport.
const INTAKE_GENRES_IN_ORDER = [10759, 16, 35, 80, 99, 18, 10751, 10762, 9648, 10765, 10768, 37];
const arcane = 94605;
const houseOfTheDragon = 94997;
const MiB = 1024 * 1024;
const intakeCursor = ({next = 0, failures = 0, pages = {}} = {}) =>
  ({next, pages: Object.fromEntries(INTAKE_GENRES_IN_ORDER.map(genre => [genre, pages[genre] ?? 1])), failures});
const freshHeadroom = (at = hoursAfterCapture(-1).toISOString()) =>
  ({status: "published", pages: 20, previousPages: 20, totalBytes: 200000, at});

// Pilot-backed source with a recorded discoverGenre. `genreResults` maps
// "genre:page" to a result or an Error to throw; anything else is empty.
class IntakeSource extends RecordedSource {
  constructor(ranked, genreResults = {}) {
    super(ranked);
    this.genreResults = genreResults;
    this.genreCalls = [];
  }
  async discoverGenre(genreID, page) {
    this.record("discoverGenre");
    this.genreCalls.push({genreID, page});
    const result = this.genreResults[genreID + ":" + page];
    if (result instanceof Error) throw result;
    return structuredClone(result ?? {ids: [], totalPages: 1, page});
  }
  nextRun() {
    super.nextRun();
    this.genreCalls.length = 0;
  }
}

// The ranking spends the whole budget, as in RankingSource.
class SpentIntakeSource extends RankingSource {
  constructor(ids) {
    super(ids);
    this.genreCalls = [];
  }
  async discoverGenre(genreID, page) {
    this.genreCalls.push({genreID, page});
    return {ids: [], totalPages: 1, page};
  }
}

// `headroom: null` leaves browseHeadroom unrecorded.
async function intakeStore({headroom = freshHeadroom(), control = {}, writes = [], shows, countError = null,
  dueCountError = null} = {}) {
  const store = createMemoryCatalogStore({shows, countError, dueCountError});
  const fields = {scanDone: true, ...control};
  if (headroom !== null) fields.browseHeadroom = headroom;
  await seedCatalog(store, [...writes, [CONTROL, fields]]);
  return store;
}
const intakeRun = (store, source, options = {}) =>
  runCatalogJob({store, source, now: capturedAt, admissionThreshold: 950, genreIntake: true, ...options});

test("intake is off by default and with genreIntake false: no discover request and no intake report", async () => {
  for (const options of [{}, {genreIntake: false}]) {
    const store = await intakeStore();
    const source = new IntakeSource([breakingBad], {"10759:1": {ids: [arcane], totalPages: 1, page: 1}});
    const run = await runCatalogJob({store, source, now: capturedAt, admissionThreshold: 950, ...options});
    assert.deepEqual(source.genreCalls, []);
    assert.ok(!source.calls.some(call => call.type === "discoverGenre"));
    assert.ok(!("intake" in run), JSON.stringify(run.intake));
    assert.equal(run.published, 1);
    assert.equal(await store.readWork(arcane), undefined);
    assert.equal((await store.readCampaign(CONTROL)).genreIntake, undefined);
  }
});

test("a late title the run could not reach skips intake as backlog, makes no request and keeps the cursor", async () => {
  const oldest = "2026-11-01T00:00:00.000Z";
  // Unknown IDs: each refresh fails after one request, which still counts as
  // attempted and moves the title's time on. The 31st stays a month late.
  const writes = range(7001, 31).map((id, i) =>
    [workPath(id), {dueAt: new Date(Date.parse(oldest) + i * 60 * 60 * 1000).toISOString()}]);
  const cursor = intakeCursor({next: 4, pages: {99: 3}});
  const store = await intakeStore({writes, control: {genreIntake: cursor}});
  const source = new IntakeSource([], {"99:3": {ids: [arcane], totalPages: 5, page: 3}});
  const run = await intakeRun(store, source);
  assert.equal(run.attempted, 30);
  assert.deepEqual(source.genreCalls, []);
  assert.equal(run.intake.ran, false);
  assert.equal(run.intake.skippedReason, "backlog");
  assert.deepEqual(run.intake.backlogCauses, ["overdue"]);
  assert.equal(run.intake.dueCount, 30);
  assert.equal(run.intake.overdueCount, 1);
  assert.equal(run.oldestDueAt, oldest);
  assert.deepEqual((await store.readCampaign(CONTROL)).genreIntake, cursor);
  assert.equal(await store.readWork(arcane), undefined);
});

test("with 29 due titles, all attempted, intake runs", async () => {
  const writes = range(7001, 29).map(id => [workPath(id), {dueAt: "2026-11-01T00:00:00.000Z"}]);
  const store = await intakeStore({writes});
  const source = new IntakeSource([], {"10759:1": {ids: [arcane], totalPages: 1, page: 1}});
  const run = await intakeRun(store, source);
  assert.equal(run.attempted, 29);
  assert.equal(run.deferred, 0);
  assert.deepEqual(source.genreCalls, [{genreID: 10759, page: 1}]);
  assert.equal(run.intake.ran, true);
  assert.equal((await store.readWork(arcane))?.dueAt, capturedAt.toISOString());
});

test("a short backlog admits up to 4 titles from one genre page and refreshes them in the next run", async () => {
  const store = await intakeStore();
  const page = {ids: [breakingBad, arcane, houseOfTheDragon, severance, 5001, 5002], totalPages: 3, page: 1};
  const source = new IntakeSource([breakingBad], {"10759:1": page});
  const admits = [];
  const admit = store.admit.bind(store);
  store.admit = async (token, ids, options) => {
    admits.push({ids, options});
    return admit(token, ids, options);
  };
  const publishDiscover = store.publishDiscoverPage.bind(store);
  let intakeCallsBeforePublish;
  store.publishDiscoverPage = async (...args) => {
    intakeCallsBeforePublish = source.genreCalls.length;
    return publishDiscover(...args);
  };

  const first = await intakeRun(store, source);
  assert.deepEqual(first.errors, []);
  assert.equal(first.published, 1, "Breaking Bad is refreshed before intake");
  assert.deepEqual(source.genreCalls, [{genreID: 10759, page: 1}]);
  assert.equal(intakeCallsBeforePublish, 1, "intake runs before the Discover publish");
  const intakeAdmits = admits.filter(call => call.options?.threshold === 900);
  assert.equal(intakeAdmits.length, 1);
  assert.equal(intakeAdmits[0].options.limit, 4);
  assert.equal(intakeAdmits[0].options.now, capturedAt.toISOString());
  assert.deepEqual(first.intake, {ran: true, skippedReason: null, genre: 10759, page: 1, returned: 6, totalPages: 3,
    alreadyKnown: 1, admitted: 4, workCount: 1, backlogCauses: [], dueCount: 1, overdueCount: 0});
  const admitted = [arcane, houseOfTheDragon, severance, 5001];
  for (const id of admitted) assert.equal((await store.readWork(id))?.dueAt, capturedAt.toISOString(), "show " + id);
  assert.equal(await store.readWork(5002), undefined, "the fifth unknown title is refused");
  assert.ok(!source.calls.some(call => call.type === "show" && admitted.includes(call.id)),
    "admitted titles wait for the next run");
  // 5 unknown, 4 admitted: the genre stays on page 1 and the rotation moves on.
  assert.deepEqual((await store.readCampaign(CONTROL)).genreIntake, intakeCursor({next: 1}));

  source.nextRun();
  const second = await intakeRun(store, source, {now: hoursAfterCapture(6)});
  for (const id of admitted) {
    assert.ok(source.calls.some(call => call.type === "show" && call.id === id), "show " + id + " refreshed");
  }
  for (const id of [arcane, houseOfTheDragon, severance]) {
    assert.ok((await store.readShow(id))?.readiness, "show " + id + " has a show document");
  }
  assert.equal(second.published, 3);
  // The next genre comes up; its empty page resets it and advances again.
  assert.deepEqual(source.genreCalls, [{genreID: 16, page: 1}]);
  assert.deepEqual((await store.readCampaign(CONTROL)).genreIntake, intakeCursor({next: 2}));
});

test("the job advances a fully admitted page and resets an empty one", async () => {
  const full = await intakeStore({control: {genreIntake: intakeCursor({next: 2, pages: {35: 2}})}});
  const source = new IntakeSource([], {"35:2": {ids: [arcane, houseOfTheDragon], totalPages: 4, page: 2}});
  const run = await intakeRun(full, source);
  assert.deepEqual(source.genreCalls, [{genreID: 35, page: 2}]);
  assert.equal(run.intake.admitted, 2);
  assert.deepEqual((await full.readCampaign(CONTROL)).genreIntake, intakeCursor({next: 3, pages: {35: 3}}));

  const empty = await intakeStore({control: {genreIntake: intakeCursor({next: 5, pages: {18: 4}})}});
  const emptySource = new IntakeSource([], {"18:4": {ids: [], totalPages: 3, page: 4}});
  await intakeRun(empty, emptySource);
  assert.deepEqual(emptySource.genreCalls, [{genreID: 18, page: 4}]);
  assert.deepEqual((await empty.readCampaign(CONTROL)).genreIntake, intakeCursor({next: 6}));
});

test("a malformed stored cursor is normalized before choosing the genre", async () => {
  const store = await intakeStore({control: {genreIntake: {next: 99, pages: {10759: 7}, failures: "x"}}});
  const source = new IntakeSource([]);
  await intakeRun(store, source);
  assert.deepEqual(source.genreCalls, [{genreID: 10759, page: 1}]);
});

// Production source adapter over the pilot fixture. `discoverTv` answers
// /3/discover/tv; every other URL is served from local JSON.
function pilotFetchSource(records, discoverTv) {
  const requests = [];
  const source = createCatalogSource({apiKey: "offline-fixture", fetchImpl: async (url) => {
    requests.push(url);
    const path = url.pathname;
    if (path === "/3/discover/tv") return discoverTv(url);
    let body;
    if (path === "/3/tv/changes") body = {page: Number(url.searchParams.get("page")), total_pages: 1, results: []};
    else if (["/3/trending/tv/week", "/3/tv/popular"].includes(path)) {
      body = {results: records.discovered.map(id => ({id}))};
    } else {
      const route = /^\/3\/tv\/(\d+)(?:\/season\/(\d+))?$/.exec(path);
      assert.ok(route, `Unexpected catalog URL: ${path}`);
      const [, id, season] = route;
      const batch = appendedSeasons(url);
      if (batch) body = records.batchBody(Number(id), batch);
      else body = season ? await records.season(Number(id), Number(season)) : await records.show(Number(id));
    }
    return fixtureResponse(body);
  }});
  return {source, requests};
}

test("a failed intake request keeps the run's refreshes and publishes, and counts a failure on the cursor", async () => {
  const failures = {
    "HTTP 429": async () => ({ok: false, status: 429, json: async () => ({})}),
    "HTTP 503": async () => ({ok: false, status: 503, json: async () => ({})}),
    "transport": async () => { throw new TypeError("fetch failed"); },
    "malformed body": async () => ({ok: true, status: 200, json: async () => ({page: 1, results: "none"})}),
  };
  for (const [name, fail] of Object.entries(failures)) {
    const store = await intakeStore();
    const records = new RecordedSource([breakingBad]);
    const {source, requests} = pilotFetchSource(records, fail);
    const run = await intakeRun(store, source, {publishBrowse: true});
    const paths = requests.map(url => url.pathname);
    assert.equal(paths.filter(path => path === "/3/discover/tv").length, 1, name);
    assert.equal(paths.at(-1), "/3/discover/tv", name + ": no TMDB request after intake");
    if (name === "HTTP 429") assert.equal(source.remainingRequests, 0);
    // The refresh that ran before intake is kept.
    assert.equal(run.attempted, 1, name);
    assert.equal(run.published, 1, name);
    assert.equal(run.failed, 0, name);
    assert.equal((await store.readShow(breakingBad)).readiness.label, "Full series", name);
    // Breaking Bad's first pass: 1 show request and 1 batch for its 5 seasons
    // (was 1 + 5 before seasons were batched).
    assert.equal(run.firstPassTitles, 1, name);
    assert.equal(run.firstPassRequests, 2, name);
    // Discover and Browse still publish.
    assert.equal(run.discoverPage, "published", name);
    assert.equal(run.browseCatalog?.status, "published", name);
    assert.equal(run.intake.skippedReason, "request_failed", name);
    assert.ok(!run.intake.admitted, name);
    assert.equal(run.errors.length, 1, name + ": " + run.errors.join("; "));
    const control = await store.readCampaign(CONTROL);
    assert.deepEqual(control.genreIntake, intakeCursor({failures: 1}), name);
    assert.equal(control.browseHeadroom.status, "published", name);
    assert.equal(control.lastRun, capturedAt.toISOString(), name);
    assert.equal(control.token, null, name);

    // The same genre and page are retried; a second failure in a row moves on.
    const retry = pilotFetchSource(new RecordedSource([breakingBad]), fail);
    const retried = await intakeRun(store, retry.source, {now: hoursAfterCapture(6), publishBrowse: true});
    // Nothing was due on its first pass in the retry run.
    assert.equal(retried.firstPassTitles, 0, name);
    assert.equal(retried.firstPassRequests, 0, name);
    const asked = retry.requests.filter(url => url.pathname === "/3/discover/tv");
    assert.equal(asked.length, 1, name);
    assert.equal(asked[0].searchParams.get("with_genres"), "10759", name);
    assert.equal(asked[0].searchParams.get("page"), "1", name);
    assert.deepEqual((await store.readCampaign(CONTROL)).genreIntake, intakeCursor({next: 1}), name);
  }
});

test("a thrown intake request from a fake source is reported as request_failed and admits nothing", async () => {
  const error = Object.assign(new Error("TMDB returned HTTP 429"), {status: 429});
  const store = await intakeStore({control: {genreIntake: intakeCursor({next: 3, failures: 1, pages: {80: 2}})}});
  const source = new IntakeSource([], {"80:2": error});
  const run = await intakeRun(store, source);
  assert.equal(run.intake.skippedReason, "request_failed");
  assert.equal(run.discoverPage, "published");
  // Second failure in a row for genre 80, page 2: advance, reset failures, keep the page.
  assert.deepEqual((await store.readCampaign(CONTROL)).genreIntake, intakeCursor({next: 4, pages: {80: 2}}));
});

test("Browse headroom outside the limits, or stats not recorded, stop intake before any request", async () => {
  const stale = hoursAfterCapture(-37).toISOString();
  const cases = [
    ["browse_writes", freshHeadroom(), {pages: 180, previousPages: 181}],
    ["browse_bytes", freshHeadroom(), {totalBytes: 4 * MiB + 1}],
    ["browse_stats_stale", freshHeadroom(stale), {}],
    ["browse_not_published", freshHeadroom(), {status: "no_publishable_cards"}],
    ["browse_stats_missing", null, {}],
  ];
  for (const [reason, base, overrides] of cases) {
    const cursor = intakeCursor({next: 7, failures: 1});
    const store = await intakeStore({headroom: base && {...base, ...overrides}, control: {genreIntake: cursor}});
    const source = new IntakeSource([], {"10762:1": {ids: [arcane], totalPages: 1, page: 1}});
    const run = await intakeRun(store, source);
    assert.deepEqual(source.genreCalls, [], reason);
    assert.equal(run.intake.ran, false, reason);
    assert.equal(run.intake.skippedReason, reason);
    assert.deepEqual((await store.readCampaign(CONTROL)).genreIntake, cursor, reason);
    assert.equal(await store.readWork(arcane), undefined, reason);
  }
});

test("a last publish that overflowed stops intake", async () => {
  // The shape the worker records after a refused publish.
  const headroom = {status: "overflow", pages: null, previousPages: null, totalBytes: null,
    at: hoursAfterCapture(-1).toISOString()};
  const store = await intakeStore({headroom});
  const source = new IntakeSource([], {"10759:1": {ids: [arcane], totalPages: 1, page: 1}});
  const run = await intakeRun(store, source);
  assert.deepEqual(source.genreCalls, []);
  assert.equal(run.intake.ran, false);
  assert.ok(["browse_not_published", "browse_stats_missing"].includes(run.intake.skippedReason),
    run.intake.skippedReason);
  assert.equal((await store.readCampaign(CONTROL)).genreIntake, undefined);
});

test("worst-case Browse writes of exactly 360 still allow intake", async () => {
  const store = await intakeStore({headroom: {...freshHeadroom(), pages: 180, previousPages: 179, totalBytes: 4 * MiB}});
  const source = new IntakeSource([]);
  const run = await intakeRun(store, source);
  assert.equal(run.intake.ran, true);
  assert.deepEqual(source.genreCalls, [{genreID: 10759, page: 1}]);
});

test("intake is skipped as no_requests when the budget is spent", async () => {
  const store = await intakeStore();
  const source = new SpentIntakeSource([]);
  const run = await intakeRun(store, source);
  assert.deepEqual(source.genreCalls, []);
  assert.equal(run.intake.ran, false);
  assert.equal(run.intake.skippedReason, "no_requests");
  assert.equal((await store.readCampaign(CONTROL)).genreIntake, undefined);
});

test("intake is skipped as no_time when the run is out of time", async (t) => {
  const start = performance.now();
  let late = false;
  t.mock.method(performance, "now", () => start + (late ? 481000 : 0));
  const store = await intakeStore();
  const source = new SpentIntakeSource([]);
  // Keep the budget; only the clock runs out, after the ranking.
  source.discoverRanking = async () => {
    late = true;
    return {ids: [], complete: true, metadata: []};
  };
  const run = await intakeRun(store, source, {publishBrowse: true});
  assert.deepEqual(runHealth(run), {status: "degraded", reasons: ["publish_failed"]});
  assert.deepEqual(source.genreCalls, []);
  assert.equal(run.intake.ran, false);
  assert.equal(run.intake.skippedReason, "no_time");
  assert.equal((await store.readCampaign(CONTROL)).genreIntake, undefined);
});

test("a catalog at 900 counted by this run's ranking skips intake before the request", async () => {
  // 900 parked titles: under the 950 ranking threshold, at the 900 intake threshold.
  for (const [writes, shows, size] of [[parkedWork(range(1, 900)), undefined, 900],
    [[], range(1, 905).map(id => ({showID: id, name: "Show " + id})), 905]]) {
    const cursor = intakeCursor({next: 2, failures: 1, pages: {35: 3}});
    const store = await intakeStore({writes, shows, control: {genreIntake: cursor}});
    const source = new IntakeSource([], {"35:3": {ids: [5001, 5002], totalPages: 4, page: 3}});
    const run = await intakeRun(store, source);
    assert.equal(Math.max(run.admissions.workCount, run.admissions.showCount), size, "precondition: ranking counted");
    assert.deepEqual(source.genreCalls, [], String(size));
    assert.equal(run.intake.ran, false);
    assert.equal(run.intake.skippedReason, "catalog_full");
    assert.equal(run.intake.workCount, size);
    for (const id of [5001, 5002]) assert.equal(await store.readWork(id), undefined);
    assert.deepEqual((await store.readCampaign(CONTROL)).genreIntake, cursor);
    assert.equal(run.discoverPage, "published");
  }
});

test("at 899 counted by the ranking, intake still requests and admits one title", async () => {
  const store = await intakeStore({writes: parkedWork(range(1, 899))});
  const source = new IntakeSource([], {"10759:1": {ids: [5001, 5002], totalPages: 4, page: 1}});
  const run = await intakeRun(store, source);
  assert.deepEqual(source.genreCalls, [{genreID: 10759, page: 1}]);
  assert.equal(run.intake.admitted, 1);
  assert.equal(run.intake.skippedReason, null);
});

test("without ranking counts, a full catalog is caught inside admit and the cursor is still written", async () => {
  // The ranking request fails, so this run has no ranking counts.
  const store = await intakeStore({writes: parkedWork(range(1, 900))});
  const source = new IntakeSource([], {"10759:1": {ids: [5001, 5002], totalPages: 2, page: 1}});
  source.discover = async () => {
    source.record("discover");
    throw Object.assign(new Error("TMDB returned HTTP 503"), {status: 503});
  };
  const run = await intakeRun(store, source);
  assert.ok(run.errors.includes("Discovery unavailable"), "precondition: ranking unavailable");
  assert.ok(run.admissions === undefined || run.admissions.workCount == null, "precondition: no ranking counts");
  assert.deepEqual(source.genreCalls, [{genreID: 10759, page: 1}]);
  assert.equal(run.intake.skippedReason, "catalog_full");
  assert.equal(run.intake.admitted, 0);
  assert.equal(run.intake.returned, 2);
  assert.equal(run.intake.alreadyKnown, 0);
  assert.equal(run.intake.workCount, 900);
  for (const id of [5001, 5002]) assert.equal(await store.readWork(id), undefined);
  // Unknown titles were left over, so the page stays and the rotation moves on.
  assert.deepEqual((await store.readCampaign(CONTROL)).genreIntake, intakeCursor({next: 1}));
  // With no ranking this run, the Discover publish still runs and reports its status.
  assert.ok(run.discoverPage, "the Discover publish ran");
});

test("a lease lost before admission writes neither admissions nor the cursor, and the next run repeats the page",
  async () => {
    const store = await intakeStore();
    const source = new IntakeSource([], {"10759:1": {ids: [arcane, 5001], totalPages: 1, page: 1}});
    const admit = store.admit.bind(store);
    const apply = store.apply.bind(store);
    let stolen = false;
    store.admit = async (token, ids, options) => {
      if (options?.threshold === 900 && !stolen) {
        stolen = true;
        await apply(token, [[CONTROL, {token: "successor", leaseUntil: LATER}]]);
      }
      return admit(token, ids, options);
    };
    await assert.rejects(intakeRun(store, source), /lease lost/i);
    assert.ok(stolen, "intake reached store.admit");
    for (const id of [arcane, 5001]) assert.equal(await store.readWork(id), undefined);
    const control = await store.readCampaign(CONTROL);
    assert.equal(control.genreIntake, undefined);
    assert.equal(control.token, "successor");

    // The successor releases the lease; the next run asks for the same genre and page.
    await apply("successor", [[CONTROL, {token: null, leaseUntil: null}]]);
    source.nextRun();
    const run = await intakeRun(store, source, {now: hoursAfterCapture(1)});
    assert.deepEqual(source.genreCalls, [{genreID: 10759, page: 1}]);
    assert.equal(run.intake.admitted, 2);
    // Page 1 of 1, fully admitted: the last-page rule resets it.
    assert.deepEqual((await store.readCampaign(CONTROL)).genreIntake, intakeCursor({next: 1}));
  });

test("a long title deferred by its per-run season limit no longer stops intake", async () => {
  // A synthetic 41-season series: one turn fetches at most 2 batches of 20
  // seasons, so the title is deferred to the next run with budget unused.
  // (Was 21 seasons when the limit was 20 seasons per turn.)
  const longRunning = 880001;
  const source = new IntakeSource([], {"10759:1": {ids: [arcane], totalPages: 1, page: 1}});
  const template = source.catalog.get(breakingBad);
  const seasons = range(1, 41).map(number => {
    const season = structuredClone(template.seasons[0]);
    season.season_number = number;
    for (const episode of season.episodes) {
      episode.season_number = number;
      if ("show_id" in episode) episode.show_id = longRunning;
    }
    return season;
  });
  const show = structuredClone(template.show);
  Object.assign(show, {id: longRunning, status: "Returning Series", number_of_seasons: 41,
    seasons: seasons.map(season => ({...structuredClone(template.show.seasons.find(row => row.season_number === 1)),
      season_number: season.season_number, episode_count: season.episodes.length}))});
  source.catalog.set(longRunning, {show, seasons});
  const store = await intakeStore({writes: [[workPath(longRunning), {dueAt: "2026-11-01T00:00:00.000Z"}]]});
  const run = await intakeRun(store, source);
  assert.equal(run.attempted, 1);
  assert.equal(run.failed, 0, run.errors.join("; "));
  assert.equal(run.deferred, 1, "precondition: the long series is deferred");
  assertOutcomes(run);
  assert.ok(source.remainingRequests > 1, "precondition: requests remain");
  // The deferral is pacing: the title is due again at once, so it is not late.
  assert.deepEqual(source.genreCalls, [{genreID: 10759, page: 1}]);
  assert.equal(run.intake.ran, true);
  assert.deepEqual(run.intake.backlogCauses, []);
  assert.equal(run.intake.overdueCount, 0);
  assert.equal((await store.readWork(arcane))?.dueAt, capturedAt.toISOString());
});

// ---- Review fixes (genre-discovery-intake phase 4, second pass) ----

const comedyShows = range(1, 3).map(id => ({showID: id, name: "Show " + id, voteCount: 100 + id,
  genres: [{id: 35, name: "Comedy"}], posterPath: "/poster.jpg"}));

// Fakes performance.now so the clock jumps forward by `elapsed` ms once the
// ranking has run. The job's deadline is 480 s after its start.
async function runWithElapsed(t, elapsed) {
  const start = performance.now();
  let jumped = false;
  t.mock.method(performance, "now", () => start + (jumped ? elapsed : 0));
  const store = await intakeStore({shows: comedyShows});
  const source = new SpentIntakeSource([]);
  source.discoverRanking = async () => {
    jumped = true;
    return {ids: [], complete: true, metadata: []};
  };
  const run = await intakeRun(store, source, {publishBrowse: true});
  return {run, source, store};
}

test("a deadline between Discover and Browse reports the missed publication", async t => {
  const start = performance.now();
  let elapsed = 0;
  t.mock.method(performance, "now", () => start + elapsed);
  const store = await intakeStore({shows: comedyShows});
  const publish = store.publishDiscoverPage.bind(store);
  store.publishDiscoverPage = async (...args) => {
    const result = await publish(...args);
    elapsed = 481000;
    return result;
  };
  const run = await intakeRun(store, new IntakeSource([]), {publishBrowse: true});
  assert.equal(run.discoverPage, "published");
  assert.equal(run.browseCatalog, undefined);
  assert.deepEqual(runHealth(run), {status: "degraded", reasons: ["publish_failed"]});
});

test("with about 30 s left, intake is skipped as no_time and both publishes still run", async (t) => {
  const {run, source, store} = await runWithElapsed(t, 450000);
  assert.equal(runHealth(run).status, "ok");
  assert.deepEqual(source.genreCalls, []);
  assert.equal(run.intake.ran, false);
  assert.equal(run.intake.skippedReason, "no_time");
  assert.equal((await store.readCampaign(CONTROL)).genreIntake, undefined);
  assert.equal(run.discoverPage, "published");
  assert.equal(run.browseCatalog?.status, "published");
});

test("with comfortably more than 60 s left, intake runs", async (t) => {
  const {run, source, store} = await runWithElapsed(t, 390000);
  assert.deepEqual(source.genreCalls, [{genreID: 10759, page: 1}]);
  assert.equal(run.intake.ran, true);
  assert.deepEqual((await store.readCampaign(CONTROL)).genreIntake, intakeCursor({next: 1}));
  assert.equal(run.browseCatalog?.status, "published");
});

test("the job resets a genre after its last page is fully admitted", async () => {
  const store = await intakeStore({control: {genreIntake: intakeCursor({next: 3, pages: {80: 2}})}});
  const source = new IntakeSource([], {"80:2": {ids: [arcane, houseOfTheDragon], totalPages: 2, page: 2}});
  const run = await intakeRun(store, source);
  assert.equal(run.intake.admitted, 2);
  assert.equal(run.intake.totalPages, 2);
  assert.deepEqual((await store.readCampaign(CONTROL)).genreIntake, intakeCursor({next: 4}));
});

test("a non-lease admit failure reports admit_failed, records a failure on the cursor and still publishes", async () => {
  const cursor = intakeCursor({next: 1, pages: {16: 2}});
  const store = await intakeStore({shows: comedyShows, control: {genreIntake: cursor}});
  const admit = store.admit.bind(store);
  let thrown = 0;
  store.admit = async (token, ids, options) => {
    if (options?.threshold === 900 && thrown === 0) {
      thrown++;
      throw new Error("transaction aborted");
    }
    return admit(token, ids, options);
  };
  const source = new IntakeSource([], {"16:2": {ids: [arcane], totalPages: 4, page: 2}});
  const run = await intakeRun(store, source, {publishBrowse: true});
  assert.equal(thrown, 1, "precondition: intake reached admit");
  assert.equal(run.intake.skippedReason, "admit_failed");
  assert.ok(!run.intake.admitted);
  assert.ok(run.errors.length >= 1);
  assert.equal(await store.readWork(arcane), undefined);
  assert.deepEqual((await store.readCampaign(CONTROL)).genreIntake, {...cursor, failures: 1});
  assert.equal(run.discoverPage, "published");
  assert.equal(run.browseCatalog?.status, "published");
  assert.equal((await store.readCampaign(CONTROL)).token, null);
});

test("a lease lost while recording a failed intake request propagates and writes nothing", async () => {
  const store = await intakeStore();
  const apply = store.apply.bind(store);
  let stolen = false;
  store.apply = async (token, writes) => {
    if (!stolen && writes.some(([path, fields]) => path === CONTROL && fields && "genreIntake" in fields)) {
      stolen = true;
      await apply(token, [[CONTROL, {token: "successor", leaseUntil: LATER}]]);
    }
    return apply(token, writes);
  };
  const source = new IntakeSource([], {"10759:1": Object.assign(new Error("TMDB returned HTTP 503"), {status: 503})});
  await assert.rejects(intakeRun(store, source, {publishBrowse: true}), /lease lost/i);
  assert.ok(stolen, "precondition: the cursor write was attempted");
  const control = await store.readCampaign(CONTROL);
  assert.equal(control.genreIntake, undefined);
  assert.equal(control.token, "successor");
  assert.equal(control.lastRun, undefined);
  assert.equal(await store.readDiscoverPage(), undefined, "no publish after the lost lease");
});

test("a failed count during intake admits nothing, reports count_failed and retries the page", async () => {
  // Every count fails, so the ranking has no counts either and intake requests.
  const store = await intakeStore({countError: new Error("aggregate unavailable")});
  const source = new IntakeSource([], {"10759:1": {ids: [arcane, 5001], totalPages: 5, page: 1}});
  const run = await intakeRun(store, source);
  assert.equal(run.admissions?.skippedReason, "count_failed", "precondition");
  assert.deepEqual(source.genreCalls, [{genreID: 10759, page: 1}]);
  assert.equal(run.intake.skippedReason, "count_failed");
  assert.equal(run.intake.admitted, 0);
  assert.deepEqual(runHealth(run), {status: "degraded", reasons: ["count_failed"]});
  for (const id of [arcane, 5001]) assert.equal(await store.readWork(id), undefined);
  // The page was never evaluated, so it counts as a failure: same genre and page, failures 1.
  assert.deepEqual((await store.readCampaign(CONTROL)).genreIntake, intakeCursor({next: 0, pages: {10759: 1}, failures: 1}));
  assert.equal(run.discoverPage, "published");
});

test("the flag-off report has no intake key and otherwise the same keys as before", async () => {
  const observability = ["oldestDueAt", "firstPassRequests", "firstPassTitles", "feedRequests", "recheckRequests",
    "changeSlotsUsed", "seasonBatchRequests", "seasonsFetched", "batchSplits", "maxBatchBytes", "missingAppendedSeasons",
    "refreshFailures", "unchanged", "outOfBudget", "parked", "parking"];
  const before = ["attempted", "published", "deferred", "failed", "changePages", "changeGaps", "recoveryQueued",
    "errors", "admissions", "discoverPage", "browseCatalog"].sort();
  const keys = run => Object.keys(run).filter(key => !observability.includes(key)).sort();
  for (const genreIntake of [false, true]) {
    const store = await intakeStore();
    const source = new IntakeSource([breakingBad]);
    const run = await runCatalogJob({store, source, now: capturedAt, admissionThreshold: 950, publishBrowse: true,
      genreIntake});
    assert.deepEqual(keys(run), genreIntake ? [...before, "intake"].sort() : before, String(genreIntake));
    for (const key of observability) assert.ok(key in run, key);
  }
});

// ---- Show Detail change invalidation (DETAIL_CHANGE_INVALIDATION) ----------

const {nextDetailCoverage, detailChangedAt} = require("../catalog-job");
const {detailShowPath} = require("../catalog-store");

const detailDay = "2026-12-05";
const detailNow = "2026-12-06T12:00:00.000Z";
const dayEnd = Date.parse("2026-12-06T00:00:00Z");

// A feed with two clean pages for the closed day before `detailNow`, and an
// empty page for today. Only listChanges and discover reach this source.
function detailFeedSource(pagesByDay = {[detailDay]: [[11, 12], [13, 14]]}) {
  return {
    remainingRequests: 100, requestCount: 0, calls: [],
    async listChanges({startDate, page}) {
      this.calls.push({startDate, page});
      this.remainingRequests--;
      this.requestCount++;
      const pages = pagesByDay[startDate] ?? [[]];
      const total = pages.flat().length;
      return {page, total_pages: pages.length, total_results: total, results: (pages[page - 1] ?? []).map(id => ({id}))};
    },
    async discover() {
      this.remainingRequests--;
      this.requestCount++;
      return [];
    },
  };
}

async function seedDetail(store, writes, control = {}) {
  const {token} = await store.acquire("2026-12-01T00:00:00.000Z");
  await store.apply(token, [...writes, [CONTROL, {feed: {day: detailDay, page: 1, open: false}, scanDone: true,
    ...control, token: null, leaseUntil: null}]]);
}

const indexDoc = (id, extra = {}) => [detailShowPath(id), {showID: id, seasons: [1], languages: ["en-US"], ...extra}];

test("with per-show evidence on, as in production, changed shows are still flagged but no coverage is recorded", async () => {
  const store = createMemoryCatalogStore();
  await seedDetail(store, [indexDoc(12), indexDoc(99)], {hintFeed: {day: detailDay, page: 1, tries: 0},
    detailCoverageFrom: "2026-11-01T00:00:00.000Z", detailCheckedThrough: "2026-12-05T00:00:00.000Z"});
  const run = await runCatalogJob({store, source: detailFeedSource(), now: "2026-12-07T07:00:00.000Z",
    detailChangeInvalidation: true, showEvidence: true, continueVisible: true});
  assert.ok(run.detailChanges.matched > 0, JSON.stringify(run));
  assert.equal(run.detailChanges.failures, 0);
  assert.equal(store.readDocument(detailShowPath(12)).changedAt, dayEnd);
  assert.equal(store.readDocument(detailShowPath(99)).changedAt, undefined);
  const control = store.readDocument(CONTROL);
  assert.equal(control.detailCoverageFrom, null);
  assert.equal(control.detailCheckedThrough, null);
});

test("detail invalidation flags indexed IDs from pages read, records coverage and makes no extra TMDB request", async () => {
  const off = createMemoryCatalogStore();
  await seedDetail(off, [indexDoc(12), indexDoc(14), indexDoc(99)]);
  const offSource = detailFeedSource();
  const offRun = await runCatalogJob({store: off, source: offSource, now: detailNow});

  const on = createMemoryCatalogStore();
  await seedDetail(on, [indexDoc(12), indexDoc(14), indexDoc(99)]);
  const onSource = detailFeedSource();
  const run = await runCatalogJob({store: on, source: onSource, now: detailNow, detailChangeInvalidation: true});

  assert.deepEqual(run.detailChanges, {pagesChecked: 3, matched: 2, failures: 0});
  assert.equal(onSource.requestCount, offSource.requestCount);
  assert.deepEqual(onSource.calls, offSource.calls);
  assert.equal(on.readDocument(detailShowPath(12)).changedAt, dayEnd);
  assert.equal(on.readDocument(detailShowPath(14)).changedAt, dayEnd);
  assert.equal(on.readDocument(detailShowPath(99)).changedAt, undefined);
  assert.equal(on.readDocument(detailShowPath(11)), undefined, "unindexed IDs are not created");
  const control = on.readDocument(CONTROL);
  assert.equal(control.detailCheckedThrough, "2026-12-06T00:00:00.000Z");
  assert.equal(control.detailCoverageFrom, "2026-12-05T00:00:00.000Z");
  assert.deepEqual(control.detailCoverageDay, {day: "2026-12-06", ok: true, next: 2});
  // The flag doesn't change the feed cursor or its health.
  const offControl = off.readDocument(CONTROL);
  for (const field of ["feed", "feedCurrent", "feedHealthyThrough"]) {
    assert.deepEqual(control[field], offControl[field], field);
  }
  assert.equal(offRun.detailChanges, undefined);
  assert.equal(offControl.detailCheckedThrough, undefined);
  assert.equal(off.readDocument(detailShowPath(12)).changedAt, undefined);
});

test("with the flag off the job never calls the detail lookup", async () => {
  const store = createMemoryCatalogStore();
  await seedDetail(store, [indexDoc(12)]);
  let lookups = 0;
  store.expireDetailShows = async () => { lookups++; return 0; };
  await runCatalogJob({store, source: detailFeedSource(), now: detailNow});
  assert.equal(lookups, 0);
});

test("a failed detail lookup leaves the feed cursor unchanged, doesn't fail the run and stops coverage", async () => {
  const reference = createMemoryCatalogStore();
  await seedDetail(reference, [indexDoc(12)]);
  await runCatalogJob({store: reference, source: detailFeedSource(), now: detailNow});

  const store = createMemoryCatalogStore();
  await seedDetail(store, [indexDoc(12)], {detailCoverageFrom: "2026-11-01T00:00:00.000Z",
    detailCheckedThrough: "2026-12-05T00:00:00.000Z", detailCoverageDay: {day: "2026-12-04", ok: true}});
  const expire = store.expireDetailShows;
  let calls = 0;
  store.expireDetailShows = async (...args) => {
    if (calls++ === 1) throw new Error("index read failed");
    return expire(...args);
  };
  const run = await runCatalogJob({store, source: detailFeedSource(), now: detailNow, detailChangeInvalidation: true});
  assert.deepEqual(run.detailChanges, {pagesChecked: 2, matched: 1, failures: 1});
  assert.equal(run.errors.length, 0);
  const control = store.readDocument(CONTROL);
  const referenceControl = reference.readDocument(CONTROL);
  for (const field of ["feed", "feedCurrent", "feedHealthyThrough"]) {
    assert.deepEqual(control[field], referenceControl[field], field);
  }
  // Page 2 of the day wasn't looked up, so the day can't be vouched for: the
  // earlier coverage run ends rather than leaping past the hole.
  assert.equal(control.detailCheckedThrough, null);
  assert.equal(control.detailCoverageFrom, null);
});

test("only IDs on pages actually read are flagged", async () => {
  const store = createMemoryCatalogStore();
  await seedDetail(store, [indexDoc(11), indexDoc(13)]);
  const source = detailFeedSource();
  // Five remaining requests allow one feed page this run.
  source.remainingRequests = 5;
  const run = await runCatalogJob({store, source, now: detailNow, detailChangeInvalidation: true});
  assert.deepEqual(source.calls.filter(call => call.page), [{startDate: detailDay, page: 1}]);
  assert.equal(run.detailChanges.pagesChecked, 1);
  assert.equal(store.readDocument(detailShowPath(11)).changedAt, dayEnd);
  assert.equal(store.readDocument(detailShowPath(13)).changedAt, undefined);
  // The day isn't finished, so coverage doesn't move.
  assert.equal(store.readDocument(CONTROL).detailCheckedThrough, null);
});

test("a later recorded changedAt is never moved earlier", async () => {
  const store = createMemoryCatalogStore();
  await seedDetail(store, [indexDoc(12, {changedAt: dayEnd + 1})]);
  await runCatalogJob({store, source: detailFeedSource(), now: detailNow, detailChangeInvalidation: true});
  assert.equal(store.readDocument(detailShowPath(12)).changedAt, dayEnd + 1);
});

test("a change on today's open page is dated no later than the run", () => {
  assert.equal(detailChangedAt("2026-12-06", detailNow), Date.parse(detailNow));
  assert.equal(detailChangedAt(detailDay, detailNow), dayEnd);
});

test("detail coverage extends only over contiguous whole days read cleanly", () => {
  const empty = {from: null, through: null, day: null, ok: false};
  const D = "2026-12-04";
  const E = "2026-12-05";
  const start = day => new Date(Date.parse(day)).toISOString();
  const end = day => new Date(Date.parse(day) + 86400000).toISOString();
  // A clean day from page 1 starts a run.
  let state = nextDetailCoverage(empty, {day: D, page: 1, restarted: false, ok: true, dayDone: false});
  state = nextDetailCoverage(state, {day: D, page: 2, restarted: false, ok: true, dayDone: true});
  assert.deepEqual([state.from, state.through], [start(D), end(D)]);
  // The next clean day extends it.
  state = nextDetailCoverage(state, {day: E, page: 1, restarted: false, ok: true, dayDone: true});
  assert.deepEqual([state.from, state.through], [start(D), end(E)]);
  // A skipped day starts a new run.
  const later = nextDetailCoverage(state, {day: "2026-12-07", page: 1, restarted: false, ok: true, dayDone: true});
  assert.deepEqual([later.from, later.through], ["2026-12-07T00:00:00.000Z", "2026-12-08T00:00:00.000Z"]);
  // A failed page ends the run, even if later pages succeed.
  let broken = nextDetailCoverage(state, {day: "2026-12-06", page: 1, restarted: false, ok: false, dayDone: false});
  broken = nextDetailCoverage(broken, {day: "2026-12-06", page: 2, restarted: false, ok: true, dayDone: true});
  assert.deepEqual([broken.from, broken.through], [null, null]);
  // Tracking that begins mid-day can't vouch for the day.
  const midday = nextDetailCoverage(empty, {day: D, page: 3, restarted: false, ok: true, dayDone: true});
  assert.deepEqual([midday.from, midday.through], [null, null]);
  // A replay of a troubled day keeps the trouble; a fresh re-read from page 1 clears it.
  let replay = nextDetailCoverage(empty, {day: D, page: 1, restarted: false, ok: false, dayDone: false});
  replay = nextDetailCoverage(replay, {day: D, page: 1, restarted: true, ok: true, dayDone: true});
  assert.deepEqual([replay.from, replay.through], [null, null]);
  let reread = nextDetailCoverage(empty, {day: D, page: 1, restarted: false, ok: false, dayDone: false});
  reread = nextDetailCoverage(reread, {day: D, page: 1, restarted: false, ok: true, dayDone: true});
  assert.deepEqual([reread.from, reread.through], [start(D), end(D)]);
});

test("a contradictory page breaks detail coverage for its day", async () => {
  const store = createMemoryCatalogStore();
  await seedDetail(store, [indexDoc(12)], {detailCoverageFrom: "2026-11-01T00:00:00.000Z",
    detailCheckedThrough: "2026-12-05T00:00:00.000Z", detailCoverageDay: {day: "2026-12-04", ok: true}});
  const source = detailFeedSource();
  const clean = source.listChanges.bind(source);
  let first = true;
  source.listChanges = async window => {
    const data = await clean(window);
    // The first read of page 2 claims different totals, forcing a replay.
    if (window.page === 2 && first) {
      first = false;
      return {...data, total_pages: 3};
    }
    return data;
  };
  const run = await runCatalogJob({store, source, now: detailNow, detailChangeInvalidation: true});
  const control = store.readDocument(CONTROL);
  // The day was replayed after changed totals; edits may have been lost.
  assert.ok(run.changeGaps >= 1);
  assert.equal(control.detailCheckedThrough, null);
  assert.equal(control.detailCoverageFrom, null);
  // Its IDs were still flagged.
  assert.equal(store.readDocument(detailShowPath(12)).changedAt, dayEnd);
});

// ---- Show Detail change invalidation: revision 3 hardening ---

const pagesOf = (count, first = 1000) => Array.from({length: count}, (_, i) => [first + i * 2, first + i * 2 + 1]);
const coverageOf = store => {
  const control = store.readDocument(CONTROL);
  return {from: control.detailCoverageFrom, through: control.detailCheckedThrough, day: control.detailCoverageDay};
};

// Wraps every store method to record its name and arguments, with lease
// tokens normalized, so two runs can be compared call for call.
function recordStore(store) {
  const log = [];
  const uuid = /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/g;
  for (const [name, value] of Object.entries(store)) {
    if (typeof value !== "function" || name === "readDocument") continue;
    store[name] = async (...args) => {
      log.push(JSON.parse(JSON.stringify([name, args]).replace(uuid, "TOKEN")));
      return value.apply(store, args);
    };
  }
  return log;
}

test("detail coverage survives a day split across two runs by the 12-page feed limit", async () => {
  const store = createMemoryCatalogStore();
  // 14 pages for the closed day; the run reads at most 12 feed pages.
  const source = detailFeedSource({[detailDay]: pagesOf(14)});
  await seedDetail(store, [indexDoc(1000), indexDoc(1027)], {detailCoverageFrom: "2026-11-20T00:00:00.000Z",
    detailCheckedThrough: "2026-12-05T00:00:00.000Z", detailCoverageDay: {day: "2026-12-04", ok: true}});
  const first = await runCatalogJob({store, source, now: detailNow, detailChangeInvalidation: true});
  assert.equal(first.detailChanges.pagesChecked, 12);
  assert.deepEqual(source.calls.at(-1), {startDate: detailDay, page: 12});
  // Mid-day: the earlier run is kept, the day is tracked as clean so far.
  assert.deepEqual(coverageOf(store), {from: "2026-11-20T00:00:00.000Z", through: "2026-12-05T00:00:00.000Z",
    day: {day: detailDay, ok: true, next: 13}});
  assert.equal(store.readDocument(detailShowPath(1000)).changedAt, dayEnd);
  assert.equal(store.readDocument(detailShowPath(1027)).changedAt, undefined, "page 14 not read yet");

  const second = await runCatalogJob({store, source, now: "2026-12-06T18:00:00.000Z", detailChangeInvalidation: true});
  // Pages 13 and 14 of the day, then today's single page.
  assert.deepEqual(source.calls.slice(12), [{startDate: detailDay, page: 13}, {startDate: detailDay, page: 14},
    {startDate: "2026-12-06", page: 1}]);
  assert.equal(second.detailChanges.pagesChecked, 3);
  assert.equal(store.readDocument(detailShowPath(1027)).changedAt, dayEnd);
  // The run continues across the split day.
  assert.deepEqual(coverageOf(store), {from: "2026-11-20T00:00:00.000Z", through: "2026-12-06T00:00:00.000Z",
    day: {day: "2026-12-06", ok: true, next: 2}});
});

test("detail coverage survives a day split by the run's time budget", async () => {
  const realNow = performance.now;
  let clock = 0;
  performance.now = () => clock;
  try {
    const store = createMemoryCatalogStore();
    const source = detailFeedSource({[detailDay]: pagesOf(4)});
    const list = source.listChanges.bind(source);
    source.listChanges = async window => {
      const data = await list(window);
      // The 480 s budget runs out while page 2 is read.
      if (window.page === 2 && clock === 0) clock = 480001;
      return data;
    };
    await seedDetail(store, [], {detailCoverageFrom: "2026-11-20T00:00:00.000Z",
      detailCheckedThrough: "2026-12-05T00:00:00.000Z", detailCoverageDay: {day: "2026-12-04", ok: true}});
    await runCatalogJob({store, source, now: detailNow, detailChangeInvalidation: true});
    assert.deepEqual(source.calls.map(call => call.page), [1, 2]);
    assert.equal(coverageOf(store).through, "2026-12-05T00:00:00.000Z");
    clock = 0;
    performance.now = () => clock;
    await runCatalogJob({store, source, now: "2026-12-06T18:00:00.000Z", detailChangeInvalidation: true});
    assert.deepEqual(source.calls.map(call => call.page), [1, 2, 3, 4, 1]);
    assert.deepEqual(coverageOf(store), {from: "2026-11-20T00:00:00.000Z", through: "2026-12-06T00:00:00.000Z",
      day: {day: "2026-12-06", ok: true, next: 2}});
  } finally {
    performance.now = realNow;
  }
});

test("a run that crashes mid-day keeps the pages it checkpointed, and the next run completes the day", async () => {
  const store = createMemoryCatalogStore();
  const source = detailFeedSource({[detailDay]: pagesOf(3)});
  const list = source.listChanges.bind(source);
  let crash = true;
  source.listChanges = async window => {
    if (window.page === 2 && crash) {
      crash = false;
      throw new Error("socket hang up");
    }
    return list(window);
  };
  await seedDetail(store, [indexDoc(1000)], {detailCoverageFrom: "2026-11-20T00:00:00.000Z",
    detailCheckedThrough: "2026-12-05T00:00:00.000Z", detailCoverageDay: {day: "2026-12-04", ok: true}});
  const first = await runCatalogJob({store, source, now: detailNow, detailChangeInvalidation: true});
  assert.ok(first.errors.includes("Change feed unavailable"));
  assert.deepEqual(first.detailChanges, {pagesChecked: 1, matched: 1, failures: 0});
  assert.deepEqual(store.readDocument(CONTROL).feed.page, 2);
  assert.deepEqual(coverageOf(store).day, {day: detailDay, ok: true, next: 2});
  assert.equal(coverageOf(store).through, "2026-12-05T00:00:00.000Z");
  await runCatalogJob({store, source, now: "2026-12-06T18:00:00.000Z", detailChangeInvalidation: true});
  assert.equal(coverageOf(store).from, "2026-11-20T00:00:00.000Z");
  assert.equal(coverageOf(store).through, "2026-12-06T00:00:00.000Z");
});

test("a checkpoint that fails after the lookup re-reads the page and keeps coverage honest", async () => {
  const store = createMemoryCatalogStore();
  const source = detailFeedSource({[detailDay]: pagesOf(2)});
  await seedDetail(store, [indexDoc(1002)]);
  const apply = store.apply.bind(store);
  let failed = false;
  store.apply = async (token, writes) => {
    const control = writes.find(([path]) => path === CONTROL)?.[1];
    if (!failed && control?.feed?.page === 2 && control.feed.day === detailDay) {
      failed = true;
      throw new Error("commit failed");
    }
    return apply(token, writes);
  };
  await runCatalogJob({store, source, now: detailNow, detailChangeInvalidation: true});
  assert.ok(failed, "precondition: page 1's checkpoint failed");
  // Nothing about the day was recorded; the lookup alone may already have run.
  assert.deepEqual(coverageOf(store), {from: undefined, through: undefined, day: undefined});
  await runCatalogJob({store, source, now: "2026-12-06T18:00:00.000Z", detailChangeInvalidation: true});
  assert.equal(store.readDocument(detailShowPath(1002)).changedAt, dayEnd);
  assert.deepEqual([coverageOf(store).from, coverageOf(store).through],
    ["2026-12-05T00:00:00.000Z", "2026-12-06T00:00:00.000Z"]);
});

test("detail coverage across four runs: extend, extend, break on a failed lookup, restart", async () => {
  const store = createMemoryCatalogStore();
  const days = {"2026-12-01": [[1]], "2026-12-02": [[2]], "2026-12-03": [[3], [4]], "2026-12-04": [[5]]};
  const source = detailFeedSource(days);
  const {token} = await store.acquire("2026-11-30T00:00:00.000Z");
  await store.apply(token, [[CONTROL, {feed: {day: "2026-12-01", page: 1, open: false}, scanDone: true,
    token: null, leaseUntil: null}]]);
  const expire = store.expireDetailShows;
  let failDay = null;
  let lookupDay = null;
  store.expireDetailShows = async (...args) => {
    if (lookupDay === failDay) throw new Error("index unavailable");
    return expire(...args);
  };
  const list = source.listChanges.bind(source);
  // One closed day per run: today is the day after the one being read.
  source.listChanges = async window => {
    lookupDay = window.startDate;
    return list(window);
  };
  const runOn = async (today, fail = null) => {
    failDay = fail;
    return runCatalogJob({store, source, now: today + "T12:00:00.000Z", detailChangeInvalidation: true});
  };
  await runOn("2026-12-02");
  assert.deepEqual([coverageOf(store).from, coverageOf(store).through], ["2026-12-01T00:00:00.000Z", "2026-12-02T00:00:00.000Z"]);
  await runOn("2026-12-03");
  assert.deepEqual([coverageOf(store).from, coverageOf(store).through], ["2026-12-01T00:00:00.000Z", "2026-12-03T00:00:00.000Z"]);
  // Day 3's second page lookup fails: the run breaks, and nothing is vouched.
  const broken = await runOn("2026-12-04", "2026-12-03");
  assert.equal(broken.detailChanges.failures, 2);
  assert.deepEqual([coverageOf(store).from, coverageOf(store).through], [null, null]);
  await runOn("2026-12-05");
  assert.deepEqual([coverageOf(store).from, coverageOf(store).through], ["2026-12-04T00:00:00.000Z", "2026-12-05T00:00:00.000Z"]);
});

test("a change on today's open page is flagged at the run time and never advances coverage", async () => {
  const store = createMemoryCatalogStore();
  const source = detailFeedSource({"2026-12-06": [[77]]});
  const {token} = await store.acquire("2026-12-01T00:00:00.000Z");
  await store.apply(token, [indexDoc(77), [CONTROL, {feed: {day: "2026-12-06", page: 1, open: true}, scanDone: true,
    detailCoverageFrom: "2026-11-20T00:00:00.000Z", detailCheckedThrough: "2026-12-06T00:00:00.000Z",
    detailCoverageDay: {day: detailDay, ok: true}, token: null, leaseUntil: null}]]);
  await runCatalogJob({store, source, now: detailNow, detailChangeInvalidation: true});
  assert.equal(store.readDocument(detailShowPath(77)).changedAt, Date.parse(detailNow));
  assert.deepEqual(coverageOf(store), {from: "2026-11-20T00:00:00.000Z", through: "2026-12-06T00:00:00.000Z",
    day: {day: "2026-12-06", ok: true, next: 2}});
});

test("a page with invalid rows still flags its valid IDs, deduplicated, and can't advance coverage", async () => {
  const store = createMemoryCatalogStore();
  const source = detailFeedSource();
  source.listChanges = async ({startDate, page}) => {
    source.calls.push({startDate, page});
    source.remainingRequests--;
    source.requestCount++;
    if (startDate !== detailDay) return {page, total_pages: 1, total_results: 0, results: []};
    return {page: 1, total_pages: 1, total_results: 7,
      results: [{id: 12}, {id: 12}, {id: -1}, {id: "13"}, null, {id: 1.5}, {id: 14}]};
  };
  await seedDetail(store, [indexDoc(12)], {detailCoverageFrom: "2026-11-20T00:00:00.000Z",
    detailCheckedThrough: "2026-12-05T00:00:00.000Z", detailCoverageDay: {day: "2026-12-04", ok: true}});
  const seen = [];
  const expire = store.expireDetailShows;
  store.expireDetailShows = async (token, ids, changedAt) => {
    seen.push({ids, changedAt});
    return expire(token, ids, changedAt);
  };
  const run = await runCatalogJob({store, source, now: detailNow, detailChangeInvalidation: true});
  // The invalid page is read, replayed once, then abandoned: each read is looked up.
  assert.equal(run.changeFeedDiagnostic.reason, "invalid_page");
  assert.ok(seen.length >= 1);
  for (const lookup of seen.filter((_, i) => source.calls[i]?.startDate === detailDay)) {
    assert.deepEqual(lookup, {ids: [12, 14], changedAt: Date.parse("2026-12-06T00:00:00Z")});
  }
  assert.equal(store.readDocument(detailShowPath(12)).changedAt, Date.parse("2026-12-06T00:00:00Z"));
  // The abandoned day never completes, so the earlier run stays where it was:
  // it vouches up to the start of that day, not past it.
  assert.deepEqual([coverageOf(store).from, coverageOf(store).through],
    ["2026-11-20T00:00:00.000Z", "2026-12-05T00:00:00.000Z"]);
  assert.equal(store.readDocument(CONTROL).feed.day, "2026-12-06", "the cursor moved on to today");
  // The next day completes 2026-12-06 cleanly: a new run starts there instead of leaping the hole.
  await runCatalogJob({store, source, now: "2026-12-07T12:00:00.000Z", detailChangeInvalidation: true});
  assert.deepEqual([coverageOf(store).from, coverageOf(store).through],
    ["2026-12-06T00:00:00.000Z", "2026-12-07T00:00:00.000Z"]);
});

test("a lookup that throws on every page fails no run and changes neither TMDB calls nor show work", async () => {
  const reference = createMemoryCatalogStore();
  await seedDetail(reference, [indexDoc(12)]);
  const referenceSource = detailFeedSource();
  const off = await runCatalogJob({store: reference, source: referenceSource, now: detailNow});

  const store = createMemoryCatalogStore();
  await seedDetail(store, [indexDoc(12)], {detailCoverageFrom: "2026-11-20T00:00:00.000Z",
    detailCheckedThrough: "2026-12-05T00:00:00.000Z", detailCoverageDay: {day: "2026-12-04", ok: true}});
  store.expireDetailShows = async () => { throw new Error("index unavailable"); };
  const source = detailFeedSource();
  const run = await runCatalogJob({store, source, now: detailNow, detailChangeInvalidation: true});
  assert.deepEqual(run.detailChanges, {pagesChecked: 0, matched: 0, failures: 3});
  assert.deepEqual(source.calls, referenceSource.calls);
  const {detailChanges: _d, ...rest} = run;
  assert.deepEqual(rest, off);
  assert.deepEqual([coverageOf(store).from, coverageOf(store).through], [null, null]);
  assert.equal(store.readDocument(detailShowPath(12)).changedAt, undefined);
  assert.equal(store.readDocument(CONTROL).token, null, "the lease is released");
});

test("flag off is identical to the flag omitted, call for call, and never touches the index", async () => {
  const runs = [];
  for (const options of [{}, {detailChangeInvalidation: false}]) {
    const store = createMemoryCatalogStore();
    await seedDetail(store, [indexDoc(12), indexDoc(14, {changedAt: 5})]);
    const log = recordStore(store);
    const source = detailFeedSource({[detailDay]: [[11, 12], [13, 14]], "2026-12-06": [[12]]});
    const report = await runCatalogJob({store, source, now: detailNow, ...options});
    runs.push({log, calls: source.calls, report, control: store.readDocument(CONTROL),
      index: [12, 14].map(id => store.readDocument(detailShowPath(id)))});
  }
  assert.deepEqual(runs[1], runs[0]);
  const [{log, report, control, index}] = runs;
  assert.equal(log.some(([name]) => name === "expireDetailShows"), false);
  assert.equal(JSON.stringify(log).includes("detail"), false, "no detail field in any store call");
  assert.equal("detailChanges" in report, false);
  for (const field of ["detailCoverageFrom", "detailCheckedThrough", "detailCoverageDay"]) assert.equal(field in control, false);
  assert.deepEqual(index, [indexDoc(12)[1], indexDoc(14, {changedAt: 5})[1]]);
});

test("flag on differs from flag off only by the lookups, the coverage fields and the report key", async () => {
  const runs = {};
  for (const flag of [false, true]) {
    const store = createMemoryCatalogStore();
    await seedDetail(store, [indexDoc(12)]);
    const log = recordStore(store);
    const source = detailFeedSource({[detailDay]: [[11, 12], [13, 14]], "2026-12-06": [[12]]});
    const report = await runCatalogJob({store, source, now: detailNow, detailChangeInvalidation: flag});
    runs[flag] = {log, calls: source.calls, report, requests: source.requestCount};
  }
  const strip = log => log.filter(([name]) => name !== "expireDetailShows").map(([name, args]) =>
    [name, JSON.parse(JSON.stringify(args, (key, value) => (/^detail(CoverageFrom|CheckedThrough|CoverageDay)$/.test(key) ?
      undefined : value)))]);
  assert.deepEqual(strip(runs.true.log), strip(runs.false.log));
  assert.deepEqual(runs.true.calls, runs.false.calls);
  assert.equal(runs.true.requests, runs.false.requests);
  const {detailChanges, ...rest} = runs.true.report;
  assert.deepEqual(rest, runs.false.report);
  assert.deepEqual(detailChanges, {pagesChecked: 3, matched: 2, failures: 0});
  assert.equal(runs.true.log.filter(([name]) => name === "expireDetailShows").length, 3);
});

test("detailChangeInvalidation must be a boolean", async () => {
  const store = createMemoryCatalogStore();
  for (const value of ["true", 1, null]) {
    await assert.rejects(runCatalogJob({store, source: detailFeedSource(), now: detailNow, detailChangeInvalidation: value}),
      /detailChangeInvalidation must be a boolean/);
  }
});

test("nextDetailCoverage: a replayed day stays broken even when every later page is clean", () => {
  const start = {from: "2026-11-01T00:00:00.000Z", through: "2026-12-04T00:00:00.000Z", day: "2026-12-03", ok: true};
  // Page 1 clean, then a replay from page 1 (restarted) after a contradiction.
  let state = nextDetailCoverage(start, {day: "2026-12-04", page: 1, restarted: false, ok: true, dayDone: false});
  state = nextDetailCoverage(state, {day: "2026-12-04", page: 2, restarted: false, ok: false, dayDone: false});
  state = nextDetailCoverage(state, {day: "2026-12-04", page: 1, restarted: true, ok: true, dayDone: false});
  state = nextDetailCoverage(state, {day: "2026-12-04", page: 2, restarted: true, ok: true, dayDone: true});
  assert.deepEqual(state, {from: null, through: null, day: "2026-12-04", ok: false, next: 3});
  // A clean day after the break starts a new run at that day.
  state = nextDetailCoverage(state, {day: "2026-12-05", page: 1, restarted: false, ok: true, dayDone: true});
  assert.deepEqual(state, {from: "2026-12-05T00:00:00.000Z", through: "2026-12-06T00:00:00.000Z", day: "2026-12-05",
    ok: true, next: 2});
  // Without dayDone nothing moves, even for a clean page.
  const open = nextDetailCoverage(start, {day: "2026-12-04", page: 1, restarted: false, ok: true, dayDone: false});
  assert.deepEqual([open.from, open.through], [start.from, start.through]);
  // A clean contiguous day extends; a day already counted (through past its start) restarts at that day.
  const extended = nextDetailCoverage(start, {day: "2026-12-04", page: 1, restarted: false, ok: true, dayDone: true});
  assert.deepEqual([extended.from, extended.through], ["2026-11-01T00:00:00.000Z", "2026-12-05T00:00:00.000Z"]);
  const replayedEarlier = nextDetailCoverage(start, {day: "2026-12-02", page: 1, restarted: false, ok: true, dayDone: true});
  assert.deepEqual([replayedEarlier.from, replayedEarlier.through], ["2026-12-02T00:00:00.000Z", "2026-12-03T00:00:00.000Z"]);
});

test("detailChangedAt is the end of the listed UTC day, capped at the run time", () => {
  assert.equal(detailChangedAt("2026-12-05", "2026-12-06T12:00:00.000Z"), Date.parse("2026-12-06T00:00:00.000Z"));
  assert.equal(detailChangedAt("2026-12-05", "2026-12-06T00:00:00.000Z"), Date.parse("2026-12-06T00:00:00.000Z"));
  assert.equal(detailChangedAt("2026-12-05", "2026-12-05T23:59:59.999Z"), Date.parse("2026-12-05T23:59:59.999Z"));
  assert.equal(detailChangedAt("2026-02-28", "2026-03-10T00:00:00.000Z"), Date.parse("2026-03-01T00:00:00.000Z"));
});

// ---- Phase 1b review fixes: page continuity ---------------------------------

test("nextDetailCoverage continues a day only from the page after the last one checked", () => {
  const start = {from: "2026-11-01T00:00:00.000Z", through: "2026-12-05T00:00:00.000Z", day: "2026-12-04", ok: true,
    next: 2};
  let state = nextDetailCoverage(start, {day: "2026-12-05", page: 1, restarted: false, ok: true, dayDone: false});
  assert.deepEqual([state.ok, state.next], [true, 2]);
  state = nextDetailCoverage(state, {day: "2026-12-05", page: 2, restarted: false, ok: true, dayDone: false});
  assert.deepEqual([state.ok, state.next], [true, 3]);
  // Page 3 checked elsewhere (tracking off): page 4 is not the expected page.
  const gap = nextDetailCoverage(state, {day: "2026-12-05", page: 4, restarted: false, ok: true, dayDone: true});
  assert.deepEqual(gap, {from: null, through: null, day: "2026-12-05", ok: false, next: 5});
  // The same page again is not a continuation either.
  const repeat = nextDetailCoverage(state, {day: "2026-12-05", page: 2, restarted: false, ok: true, dayDone: true});
  assert.equal(repeat.ok, false);
  // A legacy state with no `next` can't vouch for a continuation.
  const legacy = nextDetailCoverage({...state, next: null}, {day: "2026-12-05", page: 3, restarted: false, ok: true,
    dayDone: true});
  assert.equal(legacy.ok, false);
  const continued = nextDetailCoverage(state, {day: "2026-12-05", page: 3, restarted: false, ok: true, dayDone: true});
  assert.deepEqual(continued, {from: "2026-11-01T00:00:00.000Z", through: "2026-12-06T00:00:00.000Z",
    day: "2026-12-05", ok: true, next: 4});
});

test("nextDetailCoverage: a restarted page 1 on a new day can't start the day clean", () => {
  const start = {from: "2026-11-01T00:00:00.000Z", through: "2026-12-05T00:00:00.000Z", day: "2026-12-04", ok: true,
    next: 3};
  const state = nextDetailCoverage(start, {day: "2026-12-05", page: 1, restarted: true, ok: true, dayDone: true});
  assert.deepEqual(state, {from: null, through: null, day: "2026-12-05", ok: false, next: 2});
});

test("flag on for pages 1-12, off for 13-15 and on again from 16 doesn't count the day as covered", async () => {
  const store = createMemoryCatalogStore();
  const source = detailFeedSource({[detailDay]: pagesOf(18)});
  await seedDetail(store, [indexDoc(1024), indexDoc(1030)], {detailCoverageFrom: "2026-11-20T00:00:00.000Z",
    detailCheckedThrough: "2026-12-05T00:00:00.000Z", detailCoverageDay: {day: "2026-12-04", ok: true, next: 3}});
  const first = await runCatalogJob({store, source, now: detailNow, detailChangeInvalidation: true});
  assert.equal(first.detailChanges.pagesChecked, 12);
  assert.deepEqual(coverageOf(store).day, {day: detailDay, ok: true, next: 13});
  // Three runs with the flag off, one feed page each (5 requests leave room for one page).
  for (const hour of [13, 14, 15]) {
    source.remainingRequests = 5;
    await runCatalogJob({store, source, now: `2026-12-06T${hour}:00:00.000Z`});
  }
  assert.deepEqual(source.calls.slice(12).map(call => call.page), [13, 14, 15]);
  assert.equal(store.readDocument(detailShowPath(1024)).changedAt, undefined, "page 13 was read with the flag off");
  assert.deepEqual(coverageOf(store).day, {day: detailDay, ok: true, next: 13});
  source.remainingRequests = 100;
  const last = await runCatalogJob({store, source, now: "2026-12-06T18:00:00.000Z", detailChangeInvalidation: true});
  assert.deepEqual(source.calls.slice(15).map(call => [call.startDate, call.page]),
    [[detailDay, 16], [detailDay, 17], [detailDay, 18], ["2026-12-06", 1]]);
  assert.equal(last.detailChanges.pagesChecked, 4);
  assert.equal(store.readDocument(detailShowPath(1030)).changedAt, dayEnd, "page 16 was checked");
  const coverage = coverageOf(store);
  assert.equal(coverage.from, null);
  assert.equal(coverage.through, null);
});

test("a run that resumes a restarted replay on a new coverage day doesn't extend coverage", async () => {
  const store = createMemoryCatalogStore();
  const source = detailFeedSource();
  await seedDetail(store, [indexDoc(12)], {
    feed: {day: detailDay, page: 1, open: false, restarted: true, restartedAt: "2026-12-06T06:00:00.000Z"},
    detailCoverageFrom: "2026-11-20T00:00:00.000Z", detailCheckedThrough: "2026-12-05T00:00:00.000Z",
    detailCoverageDay: {day: "2026-12-04", ok: true, next: 2}});
  const run = await runCatalogJob({store, source, now: detailNow, detailChangeInvalidation: true});
  assert.equal(run.detailChanges.failures, 0);
  assert.equal(store.readDocument(detailShowPath(12)).changedAt, dayEnd);
  const coverage = coverageOf(store);
  assert.equal(coverage.through, null);
  assert.equal(coverage.from, null);
});

// ---- Per-run caps: request budget and show cap -------------------------------
// These drive the real source adapter over a fake TMDB, with the development
// caps from the settings table.

const projects = require("../catalog-projects");
const devCaps = projects.projectSettings(projects.DEV_PROJECT);
const showIDOf = url => Number(/^\/3\/tv\/(\d+)/.exec(url.pathname)?.[1]);

// The real createCatalogSource over a fake TMDB. The change feed lists
// `changed` on one page, the ranking is empty, a genre page lists `genre`, and
// `route(url)` answers every show, season and per-show history request with a
// body, or with a number for an HTTP error.
function fakeTMDB({requestLimit, changed = [], genre = [], route = () => 404}) {
  const requests = [];
  const source = createCatalogSource({apiKey: "offline-fixture", requestLimit, fetchImpl: async url => {
    requests.push(url);
    const path = url.pathname;
    let body;
    if (path === "/3/tv/changes") {
      body = {page: Number(url.searchParams.get("page")), total_pages: 1, results: changed.map(id => ({id}))};
    } else if (["/3/trending/tv/week", "/3/tv/popular"].includes(path)) body = {results: []};
    else if (path === "/3/discover/tv") body = {page: 1, total_pages: 1, results: genre.map(id => ({id}))};
    else body = route(url);
    return typeof body === "number" ? fixtureResponse({}, body) : fixtureResponse(body);
  }});
  const paths = () => requests.map(url => url.pathname);
  return {source, requests, paths};
}

// Queue entries due an hour apart from 2026-11-01, oldest first.
const HOUR_MS = 60 * 60 * 1000;
const dueRows = ids => ids.map((id, i) =>
  [workPath(id), {dueAt: new Date(Date.parse("2026-11-01T00:00:00.000Z") + i * HOUR_MS).toISOString()}]);

test("AC3: with 61 due shows the job attempts 30 by default and 60 with titleLimit 60", async () => {
  for (const [options, attempted] of [[{}, 30], [{titleLimit: 60}, 60]]) {
    const store = await intakeStore({writes: dueRows(range(7001, 61))});
    // Unknown shows: each refresh fails after its one show request.
    const {source, paths} = fakeTMDB({requestLimit: devCaps.requests});
    const run = await runCatalogJob({store, source, now: capturedAt, ...options});
    assert.equal(run.attempted, attempted, JSON.stringify(options));
    assert.equal(run.failed, attempted);
    assertOutcomes(run, JSON.stringify(options));
    assert.equal(paths().filter(path => /^\/3\/tv\/\d+$/.test(path)).length, attempted);
  }
});

test("AC3: titleLimit 61 is rejected with \"between 1 and 60\" before the lease or any request", async () => {
  const store = await intakeStore({writes: dueRows(range(7001, 61))});
  const {source, requests} = fakeTMDB({requestLimit: devCaps.requests});
  for (const titleLimit of [61, 0, 30.5, "60"]) {
    await assert.rejects(runCatalogJob({store, source, now: capturedAt, titleLimit}),
      {message: "Catalog titleLimit must be between 1 and 60"}, String(titleLimit));
  }
  assert.equal(requests.length, 0);
  assert.equal((await store.readCampaign(CONTROL)).lastRun, undefined);
});

// Four aired seasons of two episodes each. The batch comes back without any of
// them, so each is then requested on its own: 6 requests for a first check.
const COSTLY_SEASONS = 4;
function costlyShow(url) {
  const id = showIDOf(url);
  const season = /\/season\/(\d+)$/.exec(url.pathname);
  if (season) {
    const number = Number(season[1]);
    return {id: id * 100 + number, season_number: number, episodes: [1, 2].map(episode =>
      ({id: id * 10000 + number * 100 + episode, show_id: id, season_number: number, episode_number: episode,
        air_date: "2020-01-0" + episode}))};
  }
  return {id, name: "Show " + id, status: "Ended", number_of_seasons: COSTLY_SEASONS,
    number_of_episodes: COSTLY_SEASONS * 2, next_episode_to_air: null,
    seasons: range(1, COSTLY_SEASONS).map(number =>
      ({id: id * 100 + number, season_number: number, episode_count: 2, air_date: "2020-01-01"}))};
}

test("AC4(a): 60 due shows needing more than 200 requests stop at exactly 200, before all 60 are attempted", async () => {
  const store = await intakeStore({writes: dueRows(range(7001, 60))});
  const {source, paths} = fakeTMDB({requestLimit: devCaps.requests, route: costlyShow});
  const run = await runCatalogJob({store, source, now: capturedAt, titleLimit: devCaps.titles});
  assert.equal(source.requestCount, 200);
  assert.ok(source.requestCount > 100);
  assert.equal(paths().length, 200);
  assert.equal(source.remainingRequests, 0);
  assert.ok(run.attempted < 60, String(run.attempted));
  // Every batch came back without its seasons, so each was then requested on
  // its own; the last show ran out of budget partway and waits for a later run.
  assert.ok(run.published > 0);
  assert.equal(run.missingAppendedSeasons, run.seasonBatchRequests * COSTLY_SEASONS);
  assert.equal(run.deferred, 1);
  assertOutcomes(run);
});

test("AC4(b): 25 changed shows and 65 backlog rows fill 20 change places and 40 backlog places", async () => {
  const changed = range(9001, 25);
  const backlog = range(7001, 65);
  // Changed shows are known but not yet due; the feed makes them due now.
  const store = await intakeStore({writes: [...parkedWork(changed), ...dueRows(backlog)]});
  const {source, paths} = fakeTMDB({requestLimit: devCaps.requests, changed});
  const run = await runCatalogJob({store, source, now: capturedAt, titleLimit: devCaps.titles});
  assert.equal(run.changeSlotsUsed, 20);
  assert.equal(run.attempted, 60);
  assertOutcomes(run);
  // A changed show starts with its history request, a backlog show with its
  // show request; each then fails on the fake's 404.
  const historyIDs = paths().filter(path => /^\/3\/tv\/\d+\/changes$/.test(path)).map(path => Number(path.split("/")[3]));
  const showIDs = paths().filter(path => /^\/3\/tv\/\d+$/.test(path)).map(path => Number(path.split("/")[3]));
  assert.deepEqual(historyIDs, range(9001, 20));
  // The 40 oldest backlog rows, in due order.
  assert.deepEqual([...showIDs].sort((a, b) => a - b), range(7001, 40));
  assert.equal(new Set(showIDs).size, 40);
});

test("AC4(c): with 60 due titles, all reached, a full queue alone does not stop intake", async () => {
  const store = await intakeStore({writes: dueRows(range(7001, 60))});
  const {source, paths} = fakeTMDB({requestLimit: devCaps.requests, genre: [arcane]});
  const run = await intakeRun(store, source, {titleLimit: devCaps.titles});
  assert.equal(run.attempted, 60);
  assert.equal(run.intake.dueCount, 60);
  assert.deepEqual(run.intake.backlogCauses, []);
  assert.equal(run.intake.ran, true);
  assert.ok(paths().includes("/3/discover/tv"));
  assert.equal((await store.readWork(arcane))?.dueAt, capturedAt.toISOString());
});

test("AC4(c): with 61 month-old due titles the one left over skips intake as overdue", async () => {
  const cursor = intakeCursor({next: 0});
  const store = await intakeStore({writes: dueRows(range(7001, 61)), control: {genreIntake: cursor}});
  const {source, paths} = fakeTMDB({requestLimit: devCaps.requests, genre: [arcane]});
  const run = await intakeRun(store, source, {titleLimit: devCaps.titles});
  assert.equal(run.attempted, 60);
  assert.equal(run.intake.ran, false);
  assert.equal(run.intake.skippedReason, "backlog");
  assert.deepEqual(run.intake.backlogCauses, ["overdue"]);
  assert.ok(!paths().includes("/3/discover/tv"));
  assert.deepEqual((await store.readCampaign(CONTROL)).genreIntake, cursor);
  assert.equal(await store.readWork(arcane), undefined);
});

test("AC4(c): with 59 due titles, all attempted, intake runs", async () => {
  const store = await intakeStore({writes: dueRows(range(7001, 59))});
  const {source, requests} = fakeTMDB({requestLimit: devCaps.requests, genre: [arcane]});
  const run = await intakeRun(store, source, {titleLimit: devCaps.titles});
  assert.equal(run.attempted, 59);
  assert.equal(run.deferred, 0);
  const genrePages = requests.filter(url => url.pathname === "/3/discover/tv");
  assert.deepEqual(genrePages.map(url => [url.searchParams.get("with_genres"), url.searchParams.get("page")]),
    [["10759", "1"]]);
  assert.equal(run.intake.ran, true);
  assert.equal((await store.readWork(arcane))?.dueAt, capturedAt.toISOString());
});

// ---- Intake backlog gate: late work and runs that ran short ----------------

const MINUTE_MS = 60 * 1000;
const beforeCapture = ms => new Date(capturedAt.getTime() - ms).toISOString();
// Due within the last hour, a minute apart: due, but not late.
const recentRows = ids => ids.map((id, i) => [workPath(id), {dueAt: beforeCapture((i + 1) * MINUTE_MS)}]);

// A finished show with LONG_SEASONS one-episode seasons: three batches, of
// which one turn takes two. Every other show is a 404.
const LONG_SEASONS = 41;
function longShowRoute(longID) {
  const season = number => ({id: longID * 100 + number, season_number: number, episodes: [{id: longID * 1000 + number,
    show_id: longID, season_number: number, episode_number: 1, air_date: "2020-01-01"}]});
  return url => {
    if (showIDOf(url) !== longID) return 404;
    const single = /\/season\/(\d+)$/.exec(url.pathname);
    if (single) return season(Number(single[1]));
    const body = {id: longID, name: "Show " + longID, status: "Ended", number_of_seasons: LONG_SEASONS,
      number_of_episodes: LONG_SEASONS, next_episode_to_air: null, seasons: range(1, LONG_SEASONS).map(number =>
        ({id: longID * 100 + number, season_number: number, episode_count: 1, air_date: "2020-01-01"}))};
    for (const number of appendedSeasons(url) ?? []) body["season/" + number] = season(number);
    return body;
  };
}

// Requests a run makes before its first refresh, measured on a copy.
async function requestsBeforeFirstShow(writes, firstID, options = {}) {
  const store = await intakeStore({writes});
  const {source, paths} = fakeTMDB({requestLimit: devCaps.requests, route: longShowRoute(firstID)});
  await intakeRun(store, source, options);
  const index = paths().indexOf("/3/tv/" + firstID);
  assert.ok(index > 0, "precondition: the probe reached show " + firstID);
  return index;
}

test("steady state: 60 due, none late, one long show paced by its batch limit, intake runs", async () => {
  const longID = 880002;
  // The long show is the oldest, 23 hours due; 59 more are due within the hour.
  const writes = [[workPath(longID), {dueAt: beforeCapture(23 * HOUR_MS)}], ...recentRows(range(7001, 59))];
  const store = await intakeStore({writes});
  const {source, paths} = fakeTMDB({requestLimit: devCaps.requests, genre: [arcane], route: longShowRoute(longID)});
  const run = await intakeRun(store, source, {titleLimit: devCaps.titles});
  assert.equal(run.attempted, 60);
  assert.equal(run.failed, 59);
  assert.equal(run.deferred, 1, "precondition: the long show is deferred");
  assertOutcomes(run);
  assert.equal(paths().filter(path => path === "/3/tv/" + longID).length, 3, "show and two batches, then paced");
  assert.ok(source.remainingRequests > 1, "precondition: requests remain");
  // The old gate skipped this run: a full queue and a deferral.
  assert.equal(run.intake.dueCount, devCaps.titles);
  assert.deepEqual(run.intake.backlogCauses, []);
  assert.equal(run.intake.overdueCount, 0);
  assert.equal(run.intake.skippedReason, null);
  assert.equal(run.intake.ran, true);
  assert.ok(paths().includes("/3/discover/tv"));
  assert.equal((await store.readWork(arcane))?.dueAt, capturedAt.toISOString());
});

test("work left 30 hours past due skips intake with the overdue cause and its count", async () => {
  // One title per run: the older is attempted, the 30-hour one is left late.
  const writes = [[workPath(7001), {dueAt: beforeCapture(31 * HOUR_MS)}],
    [workPath(7002), {dueAt: beforeCapture(30 * HOUR_MS)}]];
  const store = await intakeStore({writes});
  const source = new IntakeSource([], {"10759:1": {ids: [arcane], totalPages: 1, page: 1}});
  const run = await intakeRun(store, source, {titleLimit: 1});
  assert.equal(run.attempted, 1);
  assert.equal(run.intake.ran, false);
  assert.equal(run.intake.skippedReason, "backlog");
  assert.deepEqual(run.intake.backlogCauses, ["overdue"]);
  assert.equal(run.intake.overdueCount, 1);
  assert.equal(run.intake.dueCount, 1);
  assert.deepEqual(source.genreCalls, []);
  assert.equal(await store.readWork(arcane), undefined);
});

test("work exactly 24 hours past due is late; 23 hours is not", async () => {
  for (const [hours, late] of [[24, true], [23, false]]) {
    const writes = [[workPath(7001), {dueAt: beforeCapture(40 * HOUR_MS)}],
      [workPath(7002), {dueAt: beforeCapture(hours * HOUR_MS)}]];
    const store = await intakeStore({writes});
    const source = new IntakeSource([], {"10759:1": {ids: [arcane], totalPages: 1, page: 1}});
    const run = await intakeRun(store, source, {titleLimit: 1});
    assert.equal(run.intake.ran, !late, String(hours));
    assert.deepEqual(run.intake.backlogCauses, late ? ["overdue"] : [], String(hours));
    assert.equal(run.intake.overdueCount, late ? 1 : 0, String(hours));
  }
});

test("a show deferred because the request budget ran out skips intake with the budget cause", async () => {
  const longID = 880003;
  const writes = [[workPath(longID), {dueAt: beforeCapture(HOUR_MS)}]];
  // Enough for the run's first requests, the show and one batch.
  const requestLimit = await requestsBeforeFirstShow(writes, longID) + 2;
  const store = await intakeStore({writes});
  const {source, paths} = fakeTMDB({requestLimit, genre: [arcane], route: longShowRoute(longID)});
  const run = await intakeRun(store, source);
  assert.equal(source.remainingRequests, 0);
  assert.equal(run.attempted, 1);
  assert.equal(run.deferred, 1);
  assertOutcomes(run);
  assert.equal(run.intake.ran, false);
  assert.equal(run.intake.skippedReason, "backlog");
  assert.deepEqual(run.intake.backlogCauses, ["deferred_requests"]);
  assert.equal(run.intake.overdueCount, 0);
  assert.ok(!paths().includes("/3/discover/tv"));
});

test("selected titles the budget never reached skip intake with not_attempted", async () => {
  const writes = recentRows(range(7001, 10));
  // Enough for the run's first requests and three 404 shows.
  const requestLimit = await requestsBeforeFirstShow([[workPath(880004), {dueAt: beforeCapture(2 * HOUR_MS)}],
    ...writes], 880004) + 3;
  const store = await intakeStore({writes});
  const {source} = fakeTMDB({requestLimit, genre: [arcane]});
  const run = await intakeRun(store, source);
  assert.equal(run.attempted, 3);
  assert.equal(run.deferred, 0);
  assertOutcomes(run);
  assert.equal(run.intake.skippedReason, "backlog");
  assert.deepEqual(run.intake.backlogCauses, ["not_attempted"]);
  assert.equal(run.intake.overdueCount, 0);
});

test("a failed or invalid overdue count skips intake as count_failed and the run still publishes", async () => {
  const failing = await intakeStore({dueCountError: new Error("aggregate unavailable")});
  const invalid = await intakeStore();
  invalid.countDue = async () => -1;
  for (const [name, store] of [["thrown", failing], ["invalid", invalid]]) {
    const source = new IntakeSource([breakingBad], {"10759:1": {ids: [arcane], totalPages: 1, page: 1}});
    const run = await intakeRun(store, source, {publishBrowse: true});
    assert.equal(run.intake.ran, false, name);
    assert.equal(run.intake.skippedReason, "backlog", name);
    assert.deepEqual(run.intake.backlogCauses, ["count_failed"], name);
    assert.equal(run.intake.overdueCount, null, name);
    assert.deepEqual(run.errors, ["Overdue count unavailable"], name);
    assert.deepEqual(source.genreCalls, [], name);
    assert.equal(run.published, 1, name);
    assert.equal(run.browseCatalog.status, "published", name);
    assert.ok(store.readDiscoverPage(), name);
    const control = await store.readCampaign(CONTROL);
    assert.equal(control.lastRun, capturedAt.toISOString(), name);
    assert.equal(control.token, null, name);
  }
});

test("without genre intake the overdue count is never read", async () => {
  const store = await intakeStore({dueCountError: new Error("aggregate unavailable")});
  const source = new IntakeSource([breakingBad]);
  const run = await runCatalogJob({store, source, now: capturedAt, admissionThreshold: 950});
  assert.deepEqual(run.errors, []);
  assert.ok(!("intake" in run));
});

test("a parked show waiting for its recheck is not late work and does not hold intake back", async () => {
  // Parked 40 days ago, rechecked 10 days ago, next recheck in 20 days.
  const writes = [[workPath(7001), {dueAt: hoursAfterCapture(20 * 24).toISOString(), failures: 3,
    parkedAt: beforeCapture(40 * 24 * HOUR_MS), parkedReason: "not_found"}]];
  const store = await intakeStore({writes});
  const source = new IntakeSource([], {"10759:1": {ids: [arcane], totalPages: 1, page: 1}});
  const run = await intakeRun(store, source);
  assert.equal(run.attempted, 0);
  assert.equal(run.intake.overdueCount, 0);
  assert.deepEqual(run.intake.backlogCauses, []);
  assert.equal(run.intake.ran, true);
});

test("a gap repair queues a show for repair but keeps a failing or parked show's retry time", async () => {
  const retry = hoursAfterCapture(10).toISOString();
  const recheck = hoursAfterCapture(20 * 24).toISOString();
  const store = createMemoryCatalogStore();
  await seedCatalog(store, [
    [showPathOf(7101), {showID: 7101, name: "Show 7101"}], [workPath(7101), {dueAt: retry, refreshDueAt: retry, failures: 2}],
    [showPathOf(7102), {showID: 7102, name: "Show 7102"}], [workPath(7102), {dueAt: recheck, refreshDueAt: recheck,
      failures: 3, parkedAt: beforeCapture(HOUR_MS), parkedReason: "not_found"}],
    [showPathOf(7103), {showID: 7103, name: "Show 7103"}], [workPath(7103), {dueAt: retry, refreshDueAt: retry}],
    [CONTROL, {scanDone: true, repair: {through: beforeCapture(HOUR_MS), after: null}}]]);
  const run = await runCatalogJob({store, source: new RecordedSource([]), now: capturedAt});
  assert.equal(run.recoveryQueued, 3);
  const [failing, parked, healthy] = await Promise.all([7101, 7102, 7103].map(id => store.readWork(id)));
  assert.deepEqual([failing.dueAt, failing.forceSeasonRefresh], [retry, true]);
  assert.deepEqual([parked.dueAt, parked.forceSeasonRefresh], [recheck, true]);
  // A show that is not failing is still brought forward, so this run tries it.
  assert.equal(healthy.forceSeasonRefresh, true);
  assert.equal(run.attempted, 1);
  assert.deepEqual(run.refreshFailures.map(failure => failure.id), [7103]);
  assertOutcomes(run);
});

test("a skipped run says whether another run holds the lease or this slot already ran", async () => {
  // Another run took the lease a minute ago and still holds it.
  const held = async control => {
    const store = await intakeStore({control});
    assert.ok(await store.acquire(beforeCapture(MINUTE_MS)), "precondition: the other run holds the lease");
    return store;
  };
  const cases = [
    [await held({}), "lease_held"],
    [await intakeStore({control: {lastRun: capturedAt.toISOString()}}), "already_ran"],
    [await intakeStore({control: {lastRun: hoursAfterCapture(1).toISOString()}}), "already_ran"],
  ];
  for (const [store, reason] of cases) {
    const source = new IntakeSource([breakingBad]);
    const run = await intakeRun(store, source);
    assert.deepEqual(run, {skipped: true, skippedReason: reason}, reason);
    assert.deepEqual(source.calls, [], reason);
  }
});

// ---- Phase 1 diagnostics: windowAt, lastCheck, re-hide counts ---------------

// Records every patch the job makes to one work document.
function recordWorkPatches(store, id) {
  const patches = [];
  const apply = store.apply.bind(store);
  store.apply = (token, writes, publication) => {
    for (const [path, fields] of writes) if (path === workPath(id)) patches.push(structuredClone(fields));
    return apply(token, writes, publication);
  };
  return patches;
}

test("a listing sets windowAt with a new window; the check clears both and records lastCheck; re-hides are counted", async () => {
  const store = createMemoryCatalogStore();
  const source = new RecordedSource([breakingBad]);
  await runCatalogJob({store, source, now: capturedAt});
  // A cosmetic edit, listed twice on the same day (05:53 capture, +6 h, +12 h).
  source.edits.set(breakingBad, {relevant: false, changedAt: null});
  const day = capturedAt.toISOString().slice(0, 10);
  const patches = recordWorkPatches(store, breakingBad);
  for (const [hours, feedMeasure, rewindowed] of [[6, false, null], [12, true, 1]]) {
    patches.length = 0;
    source.nextRun();
    const now = hoursAfterCapture(hours).toISOString();
    const run = await runCatalogJob({store, source, now, feedMeasure});
    assert.deepEqual(patches[0], {window: {startDate: day, endDate: day}, dueAt: now, windowAt: now});
    const work = await store.readWork(breakingBad);
    assert.equal(work.window, null);
    assert.equal(work.windowAt, null);
    assert.deepEqual(work.lastCheck, {through: day, at: now});
    if (feedMeasure) {
      // Already checked through the listed day, and hidden again.
      assert.equal(run.feedMeasure.windowsSet, 1);
      assert.equal(run.feedMeasure.rewindowed, rewindowed);
    } else {
      assert.equal(run.feedMeasure, undefined);
      assert.equal(run.feedPasses, undefined);
    }
  }
});

test("merging a listing into an existing window keeps its windowAt and is not a new hide", async () => {
  const store = createMemoryCatalogStore();
  const source = new RecordedSource([breakingBad]);
  await runCatalogJob({store, source, now: capturedAt});
  const {token} = await store.acquire(hoursAfterCapture(1).toISOString());
  const earlier = hoursAfterCapture(1).toISOString();
  await store.apply(token, [[workPath(breakingBad), {window: {startDate: "2026-12-01", endDate: "2026-12-01"},
    windowAt: earlier, lastCheck: {through: "2026-12-05", at: earlier}}], [CONTROL, {token: null, leaseUntil: null}]]);
  // The history request fails, so the window stays for inspection.
  source.changes = async () => { throw Object.assign(new Error("private"), {status: 503, source: "tmdb"}); };
  source.edits.set(breakingBad, {relevant: true, changedAt: null});
  source.nextRun();
  const run = await runCatalogJob({store, source, now: hoursAfterCapture(6), feedMeasure: true});
  const work = await store.readWork(breakingBad);
  assert.deepEqual(work.window, {startDate: "2026-12-01", endDate: capturedAt.toISOString().slice(0, 10)});
  assert.equal(work.windowAt, earlier);
  assert.deepEqual(run.feedMeasure.windowsSet, 0);
  assert.deepEqual(run.feedMeasure.rewindowed, 0);
  assert.deepEqual(run.refreshFailures, [{id: breakingBad, code: "HTTP_503", phase: "history"}]);
});

test("a malformed window end is recorded as lastCheck.through null, never undefined", async () => {
  for (const endDate of [undefined, 5, "2026-12-3", "not a day"]) {
    const store = createMemoryCatalogStore();
    const source = new RecordedSource([breakingBad]);
    await runCatalogJob({store, source, now: capturedAt});
    const {token} = await store.acquire(hoursAfterCapture(1).toISOString());
    await store.apply(token, [[workPath(breakingBad), {window: {startDate: "2026-12-01", endDate},
      dueAt: hoursAfterCapture(1).toISOString()}], [CONTROL, {token: null, leaseUntil: null}]]);
    source.nextRun();
    // A history without listing the show again (a listing would repair the window end).
    source.changes = async id => { source.record("changes", id); return {relevant: false, changedAt: null}; };
    const now = hoursAfterCapture(6).toISOString();
    await runCatalogJob({store, source, now});
    const {lastCheck} = await store.readWork(breakingBad);
    assert.deepEqual(lastCheck, {through: null, at: now}, String(endDate));
    assert.ok(Object.hasOwn(lastCheck, "through"));
  }
});

test("feedMeasure must be a boolean", async () => {
  for (const feedMeasure of ["true", 1, null, {}]) {
    const store = {acquire: async () => assert.fail("validated before the lease")};
    await assert.rejects(runCatalogJob({store, source: new RecordedSource([]), feedMeasure}),
      /Catalog feedMeasure must be a boolean/);
  }
});

test("shadow passes set no windows and write nothing but the measure record", async () => {
  const store = createMemoryCatalogStore();
  await runCatalogJob({store, source: new RecordedSource([breakingBad]), now: capturedAt});
  const before = await store.readWork(breakingBad);
  const showBefore = await store.readShow(breakingBad);
  const today = capturedAt.toISOString().slice(0, 10);
  const yesterday = "2026-12-02";
  const lists = [];
  const source = createCatalogSource({apiKey: "offline-fixture", fetchImpl: async url => {
    const path = url.pathname;
    if (["/3/trending/tv/week", "/3/tv/popular"].includes(path)) return fixtureResponse({results: []});
    assert.equal(path, "/3/tv/changes", "unexpected request " + path);
    const day = url.searchParams.get("start_date");
    const number = Number(url.searchParams.get("page"));
    lists.push([day, number]);
    // Yesterday: a full first page (Breaking Bad and 99 unknown IDs), then one more.
    const body = day === today ? {page: 1, total_pages: 0, total_results: 0, results: []} :
      number === 1 ? {page: 1, total_pages: 2, total_results: 101,
        results: [{id: breakingBad}, ...Array.from({length: 99}, (_, i) => ({id: 1 + i}))]} :
        {page: 2, total_pages: 2, total_results: 101, results: [{id: 100}]};
    return new Response(JSON.stringify(body), {headers: {age: String(100 + number), date: "Thu, 03 Dec 2026 12:29:58 GMT"}});
  }});
  const patches = [];
  const apply = store.apply.bind(store);
  store.apply = (token, writes, publication) => {
    patches.push(...writes.map(([path, fields]) => [path, Object.keys(fields).sort()]));
    return apply(token, writes, publication);
  };
  const records = [];
  const record = store.recordFeedMeasure.bind(store);
  store.recordFeedMeasure = (token, observed, settled) => {
    records.push([observed, settled]);
    return record(token, observed, settled);
  };
  const now = today + "T12:30:00.000Z";
  const run = await runCatalogJob({store, source, now, feedMeasure: true});
  assert.deepEqual(lists, [[today, 1], [yesterday, 1], [yesterday, 2]]);
  assert.deepEqual(run.feedPasses, [{day: yesterday, kind: "settle", pages: 2, consistent: true, confirmed: true,
    stopped: "complete", totalResults: [101, 101], distinctIDs: 101, knownListed: 1, maxObserved: 101,
    ageSeconds: [101, 102], date: "2026-12-03T12:29:58.000Z"}]);
  assert.deepEqual(await store.readWork(breakingBad), before);
  assert.deepEqual(await store.readShow(breakingBad), showBefore);
  assert.equal(run.feedMeasure.windowsSet, 0);
  // No work document was written, and the measure record was written once,
  // in its own transaction.
  assert.ok(!patches.some(([path]) => path.startsWith("catalogReadinessWork/")), JSON.stringify(patches));
  assert.ok(!patches.some(([, keys]) => keys.includes("feedMeasure")));
  assert.deepEqual(records, [[{[today]: 0, [yesterday]: 101}, {[yesterday]: true}]]);
  const after = await store.readDocument(CONTROL);
  assert.deepEqual(after.feedMeasure, {[today]: 0, [yesterday]: 101});
  assert.deepEqual(after.feedMeasureSettled, {[yesterday]: true});
});

test("with the switch off: no shadow request, no measure record and no measure report", async () => {
  const store = createMemoryCatalogStore();
  const source = new RecordedSource([]);
  const now = capturedAt.toISOString().slice(0, 10) + "T18:01:00.000Z";
  const run = await runCatalogJob({store, source, now});
  assert.deepEqual(source.calls.map(call => call.type), ["listChanges", "discover"]);
  for (const key of ["feedMeasure", "feedPasses"]) assert.equal(key in run, false, key);
  assert.deepEqual(run.refreshFailures, []);
  assert.equal((await store.readDocument(CONTROL)).feedMeasure, undefined);
});

test("with the switch off, a change-list page over the size cap is fenced exactly like an invalid page", async () => {
  const day = "2026-12-04";
  const outcomes = [];
  for (const kind of ["too_large", "invalid_rows"]) {
    const calls = [];
    const source = createCatalogSource({apiKey: "offline-fixture", fetchImpl: async url => {
      if (url.pathname !== "/3/tv/changes") return fixtureResponse({results: []});
      calls.push(Number(url.searchParams.get("page")));
      return kind === "too_large" ? new Response("[" + "0,".repeat(1024 * 1024 + 1) + "0]") :
        fixtureResponse({page: 1, total_pages: 1, total_results: 1, results: [{id: -1}]});
    }});
    const store = createMemoryCatalogStore();
    const run = await runCatalogJob({store, source, now: day + "T04:21:00Z"});
    const {control} = await store.acquire(day + "T10:00:00Z");
    assert.equal(run.changeFeedDiagnostic.reason, "invalid_page", kind);
    outcomes.push({calls, errors: run.errors, changeGaps: run.changeGaps, changePages: run.changePages,
      feed: control.feed, lastChangeGap: control.lastChangeGap, repair: control.repair, feedCurrent: control.feedCurrent});
  }
  assert.deepEqual(outcomes[0], outcomes[1]);
  assert.deepEqual(outcomes[0].calls, [1, 1]);
  assert.deepEqual(outcomes[0].errors, ["Missing TV change coverage from " + day + " through " + day]);
});

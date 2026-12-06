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

const {runCatalogJob} = require("../catalog-job");
const {CONTROL, workPath, createMemoryCatalogStore} = require("../catalog-store");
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

  nextRun() {
    this.calls.length = 0;
    this.remainingRequests = 100;
  }
}

const capturedAt = new Date(pilot.captured_at);
function hoursAfterCapture(hours) {
  return new Date(capturedAt.getTime() + hours * 60 * 60 * 1000);
}

test("Firebase schedules one catalog run per day at noon UTC", () => {
  const {syncCatalogScheduled} = require("../index");
  const trigger = syncCatalogScheduled.__endpoint.scheduleTrigger;
  assert.equal(trigger.schedule, "0 12 * * *");
  assert.equal(trigger.timeZone, "Etc/UTC");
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
      body = season ? await records.season(Number(id), Number(season)) : await records.show(Number(id));
    }
    return {ok: true, status: 200, json: async () => body};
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
    return {ok: true, status: 200, json: async () => body};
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
    [async () => ({ok: true, json: () => { throw new SyntaxError(secret); }}), {...noPage, reason: "invalid_json"}],
    [async () => ({ok: true, json: () => ({page: secret, total_pages: secret, total_results: secret,
      results: [{id: secret}]})}), {...noPage, reason: "invalid_page", itemCount: 1}],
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
  // seedLegacy scans eight document IDs in string order.
  const scanned = range(1, 950).map(String).sort().slice(0, 8).map(Number);
  for (const id of scanned) assert.equal((await store.readWork(id))?.dueAt, LIMIT_TIME, "legacy show " + id);
  // The scan batch size is unchanged: "2" sorts after the first eight.
  assert.equal(await store.readWork(2), undefined);
});

test("without a threshold, ranking admissions queue the same titles as before, above any size", async () => {
  // 960 tracked titles, one ranked title already tracked, one with only a
  // show document. enqueueNew checks work records only.
  const store = createMemoryCatalogStore({shows: [{showID: 2002, name: "Legacy 2002"}]});
  await seedCatalog(store, [...parkedWork(range(1, 960)), [workPath(2003), {dueAt: LATER, marker: "kept"}],
    [CONTROL, {scanDone: true}]]);
  const ranked = range(2001, 5);
  const run = await runCatalogJob({store, source: new RankingSource(ranked), now: LIMIT_TIME});
  assert.equal(run.admissions, undefined);
  for (const id of [2001, 2002, 2004, 2005]) assert.equal((await store.readWork(id))?.dueAt, LIMIT_TIME, "show " + id);
  assert.deepEqual(await store.readWork(2003), {dueAt: LATER, marker: "kept"});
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
async function intakeStore({headroom = freshHeadroom(), control = {}, writes = [], shows, countError = null} = {}) {
  const store = createMemoryCatalogStore({shows, countError});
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

test("with 30 due titles intake is skipped as backlog, makes no request and keeps the cursor", async () => {
  const oldest = "2026-11-01T00:00:00.000Z";
  // Unknown IDs: each refresh fails after one request, which still counts as attempted.
  const writes = range(7001, 30).map((id, i) =>
    [workPath(id), {dueAt: new Date(Date.parse(oldest) + i * 60 * 60 * 1000).toISOString()}]);
  const cursor = intakeCursor({next: 4, pages: {99: 3}});
  const store = await intakeStore({writes, control: {genreIntake: cursor}});
  const source = new IntakeSource([], {"99:3": {ids: [arcane], totalPages: 5, page: 3}});
  const run = await intakeRun(store, source);
  assert.equal(run.attempted, 30);
  assert.deepEqual(source.genreCalls, []);
  assert.equal(run.intake.ran, false);
  assert.equal(run.intake.skippedReason, "backlog");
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
    alreadyKnown: 1, admitted: 4, workCount: 1});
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
      body = season ? await records.season(Number(id), Number(season)) : await records.show(Number(id));
    }
    return {ok: true, status: 200, json: async () => body};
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
    // Breaking Bad's first pass: 1 show request and 5 season requests.
    assert.equal(run.firstPassTitles, 1, name);
    assert.equal(run.firstPassRequests, 6, name);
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
  const run = await intakeRun(store, source);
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

test("a deferred title stops intake even when requests and time remain", async () => {
  // A synthetic 21-season series: one turn fetches at most 20 seasons, so the
  // title is deferred to the next run with most of the budget unused.
  const longRunning = 880001;
  const source = new IntakeSource([], {"10759:1": {ids: [arcane], totalPages: 1, page: 1}});
  const template = source.catalog.get(breakingBad);
  const seasons = range(1, 21).map(number => {
    const season = structuredClone(template.seasons[0]);
    season.season_number = number;
    for (const episode of season.episodes) {
      episode.season_number = number;
      if ("show_id" in episode) episode.show_id = longRunning;
    }
    return season;
  });
  const show = structuredClone(template.show);
  Object.assign(show, {id: longRunning, status: "Returning Series", number_of_seasons: 21,
    seasons: seasons.map(season => ({...structuredClone(template.show.seasons.find(row => row.season_number === 1)),
      season_number: season.season_number, episode_count: season.episodes.length}))});
  source.catalog.set(longRunning, {show, seasons});
  const store = await intakeStore({writes: [[workPath(longRunning), {dueAt: "2026-11-01T00:00:00.000Z"}]]});
  const run = await intakeRun(store, source);
  assert.equal(run.attempted, 1);
  assert.equal(run.failed, 0, run.errors.join("; "));
  assert.equal(run.deferred, 1, "precondition: the long series is deferred");
  assert.ok(source.remainingRequests > 1, "precondition: requests remain");
  assert.deepEqual(source.genreCalls, []);
  assert.equal(run.intake.ran, false);
  assert.equal(run.intake.skippedReason, "backlog");
  assert.equal(await store.readWork(arcane), undefined);
  assert.equal((await store.readCampaign(CONTROL)).genreIntake, undefined);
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

test("with about 30 s left, intake is skipped as no_time and both publishes still run", async (t) => {
  const {run, source, store} = await runWithElapsed(t, 450000);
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
  for (const id of [arcane, 5001]) assert.equal(await store.readWork(id), undefined);
  // The page was never evaluated, so it counts as a failure: same genre and page, failures 1.
  assert.deepEqual((await store.readCampaign(CONTROL)).genreIntake, intakeCursor({next: 0, pages: {10759: 1}, failures: 1}));
  assert.equal(run.discoverPage, "published");
});

test("the flag-off report has no intake key and otherwise the same keys as before", async () => {
  const observability = ["oldestDueAt", "firstPassRequests", "firstPassTitles"];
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

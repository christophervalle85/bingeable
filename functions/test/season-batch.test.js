"use strict";

// Batched season fetches in the catalog job: docs/specs/catalog-check-throughput.md
// rev 3, Part 2, acceptance criteria AC1-AC6. Every TMDB response comes from
// local fixtures through the production source adapter; real transport is blocked.
const assert = require("node:assert/strict");
const net = require("node:net");
const {after, test} = require("node:test");

let networkAttempts = 0;
const originalConnect = net.Socket.prototype.connect;
const originalFetch = globalThis.fetch;
function blockNetwork() {
  networkAttempts++;
  throw new Error("The season batch test attempted a network request");
}
net.Socket.prototype.connect = blockNetwork;
globalThis.fetch = blockNetwork;
after(() => {
  net.Socket.prototype.connect = originalConnect;
  globalThis.fetch = originalFetch;
  assert.equal(networkAttempts, 0);
});

const {runCatalogJob, refreshTitle, planSeasonBatches, MAX_SEASON_BATCHES_PER_TURN, MAX_SEASON_CALLS_PER_TURN,
  MAX_EPISODES_PER_BATCH} = require("../catalog-job");
const {createCatalogSource, SEASON_BATCH_MAX_SEASONS} = require("../catalog-source");
const {CONTROL, workPath, createMemoryCatalogStore} = require("../catalog-store");
const {classifyRefreshError} = require("../discover-verification");
const pilot = require("../../bingeable/Data/Repositories/pilot-catalog.json");

const breakingBad = 1396;
const severance = 95396;
const capturedAt = pilot.captured_at;
const later = hours => new Date(Date.parse(capturedAt) + hours * 3600000).toISOString();
const range = (start, count) => Array.from({length: count}, (_, i) => start + i);
const OMIT = Symbol("omit");
const STUB = {success: false, status_code: 34, status_message: "The resource you requested could not be found."};

// An ended synthetic series: one season per entry of `counts`, every episode aired,
// the last of each season a finale. Season and header ids match.
function synthetic(id, counts, {status = "Ended"} = {}) {
  const headers = counts.map((count, i) => ({id: id * 100 + i + 1, season_number: i + 1, episode_count: count,
    air_date: "2020-01-01", name: "Season " + (i + 1)}));
  const show = {id, name: "Synthetic " + id, status, number_of_seasons: counts.length,
    number_of_episodes: counts.reduce((a, b) => a + b, 0), next_episode_to_air: null, last_episode_to_air: null,
    seasons: headers};
  const seasons = headers.map(header => ({id: header.id, season_number: header.season_number,
    episodes: range(1, header.episode_count).map(number => ({id: header.id * 1000 + number, show_id: id,
      season_number: header.season_number, episode_number: number, air_date: "2020-01-02",
      episode_type: number === header.episode_count ? "finale" : "standard"}))}));
  return {show, seasons};
}

// The pilot capture has no season ids. TMDB has them on both the detail's
// listing and each season, so the fixture adds matching ones.
function pilotTitle(id) {
  const title = structuredClone(pilot.titles.find(row => row.show.id === id));
  const seasonID = number => id * 1000 + number;
  for (const row of title.show.seasons) row.id = seasonID(row.season_number);
  for (const season of title.seasons) season.id = seasonID(season.season_number);
  return {show: title.show, seasons: title.seasons};
}

// A local TMDB. Hooks change single responses:
//   appended(id, number, season) -> the value for "season/<n>", or OMIT
//   batchBody(id, body) -> the batch body to send
//   batchResponse(id, numbers) -> a Response, or throws, instead of the body
//   seasonStatus(id, number) -> an HTTP status for /season/<n>
//   history(id) -> the /tv/{id}/changes body
class Upstream {
  constructor(titles, {ranked = [...titles.keys()], feed = [], hooks = {}} = {}) {
    this.titles = titles;
    this.ranked = ranked;
    this.feed = feed;
    this.hooks = hooks;
    this.requests = [];
    this.fetch = this.fetch.bind(this);
  }

  // Show requests: "show", ["batch", n...], ["season", n] in order.
  titleRequests(id) {
    return this.requests.filter(r => r.id === id && r.kind !== "changes")
      .map(r => r.kind === "show" ? "show" : [r.kind, ...r.numbers]);
  }

  async fetch(url) {
    const path = url.pathname;
    const respond = (body, status = 200) => new Response(JSON.stringify(body), {status});
    if (path === "/3/tv/changes") {
      this.requests.push({kind: "feed"});
      return respond({page: 1, total_pages: 1, results: this.feed.map(id => ({id}))});
    }
    if (path === "/3/trending/tv/week" || path === "/3/tv/popular") {
      this.requests.push({kind: "ranking"});
      return respond({results: this.ranked.map(id => ({id}))});
    }
    const route = /^\/3\/tv\/(\d+)(\/changes|\/season\/(\d+))?$/.exec(path);
    assert.ok(route, "Unexpected TMDB path " + path);
    const id = Number(route[1]);
    const title = this.titles.get(id);
    assert.ok(title, "Unknown show " + id);
    if (route[2] === "/changes") {
      this.requests.push({kind: "changes", id});
      return respond(this.hooks.history(id));
    }
    if (route[3]) {
      const number = Number(route[3]);
      this.requests.push({kind: "season", id, numbers: [number]});
      await this.hooks.onSeason?.(id, number);
      const status = this.hooks.seasonStatus?.(id, number) ?? 200;
      if (status !== 200) return respond({success: false, status_code: 34}, status);
      const season = title.seasons.find(row => row.season_number === number);
      assert.ok(season, "Unrecorded season " + number);
      return respond(season);
    }
    const append = url.searchParams.get("append_to_response");
    if (!append) {
      this.requests.push({kind: "show", id});
      return respond(title.show);
    }
    const numbers = append.split(",").map(key => Number(/^season\/(\d+)$/.exec(key)[1]));
    this.requests.push({kind: "batch", id, numbers});
    if (this.hooks.batchResponse) {
      const response = await this.hooks.batchResponse(id, numbers);
      if (response) return response;
    }
    let body = structuredClone(title.show);
    for (const number of numbers) {
      const season = structuredClone(title.seasons.find(row => row.season_number === number));
      const value = this.hooks.appended ? this.hooks.appended(id, number, season) : season;
      if (value !== OMIT) body["season/" + number] = value;
    }
    if (this.hooks.batchBody) body = this.hooks.batchBody(id, body);
    return respond(body);
  }
}

// Hides the batch method, so the job takes the per-season path with the same transport.
function perSeason(source) {
  return {
    get remainingRequests() { return source.remainingRequests; },
    get requestCount() { return source.requestCount; },
    listChanges: window => source.listChanges(window),
    changes: (id, window) => source.changes(id, window),
    discoverRanking: () => source.discoverRanking(),
    show: id => source.show(id),
    season: (id, number) => source.season(id, number),
  };
}

const sourceFor = (upstream, options = {}) => createCatalogSource({apiKey: "offline", fetchImpl: upstream.fetch, ...options});

async function runJob(store, upstream, {now = capturedAt, batched = true, ...options} = {}) {
  const source = sourceFor(upstream, options);
  const report = await runCatalogJob({store, source: batched ? source : perSeason(source), now});
  return {report, source};
}

// What a check publishes: the show record and its Discover card.
async function published(store, id) {
  const show = await store.readShow(id);
  const card = (await store.readDiscoverPage())?.cards.find(row => row.showID === id) ?? null;
  return {show, card};
}

// ---- AC1: two calls for a first check; more than two batches resume next run ----

test("AC1: a first check of 20 seasons and 400 episodes makes exactly 2 TMDB calls", async () => {
  const id = 7001;
  const upstream = new Upstream(new Map([[id, synthetic(id, Array(20).fill(20))]]));
  const store = createMemoryCatalogStore();
  const {report} = await runJob(store, upstream);
  assert.deepEqual(report.errors, []);
  assert.deepEqual(upstream.titleRequests(id), ["show", ["batch", ...range(1, 20)]]);
  assert.equal(report.firstPassTitles, 1);
  assert.equal(report.firstPassRequests, 2);
  assert.equal(report.published, 1);
  assert.equal(report.deferred, 0);
  assert.equal(report.seasonBatchRequests, 1);
  assert.equal(report.seasonsFetched, 20);
  assert.equal(report.missingAppendedSeasons, 0);
  assert.equal(report.batchSplits, 0);
  assert.ok(report.maxBatchBytes > 0);
  assert.equal((await store.readShow(id)).readinessV2.label, "Full series");
});

test("AC1: the pilot shows are first checked with one batch each through the production adapter", async () => {
  const titles = new Map([[breakingBad, pilotTitle(breakingBad)], [severance, pilotTitle(severance)]]);
  const upstream = new Upstream(titles);
  const store = createMemoryCatalogStore();
  const {report, source} = await runJob(store, upstream);
  assert.deepEqual(report.errors, []);
  assert.deepEqual(upstream.titleRequests(breakingBad), ["show", ["batch", 1, 2, 3, 4, 5]]);
  // Severance's third season has not aired, so it is never requested.
  assert.deepEqual(upstream.titleRequests(severance), ["show", ["batch", 1, 2]]);
  assert.equal(report.firstPassRequests, 4);
  assert.equal(report.firstPassTitles, 2);
  assert.equal(report.feedRequests, 1);
  assert.equal(report.recheckRequests, 0);
  assert.equal(report.changeSlotsUsed, 0);
  assert.equal(source.requestCount, 1 + 2 + 4);
  const {card} = await published(store, breakingBad);
  assert.equal(card.readinessV2.label, "Full series");
  assert.equal((await published(store, severance)).card.readinessV2.label, "2 full seasons");
});

test("AC1: a show needing three batches fetches two, is deferred, and finishes in the next run", async () => {
  const id = 7002;
  const upstream = new Upstream(new Map([[id, synthetic(id, Array(45).fill(10))]]));
  const store = createMemoryCatalogStore();
  const first = (await runJob(store, upstream)).report;
  assert.equal(MAX_SEASON_BATCHES_PER_TURN, 2);
  assert.deepEqual(upstream.titleRequests(id), ["show", ["batch", ...range(1, 20)], ["batch", ...range(21, 20)]]);
  assert.equal(first.firstPassRequests, 3);
  assert.equal(first.deferred, 1);
  assert.equal(first.published, 0);
  assert.equal(await store.readShow(id), undefined, "nothing is published from a partial inventory");
  const work = await store.readWork(id);
  assert.equal(work.dueAt, new Date(Date.parse(capturedAt) + 1).toISOString());
  assert.deepEqual(Object.keys(work.stage.parts).map(Number), range(1, 40));

  upstream.requests.length = 0;
  const second = (await runJob(store, upstream, {now: later(6)})).report;
  assert.deepEqual(upstream.titleRequests(id), [["batch", ...range(41, 5)]]);
  assert.equal(second.published, 1);
  assert.equal(second.deferred, 0);
  const proof = (await store.readShow(id)).readinessV2;
  assert.equal(proof.label, "Full series");
  // The first run's observations are not renewed by finishing later.
  assert.deepEqual([...new Set(proof.seasonProofs.map(row => row.observedAt))],
    [new Date(capturedAt).toISOString(), later(6)]);
});

// ---- AC2: kept seasons are never requested ----

test("AC2: a scoped change requests only its own seasons, batched or alone", async () => {
  const id = breakingBad;
  const changes = {seasons: [], time: "2026-12-03 06:00:00 UTC"};
  const upstream = new Upstream(new Map([[id, pilotTitle(id)]]), {hooks: {
    history: () => ({changes: [{key: "episode", items: changes.seasons.map(season_number =>
      ({time: changes.time, value: {season_number}}))}]}),
  }});
  const store = createMemoryCatalogStore();
  await runJob(store, upstream);
  const before = await published(store, id);
  assert.equal(before.show.readinessV2.label, "Full series");

  upstream.feed = [id];
  changes.seasons = [2, 4];
  upstream.requests.length = 0;
  const scoped = (await runJob(store, upstream, {now: later(6)})).report;
  assert.deepEqual(upstream.titleRequests(id), ["show", ["batch", 2, 4]]);
  assert.equal(scoped.recheckRequests, 1);
  // The changed show is also the oldest due row, so it takes no change slot.
  assert.equal(scoped.changeSlotsUsed, 0);
  assert.equal(scoped.seasonsFetched, 2);
  const parts = (await store.readWork(id)).active.parts;
  assert.deepEqual(Object.fromEntries(Object.entries(parts).map(([n, part]) => [n, part.observedAt])), {
    1: new Date(capturedAt).toISOString(), 2: later(6), 3: new Date(capturedAt).toISOString(), 4: later(6),
    5: new Date(capturedAt).toISOString()});

  changes.seasons = [3];
  changes.time = "2026-12-03 12:00:00 UTC";
  upstream.requests.length = 0;
  await runJob(store, upstream, {now: later(12)});
  assert.deepEqual(upstream.titleRequests(id), ["show", ["season", 3]], "one season uses the single-season path");
  assert.equal((await store.readShow(id)).readinessV2.label, "Full series");
});

// ---- AC3: missing appended seasons ----

test("AC3: present seasons are staged first, then each missing one is requested on its own", async () => {
  const id = breakingBad;
  const stagedAtRequest = new Map();
  const store = createMemoryCatalogStore();
  const missing = {3: OMIT, 4: null, 5: STUB};
  const upstream = new Upstream(new Map([[id, pilotTitle(id)]]), {hooks: {
    appended: (_id, number, season) => Object.hasOwn(missing, number) ? missing[number] : season,
    onSeason: async (_id, number) => {
      stagedAtRequest.set(number, Object.keys((await store.readWork(id)).stage.parts).map(Number));
    },
  }});
  const {report} = await runJob(store, upstream);
  assert.deepEqual(report.errors, []);
  assert.deepEqual(upstream.titleRequests(id), ["show", ["batch", 1, 2, 3, 4, 5], ["season", 3], ["season", 4],
    ["season", 5]]);
  assert.deepEqual(stagedAtRequest.get(3), [1, 2]);
  assert.equal(report.missingAppendedSeasons, 3);
  assert.equal(report.seasonsFetched, 5);
  assert.equal(report.firstPassRequests, 5);
  assert.equal((await store.readShow(id)).readinessV2.label, "Full series");
});

test("AC3: a missing season that is gone (404) fails the show on the retry path and publishes nothing", async () => {
  const id = breakingBad;
  const store = createMemoryCatalogStore();
  const upstream = new Upstream(new Map([[id, pilotTitle(id)]]), {hooks: {
    appended: (_id, number, season) => number === 4 ? OMIT : season,
    seasonStatus: (_id, number) => number === 4 ? 404 : 200,
  }});
  const {report} = await runJob(store, upstream);
  assert.equal(report.failed, 1);
  assert.equal(report.published, 0);
  // The failure is logged by code and phase only.
  assert.deepEqual(report.errors, ["Refresh failed for show " + id + " (HTTP_404)"]);
  assert.deepEqual(report.refreshFailures, [{id, code: "HTTP_404", phase: "seasons"}]);
  const work = await store.readWork(id);
  assert.equal(work.failures, 1);
  assert.equal(work.dueAt, later(6));
  assert.equal(await store.readShow(id), undefined);
  const card = (await store.readDiscoverPage())?.cards.find(row => row.showID === id);
  assert.equal(card?.readinessV2 ?? null, null, "never published as checked or empty");
});

test("AC3: a present but wrong appended season keeps today's zero-count rejected part and is not re-requested", async () => {
  const id = breakingBad;
  const store = createMemoryCatalogStore();
  const upstream = new Upstream(new Map([[id, pilotTitle(id)]]), {hooks: {
    appended: (_id, number, season) => number === 2 ? {...season, episodes: season.episodes.slice(1)} :
      number === 3 ? {...season, season_number: 4} : season,
  }});
  const {report} = await runJob(store, upstream);
  assert.deepEqual(report.errors, []);
  assert.deepEqual(upstream.titleRequests(id), ["show", ["batch", 1, 2, 3, 4, 5]]);
  assert.equal(report.missingAppendedSeasons, 0);
  const parts = (await store.readWork(id)).active.parts;
  assert.deepEqual(parts[2], {count: 0, observedAt: new Date(capturedAt).toISOString(), reason: "episode_count"});
  assert.deepEqual(parts[3], {count: 0, observedAt: new Date(capturedAt).toISOString(), reason: "season_identity"});
  const proof = (await store.readShow(id)).readinessV2;
  assert.equal(proof.fullSeries, false);
  assert.deepEqual(proof.fullSeasons, [1, 4, 5]);
});

test("AC3: discover-verification classifies every new batch error instead of aborting", () => {
  const coded = (code, message) => Object.assign(new Error(message), {code});
  assert.deepEqual(classifyRefreshError(coded("SEASON_BATCH_MISMATCH", "TMDB season batch is for another show")),
    {invalid: true, transport: false});
  assert.deepEqual(classifyRefreshError(coded("SEASON_BATCH_MALFORMED", "Malformed TMDB season batch")),
    {invalid: true, transport: false});
  // A malformed local request is a bug, not a TMDB fault: it stays unknown, so the campaign aborts.
  assert.deepEqual(classifyRefreshError(coded("SEASON_BATCH_INVALID", "Season batch request rejected before sending")),
    {invalid: false, transport: false});
  assert.deepEqual(classifyRefreshError(coded("TMDB_RESPONSE_MALFORMED", "Malformed TMDB response")),
    {invalid: true, transport: false});
  for (const [code, message] of [["TMDB_RESPONSE_TOO_LARGE", "TMDB response too large"],
    ["TMDB_TIMEOUT", "TMDB request timed out"], ["TMDB_TRANSPORT", "TMDB request failed"]]) {
    assert.deepEqual(classifyRefreshError(coded(code, message)), {invalid: false, transport: true}, code);
  }
  assert.deepEqual(classifyRefreshError(coded("SEASON_BATCH_TOO_LARGE", "TMDB season batch too large")),
    {invalid: false, transport: true});
  assert.deepEqual(classifyRefreshError(coded("SEASON_BATCH_TIMEOUT", "TMDB season batch timed out")),
    {invalid: false, transport: true});
  // Unchanged: HTTP and transport errors, and an unknown failure still aborts.
  assert.deepEqual(classifyRefreshError(Object.assign(new Error("TMDB returned HTTP 404"), {status: 404})),
    {invalid: false, transport: true});
  assert.deepEqual(classifyRefreshError(new Error("Catalog worker lease lost")), {invalid: false, transport: false});
});

// ---- AC4: sizing, byte limit, splitting and the single-season path ----

test("AC4: batches are sized by episode count and season count, in order", () => {
  const headers = counts => counts.map((episode_count, i) => ({season_number: i + 1, episode_count}));
  const numbers = batches => batches.map(batch => batch.map(header => header.season_number));
  assert.equal(MAX_EPISODES_PER_BATCH, 400);
  assert.equal(SEASON_BATCH_MAX_SEASONS, 20);
  assert.deepEqual(numbers(planSeasonBatches(headers([200, 200, 1]))), [[1, 2], [3]]);
  assert.deepEqual(numbers(planSeasonBatches(headers([150, 150, 150, 150]))), [[1, 2], [3, 4]]);
  assert.deepEqual(numbers(planSeasonBatches(headers([10, 1000, 10, 10]))), [[1], [2], [3, 4]]);
  assert.deepEqual(numbers(planSeasonBatches(headers(Array(41).fill(1)))), [range(1, 20), range(21, 20), [41]]);
  assert.deepEqual(numbers(planSeasonBatches(headers([5]))), [[1]]);
  assert.deepEqual(planSeasonBatches([]), []);
});

test("AC4: an oversized batch is split in half and each half retried as its own call", async () => {
  const id = breakingBad;
  const store = createMemoryCatalogStore();
  const upstream = new Upstream(new Map([[id, pilotTitle(id)]]), {hooks: {
    // Any batch of more than three seasons streams past the 8 MiB limit.
    batchResponse: (_id, numbers) => numbers.length > 3 ? new Response(new ReadableStream({
      pull(controller) { controller.enqueue(new Uint8Array(1024 * 1024).fill(0x20)); },
    })) : null,
  }});
  const {report} = await runJob(store, upstream);
  assert.deepEqual(report.errors, []);
  assert.deepEqual(upstream.titleRequests(id), ["show", ["batch", 1, 2, 3, 4, 5], ["batch", 1, 2, 3], ["batch", 4, 5]]);
  assert.equal(report.batchSplits, 1);
  assert.equal(report.seasonBatchRequests, 3);
  assert.equal(report.firstPassRequests, 4);
  assert.ok(report.maxBatchBytes > 0 && report.maxBatchBytes <= 8 * 1024 * 1024);
  assert.equal((await store.readShow(id)).readinessV2.label, "Full series");
});

test("AC4: a batch that times out is not split: the show fails on the retry path after one call", async () => {
  const id = breakingBad;
  const store = createMemoryCatalogStore();
  const upstream = new Upstream(new Map([[id, pilotTitle(id)]]), {hooks: {
    batchResponse: () => { throw new DOMException("The operation was aborted due to timeout", "TimeoutError"); },
  }});
  const {report} = await runJob(store, upstream);
  assert.deepEqual(upstream.titleRequests(id), ["show", ["batch", 1, 2, 3, 4, 5]], "no cascade of retries");
  assert.equal(report.batchSplits, 0);
  assert.equal(report.seasonBatchRequests, 1);
  assert.equal(report.failed, 1);
  assert.equal(report.published, 0);
  assert.deepEqual(report.errors, ["Refresh failed for show " + id + " (SEASON_BATCH_TIMEOUT)"]);
  assert.deepEqual(report.refreshFailures, [{id, code: "SEASON_BATCH_TIMEOUT", phase: "seasons"}]);
  const work = await store.readWork(id);
  assert.equal(work.failures, 1);
  assert.equal(work.dueAt, later(6));
  assert.equal(await store.readShow(id), undefined);
});

test("a show's season work is capped at 25 calls per run, then deferred and resumed", async () => {
  const id = 7008;
  // Every multi-season batch is too large, so each group splits down to singles.
  const upstream = new Upstream(new Map([[id, synthetic(id, Array(40).fill(1))]]), {hooks: {
    batchResponse: () => new Response(new ReadableStream({
      pull(controller) { controller.enqueue(new Uint8Array(1024 * 1024).fill(0x20)); },
    })),
  }});
  const store = createMemoryCatalogStore();
  assert.equal(MAX_SEASON_CALLS_PER_TURN, 25);
  const first = (await runJob(store, upstream)).report;
  assert.equal(first.firstPassRequests, 1 + 25, "the show request plus 25 season calls");
  assert.equal(first.deferred, 1);
  assert.equal(first.failed, 0);
  assert.deepEqual(Object.keys((await store.readWork(id)).stage.parts).map(Number), range(1, 11));
  let staged = 11;
  for (let run = 1; run < 6 && !(await store.readShow(id)); run++) {
    upstream.requests.length = 0;
    const report = (await runJob(store, upstream, {now: later(run)})).report;
    assert.ok(upstream.titleRequests(id).length <= 25, "run " + run);
    assert.equal(report.failed, 0);
    const parts = (await store.readWork(id)).active?.parts ?? (await store.readWork(id)).stage.parts;
    assert.ok(Object.keys(parts).length > staged, "run " + run + " makes progress");
    staged = Object.keys(parts).length;
  }
  assert.equal((await store.readShow(id)).readinessV2.label, "Full series");
});

test("AC4: a show with one season to fetch uses today's single-season request", async () => {
  const id = 7003;
  const upstream = new Upstream(new Map([[id, synthetic(id, [500])]]));
  const store = createMemoryCatalogStore();
  const {report} = await runJob(store, upstream);
  assert.deepEqual(upstream.titleRequests(id), ["show", ["season", 1]]);
  assert.equal(report.seasonBatchRequests, 0);
  assert.equal(report.seasonsFetched, 1);
  assert.equal((await store.readShow(id)).readinessV2.label, "Full series");
});

// ---- AC5: no call or no time between batches defers the show ----

// Calls refreshTitle directly with a controllable clock. `timeLeft` is in ms.
async function refreshWith(store, upstream, id, {requestLimit = 100, timeLeft = () => Infinity, batched = true} = {}) {
  const adapter = sourceFor(upstream, {requestLimit});
  const source = batched ? adapter : perSeason(adapter);
  const lease = await store.acquire(capturedAt);
  const stats = {deferred: 0, published: 0};
  const ctx = {...lease, store, source, now: new Date(capturedAt).toISOString(), stats,
    hasTime: (reserve = 0) => timeLeft() > reserve};
  await refreshTitle(ctx, {id, dueAt: ctx.now});
  await store.apply(lease.token, [[CONTROL, {token: null, leaseUntil: null}]]);
  return {stats, source};
}

test("AC5: with no call left between batches the show is deferred with its first batch staged", async () => {
  const id = 7004;
  const upstream = new Upstream(new Map([[id, synthetic(id, Array(30).fill(10))]]));
  const store = createMemoryCatalogStore();
  const {stats} = await refreshWith(store, upstream, id, {requestLimit: 2});
  assert.deepEqual(upstream.titleRequests(id), ["show", ["batch", ...range(1, 20)]]);
  assert.equal(stats.deferred, 1);
  const work = await store.readWork(id);
  assert.equal(work.dueAt, new Date(Date.parse(capturedAt) + 1).toISOString());
  assert.equal(work.refreshDueAt, work.dueAt);
  assert.deepEqual(Object.keys(work.stage.parts).map(Number), range(1, 20));
  assert.equal(await store.readShow(id), undefined);
});

test("AC5: with less than a batch timeout left between batches the show is deferred", async () => {
  const id = 7005;
  let left = 100000;
  const upstream = new Upstream(new Map([[id, synthetic(id, Array(30).fill(10))]]), {hooks: {
    batchResponse: () => { left = 29999; return null; },
  }});
  const store = createMemoryCatalogStore();
  const {stats, source} = await refreshWith(store, upstream, id, {timeLeft: () => left});
  assert.deepEqual(upstream.titleRequests(id), ["show", ["batch", ...range(1, 20)]]);
  assert.equal(stats.deferred, 1);
  assert.ok(source.remainingRequests > 0, "requests remained; only time ran out");
  assert.deepEqual(Object.keys((await store.readWork(id)).stage.parts).map(Number), range(1, 20));
});

test("AC5: a missing season with no call left is deferred, and the next run fetches it alone", async () => {
  const id = breakingBad;
  const upstream = new Upstream(new Map([[id, pilotTitle(id)]]), {hooks: {
    appended: (_id, number, season) => number === 5 ? OMIT : season,
  }});
  const store = createMemoryCatalogStore();
  const {stats} = await refreshWith(store, upstream, id, {requestLimit: 2});
  assert.equal(stats.deferred, 1);
  assert.equal(stats.missingAppendedSeasons, 1);
  assert.deepEqual(Object.keys((await store.readWork(id)).stage.parts).map(Number), [1, 2, 3, 4]);
  upstream.requests.length = 0;
  const {report} = await runJob(store, upstream, {now: later(1)});
  assert.deepEqual(upstream.titleRequests(id), [["season", 5]]);
  assert.equal(report.published, 1);
});

test("worst case, every appended season missing: bounded by the run budget and deferred cleanly", async () => {
  const id = 7006;
  const upstream = new Upstream(new Map([[id, synthetic(id, Array(30).fill(1))]]), {hooks: {appended: () => OMIT}});
  const store = createMemoryCatalogStore();
  // Show, batch 1 and its 20 re-requests, batch 2 and two of its re-requests.
  const {stats, source} = await refreshWith(store, upstream, id, {requestLimit: 25});
  assert.equal(source.requestCount, 25);
  assert.equal(source.remainingRequests, 0);
  assert.equal(stats.deferred, 1);
  assert.equal(stats.missingAppendedSeasons, 30);
  assert.equal(stats.seasonsFetched, 22);
  const work = await store.readWork(id);
  assert.deepEqual(Object.keys(work.stage.parts).map(Number), range(1, 22));
  assert.equal(work.dueAt, new Date(Date.parse(capturedAt) + 1).toISOString());
  assert.equal(await store.readShow(id), undefined);

  upstream.requests.length = 0;
  const {report} = await runJob(store, upstream, {now: later(1)});
  assert.deepEqual(upstream.titleRequests(id), [["batch", ...range(23, 8)], ...range(23, 8).map(n => ["season", n])]);
  assert.equal(report.published, 1);
  assert.equal((await store.readShow(id)).readinessV2.label, "Full series");
});

test("worst case in a full run: one show spends at most 25 season calls, then waits", async () => {
  const id = 7007;
  const upstream = new Upstream(new Map([[id, synthetic(id, Array(45).fill(1))]]), {hooks: {appended: () => OMIT}});
  const store = createMemoryCatalogStore();
  const {report, source} = await runJob(store, upstream);
  // Batch 1 and its 20 re-requests, batch 2 and 3 of its re-requests.
  assert.equal(report.firstPassRequests, 1 + 25);
  assert.equal(report.deferred, 1);
  assert.equal(report.failed, 0);
  assert.ok(source.requestCount <= 100);
  assert.deepEqual(Object.keys((await store.readWork(id)).stage.parts).map(Number), range(1, 23));
});

// ---- AC6: the batched check publishes what the per-season check publishes ----

async function bothPaths(titles, hooks = {}) {
  const results = [];
  for (const batched of [false, true]) {
    const upstream = new Upstream(new Map([...titles].map(([id, title]) => [id, structuredClone(title)])), {hooks});
    const store = createMemoryCatalogStore();
    const {report} = await runJob(store, upstream, {batched});
    assert.deepEqual(report.errors, [], batched ? "batched" : "per season");
    const shows = {};
    for (const id of titles.keys()) shows[id] = await published(store, id);
    results.push({report, shows, upstream});
  }
  return {perSeason: results[0], batched: results[1]};
}

test("AC6: the pilot captures publish the same summaries batched and per season, with id-less appended seasons", async () => {
  const titles = new Map(pilot.titles.map(title => [title.show.id, pilotTitle(title.show.id)]));
  const ids = [...titles.keys()];
  const {perSeason, batched} = await bothPaths(titles, {
    appended: (_id, _number, season) => { delete season.id; return season; },
  });
  assert.equal(perSeason.report.seasonBatchRequests, 0);
  assert.equal(batched.report.seasonBatchRequests, ids.length);
  assert.ok(batched.report.firstPassRequests < perSeason.report.firstPassRequests);
  for (const id of ids) assert.deepEqual(batched.shows[id], perSeason.shows[id], String(id));
  assert.equal(batched.shows[breakingBad].card.readinessV2.label, "Full series");
});

test("AC6: an error stub is re-requested and publishes the same summary", async () => {
  const titles = new Map([[breakingBad, pilotTitle(breakingBad)]]);
  const {perSeason, batched} = await bothPaths(titles, {
    appended: (_id, number, season) => number === 3 ? structuredClone(STUB) : season,
  });
  assert.equal(batched.report.missingAppendedSeasons, 1);
  assert.deepEqual(batched.upstream.titleRequests(breakingBad), ["show", ["batch", 1, 2, 3, 4, 5], ["season", 3]]);
  assert.deepEqual(batched.shows[breakingBad], perSeason.shows[breakingBad]);
});

// The series-numbered show from test/absolute-episode-numbering.test.js, with
// all three seasons complete: season 2 numbers its episodes 4-5, season 3 6.
function absoluteNumbering() {
  const showID = 725;
  const headers = [3, 2, 1].map((count, i) => ({id: 100 + i, season_number: i + 1, episode_count: count,
    air_date: "2025-01-01"}));
  const show = {id: showID, name: "Recorded seasons", status: "Ended", seasons: headers,
    number_of_seasons: 3, number_of_episodes: 6, next_episode_to_air: null};
  const episode = (season, number, type) => ({id: 1000 + number, show_id: showID, season_number: season,
    episode_number: number, air_date: "2025-02-02", episode_type: type});
  const seasons = [
    {id: 100, season_number: 1, episodes: [episode(1, 1, "standard"), episode(1, 2, "standard"), episode(1, 3, "finale")]},
    {id: 101, season_number: 2, episodes: [episode(2, 4, "standard"), episode(2, 5, "finale")]},
    {id: 102, season_number: 3, episodes: [episode(3, 6, "finale")]},
  ];
  return {showID, title: {show, seasons}};
}

test("AC6: an absolute-numbering show verifies batched when appended seasons lack ids", async () => {
  const {showID, title} = absoluteNumbering();
  const {perSeason, batched} = await bothPaths(new Map([[showID, title]]), {
    appended: (_id, _number, season) => { delete season.id; return season; },
  });
  assert.deepEqual(batched.upstream.titleRequests(showID), ["show", ["batch", 1, 2, 3]]);
  assert.deepEqual(perSeason.shows[showID].show.readinessV2.fullSeasons, [1, 2, 3]);
  assert.equal(perSeason.shows[showID].show.readinessV2.label, "Full series");
  assert.deepEqual(batched.shows[showID], perSeason.shows[showID]);
});

test("AC6: a season id is never taken from the staged header: an unresolvable one is re-requested on its own", async () => {
  const fixtures = [["normal numbering", breakingBad, pilotTitle(breakingBad), [1, 2, 3, 4, 5]],
    ["absolute numbering", ...(({showID, title}) => [showID, title, [1, 2, 3]])(absoluteNumbering())]];
  for (const [name, id, title, numbers] of fixtures) {
    const {perSeason, batched} = await bothPaths(new Map([[id, title]]), {
      appended: (_id, _number, season) => { delete season.id; return season; },
      // The batch's own listing has no ids; the staged detail from /tv/{id} does.
      batchBody: (_id, body) => ({...body, seasons: body.seasons.map(({id: _, ...row}) => row)}),
    });
    assert.deepEqual(batched.upstream.titleRequests(id),
      ["show", ["batch", ...numbers], ...numbers.map(n => ["season", n])], name);
    assert.equal(batched.report.missingAppendedSeasons, numbers.length, name);
    assert.deepEqual(batched.shows[id], perSeason.shows[id], name);
    assert.equal(batched.shows[id].show.readinessV2.label, "Full series", name);
  }
});

test("AC6: a batch for another show fails the check and publishes nothing", async () => {
  const id = breakingBad;
  const upstream = new Upstream(new Map([[id, pilotTitle(id)]]), {hooks: {
    batchBody: (_id, body) => ({...body, id: severance}),
  }});
  const store = createMemoryCatalogStore();
  const {report} = await runJob(store, upstream);
  assert.equal(report.failed, 1);
  assert.equal(report.published, 0);
  assert.deepEqual(upstream.titleRequests(id), ["show", ["batch", 1, 2, 3, 4, 5]]);
  assert.equal(await store.readShow(id), undefined);
  const work = await store.readWork(id);
  assert.equal(work.failures, 1);
  assert.deepEqual(work.stage.parts, {}, "no season from the mismatched batch was staged");
});

test("the run report carries counts only", async () => {
  const titles = new Map([[breakingBad, pilotTitle(breakingBad)]]);
  const upstream = new Upstream(titles, {hooks: {appended: (_id, number, season) => number === 2 ? OMIT : season}});
  const {report} = await runJob(createMemoryCatalogStore(), upstream);
  for (const key of ["seasonBatchRequests", "seasonsFetched", "batchSplits", "maxBatchBytes", "missingAppendedSeasons",
    "feedRequests", "recheckRequests", "changeSlotsUsed"]) {
    assert.ok(Number.isSafeInteger(report[key]) && report[key] >= 0, key);
  }
  assert.equal(report.missingAppendedSeasons, 1);
  assert.ok(!JSON.stringify(report).includes("Breaking Bad"));
});

test("a changed show picked ahead of the due order is counted as a change slot", async () => {
  const titles = new Map([[breakingBad, pilotTitle(breakingBad)], [severance, pilotTitle(severance)]]);
  const upstream = new Upstream(titles, {hooks: {history: () => ({changes: [{key: "status",
    items: [{time: "2026-12-03 06:00:00 UTC"}]}]})}});
  const store = createMemoryCatalogStore();
  await runJob(store, upstream);
  const lease = await store.acquire(later(1));
  await store.apply(lease.token, [[workPath(severance), {dueAt: "2026-01-01T00:00:00.000Z"}],
    [CONTROL, {token: null, leaseUntil: null}]]);
  upstream.feed = [breakingBad];
  const {report} = await runJob(store, upstream, {now: later(6)});
  assert.equal(report.feedRequests, 1);
  assert.equal(report.changeSlotsUsed, 1);
  assert.equal(report.recheckRequests, 1);
  assert.equal(report.attempted, 2);
});

test("a work row written before batching resumes its staged seasons in batches", async () => {
  // A stage left by the per-season path: seasons 1-2 staged, 3-5 still to fetch.
  const id = breakingBad;
  const upstream = new Upstream(new Map([[id, pilotTitle(id)]]));
  const store = createMemoryCatalogStore();
  const {stats} = await refreshWith(store, upstream, id, {requestLimit: 3, batched: false});
  assert.equal(stats.deferred, 1);
  assert.deepEqual(upstream.titleRequests(id), ["show", ["season", 1], ["season", 2]]);
  assert.deepEqual(Object.keys((await store.readWork(id)).stage.parts).map(Number), [1, 2]);
  upstream.requests.length = 0;
  const {report} = await runJob(store, upstream, {now: later(1)});
  assert.deepEqual(upstream.titleRequests(id), [["batch", 3, 4, 5]]);
  assert.equal(report.published, 1);
});

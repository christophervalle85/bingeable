"use strict";

const assert = require("node:assert/strict");
const test = require("node:test");
const {runCatalogJob} = require("./catalog-job-fixture.cjs");
const {createCatalogSource} = require("../catalog-source");
const {CONTROL, createMemoryCatalogStore, showPath, workPath} = require("../catalog-store");
const {runDiscoverVerification} = require("../discover-verification");

// IDs and declared season counts from the pre-release December 4 snapshot.
// Only the inventories below are synthetic; they make no claim about these shows.
const cohort = [
  [171802, 1], [294607, 1], [288672, 1], [259909, 2], [84773, 3], [326247, 1],
  [254630, 1], [247718, 3], [45790, 6], [153312, 4], [244447, 2], [130853, 2],
  [37854, 23], [292741, 1], [293607, 1], [218347, 2], [224377, 1], [81723, 6],
];
const ids = cohort.map(([id]) => id);
const projectID = "bingeable-b8e5e";
const campaign = "discover-20261204-18-v1";
const ledgerPath = "catalogJobs/" + campaign;
const onePiece = 37854;
const outsideCohort = 103540;
const hour = n => new Date(Date.UTC(2026, 11, 4, 12) + n * 3600000).toISOString();

// Episodes per season: two, except One Piece's 40, so its 23 seasons need
// three batches of at most 400 episodes. `dropAppended(id)` makes that show's
// batches come back without their seasons, as TMDB sometimes does, so each
// season is then requested on its own.
async function fixture({counts = new Map(cohort), respond, dropAppended = () => false} = {}) {
  const store = createMemoryCatalogStore();
  // The private cohort and the currently displayed ranking have different jobs.
  const ranking = [outsideCohort, ...ids.toReversed()];
  const metadata = ranking.map(showID => ({showID, name: "Fixture " + showID}));
  const {token} = await store.acquire(hour(-1));
  assert.equal(await store.publishDiscoverPage(token, ranking, hour(-1), metadata), "published");
  await store.apply(token, [[CONTROL, {token: null, leaseUntil: null}]]);

  const requests = [];
  const createSource = options => createCatalogSource({...options, apiKey: "offline-placeholder", fetchImpl: async url => {
    const route = /^\/3\/tv\/(\d+)(?:\/season\/(\d+))?$/.exec(url.pathname);
    assert.ok(route, "Unexpected external route: " + url.pathname);
    const id = Number(route[1]);
    const season = route[2] ? Number(route[2]) : null;
    const append = url.searchParams.get("append_to_response");
    const batch = append ? append.split(",").map(key => Number(/^season\/(\d+)$/.exec(key)[1])) : null;
    assert.ok(counts.has(id), "Requested a title outside the captured cohort: " + id);
    // A batch is recorded as {id, batch: [season numbers]}.
    requests.push(batch ? {id, batch} : {id, season});
    const status = respond?.(id, season) ?? 200;
    if (status !== 200) return new Response("{}", {status});
    const count = counts.get(id);
    const episodes = id === onePiece ? 40 : 2;
    const seasonID = number => id * 1000 + number;
    const seasonData = number => ({
      id: seasonID(number), season_number: number, episodes: Array.from({length: episodes}, (_, i) => i + 1).map(n => ({
        show_id: id, season_number: number, episode_number: n, air_date: "2025-01-02",
        episode_type: n === episodes ? "finale" : "standard",
      })),
    });
    const data = season === null ? {
      id, name: "Fixture " + id, status: "Returning Series",
      number_of_seasons: count, number_of_episodes: count * episodes, next_episode_to_air: null,
      last_episode_to_air: null, seasons: Array.from({length: count}, (_, i) => ({
        id: seasonID(i + 1), season_number: i + 1, episode_count: episodes, air_date: "2025-01-01",
      })),
    } : seasonData(season);
    if (batch && !dropAppended(id)) for (const number of batch) data["season/" + number] = seasonData(number);
    return new Response(JSON.stringify(data));
  }});
  return {store, requests, ranking, run: (h, overrides = {}) => runDiscoverVerification({
    projectID, campaign, store, createSource, now: hour(h), ...overrides,
  })};
}

async function checkQuietDailyRun(store, h) {
  const calls = [];
  const source = createCatalogSource({apiKey: "offline-placeholder", fetchImpl: async url => {
    calls.push(url.pathname);
    let data;
    if (url.pathname === "/3/tv/changes") data = {page: 1, total_pages: 0, results: []};
    else if (["/3/trending/tv/week", "/3/tv/popular"].includes(url.pathname)) {
      data = {results: ids.map(id => ({id, name: "Fixture " + id}))};
    } else {
      throw new Error("Unexpected quiet-day title fetch: " + url.pathname);
    }
    return new Response(JSON.stringify(data));
  }});
  const report = await runCatalogJob({store, source, now: hour(h)});
  assert.deepEqual(calls, ["/3/tv/changes", "/3/trending/tv/week", "/3/tv/popular"]);
  assert.equal(report.failed, 0);
  assert.deepEqual(report.errors, []);
}

test("the frozen cohort publishes independently of page rank and resumes only the last three One Piece seasons", async () => {
  const {store, requests, ranking, run} = await fixture();
  const first = await run(0);
  assert.equal(first.status, "running");
  assert.deepEqual(requests.filter(r => r.season === null).map(r => r.id), ids);
  const onePieceSeasons = () => requests.filter(r => r.id === onePiece && r.season !== null)
    .flatMap(r => r.batch ?? [r.season]);
  assert.deepEqual(onePieceSeasons(), Array.from({length: 20}, (_, i) => i + 1));
  const firstPage = await store.readDiscoverPage();
  assert.deepEqual(firstPage.cards.map(c => c.showID), ranking);
  assert.equal(firstPage.cards.find(c => c.showID === onePiece).readinessV2?.label ?? null, null);
  assert.deepEqual(firstPage.cards.find(c => c.showID === 84773).readinessV2.fullSeasons, [1, 2, 3]);

  const beforeResume = requests.length;
  const second = await run(24);
  assert.equal(second.status, "complete");
  assert.deepEqual(requests.slice(beforeResume), [{id: onePiece, batch: [21, 22, 23]}]);
  // 18 show requests, 8 single seasons, 9 one-batch shows and One Piece's 3 batches.
  assert.equal(requests.length, 18 + 8 + 9 + 3);
  assert.equal(second.requestsUsed, requests.length);
  assert.equal(second.completedRequests, requests.length);
  const ledger = await store.readCampaign(ledgerPath);
  assert.deepEqual(ledger.ids, ids);
  assert.deepEqual(ids.map(id => ledger.outcomes[id].status), ids.map(() => "checked"));
  const page = await store.readDiscoverPage();
  assert.deepEqual(page.cards.map(c => c.showID), ranking);
  const card = page.cards.find(c => c.showID === onePiece);
  assert.equal(card.readinessV2.fullSeries, false);
  assert.deepEqual(card.readinessV2.fullSeasons, Array.from({length: 23}, (_, i) => i + 1));
  assert.deepEqual(card.readinessV2.seasonProofs.map(p => p.observedAt), [...Array(20).fill(hour(0)), ...Array(3).fill(hour(24))]);
  const terminal = await run(48);
  assert.equal(terminal.skipped, true);
  assert.equal(requests.length, 38);
  assert.deepEqual(await store.readDiscoverPage(), page);
  await checkQuietDailyRun(store, 48);
});

test("a failed transport is charged and retries stop on the second failure or first 404", async () => {
  const retryID = ids[0];
  const missingID = ids[1];
  const {run, requests, store} = await fixture({respond(id) {
    if (id === retryID) return 503;
    if (id === missingID) return 404;
  }});
  await run(0);
  const pending = await store.readCampaign(ledgerPath);
  assert.equal(pending.requestsUsed, requests.length);
  assert.equal(pending.outcomes[retryID].status, "pending");
  assert.equal(pending.outcomes[retryID].failures, 1);
  const result = await run(2);
  assert.equal(result.status, "complete");
  assert.equal(result.failed, 2);
  assert.equal(result.checked, 16);
  const finished = await store.readCampaign(ledgerPath);
  assert.equal(finished.outcomes[retryID].failures, 2);
  assert.equal(finished.outcomes[missingID].failures, 1);
  assert.equal(requests.filter(r => r.id === retryID).length, 2);
  assert.equal(requests.filter(r => r.id === missingID).length, 1);
  assert.equal(finished.requestsUsed, requests.length);
  assert.equal(finished.completedRequests, requests.length);
  const page = await store.readDiscoverPage();
  for (const id of [retryID, missingID]) {
    assert.equal(page.cards.find(c => c.showID === id).readinessV2?.label ?? null, null);
  }
});

test("the 100-request cap survives retries and an older feed gap cannot restart a parked title", async () => {
  const counts = new Map(cohort);
  counts.set(ids.at(-1), 100);
  let firstTransport = true;
  // Its batches come back without seasons, so each of its 100 seasons costs a
  // request of its own, at most 25 season calls per run.
  const {run, store, requests} = await fixture({counts, dropAppended: id => id === ids.at(-1), respond() {
    if (firstTransport) { firstTransport = false; return 429; }
  }});
  const parkedID = ids.at(-1);
  const prior = await store.acquire(hour(-0.5));
  await store.apply(prior.token, [
    [showPath(parkedID), {showID: parkedID, name: "Existing catalog title"}],
    [CONTROL, {token: null, leaseUntil: null}],
  ]);
  assert.equal((await run(0)).status, "running");
  assert.equal(requests.length, 1);
  assert.equal((await run(1)).status, "running");
  // The per-show limit of 25 season calls a run spreads the parked title over
  // one more run before the cap (was capped at the third run, now the fourth).
  assert.equal((await run(2)).status, "running");
  const capped = await run(3);
  assert.equal(capped.status, "capped");
  assert.equal(capped.requestsUsed, 100);
  assert.equal(requests.length, 100);
  const ledger = await store.readCampaign(ledgerPath);
  assert.equal(ledger.completedRequests, 100);
  assert.equal(ledger.outcomes[onePiece].status, "checked");
  assert.equal(ledger.outcomes[parkedID].status, "pending");
  const page = await store.readDiscoverPage();
  assert.equal(page.cards.find(c => c.showID === parkedID).readinessV2?.label ?? null, null);
  assert.equal((await run(4)).skipped, true);
  assert.equal(requests.length, 100);
  assert.deepEqual(await store.readDiscoverPage(), page);
  // The daily worker is still scanning an older gap. Its next document is the
  // durable show whose partial inventory was parked at the campaign's cap.
  const sweep = await store.acquire(hour(4));
  const day = hour(0).slice(0, 10);
  await store.apply(sweep.token, [[CONTROL, {token: null, leaseUntil: null,
    lastChangeGap: {from: day, through: day, observedThrough: hour(0)},
    repair: {through: hour(0), after: String(parkedID - 1)},
  }]]);
  await checkQuietDailyRun(store, 24);
});

test("wrong project or campaign refuses to begin before creating work or touching the transport", async () => {
  const {run, store, requests} = await fixture();
  await assert.rejects(run(0, {projectID: "bingeable-prod"}), /campaign/i);
  await assert.rejects(run(0, {campaign: "other"}), /campaign/i);
  assert.equal(await store.readCampaign(ledgerPath), undefined);
  assert.deepEqual(requests, []);
});

test("a lost acknowledgement keeps its reservation and a capped receipt accounts for never-started titles", async () => {
  const counts = new Map(ids.map(id => [id, 30]));
  // Batches come back without seasons, so the titles still exhaust the 100
  // requests in one run, as they did before seasons were batched.
  const {run, store, requests} = await fixture({counts, dropAppended: () => true});
  const interrupted = {...store, async countCampaignRequest(token, path, completed, limit) {
    if (completed) throw new Error("Injected interruption after transport");
    return store.countCampaignRequest(token, path, completed, limit);
  }};
  await assert.rejects(run(0, {store: interrupted}), /Injected interruption/);
  const partial = await store.readCampaign(ledgerPath);
  assert.equal(partial.requestsUsed, 1);
  assert.equal(partial.completedRequests, 0);
  assert.equal(requests.length, 1);

  const capped = await run(1);
  assert.equal(capped.status, "capped");
  assert.equal(capped.requestsUsed, 100);
  assert.equal(capped.completedRequests, 99);
  assert.equal(requests.length, 100);
  const ledger = await store.readCampaign(ledgerPath);
  const untouched = ids.filter(id => !requests.some(r => r.id === id));
  assert.ok(untouched.length > 0);
  for (const id of untouched) {
    assert.equal(ledger.outcomes[id]?.status, "pending", "Unstarted title " + id + " should be reported");
    assert.equal(await store.readShow(id), undefined);
  }
  assert.equal((await run(24)).skipped, true);
  assert.equal(requests.length, 100);
  await checkQuietDailyRun(store, 24);
});

test("a recent-looking show summary without an active verified generation still gets its full inventory", async () => {
  const {run, requests, store} = await fixture();
  const id = ids[0];
  const {token} = await store.acquire(hour(-0.5));
  await store.apply(token, [
    [showPath(id), {showID: id, name: "Fixture " + id, readinessV2: {
      ruleVersion: 2, lifecycle: "ongoing", sourceObservedAt: hour(0), fullSeasons: [],
      fullSeasonCount: null, fullSeries: false, label: null,
    }}],
    [workPath(id), {active: null, dueAt: null}],
    [CONTROL, {token: null, leaseUntil: null}],
  ]);
  await run(0);
  assert.deepEqual(requests.filter(r => r.id === id), [{id, season: null}, {id, season: 1}]);
  assert.deepEqual((await store.readShow(id)).readinessV2.fullSeasons, [1]);
});

test("with less than a batch timeout left, the campaign never starts a season batch", async t => {
  const start = performance.now();
  let jumped = false;
  // The campaign's deadline is 470 s after it starts. From the first TMDB
  // request on, 29 s remain: enough for single seasons, not for a batch.
  t.mock.method(performance, "now", () => start + (jumped ? 470000 - 29000 : 0));
  const {run, requests, store} = await fixture({respond() { jumped = true; }});
  const result = await run(0);
  assert.equal(result.status, "running");
  assert.deepEqual(requests.filter(r => r.batch), [], "no batch was started");
  assert.deepEqual(requests.filter(r => r.season === null).map(r => r.id), ids);
  const ledger = await store.readCampaign(ledgerPath);
  for (const [id, count] of cohort) {
    if (count === 1) assert.equal(ledger.outcomes[id].status, "checked", String(id));
    else assert.deepEqual(ledger.outcomes[id], {status: "pending", reason: "staged_inventory", failures: 0}, String(id));
  }
});

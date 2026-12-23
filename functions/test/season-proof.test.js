"use strict";

const assert = require("node:assert/strict");
const test = require("node:test");
const {runCatalogJob} = require("./catalog-job-fixture.cjs");
const {createMemoryCatalogStore} = require("../catalog-store");
const {makeCard} = require("../discover-page");
const {nextCatalogCheck} = require("../catalog-schedule");
const {evaluateSeasonProofs} = require("../catalog-readiness");
const {createCatalogSource} = require("../catalog-source");

const id = 37854;
const start = Date.parse("2026-12-04T12:00:00Z");
const hour = n => new Date(start + n * 3600000).toISOString();
// `perSeason` episodes in each season; the last one is the finale.
function fixture(n, perSeason = 2) {
  const headers = Array.from({length: n}, (_, i) => ({id: 20 + i, season_number: i + 1, episode_count: perSeason, air_date: "2025-01-01"}));
  const show = {id, name: "Synthetic", status: "Returning Series", number_of_seasons: n, number_of_episodes: perSeason*n,
    next_episode_to_air: null, last_episode_to_air: null, seasons: headers};
  const episodes = headers.map(h => ({id: h.id, season_number: h.season_number, episodes: Array.from({length: perSeason}, (_, i) => i + 1).map(number => ({
    show_id:id, season_number:h.season_number, episode_number:number, air_date:"2025-01-02",
    episode_type:number===perSeason ? "finale" : "standard",
  }))}));
  const store = createMemoryCatalogStore();
  async function tick(hours, change) {
    const history = change ? {changes: [change]} : undefined;
    const calls = [];
    const source = createCatalogSource({apiKey:"offline",fetchImpl: async url => {
      const path = url.pathname;
      const append = url.searchParams.get("append_to_response");
      // A batch is recorded with its appended seasons, e.g. "/3/tv/37854?season/1,season/2".
      calls.push(append ? path + "?" + append : path);
      let data;
      if (append) {
        assert.equal(path, "/3/tv/"+id);
        data = structuredClone(show);
        for (const key of append.split(",")) data[key] = episodes[Number(/^season\/(\d+)$/.exec(key)[1])-1];
      }
      else if (path === "/3/tv/changes") data = {page:1,total_pages:1,results:change ? [{id}] : []};
      else if (path === "/3/tv/popular" || path === "/3/trending/tv/week") data = {results:[{id}]};
      else if (path === "/3/tv/"+id+"/changes") data = history;
      else if (path === "/3/tv/"+id) data = show;
      else {
        const season = /^\/3\/tv\/37854\/season\/(\d+)$/.exec(path);
        assert.ok(season, path);
        data = episodes[Number(season[1])-1];
      }
      return new Response(JSON.stringify(data));
    }});
    const report = await runCatalogJob({store, source, now:hour(hours)});
    return {report, calls, row:await store.readShow(id), work:await store.readWork(id)};
  }
  return {show,episodes,tick,store};
}

test("23-season ongoing generation can finish on a later day without renewing its first 20 episode observations", async () => {
  // 40 episodes a season makes batches of 10 seasons (400 episodes), so the
  // two batches a run allows stage 20 seasons and the last 3 wait a day.
  // (Was 2 episodes a season under the old limit of 20 seasons per run.)
  const {tick} = fixture(23, 40);
  const first = await tick(0);
  assert.deepEqual(first.calls.filter(path => path.includes("?")).map(path => path.split(",").length), [10, 10]);
  assert.equal(first.work.stage.parts[20].observedAt,hour(0));
  assert.equal(first.row, undefined);
  const second = await tick(24);
  assert.equal(second.row.readiness.label,null);
  const proof = second.row.readinessV2;
  assert.equal(proof.ruleVersion,2);
  assert.equal(proof.label,"23 full seasons");
  assert.equal(proof.fullSeries,false);
  assert.deepEqual(proof.seasonProofs.map(p => p.observedAt),[...Array(20).fill(hour(0)),...Array(3).fill(hour(24))]);
  assert.equal(proof.verifiedAt,hour(0));
  assert.equal(second.work.dueAt,null);
  const third = await tick(72);
  assert.ok(!third.calls.some(path=>path.startsWith("/3/tv/"+id)));
  assert.deepEqual(third.row.readinessV2, proof);
  const card = makeCard(id,third.row,hour(72),{assuredThrough:hour(72)});
  assert.equal(card.readinessV2.label,"23 full seasons");
  assert.equal(card.readinessV2.expiresAt,hour(120));
  assert.equal(card.readinessV2.verifiedAt,hour(0));
  for (const context of [undefined, {assuredThrough:hour(24)},{assuredThrough:hour(72),blocked:true},
    {assuredThrough:hour(72),invalidBefore:hour(1)}]) {
    const blocked = makeCard(id,third.row,hour(72),context);
    assert.equal(blocked.readinessV2,null);
    assert.equal(blocked.readiness,undefined);
  }
});

test("23 two-episode seasons fit in two batches and verify in one run", async () => {
  const {tick} = fixture(23);
  const first = await tick(0);
  assert.deepEqual(first.calls.filter(path => path.includes("?")).map(path => path.split(",").length), [20, 3]);
  assert.equal(first.report.published, 1);
  assert.equal(first.report.deferred, 0);
  const proof = first.row.readinessV2;
  assert.equal(proof.label, "23 full seasons");
  assert.deepEqual(proof.seasonProofs.map(p => p.observedAt), Array(23).fill(hour(0)));
});

test("header-only and scoped episode changes retain original observations of unaffected seasons", async () => {
  const {show,episodes,tick} = fixture(3);
  await tick(0);
  show.status="Ended";
  const status = await tick(48,{key:"status",items:[{time:hour(47)}]});
  assert.equal(status.row.readinessV2.fullSeries,true);
  assert.deepEqual(status.row.readinessV2.seasonProofs.map(p=>p.observedAt),Array(3).fill(hour(0)));
  assert.ok(!status.calls.some(path=>path.includes("/season/")));
  episodes[1].episodes[1].episode_type = "standard";
  const corrected = await tick(72,{key:"episode",items:[{time:hour(71),value:{season_number:2}}]});
  assert.deepEqual(corrected.calls.filter(path=>path.includes("/season/")),["/3/tv/"+id+"/season/2"]);
  const r = corrected.row.readinessV2;
  assert.deepEqual(r.fullSeasons,[1,3]);
  assert.equal(r.watchThroughSeason,1);
  assert.equal(r.label,"Season 3 complete");
  assert.equal(r.fullSeasonCount,null);
  assert.equal(r.fullSeries,false);
  assert.deepEqual(r.seasonProofs.map(p=>p.observedAt),[hour(0),hour(0)]);
  // A malformed season response cannot revive that season's old proof.
  episodes[0].episodes.pop();
  const partial = await tick(96,{key:"episode",items:[{time:hour(95)}]});
  assert.equal(partial.report.published, 1);
  assert.deepEqual(partial.row.readinessV2.fullSeasons, [3]);
  assert.equal(partial.row.readinessV2.fullSeasonCount, null);
});

test("a prospective finale wakes the title after its UTC air date without polling ordinary episodes", async () => {
  const {show,tick}=fixture(2);
  const event={season_number:2,episode_number:2,episode_type:"finale",air_date:"2026-12-05"};
  show.next_episode_to_air=event;
  const initial=await tick(0);
  assert.equal(initial.work.dueAt,"2026-12-06T00:00:00.000Z");
  assert.deepEqual(initial.row.readinessV2.fullSeasons,[1]);
  const early=await tick(23);
  assert.ok(!early.calls.some(path=>path.startsWith("/3/tv/"+id)));
  show.next_episode_to_air=null;
  show.last_episode_to_air=event;
  const eligible=await tick(36);
  assert.deepEqual(eligible.calls.filter(path=>path.includes("/season/")),["/3/tv/"+id+"/season/2"]);
  assert.deepEqual(eligible.row.readinessV2.fullSeasons,[1,2]);
  assert.equal(eligible.work.dueAt,null);
  const later=await tick(72);
  assert.ok(!later.calls.some(path=>path.startsWith("/3/tv/"+id)));
});

test("inconclusive finale checks stop after three waits; a later episode gets its own budget", () => {
  const {show}=fixture(2);
  const event={season_number:2,episode_number:2,air_date:"2026-12-03"};
  show.last_episode_to_air=event;
  const input={show,readiness:{fullSeries:false,fullSeasons:[]}};
  let last={};
  let now=hour(0);
  for (const offset of [6,12,24]) {
    const result=nextCatalogCheck({...input,...last,now});
    assert.equal(Date.parse(result.dueAt)-Date.parse(now),offset*3600000);
    last=result;
    now=result.dueAt;
  }
  assert.equal(nextCatalogCheck({...input,...last,now}).dueAt,null);
  show.last_episode_to_air={...event,air_date:now.slice(0,10)};
  const newEvent=nextCatalogCheck({...input,...last,now});
  assert.equal(newEvent.unconfirmedChecks,0);
  assert.ok(newEvent.dueAt);
});

test("an inventory fetched on the scheduled air day cannot turn into proof solely by advancing the clock", () => {
  const {show,episodes}=fixture(1);
  episodes[0].episodes[1].air_date=hour(0).slice(0,10);
  const r=evaluateSeasonProofs({show,seasons:episodes},hour(0),hour(72),{1:{observedAt:hour(0)}});
  assert.deepEqual(r.seasonProofs,[]);
  assert.equal(r.label,null);
});

test("an exact count never crosses the air date of a pending season in either cached or later projections", () => {
  const {show, episodes} = fixture(2);
  show.next_episode_to_air = {season_number: 2, episode_number: 2, air_date: "2026-12-12"};
  const proof = evaluateSeasonProofs({show, seasons: episodes}, hour(0), hour(0),
    {1: {observedAt: hour(0)}});
  assert.equal(proof.fullSeasonCount, 1);
  const row = {showID: id, name: "Fixture", seasonCount: 2, readinessV2: proof};
  const at = n => makeCard(id, row, hour(n), {assuredThrough: hour(n)}).readinessV2;
  assert.equal(at(0).fullSeasonCount, 1);
  for (const offset of [180, 215]) {
    assert.equal(at(offset).fullSeasonCount, null);
    assert.deepEqual(at(offset).fullSeasons, [1]);
  }
});

test("an advertised finale with a repeatedly malformed season inventory stops after its retry allowance", async () => {
  const {show, episodes, tick} = fixture(2);
  const event = {season_number: 2, episode_number: 2, episode_type: "finale", air_date: "2026-12-05"};
  show.next_episode_to_air = event;
  await tick(0);
  show.next_episode_to_air = null;
  show.last_episode_to_air = event;
  episodes[1].episodes.pop();
  for (const hours of [36,42,54,78]) {
    const result = await tick(hours);
    assert.deepEqual(result.row.readinessV2.fullSeasons, [1]);
    assert.equal(result.report.failed, 0);
    assert.equal(result.calls.filter(path => path.includes("/season/")).length, 1);
    if (hours === 78) assert.equal(result.work.dueAt, null);
  }
  const idle = await tick(102);
  assert.ok(!idle.calls.some(path => path.startsWith("/3/tv/" + id)));
});

test("the shared page fences a pending edit before its title is refreshed, and cannot revive old claims from rank metadata", async () => {
  const {CONTROL, workPath, showPath} = require("../catalog-store");
  const {store, tick} = fixture(2);
  await tick(0);
  assert.equal((await store.readDiscoverPage()).cards[0].readinessV2.label, "2 full seasons");
  const {token} = await store.acquire(hour(60));
  await store.apply(token, [[CONTROL, {feedCurrent: true, feedHealthyThrough: hour(60)}]]);
  assert.equal(await store.publishDiscoverPage(token, null, hour(60)), "published");
  assert.equal((await store.readDiscoverPage()).cards[0].readinessV2.verifiedAt, hour(0));
  await store.apply(token, [[workPath(id), {window: {startDate: "2026-12-06", endDate: "2026-12-06"}}]]);
  await store.publishDiscoverPage(token, null, hour(61));
  const blocked = (await store.readDiscoverPage()).cards[0];
  assert.equal(blocked.readinessV2, null);
  assert.equal(blocked.readiness, undefined);
  await store.apply(token, [[workPath(id), {window: null}], [CONTROL, {feedCurrent: false}]]);
  await store.publishDiscoverPage(token, null, hour(62));
  assert.equal((await store.readDiscoverPage()).cards[0].readinessV2, null);
  await store.apply(token, [[showPath(id), {name: ""}]]);
  await store.publishDiscoverPage(token, null, hour(63));
  const fallback = (await store.readDiscoverPage()).cards[0];
  assert.equal(fallback.name, "Synthetic");
  assert.equal(fallback.readinessV2, undefined);
  assert.equal(fallback.readiness, undefined);
});

test("fresh direct title evidence can cover a missing shared heartbeat but cannot clear a coverage gap or pending work", () => {
  const {servingContext} = require("../discover-page");
  const {show, episodes} = fixture(1);
  const r = evaluateSeasonProofs({show, seasons: episodes}, hour(0), hour(1), {1: {observedAt: hour(1)}});
  const row = {showID: id, name: "Test", seasonCount: 1, readinessV2: r};
  const work = {active: {proofVersion: 2}};
  for (const control of [{}, {feedCurrent: false, feedHealthyThrough: hour(46)}]) {
    const context = servingContext(row, work, control);
    assert.equal(makeCard(id, row, hour(46), context).readinessV2.expiresAt, hour(48));
    assert.equal(makeCard(id, row, hour(48), context).readinessV2, null);
  }
  const gap = {feedCurrent: true, feedHealthyThrough: hour(48), lastChangeGap: {observedThrough: hour(2)}};
  assert.equal(makeCard(id, row, hour(48), servingContext(row, work, gap)).readinessV2, null);
  for (const unsafe of [undefined, {...work, forceSeasonRefresh: true}, {...work, dirtySeasons:[1]}]) {
    assert.equal(makeCard(id, row, hour(1), servingContext(row, unsafe, {})).readinessV2, null);
  }
});

test("rank metadata introduces new titles without copying a ranking's unsupported readiness fields", async () => {
  const store = createMemoryCatalogStore();
  const routes = [];
  const source = createCatalogSource({apiKey:"offline", requestLimit: 3, fetchImpl: async url => {
    routes.push(url.pathname);
    return {ok: true, json: () => url.pathname.endsWith("/changes") ? {page:1,total_pages:0,results:[]} :
      {results:[{id, name:"New title", poster_path:"/a.jpg", readinessV2:{label:"Full series"}}]}};
  }});
  await runCatalogJob({store, source, now:hour(0)});
  const [card] = (await store.readDiscoverPage()).cards;
  assert.deepEqual(card, {showID:id, name:"New title", overview:"", genres:[], posterPath:"/a.jpg"});
  assert.equal(routes.length, 3);
  assert.equal((await store.readWork(id)).dueAt, hour(0));
});

test("a sparse season on first verification preserves independent complete seasons and refetches the sparse part on change", async () => {
  const {episodes, tick} = fixture(2);
  const terminal = episodes[1].episodes.pop();
  const initial = await tick(0);
  assert.equal(initial.report.failed, 0);
  assert.deepEqual(initial.row.readinessV2.fullSeasons, [1]);
  assert.equal(initial.row.readinessV2.fullSeasonCount, null);
  assert.equal(initial.row.readinessV2.fullSeries, false);
  assert.equal(initial.work.active.parts[2].count, 0);
  episodes[1].episodes.push(terminal);
  const unrelated = await tick(6, {key: "status", items: [{time: hour(5)}]});
  assert.ok(!unrelated.calls.some(path => path.includes("/season/")));
  const restored = await tick(12, {key: "episode", items: [{time: hour(11), value: {season_number: 2}}]});
  assert.deepEqual(restored.calls.filter(path => path.includes("/season/")), ["/3/tv/" + id + "/season/2"]);
  assert.deepEqual(restored.row.readinessV2.fullSeasons, [1, 2]);
  assert.deepEqual(restored.row.readinessV2.seasonProofs.map(p => p.observedAt), [hour(0), hour(12)]);
});

test("an old recovery sweep respects the campaign cap while a subsequent gap can wake the title", async () => {
  const {CONTROL, workPath} = require("../catalog-store");
  const store = createMemoryCatalogStore({shows: [{showID: id, name: "Parked"}]});
  const parked = hour(0);
  for (const [i, cutoff] of [parked, hour(12)].entries()) {
    const {token} = await store.acquire(hour(13 + i * 2));
    await store.apply(token, [[CONTROL, {scanDone: true, repair: {through: cutoff, after: null},
      feed: {day: hour(13 + i*2).slice(0,10), page: 1, open: true}, token: null, leaseUntil: null}],
      [workPath(id), {campaignParkedAt: parked, dueAt: null}]]);
    const source = createCatalogSource({apiKey: "offline", requestLimit: 1,
      fetchImpl: async () => ({ok: true, json: () => ({page: 1, total_pages: 1, results: []})})});
    const run = await runCatalogJob({store, source, now: hour(14 + i*2)});
    assert.equal(run.recoveryQueued, i);
    assert.equal((await store.readWork(id)).dueAt, i ? hour(16) : null);
  }
});

test("a parked title ignores old feed days and old events on the parking day, and wakes for a later correction", async t => {
  const {CONTROL, workPath} = require("../catalog-store");
  const before = hour(-24).slice(0, 10);
  const parkingDay = hour(0).slice(0, 10);
  for (const scenario of [
    {name: "earlier feed day, undated event", day: before, history: 0, refresh: 0},
    {name: "previously queued undated earlier window", day: before, queued: true, history: 0, refresh: 0},
    {name: "same day earlier timestamp", day: parkingDay, time: hour(-1), history: 1, refresh: 0},
    {name: "same timestamp as parking", day: parkingDay, time: hour(0), history: 1, refresh: 0},
    {name: "same day later timestamp", day: parkingDay, time: hour(1), history: 1, refresh: 1},
    {name: "overlapping undated possible correction", day: parkingDay, history: 1, refresh: 1},
  ]) await t.test(scenario.name, async () => {
    const {show, episodes} = fixture(1);
    const store = createMemoryCatalogStore({shows: [{showID: id, name: show.name}]});
    const {token} = await store.acquire(hour(0));
    const seedWork = {campaignParkedAt: hour(0), forceSeasonRefresh: true, dueAt: null, refreshDueAt: null};
    if (scenario.queued) Object.assign(seedWork, {dueAt: hour(0), window: {startDate: before, endDate: before}});
    await store.apply(token, [[workPath(id), seedWork], [CONTROL, {scanDone: true,
      feed: {day: before, page: 1, open: false}, token: null, leaseUntil: null}]]);
    const calls = [];
    const source = createCatalogSource({apiKey: "offline", fetchImpl: async url => {
      let data;
      const path = url.pathname;
      calls.push(path);
      if (path === "/3/tv/changes") {
        const changed = !scenario.queued && url.searchParams.get("start_date") === scenario.day;
        data = {page: 1, total_pages: 1, results: changed ? [{id}] : []};
      } else if (path === "/3/tv/" + id + "/changes") {
        data = {changes: [{key: "status", items: [{time: scenario.time}]}]};
      } else if (path === "/3/tv/" + id) {
        data = show;
      } else if (path === "/3/tv/" + id + "/season/1") {
        data = episodes[0];
      } else {
        assert.ok(["/3/trending/tv/week", "/3/tv/popular"].includes(path));
        data = {results: []};
      }
      return new Response(JSON.stringify(data));
    }});
    const report = await runCatalogJob({store, source, now: hour(24)});
    assert.deepEqual(report.errors, []);
    assert.equal(calls.filter(path => path === "/3/tv/" + id + "/changes").length, scenario.history);
    assert.equal(calls.filter(path => path === "/3/tv/" + id).length, scenario.refresh);
    assert.equal(calls.filter(path => path.endsWith("/season/1")).length, scenario.refresh);
    assert.equal((await store.readWork(id)).dueAt, null);
  });
});

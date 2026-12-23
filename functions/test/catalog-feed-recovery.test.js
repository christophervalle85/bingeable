"use strict";

const assert = require("node:assert/strict");
const test = require("node:test");
const {runCatalogJob} = require("./catalog-job-fixture.cjs");
const {createCatalogSource} = require("../catalog-source");
const {CONTROL, createMemoryCatalogStore} = require("../catalog-store");
const pilot = require("../../bingeable/Data/Repositories/pilot-catalog.json");

const observedDay = "2026-12-04";
const nextDay = "2026-12-05";

function onePage(page, ids = []) {
  return {page, total_pages: 1, total_results: ids.length, results: ids.map(id => ({id}))};
}

function stabilizedFeed(day, page) {
  if (day !== observedDay) return onePage(page);
  const response = onePage(page, [1, 2, 3, 4, 5, 6, 7, 8]);
  if (page !== 1) response.results = [];
  return response;
}

// The saved Dec 4 replay recorded counts and statuses, not title IDs.
function recordedPage(page) {
  if (page === 1) {
    return {page, total_pages: 3, total_results: 283,
      results: Array.from({length: 100}, (_, index) => ({id: index + 1}))};
  }
  assert.equal(page, 2);
  return {page, total_pages: 1, total_results: 8, results: []};
}

// `dropAppended` makes every batch come back without its appended seasons, so
// each season is then requested on its own, as when TMDB leaves them out.
async function fixture(id = 94605, {dropAppended = false} = {}) {
  const title = structuredClone(pilot.titles.find(row => row.show.id === id));
  const store = createMemoryCatalogStore();
  let discoverTitle = true;

  // The normal HTTP adapter enforces the request budget. Its only transport
  // here is this local callback, including discovery, the feed and show data.
  async function tick(now, feed = (_day, page) => onePage(page), requestLimit = 20) {
    const pages = [];
    const seasons = [];
    const histories = [];
    const source = createCatalogSource({apiKey: "offline", requestLimit, fetchImpl: async url => {
      let body;
      let status = 200;
      const path = url.pathname;
      if (path === "/3/tv/changes") {
        const day = url.searchParams.get("start_date");
        const page = Number(url.searchParams.get("page"));
        pages.push({day, page});
        body = feed(day, page);
        if (typeof body === "number") status = body;
      } else if (path === "/3/trending/tv/week" || path === "/3/tv/popular") {
        body = {results: discoverTitle ? [{id}] : []};
      } else if (path === "/3/tv/" + id + "/changes") {
        histories.push(url.searchParams.get("start_date"));
        const editTime = url.searchParams.get("end_date") + "T00:00:00Z";
        body = {changes: [{key: "episode", items: [{time: editTime}]}]};
      } else if (path === "/3/tv/" + id && url.searchParams.has("append_to_response")) {
        // A batch of appended seasons, built from the same per-season captures.
        // The pilot capture has no season ids; TMDB's listing does.
        body = structuredClone(title.show);
        body.seasons = body.seasons.map(row => ({...row, id: id * 1000 + row.season_number}));
        for (const key of url.searchParams.get("append_to_response").split(",")) {
          const number = Number(/^season\/(\d+)$/.exec(key)[1]);
          const season = title.seasons.find(row => row.season_number === number);
          assert.ok(season, "Unexpected fixture season: " + number);
          if (dropAppended) continue;
          seasons.push(number);
          body[key] = season;
        }
      } else if (path === "/3/tv/" + id) {
        body = title.show;
      } else {
        const season = title.seasons.find(row => path === "/3/tv/" + id + "/season/" + row.season_number);
        assert.ok(season, "Unexpected fixture request: " + path);
        seasons.push(season.season_number);
        body = season;
      }
      return new Response(JSON.stringify(body), {status});
    }});
    const report = await runCatalogJob({store, source, now: new Date(now), titleLimit: 1});
    assert.ok(report.attempted <= 1);
    assert.ok(source.requestCount <= requestLimit);
    assert.equal(report.failed, 0);
    return {report, pages, seasons, histories};
  }

  await tick("2026-12-03T22:00:00Z");
  assert.equal((await store.readShow(id)).readiness.fullSeries, true);
  assert.equal((await store.readWork(id)).dueAt, null);
  discoverTitle = false;
  return {id, title, store, tick};
}

async function restoreLegacyCursor(store, at) {
  const {token} = await store.acquire(at);
  await store.apply(token, [[CONTROL, {feed: {day: observedDay, page: 2, open: true, restarted: true},
    token: null, leaseUntil: null}]]);
}

for (const legacy of [false, true]) {
  test("a shrinking change feed recovers an omitted durable title from " +
    (legacy ? "a previously restarted page 2" : "page 1"), async () => {
    const {id, title, store, tick} = await fixture();
    if (legacy) await restoreLegacyCursor(store, observedDay + "T03:00:00Z");
    // Keep the show and its season headers identical. Only refreshing the
    // episode list can revoke the old durable full-series label.
    title.seasons.find(s => s.season_number === 2).episodes.at(-1).episode_type = "standard";
    const first = await tick(observedDay + "T04:21:00Z", (day, page) =>
      day === observedDay ? recordedPage(page) : onePage(page), 25);
    const requests = first.pages.filter(p => p.day === observedDay).map(p => p.page);
    assert.ok(requests.includes(2));
    if (!legacy) assert.equal(requests[0], 1);

    const reopened = await tick(observedDay + "T10:21:00Z", stabilizedFeed);
    const closed = await tick(nextDay + "T04:21:00Z", stabilizedFeed);
    assert.ok(closed.pages.some(p => p.day === nextDay), "Subsequent UTC days should remain reachable");
    await tick(nextDay + "T10:21:00Z");
    const recovered = (await store.readShow(id)).readiness;
    assert.deepEqual({
      reopenedFromPageOne: reopened.pages.some(p => p.day === observedDay && p.page === 1),
      fullSeries: recovered.fullSeries, fullSeasons: recovered.fullSeasons,
    }, {reopenedFromPageOne: true, fullSeries: false, fullSeasons: [1]},
    "Later runs must revisit page 1 and correct a durable claim even when the edit stays absent");

    // A subsequent known change restores the finale. Duplicate IDs must
    // still yield one history check and one coherent publication.
    title.seasons.find(s => s.season_number === 2).episodes.at(-1).episode_type = "finale";
    const changed = await tick(nextDay + "T16:21:00Z", (_day, page) => onePage(page, [id, id]));
    assert.deepEqual(changed.histories, [nextDay]);
    assert.equal(changed.report.published, 1);
    assert.equal((await store.readShow(id)).readiness.fullSeries, true);
  });
}

for (const legacy of [false, true]) {
  test("midnight rollover repairs an omitted edit after " +
    (legacy ? "a legacy page-2 restart" : "an unfinished 283-result open day"), async () => {
    const {id, title, tick, store} = await fixture();
    await tick(observedDay + "T00:01:00Z");
    if (legacy) {
      await restoreLegacyCursor(store, observedDay + "T23:00:00Z");
    } else {
      // Only page 1 is read before midnight. There is no contradictory open-day response.
      const open = await tick(observedDay + "T23:00:00Z", (_day, page) => recordedPage(page), 5);
      assert.deepEqual(open.pages, [{day: observedDay, page: 1}]);
    }
    title.seasons[1].episodes.at(-1).episode_type = "standard";
    const rollover = await tick(nextDay + "T00:01:00Z", stabilizedFeed);
    const later = await tick(nextDay + "T06:01:00Z", stabilizedFeed);
    const pages = [...rollover.pages, ...later.pages];
    assert.ok(pages.some(p => p.day === observedDay && p.page === 1), "Re-read the prior day after it closes");
    assert.ok(pages.some(p => p.day === nextDay && p.page === 1), "Keep today's feed reachable");
    const readiness = (await store.readShow(id)).readiness;
    assert.equal(readiness.fullSeries, false, "The final one-page listing cannot account for the omitted edit");
    assert.deepEqual(readiness.fullSeasons, [1]);
    assert.ok([...rollover.seasons, ...later.seasons].includes(2), "Verify the changed season's episodes");
  });
}

test("midnight rollover of a completed stable day avoids unnecessary title refreshes", async () => {
  const {id, tick, store} = await fixture();
  const unchanged = (await store.readShow(id)).readiness;
  const stable = (_day, page) => onePage(page, [1, 2, 3, 4, 5, 6, 7, 8]);
  await tick(observedDay + "T23:00:00Z", stable);
  const closed = await tick(nextDay + "T00:01:00Z", stable);
  assert.ok(closed.pages.some(p => p.day === observedDay && p.page === 1));
  assert.ok(closed.pages.some(p => p.day === nextDay && p.page === 1));
  assert.equal(closed.report.changeGaps, 0);
  assert.deepEqual(closed.seasons, []);
  assert.deepEqual((await store.readShow(id)).readiness, unchanged);
});

test("a transient feed failure retries the affected day and processes the recovered change", async () => {
  const {id, title, tick, store} = await fixture();
  const failed = await tick(observedDay + "T04:21:00Z", (day, page) => day === observedDay ? 503 : onePage(page));
  assert.ok(failed.report.errors.length > 0);
  assert.deepEqual(failed.seasons, []);
  assert.equal((await store.readShow(id)).readiness.fullSeries, true);

  title.show.status = "Returning Series";
  const retry = await tick(observedDay + "T10:21:00Z", (day, page) => onePage(page, day === observedDay ? [id] : []));
  assert.ok(retry.pages.some(p => p.day === observedDay && p.page === 1));
  assert.deepEqual(retry.histories, [observedDay]);
  assert.equal((await store.readShow(id)).readiness.lifecycle, "ongoing");
  assert.equal((await store.readShow(id)).readiness.fullSeries, false);
});

test("changed totals across invocations trigger recovery even when the requested page still exists", async () => {
  const {id, title, tick, store} = await fixture();
  await tick(observedDay + "T00:01:00Z");
  title.seasons[1].episodes.at(-1).episode_type = "standard";
  const first = await tick(observedDay + "T04:21:00Z", (_day, page) => recordedPage(page), 5);
  assert.deepEqual(first.pages, [{day: observedDay, page: 1}]);

  // Three pages still exist. One ID disappeared between invocations, so the
  // original page boundary can omit an edit even though page 2 returns 200.
  const stable = (day, page) => {
    if (day !== observedDay) return onePage(page);
    const count = page === 3 ? 82 : 100;
    return {page, total_pages: 3, total_results: 282,
      results: Array.from({length: count}, (_, i) => ({id: (page - 1) * 100 + i + 1}))};
  };
  const second = await tick(observedDay + "T10:21:00Z", stable);
  assert.ok(second.pages.some(p => p.page === 2));
  await tick(observedDay + "T16:21:00Z", stable);
  await tick(nextDay + "T04:21:00Z", stable);
  const readiness = (await store.readShow(id)).readiness;
  assert.equal(readiness.fullSeries, false);
  assert.deepEqual(readiness.fullSeasons, [1]);
});

test("overlapping gaps let a multi-run season refresh progress and catch edits to already-staged episodes", async () => {
  // Breaking Bad has five regular seasons. One batch would fetch them all, so
  // the batches here come back without their seasons and each is fetched alone.
  const {id, title, tick, store} = await fixture(1396, {dropAppended: true});
  title.seasons[4].episodes.at(-1).episode_type = "standard";
  const fetchedWhileGapsContinued = [];
  let editedStagedSeason = false;
  let gaps = 0;
  for (const day of ["2026-12-04", "2026-12-05", "2026-12-06", "2026-12-07", "2026-12-08", "2026-12-09"]) {
    // Each day's first available tick finds the previous day unavailable.
    // Seven requests cannot fetch all five seasons when starting a repair.
    const run = await tick(day + "T04:21:00Z", (date, page) => date < day ? 410 : onePage(page), 7);
    fetchedWhileGapsContinued.push(...run.seasons);
    gaps += run.report.changeGaps;
    if (!editedStagedSeason && run.seasons.includes(1)) {
      assert.ok(!run.seasons.includes(5));
      title.seasons[0].episodes.at(-1).episode_type = "standard";
      editedStagedSeason = true;
    }
  }
  assert.ok(editedStagedSeason);
  assert.ok(gaps > 1);
  assert.ok(fetchedWhileGapsContinued.includes(5), "New gaps must not continually restart the same first seasons");
  for (const now of ["2026-12-09T10:21:00Z", "2026-12-09T16:21:00Z", "2026-12-09T22:21:00Z"]) {
    await tick(now, (_day, page) => onePage(page), 7);
  }
  const readiness = (await store.readShow(id)).readiness;
  assert.equal(readiness.fullSeries, false);
  assert.deepEqual(readiness.fullSeasons, [2, 3, 4]);
});

test("batched: overlapping gaps let a refresh that spans runs progress and catch edits to already-staged seasons", async () => {
  const {id, title, tick, store} = await fixture(1396); // Breaking Bad: one batch covers its five seasons.
  title.seasons[4].episodes.at(-1).episode_type = "standard";
  const fetchedWhileGapsContinued = [];
  let editedStagedSeason = false;
  let spannedRuns = false;
  let gaps = 0;
  for (const day of ["2026-12-04", "2026-12-05", "2026-12-06", "2026-12-07", "2026-12-08", "2026-12-09"]) {
    // Each day's first tick finds the previous day unavailable. Four requests
    // fit the feed, the ranking and either the show or its batch, not both.
    const before = (await store.readWork(id))?.stage;
    const run = await tick(day + "T04:21:00Z", (date, page) => date < day ? 410 : onePage(page), 4);
    if (before && !before.parts?.[1] && run.seasons.length) spannedRuns = true;
    fetchedWhileGapsContinued.push(...run.seasons);
    gaps += run.report.changeGaps;
    if (!editedStagedSeason && run.seasons.includes(1)) {
      title.seasons[0].episodes.at(-1).episode_type = "standard";
      editedStagedSeason = true;
    }
  }
  assert.ok(spannedRuns, "a stage started in one run was continued by the batch in a later run");
  assert.ok(editedStagedSeason);
  assert.ok(gaps > 1);
  assert.ok(fetchedWhileGapsContinued.includes(5), "New gaps must not continually restart the same first seasons");
  for (const now of ["2026-12-09T10:21:00Z", "2026-12-09T16:21:00Z", "2026-12-09T22:21:00Z"]) {
    await tick(now, (_day, page) => onePage(page), 4);
  }
  const readiness = (await store.readShow(id)).readiness;
  assert.equal(readiness.fullSeries, false);
  assert.deepEqual(readiness.fullSeasons, [2, 3, 4]);
});

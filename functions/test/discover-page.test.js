"use strict";

const assert = require("node:assert/strict");
const test = require("node:test");
const {buildDiscoverPage, rankedIDs, DISCOVER_PATH} = require("../discover-page");
const {createMemoryCatalogStore, CONTROL} = require("../catalog-store");
const {runCatalogJob} = require("../catalog-job");
const {createCatalogSource} = require("../catalog-source");

const at = "2026-12-03T10:00:00.000Z";
const later = "2026-12-03T16:00:00.000Z";
const show = id => ({showID: id, name: "Title " + id});
const ended = {ruleVersion: 1, lifecycle: "ended", fullSeasons: [1, 2], fullSeries: true,
  verifiedSeasonCount: 2, fullSeasonCount: 2, watchThroughSeason: 2, label: "Full series",
  sourceObservedAt: at, verifiedAt: at, expiresAt: null};
const single = row => buildDiscoverPage([1], [{...show(1), ...row}], later).cards[0];

test("publication preserves first-seen rank, caps reads at 24 candidates, and replaces obsolete fields", async () => {
  const ids = Array.from({length: 35}, (_, i) => 35 - i);
  const store = createMemoryCatalogStore({shows: ids.filter(id => id !== 33).map(show)});
  const {token} = await store.acquire(at);
  await store.apply(token, [[DISCOVER_PATH, {oldPrivateField: "never copy", publishedAt: at, cards: []}]]);
  const ranking = [35, 34, ...ids];
  assert.deepEqual(rankedIDs(ranking), ids.slice(0, 24));
  assert.equal(await store.publishDiscoverPage(token, ranking, later), "published");
  const doc = await store.readDiscoverPage();
  assert.deepEqual(Object.keys(doc).sort(), ["cards", "publishedAt", "schemaVersion"]);
  assert.equal(doc.publishedAt, later);
  assert.deepEqual(doc.cards.map(card => card.showID), ids.slice(0, 24).filter(id => id !== 33));
});

test("card projection bounds text, validates artwork and dates, and only includes allowlisted public fields", () => {
  const card = single({name: " 🌎 ".repeat(300), overview: "x".repeat(5000),
    genres: [{id: 18, name: "Drama", details: {secret: "secret"}}, {id: 18, name: "Duplicate"}, {id: 2, name: 5}],
    posterPath: "https://attacker.invalid/secret", backdropPath: "/safe_name-12.jpg",
    episodeCount: 10, seasonCount: 2, voteCount: 50, voteAverage: 7.5,
    lastAirDate: {toDate: () => new Date(at)}, secret: "credential", profile: {email: "private"},
    readiness: {...ended, secret: "secret", episodes: ["secret"]}});
  assert.equal(Array.from(card.name).length, 200);
  assert.equal(card.overview.length, 400);
  assert.deepEqual(card.genres, [{id: 18, name: "Drama"}]);
  assert.equal(card.posterPath, undefined);
  assert.equal(card.backdropPath, "/safe_name-12.jpg");
  assert.equal(card.lastAirDate, at);
  assert.deepEqual(card.readiness, ended);
  assert.ok(!JSON.stringify(card).includes("secret") && !JSON.stringify(card).includes("private"));
  assert.equal(single({posterPath: "/../hidden.png", lastAirDate: "2026-02-30T00:00:00Z"}).lastAirDate, undefined);
  assert.equal(single({posterPath: "/../../host/image.jpg", voteAverage: 11}).posterPath, undefined);
});

test("legacy, invalidated, expired, inconsistent and unsupported summaries never publish positive readiness", () => {
  const temporary = {...ended, lifecycle: "ongoing", fullSeries: false, label: "2 full seasons", fullSeasonCount: null,
    expiresAt: "2026-12-04T10:00:00.000Z"};
  assert.deepEqual(single({seasonCount: 3, readiness: temporary}).readiness, temporary);
  for (const readiness of [undefined, {status: "Ended"}, {...ended, invalidatedAt: at}, {...ended, ruleVersion: 2},
    {...ended, fullSeasons: [1, 1]}, {...ended, sourceObservedAt: null}, {...ended, verifiedAt: null},
    {...ended, expiresAt: later}, {...ended, fullSeasonCount: 1}, {...ended, watchThroughSeason: 1},
    {...ended, label: "unexpected"}, {...ended, lifecycle: "ongoing"}, {...temporary, expiresAt: null},
    {...temporary, expiresAt: "2030-01-01T00:00:00.000Z"}, {...temporary, expiresAt: later}]) {
    const card = single({seasonCount: 2, readiness});
    assert.equal(card.name, "Title 1");
    assert.equal(card.readiness, undefined);
  }
  assert.equal(single({schemaVersion: 2, seasonCount: 2, readiness: ended}).readiness, undefined);
  assert.equal(single({seasonCount: 2, readiness: ended, sourceUpdatedAt: later}).readiness, undefined);
  assert.equal(single({seasonCount: 2, readiness: ended, status: "returning"}).readiness, undefined);
  const unconfirmed = single({seasonCount: 2, readiness: ended, nextEpisodeAirDate: later});
  assert.equal(unconfirmed.readiness, undefined);
});

test("an existing page survives unpublishable ranked records, a superseded lease and older output", async () => {
  const store = createMemoryCatalogStore({shows: [show(1)]});
  const first = await store.acquire(at);
  await store.publishDiscoverPage(first.token, [1], at);
  const initial = await store.readDiscoverPage();
  assert.equal(await store.publishDiscoverPage(first.token, [2, 3], later), "no_publishable_cards");
  assert.deepEqual(await store.readDiscoverPage(), initial);
  const second = await store.acquire(later);
  assert.equal(await store.publishDiscoverPage(second.token, [], at), "newer_page");
  await assert.rejects(store.publishDiscoverPage(first.token, [], later), /lease/);
  assert.deepEqual(await store.readDiscoverPage(), initial);
  assert.equal(await store.publishDiscoverPage(second.token, [], later), "published");
  assert.deepEqual(await store.readDiscoverPage(), {schemaVersion: 1, publishedAt: later, cards: []});
});

test("a failed or malformed ranking preserves the good page; a genuinely empty pair publishes empty", async () => {
  const store = createMemoryCatalogStore({shows: [show(1)]});
  const {token} = await store.acquire(at);
  await store.publishDiscoverPage(token, [1], at);
  await store.apply(token, [[CONTROL, {token: null, leaseUntil: null, scanDone: true}]]);
  const first = await store.readDiscoverPage();
  for (const [index, failure] of ["http", "invalid", "empty"].entries()) {
    const routes = [];
    const source = createCatalogSource({apiKey: "unused-offline", fetchImpl: async url => {
      routes.push(url.pathname);
      if (url.pathname === "/3/tv/changes") return new Response(JSON.stringify({page: 1, total_pages: 1, results: []}));
      assert.ok(["/3/trending/tv/week", "/3/tv/popular"].includes(url.pathname));
      if (url.pathname === "/3/tv/popular" && failure === "http") return {ok: false, status: 503};
      return {ok: true, json: () => ({results: url.pathname === "/3/tv/popular" && failure === "invalid" ? [{id: -1}] : []})};
    }});
    const result = await runCatalogJob({store, source, now: new Date(Date.parse(at) + (index + 1) * 3600000)});
    assert.equal(routes.length, 3);
    if (failure === "empty") {
      assert.deepEqual(result.errors, []);
      assert.deepEqual((await store.readDiscoverPage()).cards, []);
    } else {
      assert.deepEqual(result.errors, ["Discovery unavailable"]);
      assert.deepEqual(await store.readDiscoverPage(), first);
    }
  }
});

test("mixed ranking rows queue the valid titles from both lists and preserve the published page", async () => {
  const store = createMemoryCatalogStore({shows: [show(1)]});
  const {token} = await store.acquire(at);
  await store.publishDiscoverPage(token, [1], at);
  await store.apply(token, [[CONTROL, {token: null, leaseUntil: null, scanDone: true}]]);
  const firstPage = await store.readDiscoverPage();
  const routes = [];
  const source = createCatalogSource({apiKey: "offline", requestLimit: 3, fetchImpl: async url => {
    const path = url.pathname;
    routes.push(path);
    const pages = {
      "/3/tv/changes": {page: 1, total_pages: 1, results: []},
      "/3/trending/tv/week": {results: [{id: 1396}, {id: -1}]},
      "/3/tv/popular": {results: [null, {id: 1396}, {id: 2}]},
    };
    return new Response(JSON.stringify(pages[path]));
  }});
  const result = await runCatalogJob({store, source, now: later});
  assert.deepEqual(routes, ["/3/tv/changes", "/3/trending/tv/week", "/3/tv/popular"]);
  assert.deepEqual(result.errors, ["Discovery unavailable"]);
  assert.equal((await store.readWork(1396)).dueAt, later);
  assert.equal((await store.readWork(2)).dueAt, later);
  assert.equal(await store.readWork(-1), undefined);
  assert.deepEqual(await store.readDiscoverPage(), firstPage);
});

test("a failed ranking retains order while a pending change withdraws the old full-series label", async () => {
  const store = createMemoryCatalogStore({shows: [{...show(1), seasonCount: 2, readiness: ended}, show(2)]});
  const {token} = await store.acquire(at);
  await store.publishDiscoverPage(token, [2, 1], at);
  assert.equal((await store.readDiscoverPage()).cards[1].readiness.label, "Full series");
  await store.apply(token, [[CONTROL, {token: null, leaseUntil: null, scanDone: true}]]);
  const calls = [];
  const source = createCatalogSource({apiKey: "offline", requestLimit: 3, fetchImpl: async url => {
    calls.push(url.pathname);
    if (url.pathname === "/3/tv/changes") {
      return new Response(JSON.stringify({page: 1, total_pages: 1, results: [{id: 1}]}));
    }
    if (url.pathname === "/3/tv/popular") return {ok: false, status: 503};
    return {ok: true, json: () => ({results: [{id: 99, name: "Incomplete rank"}]})};
  }});
  const report = await runCatalogJob({store, source, now: later});
  assert.deepEqual(report.errors, ["Discovery unavailable"]);
  assert.equal(calls.length, 3);
  const page = await store.readDiscoverPage();
  assert.deepEqual(page.cards.map(card => card.showID), [2, 1]);
  assert.equal(page.cards[1].readiness, undefined);
  assert.equal(page.publishedAt, later);
  // Withdrawn by the change window, not by a feed gap.
  assert.equal(report.changeGaps, 0);
  assert.ok((await store.readWork(1)).window);
});

// ---- Caption reasons (catalog gap recovery, Phase 1) ------------------------

const {createHash} = require("node:crypto");
const {servingContext, publicReadiness, readinessResult, captionReason, CAPTION_REASONS} = require("../discover-page");
const {captionFixture} = require("./caption-fixture.cjs");

test("the Discover page for the caption fixture is byte-identical to the page before caption reasons", () => {
  const {cases, shows, works, control, publishedAt} = captionFixture();
  const page = buildDiscoverPage(cases.map(([id]) => id), shows, publishedAt,
    shows.map(row => servingContext(row, works.get(row.showID), control)));
  // Digest taken from this input with the code before this change (main at cc35c77).
  assert.equal(createHash("sha256").update(JSON.stringify(page)).digest("hex"),
    "667f24fe6e2c37ddaf9c0789f27e2595988a5e549f4f47cade8855816d840c7d");
});

test("each fixture card gets its expected caption reason, and null exactly when it shows a caption", () => {
  const {cases, works, control, publishedAt} = captionFixture();
  for (const [id, row, work, expected] of cases) {
    const reason = captionReason(row, work, control, publishedAt);
    assert.equal(reason, expected, "show " + id);
    assert.ok(reason === null || CAPTION_REASONS.includes(reason));
    const card = buildDiscoverPage([id], [row], publishedAt, [servingContext(row, work, control)]).cards[0];
    assert.equal(reason === null, card.readinessV2 != null, "show " + id);
  }
});

test("the reason is null exactly when the value is non-null, and the value is what publicReadiness returns", () => {
  const temporary = {...ended, lifecycle: "ongoing", fullSeries: false, label: "2 full seasons", fullSeasonCount: null,
    expiresAt: "2026-12-04T10:00:00.000Z"};
  const v1 = [ended, temporary, undefined, {status: "Ended"}, {...ended, invalidatedAt: at}, {...ended, ruleVersion: 2},
    {...ended, fullSeasons: [1, 1]}, {...ended, sourceObservedAt: null}, {...ended, verifiedAt: null},
    {...ended, expiresAt: later}, {...ended, fullSeasonCount: 1}, {...ended, watchThroughSeason: 1},
    {...ended, label: "unexpected"}, {...ended, lifecycle: "ongoing"}, {...temporary, expiresAt: null},
    {...temporary, expiresAt: "2030-01-01T00:00:00.000Z"}, {...temporary, expiresAt: later}];
  const rows = v1.map(readiness => ({...show(1), seasonCount: 2, readiness}));
  const {shows, works, control, publishedAt} = captionFixture();
  const contexts = [undefined, {invalidBefore: at}, {invalidBefore: "2026-12-04T00:00:00.000Z"}, {invalidBefore: "bad"}];
  let checked = 0;
  for (const [row, time, version, context] of [
    ...rows.flatMap(row => contexts.map(context => [row, later, 1, context])),
    ...shows.flatMap(row => [[row, publishedAt, 2, servingContext(row, works.get(row.showID), control)],
      [row, publishedAt, 2, {assuredThrough: publishedAt}], [row, publishedAt, 2, {}],
      [row, publishedAt, 2, {invalidBefore: publishedAt, assuredThrough: publishedAt}]]),
  ]) {
    if (version === 2 && !row.readinessV2) continue;
    const result = readinessResult(row, time, version, context);
    assert.equal(result.reason === null, result.value !== null, JSON.stringify(result));
    assert.ok(result.reason === null || ["cutoff", "expired", "other"].includes(result.reason), result.reason);
    assert.deepEqual(result.value, publicReadiness(row, time, version, context));
    checked++;
  }
  assert.ok(checked > 100, String(checked));
  // Each reason publicReadiness can give is reached.
  assert.equal(readinessResult({...show(1), seasonCount: 2, readiness: ended}, later, 1, {invalidBefore: later}).reason, "cutoff");
  assert.equal(readinessResult({...show(1), seasonCount: 3, readiness: temporary}, "2026-12-05T00:00:00.000Z", 1).reason,
    "expired");
  assert.equal(readinessResult({...show(1), seasonCount: 2, readiness: {...ended, label: "x"}}, later, 1).reason, "other");
});

test("servingContext blocks exactly as before the reasons were split out", () => {
  // The expression servingContext used before this change.
  function blockedBefore(row, work, control) {
    const gap = control?.lastChangeGap;
    const closed = gap && /^\d{4}-\d{2}-\d{2}$/.test(gap.through) ? Date.parse(gap.through) : NaN;
    const cutoff = gap?.observedThrough ?? (Number.isFinite(closed) ? new Date(closed + 86400000).toISOString() : null);
    const adopted = row && Object.hasOwn(row, "readinessV2");
    const iso = typeof cutoff === "string" && /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,9})?Z$/.test(cutoff) &&
      Number.isFinite(Date.parse(cutoff));
    return Boolean(work?.window || work?.forceSeasonRefresh || work?.dirtySeasons?.length ||
      work?.stage?.recheckThrough || (gap && !iso) ||
      (adopted ? work?.active?.proofVersion !== 2 : control?.feedCurrent === false));
  }
  const rows = [undefined, show(1), {...show(1), readinessV2: null}, {...show(1), readinessV2: {}}];
  const works = [undefined, {}, {window: {}}, {forceSeasonRefresh: true}, {dirtySeasons: []}, {dirtySeasons: [2]},
    {stage: {recheckThrough: at}}, {active: {proofVersion: 2}}, {active: {proofVersion: 1}},
    {active: {proofVersion: 2}, window: null, forceSeasonRefresh: false}];
  const controls = [undefined, {}, {feedCurrent: false}, {feedCurrent: true},
    {lastChangeGap: {through: "2026-12-01"}}, {lastChangeGap: {through: "bad"}},
    {lastChangeGap: {observedThrough: at}}, {lastChangeGap: {observedThrough: "bad"}, feedCurrent: true}];
  for (const row of rows) for (const work of works) for (const control of controls) {
    assert.equal(servingContext(row, work, control).blocked, blockedBefore(row, work, control),
      JSON.stringify({row, work, control}));
  }
});

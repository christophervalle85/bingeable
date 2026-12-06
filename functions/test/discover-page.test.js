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
      if (url.pathname === "/3/tv/changes") return {ok: true, json: () => ({page: 1, total_pages: 1, results: []})};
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
    return {ok: true, json: () => pages[path]};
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
      return {ok: true, json: () => ({page: 1, total_pages: 1, results: [{id: 1}]})};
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
});

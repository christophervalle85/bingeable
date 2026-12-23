"use strict";

// An offline TMDB for the per-show evidence tests (CATALOG_SHOW_EVIDENCE):
// the real source adapter over a local callback, synthetic titles, and helpers
// that seed the in-memory store with shows that already have evidence.

const assert = require("node:assert/strict");
const {createCatalogSource} = require("../catalog-source");
const {runCatalogJob} = require("./catalog-job-fixture.cjs");
const {CONTROL, showPath, workPath} = require("../catalog-store");

const HOUR = 3600000;
const DAY = 24 * HOUR;
const iso = ms => new Date(ms).toISOString();
const plus = (stamp, ms) => iso(Date.parse(stamp) + ms);
// The UTC day of `stamp`, moved by `offset` days.
const dayOf = (stamp, offset = 0) => iso(Date.parse(stamp.slice(0, 10)) + offset * DAY).slice(0, 10);

// One change-list page.
const page = (number, totalPages, totalResults, ids) =>
  ({page: number, total_pages: totalPages, total_results: totalResults, results: ids.map(id => ({id}))});
const emptyPage = number => page(number, 1, 0, []);
const idsFrom = (base, count) => Array.from({length: count}, (_, i) => base + i);

// A TMDB title: the show detail and its season payloads. Each season has
// weekly episodes from `airDate`; the last is the finale unless `finale: false`.
function title(id, {status = "Returning Series", seasons = [{airDate: "2025-01-06", episodes: 3}]} = {}) {
  const rows = [];
  const details = [];
  let last = null;
  seasons.forEach((season, index) => {
    const number = index + 1;
    const episodes = Array.from({length: season.episodes}, (_, i) => ({
      id: id * 100000 + number * 100 + i + 1, show_id: id, season_number: number, episode_number: i + 1,
      air_date: iso(Date.parse(season.airDate) + i * 7 * DAY).slice(0, 10),
      episode_type: i + 1 === season.episodes && season.finale !== false ? "finale" : "standard"}));
    rows.push({id: id * 1000 + number, season_number: number, name: "Season " + number, air_date: season.airDate,
      episode_count: season.episodes});
    details.push({id: id * 1000 + number, season_number: number, episodes});
    last = episodes.at(-1);
  });
  const pickEpisode = episode => episode && {id: episode.id, season_number: episode.season_number,
    episode_number: episode.episode_number, episode_type: episode.episode_type, air_date: episode.air_date};
  return {show: {id, name: "Show " + id, status, overview: "", poster_path: null, backdrop_path: null,
    last_air_date: last?.air_date ?? null, next_episode_to_air: null, last_episode_to_air: pickEpisode(last),
    number_of_seasons: rows.length, number_of_episodes: details.reduce((sum, season) => sum + season.episodes.length, 0),
    genres: [{id: 18, name: "Drama"}], seasons: rows, vote_average: 7, vote_count: 100}, seasons: details};
}

// `feed(day, page)` returns a page body or an HTTP status. `histories` maps a
// show ID to its /tv/{id}/changes body; the default is a cosmetic edit. A show
// that is not in `titles` answers 404; `world.titles.set(id, status)` makes one
// answer another HTTP status.
function tmdb({titles = [], ranking = [], feed = (_day, number) => emptyPage(number), histories = new Map()} = {}) {
  const world = {titles: new Map(titles.map(row => [row.show.id, row])), ranking, feed, histories, requests: []};
  world.fetchImpl = async url => {
    const path = url.pathname;
    const params = Object.fromEntries(url.searchParams);
    delete params.api_key;
    world.requests.push({path, ...params});
    let body;
    let status = 200;
    if (path === "/3/tv/changes") {
      body = world.feed(params.start_date, Number(params.page));
      if (typeof body === "number") [status, body] = [body, {}];
    } else if (path === "/3/trending/tv/week" || path === "/3/tv/popular") {
      body = {results: world.ranking.map(id => ({id}))};
    } else {
      const route = /^\/3\/tv\/(\d+)(?:\/(changes)|\/season\/(\d+))?$/.exec(path);
      assert.ok(route, "Unexpected fixture request: " + path);
      const id = Number(route[1]);
      const found = world.titles.get(id);
      if (route[2]) body = world.histories.get(id) ?? {changes: [{key: "images"}]};
      else if (!found) [status, body] = [404, {status_message: "The resource you requested could not be found."}];
      else if (typeof found === "number") [status, body] = [found, {}];
      else if (route[3]) body = found.seasons.find(season => season.season_number === Number(route[3]));
      else {
        body = structuredClone(found.show);
        for (const key of (params.append_to_response ?? "").split(",").filter(Boolean)) {
          body[key] = found.seasons.find(season => "season/" + season.season_number === key);
        }
      }
    }
    return new Response(JSON.stringify(body), {status});
  };
  // The requests since the last call, then forgotten.
  world.take = () => world.requests.splice(0);
  world.run = (store, now, {requestLimit = 200, ...options} = {}) => runCatalogJob({store,
    source: createCatalogSource({apiKey: "offline", requestLimit, fetchImpl: world.fetchImpl}),
    now: new Date(now), titleLimit: 60, showEvidence: true, ...options});
  return world;
}

const listRequests = requests => requests.filter(request => request.path === "/3/tv/changes")
  .map(request => ({day: request.start_date, end: request.end_date, page: Number(request.page)}));
// Show detail requests, in order (a season batch is not one).
const showRequests = requests => requests.filter(request => /^\/3\/tv\/\d+$/.test(request.path) &&
  !request.append_to_response).map(request => Number(request.path.split("/").pop()));
// Season numbers requested, alone or in a batch, for one show.
function seasonRequests(requests, id) {
  const numbers = [];
  for (const request of requests) {
    const single = new RegExp("^/3/tv/" + id + "/season/(\\d+)$").exec(request.path);
    if (single) numbers.push(Number(single[1]));
    if (request.path === "/3/tv/" + id && request.append_to_response) {
      numbers.push(...request.append_to_response.split(",").map(key => Number(key.split("/")[1])));
    }
  }
  return numbers.sort((a, b) => a - b);
}

// Writes for a show the job already tracks, last refreshed at `observedAt`:
// an idle ongoing show with one verified season, due a week after its refresh.
function tracked(id, observedAt, {show = {}, work = {}} = {}) {
  const due = plus(observedAt, 7 * DAY);
  return [
    [showPath(id), {schemaVersion: 1, showID: id, name: "Show " + id, status: "returning", seasonCount: 3,
      genres: [{id: 18, name: "Drama"}], posterPath: "/poster.jpg", voteCount: 1000 - id % 1000, readinessV2: {
        ruleVersion: 2, fullSeasons: [1], seasonProofs: [{seasonNumber: 1, observedAt}], lifecycle: "ongoing",
        verifiedAt: observedAt, sourceObservedAt: observedAt, expiresAt: null, verifiedSeasonCount: 1, fullSeries: false,
        watchThroughSeason: 1, fullSeasonCount: null, label: "Season 1 complete"}, ...show}],
    [workPath(id), {dueAt: due, refreshDueAt: due, failures: 0,
      active: {slot: "a", observedAt, proofVersion: 2, parts: {}}, ...work}],
  ];
}

// Applies writes under a lease taken and released at `at`. The legacy scan is
// marked done so it never queues the seeded shows.
async function seed(store, at, writes) {
  const lease = await store.acquire(at);
  assert.ok(lease, "seed could not take the lease at " + at);
  await store.apply(lease.token, [...writes, [CONTROL, {token: null, leaseUntil: null, scanDone: true}]]);
}

module.exports = {HOUR, DAY, iso, plus, dayOf, page, emptyPage, idsFrom, title, tmdb, listRequests, showRequests,
  seasonRequests, tracked, seed};

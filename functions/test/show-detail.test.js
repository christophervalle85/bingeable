"use strict";

const assert = require("node:assert/strict");
const test = require("node:test");
const {artwork} = require("../discover-page");
const {LANGUAGES} = require("../search-catalog");
const {
  createShowDetailHandler, createTMDBDetail, parseRequest, projectDetail, projectSeason, detailKey, seasonKey,
  UpstreamError, limits, timing,
} = require("../show-detail");
const {workerWindowWait} = require("../show-detail-store");

const KEY = "tmdb-secret-key-0123456789";
const instant = Date.parse("2026-12-05T08:00:00Z");
const HOUR = 3600000;

function rawDetail(id = 1399, overrides = {}) {
  return {
    id, name: "A Show", original_name: "Unlisted", overview: "Synopsis", tagline: "Unlisted",
    poster_path: "/poster.jpg", backdrop_path: "/backdrop.png", genres: [{id: 18, name: "Drama"}],
    status: "Returning Series", last_air_date: "2026-11-30",
    next_episode_to_air: {air_date: "2026-12-12", season_number: 5, episode_number: 3, name: "Unlisted"},
    number_of_seasons: 5, number_of_episodes: 40, vote_average: 8.4, vote_count: 1200,
    seasons: [0, 1, 2, 3, 4, 5].map(n => ({id: 100 + n, season_number: n, name: "Season " + n,
      air_date: "2020-01-0" + (n + 1), episode_count: 8, poster_path: "/s.jpg", vote_average: 7})),
    "watch/providers": {results: {
      US: {link: "https://www.themoviedb.org/tv/1399/watch?locale=US",
        flatrate: [{provider_id: 8, provider_name: "Netflix", logo_path: "/n.jpg", display_priority: 1},
          {provider_id: 9, provider_name: "Prime", logo_path: "bad path"},
          {provider_id: 8, provider_name: "Netflix again", logo_path: "/n.jpg"}],
        rent: [{provider_id: 2, provider_name: "Apple"}]},
      GB: {link: "https://evil.example/watch", buy: []},
    }},
    ...overrides,
  };
}

function rawSeason(n, showID = 1399, episodes = 3, airDate = "2020-01-01") {
  return {id: 500 + n, season_number: n, name: "Season", overview: "Unlisted", _id: "x",
    episodes: Array.from({length: episodes}, (_, i) => ({id: 9000 + n * 100 + i, show_id: showID, season_number: n,
      episode_number: i + 1, episode_type: "standard", name: "E" + (i + 1), overview: "Plot", air_date: airDate,
      runtime: 50, still_path: "/still.jpg", crew: [{name: "Unlisted"}], vote_average: 9}))};
}

function rawSeasons(numbers, showID = 1399) {
  const raw = {id: showID, name: "A Show"};
  for (const n of numbers) raw["season/" + n] = rawSeason(n, showID);
  return raw;
}

// A small in-memory stand-in for show-detail-store.js. It keeps the same
// claim states and token fence, and JSON round-trips writes as Firestore would
// drop `undefined`.
function memoryStore({limited, claimError} = {}) {
  const entries = new Map();
  return {
    entries, claims: 0, finishes: [], fails: [], releases: [], trips: 0,
    async claim({requests, peerBucket, now}) {
      this.claims++;
      assert.match(peerBucket, /^[a-f0-9]{3}$/);
      if (claimError) throw new Error("transaction failed");
      const view = new Map(requests.map(r => [r.key, entries.get(r.key)]));
      const needed = requests.filter(r => !(view.get(r.key)?.expiresAt > now && r.fresh(view.get(r.key), now)));
      if (!needed.length) return {state: "hit", entries: view};
      if (needed.some(r => view.get(r.key)?.leaseUntil > now)) return {state: "wait"};
      if (needed.some(r => view.get(r.key)?.retryAt > now)) return {state: "unavailable", entries: view};
      if (limited) return {state: "limited", ...limited};
      const token = "token-" + this.claims;
      for (const r of needed) entries.set(r.key, {...entries.get(r.key), token, leaseUntil: now + 15000});
      return {state: "owner", token, owned: needed.map(r => r.key), entries: view};
    },
    async finish({token, writes, now}) {
      this.finishes.push(writes.map(w => w.key));
      const written = [];
      for (const {key, fields} of writes) {
        const entry = entries.get(key);
        if (entry?.token !== token || !(entry.leaseUntil > now)) continue;
        entries.set(key, JSON.parse(JSON.stringify(fields)));
        written.push(key);
      }
      return written;
    },
    async fail({token, keys, now}) {
      this.fails.push(keys);
      for (const key of keys) {
        const entry = entries.get(key);
        if (entry?.token !== token) continue;
        const {token: _t, leaseUntil: _l, ...rest} = entry;
        entries.set(key, {...rest, retryAt: now + 5000});
      }
    },
    async release({token, keys, now}) {
      this.releases.push(keys);
      for (const key of keys) {
        const entry = entries.get(key);
        if (entry?.token !== token || !(entry.leaseUntil > now)) continue;
        const {token: _t, leaseUntil: _l, ...rest} = entry;
        entries.set(key, rest);
      }
    },
    async tripBreaker() { this.trips++; },
  };
}

function fakeTMDB({detail = () => rawDetail(), seasons = ({seasonNumbers}) => rawSeasons(seasonNumbers)} = {}) {
  const calls = {detail: [], seasons: []};
  return {
    calls,
    async detail(input) { calls.detail.push(input); return detail(input); },
    async seasons(input) { calls.seasons.push(input); return seasons(input); },
  };
}

function harness({store = memoryStore(), tmdb = fakeTMDB(), clock = {now: instant}, sleep} = {}) {
  const logs = {info: [], refused: [], storeFailure: []};
  const handler = createShowDetailHandler({store, tmdb, now: () => clock.now, sleep: sleep ?? (async () => {}),
    log: {info: e => logs.info.push(e), refused: e => logs.refused.push(e), storeFailure: e => logs.storeFailure.push(e)}});
  return {store, tmdb, clock, logs, handler};
}

async function call(handler, body, options = {}) {
  const req = {method: "POST", headers: {"content-type": "application/json"}, originalUrl: "/showDetail",
    socket: {remoteAddress: "203.0.113.7"}, body, ...options};
  const res = {headers: {}, set(k, v) { this.headers[k] = v; }, status(s) { this.code = s; return this; },
    json(value) { this.body = value; }};
  await handler(req, res);
  return res;
}

const detailBody = (overrides = {}) => ({kind: "detail", showID: 1399, region: "US", language: "en-US", ...overrides});
const seasonsBody = (seasonNumbers, overrides = {}) =>
  ({kind: "seasons", showID: 1399, seasonNumbers, language: "en-US", ...overrides});

// ---- Request validation -----------------------------------------------------

test("request validation accepts the two kinds and the bounds, including season 0", () => {
  const ok = body => parseRequest({method: "POST", headers: {"content-type": "application/json; charset=utf-8"}, body});
  assert.deepEqual(ok(detailBody()), {kind: "detail", showID: 1399, region: "US", language: "en-US"});
  assert.deepEqual(ok(seasonsBody([0, 200, 3])).seasonNumbers, [0, 200, 3]);
  assert.equal(ok(detailBody({showID: 1})).showID, 1);
  assert.equal(ok(detailBody({showID: 10_000_000})).showID, 10_000_000);
  assert.equal(ok(seasonsBody([1, 2, 3, 4, 5, 6, 7, 8])).seasonNumbers.length, 8);
  assert.equal(ok({kind: "detail", showID: 5, region: "GB"}).language, "en-US");
  assert.equal(ok(detailBody({language: "ja-JP"})).language, "ja-JP");
});

test("request validation rejects malformed input with the right status", async () => {
  const {handler, store, tmdb} = harness();
  const invalid = [
    detailBody({showID: 0}), detailBody({showID: 10_000_001}), detailBody({showID: 1.5}), detailBody({showID: "1399"}),
    detailBody({region: "us"}), detailBody({region: "419"}), detailBody({region: "USA"}), detailBody({region: undefined}),
    detailBody({language: "xx-XX"}), detailBody({extra: 1}), detailBody({seasonNumbers: [1]}),
    seasonsBody([]), seasonsBody([1, 1]), seasonsBody([201]), seasonsBody([-1]), seasonsBody([1, 2, 3, 4, 5, 6, 7, 8, 9]),
    seasonsBody("1"), seasonsBody([1], {region: "US"}), {kind: "other", showID: 1}, {showID: 1399, region: "US"},
    JSON.parse('{"kind":"detail","showID":1399,"region":"US","__proto__":{"polluted":true}}'), [detailBody()], null,
  ];
  for (const body of invalid) assert.equal((await call(handler, body)).code, 400, JSON.stringify(body));
  const wrongMethod = await call(handler, detailBody(), {method: "GET"});
  assert.equal(wrongMethod.code, 405);
  assert.equal(wrongMethod.headers.Allow, "POST");
  assert.equal((await call(handler, detailBody(), {headers: {"content-type": "text/plain"}})).code, 415);
  assert.equal((await call(handler, detailBody(), {headers: {}})).code, 415);
  assert.equal((await call(handler, detailBody(), {rawBody: Buffer.alloc(1025)})).code, 413);
  assert.equal((await call(handler, detailBody(), {headers: {"content-type": "application/json", "content-length": "2000"}})).code, 413);
  assert.equal((await call(handler, detailBody(), {originalUrl: "/showDetail?x=1"})).code, 400);
  assert.equal((await call(handler, detailBody(), {query: {x: "1"}})).code, 400);
  assert.equal(store.claims, 0);
  assert.equal(tmdb.calls.detail.length, 0);
  assert.equal(({}).polluted, undefined);
});

// ---- Projection -------------------------------------------------------------

test("detail projection keeps only the allowlisted fields and checks art, links and providers", () => {
  const detail = projectDetail(rawDetail(), 1399);
  assert.deepEqual(Object.keys(detail).sort(), ["backdrop_path", "genres", "id", "last_air_date", "name",
    "next_episode_to_air", "number_of_episodes", "number_of_seasons", "overview", "poster_path", "seasons", "status",
    "vote_average", "vote_count", "watch/providers"]);
  assert.deepEqual(detail.next_episode_to_air, {air_date: "2026-12-12", season_number: 5, episode_number: 3});
  assert.deepEqual(detail.seasons[1], {id: 101, season_number: 1, name: "Season 1", air_date: "2020-01-02", episode_count: 8});
  const us = detail["watch/providers"].results.US;
  // Order kept, deduplicated by provider_id, invalid art nulled, rent dropped.
  assert.deepEqual(us.flatrate, [{provider_id: 8, provider_name: "Netflix", logo_path: "/n.jpg"},
    {provider_id: 9, provider_name: "Prime", logo_path: null}]);
  assert.equal(us.link, "https://www.themoviedb.org/tv/1399/watch?locale=US");
  assert.deepEqual(detail["watch/providers"].results.GB, {flatrate: []});

  assert.throws(() => projectDetail(rawDetail(1400), 1399), /mismatch/);
  assert.throws(() => projectDetail(null, 1399), /mismatch/);
  const odd = projectDetail(rawDetail(1399, {poster_path: "https://cdn/evil.jpg", backdrop_path: "/../x.jpg",
    overview: "x".repeat(5000), name: "n".repeat(500), last_air_date: "2026-02-31", vote_average: 11}), 1399);
  assert.equal(odd.poster_path, null);
  assert.equal(odd.backdrop_path, null);
  assert.equal(odd.overview.length, 2000);
  assert.equal(odd.name.length, 200);
  assert.equal(odd.last_air_date, null);
  assert.equal(odd.vote_average, null);
});

test("detail projection keeps whether next_episode_to_air was present, null or omitted", () => {
  assert.equal(projectDetail(rawDetail(1399, {next_episode_to_air: null}), 1399).next_episode_to_air, null);
  const omitted = rawDetail();
  delete omitted.next_episode_to_air;
  assert.equal(Object.hasOwn(projectDetail(omitted, 1399), "next_episode_to_air"), false);
});

test("projection caps seasons, episodes and providers, and only keeps TMDB https links", () => {
  const many = rawDetail(1399, {seasons: Array.from({length: 150}, (_, n) => ({season_number: n})),
    "watch/providers": {results: {US: {link: "http://www.themoviedb.org/x",
      flatrate: Array.from({length: 80}, (_, i) => ({provider_id: i + 1, provider_name: "P" + i}))},
    CA: {link: "https://themoviedb.org.evil.example/x"}, FR: {link: "https://user@themoviedb.org/x"},
    DE: {link: "https://themoviedb.org/tv/1"}, lower: {flatrate: []}}}});
  const detail = projectDetail(many, 1399);
  assert.equal(detail.seasons.length, 100);
  const results = detail["watch/providers"].results;
  assert.equal(results.US.flatrate.length, 50);
  assert.equal(results.US.link, undefined);
  assert.equal(results.CA.link, undefined);
  assert.equal(results.FR.link, undefined);
  assert.equal(results.DE.link, "https://themoviedb.org/tv/1");
  assert.equal(results.lower, undefined);

  const season = projectSeason({...rawSeason(2, 1399, 600)}, 1399, 2);
  assert.equal(season.episodes.length, 500);
  assert.deepEqual(Object.keys(season), ["id", "season_number", "episodes"]);
  assert.deepEqual(Object.keys(season.episodes[0]).sort(), ["air_date", "episode_number", "episode_type", "id",
    "name", "overview", "runtime", "season_number", "show_id", "still_path"]);
  assert.throws(() => projectSeason(rawSeason(3), 1399, 2), /mismatch/);
  assert.throws(() => projectSeason(rawSeason(2, 77), 1399, 2), /mismatch/);
});

test("projection uses discover-page.js artwork and Search's language allowlist", () => {
  for (const value of ["/a.jpg", "/a.jpeg", "/a.png", "/a.webp", "/a.gif", "a.jpg", "/../a.jpg", "/a b.jpg",
    "/" + "x".repeat(160) + ".jpg", "/" + "x".repeat(161) + ".jpg", "https://x/a.jpg"]) {
    const projected = projectDetail(rawDetail(1399, {poster_path: value}), 1399).poster_path;
    assert.equal(projected, artwork(value) ? value : null, value);
  }
  const ok = language => parseRequest({method: "POST", headers: {"content-type": "application/json"},
    body: detailBody({language})}).language;
  for (const language of LANGUAGES) assert.equal(ok(language), language);
  assert.throws(() => ok("en-GB"), /Invalid request/);
});

// ---- Handler: cache behavior and exact TMDB call counts --------------------

test("a miss calls TMDB once, a hit and a region change make no further call", async () => {
  const {handler, tmdb, store, logs} = harness();
  const miss = await call(handler, detailBody());
  assert.equal(miss.code, 200);
  assert.equal(miss.headers["Cache-Control"], "no-store");
  assert.deepEqual(Object.keys(miss.body), ["schemaVersion", "fetchedAt", "stale", "payload"]);
  assert.equal(miss.body.schemaVersion, 1);
  assert.equal(miss.body.stale, false);
  assert.equal(miss.body.fetchedAt, new Date(instant).toISOString());
  assert.deepEqual(Object.keys(miss.body.payload["watch/providers"].results), ["US"]);
  const hit = await call(handler, detailBody());
  assert.deepEqual(hit.body, miss.body);
  const gb = await call(handler, detailBody({region: "GB"}));
  assert.deepEqual(gb.body.payload["watch/providers"].results, {GB: {flatrate: []}});
  const missing = await call(handler, detailBody({region: "JP"}));
  assert.deepEqual(missing.body.payload["watch/providers"].results, {});
  assert.equal(tmdb.calls.detail.length, 1);
  assert.equal(store.entries.size, 1);
  assert.ok(store.entries.has(detailKey(1399, "en-US")));
  assert.deepEqual(logs.info.map(e => e.cache), ["miss", "hit", "hit", "hit"]);
  for (const entry of logs.info) assert.deepEqual(Object.keys(entry).sort(), ["cache", "kind", "status"]);
});

test("next_episode_to_air presence survives the cache", async () => {
  const omitted = rawDetail();
  delete omitted.next_episode_to_air;
  for (const [raw, present] of [[omitted, false], [rawDetail(1399, {next_episode_to_air: null}), true]]) {
    const {handler} = harness({tmdb: fakeTMDB({detail: () => raw})});
    await call(handler, detailBody());
    const hit = await call(handler, detailBody());
    assert.equal(Object.hasOwn(hit.body.payload, "next_episode_to_air"), present);
    if (present) assert.equal(hit.body.payload.next_episode_to_air, null);
  }
});

test("a cache hit is projected again rather than trusted", async () => {
  const {handler, store} = harness();
  await call(handler, detailBody());
  const entry = store.entries.get(detailKey(1399, "en-US"));
  entry.payload.poster_path = "javascript:alert(1)";
  entry.payload.secret = "unlisted";
  const hit = await call(handler, detailBody());
  assert.equal(hit.body.payload.poster_path, null);
  assert.equal(hit.body.payload.secret, undefined);
});

test("detail freshness is 6 h, or 24 h for an ended show with nothing scheduled", async () => {
  const clock = {now: instant};
  const ended = harness({clock, tmdb: fakeTMDB({detail: () => rawDetail(1399, {status: "Ended", next_episode_to_air: null})})});
  await call(ended.handler, detailBody());
  clock.now = instant + 23 * HOUR;
  await call(ended.handler, detailBody());
  assert.equal(ended.tmdb.calls.detail.length, 1);
  clock.now = instant + 24 * HOUR;
  await call(ended.handler, detailBody());
  assert.equal(ended.tmdb.calls.detail.length, 2);

  const running = harness({clock: {now: instant}});
  await call(running.handler, detailBody());
  running.clock.now = instant + 6 * HOUR - 1;
  await call(running.handler, detailBody());
  running.clock.now = instant + 6 * HOUR;
  await call(running.handler, detailBody());
  assert.equal(running.tmdb.calls.detail.length, 2);
});

test("two concurrent misses on one key make one TMDB call", async () => {
  const release = Promise.withResolvers();
  const started = Promise.withResolvers();
  const tmdb = fakeTMDB({detail: async () => { started.resolve(); await release.promise; return rawDetail(); }});
  const waiting = Promise.withResolvers();
  const {handler} = harness({tmdb, sleep: async () => { waiting.resolve(); await release.promise; }});
  const a = call(handler, detailBody());
  await started.promise;
  const b = call(handler, detailBody({region: "GB"}), {socket: {remoteAddress: "198.51.100.9"}});
  await waiting.promise;
  release.resolve();
  const [first, second] = await Promise.all([a, b]);
  assert.equal(first.code, 200);
  assert.equal(second.code, 200);
  assert.equal(tmdb.calls.detail.length, 1);
});

test("a stale entry is served on upstream failure up to 7 days old, never otherwise", async () => {
  let fail = false;
  const clock = {now: instant};
  const tmdb = fakeTMDB({detail: () => { if (fail) throw new UpstreamError("Detail provider unavailable"); return rawDetail(); }});
  const {handler, store, logs} = harness({clock, tmdb});
  await call(handler, detailBody());
  fail = true;
  clock.now = instant + 6 * HOUR + 1;
  const stale = await call(handler, detailBody());
  assert.equal(stale.code, 200);
  assert.equal(stale.body.stale, true);
  assert.equal(stale.body.fetchedAt, new Date(instant).toISOString());
  assert.equal(logs.info.at(-1).cache, "stale");
  // The failure backs the key off; the stale copy is still served meanwhile.
  assert.equal((await call(handler, detailBody())).body.stale, true);
  assert.equal(tmdb.calls.detail.length, 2);
  clock.now = instant + limits.STALE_LIMIT + 1;
  const tooOld = await call(handler, detailBody());
  assert.equal(tooOld.code, 503);
  assert.equal(store.entries.get(detailKey(1399, "en-US")).fetchedAt, instant);
});

test("an ID mismatch is an upstream error and is not cached", async () => {
  const {handler, store} = harness({tmdb: fakeTMDB({detail: () => rawDetail(1400)})});
  assert.equal((await call(handler, detailBody())).code, 503);
  assert.deepEqual(store.finishes, []);
  assert.equal(store.fails.length, 1);
});

test("a TMDB 404 is cached for an hour", async () => {
  const clock = {now: instant};
  const tmdb = fakeTMDB({detail: () => { throw new UpstreamError("Detail provider has no such show", {notFound: true}); }});
  const {handler, logs} = harness({clock, tmdb});
  assert.equal((await call(handler, detailBody())).code, 404);
  assert.equal((await call(handler, detailBody())).code, 404);
  assert.equal((await call(handler, seasonsBody([1]))).code, 404);
  assert.equal(tmdb.calls.detail.length, 1);
  assert.equal(tmdb.calls.seasons.length, 0);
  assert.deepEqual(logs.info.map(e => e.cache), ["notFound", "notFound", "notFound"]);
  clock.now = instant + HOUR;
  await call(handler, detailBody());
  assert.equal(tmdb.calls.detail.length, 2);
});

test("a seasons batch with 3 cached and 2 missing seasons makes one call with 2 appends", async () => {
  const {handler, tmdb} = harness();
  const first = await call(handler, seasonsBody([1, 2, 3]));
  assert.equal(first.code, 200);
  assert.deepEqual(tmdb.calls.seasons.map(c => c.seasonNumbers), [[1, 2, 3]]);
  const second = await call(handler, seasonsBody([5, 1, 4, 2, 3]));
  assert.equal(second.code, 200);
  assert.deepEqual(tmdb.calls.seasons.map(c => c.seasonNumbers), [[1, 2, 3], [5, 4]]);
  assert.equal(tmdb.calls.detail.length, 1);
  assert.deepEqual(Object.keys(second.body.payload).sort(), ["season/1", "season/2", "season/3", "season/4", "season/5"]);
  const season = second.body.payload["season/4"];
  assert.equal(season.id, 504);
  assert.equal(season.episodes[0].show_id, 1399);
  assert.equal(season.episodes[0].crew, undefined);
});

test("a season the detail doesn't list is a 404 with no upstream season call", async () => {
  const {handler, tmdb} = harness();
  await call(handler, detailBody());
  const missing = await call(handler, seasonsBody([1, 9]));
  assert.equal(missing.code, 404);
  assert.equal(tmdb.calls.seasons.length, 0);
  assert.equal(tmdb.calls.detail.length, 1);
});

test("a season entry is a miss once the detail's episode count or air date disagrees", async () => {
  const clock = {now: instant};
  let episodeCount = 8;
  const tmdb = fakeTMDB({detail: () => {
    const raw = rawDetail();
    raw.seasons[2].episode_count = episodeCount;
    return raw;
  }});
  const {handler} = harness({clock, tmdb});
  await call(handler, seasonsBody([2]));
  episodeCount = 9;
  clock.now = instant + 6 * HOUR;
  await call(handler, seasonsBody([2]));
  assert.equal(tmdb.calls.detail.length, 2);
  assert.equal(tmdb.calls.seasons.length, 2);
});

test("a season is fresh for 24 h, or 6 h while it is airing", async () => {
  const clock = {now: instant};
  const {handler, tmdb} = harness({clock, tmdb: fakeTMDB({detail: () => rawDetail(1399, {status: "Ended", next_episode_to_air: null})})});
  await call(handler, seasonsBody([1]));
  clock.now = instant + 6 * HOUR;
  await call(handler, seasonsBody([1]));
  assert.equal(tmdb.calls.seasons.length, 1);

  const airing = harness({clock: {now: instant}});
  await call(airing.handler, seasonsBody([5]));
  airing.clock.now = instant + 6 * HOUR;
  await call(airing.handler, seasonsBody([5]));
  assert.equal(airing.tmdb.calls.seasons.length, 2);
});

test("a seasons response missing a requested season is an upstream error", async () => {
  const tmdb = fakeTMDB({seasons: () => rawSeasons([1])});
  const {handler, store} = harness({tmdb});
  assert.equal((await call(handler, seasonsBody([1, 2]))).code, 503);
  assert.equal(store.fails.length, 1);
});

test("an oversize projected document is served but not cached", async () => {
  const big = n => ({...rawSeason(n, 1399, 500), episodes: rawSeason(n, 1399, 500).episodes.map(e => ({...e,
    overview: "y".repeat(2000), name: "z".repeat(200)}))});
  const tmdb = fakeTMDB({seasons: ({seasonNumbers}) => ({id: 1399, ...Object.fromEntries(seasonNumbers.map(n => ["season/" + n, big(n)]))})});
  const {handler, store} = harness({tmdb});
  const response = await call(handler, seasonsBody([1]));
  assert.equal(response.code, 200);
  assert.equal(response.body.payload["season/1"].episodes.length, 500);
  assert.equal(store.entries.get(seasonKey(1399, 1, "en-US")).payload, undefined);
  assert.deepEqual(store.fails.at(-1), [seasonKey(1399, 1, "en-US")]);
});

// ---- Limits and failing closed ---------------------------------------------

test("a failed claim fails closed with 503 and no TMDB call", async () => {
  const {handler, tmdb} = harness({store: memoryStore({claimError: true})});
  assert.equal((await call(handler, detailBody())).code, 503);
  assert.equal((await call(handler, seasonsBody([1]))).code, 503);
  assert.equal(tmdb.calls.detail.length + tmdb.calls.seasons.length, 0);
});

test("an exhausted lease wait fails closed with 503", async () => {
  const store = memoryStore();
  store.claim = async () => ({state: "wait"});
  let sleeps = 0;
  const {handler, tmdb} = harness({store, sleep: async () => { sleeps++; }});
  assert.equal((await call(handler, detailBody())).code, 503);
  assert.equal(sleeps, 7);
  assert.equal(tmdb.calls.detail.length, 0);
});

test("a refused miss returns 429 with Retry-After and logs a warning", async () => {
  const {handler, tmdb, logs} = harness({store: memoryStore({limited: {reason: "peer", retryAfterMs: 12001}})});
  const refused = await call(handler, detailBody());
  assert.equal(refused.code, 429);
  assert.equal(refused.headers["Retry-After"], "13");
  assert.deepEqual(logs.refused, [{kind: "detail", reason: "peer"}]);
  assert.equal(tmdb.calls.detail.length, 0);
});

test("a TMDB 429 trips the circuit breaker", async () => {
  const tmdb = fakeTMDB({detail: () => { throw new UpstreamError("Detail provider throttled", {throttled: true}); }});
  const {handler, store} = harness({tmdb});
  assert.equal((await call(handler, detailBody())).code, 503);
  assert.equal(store.trips, 1);
});

test("the worker window covers 11:55 to 12:15 UTC", () => {
  const at = time => Date.parse("2026-12-05T" + time + "Z");
  assert.equal(workerWindowWait(at("11:54:59.999")), 0);
  assert.equal(workerWindowWait(at("11:55:00")), 20 * 60000);
  assert.equal(workerWindowWait(at("12:14:59")), 1000);
  assert.equal(workerWindowWait(at("12:15:00")), 0);
});

// ---- Transport: caps, redirects and the key --------------------------------

function streamResponse(status, bytes, headers = {}) {
  const body = new ReadableStream({
    start(controller) {
      for (let sent = 0; sent < bytes; sent += 65536) controller.enqueue(new Uint8Array(Math.min(65536, bytes - sent)));
      controller.close();
    },
  });
  return new Response(body, {status, headers});
}

test("the transport builds fixed URLs, refuses redirects and returns parsed JSON", async () => {
  const seen = [];
  const fetchImpl = async (url, options) => {
    seen.push({url: new URL(url), options});
    return new Response(JSON.stringify({id: 1399}), {status: 200});
  };
  const tmdb = createTMDBDetail({apiKey: KEY, fetchImpl});
  assert.deepEqual(await tmdb.detail({showID: 1399, language: "en-US"}), {id: 1399});
  await tmdb.seasons({showID: 1399, seasonNumbers: [5, 0, 2], language: "en-US"});
  assert.equal(seen[0].url.origin + seen[0].url.pathname, "https://api.themoviedb.org/3/tv/1399");
  assert.equal(seen[0].url.searchParams.get("append_to_response"), "watch/providers");
  assert.equal(seen[1].url.searchParams.get("append_to_response"), "season/0,season/2,season/5");
  assert.equal(seen[0].options.redirect, "error");
  assert.ok(seen[0].options.signal instanceof AbortSignal);
});

test("the transport classifies 404 and 429 and caps streamed bodies", async () => {
  const using = response => createTMDBDetail({apiKey: KEY, fetchImpl: async () => response});
  await assert.rejects(using(new Response("{}", {status: 404})).detail({showID: 1, language: "en-US"}),
    error => error.notFound === true && !error.throttled);
  await assert.rejects(using(new Response("{}", {status: 429})).detail({showID: 1, language: "en-US"}),
    error => error.throttled === true);
  await assert.rejects(using(new Response("{}", {status: 500})).detail({showID: 1, language: "en-US"}),
    error => error.message === "Detail provider unavailable");
  await assert.rejects(using(streamResponse(200, limits.DETAIL_UPSTREAM_BYTES + 1)).detail({showID: 1, language: "en-US"}),
    /too large/);
  await assert.rejects(using(streamResponse(200, 10, {"content-length": String(3 * 1024 * 1024)}))
    .seasons({showID: 1, seasonNumbers: [1], language: "en-US"}), /too large/);
  // A 2 MiB season batch is allowed, but not past it.
  await assert.rejects(using(streamResponse(200, limits.SEASONS_UPSTREAM_BYTES + 1))
    .seasons({showID: 1, seasonNumbers: [1], language: "en-US"}), /too large/);
  await assert.rejects(using(streamResponse(200, limits.DETAIL_UPSTREAM_BYTES + 1))
    .seasons({showID: 1, seasonNumbers: [1], language: "en-US"}), /Detail provider unavailable/); // not JSON, but read
});

test("the key never reaches an error, a response or a log line", async () => {
  const fetchImpl = async url => {
    const error = new TypeError("fetch failed for " + url);
    error.cause = new Error("connect ECONNREFUSED " + url);
    error.url = String(url);
    throw error;
  };
  const transport = createTMDBDetail({apiKey: KEY, fetchImpl});
  const error = await transport.detail({showID: 1399, language: "en-US"}).catch(e => e);
  assert.ok(error instanceof UpstreamError);
  assert.equal(error.cause, undefined);
  assert.equal(JSON.stringify({...error, message: error.message, stack: error.stack}).includes(KEY), false);

  const {handler, logs} = harness({tmdb: transport});
  const response = await call(handler, detailBody());
  assert.equal(response.code, 503);
  const everything = JSON.stringify({response: response.body, headers: response.headers, logs});
  assert.equal(everything.includes(KEY), false);
  assert.equal(everything.includes("1399"), false);
  assert.equal(everything.includes("203.0.113.7"), false);
});

// ---- QA hardening: request contract edges ----------------------------------

test("validation edges: IDs, season lists, regions and languages outside the contract are 400", async () => {
  const {handler, store, tmdb} = harness();
  const invalid = [
    detailBody({showID: -1}), detailBody({showID: Number.NaN}), detailBody({showID: Infinity}),
    detailBody({showID: 2 ** 53}), detailBody({showID: true}), detailBody({showID: null}), detailBody({showID: [1399]}),
    detailBody({region: ""}), detailBody({region: " US"}), detailBody({region: "U1"}), detailBody({region: "us "}),
    detailBody({region: ["US"]}), detailBody({language: null}), detailBody({language: ""}), detailBody({language: "en-us"}),
    seasonsBody([1.5]), seasonsBody(["1"]), seasonsBody([null]), seasonsBody([[1]]), seasonsBody([true]),
    seasonsBody([0, 0]), seasonsBody([3, 1, 3]), seasonsBody({0: 1, length: 1}), seasonsBody(null),
    {kind: "seasons", showID: 1399}, {kind: "detail", showID: 1399}, {kind: "Detail", showID: 1399, region: "US"},
    {}, "detail", 1399,
  ];
  for (const body of invalid) {
    const response = await call(handler, body);
    assert.equal(response.code, 400, JSON.stringify(body));
    assert.deepEqual(response.body, {error: "Invalid request"});
  }
  assert.equal(store.claims, 0);
  assert.equal(tmdb.calls.detail.length + tmdb.calls.seasons.length, 0);
});

test("validation accepts the exact edges: season 0 alone, 200, eight unique numbers, omitted language", () => {
  const ok = body => parseRequest({method: "POST", headers: {"content-type": "Application/JSON ; charset=utf-8"}, body});
  assert.deepEqual(ok(seasonsBody([0])).seasonNumbers, [0]);
  assert.deepEqual(ok(seasonsBody([200])).seasonNumbers, [200]);
  assert.deepEqual(ok(seasonsBody([8, 7, 6, 5, 4, 3, 2, 0])).seasonNumbers, [8, 7, 6, 5, 4, 3, 2, 0]);
  assert.equal(ok({kind: "seasons", showID: 1, seasonNumbers: [1]}).language, "en-US");
  // The parsed season list is a copy, not the caller's array.
  const numbers = [1, 2];
  const parsed = ok(seasonsBody(numbers));
  assert.notEqual(parsed.seasonNumbers, numbers);
});

test("every method but POST is 405 with Allow, before any other check", async () => {
  const {handler, store} = harness();
  for (const method of ["GET", "PUT", "PATCH", "DELETE", "OPTIONS", "HEAD", "post"]) {
    const response = await call(handler, "not even an object", {method, headers: {}});
    assert.equal(response.code, 405, method);
    assert.equal(response.headers.Allow, "POST");
    assert.equal(response.headers["Cache-Control"], "no-store");
  }
  assert.equal(store.claims, 0);
});

test("only application/json is accepted as the content type", async () => {
  const {handler} = harness();
  for (const type of ["application/json-patch+json", "application/x-www-form-urlencoded", "text/json",
    "multipart/form-data; boundary=x", ["application/json"]]) {
    assert.equal((await call(handler, detailBody(), {headers: {"content-type": type}})).code, 415, String(type));
  }
  assert.equal((await call(handler, detailBody(), {headers: {"content-type": "APPLICATION/JSON"}})).code, 200);
});

test("the 1 KiB body limit is inclusive and checked before field validation", async () => {
  const {handler, tmdb} = harness();
  assert.equal((await call(handler, detailBody(), {rawBody: Buffer.alloc(1024)})).code, 200);
  assert.equal((await call(handler, detailBody(),
    {headers: {"content-type": "application/json", "content-length": "1024"}})).code, 200);
  assert.equal((await call(handler, detailBody(),
    {headers: {"content-type": "application/json", "content-length": "1025"}})).code, 413);
  // No rawBody: the parsed body's own size still counts, even with unknown fields.
  const large = await call(handler, detailBody({extra: "x".repeat(2000)}));
  assert.equal(large.code, 413);
  assert.deepEqual(large.body, {error: "Request too large"});
  assert.equal(tmdb.calls.detail.length, 1);
});

test("error bodies are fixed messages that echo no input", async () => {
  const marker = "MARKER<script>";
  const {handler} = harness({store: memoryStore({limited: {reason: "day", retryAfterMs: 5000}})});
  const responses = [
    await call(handler, detailBody({region: marker})),
    await call(handler, detailBody({[marker]: 1})),
    await call(handler, detailBody(), {method: "GET"}),
    await call(handler, detailBody(), {headers: {"content-type": "text/" + marker}}),
    await call(handler, detailBody(), {rawBody: Buffer.alloc(2048)}),
    await call(handler, detailBody()),
  ];
  assert.deepEqual(responses.map(r => r.code), [400, 400, 405, 415, 413, 429]);
  for (const response of responses) {
    assert.deepEqual(Object.keys(response.body), ["error"]);
    assert.equal(JSON.stringify(response.body).includes("MARKER"), false);
    assert.equal(JSON.stringify(response.body).includes("1399"), false);
  }
});

// ---- QA hardening: peer bucket --------------------------------------------

test("the peer bucket comes from the socket address only, hashed into 4,096 buckets", async () => {
  const {createHash} = require("node:crypto");
  const store = memoryStore();
  const buckets = [];
  const claim = store.claim.bind(store);
  store.claim = async input => { buckets.push(input.peerBucket); return claim(input); };
  const {handler} = harness({store});
  const expected = address => createHash("sha256").update(address).digest("hex").slice(0, 3);
  await call(handler, detailBody({showID: 1}), {headers: {"content-type": "application/json", "x-forwarded-for": "1.2.3.4"}});
  await call(handler, detailBody({showID: 2}), {headers: {"content-type": "application/json", "x-forwarded-for": "5.6.7.8"}});
  await call(handler, detailBody({showID: 3}), {socket: {remoteAddress: "2001:db8::1"}});
  await call(handler, detailBody({showID: 4}), {socket: {remoteAddress: "not-an-ip"}});
  await call(handler, detailBody({showID: 5}), {socket: undefined});
  assert.deepEqual(buckets, [expected("203.0.113.7"), expected("203.0.113.7"), expected("2001:db8::1"),
    expected("unknown-peer"), expected("unknown-peer")]);
  for (const bucket of buckets) assert.match(bucket, /^[0-9a-f]{3}$/);
});

// ---- QA hardening: cache keys and freshness --------------------------------

test("cache keys are hashed, include the language and never the region", async () => {
  assert.match(detailKey(1399, "en-US"), /^[0-9a-f]{64}$/);
  assert.match(seasonKey(1399, 0, "en-US"), /^[0-9a-f]{64}$/);
  assert.notEqual(detailKey(1399, "en-US"), detailKey(1399, "ja-JP"));
  assert.notEqual(seasonKey(1399, 1, "en-US"), seasonKey(1399, 1, "ja-JP"));
  assert.notEqual(seasonKey(1399, 1, "en-US"), seasonKey(13991, 1, "en-US"));
  assert.notEqual(seasonKey(1, 11, "en-US"), seasonKey(11, 1, "en-US"));
  assert.notEqual(detailKey(1399, "en-US"), seasonKey(1399, 0, "en-US"));
  const {handler, tmdb} = harness();
  for (const region of ["US", "GB", "DE", "JP"]) await call(handler, detailBody({region}));
  assert.equal(tmdb.calls.detail.length, 1);
  await call(handler, detailBody({language: "ja-JP"}));
  assert.equal(tmdb.calls.detail.length, 2);
});

test("an ended show with a scheduled next episode is only fresh for 6 h", async () => {
  const clock = {now: instant};
  const {handler, tmdb} = harness({clock, tmdb: fakeTMDB({detail: () => rawDetail(1399, {status: "Ended"})})});
  await call(handler, detailBody());
  clock.now = instant + 6 * HOUR - 1;
  await call(handler, detailBody());
  assert.equal(tmdb.calls.detail.length, 1);
  clock.now = instant + 6 * HOUR;
  await call(handler, detailBody());
  assert.equal(tmdb.calls.detail.length, 2);
});

test("a season with an undated or future episode counts as airing (6 h) even when the show has ended", async () => {
  for (const airDate of [null, "2027-01-01"]) {
    const clock = {now: instant};
    const tmdb = fakeTMDB({
      detail: () => rawDetail(1399, {status: "Ended", next_episode_to_air: null}),
      seasons: ({seasonNumbers}) => ({id: 1399, ...Object.fromEntries(seasonNumbers.map(n =>
        ["season/" + n, rawSeason(n, 1399, 3, airDate)]))}),
    });
    const {handler} = harness({clock, tmdb});
    await call(handler, seasonsBody([1]));
    clock.now = instant + 6 * HOUR - 1;
    await call(handler, seasonsBody([1]));
    assert.equal(tmdb.calls.seasons.length, 1, String(airDate));
    clock.now = instant + 6 * HOUR;
    await call(handler, seasonsBody([1]));
    assert.equal(tmdb.calls.seasons.length, 2, String(airDate));
    assert.equal(tmdb.calls.detail.length, 1, "the ended detail stays fresh for 24 h");
  }
});

test("a fully aired season of an ended show stays fresh until exactly 24 h", async () => {
  const clock = {now: instant};
  const {handler, tmdb} = harness({clock,
    tmdb: fakeTMDB({detail: () => rawDetail(1399, {status: "Ended", next_episode_to_air: null})})});
  await call(handler, seasonsBody([1]));
  clock.now = instant + 24 * HOUR - 1;
  await call(handler, seasonsBody([1]));
  assert.equal(tmdb.calls.seasons.length, 1);
  clock.now = instant + 24 * HOUR;
  await call(handler, seasonsBody([1]));
  assert.equal(tmdb.calls.seasons.length, 2);
});

test("a cold request for a season the detail doesn't list costs one detail call and no season call", async () => {
  const {handler, tmdb, logs} = harness();
  const first = await call(handler, seasonsBody([9]));
  assert.equal(first.code, 404);
  assert.deepEqual(first.body, {error: "Season not found"});
  const again = await call(handler, seasonsBody([1, 201 - 1]));
  assert.equal(again.code, 404);
  assert.equal(tmdb.calls.detail.length, 1);
  assert.equal(tmdb.calls.seasons.length, 0);
  assert.deepEqual(logs.info.map(e => e.cache), ["notFound", "notFound"]);
});

test("a TMDB 404 for a seasons batch is cached for an hour", async () => {
  const clock = {now: instant};
  const tmdb = fakeTMDB({seasons: () => { throw new UpstreamError("Detail provider has no such show", {notFound: true}); }});
  const {handler, store} = harness({clock, tmdb});
  assert.equal((await call(handler, seasonsBody([1, 2]))).code, 404);
  clock.now = instant + HOUR - 1;
  assert.equal((await call(handler, seasonsBody([1]))).code, 404);
  assert.equal((await call(handler, seasonsBody([2]))).code, 404);
  assert.equal(tmdb.calls.seasons.length, 1);
  assert.equal(store.entries.get(seasonKey(1399, 1, "en-US")).notFound, true);
  clock.now = instant + HOUR;
  await call(handler, seasonsBody([1]));
  assert.equal(tmdb.calls.seasons.length, 2);
});

test("season responses for another show, season or episode are upstream errors and are not cached", async () => {
  const bad = [
    ({seasonNumbers}) => ({...rawSeasons(seasonNumbers), id: 1400}),
    () => ({id: 1399, "season/1": {...rawSeason(1), season_number: 2}}),
    () => ({id: 1399, "season/1": rawSeason(1, 77)}),
    () => ({id: 1399, "season/1": {...rawSeason(1), episodes: rawSeason(1).episodes.map(e => ({...e, season_number: 3}))}}),
    () => ({id: 1399, "season/1": {id: 501, season_number: 1}}),
    () => [],
  ];
  for (const seasons of bad) {
    const {handler, store} = harness({tmdb: fakeTMDB({seasons})});
    const response = await call(handler, seasonsBody([1]));
    assert.equal(response.code, 503);
    assert.deepEqual(response.body, {error: "Show detail temporarily unavailable"});
    assert.equal(store.entries.get(seasonKey(1399, 1, "en-US")).payload, undefined);
    assert.deepEqual(store.fails.at(-1), [seasonKey(1399, 1, "en-US")]);
  }
});

test("stale seasons are served when TMDB fails, with the oldest fetchedAt", async () => {
  let fail = false;
  const clock = {now: instant};
  const tmdb = fakeTMDB({
    detail: () => rawDetail(1399, {status: "Ended", next_episode_to_air: null}),
    seasons: ({seasonNumbers}) => {
      if (fail) throw new UpstreamError("Detail provider unavailable");
      return rawSeasons(seasonNumbers);
    },
  });
  const {handler, logs} = harness({clock, tmdb});
  await call(handler, seasonsBody([1]));
  clock.now = instant + HOUR;
  const mixed = await call(handler, seasonsBody([2, 1]));
  assert.equal(mixed.body.fetchedAt, new Date(instant).toISOString());
  assert.equal(mixed.body.stale, false);
  fail = true;
  clock.now = instant + 25 * HOUR;
  const stale = await call(handler, seasonsBody([1, 2]));
  assert.equal(stale.code, 200);
  assert.equal(stale.body.stale, true);
  assert.equal(stale.body.fetchedAt, new Date(instant).toISOString());
  assert.deepEqual(Object.keys(stale.body.payload), ["season/1", "season/2"]);
  assert.equal(logs.info.at(-1).cache, "stale");
  assert.equal(tmdb.calls.seasons.length, 3);
});

test("stale data is served at exactly 7 days old and a cached not-found is never served as stale", async () => {
  let fail = false;
  const clock = {now: instant};
  const tmdb = fakeTMDB({detail: () => { if (fail) throw new UpstreamError("Detail provider unavailable"); return rawDetail(); }});
  const {handler} = harness({clock, tmdb});
  await call(handler, detailBody());
  fail = true;
  // Literal spec values, so a changed constant can't move the test with it.
  clock.now = instant + 7 * 24 * HOUR;
  const edge = await call(handler, detailBody());
  assert.equal(edge.code, 200);
  assert.equal(edge.body.stale, true);
  clock.now = instant + 7 * 24 * HOUR + 1;
  assert.equal((await call(handler, detailBody())).code, 503);

  let missing = true;
  const notFoundClock = {now: instant};
  const gone = harness({clock: notFoundClock, tmdb: fakeTMDB({detail: () => {
    if (missing) throw new UpstreamError("Detail provider has no such show", {notFound: true});
    throw new UpstreamError("Detail provider unavailable");
  }})});
  assert.equal((await call(gone.handler, detailBody())).code, 404);
  missing = false;
  notFoundClock.now = instant + HOUR;
  assert.equal((await call(gone.handler, detailBody())).code, 503);
});

test("during a failure backoff with nothing cached, requests get 503 without calling TMDB", async () => {
  let fail = true;
  const clock = {now: instant};
  const tmdb = fakeTMDB({detail: () => { if (fail) throw new UpstreamError("Detail provider unavailable"); return rawDetail(); }});
  const {handler} = harness({clock, tmdb});
  assert.equal((await call(handler, detailBody())).code, 503);
  fail = false;
  clock.now = instant + 4999;
  assert.equal((await call(handler, detailBody())).code, 503);
  assert.equal(tmdb.calls.detail.length, 1);
  clock.now = instant + 5000;
  assert.equal((await call(handler, detailBody())).code, 200);
  assert.equal(tmdb.calls.detail.length, 2);
});

// ---- QA hardening: limits and failing closed --------------------------------

function seasonGate(store, behavior) {
  const claim = store.claim.bind(store);
  const seasonKeys = new Set(Array.from({length: 201}, (_, n) => seasonKey(1399, n, "en-US")));
  store.claim = async input => (input.requests.some(r => seasonKeys.has(r.key)) ? behavior(input) : claim(input));
  return store;
}

test("the seasons claim fails closed after a detail hit", async () => {
  const store = seasonGate(memoryStore(), () => { throw new Error("transaction failed"); });
  const {handler, tmdb} = harness({store});
  assert.equal((await call(handler, detailBody())).code, 200);
  const response = await call(handler, seasonsBody([1, 2]));
  assert.equal(response.code, 503);
  assert.deepEqual(response.body, {error: "Show detail temporarily unavailable"});
  assert.equal(tmdb.calls.seasons.length, 0);
});

test("a refused seasons miss returns 429 with Retry-After and spends no TMDB call", async () => {
  const store = seasonGate(memoryStore(), () => ({state: "limited", reason: "window", retryAfterMs: 20 * 60000}));
  const {handler, tmdb, logs} = harness({store});
  const response = await call(handler, seasonsBody([1]));
  assert.equal(response.code, 429);
  assert.equal(response.headers["Retry-After"], "1200");
  assert.deepEqual(response.body, {error: "Show detail limit reached"});
  assert.deepEqual(logs.refused, [{kind: "seasons", reason: "window"}]);
  assert.equal(tmdb.calls.seasons.length, 0);
  assert.equal(tmdb.calls.detail.length, 1);
});

test("every refusal reason maps to 429 and rounds Retry-After up to at least one second", async () => {
  for (const [reason, retryAfterMs, header] of [["peer", 1, "1"], ["burst", 999, "1"], ["hour", 1000, "1"],
    ["day", 86_400_000, "86400"], ["breaker", 600_000, "600"], ["window", 1001, "2"]]) {
    const {handler, tmdb, logs} = harness({store: memoryStore({limited: {reason, retryAfterMs}})});
    const response = await call(handler, detailBody());
    assert.equal(response.code, 429, reason);
    assert.equal(response.headers["Retry-After"], header, reason);
    assert.deepEqual(logs.refused, [{kind: "detail", reason}]);
    assert.equal(tmdb.calls.detail.length, 0);
  }
});

test("a failed cache write after an admitted fetch still returns the data, uncached", async () => {
  const store = memoryStore();
  store.finish = async () => { throw new Error("write failed"); };
  const {handler, tmdb, logs} = harness({store});
  const response = await call(handler, detailBody());
  assert.equal(response.code, 200);
  assert.equal(response.body.stale, false);
  assert.equal(response.body.payload.id, 1399);
  assert.equal(tmdb.calls.detail.length, 1);
  assert.deepEqual(logs.storeFailure, [{kind: "detail", operation: "write"}]);
  assert.equal(store.entries.get(detailKey(1399, "en-US")).payload, undefined);
});

test("a failed lease release or breaker write is logged and still fails the request safely", async () => {
  const store = memoryStore();
  store.fail = async () => { throw new Error("release failed"); };
  store.tripBreaker = async () => { throw new Error("breaker failed"); };
  const tmdb = fakeTMDB({seasons: () => { throw new UpstreamError("Detail provider throttled", {throttled: true}); }});
  const {handler, logs} = harness({store, tmdb});
  const response = await call(handler, seasonsBody([1]));
  assert.equal(response.code, 503);
  assert.deepEqual(logs.storeFailure, [{kind: "seasons", operation: "breaker"}, {kind: "seasons", operation: "release"}]);
});

test("a TMDB 429 on a seasons batch trips the breaker; other failures don't", async () => {
  const throttled = harness({tmdb: fakeTMDB({seasons: () => { throw new UpstreamError("x", {throttled: true}); }})});
  assert.equal((await call(throttled.handler, seasonsBody([1]))).code, 503);
  assert.equal(throttled.store.trips, 1);
  const broken = harness({tmdb: fakeTMDB({detail: () => { throw new UpstreamError("Detail provider unavailable"); }})});
  assert.equal((await call(broken.handler, detailBody())).code, 503);
  assert.equal(broken.store.trips, 0);
});

test("the lease wait gives up at the request deadline, not only after every retry", async () => {
  const store = memoryStore();
  let claims = 0;
  store.claim = async () => { claims++; return {state: "wait"}; };
  const clock = {now: instant};
  let sleeps = 0;
  const {handler, tmdb} = harness({store, clock, sleep: async ms => { clock.now += sleeps++ === 0 ? 14000 : ms; }});
  const response = await call(handler, detailBody());
  assert.equal(response.code, 503);
  // 1 s left after the first sleep is less than a detail fetch needs, so no further claim.
  assert.equal(sleeps, 1);
  assert.equal(claims, 1);
  assert.equal(tmdb.calls.detail.length, 0);
});

test("an unexpected claim state fails closed", async () => {
  const store = memoryStore();
  store.claim = async () => ({state: "surprise"});
  const {handler, tmdb} = harness({store});
  assert.equal((await call(handler, detailBody())).code, 503);
  assert.equal(tmdb.calls.detail.length, 0);
});

// ---- QA hardening: transport ------------------------------------------------

function exactJSON(bytes) {
  const prefix = '{"id":1,"p":"';
  const suffix = '"}';
  return prefix + "x".repeat(bytes - prefix.length - suffix.length) + suffix;
}

test("the transport accepts bodies of exactly 512 KiB and 2 MiB, and rejects a declared oversize detail unread", async () => {
  const using = response => createTMDBDetail({apiKey: KEY, fetchImpl: async () => response});
  const detail = exactJSON(limits.DETAIL_UPSTREAM_BYTES);
  assert.equal(Buffer.byteLength(detail), 512 * 1024);
  assert.equal((await using(new Response(detail)).detail({showID: 1, language: "en-US"})).id, 1);
  const seasons = exactJSON(limits.SEASONS_UPSTREAM_BYTES);
  assert.equal(Buffer.byteLength(seasons), 2 * 1024 * 1024);
  assert.equal((await using(new Response(seasons)).seasons({showID: 1, seasonNumbers: [1], language: "en-US"})).id, 1);
  await assert.rejects(using(new Response(exactJSON(limits.SEASONS_UPSTREAM_BYTES + 1)))
    .seasons({showID: 1, seasonNumbers: [1], language: "en-US"}), /too large/);

  let pulled = 0;
  let cancelled = false;
  const body = new ReadableStream({
    pull(controller) { pulled++; controller.enqueue(new Uint8Array(16)); },
    cancel() { cancelled = true; },
  });
  const declared = new Response(body, {headers: {"content-length": String(limits.DETAIL_UPSTREAM_BYTES + 1)}});
  await assert.rejects(using(declared).detail({showID: 1, language: "en-US"}), /too large/);
  assert.equal(cancelled, true);
  assert.ok(pulled <= 1, "the declared oversize body is not read");
});

test("the transport refuses bad input and a missing key without fetching", async () => {
  let fetches = 0;
  const fetchImpl = async () => { fetches++; return new Response("{}"); };
  const tmdb = createTMDBDetail({apiKey: KEY, fetchImpl});
  for (const showID of [0, -1, 10_000_001, 1.5, "1"]) {
    await assert.rejects(tmdb.detail({showID, language: "en-US"}), UpstreamError);
  }
  for (const seasonNumbers of [[], [1, 2, 3, 4, 5, 6, 7, 8, 9], [201], [-1], [1.5], "1"]) {
    await assert.rejects(tmdb.seasons({showID: 1, seasonNumbers, language: "en-US"}), UpstreamError);
  }
  await assert.rejects(createTMDBDetail({apiKey: "", fetchImpl}).detail({showID: 1, language: "en-US"}), UpstreamError);
  assert.equal(fetches, 0);
});

test("every transport failure is a fresh UpstreamError with a fixed message and no URL or key", async () => {
  const leaky = url => Object.assign(new TypeError("redirect mode is set to error: " + url), {cause: new Error(String(url))});
  const fetches = [
    async url => { throw leaky(url); },
    async url => { throw new DOMException("The operation was aborted due to timeout " + url, "TimeoutError"); },
    async () => new Response("not json", {status: 200}),
    async () => new Response("{}", {status: 302, headers: {location: "https://evil.example"}}),
    async () => new Response("{}", {status: 503}),
    async () => new Response(null, {status: 200}),
    async () => streamResponse(200, limits.DETAIL_UPSTREAM_BYTES + 1),
    async url => ({status: 200, ok: true, url: String(url), headers: new Headers(),
      body: (async function* () { throw new Error("socket hang up " + url); })()}),
  ];
  const fixed = new Set(["Detail provider unavailable", "Detail provider response too large"]);
  for (const fetchImpl of fetches) {
    const transport = createTMDBDetail({apiKey: KEY, fetchImpl});
    const error = await transport.detail({showID: 1399, language: "en-US"}).catch(e => e);
    assert.ok(error instanceof UpstreamError, String(error));
    assert.ok(fixed.has(error.message), error.message);
    assert.equal(error.cause, undefined);
    const dump = JSON.stringify({...error, message: error.message, stack: error.stack});
    assert.equal(dump.includes(KEY), false);
    assert.equal(dump.includes("themoviedb"), false);
    assert.equal(dump.includes("api_key"), false);

    const {handler, logs} = harness({tmdb: transport});
    const response = await call(handler, detailBody());
    assert.equal(response.code, 503);
    const everything = JSON.stringify({response: response.body, headers: response.headers, logs});
    assert.equal(everything.includes(KEY), false);
    assert.equal(everything.includes("themoviedb"), false);
  }
});

test("an oversize upstream detail through the handler is a 503 and writes no cache entry", async () => {
  const tmdb = createTMDBDetail({apiKey: KEY, fetchImpl: async () => streamResponse(200, limits.DETAIL_UPSTREAM_BYTES + 1)});
  const {handler, store} = harness({tmdb});
  assert.equal((await call(handler, detailBody())).code, 503);
  assert.deepEqual(store.finishes, []);
  assert.equal(store.entries.get(detailKey(1399, "en-US")).payload, undefined);
});

// ---- QA hardening: deployment configuration ---------------------------------

test("Firestore exempts the detail cache payload from indexing and expires entries on purgeAt", () => {
  const {fieldOverrides} = require("../../firebase/firestore.indexes.json");
  const detail = fieldOverrides.filter(o => o.collectionGroup === "catalogDetailCache");
  assert.deepEqual(detail.find(o => o.fieldPath === "purgeAt"),
    {collectionGroup: "catalogDetailCache", fieldPath: "purgeAt", ttl: true, indexes: []});
  assert.deepEqual(detail.find(o => o.fieldPath === "payload"),
    {collectionGroup: "catalogDetailCache", fieldPath: "payload", indexes: []});
});

test("showDetail is a public us-central1 function with the approved scaling, timeout and secret", () => {
  const {showDetail} = require("../index");
  const endpoint = showDetail.__endpoint;
  assert.deepEqual(endpoint.region, ["us-central1"]);
  assert.deepEqual(endpoint.httpsTrigger.invoker, ["public"]);
  assert.equal(endpoint.maxInstances, 4);
  assert.equal(endpoint.concurrency, 8);
  assert.equal(endpoint.timeoutSeconds, 20);
  assert.deepEqual(endpoint.secretEnvironmentVariables.map(s => s.key), ["TMDB_API_KEY"]);
});

test("the exported limits match the approved spec values", () => {
  assert.deepEqual(limits, {MAX_BODY_BYTES: 1024, DETAIL_UPSTREAM_BYTES: 512 * 1024, SEASONS_UPSTREAM_BYTES: 2 * 1024 * 1024,
    MAX_DOCUMENT_BYTES: 900 * 1024, STALE_LIMIT: 7 * 24 * HOUR, DETAIL_TTL: 6 * HOUR, ENDED_DETAIL_TTL: 24 * HOUR,
    SEASON_TTL: 24 * HOUR, AIRING_SEASON_TTL: 6 * HOUR, NOT_FOUND_TTL: HOUR});
});

test("the store's limits, lease, breaker and purge windows match the approved spec values", () => {
  const store = require("../show-detail-store");
  assert.deepEqual({...store.LIMITS}, {peerPerMinute: 60, perHour: 1000, perDay: 3000, perSecond: 5});
  assert.equal(Object.isFrozen(store.LIMITS), true);
  assert.equal(store.BREAKER_MS, 10 * 60000);
  assert.equal(store.PURGE_AFTER, 7 * 24 * HOUR);
  assert.equal(store.LEASE_MS, 15000);
  assert.equal(store.FAILURE_BACKOFF, 5000);
  assert.equal(store.CACHE, "catalogDetailCache");
  assert.equal(store.BUDGETS, "catalogDetailBudgets");
});

// ---- Review fixes: deadline, release, TTL, logging and Retry-After ---------

test("a seasons request that ran out of time for its second phase is a 503 before 15 s with no seasons claim", async () => {
  const store = memoryStore();
  const claim = store.claim.bind(store);
  let detailClaims = 0;
  let seasonClaims = 0;
  const seasonKeys = new Set(Array.from({length: 201}, (_, n) => seasonKey(1399, n, "en-US")));
  store.claim = async input => {
    if (input.requests.some(r => seasonKeys.has(r.key))) { seasonClaims++; return claim(input); }
    // Another caller holds the detail lease for the first six waits (7.4 s).
    return ++detailClaims <= 6 ? {state: "wait"} : claim(input);
  };
  const clock = {now: instant};
  const tmdb = fakeTMDB({detail: () => { clock.now += timing.DETAIL_TIMEOUT_MS; return rawDetail(); }});
  const {handler, logs} = harness({store, tmdb, clock, sleep: async ms => { clock.now += ms; }});
  const response = await call(handler, seasonsBody([1, 2]));
  assert.equal(response.code, 503);
  assert.ok(clock.now - instant < timing.REQUEST_BUDGET_MS, "gave up at " + (clock.now - instant) + " ms");
  assert.equal(detailClaims, 7);
  assert.equal(seasonClaims, 0);
  assert.equal(tmdb.calls.seasons.length, 0);
  // The detail fetch was told how much of the request was left.
  assert.equal(tmdb.calls.detail[0].timeoutMs, timing.REQUEST_BUDGET_MS - 7400);
  assert.deepEqual(logs.info, [{kind: "seasons", cache: "miss", status: 503}]);
});

test("no claim is made when the time left is less than the phase's fetch timeout plus the margin", async () => {
  const store = memoryStore();
  // A clock that jumps 9.6 s between reading the deadline and the first claim
  // leaves 5.4 s: short of 5 s + 0.5 s.
  let reads = 0;
  const {handler, tmdb} = harness({store, clock: {get now() { return reads++ === 0 ? instant : instant + 9600; }}});
  assert.equal((await call(handler, detailBody())).code, 503);
  assert.equal(store.claims, 0);
  assert.equal(tmdb.calls.detail.length, 0);
});

test("the transport caps its timeout at what the caller has left", async () => {
  const fetchImpl = (url, {signal}) => new Promise((_, reject) => {
    signal.addEventListener("abort", () => reject(signal.reason));
  });
  const transport = createTMDBDetail({apiKey: KEY, fetchImpl});
  // AbortSignal.timeout timers are unref'd; hold the event loop open meanwhile.
  const keepAlive = setTimeout(() => {}, 10000);
  const started = Date.now();
  try {
    await assert.rejects(transport.detail({showID: 1, language: "en-US", timeoutMs: 20}), /Detail provider unavailable/);
    await assert.rejects(transport.seasons({showID: 1, seasonNumbers: [1], language: "en-US", timeoutMs: 20}),
      /Detail provider unavailable/);
  } finally {
    clearTimeout(keepAlive);
  }
  // Uncapped, each call would wait 5 s or 8 s.
  assert.ok(Date.now() - started < 2000);
});

test("a failed cache write releases the lease without a backoff, so a waiter retries at once", async () => {
  const store = memoryStore();
  store.finish = async () => { throw new Error("write failed"); };
  const started = Promise.withResolvers();
  const gate = Promise.withResolvers();
  let calls = 0;
  const tmdb = fakeTMDB({detail: async () => {
    if (calls++ === 0) { started.resolve(); await gate.promise; }
    return rawDetail();
  }});
  let first;
  let sleeps = 0;
  const {handler, logs} = harness({store, tmdb, sleep: async () => {
    if (sleeps++ === 0) { gate.resolve(); await first; }
  }});
  first = call(handler, detailBody());
  await started.promise;
  const second = await call(handler, detailBody(), {socket: {remoteAddress: "198.51.100.9"}});
  assert.equal((await first).code, 200);
  assert.equal(second.code, 200);
  assert.equal(second.body.stale, false);
  assert.equal(sleeps, 1);
  assert.equal(store.fails.length, 0);
  assert.equal(store.releases.length, 2);
  assert.equal(store.entries.get(detailKey(1399, "en-US")).retryAt, undefined);
  assert.deepEqual(logs.storeFailure, [{kind: "detail", operation: "write"}, {kind: "detail", operation: "write"}]);
});

test("a failed release after a failed cache write is logged and the data is still served", async () => {
  const store = memoryStore();
  store.finish = async () => { throw new Error("write failed"); };
  store.release = async () => { throw new Error("release failed"); };
  const {handler, logs} = harness({store});
  assert.equal((await call(handler, detailBody())).code, 200);
  assert.deepEqual(logs.storeFailure, [{kind: "detail", operation: "write"}, {kind: "detail", operation: "release"}]);
});

test("an ended show whose next episode is omitted (unknown) stays on the 6 h TTL", async () => {
  const raw = rawDetail(1399, {status: "Ended"});
  delete raw.next_episode_to_air;
  const {handler, tmdb, clock} = harness({tmdb: fakeTMDB({detail: () => raw})});
  await call(handler, detailBody());
  clock.now = instant + 6 * HOUR - 1;
  await call(handler, detailBody());
  assert.equal(tmdb.calls.detail.length, 1);
  clock.now = instant + 6 * HOUR;
  await call(handler, detailBody());
  assert.equal(tmdb.calls.detail.length, 2);
});

test("a seasons request with a detail hit logs cache none when the seasons phase is refused or fails", async () => {
  let mode = "ok";
  const store = seasonGate(memoryStore(), input => {
    if (mode === "limited") return {state: "limited", reason: "hour", retryAfterMs: 1000};
    throw new Error("transaction failed");
  });
  const {handler, logs} = harness({store});
  await call(handler, detailBody());
  mode = "limited";
  assert.equal((await call(handler, seasonsBody([1]))).code, 429);
  assert.deepEqual(logs.info.at(-1), {kind: "seasons", cache: "none", status: 429});
  mode = "broken";
  assert.equal((await call(handler, seasonsBody([1]))).code, 503);
  assert.deepEqual(logs.info.at(-1), {kind: "seasons", cache: "none", status: 503});

  const upstream = harness({tmdb: fakeTMDB({seasons: () => { throw new UpstreamError("Detail provider unavailable"); }})});
  await call(upstream.handler, detailBody());
  assert.equal((await call(upstream.handler, seasonsBody([1]))).code, 503);
  assert.deepEqual(upstream.logs.info.at(-1), {kind: "seasons", cache: "none", status: 503});
  // A detail hit and a seasons hit still log "hit".
  const fine = harness();
  await call(fine.handler, seasonsBody([1]));
  await call(fine.handler, seasonsBody([1]));
  assert.deepEqual(fine.logs.info.map(e => e.cache), ["miss", "hit"]);
});

test("a refusal without a usable retry time sends Retry-After 60, never NaN", async () => {
  for (const limited of [{reason: "peer"}, {reason: "peer", retryAfterMs: NaN}, {reason: "peer", retryAfterMs: "soon"}]) {
    const {handler} = harness({store: memoryStore({limited})});
    const response = await call(handler, detailBody());
    assert.equal(response.code, 429);
    assert.equal(response.headers["Retry-After"], "60");
  }
});

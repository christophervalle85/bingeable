"use strict";

const assert = require("node:assert/strict");
const test = require("node:test");
const {allowAll, allowInstall, guardOf} = require("./guard-fixture.cjs");
const {createMemoryCache} = require("../memory-cache");
const {artwork} = require("../discover-page");
const {LANGUAGES} = require("../search-catalog");
const {
  createShowDetailHandler, createTMDBDetail, parseRequest, projectDetail, projectSeason, detailKey, seasonKey,
  providersKey, isFinished, checkedAtFor, UpstreamError, limits, timing,
} = require("../show-detail");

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

// Revision 3: Ended or Canceled with next_episode_to_air explicitly null is
// finished. An Ended show with the field omitted is still ongoing.
function endedUnknownNext(id = 1399) {
  const raw = rawDetail(id, {status: "Ended"});
  delete raw.next_episode_to_air;
  return raw;
}
const finishedDetail = (id = 1399, overrides = {}) =>
  rawDetail(id, {status: "Ended", next_episode_to_air: null, ...overrides});
const DAY = 24 * HOUR;

function rawSeasons(numbers, showID = 1399) {
  const raw = {id: showID, name: "A Show"};
  for (const n of numbers) raw["season/" + n] = rawSeason(n, showID);
  return raw;
}

// A small in-memory stand-in for show-detail-store.js. It keeps the same
// claim states and token fence, and JSON round-trips writes as Firestore would
// drop `undefined`.
function memoryStore({limited, claimError, coverage = null} = {}) {
  const entries = new Map();
  // The change index, by show ID, as catalogDetailShows holds it.
  const index = new Map();
  return {
    entries, index, coverage, claims: 0, finishes: [], fails: [], releases: [], trips: 0, coverageReads: 0,
    owned: [],
    async claim({requests, companions = [], showID, peerBucket, now}) {
      this.claims++;
      assert.match(peerBucket, /^[a-f0-9]{3}$/);
      if (claimError) throw new Error("transaction failed");
      const shown = showID === undefined || !index.has(showID) ? undefined : structuredClone(index.get(showID));
      const keys = [...new Set([...requests.map(r => r.key), ...companions])];
      const view = new Map(keys.map(key => [key, entries.get(key)]));
      const needed = requests.filter(r => !(view.get(r.key)?.expiresAt > now && r.fresh(view.get(r.key), now, shown)));
      if (!needed.length) return {state: "hit", entries: view, index: shown};
      if (needed.some(r => view.get(r.key)?.leaseUntil > now)) return {state: "wait"};
      if (needed.some(r => view.get(r.key)?.retryAt > now)) return {state: "unavailable", entries: view, index: shown};
      const refusal = this.limited ?? limited;
      if (refusal) return {state: "limited", ...refusal, entries: view, index: shown};
      const token = "token-" + this.claims;
      const owned = needed.map(r => r.key);
      for (const key of companions) if (!owned.includes(key) && !(view.get(key)?.leaseUntil > now)) owned.push(key);
      for (const key of owned) entries.set(key, {...entries.get(key), token, leaseUntil: now + 15000});
      this.owned.push(owned);
      return {state: "owner", token, owned, entries: view, index: shown};
    },
    async finish({token, writes, now, index: update}) {
      this.finishes.push(writes.map(w => w.key));
      const written = [];
      for (const {key, fields} of writes) {
        const entry = entries.get(key);
        if (entry?.token !== token || !(entry.leaseUntil > now)) continue;
        entries.set(key, JSON.parse(JSON.stringify(fields)));
        written.push(key);
      }
      if (update && written.length) {
        const current = index.get(update.showID) ?? {};
        const union = (old = [], added) => [...new Set([...old, ...added])].sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
        index.set(update.showID, {...current, showID: update.showID, seasons: union(current.seasons, update.seasons),
          languages: union(current.languages, update.languages), purgeAt: Math.max(update.purgeAt, current.purgeAt ?? 0)});
      }
      return written;
    },
    async readCoverage() { this.coverageReads++; return this.coverage; },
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

// A changes feed that has vouched for everything cached since a day before
// `instant`: finished entries then stay fresh to their 171-day expiry.
const healthyFeed = () => memoryStore({coverage: {from: instant - DAY, through: instant + 400 * DAY}});

const rawProviders = (id = 1399) => ({id, results: rawDetail(id)["watch/providers"].results});

function fakeTMDB({detail = () => rawDetail(), seasons = ({seasonNumbers}) => rawSeasons(seasonNumbers),
  providers = ({showID}) => rawProviders(showID)} = {}) {
  const calls = {detail: [], seasons: [], providers: []};
  return {
    calls,
    async detail(input) { calls.detail.push(input); return detail(input); },
    async seasons(input) { calls.seasons.push(input); return seasons(input); },
    async providers(input) { calls.providers.push(input); return providers(input); },
  };
}

function harness({store = memoryStore(), tmdb = fakeTMDB(), clock = {now: instant}, sleep, guard = allowAll, cache = null} = {}) {
  const logs = {info: [], refused: [], storeFailure: []};
  const handler = createShowDetailHandler({guard, cache, store, tmdb, now: () => clock.now, sleep: sleep ?? (async () => {}),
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

// ---- Optional people and dates: cast, networks, creators, first air date ----

const castMember = (id, order, overrides = {}) => ({adult: false, gender: 2, id, known_for_department: "Acting",
  name: "Actor " + id, original_name: "Unlisted", popularity: 12.5, profile_path: "/p" + id + ".jpg",
  character: "Role " + id, credit_id: "c" + id, order, ...overrides});

// rawDetail() has none of these blocks, like an entry cached before them.
const withPeople = (overrides = {}) => rawDetail(1399, {
  first_air_date: "2008-01-20",
  credits: {id: 1399, cast: [castMember(17419, 1), castMember(84497, 0, {character: null}), castMember(1, 2)],
    crew: [{id: 66633, name: "Unlisted Crew", job: "Director", profile_path: "/crew.jpg"}]},
  networks: [{id: 174, name: "AMC", logo_path: "/amc.png", origin_country: "US"}],
  created_by: [{id: 66633, credit_id: "x", name: "A Creator", original_name: "Unlisted", gender: 2,
    profile_path: "/creator.jpg"}],
  ...overrides,
});

const PEOPLE_FIELDS = ["created_by", "credits", "first_air_date", "networks"];

test("detail projection adds cast in TMDB order, networks, creators and the first air date", () => {
  const detail = projectDetail(withPeople(), 1399);
  assert.equal(detail.first_air_date, "2008-01-20");
  // Sorted by `order`; crew and every unlisted field dropped; null character kept.
  assert.deepEqual(detail.credits, {cast: [
    {id: 84497, name: "Actor 84497", character: null, profile_path: "/p84497.jpg"},
    {id: 17419, name: "Actor 17419", character: "Role 17419", profile_path: "/p17419.jpg"},
    {id: 1, name: "Actor 1", character: "Role 1", profile_path: "/p1.jpg"},
  ]});
  assert.deepEqual(detail.networks, [{id: 174, name: "AMC", logo_path: "/amc.png"}]);
  assert.deepEqual(detail.created_by, [{id: 66633, name: "A Creator"}]);
  // The fields the app already reads are unchanged by the new blocks.
  const before = projectDetail(rawDetail(), 1399);
  for (const field of PEOPLE_FIELDS) delete detail[field];
  assert.deepEqual(detail, before);
});

test("cast is capped at 12, networks and creators at 5, each the first entries", () => {
  const cast = Array.from({length: 13}, (_, i) => castMember(100 + i, 12 - i));
  const detail = projectDetail(withPeople({credits: {cast},
    networks: Array.from({length: 6}, (_, i) => ({id: 10 + i, name: "N" + i, logo_path: "/n" + i + ".png"})),
    created_by: Array.from({length: 6}, (_, i) => ({id: 20 + i, name: "C" + i}))}), 1399);
  // Order 0 is the last array entry, so sorting decides which 12 are kept.
  assert.deepEqual(detail.credits.cast.map(member => member.id), Array.from({length: 12}, (_, i) => 112 - i));
  assert.deepEqual(detail.networks.map(network => network.id), [10, 11, 12, 13, 14]);
  assert.deepEqual(detail.created_by.map(creator => creator.id), [20, 21, 22, 23, 24]);
});

test("cast entries without a valid order keep their list order after the ordered ones", () => {
  const detail = projectDetail(withPeople({credits: {cast: [castMember(1, undefined), castMember(2, -1),
    castMember(3, 5), castMember(4, "0"), castMember(5, 0)]}}), 1399);
  assert.deepEqual(detail.credits.cast.map(member => member.id), [5, 3, 1, 2, 4]);
});

test("profile and logo paths follow the artwork rule; external URLs are rejected", () => {
  for (const value of ["/ok.jpg", "/ok.png", "https://evil.example/a.jpg", "//evil.example/a.jpg",
    "http://image.tmdb.org/t/p/w185/a.jpg", "/../a.jpg", "/a b.jpg", "a.jpg", "/a.gif", "", null, 42, {}]) {
    const detail = projectDetail(withPeople({credits: {cast: [castMember(7, 0, {profile_path: value})]},
      networks: [{id: 174, name: "AMC", logo_path: value}]}), 1399);
    const expected = artwork(value) ? value : null;
    assert.equal(detail.credits.cast[0].profile_path, expected, String(value));
    assert.equal(detail.networks[0].logo_path, expected, String(value));
  }
});

test("invalid people are dropped, duplicates keep the first, and text is capped", () => {
  const detail = projectDetail(withPeople({
    credits: {cast: [null, "x", [], {id: 0, name: "Zero"}, {id: -3, name: "Negative"}, {id: "5", name: "String"},
      {id: 1.5, name: "Fraction"}, {id: 6}, {id: 7, name: "   "}, {id: 8, name: 8},
      castMember(9, 0, {name: "n".repeat(500), character: "c".repeat(500)}), castMember(9, 1, {name: "Duplicate"}),
      castMember(10, 2, {character: 42})]},
    networks: [{id: 174, name: "AMC"}, {id: 174, name: "AMC again", logo_path: "/b.png"}, {name: "No id"}],
    created_by: [{id: 1, name: ""}, {id: 2, name: " Trimmed "}],
  }), 1399);
  assert.deepEqual(detail.credits.cast.map(member => member.id), [9, 10]);
  assert.equal(detail.credits.cast[0].name.length, 200);
  assert.equal(detail.credits.cast[0].character.length, 200);
  assert.equal(detail.credits.cast[1].character, null);
  assert.deepEqual(detail.networks, [{id: 174, name: "AMC", logo_path: null}]);
  assert.deepEqual(detail.created_by, [{id: 2, name: "Trimmed"}]);
});

test("missing or malformed blocks are left out and never fail the projection", () => {
  const omitted = projectDetail(rawDetail(), 1399);
  for (const field of PEOPLE_FIELDS) assert.equal(Object.hasOwn(omitted, field), false, field);

  for (const credits of [undefined, null, "credits", 7, [], {}, {cast: null}, {cast: "x"}, {cast: {}}]) {
    const detail = projectDetail(withPeople({credits}), 1399);
    assert.equal(Object.hasOwn(detail, "credits"), false, JSON.stringify(credits));
    assert.equal(detail.networks.length, 1);
  }
  for (const networks of [undefined, null, "AMC", {id: 174}, 3]) {
    const detail = projectDetail(withPeople({networks, created_by: networks}), 1399);
    assert.equal(Object.hasOwn(detail, "networks"), false, String(networks));
    assert.equal(Object.hasOwn(detail, "created_by"), false, String(networks));
    assert.equal(detail.credits.cast.length, 3);
  }
  // Present but empty lists are kept as empty lists.
  const empty = projectDetail(withPeople({credits: {cast: []}, networks: [], created_by: []}), 1399);
  assert.deepEqual([empty.credits, empty.networks, empty.created_by], [{cast: []}, [], []]);
  // A present but invalid date is null, as for last_air_date.
  for (const value of [null, "", "2008-02-30", "2008-1-20", "2008-01-20T00:00:00Z", 20080120]) {
    assert.equal(projectDetail(withPeople({first_air_date: value}), 1399).first_air_date, null, String(value));
  }
});

test("a detail response with the new blocks is cached and served again unchanged, re-projected on read", async () => {
  const {handler, tmdb, store} = harness({tmdb: fakeTMDB({detail: () => withPeople()})});
  const miss = await call(handler, detailBody());
  assert.equal(miss.code, 200);
  assert.equal(miss.body.payload.first_air_date, "2008-01-20");
  assert.equal(miss.body.payload.credits.cast.length, 3);
  assert.deepEqual(miss.body.payload.networks, [{id: 174, name: "AMC", logo_path: "/amc.png"}]);
  assert.deepEqual(miss.body.payload.created_by, [{id: 66633, name: "A Creator"}]);
  // The stored payload holds the projection, not TMDB's raw blocks.
  const entry = store.entries.get(detailKey(1399, "en-US"));
  assert.equal(entry.v, 2);
  assert.deepEqual(entry.payload.credits, miss.body.payload.credits);
  assert.equal(entry.payload.credits.crew, undefined);
  const hit = await call(handler, detailBody());
  assert.deepEqual(hit.body, miss.body);
  assert.equal(tmdb.calls.detail.length, 1);

  // A tampered or oversized stored entry is cut back to the rules on read.
  entry.payload.credits.cast = Array.from({length: 20}, (_, i) => ({id: i + 1, name: "S" + i, character: "R",
    profile_path: i === 0 ? "https://evil.example/a.jpg" : "/p.jpg", credit_id: "unlisted"}));
  entry.payload.networks.push(...Array.from({length: 6}, (_, i) => ({id: 500 + i, name: "N", logo_path: "javascript:x"})));
  entry.payload.first_air_date = "not a date";
  const reread = await call(handler, detailBody());
  const {credits, networks, first_air_date: firstAirDate} = reread.body.payload;
  assert.equal(credits.cast.length, 12);
  assert.deepEqual(credits.cast.map(member => member.id), Array.from({length: 12}, (_, i) => i + 1));
  assert.equal(credits.cast[0].profile_path, null);
  assert.deepEqual(Object.keys(credits.cast[1]), ["id", "name", "character", "profile_path"]);
  assert.equal(networks.length, 5);
  assert.equal(networks[1].logo_path, null);
  assert.equal(firstAirDate, null);
  assert.equal(tmdb.calls.detail.length, 1);
});

test("a detail response with malformed credits, networks and creators still succeeds without them", async () => {
  const raw = withPeople({credits: {cast: "broken"}, networks: {id: 174}, created_by: "nobody"});
  delete raw.first_air_date;
  const {handler, store} = harness({tmdb: fakeTMDB({detail: () => raw})});
  const response = await call(handler, detailBody());
  assert.equal(response.code, 200);
  for (const field of PEOPLE_FIELDS) assert.equal(Object.hasOwn(response.body.payload, field), false, field);
  assert.equal(response.body.payload.name, "A Show");
  assert.deepEqual(store.finishes, [[detailKey(1399, "en-US"), providersKey(1399)]]);
});

test("an entry cached before the new fields is served as it was, with no TMDB call and no fields added", async () => {
  const {handler, tmdb, store} = harness();
  // rawDetail() has no credits, networks, creators or first air date, so this
  // stores exactly the shape the deployed function writes today.
  const first = await call(handler, detailBody());
  const entry = store.entries.get(detailKey(1399, "en-US"));
  assert.equal(entry.v, 2);
  for (const field of PEOPLE_FIELDS) assert.equal(Object.hasOwn(entry.payload, field), false, field);
  // Swap TMDB for one that now returns the new blocks: the fresh entry still wins.
  const later = harness({store, tmdb: fakeTMDB({detail: () => withPeople()})});
  const hit = await call(later.handler, detailBody());
  assert.equal(hit.code, 200);
  assert.deepEqual(hit.body, first.body);
  for (const field of PEOPLE_FIELDS) assert.equal(Object.hasOwn(hit.body.payload, field), false, field);
  assert.equal(later.tmdb.calls.detail.length, 0);
  // Once it is due, the refetch fills the new fields in place.
  later.clock.now = instant + limits.DETAIL_TTL;
  const refreshed = await call(later.handler, detailBody());
  assert.equal(later.tmdb.calls.detail.length, 1);
  assert.equal(refreshed.body.payload.credits.cast.length, 3);
});

test("a seasons request works against a detail cached with the new fields", async () => {
  const {handler, tmdb} = harness({tmdb: fakeTMDB({detail: () => withPeople()})});
  assert.equal((await call(handler, detailBody())).code, 200);
  const seasons = await call(handler, seasonsBody([1]));
  assert.equal(seasons.code, 200);
  assert.equal(seasons.body.payload["season/1"].episodes.length, 3);
  assert.equal(tmdb.calls.detail.length, 1);
});

test("the new fields add a bounded amount to a stored detail at their worst case", () => {
  // 4-byte characters at every text cap: the largest UTF-8 the projection can keep.
  const wide = "\u{1F600}".repeat(200);
  const longPath = "/" + "x".repeat(160) + ".jpg";
  const worst = withPeople({
    credits: {cast: Array.from({length: 40}, (_, i) => castMember(i + 1, i, {name: wide, character: wide,
      profile_path: longPath}))},
    networks: Array.from({length: 10}, (_, i) => ({id: i + 1, name: wide, logo_path: longPath})),
    created_by: Array.from({length: 10}, (_, i) => ({id: i + 1, name: wide})),
  });
  const added = Buffer.byteLength(JSON.stringify(projectDetail(worst, 1399))) -
    Buffer.byteLength(JSON.stringify(projectDetail(rawDetail(), 1399)));
  // About 32 KiB at most, against a 900 KiB document limit and a 256 KiB memory-cache entry.
  assert.ok(added < 40 * 1024, String(added));
});

// ---- Credits over the byte cap: one more claimed call without them ----------

const tooLarge = () => new UpstreamError("Detail provider response too large", {tooLarge: true});
// TMDB answers too large with credits and normally without them.
const oversizeWithCredits = (raw = withPeople) => ({credits}) => {
  if (credits !== false) throw tooLarge();
  const {credits: _dropped, ...rest} = raw();
  return rest;
};

function fallbackHarness(options = {}) {
  const h = harness(options);
  h.logs.creditsFallback = [];
  const handler = createShowDetailHandler({guard: allowAll, store: h.store, tmdb: h.tmdb, now: () => h.clock.now,
    sleep: async () => {}, log: {info: e => h.logs.info.push(e), refused: e => h.logs.refused.push(e),
      storeFailure: e => h.logs.storeFailure.push(e), creditsFallback: e => h.logs.creditsFallback.push(e)}});
  return {...h, handler};
}

test("the transport asks for credits unless told not to, and marks only byte-cap failures as too large", async () => {
  const seen = [];
  const tmdb = createTMDBDetail({apiKey: KEY, fetchImpl: async url => {
    seen.push(new URL(url).searchParams.get("append_to_response"));
    return new Response(JSON.stringify({id: 1399}));
  }});
  await tmdb.detail({showID: 1399, language: "en-US"});
  await tmdb.detail({showID: 1399, language: "en-US", credits: true});
  await tmdb.detail({showID: 1399, language: "en-US", credits: false});
  assert.deepEqual(seen, ["watch/providers,credits", "watch/providers,credits", "watch/providers"]);

  const using = response => createTMDBDetail({apiKey: KEY, fetchImpl: async () => response}).detail({showID: 1,
    language: "en-US"});
  const declared = new Response("{}", {headers: {"content-length": String(limits.DETAIL_UPSTREAM_BYTES + 1)}});
  for (const response of [streamResponse(200, limits.DETAIL_UPSTREAM_BYTES + 1), declared]) {
    await assert.rejects(using(response), error => error instanceof UpstreamError && error.tooLarge === true);
  }
  for (const status of [404, 429, 500, 503]) {
    await assert.rejects(using(new Response("{}", {status})), error => error instanceof UpstreamError &&
      error.tooLarge === false, String(status));
  }
  const timeout = createTMDBDetail({apiKey: KEY, fetchImpl: async () => { throw new DOMException("t", "TimeoutError"); }});
  await assert.rejects(timeout.detail({showID: 1, language: "en-US"}), error => error.tooLarge === false);
});

test("a detail too large with credits is claimed again, fetched without them and served with the base fields", async () => {
  const {handler, tmdb, store, logs} = fallbackHarness({tmdb: fakeTMDB({detail: oversizeWithCredits()})});
  const response = await call(handler, detailBody());
  assert.equal(response.code, 200);
  assert.equal(response.body.stale, false);
  const {payload} = response.body;
  // Only the cast comes from `credits`; networks, creators and the first air
  // date are part of the base /tv response and are still there.
  assert.equal(Object.hasOwn(payload, "credits"), false);
  assert.deepEqual(payload.networks, [{id: 174, name: "AMC", logo_path: "/amc.png"}]);
  assert.deepEqual(payload.created_by, [{id: 66633, name: "A Creator"}]);
  assert.equal(payload.first_air_date, "2008-01-20");
  assert.deepEqual(payload["watch/providers"].results.US.flatrate.map(p => p.provider_id), [8, 9]);
  assert.deepEqual(tmdb.calls.detail.map(input => input.credits), [true, false]);
  // Budget: the second call has a claim (and so a miss) of its own.
  assert.equal(store.claims, 2);
  assert.deepEqual(store.owned, [[detailKey(1399, "en-US"), providersKey(1399)],
    [detailKey(1399, "en-US"), providersKey(1399)]]);
  assert.deepEqual(store.releases, [[detailKey(1399, "en-US"), providersKey(1399)]]);
  assert.deepEqual(store.fails, []);
  assert.equal(store.trips, 0);
  assert.deepEqual(logs.creditsFallback, [{showID: 1399}]);
  assert.deepEqual(logs.info, [{kind: "detail", cache: "miss", status: 200}]);
  // Cached without a cast like any other entry; the next request is a hit.
  const hit = await call(handler, detailBody());
  assert.deepEqual(hit.body, response.body);
  assert.equal(tmdb.calls.detail.length, 2);
  assert.equal(store.claims, 3);
});

test("the fallback works through the real transport when TMDB's combined body is over 512 KiB", async () => {
  const seen = [];
  const tmdb = createTMDBDetail({apiKey: KEY, fetchImpl: async url => {
    const append = new URL(url).searchParams.get("append_to_response");
    seen.push(append);
    if (append.includes("credits")) return streamResponse(200, limits.DETAIL_UPSTREAM_BYTES + 1);
    return new Response(JSON.stringify(rawDetail()));
  }});
  const {handler, store, logs} = fallbackHarness({tmdb});
  const response = await call(handler, detailBody());
  assert.equal(response.code, 200);
  assert.equal(response.body.payload.name, "A Show");
  assert.deepEqual(seen, ["watch/providers,credits", "watch/providers"]);
  assert.equal(store.claims, 2);
  assert.deepEqual(logs.creditsFallback, [{showID: 1399}]);
});

test("timeouts, 429s, 5xx and other errors are not retried without credits", async () => {
  for (const error of [new UpstreamError("Detail provider unavailable"),
    new UpstreamError("Detail provider throttled", {throttled: true}), new Error("bad json")]) {
    const {handler, tmdb, store, logs} = fallbackHarness({tmdb: fakeTMDB({detail: () => { throw error; }})});
    const response = await call(handler, detailBody());
    assert.equal(response.code, 503, error.message);
    assert.equal(tmdb.calls.detail.length, 1, error.message);
    assert.equal(store.claims, 1, error.message);
    assert.deepEqual(store.fails, [[detailKey(1399, "en-US"), providersKey(1399)]], error.message);
    assert.deepEqual(store.releases, [], error.message);
    assert.deepEqual(logs.creditsFallback, [], error.message);
    assert.equal(store.trips, error.throttled ? 1 : 0, error.message);
  }
});

test("the retry happens once: a base detail still too large fails like any upstream error", async () => {
  const {handler, tmdb, store, logs} = fallbackHarness({tmdb: fakeTMDB({detail: () => { throw tooLarge(); }})});
  const response = await call(handler, detailBody());
  assert.equal(response.code, 503);
  assert.deepEqual(tmdb.calls.detail.map(input => input.credits), [true, false]);
  assert.equal(store.claims, 2);
  assert.deepEqual(store.fails, [[detailKey(1399, "en-US"), providersKey(1399)]]);
  assert.deepEqual(logs.creditsFallback, [{showID: 1399}]);
});

test("a limit that refuses the second claim refuses the retry: 429 without a copy, stale with one", async () => {
  const refusal = {reason: "hour", retryAfterMs: 120000};
  // Nothing cached: the refused retry is a 429, and only the first call was made.
  const refusing = fallbackHarness({tmdb: fakeTMDB({detail: input => {
    refusing.store.limited = refusal;
    return oversizeWithCredits()(input);
  }})});
  const refused = await call(refusing.handler, detailBody());
  assert.equal(refused.code, 429);
  assert.equal(refused.headers["Retry-After"], "120");
  assert.equal(refusing.tmdb.calls.detail.length, 1);
  assert.equal(refusing.store.claims, 2);
  assert.deepEqual(refusing.logs.refused, [{kind: "detail", reason: "hour"}]);

  // A cached copy past its fresh window is served stale instead.
  const clock = {now: instant};
  const cached = fallbackHarness({clock});
  await call(cached.handler, detailBody());
  clock.now = instant + limits.DETAIL_TTL + HOUR;
  const later = fallbackHarness({store: cached.store, clock, tmdb: fakeTMDB({detail: input => {
    cached.store.limited = refusal;
    return oversizeWithCredits()(input);
  }})});
  const stale = await call(later.handler, detailBody());
  assert.equal(stale.code, 200);
  assert.equal(stale.body.stale, true);
  assert.equal(later.tmdb.calls.detail.length, 1);
});

test("a retry with too little time left, or a failed release, serves the first claim's stale copy", async () => {
  const clock = {now: instant};
  const seed = fallbackHarness({clock});
  await call(seed.handler, detailBody());
  const due = instant + limits.DETAIL_TTL + HOUR;

  // The oversize download used up the time a second fetch would need.
  clock.now = due;
  const slow = fallbackHarness({store: seed.store, clock, tmdb: fakeTMDB({detail: input => {
    clock.now += timing.REQUEST_BUDGET_MS - timing.DETAIL_TIMEOUT_MS;
    return oversizeWithCredits()(input);
  }})});
  const late = await call(slow.handler, detailBody());
  assert.equal(late.code, 200);
  assert.equal(late.body.stale, true);
  assert.equal(slow.tmdb.calls.detail.length, 1);
  assert.equal(seed.store.claims, 2);

  // Our own lease would block the second claim, so a failed release ends it.
  clock.now = due + 20000;
  seed.store.release = async () => { throw new Error("release failed"); };
  const stuck = fallbackHarness({store: seed.store, clock, tmdb: fakeTMDB({detail: oversizeWithCredits()})});
  const served = await call(stuck.handler, detailBody());
  assert.equal(served.code, 200);
  assert.equal(served.body.stale, true);
  assert.equal(stuck.tmdb.calls.detail.length, 1);
  assert.deepEqual(stuck.logs.storeFailure, [{kind: "detail", operation: "release"}]);
});

test("a second claim that has to wait goes ahead once the other request's lease frees", async () => {
  const h = fallbackHarness({tmdb: fakeTMDB({detail: oversizeWithCredits()})});
  const claim = h.store.claim.bind(h.store);
  let claims = 0;
  // Another request takes the lease between our release and our next claim.
  h.store.claim = async input => (++claims === 2 || claims === 3 ? {state: "wait"} : claim(input));
  const response = await call(h.handler, detailBody());
  assert.equal(response.code, 200);
  assert.equal(response.body.stale, false);
  assert.equal(Object.hasOwn(response.body.payload, "credits"), false);
  assert.deepEqual(h.tmdb.calls.detail.map(input => input.credits), [true, false]);
  assert.equal(claims, 4);
  assert.deepEqual(h.logs.creditsFallback, [{showID: 1399}]);
});

test("a second claim that waits too long ends like the first fill: 503 without a copy, stale with one", async () => {
  const alwaysWait = store => {
    const claim = store.claim.bind(store);
    let claims = 0;
    store.claim = async input => (++claims === 1 ? claim(input) : {state: "wait"});
    return () => claims;
  };
  // Nothing cached: the request fails as the too-large first fill would have.
  const empty = fallbackHarness({tmdb: fakeTMDB({detail: oversizeWithCredits()})});
  const emptyClaims = alwaysWait(empty.store);
  const failed = await call(empty.handler, detailBody());
  assert.equal(failed.code, 503);
  assert.equal(empty.tmdb.calls.detail.length, 1);
  // The retry shares the request's wait schedule, which the first claim started.
  assert.equal(emptyClaims(), timing.WAIT_MS.length + 1);

  // A cached copy past its fresh window is served stale instead.
  const clock = {now: instant};
  const seed = fallbackHarness({clock});
  await call(seed.handler, detailBody());
  clock.now = instant + limits.DETAIL_TTL + HOUR;
  const later = fallbackHarness({store: seed.store, clock, tmdb: fakeTMDB({detail: oversizeWithCredits()})});
  alwaysWait(seed.store);
  const stale = await call(later.handler, detailBody());
  assert.equal(stale.code, 200);
  assert.equal(stale.body.stale, true);
  assert.equal(later.tmdb.calls.detail.length, 1);
});

test("a seasons request whose detail miss is too large with credits still gets its seasons", async () => {
  const {handler, tmdb, store} = fallbackHarness({tmdb: fakeTMDB({detail: oversizeWithCredits()})});
  const seasons = await call(handler, seasonsBody([1]));
  assert.equal(seasons.code, 200);
  assert.equal(seasons.body.payload["season/1"].episodes.length, 3);
  assert.deepEqual(tmdb.calls.detail.map(input => input.credits), [true, false]);
  assert.equal(tmdb.calls.seasons.length, 1);
  assert.equal(store.claims, 3);
});

// ---- Handler: cache behavior and exact TMDB call counts --------------------

test("a miss calls TMDB once, a hit and a region change make no further call", async () => {
  const {handler, tmdb, store, logs} = harness();
  const miss = await call(handler, detailBody());
  assert.equal(miss.code, 200);
  assert.equal(miss.headers["Cache-Control"], "no-store");
  assert.deepEqual(Object.keys(miss.body), ["schemaVersion", "fetchedAt", "checkedAt", "providersFetchedAt", "stale",
    "payload"]);
  assert.equal(miss.body.checkedAt, miss.body.fetchedAt);
  assert.equal(miss.body.providersFetchedAt, miss.body.fetchedAt);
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
  // Revision 3: one combined call writes the detail and the providers entries.
  assert.equal(store.entries.size, 2);
  assert.ok(store.entries.has(detailKey(1399, "en-US")));
  assert.ok(store.entries.has(providersKey(1399)));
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

test("detail freshness is 6 h, or 171 days for a finished show", async () => {
  const clock = {now: instant};
  const ended = harness({store: healthyFeed(), clock, tmdb: fakeTMDB({detail: () => finishedDetail()})});
  await call(ended.handler, detailBody());
  // Providers expire weekly on their own; only the detail call is counted here.
  clock.now = instant + 171 * DAY - 1;
  await call(ended.handler, seasonsBody([1]));
  assert.equal(ended.tmdb.calls.detail.length, 1);
  clock.now = instant + 171 * DAY;
  await call(ended.handler, seasonsBody([1]));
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
  clock.now = instant + limits.PURGE_AFTER + 1;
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
  assert.equal(seen[0].url.searchParams.get("append_to_response"), "watch/providers,credits");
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

test("the peer bucket comes from the last X-Forwarded-For entry, hashed into 4,096 buckets", async () => {
  const {createHash} = require("node:crypto");
  const store = memoryStore();
  const buckets = [];
  const claim = store.claim.bind(store);
  store.claim = async input => { buckets.push(input.peerBucket); return claim(input); };
  const handler = createShowDetailHandler({guard: allowAll, store, tmdb: fakeTMDB(), now: () => instant, sleep: async () => {}});
  const expected = network => createHash("sha256").update(network).digest("hex").slice(0, 3);
  const forwarded = (value, socket = {remoteAddress: "169.254.1.1"}) =>
    ({headers: {"content-type": "application/json", "x-forwarded-for": value}, socket});
  // Entries a caller adds in front of Google's own are ignored.
  await call(handler, detailBody({showID: 1}), forwarded("1.2.3.4, 198.51.100.20"));
  await call(handler, detailBody({showID: 2}), forwarded("5.6.7.8,198.51.100.20"));
  // IPv6 callers share their /64.
  await call(handler, detailBody({showID: 3}), forwarded("2001:db8:1:2::1"));
  await call(handler, detailBody({showID: 4}), forwarded("2001:db8:1:2:ffff::9"));
  // No usable entry falls back to the socket, then to one shared bucket.
  await call(handler, detailBody({showID: 5}));
  await call(handler, detailBody({showID: 6}), forwarded("198.51.100.20, not-an-ip"));
  await call(handler, detailBody({showID: 7}), {socket: {remoteAddress: "not-an-ip"}});
  await call(handler, detailBody({showID: 8}), {socket: undefined});
  assert.deepEqual(buckets, [expected("198.51.100.20"), expected("198.51.100.20"), expected("2001:db8:1:2::/64"),
    expected("2001:db8:1:2::/64"), expected("203.0.113.7"), expected("169.254.1.1"), expected("unknown-peer"),
    expected("unknown-peer")]);
  for (const bucket of buckets) assert.match(bucket, /^[0-9a-f]{3}$/);
});

test("an IPv6 caller's claim carries its /48 as well as its /64, and an IPv4 caller's has no /48", async () => {
  const {createHash} = require("node:crypto");
  const expected = network => createHash("sha256").update(network).digest("hex").slice(0, 3);
  const store = memoryStore();
  const wide = [];
  const claim = store.claim.bind(store);
  store.claim = async input => { wide.push([input.peerBucket, input.wideBucket]); return claim(input); };
  const handler = createShowDetailHandler({guard: allowAll, store, tmdb: fakeTMDB(), now: () => instant, sleep: async () => {}});
  const addresses = ["2001:db8:1:2::1", "2001:db8:1:3::1", "2001:db8:9:2::1", "198.51.100.20", "::ffff:198.51.100.20"];
  for (const [i, address] of addresses.entries()) {
    await call(handler, detailBody({showID: i + 1}),
      {headers: {"content-type": "application/json", "x-forwarded-for": address}, socket: {remoteAddress: "169.254.1.1"}});
  }
  await call(handler, detailBody({showID: 9}), {socket: undefined});
  assert.deepEqual(wide, [
    [expected("2001:db8:1:2::/64"), expected("2001:db8:1::/48")],
    [expected("2001:db8:1:3::/64"), expected("2001:db8:1::/48")],
    [expected("2001:db8:9:2::/64"), expected("2001:db8:9::/48")],
    [expected("198.51.100.20"), null], [expected("198.51.100.20"), null], [expected("unknown-peer"), null]]);
});

test("a refused detail miss serves a stale copy inside its stale window, else 429", async () => {
  const clock = {now: instant};
  const {handler, store, tmdb, logs} = harness({clock});
  await call(handler, detailBody());
  store.limited = {reason: "day", retryAfterMs: 5000};
  clock.now = instant + 6 * HOUR + 1;
  const stale = await call(handler, detailBody());
  assert.equal(stale.code, 200);
  assert.equal(stale.body.stale, true);
  assert.equal(stale.body.fetchedAt, new Date(instant).toISOString());
  assert.equal(stale.body.payload.id, 1399);
  assert.deepEqual(logs.refused, [{kind: "detail", reason: "day"}]);
  assert.deepEqual(logs.info.at(-1), {kind: "detail", cache: "stale", status: 200});
  assert.equal(tmdb.calls.detail.length, 1);
  // Past purge, the refusal is a 429 again.
  clock.now = instant + limits.PURGE_AFTER + 1;
  const refused = await call(handler, detailBody());
  assert.equal(refused.code, 429);
  assert.equal(refused.headers["Retry-After"], "5");
  // A show never cached has nothing to serve.
  clock.now = instant + 6 * HOUR + 1;
  assert.equal((await call(handler, detailBody({showID: 1400}))).code, 429);
  assert.equal(tmdb.calls.detail.length, 1);
});

test("a refused providers refresh keeps the fresh detail's checkedAt", async () => {
  const clock = {now: instant};
  const {handler, store, tmdb} = harness({store: healthyFeed(), clock, tmdb: fakeTMDB({detail: () => finishedDetail()})});
  await call(handler, detailBody());
  // Day 8: the finished detail is fresh and vouched; only providers (7 days) are due.
  clock.now = instant + 8 * DAY;
  store.limited = {reason: "peerHour", retryAfterMs: 60000};
  const refused = await call(handler, detailBody());
  assert.equal(refused.code, 200);
  assert.equal(refused.body.stale, true);
  assert.equal(refused.body.checkedAt, new Date(instant + 8 * DAY).toISOString());
  assert.equal(refused.body.providersFetchedAt, new Date(instant).toISOString());
  assert.equal(tmdb.calls.providers.length, 0);
});

test("a refused detail miss is a 429 when any requested key has nothing servable", async () => {
  const clock = {now: instant};
  const {handler, store} = harness({clock});
  await call(handler, detailBody());
  store.entries.delete(providersKey(1399));
  store.limited = {reason: "hour", retryAfterMs: 1000};
  clock.now = instant + 6 * HOUR + 1;
  assert.equal((await call(handler, detailBody())).code, 429);
});

test("a refused detail phase ends a seasons request with one 429, claiming no season", async () => {
  const clock = {now: instant};
  const {handler, store, tmdb, logs} = harness({clock});
  await call(handler, seasonsBody([1]));
  store.limited = {reason: "burst", retryAfterMs: 400};
  clock.now = instant + 6 * HOUR + 1;
  const response = await call(handler, seasonsBody([1]));
  assert.equal(response.code, 429);
  assert.equal(response.headers["Retry-After"], "1");
  assert.deepEqual(logs.refused, [{kind: "seasons", reason: "burst"}]);
  assert.deepEqual(logs.info.at(-1), {kind: "seasons", cache: "none", status: 429});
  assert.equal(tmdb.calls.seasons.length, 1);
});

test("a season missing from a stale listing is unavailable, not missing", async () => {
  let fail = false;
  const clock = {now: instant};
  const tmdb = fakeTMDB({detail: () => { if (fail) throw new UpstreamError("Detail provider unavailable"); return rawDetail(); }});
  const {handler} = harness({clock, tmdb});
  await call(handler, detailBody());
  fail = true;
  clock.now = instant + 6 * HOUR + 1;
  const response = await call(handler, seasonsBody([99]));
  assert.equal(response.code, 503);
  assert.deepEqual(response.body, {error: "Show detail temporarily unavailable"});
});

test("a refused seasons miss serves stale seasons only when every season has a copy", async () => {
  const clock = {now: instant};
  const tmdb = fakeTMDB({detail: () => endedUnknownNext()});
  const {handler, store, logs} = harness({clock, tmdb});
  await call(handler, seasonsBody([1, 2]));
  // Keep the detail fresh so only the seasons phase is refused.
  clock.now = instant + 25 * HOUR;
  await call(handler, detailBody());
  const seasonsBefore = tmdb.calls.seasons.length;
  store.limited = {reason: "hour", retryAfterMs: 1000};
  const stale = await call(handler, seasonsBody([1, 2]));
  assert.equal(stale.code, 200);
  assert.equal(stale.body.stale, true);
  assert.deepEqual(Object.keys(stale.body.payload), ["season/1", "season/2"]);
  assert.equal(stale.body.checkedAt, new Date(instant).toISOString());
  assert.deepEqual(logs.info.at(-1), {kind: "seasons", cache: "stale", status: 200});
  assert.equal((await call(handler, seasonsBody([1, 3]))).code, 429);
  assert.deepEqual(logs.info.at(-1), {kind: "seasons", cache: "none", status: 429});
  assert.deepEqual(logs.refused, [{kind: "seasons", reason: "hour"}, {kind: "seasons", reason: "hour"}]);
  assert.equal(tmdb.calls.seasons.length, seasonsBefore);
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
  // Ended with next_episode_to_air omitted is ongoing in revision 3, so the
  // airing rule applies; a finished show's seasons are covered below.
  for (const airDate of [null, "2027-01-01"]) {
    const clock = {now: instant};
    const tmdb = fakeTMDB({
      detail: () => endedUnknownNext(),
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
    // The ongoing detail expires at 6 h too; the listing is unchanged, so the
    // season refetch comes from the airing rule.
    assert.equal(tmdb.calls.detail.length, 2, "the detail expires at 6 h");
  }
});

test("a fully aired season of an ongoing show stays fresh until exactly 24 h", async () => {
  const clock = {now: instant};
  // The season cache outlives the 6 h detail; keep the detail's listing stable.
  const {handler, tmdb} = harness({clock, tmdb: fakeTMDB({detail: () => endedUnknownNext()})});
  await call(handler, seasonsBody([1]));
  clock.now = instant + 24 * HOUR - 1;
  await call(handler, seasonsBody([1]));
  assert.equal(tmdb.calls.seasons.length, 1);
  clock.now = instant + 24 * HOUR;
  await call(handler, seasonsBody([1]));
  assert.equal(tmdb.calls.seasons.length, 2);
});

test("a finished show's seasons stay fresh until exactly 171 days, even with undated episodes", async () => {
  const clock = {now: instant};
  const tmdb = fakeTMDB({detail: () => finishedDetail(),
    seasons: ({seasonNumbers}) => ({id: 1399, ...Object.fromEntries(seasonNumbers.map(n =>
      ["season/" + n, rawSeason(n, 1399, 3, null)]))})});
  const {handler} = harness({store: healthyFeed(), clock, tmdb});
  await call(handler, seasonsBody([1]));
  clock.now = instant + 171 * DAY - 1;
  await call(handler, seasonsBody([1]));
  assert.equal(tmdb.calls.seasons.length, 1);
  clock.now = instant + 171 * DAY;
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
    // An ongoing show, so its seasons expire at 24 h.
    detail: () => endedUnknownNext(),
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
  const {handler, tmdb, logs} = harness({store});
  assert.equal((await call(handler, detailBody())).code, 200);
  const response = await call(handler, seasonsBody([1, 2]));
  assert.equal(response.code, 503);
  assert.deepEqual(response.body, {error: "Show detail temporarily unavailable"});
  assert.equal(tmdb.calls.seasons.length, 0);
  assert.deepEqual(logs.storeFailure, [{kind: "seasons", operation: "claim", code: "unknown"}]);
});

test("a failed claim is logged once with a fixed code, and the answer stays the same", async () => {
  const coded = (code, message) => Object.assign(new Error(message), {code});
  const secret = "catalogDetailCache/1399";
  for (const [error, code] of [
    [coded(3, "3 INVALID_ARGUMENT: The referenced transaction has expired or is no longer valid."), "transactionEnded"],
    [coded(3, "3 INVALID_ARGUMENT: Invalid transaction."), "transactionEnded"],
    [coded(3, "3 INVALID_ARGUMENT: Transaction is invalid or closed."), "transactionEnded"],
    [coded(3, `3 INVALID_ARGUMENT: bad field in ${secret}`), "invalidArgument"],
    [coded(10, `10 ABORTED: contention on ${secret}`), "aborted"],
    [coded(14, "14 UNAVAILABLE"), "unavailable"],
    [coded(9, "9 FAILED_PRECONDITION"), "failedPrecondition"],
    // Anything not on the list, whatever it looks like.
    [coded(99, secret), "unknown"],
    [coded(secret, "The transaction has expired"), "unknown"],
    [new Error(secret), "unknown"],
    [undefined, "unknown"],
  ]) {
    for (const [kind, body] of [["detail", detailBody()], ["seasons", seasonsBody([1])]]) {
      const store = memoryStore();
      store.claim = async () => { throw error; };
      const {handler, tmdb, logs} = harness({store});
      const response = await call(handler, body);
      assert.equal(response.code, 503);
      assert.deepEqual(response.body, {error: "Show detail temporarily unavailable"});
      assert.deepEqual(response.headers, {"Cache-Control": "no-store"});
      assert.equal(tmdb.calls.detail.length + tmdb.calls.seasons.length, 0);
      assert.deepEqual(logs.storeFailure, [{kind, operation: "claim", code}]);
      assert.deepEqual(logs.info, [{kind, cache: "none", status: 503}]);
    }
  }
});

test("a refused seasons miss returns 429 with Retry-After and spends no TMDB call", async () => {
  const store = seasonGate(memoryStore(), () => ({state: "limited", reason: "peerHour", retryAfterMs: 20 * 60000}));
  const {handler, tmdb, logs} = harness({store});
  const response = await call(handler, seasonsBody([1]));
  assert.equal(response.code, 429);
  assert.equal(response.headers["Retry-After"], "1200");
  assert.deepEqual(response.body, {error: "Show detail limit reached"});
  assert.deepEqual(logs.refused, [{kind: "seasons", reason: "peerHour"}]);
  assert.equal(tmdb.calls.seasons.length, 0);
  assert.equal(tmdb.calls.detail.length, 1);
});

test("every refusal reason maps to 429 and rounds Retry-After up to at least one second", async () => {
  for (const [reason, retryAfterMs, header] of [["peer", 1, "1"], ["burst", 999, "1"], ["hour", 1000, "1"],
    ["day", 86_400_000, "86400"], ["breaker", 600_000, "600"], ["peerHour", 1001, "2"], ["wideHour", 1000, "1"],
    ["install", 1000, "1"], ["newInstallHour", 1000, "1"], ["newInstallDay", 1000, "1"],
    ["unverifiedHour", 1000, "1"], ["unverifiedDay", 1000, "1"]]) {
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
  assert.equal(endpoint.maxInstances, 2);
  assert.equal(endpoint.concurrency, 8);
  assert.equal(endpoint.timeoutSeconds, 20);
  assert.deepEqual(endpoint.secretEnvironmentVariables.map(s => s.key), ["TMDB_API_KEY"]);
});

test("the exported limits match the approved spec values", () => {
  assert.deepEqual(limits, {MAX_BODY_BYTES: 1024, DETAIL_UPSTREAM_BYTES: 512 * 1024, SEASONS_UPSTREAM_BYTES: 2 * 1024 * 1024,
    RECOMMENDATIONS_UPSTREAM_BYTES: 256 * 1024,
    MAX_DOCUMENT_BYTES: 900 * 1024, STALE_GRACE: 7 * 24 * HOUR, PURGE_AFTER: 7 * 24 * HOUR, DETAIL_TTL: 6 * HOUR,
    SEASON_TTL: 24 * HOUR, AIRING_SEASON_TTL: 6 * HOUR, PROVIDERS_TTL: 6 * HOUR, FINISHED_TTL: 171 * 24 * HOUR,
    FINISHED_PURGE: 178 * 24 * HOUR, FINISHED_PROVIDERS_TTL: 7 * 24 * HOUR, NOT_FOUND_TTL: HOUR,
    RECOMMENDATIONS_TTL: 7 * 24 * HOUR, NO_RECOMMENDATIONS_TTL: 24 * HOUR});
});

test("the store's lease, breaker and purge windows match the approved spec values", () => {
  const store = require("../show-detail-store");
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
  // Two instances on one store: on one instance the second request would
  // share the first's in-flight answer instead of reaching the store.
  const other = createShowDetailHandler({guard: allowAll, store, tmdb, now: () => instant, sleep: async () => {
    if (sleeps++ === 0) { gate.resolve(); await first; }
  }, log: {storeFailure: e => logs.storeFailure.push(e)}});
  first = call(handler, detailBody());
  await started.promise;
  const second = await call(other, detailBody(), {socket: {remoteAddress: "198.51.100.9"}});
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

// ---- Revision 3: refresh by show status -----------------------------------

test("finished means Ended or Canceled with next_episode_to_air explicitly null", () => {
  const omitted = rawDetail(1399, {status: "Ended"});
  delete omitted.next_episode_to_air;
  const cases = [
    [{status: "Ended", next_episode_to_air: null}, true],
    [{status: "Canceled", next_episode_to_air: null}, true],
    [omitted, false],
    [{status: "Ended", next_episode_to_air: {air_date: "2027-01-01", season_number: 6, episode_number: 1}}, false],
    [{status: "Returning Series", next_episode_to_air: null}, false],
    [{status: "In Production", next_episode_to_air: null}, false],
    [{status: null, next_episode_to_air: null}, false],
  ];
  for (const [detail, finished] of cases) assert.equal(isFinished(detail), finished, JSON.stringify(detail));
  // The projection keeps the distinction, so a cached show is classified the same way.
  assert.equal(isFinished(projectDetail(omitted, 1399)), false);
  assert.equal(isFinished(projectDetail(finishedDetail(1399, {status: "Canceled"}), 1399)), true);
});

test("a finished detail is fresh until 171 days and purges at 178; providers are fresh 7 days and purge at 14", async () => {
  const {handler, store, tmdb, clock} = harness({tmdb: fakeTMDB({detail: () => finishedDetail()})});
  await call(handler, detailBody());
  const detail = store.entries.get(detailKey(1399, "en-US"));
  const providers = store.entries.get(providersKey(1399));
  assert.equal(detail.finished, true);
  assert.equal(detail.expiresAt, instant + 171 * DAY);
  assert.equal(detail.purgeAt, instant + 178 * DAY);
  assert.equal(providers.expiresAt, instant + 7 * DAY);
  assert.equal(providers.purgeAt, instant + 14 * DAY);
  // Ongoing detail keeps the 7-day purge; ongoing providers purge 7 days past their 6 h.
  const ongoing = harness();
  await call(ongoing.handler, detailBody());
  assert.equal(ongoing.store.entries.get(detailKey(1399, "en-US")).purgeAt, instant + 7 * DAY);
  assert.equal(ongoing.store.entries.get(providersKey(1399)).expiresAt, instant + 6 * HOUR);
  assert.equal(ongoing.store.entries.get(providersKey(1399)).purgeAt, instant + 6 * HOUR + 7 * DAY);
  clock.now = instant + 7 * DAY - 1;
  await call(handler, detailBody());
  assert.equal(tmdb.calls.detail.length + tmdb.calls.providers.length, 1);
});

test("a finished entry is served stale up to 7 days past freshness and never past purgeAt", async () => {
  let fail = false;
  const clock = {now: instant};
  const failing = () => { if (fail) throw new UpstreamError("Detail provider unavailable"); };
  const tmdb = fakeTMDB({detail: () => { failing(); return finishedDetail(); },
    seasons: ({seasonNumbers}) => { failing(); return rawSeasons(seasonNumbers); }});
  const {handler} = harness({clock, tmdb});
  assert.equal((await call(handler, seasonsBody([1]))).code, 200);
  fail = true;
  clock.now = instant + 171 * DAY;
  const early = await call(handler, seasonsBody([1]));
  assert.equal(early.code, 200);
  assert.equal(early.body.stale, true);
  clock.now = instant + 178 * DAY;
  assert.equal((await call(handler, seasonsBody([1]))).body.stale, true);
  clock.now = instant + 178 * DAY + 1;
  assert.equal((await call(handler, seasonsBody([1]))).code, 503);
});

test("a finished show's providers are served stale for 7 days past their fresh window, then 503", async () => {
  // Providers for a finished show: fresh 7 days, purged at 14 days.
  let fail = false;
  const clock = {now: instant};
  const tmdb = fakeTMDB({detail: () => finishedDetail(),
    providers: () => { if (fail) throw new UpstreamError("Detail provider unavailable"); return rawProviders(); }});
  const {handler} = harness({store: healthyFeed(), clock, tmdb});
  await call(handler, detailBody());
  fail = true;
  clock.now = instant + 7 * DAY + 1;
  const pastFresh = await call(handler, detailBody());
  assert.equal(pastFresh.code, 200);
  assert.equal(pastFresh.body.stale, true);
  assert.equal(pastFresh.body.providersFetchedAt, new Date(instant).toISOString());
  clock.now = instant + 14 * DAY;
  const atPurge = await call(handler, detailBody());
  assert.equal(atPurge.code, 200);
  assert.equal(atPurge.body.stale, true);
  clock.now = instant + 14 * DAY + 1;
  assert.equal((await call(handler, detailBody())).code, 503);
});

test("a finished show with providers due makes one /watch/providers call and no detail call", async () => {
  const clock = {now: instant};
  const tmdb = fakeTMDB({detail: () => finishedDetail(),
    providers: () => ({id: 1399, results: {US: {flatrate: [{provider_id: 15, provider_name: "Hulu"}]}}})});
  const {handler, store, logs} = harness({clock, tmdb});
  await call(handler, detailBody());
  assert.equal(tmdb.calls.detail.length, 1);
  clock.now = instant + 7 * DAY;
  const response = await call(handler, detailBody());
  assert.equal(response.code, 200);
  assert.equal(tmdb.calls.detail.length, 1);
  assert.equal(tmdb.calls.providers.length, 1);
  assert.equal(tmdb.calls.providers[0].showID, 1399);
  assert.equal(response.body.fetchedAt, new Date(instant).toISOString());
  assert.equal(response.body.providersFetchedAt, new Date(instant + 7 * DAY).toISOString());
  assert.deepEqual(response.body.payload["watch/providers"].results.US.flatrate,
    [{provider_id: 15, provider_name: "Hulu", logo_path: null}]);
  // One miss unit, owning only the providers entry.
  assert.deepEqual(store.owned.at(-1), [providersKey(1399)]);
  assert.equal(logs.info.at(-1).cache, "miss");
  assert.equal(store.entries.get(providersKey(1399)).expiresAt, instant + 14 * DAY);
});

test("an ongoing detail miss makes one combined call and writes both entries", async () => {
  const {handler, store, tmdb} = harness();
  await call(handler, detailBody());
  assert.equal(tmdb.calls.detail.length, 1);
  assert.equal(tmdb.calls.providers.length, 0);
  assert.deepEqual(store.owned[0], [detailKey(1399, "en-US"), providersKey(1399)]);
  assert.deepEqual(store.finishes[0], [detailKey(1399, "en-US"), providersKey(1399)]);
  assert.equal(store.entries.get(detailKey(1399, "en-US")).payload["watch/providers"], undefined);
  assert.deepEqual(Object.keys(store.entries.get(providersKey(1399)).payload.results), ["US", "GB"]);
});

test("a finished detail miss also refreshes providers that are still fresh", async () => {
  const clock = {now: instant};
  const {handler, store, tmdb} = harness({clock, tmdb: fakeTMDB({detail: () => finishedDetail()})});
  await call(handler, detailBody());
  store.index.set(1399, {showID: 1399, changedAt: instant + DAY});
  clock.now = instant + 2 * DAY;
  await call(handler, detailBody());
  assert.equal(tmdb.calls.detail.length, 2);
  assert.equal(tmdb.calls.providers.length, 0);
  assert.equal(store.entries.get(providersKey(1399)).fetchedAt, instant + 2 * DAY);
});

test("a seasons request's detail miss writes the providers entry, so the next detail request makes no call", async () => {
  const {handler, tmdb} = harness();
  await call(handler, seasonsBody([1]));
  assert.equal(tmdb.calls.detail.length, 1);
  const detail = await call(handler, detailBody());
  assert.equal(detail.code, 200);
  assert.equal(tmdb.calls.detail.length + tmdb.calls.providers.length, 1);
});

test("a seasons request never fetches providers on their own", async () => {
  const clock = {now: instant};
  const {handler, tmdb} = harness({store: healthyFeed(), clock, tmdb: fakeTMDB({detail: () => finishedDetail()})});
  await call(handler, seasonsBody([1]));
  clock.now = instant + 30 * DAY;
  await call(handler, seasonsBody([1]));
  assert.equal(tmdb.calls.providers.length, 0);
  assert.equal(tmdb.calls.detail.length, 1);
});

test("a providers-only response for another show is an upstream error and is not cached", async () => {
  const clock = {now: instant};
  const tmdb = fakeTMDB({detail: () => finishedDetail(), providers: () => rawProviders(1400)});
  const {handler, store} = harness({store: healthyFeed(), clock, tmdb});
  await call(handler, detailBody());
  // An upstream error: the old providers are served stale and nothing is written.
  clock.now = instant + 7 * DAY + 1;
  const stale = await call(handler, detailBody());
  assert.equal(stale.code, 200);
  assert.equal(stale.body.stale, true);
  assert.equal(store.entries.get(providersKey(1399)).fetchedAt, instant);
  assert.deepEqual(store.fails.at(-1), [providersKey(1399)]);
  // Past the providers' purgeAt there is nothing to serve.
  clock.now = instant + 14 * DAY + 1;
  assert.equal((await call(handler, detailBody())).code, 503);
  assert.equal(store.entries.get(providersKey(1399)).fetchedAt, instant);
});

test("changedAt more than 6 h before a finished entry's fetchedAt is a hit; within or after, a miss", async () => {
  const clock = {now: instant};
  const {handler, store, tmdb} = harness({clock, tmdb: fakeTMDB({detail: () => finishedDetail()})});
  await call(handler, seasonsBody([1, 2]));
  clock.now = instant + DAY;
  // Exactly 6 h (21 600 000 ms) before the fetch: outside the margin.
  store.index.get(1399).changedAt = instant - 21600000;
  await call(handler, seasonsBody([1, 2]));
  assert.equal(tmdb.calls.detail.length, 1);
  assert.equal(tmdb.calls.seasons.length, 1);
  // One millisecond later it is inside the margin, which has passed by now: a miss.
  store.index.get(1399).changedAt = instant - 21600000 + 1;
  await call(handler, seasonsBody([1, 2]));
  assert.equal(tmdb.calls.detail.length, 2);
  assert.equal(tmdb.calls.seasons.length, 2);
  // The refetched entries post-date the change and are hits again.
  await call(handler, seasonsBody([1, 2]));
  assert.equal(tmdb.calls.seasons.length, 2);
});

test("caching a finished show maintains its change index; an ongoing show gets none", async () => {
  const {handler, store} = harness({tmdb: fakeTMDB({detail: () => finishedDetail()})});
  await call(handler, detailBody());
  assert.deepEqual(store.index.get(1399), {showID: 1399, seasons: [], languages: ["en-US"], purgeAt: instant + 178 * DAY});
  await call(handler, seasonsBody([2, 1]));
  await call(handler, seasonsBody([3], {language: "fr-FR"}));
  const entry = store.index.get(1399);
  assert.deepEqual(entry.seasons, [1, 2, 3]);
  assert.deepEqual(entry.languages, ["en-US", "fr-FR"]);
  const ongoing = harness();
  await call(ongoing.handler, detailBody());
  await call(ongoing.handler, seasonsBody([1]));
  assert.equal(ongoing.store.index.size, 0);
});

test("checkedAt equals fetchedAt without coverage, and advances to the feed's coverage when it vouches", async () => {
  const clock = {now: instant};
  const store = memoryStore();
  const {handler} = harness({store, clock, tmdb: fakeTMDB({detail: () => finishedDetail()})});
  await call(handler, detailBody());
  clock.now = instant + 3 * DAY;
  const plain = await call(handler, detailBody());
  assert.equal(plain.body.checkedAt, plain.body.fetchedAt);
  store.coverage = {from: instant - DAY, through: instant + 2 * DAY};
  const vouched = await call(handler, detailBody());
  assert.equal(vouched.body.fetchedAt, new Date(instant).toISOString());
  assert.equal(vouched.body.checkedAt, new Date(instant + 2 * DAY).toISOString());
  // Never later than the response time.
  store.coverage = {from: instant - DAY, through: instant + 10 * DAY};
  assert.equal((await call(handler, detailBody())).body.checkedAt, new Date(instant + 3 * DAY).toISOString());
  // Coverage that starts after the fetch can't vouch for it.
  store.coverage = {from: instant + 1, through: instant + 2 * DAY};
  assert.equal((await call(handler, detailBody())).body.checkedAt, plain.body.fetchedAt);
});

test("checkedAt isn't raised for an ongoing show, a stale response or a show missing from the index", async () => {
  const coverage = {from: instant - DAY, through: instant + 2 * DAY};
  const ongoing = harness({store: memoryStore({coverage}), clock: {now: instant}});
  await call(ongoing.handler, detailBody());
  ongoing.clock.now = instant + HOUR;
  const body = (await call(ongoing.handler, detailBody())).body;
  assert.equal(body.checkedAt, body.fetchedAt);
  // Coverage is read before every claim (ordering invariant), but never vouches for an ongoing show.
  assert.equal(ongoing.store.coverageReads, 2);

  const missing = harness({store: memoryStore({coverage}), clock: {now: instant},
    tmdb: fakeTMDB({detail: () => finishedDetail()})});
  await call(missing.handler, detailBody());
  missing.store.index.clear();
  missing.clock.now = instant + 3 * DAY;
  const unindexed = (await call(missing.handler, detailBody())).body;
  assert.equal(unindexed.checkedAt, unindexed.fetchedAt);

  let fail = false;
  const tmdb = fakeTMDB({detail: () => finishedDetail(),
    seasons: ({seasonNumbers}) => { if (fail) throw new UpstreamError("x"); return rawSeasons(seasonNumbers); }});
  const stale = harness({store: memoryStore({coverage: {from: instant - DAY, through: instant + 200 * DAY}}),
    clock: {now: instant}, tmdb});
  await call(stale.handler, seasonsBody([1]));
  fail = true;
  stale.clock.now = instant + 172 * DAY;
  const served = (await call(stale.handler, seasonsBody([1]))).body;
  assert.equal(served.stale, true);
  assert.equal(served.checkedAt, served.fetchedAt);
});

test("a seasons response uses the oldest season's fetchedAt and checkedAt", async () => {
  const clock = {now: instant};
  const store = memoryStore();
  const {handler} = harness({store, clock, tmdb: fakeTMDB({detail: () => finishedDetail()})});
  await call(handler, seasonsBody([1]));
  clock.now = instant + 2 * DAY;
  await call(handler, seasonsBody([2]));
  clock.now = instant + 5 * DAY;
  // Coverage vouches through day 3: season 1 (day 0) to day 3; season 2 (day 2) to day 3.
  store.coverage = {from: instant - DAY, through: instant + 3 * DAY};
  const both = (await call(handler, seasonsBody([1, 2]))).body;
  assert.equal(both.fetchedAt, new Date(instant).toISOString());
  assert.equal(both.checkedAt, new Date(instant + 3 * DAY).toISOString());
  // Coverage starting after season 1's fetch leaves the batch at season 1's fetchedAt.
  store.coverage = {from: instant + DAY, through: instant + 4 * DAY};
  assert.equal((await call(handler, seasonsBody([1, 2]))).body.checkedAt, new Date(instant).toISOString());
});

test("a failed coverage read is logged and leaves checkedAt at fetchedAt", async () => {
  const store = memoryStore();
  store.readCoverage = async () => { throw new Error("read failed"); };
  const {handler, logs, clock} = harness({store, tmdb: fakeTMDB({detail: () => finishedDetail()})});
  await call(handler, detailBody());
  clock.now = instant + DAY;
  const response = await call(handler, detailBody());
  assert.equal(response.code, 200);
  assert.equal(response.body.checkedAt, response.body.fetchedAt);
  assert.deepEqual(logs.storeFailure, [{kind: "detail", operation: "coverage"}, {kind: "detail", operation: "coverage"}]);
});

test("checkedAtFor applies every condition", () => {
  const entry = {finished: true, fetchedAt: 1000};
  const coverage = {from: 1000, through: 5000};
  assert.equal(checkedAtFor(entry, {}, coverage, 9000), 5000);
  assert.equal(checkedAtFor(entry, {}, coverage, 3000), 3000);
  assert.equal(checkedAtFor({...entry, finished: false}, {}, coverage, 9000), 1000);
  assert.equal(checkedAtFor(entry, undefined, coverage, 9000), 1000);
  assert.equal(checkedAtFor(entry, {}, null, 9000), 1000);
  assert.equal(checkedAtFor(entry, {changedAt: 1001}, coverage, 9000), 1000);
  assert.equal(checkedAtFor(entry, {changedAt: 1000}, coverage, 9000), 1000);
  assert.equal(checkedAtFor(entry, {changedAt: 1000 - 21600000 + 1}, coverage, 9000), 1000);
  assert.equal(checkedAtFor(entry, {changedAt: 1000 - 21600000}, coverage, 9000), 5000);
  assert.equal(checkedAtFor(entry, {}, {from: 1001, through: 5000}, 9000), 1000);
  assert.equal(checkedAtFor(entry, {}, {from: 0, through: 1000}, 9000), 1000);
  assert.equal(checkedAtFor(entry, {}, coverage, 500), 1000);
});

test("version 1 entries from phase 1 are misses", async () => {
  const {handler, store, tmdb} = harness();
  store.entries.set(detailKey(1399, "en-US"), {v: 1, payload: projectDetail(rawDetail(), 1399), nextEpisodePresent: true,
    fetchedAt: instant, expiresAt: instant + DAY});
  await call(handler, detailBody());
  assert.equal(tmdb.calls.detail.length, 1);
});

test("the providers transport calls /tv/{id}/watch/providers with the same safeguards", async () => {
  const seen = [];
  const transport = createTMDBDetail({apiKey: KEY, fetchImpl: async (url, options) => {
    seen.push({url: new URL(url), options});
    return new Response(JSON.stringify({id: 1399, results: {}}), {status: 200});
  }});
  assert.deepEqual(await transport.providers({showID: 1399}), {id: 1399, results: {}});
  assert.equal(seen[0].url.origin + seen[0].url.pathname, "https://api.themoviedb.org/3/tv/1399/watch/providers");
  assert.equal(seen[0].url.searchParams.get("append_to_response"), null);
  assert.equal(seen[0].options.redirect, "error");
  const using = response => createTMDBDetail({apiKey: KEY, fetchImpl: async () => response});
  await assert.rejects(using(new Response("{}", {status: 404})).providers({showID: 1}), error => error.notFound === true);
  await assert.rejects(using(new Response("{}", {status: 429})).providers({showID: 1}), error => error.throttled === true);
  await assert.rejects(using(streamResponse(200, limits.DETAIL_UPSTREAM_BYTES + 1)).providers({showID: 1}), /too large/);
  const leaky = createTMDBDetail({apiKey: KEY, fetchImpl: async url => { throw new Error("failed " + url); }});
  const error = await leaky.providers({showID: 1}).catch(e => e);
  assert.equal(error.message.includes(KEY), false);
  assert.equal(error.cause, undefined);
  await assert.rejects(transport.providers({showID: 0}), /Detail provider unavailable/);
});

test("stale also stops 7 days past the fresh window when purgeAt runs later", async () => {
  // With the approved constants purgeAt never runs later than freshness + 7
  // days, so this pins the grace bound on its own with a later purgeAt.
  let fail = false;
  const clock = {now: instant};
  const tmdb = fakeTMDB({detail: () => { if (fail) throw new UpstreamError("x"); return rawDetail(); }});
  const {handler, store} = harness({clock, tmdb});
  await call(handler, detailBody());
  for (const key of [detailKey(1399, "en-US"), providersKey(1399)]) store.entries.get(key).purgeAt = instant + 30 * DAY;
  fail = true;
  clock.now = instant + 6 * HOUR + 7 * DAY;
  assert.equal((await call(handler, detailBody())).body.stale, true);
  clock.now = instant + 6 * HOUR + 7 * DAY + 1;
  assert.equal((await call(handler, detailBody())).code, 503);
});

// ---- Revision 3 hardening ------------------------------------
// Literal day counts on purpose: these pin the approved numbers, not the
// exported constants.

test("finished-status edges: only Ended or Canceled with an explicit null next episode", () => {
  const omitted = rawDetail(1399, {status: "Canceled"});
  delete omitted.next_episode_to_air;
  const cases = [
    // TMDB's two finished statuses.
    [{status: "Ended", next_episode_to_air: null}, true],
    [{status: "Canceled", next_episode_to_air: null}, true],
    // Canceled with the next episode omitted (unknown) or scheduled is ongoing.
    [omitted, false],
    [{status: "Canceled", next_episode_to_air: {air_date: "2027-02-01", season_number: 2, episode_number: 1}}, false],
    // Unknown, upcoming or malformed statuses are ongoing even with nothing scheduled.
    [{status: "Pilot", next_episode_to_air: null}, false],
    [{status: "Planned", next_episode_to_air: null}, false],
    [{status: "Ended Soon", next_episode_to_air: null}, false],
    [{status: "", next_episode_to_air: null}, false],
    [{status: 42, next_episode_to_air: null}, false],
    [{next_episode_to_air: null}, false],
    // A key that is present but undefined is not an explicit null.
    [{status: "Ended", next_episode_to_air: undefined}, false],
    [{status: "Ended", next_episode_to_air: {}}, false],
  ];
  for (const [detail, finished] of cases) assert.equal(isFinished(detail), finished, JSON.stringify(detail));
  assert.equal(isFinished(null), false);
  assert.equal(isFinished(undefined), false);
});

test("a Canceled show with nothing scheduled is cached 171 days; with the next episode omitted, 6 h", async () => {
  const canceled = harness({tmdb: fakeTMDB({detail: () => finishedDetail(1399, {status: "Canceled"})})});
  await call(canceled.handler, detailBody());
  const entry = canceled.store.entries.get(detailKey(1399, "en-US"));
  assert.equal(entry.finished, true);
  assert.equal(entry.expiresAt - entry.fetchedAt, 171 * 24 * 3600000);
  assert.equal(entry.purgeAt - entry.fetchedAt, 178 * 24 * 3600000);

  const unknown = harness({tmdb: fakeTMDB({detail: () => {
    const raw = rawDetail(1399, {status: "Canceled"});
    delete raw.next_episode_to_air;
    return raw;
  }})});
  await call(unknown.handler, detailBody());
  const ongoing = unknown.store.entries.get(detailKey(1399, "en-US"));
  assert.equal(ongoing.finished, false);
  assert.equal(ongoing.expiresAt - ongoing.fetchedAt, 6 * 3600000);
  assert.equal(ongoing.purgeAt - ongoing.fetchedAt, 7 * 24 * 3600000);
  assert.equal(unknown.store.index.size, 0);
});

test("a finished detail request is a hit at 171 days minus 1 ms and a detail miss at exactly 171 days", async () => {
  const clock = {now: instant};
  const {handler, tmdb, store} = harness({store: healthyFeed(), clock, tmdb: fakeTMDB({detail: () => finishedDetail()})});
  await call(handler, detailBody());
  clock.now = instant + 171 * 86400000 - 1;
  const before = await call(handler, detailBody());
  assert.equal(before.code, 200);
  assert.equal(tmdb.calls.detail.length, 1);
  assert.equal(before.body.fetchedAt, new Date(instant).toISOString());
  clock.now = instant + 171 * 86400000;
  const after = await call(handler, detailBody());
  assert.equal(after.code, 200);
  assert.equal(tmdb.calls.detail.length, 2);
  assert.equal(after.body.fetchedAt, new Date(instant + 171 * 86400000).toISOString());
  // The detail miss refreshed providers in the same call.
  assert.equal(after.body.providersFetchedAt, after.body.fetchedAt);
  assert.equal(store.entries.get(providersKey(1399)).fetchedAt, instant + 171 * 86400000);
});

test("a finished show's providers are a hit at 7 days minus 1 ms and a providers-only miss at exactly 7 days", async () => {
  const clock = {now: instant};
  const {handler, tmdb} = harness({store: healthyFeed(), clock, tmdb: fakeTMDB({detail: () => finishedDetail()})});
  await call(handler, detailBody());
  clock.now = instant + 7 * 86400000 - 1;
  await call(handler, detailBody());
  assert.deepEqual([tmdb.calls.detail.length, tmdb.calls.providers.length], [1, 0]);
  clock.now = instant + 7 * 86400000;
  await call(handler, detailBody());
  assert.deepEqual([tmdb.calls.detail.length, tmdb.calls.providers.length], [1, 1]);
  // And the refreshed providers are good for another 7 days.
  clock.now = instant + 14 * 86400000 - 1;
  await call(handler, detailBody());
  assert.deepEqual([tmdb.calls.detail.length, tmdb.calls.providers.length], [1, 1]);
});

test("a finished detail is served stale through exactly 178 days while its providers stay servable, then 503", async () => {
  let detailFails = false;
  const clock = {now: instant};
  const tmdb = fakeTMDB({detail: () => {
    if (detailFails) throw new UpstreamError("Detail provider unavailable");
    return finishedDetail();
  }});
  const {handler} = harness({store: healthyFeed(), clock, tmdb});
  await call(handler, detailBody());
  // Day 170: providers refresh on their own (detail still fresh).
  clock.now = instant + 170 * 86400000;
  await call(handler, detailBody());
  assert.equal(tmdb.calls.providers.length, 1);
  detailFails = true;
  clock.now = instant + 178 * 86400000;
  const atPurge = await call(handler, detailBody());
  assert.equal(atPurge.code, 200);
  assert.equal(atPurge.body.stale, true);
  assert.equal(atPurge.body.fetchedAt, new Date(instant).toISOString());
  // A stale response vouches for nothing past the detail's own fetch.
  assert.equal(atPurge.body.checkedAt, atPurge.body.fetchedAt);
  assert.equal(atPurge.body.providersFetchedAt, new Date(instant + 170 * 86400000).toISOString());
  clock.now = instant + 178 * 86400000 + 1;
  assert.equal((await call(handler, detailBody())).code, 503);
});

test("an ongoing detail is fresh until exactly 6 h and its providers purge 7 days after that", async () => {
  const clock = {now: instant};
  let fail = false;
  const {handler, tmdb} = harness({clock, tmdb: fakeTMDB({detail: () => {
    if (fail) throw new UpstreamError("x");
    return rawDetail();
  }})});
  await call(handler, detailBody());
  clock.now = instant + 6 * 3600000 - 1;
  await call(handler, detailBody());
  assert.equal(tmdb.calls.detail.length, 1);
  fail = true;
  // Ongoing detail purges 7 days after fetchedAt, before its stale grace ends.
  clock.now = instant + 7 * 86400000;
  assert.equal((await call(handler, detailBody())).body.stale, true);
  clock.now = instant + 7 * 86400000 + 1;
  assert.equal((await call(handler, detailBody())).code, 503);
});

test("changedAt exactly 6 h before fetchedAt keeps a finished detail a hit and still lets coverage vouch", async () => {
  const clock = {now: instant};
  const store = memoryStore();
  const {handler, tmdb} = harness({store, clock, tmdb: fakeTMDB({detail: () => finishedDetail()})});
  await call(handler, detailBody());
  store.index.get(1399).changedAt = instant - 21600000;
  store.coverage = {from: instant - 86400000, through: instant + 2 * 86400000};
  clock.now = instant + 3 * 86400000;
  const body = (await call(handler, detailBody())).body;
  assert.equal(tmdb.calls.detail.length, 1);
  assert.equal(body.checkedAt, new Date(instant + 2 * 86400000).toISOString());
  // One millisecond later it is inside the 6 h margin: a miss, and checkedAt is the new fetch.
  store.index.get(1399).changedAt = instant - 21600000 + 1;
  const refetched = (await call(handler, detailBody())).body;
  assert.equal(tmdb.calls.detail.length, 2);
  assert.equal(refetched.fetchedAt, new Date(instant + 3 * 86400000).toISOString());
  assert.equal(refetched.checkedAt, refetched.fetchedAt);
});

test("a change recorded after the coverage was read never lets checkedAt pass fetchedAt for that change", async () => {
  // changedAt on the index stops coverage vouching even when coverage runs past it.
  const clock = {now: instant};
  const store = memoryStore({coverage: {from: instant - 86400000, through: instant + 5 * 86400000}});
  const {handler} = harness({store, clock, tmdb: fakeTMDB({detail: () => finishedDetail(),
    seasons: ({seasonNumbers}) => rawSeasons(seasonNumbers)})});
  await call(handler, seasonsBody([1]));
  clock.now = instant + 6 * 86400000;
  assert.equal((await call(handler, seasonsBody([1]))).body.checkedAt, new Date(instant + 5 * 86400000).toISOString());
  // A change on day 2 is now recorded: the season is a miss, refetched at day 6.
  store.index.get(1399).changedAt = instant + 2 * 86400000;
  const after = (await call(handler, seasonsBody([1]))).body;
  assert.equal(after.fetchedAt, new Date(instant + 6 * 86400000).toISOString());
  // Coverage ends before the new fetch, so it can't vouch for it.
  assert.equal(after.checkedAt, after.fetchedAt);
});

test("a seasons checkedAt is capped at the response time", async () => {
  const clock = {now: instant};
  const store = memoryStore();
  const {handler} = harness({store, clock, tmdb: fakeTMDB({detail: () => finishedDetail()})});
  await call(handler, seasonsBody([1, 2]));
  store.coverage = {from: instant - 86400000, through: instant + 30 * 86400000};
  clock.now = instant + 4 * 86400000 + 123;
  const body = (await call(handler, seasonsBody([1, 2]))).body;
  assert.equal(body.checkedAt, new Date(instant + 4 * 86400000 + 123).toISOString());
  assert.equal(body.fetchedAt, new Date(instant).toISOString());
});

test("seasons take the oldest checkedAt, and an ongoing season entry is never raised", async () => {
  const clock = {now: instant};
  const store = memoryStore();
  const {handler} = harness({store, clock, tmdb: fakeTMDB({detail: () => finishedDetail()})});
  await call(handler, seasonsBody([1]));
  clock.now = instant + 86400000;
  await call(handler, seasonsBody([2]));
  // Season 2's entry was written while the show still counted as ongoing.
  const two = store.entries.get(seasonKey(1399, 2, "en-US"));
  store.entries.set(seasonKey(1399, 2, "en-US"), {...two, finished: false});
  store.coverage = {from: instant - 86400000, through: instant + 3 * 86400000};
  clock.now = instant + 5 * 86400000;
  const body = (await call(handler, seasonsBody([1, 2]))).body;
  // Season 1 alone would be vouched to day 3; season 2 stays at its own fetch (day 1).
  assert.equal(body.fetchedAt, new Date(instant).toISOString());
  assert.equal(body.checkedAt, new Date(instant + 86400000).toISOString());
  // Order in the request doesn't matter.
  assert.equal((await call(handler, seasonsBody([2, 1]))).body.checkedAt, body.checkedAt);
});

test("a seasons response with no finished entry reads the coverage before its claim but isn't raised by it", async () => {
  const store = memoryStore({coverage: {from: 0, through: instant + 86400000}});
  const {handler} = harness({store});
  await call(handler, seasonsBody([1, 2]));
  const body = (await call(handler, seasonsBody([1, 2]))).body;
  assert.equal(body.checkedAt, body.fetchedAt);
  assert.equal(store.coverageReads, 2);
});

test("the change index update lists only finished seasons, the language and the latest purgeAt", async () => {
  const clock = {now: instant};
  const store = memoryStore();
  const updates = [];
  const finish = store.finish.bind(store);
  store.finish = async args => { updates.push(args.index); return finish(args); };
  const {handler} = harness({store, clock, tmdb: fakeTMDB({detail: () => finishedDetail()})});
  await call(handler, seasonsBody([3, 1], {language: "fr-FR"}));
  // Detail (with providers) first, then the seasons batch.
  assert.deepEqual(updates[0], {showID: 1399, languages: ["fr-FR"], seasons: [], purgeAt: instant + 178 * 86400000});
  assert.deepEqual([...updates[1].seasons].sort(), [1, 3]);
  assert.deepEqual(updates[1].languages, ["fr-FR"]);
  assert.equal(updates[1].purgeAt, instant + 178 * 86400000);
  // A providers-only refresh carries no seasons and a purgeAt that can't lower the index's.
  clock.now = instant + 7 * 86400000;
  await call(handler, detailBody({language: "fr-FR"}));
  assert.deepEqual(updates[2], {showID: 1399, languages: ["fr-FR"], seasons: [], purgeAt: instant + 21 * 86400000});
  assert.equal(store.index.get(1399).purgeAt, instant + 178 * 86400000);
  // A not-found write is never indexed.
  const missing = memoryStore();
  const missingUpdates = [];
  const missingFinish = missing.finish.bind(missing);
  missing.finish = async args => { missingUpdates.push(args.index); return missingFinish(args); };
  const notFound = harness({store: missing, tmdb: fakeTMDB({detail: () => { throw new UpstreamError("x", {notFound: true}); }})});
  assert.equal((await call(notFound.handler, detailBody())).code, 404);
  assert.deepEqual(missingUpdates, [undefined]);
});

test("version 1 season and providers entries are misses and are never served stale", async () => {
  const clock = {now: instant};
  let fail = false;
  const tmdb = fakeTMDB({detail: () => { if (fail) throw new UpstreamError("x"); return finishedDetail(); },
    seasons: ({seasonNumbers}) => { if (fail) throw new UpstreamError("x"); return rawSeasons(seasonNumbers); },
    providers: () => { if (fail) throw new UpstreamError("x"); return rawProviders(); }});
  const {handler, store} = harness({clock, tmdb});
  await call(handler, seasonsBody([1]));
  for (const key of [seasonKey(1399, 1, "en-US"), providersKey(1399)]) store.entries.get(key).v = 1;
  clock.now = instant + HOUR;
  await call(handler, seasonsBody([1]));
  assert.equal(tmdb.calls.seasons.length, 2);
  await call(handler, detailBody());
  assert.equal(tmdb.calls.providers.length, 1);
  // Downgrade again and fail upstream: a version 1 entry is not stale data.
  for (const key of [detailKey(1399, "en-US"), seasonKey(1399, 1, "en-US"), providersKey(1399)]) {
    store.entries.get(key).v = 1;
  }
  fail = true;
  clock.now = instant + 2 * HOUR;
  assert.equal((await call(handler, seasonsBody([1]))).code, 503);
  assert.equal((await call(handler, detailBody())).code, 503);
});

test("concurrent detail and seasons requests share one providers fetch and one detail fetch", async () => {
  // A finished show whose providers are due and whose detail the feed has flagged.
  const tick = () => new Promise(resolve => setImmediate(resolve));
  const clock = {now: instant};
  const tmdb = fakeTMDB({detail: () => finishedDetail()});
  const slow = {
    calls: tmdb.calls,
    async detail(input) { await tick(); await tick(); return tmdb.detail(input); },
    async seasons(input) { await tick(); return tmdb.seasons(input); },
    async providers(input) { await tick(); await tick(); return tmdb.providers(input); },
  };
  // Waiters yield to the event loop, as a real sleep would.
  const {handler, store} = harness({store: healthyFeed(), clock, tmdb: slow, sleep: tick});
  await call(handler, seasonsBody([1]));
  assert.deepEqual([tmdb.calls.detail.length, tmdb.calls.providers.length], [1, 0]);
  clock.now = instant + 8 * 86400000;
  const [a, b] = await Promise.all([call(handler, detailBody()), call(handler, detailBody({region: "GB"}))]);
  assert.deepEqual([a.code, b.code], [200, 200]);
  // Two concurrent detail requests: one providers-only call between them.
  assert.deepEqual([tmdb.calls.detail.length, tmdb.calls.providers.length], [1, 1]);
  assert.equal(a.body.providersFetchedAt, new Date(instant + 8 * 86400000).toISOString());
  assert.equal(b.body.providersFetchedAt, a.body.providersFetchedAt);
  // Now flag the detail and let providers fall due again; a seasons request
  // (detail only) and a detail request (detail + providers) race.
  store.index.get(1399).changedAt = instant + 9 * 86400000;
  clock.now = instant + 16 * 86400000;
  const [seasons, detail] = await Promise.all([call(handler, seasonsBody([1])), call(handler, detailBody())]);
  assert.deepEqual([seasons.code, detail.code], [200, 200]);
  // Whichever claims first owns detail and providers together (one combined
  // call); the other waits and hits. No extra providers-only call.
  assert.equal(tmdb.calls.detail.length, 2);
  assert.equal(tmdb.calls.providers.length, 1);
  assert.equal(store.entries.get(providersKey(1399)).fetchedAt, instant + 16 * 86400000);
  assert.equal(store.entries.get(detailKey(1399, "en-US")).fetchedAt, instant + 16 * 86400000);
});

// ---- Phase 1b review fixes -------------------------------------------------

// The job runs between the handler's reads: it flags the show on day 1 and
// extends coverage to day 3. Coverage read first is safe; read after the claim
// it would vouch past a change the claim never saw.
function jobRunsOnCoverageRead(store, order) {
  const claim = store.claim.bind(store);
  store.claim = async input => { order.push("claim"); return claim(input); };
  store.readCoverage = async () => {
    order.push("coverage");
    store.coverageReads++;
    if (store.index.has(1399)) store.index.get(1399).changedAt = instant + DAY;
    store.coverage = {from: instant - DAY, through: instant + 3 * DAY};
    return null;
  };
}

test("coverage is read before the claim, so a change recorded meanwhile makes the detail a miss", async () => {
  const clock = {now: instant};
  const {handler, store, tmdb} = harness({clock, tmdb: fakeTMDB({detail: () => finishedDetail()})});
  await call(handler, detailBody());
  const order = [];
  jobRunsOnCoverageRead(store, order);
  clock.now = instant + 4 * DAY;
  const {body} = await call(handler, detailBody());
  assert.deepEqual(order.slice(0, 2), ["coverage", "claim"]);
  assert.equal(tmdb.calls.detail.length, 2);
  assert.equal(body.fetchedAt, new Date(instant + 4 * DAY).toISOString());
  assert.equal(body.checkedAt, body.fetchedAt);
});

test("coverage is read before either seasons claim, so a change recorded meanwhile makes them misses", async () => {
  const clock = {now: instant};
  const {handler, store, tmdb} = harness({clock, tmdb: fakeTMDB({detail: () => finishedDetail()})});
  await call(handler, seasonsBody([1, 2]));
  const order = [];
  jobRunsOnCoverageRead(store, order);
  clock.now = instant + 4 * DAY;
  const {body} = await call(handler, seasonsBody([1, 2]));
  assert.equal(order[0], "coverage");
  assert.equal(order.filter(step => step === "coverage").length, 1);
  assert.equal(tmdb.calls.seasons.length, 2);
  assert.equal(body.checkedAt, body.fetchedAt);
  assert.equal(body.fetchedAt, new Date(instant + 4 * DAY).toISOString());
});

test("a finished entry fetched within 6 h after a change stays a hit until the margin passes, then misses once", async () => {
  const clock = {now: instant};
  const store = memoryStore({coverage: {from: instant - DAY, through: instant + 3 * DAY}});
  const {handler, tmdb} = harness({store, clock, tmdb: fakeTMDB({detail: () => finishedDetail()})});
  await call(handler, detailBody());
  const changedAt = instant - HOUR;
  store.index.get(1399).changedAt = changedAt;
  clock.now = changedAt + 6 * HOUR - 1;
  const inside = (await call(handler, detailBody())).body;
  assert.equal(tmdb.calls.detail.length, 1);
  // Coverage can't vouch for an entry fetched inside the margin.
  assert.equal(inside.checkedAt, inside.fetchedAt);
  clock.now = changedAt + 6 * HOUR;
  await call(handler, detailBody());
  assert.equal(tmdb.calls.detail.length, 2);
  clock.now += 1;
  const after = (await call(handler, detailBody())).body;
  assert.equal(tmdb.calls.detail.length, 2);
  assert.equal(after.fetchedAt, new Date(changedAt + 6 * HOUR).toISOString());
  assert.equal(after.checkedAt, new Date(changedAt + 6 * HOUR + 1).toISOString());
});

test("a change after a finished entry's fetch is a miss at once, even 1 ms later", async () => {
  const clock = {now: instant};
  const {handler, store, tmdb} = harness({clock, tmdb: fakeTMDB({detail: () => finishedDetail()})});
  await call(handler, detailBody());
  store.index.get(1399).changedAt = instant + 1;
  clock.now = instant + 2;
  await call(handler, detailBody());
  assert.equal(tmdb.calls.detail.length, 2);
});

test("checkedAtFor pins the 6 h margin with literal values", () => {
  const fetchedAt = Date.parse("2026-12-05T08:00:00Z");
  const entry = {finished: true, fetchedAt};
  const coverage = {from: fetchedAt - DAY, through: fetchedAt + DAY};
  const at = fetchedAt + 2 * DAY;
  assert.equal(checkedAtFor(entry, {changedAt: Date.parse("2026-12-05T02:00:00Z")}, coverage, at), fetchedAt + DAY);
  assert.equal(checkedAtFor(entry, {changedAt: Date.parse("2026-12-05T02:00:00.001Z")}, coverage, at), fetchedAt);
  assert.equal(require("../show-detail").CHANGE_MARGIN, 21600000);
});

test("a next_episode_to_air that isn't an object or null is unknown, so the show is ongoing", async () => {
  for (const malformed of ["2027-01-01", 5, 0, [], [null], true, false]) {
    const raw = finishedDetail(1399, {next_episode_to_air: malformed});
    const projected = projectDetail(raw, 1399);
    assert.equal(Object.hasOwn(projected, "next_episode_to_air"), false, JSON.stringify(malformed));
    assert.equal(isFinished(projected), false, JSON.stringify(malformed));
    const {handler, store} = harness({tmdb: fakeTMDB({detail: () => finishedDetail(1399, {next_episode_to_air: malformed})})});
    const {body} = await call(handler, detailBody());
    assert.equal(Object.hasOwn(body.payload, "next_episode_to_air"), false);
    const entry = store.entries.get(detailKey(1399, "en-US"));
    assert.equal(entry.finished, false);
    assert.equal(entry.expiresAt - entry.fetchedAt, 6 * HOUR);
    assert.equal(store.index.has(1399), false);
  }
  // Only TMDB's explicit null finishes it; an object is a scheduled episode.
  assert.equal(projectDetail(finishedDetail(), 1399).next_episode_to_air, null);
  assert.equal(isFinished(projectDetail(finishedDetail(), 1399)), true);
  const scheduled = projectDetail(finishedDetail(1399, {next_episode_to_air: {air_date: "2027-01-01"}}), 1399);
  assert.equal(scheduled.next_episode_to_air.air_date, "2027-01-01");
  assert.equal(isFinished(scheduled), false);
});

// ---- Season id fallback and the unvouched fallback --------------------------

const withoutSeasonID = ({seasonNumbers}) => {
  const raw = rawSeasons(seasonNumbers);
  for (const n of seasonNumbers) delete raw["season/" + n].id;
  return raw;
};

test("projectSeason fills a missing or invalid season id from the listing; a valid raw id wins", () => {
  const raw = rawSeason(1);
  assert.equal(projectSeason(raw, 1399, 1, 101).id, 501);
  for (const bad of [undefined, null, 0, -3, 1.5, "501", [501]]) {
    assert.equal(projectSeason({...raw, id: bad}, 1399, 1, 101).id, 101, String(bad));
    assert.equal(projectSeason({...raw, id: bad}, 1399, 1).id, null, String(bad));
    assert.equal(projectSeason({...raw, id: bad}, 1399, 1, "101").id, null, String(bad));
  }
});

test("an appended season with no id gets the detail's season id, stored and served", async () => {
  const {handler, store} = harness({tmdb: fakeTMDB({seasons: withoutSeasonID})});
  const {body} = await call(handler, seasonsBody([1, 2]));
  assert.equal(body.payload["season/1"].id, 101);
  assert.equal(body.payload["season/2"].id, 102);
  assert.equal(store.entries.get(seasonKey(1399, 1, "en-US")).payload.id, 101);
});

test("a raw season id that differs from the detail's is kept", async () => {
  const {handler} = harness({tmdb: fakeTMDB({seasons: ({seasonNumbers}) => {
    const raw = rawSeasons(seasonNumbers);
    raw["season/1"].id = 777;
    return raw;
  }})});
  assert.equal((await call(handler, seasonsBody([1]))).body.payload["season/1"].id, 777);
});

test("a cached season stored without an id is a hit, served with the detail's season id and no TMDB call", async () => {
  const {handler, store, tmdb} = harness();
  await call(handler, seasonsBody([1, 2]));
  store.entries.get(seasonKey(1399, 1, "en-US")).payload.id = null;
  const {body} = await call(handler, seasonsBody([1, 2]));
  assert.equal(tmdb.calls.seasons.length, 1);
  assert.equal(tmdb.calls.detail.length, 1);
  assert.equal(body.payload["season/1"].id, 101);
  assert.equal(body.payload["season/2"].id, 502);
  // The stored entry isn't rewritten; the fill happens on every read.
  assert.equal(store.entries.get(seasonKey(1399, 1, "en-US")).payload.id, null);
});

test("with no id in the raw season or the detail, the id stays null and the entry is still a hit", async () => {
  const detail = () => {
    const raw = rawDetail();
    for (const season of raw.seasons) delete season.id;
    return raw;
  };
  const {handler, tmdb} = harness({tmdb: fakeTMDB({detail, seasons: withoutSeasonID})});
  assert.equal((await call(handler, seasonsBody([1]))).body.payload["season/1"].id, null);
  assert.equal((await call(handler, seasonsBody([1]))).body.payload["season/1"].id, null);
  assert.equal(tmdb.calls.seasons.length, 1);
});

test("an unvouched finished detail is a hit at exactly 7 days and a miss at 7 days + 1 ms", async () => {
  const clock = {now: instant};
  const {handler, tmdb} = harness({clock, tmdb: fakeTMDB({detail: () => finishedDetail()})});
  await call(handler, detailBody());
  clock.now = instant + 604800000;
  const atWindow = (await call(handler, detailBody())).body;
  assert.equal(tmdb.calls.detail.length, 1);
  assert.equal(atWindow.checkedAt, atWindow.fetchedAt);
  clock.now = instant + 604800001;
  const after = (await call(handler, detailBody())).body;
  assert.equal(tmdb.calls.detail.length, 2);
  assert.equal(after.fetchedAt, new Date(instant + 604800001).toISOString());
});

test("unvouched finished seasons are refetched at 7 days + 1 ms", async () => {
  const clock = {now: instant};
  const {handler, tmdb} = harness({clock, tmdb: fakeTMDB({detail: () => finishedDetail()})});
  await call(handler, seasonsBody([1]));
  clock.now = instant + 604800000;
  await call(handler, seasonsBody([1]));
  assert.equal(tmdb.calls.seasons.length, 1);
  clock.now = instant + 604800001;
  await call(handler, seasonsBody([1]));
  assert.equal(tmdb.calls.seasons.length, 2);
  assert.equal(tmdb.calls.detail.length, 2);
});

test("a finished entry vouched within 7 days is a hit; once its checkedAt is 7 days + 1 ms old, a miss", async () => {
  const clock = {now: instant};
  // The feed vouched through day 3, then stalled.
  const store = memoryStore({coverage: {from: instant - DAY, through: instant + 3 * DAY}});
  const {handler, tmdb} = harness({store, clock, tmdb: fakeTMDB({detail: () => finishedDetail()})});
  await call(handler, detailBody());
  clock.now = instant + 10 * DAY;
  const vouchedBody = (await call(handler, detailBody())).body;
  assert.equal(tmdb.calls.detail.length, 1);
  assert.equal(vouchedBody.checkedAt, new Date(instant + 3 * DAY).toISOString());
  clock.now = instant + 10 * DAY + 1;
  await call(handler, detailBody());
  assert.equal(tmdb.calls.detail.length, 2);
});

test("a feed that keeps covering a finished entry keeps it a hit up to 171 days", async () => {
  const clock = {now: instant};
  const {handler, tmdb} = harness({store: healthyFeed(), clock, tmdb: fakeTMDB({detail: () => finishedDetail()})});
  await call(handler, seasonsBody([1]));
  clock.now = instant + 171 * DAY - 1;
  const body = (await call(handler, seasonsBody([1]))).body;
  assert.deepEqual([tmdb.calls.detail.length, tmdb.calls.seasons.length], [1, 1]);
  assert.equal(body.checkedAt, new Date(instant + 171 * DAY - 1).toISOString());
  clock.now = instant + 171 * DAY;
  await call(handler, seasonsBody([1]));
  assert.deepEqual([tmdb.calls.detail.length, tmdb.calls.seasons.length], [2, 2]);
});

test("an unvouched entry whose refetch fails is served stale with checkedAt at its own fetch", async () => {
  let fail = false;
  const clock = {now: instant};
  const tmdb = fakeTMDB({detail: () => {
    if (fail) throw new UpstreamError("Detail provider unavailable");
    return finishedDetail();
  }});
  const {handler} = harness({clock, tmdb});
  await call(handler, detailBody());
  fail = true;
  clock.now = instant + 604800001;
  const res = await call(handler, detailBody());
  assert.equal(res.code, 200);
  assert.equal(res.body.stale, true);
  assert.equal(res.body.fetchedAt, new Date(instant).toISOString());
  assert.equal(res.body.checkedAt, res.body.fetchedAt);
});

test("the vouch window is exactly 7 days", () => {
  assert.equal(require("../show-detail").VOUCH_WINDOW, 604800000);
});

test("a failed coverage read makes a finished entry fetched more than 7 days ago a miss for that request", async () => {
  const clock = {now: instant};
  const {handler, store, tmdb, logs} = harness({store: healthyFeed(), clock,
    tmdb: fakeTMDB({detail: () => finishedDetail()})});
  await call(handler, detailBody());
  clock.now = instant + 604800001;
  await call(handler, detailBody());
  assert.equal(tmdb.calls.detail.length, 1, "vouched by the feed: a hit");
  store.readCoverage = async () => { throw new Error("read failed"); };
  const res = await call(handler, detailBody());
  assert.equal(res.code, 200);
  assert.equal(tmdb.calls.detail.length, 2);
  assert.deepEqual(logs.storeFailure.at(-1), {kind: "detail", operation: "coverage"});
});

// ---- Request guard and in-memory answer cache (spec pipeline steps 0-8) -----

test("the handler factory requires a guard and accepts only a memory cache or null", () => {
  assert.throws(() => createShowDetailHandler({store: memoryStore(), tmdb: fakeTMDB()}), /request guard/);
  assert.throws(() => createShowDetailHandler({store: memoryStore(), tmdb: fakeTMDB(), guard: {}}), /request guard/);
  // A guard without admit() (step 6) is refused too.
  assert.throws(() => createShowDetailHandler({store: memoryStore(), tmdb: fakeTMDB(), guard: async () => ({ok: true})}),
    /admit/);
  assert.throws(() => createShowDetailHandler({store: memoryStore(), tmdb: fakeTMDB(), guard: allowAll, cache: {}}), /cache/);
  assert.doesNotThrow(() => createShowDetailHandler({store: memoryStore(), tmdb: fakeTMDB(), guard: allowAll, cache: null}));
});

test("method and size are checked before the guard; the guard runs before the body is parsed", async () => {
  const seen = [];
  const guard = guardOf(req => { seen.push(req.body); return {ok: false, status: 401, body: {error: "Unauthorized"}, reason: "unauthorized"}; });
  const {handler, store, tmdb, logs} = harness({guard});
  const wrongMethod = await call(handler, detailBody(), {method: "GET"});
  assert.equal(wrongMethod.code, 405);
  assert.equal(wrongMethod.headers.Allow, "POST");
  assert.equal((await call(handler, detailBody(), {rawBody: Buffer.alloc(1025)})).code, 413);
  assert.equal((await call(handler, detailBody(), {headers: {"content-type": "application/json", "content-length": "2000"}})).code, 413);
  assert.equal(seen.length, 0);
  // A malformed body or wrong content type is still refused by the guard first:
  // a prober without tokens learns nothing about validation.
  for (const [body, options] of [[detailBody({showID: 0}), {}], [{kind: "other"}, {}], [detailBody(), {headers: {}}]]) {
    const res = await call(handler, body, options);
    assert.equal(res.code, 401);
    assert.deepEqual(res.body, {error: "Unauthorized"});
    assert.equal(res.headers["Cache-Control"], "no-store");
    assert.equal(res.headers["Retry-After"], undefined);
  }
  assert.equal(seen.length, 3);
  assert.equal(store.claims, 0);
  assert.equal(store.coverageReads, 0);
  assert.equal(tmdb.calls.detail.length, 0);
  // Refusals are counted by the guard's aggregated stats, not logged per request.
  assert.deepEqual(logs.info.map(e => e.status), [405, 413, 413]);
});

test("guard refusals pass through status, body and Retry-After untouched", async () => {
  for (const decision of [
    {ok: false, status: 503, body: {error: "Show detail temporarily unavailable"}, reason: "killSwitch"},
    {ok: false, status: 429, body: {error: "Show detail limit reached"}, retryAfterSeconds: 17, reason: "install"},
  ]) {
    const {handler, store} = harness({guard: guardOf(() => decision)});
    const res = await call(handler, detailBody());
    assert.equal(res.code, decision.status);
    assert.deepEqual(res.body, decision.body);
    assert.equal(res.headers["Retry-After"], decision.retryAfterSeconds === undefined ? undefined : "17");
    assert.equal(store.claims, 0);
  }
  // A guard that throws is a 503, never a crash.
  const {handler} = harness({guard: guardOf(() => { throw new Error("boom"); })});
  const res = await call(handler, detailBody());
  assert.equal(res.code, 503);
  assert.deepEqual(res.body, {error: "Show detail temporarily unavailable"});
});

test("the claim carries the guard's peer, the install bucket and the pool", async () => {
  const {createHash} = require("node:crypto");
  const sha = value => createHash("sha256").update(value).digest("hex");
  const installKey = sha("install:uid-1");
  const claims = [];
  const run = async (guard, showID) => {
    const store = memoryStore();
    const claim = store.claim.bind(store);
    store.claim = async input => { claims.push(input); return claim(input); };
    await call(harness({store, guard}).handler, detailBody({showID}));
  };
  // The guard's own peer wins over the request's socket.
  const peer = {network: "198.51.100.20", source: "forwarded", entries: 1};
  await run(guardOf(() => ({ok: true, mode: "enforce", installKey, authTime: 1, newInstall: true, peer})), 1);
  await run(allowInstall(installKey, {newInstall: false}), 2);
  await run(allowAll, 3);
  // newInstall without a verified uid is not a new install.
  await run(guardOf(async req => ({...await allowAll(req), newInstall: true})), 4);
  assert.deepEqual(claims.map(c => [c.peerBucket, c.installBucket, c.pool]), [
    [sha("198.51.100.20").slice(0, 3), sha("install:" + installKey).slice(0, 3), "new"],
    [sha("203.0.113.7").slice(0, 3), sha("install:" + installKey).slice(0, 3), "established"],
    [sha("203.0.113.7").slice(0, 3), null, "unverified"],
    [sha("203.0.113.7").slice(0, 3), null, "unverified"],
  ]);
});

test("100 repeated requests for one key cost one claim per 60 s with the memory cache (AC6)", async () => {
  const clock = {now: instant};
  const cache = createMemoryCache();
  const {handler, store, tmdb, logs} = harness({clock, cache});
  const first = await call(handler, detailBody());
  assert.equal(first.code, 200);
  assert.equal(first.body.stale, false);
  for (let i = 0; i < 99; i++) {
    clock.now = instant + i * 500;
    const res = await call(handler, detailBody());
    assert.equal(res.code, 200);
    assert.deepEqual(res.body, first.body);
    assert.equal(res.headers["Cache-Control"], "no-store");
  }
  assert.equal(store.claims, 1);
  assert.equal(store.coverageReads, 1);
  assert.equal(tmdb.calls.detail.length, 1);
  assert.equal(logs.info.filter(e => e.cache === "memory").length, 99);
  // Another region, language or kind is another key.
  await call(handler, detailBody({region: "GB"}));
  assert.equal(store.claims, 2);
  // After the 60 s TTL the next request reads Firestore again (a store hit).
  clock.now = instant + 60_000;
  await call(handler, detailBody());
  assert.equal(store.claims, 3);
  assert.equal(tmdb.calls.detail.length, 1);
});

test("season requests are cached by their sorted season numbers", async () => {
  const cache = createMemoryCache();
  const {handler, store} = harness({cache});
  const a = await call(handler, seasonsBody([2, 1]));
  assert.equal(a.code, 200);
  const claims = store.claims;
  const b = await call(handler, seasonsBody([1, 2]));
  assert.equal(b.code, 200);
  assert.equal(store.claims, claims);
  assert.deepEqual(Object.keys(b.body.payload).sort(), ["season/1", "season/2"]);
});

test("stale copies, 404s, 429s and errors are never cached", async () => {
  const clock = {now: instant};
  const cache = createMemoryCache();
  const {handler, store} = harness({clock, cache});
  await call(handler, detailBody());
  // Stale after a refused refresh: served, not cached.
  clock.now = instant + 6 * HOUR + 1;
  store.limited = {reason: "day", retryAfterMs: 5000};
  const stale = await call(handler, detailBody({region: "GB"}));
  assert.equal(stale.body.stale, true);
  assert.equal(cache.size, 1);
  const claims = store.claims;
  assert.equal((await call(handler, detailBody({region: "GB"}))).body.stale, true);
  assert.equal(store.claims, claims + 1);
  // A 429 is not cached.
  assert.equal((await call(handler, detailBody({showID: 1400}))).code, 429);
  assert.equal(cache.size, 1);
  store.limited = undefined;

  const notFound = harness({cache: createMemoryCache(),
    tmdb: fakeTMDB({detail: () => { throw new UpstreamError("Detail provider has no such show", {notFound: true}); }})});
  assert.equal((await call(notFound.handler, detailBody())).code, 404);
  assert.equal((await call(notFound.handler, detailBody())).code, 404);
  assert.equal(notFound.store.claims, 2);

  const failing = harness({cache: createMemoryCache(), store: memoryStore({claimError: true})});
  assert.equal((await call(failing.handler, detailBody())).code, 503);
  assert.equal((await call(failing.handler, detailBody())).code, 503);
  assert.equal(failing.store.claims, 2);
});

test("a guard refusal writes no per-request log line", async () => {
  for (const status of [401, 429, 503]) {
    const {handler, logs} = harness({guard: guardOf(() => ({ok: false, status, body: {error: "x"}, retryAfterSeconds: 1,
      reason: "r"}))});
    await call(handler, detailBody());
    assert.equal(logs.info.length, 0, String(status));
  }
});

test("the per-instance cap (admit) runs only for requests that reach Firestore", async () => {
  const clock = {now: instant};
  let open = true;
  const guard = guardOf(allowAll, () => (open ? {ok: true} :
    {ok: false, status: 429, body: {error: "Show detail limit reached"}, retryAfterSeconds: 2, reason: "instance"}));
  const {handler, store, logs} = harness({clock, guard, cache: createMemoryCache()});
  assert.equal((await call(handler, detailBody())).code, 200);
  assert.equal(guard.admits, 1);
  // Cache hits never spend it, even with the cap exhausted.
  open = false;
  for (let i = 0; i < 5; i++) assert.equal((await call(handler, detailBody())).code, 200);
  assert.equal(guard.admits, 1);
  assert.equal(store.claims, 1);
  // A miss with the cap exhausted is refused before any claim, without a log line.
  const infoBefore = logs.info.length;
  const refused = await call(handler, detailBody({showID: 1400}));
  assert.equal(refused.code, 429);
  assert.deepEqual(refused.body, {error: "Show detail limit reached"});
  assert.equal(refused.headers["Retry-After"], "2");
  assert.equal(guard.admits, 2);
  assert.equal(store.claims, 1);
  assert.equal(logs.info.length, infoBefore);
});

test("8 concurrent identical requests on one instance share one Firestore claim and one admit", async () => {
  const gate = Promise.withResolvers();
  const tmdb = fakeTMDB({detail: async () => { await gate.promise; return rawDetail(); }});
  const guard = guardOf(allowAll);
  const {handler, store, logs} = harness({tmdb, guard});
  const pending = Array.from({length: 8}, () => call(handler, detailBody()));
  await new Promise(resolve => setImmediate(resolve));
  gate.resolve();
  const results = await Promise.all(pending);
  assert.ok(results.every(res => res.code === 200));
  assert.ok(results.every(res => JSON.stringify(res.body) === JSON.stringify(results[0].body)));
  assert.equal(store.claims, 1);
  assert.equal(guard.admits, 1);
  assert.equal(tmdb.calls.detail.length, 1);
  assert.equal(logs.info.filter(e => e.cache === "shared").length, 7);
  // Different input is a different computation.
  await Promise.all([call(handler, detailBody({region: "GB"})), call(handler, detailBody({language: "fr-FR"}))]);
  assert.equal(store.claims, 3);
});

test("waiters share a leader's 404 or 503, but make their own attempt after its 429", async () => {
  const gate = Promise.withResolvers();
  const tmdb = fakeTMDB({detail: async () => {
    await gate.promise;
    throw new UpstreamError("Detail provider has no such show", {notFound: true});
  }});
  const {handler, store} = harness({tmdb});
  const pending = Array.from({length: 4}, () => call(handler, detailBody()));
  await new Promise(resolve => setImmediate(resolve));
  gate.resolve();
  assert.deepEqual((await Promise.all(pending)).map(res => res.code), [404, 404, 404, 404]);
  assert.equal(store.claims, 1);

  // The leader is refused under its own (install) limit; the waiter tries under its own.
  const limitedOnce = memoryStore();
  const claim = limitedOnce.claim.bind(limitedOnce);
  const release = Promise.withResolvers();
  limitedOnce.claim = async input => {
    if (limitedOnce.claims === 0) {
      limitedOnce.claims++;
      await release.promise;
      return {state: "limited", reason: "install", retryAfterMs: 1000};
    }
    return claim(input);
  };
  const second = harness({store: limitedOnce});
  const leader = call(second.handler, detailBody());
  await new Promise(resolve => setImmediate(resolve));
  const waiter = call(second.handler, detailBody());
  await new Promise(resolve => setImmediate(resolve));
  release.resolve();
  assert.equal((await leader).code, 429);
  assert.equal((await waiter).code, 200);
  assert.equal(limitedOnce.claims, 2);
});

test("a stale copy the leader got because ITS limit refused the miss is not shared: the waiter tries itself", async () => {
  const clock = {now: instant};
  const {handler, store, tmdb, logs} = harness({clock});
  assert.equal((await call(handler, detailBody())).code, 200);
  // Past the 6 h fresh window: the entry is servable stale.
  clock.now = instant + 6 * HOUR + 1;
  const release = Promise.withResolvers();
  const claim = store.claim.bind(store);
  let first = true;
  store.claim = async input => {
    if (!first) return claim(input);
    first = false;
    await release.promise;
    // Only the leader's own (install) limit refuses.
    store.limited = {reason: "install", retryAfterMs: 1000};
    try { return await claim(input); } finally { store.limited = undefined; }
  };
  const leader = call(handler, detailBody());
  await new Promise(resolve => setImmediate(resolve));
  const waiter = call(handler, detailBody());
  await new Promise(resolve => setImmediate(resolve));
  release.resolve();
  const [led, waited] = await Promise.all([leader, waiter]);
  assert.equal(led.code, 200);
  assert.equal(led.body.stale, true);
  // The waiter made its own claim under its own limits and got a fresh copy.
  assert.equal(waited.code, 200);
  assert.equal(waited.body.stale, false);
  assert.equal(tmdb.calls.detail.length, 2);
  assert.equal(logs.info.filter(e => e.cache === "shared").length, 0);
  assert.deepEqual(logs.refused, [{kind: "detail", reason: "install"}]);
});

test("a stale copy from a failed upstream fetch (not a refusal) is still shared", async () => {
  const clock = {now: instant};
  let fail = false;
  const gate = Promise.withResolvers();
  const tmdb = fakeTMDB({detail: async () => {
    if (!fail) return rawDetail();
    await gate.promise;
    throw new UpstreamError("Detail provider unavailable");
  }});
  const {handler, store} = harness({clock, tmdb});
  await call(handler, detailBody());
  clock.now = instant + 6 * HOUR + 1;
  fail = true;
  const pending = [call(handler, detailBody()), call(handler, detailBody())];
  await new Promise(resolve => setImmediate(resolve));
  gate.resolve();
  const results = await Promise.all(pending);
  assert.deepEqual(results.map(res => [res.code, res.body.stale]), [[200, true], [200, true]]);
  assert.equal(store.claims, 2);
});

test("only an in-flight request younger than 15 s is joined; an older one is bypassed and left to settle", async () => {
  const clock = {now: instant};
  const gate = Promise.withResolvers();
  let calls = 0;
  const tmdb = fakeTMDB({detail: async () => {
    if (calls++ === 0) await gate.promise;
    return rawDetail();
  }});
  const {handler, store, logs} = harness({clock, tmdb});
  const leader = call(handler, detailBody());
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(store.claims, 1);
  clock.now = instant + 14_999;
  const joined = call(handler, detailBody());
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(store.claims, 1, "a 14.999 s old request should be joined");
  clock.now = instant + 15_000;
  const bypass = await call(handler, detailBody());
  assert.equal(bypass.code, 200);
  assert.equal(store.claims, 2, "a 15 s old request should be bypassed");
  // The old entry stays until it settles: a later request bypasses it too,
  // rather than replacing it.
  clock.now = instant + 15_001;
  await call(handler, detailBody({region: "US"}));
  assert.equal(store.claims, 3);
  gate.resolve();
  assert.equal((await leader).code, 200);
  assert.equal((await joined).code, 200);
  assert.equal(logs.info.filter(e => e.cache === "shared").length, 1);
});

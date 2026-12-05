"use strict";

const assert = require("node:assert/strict");
const test = require("node:test");
const {createSearchHandler, createTMDBSearch} = require("../search-catalog");

const instant = Date.parse("2026-12-04T00:00:00Z");
const time = new Date(instant).toISOString();
const result = (id, name) => ({id, name, overview: "Localized synopsis", poster_path: "/localized.jpg"});
const response = rows => ({page: 1, results: rows});

function memoryStore() {
  const entries = new Map();
  return {
    claims: [], reads: [], admissions: [], failures: 0, known: new Map(), entries,
    async claim(input) {
      this.claims.push(input);
      const entry = entries.get(input.key);
      if (entry?.matches && entry.expires > input.now) return {state: "hit", matches: entry.matches};
      if (entry?.token) return {state: "wait"};
      if (entry?.retry > input.now) return {state: "unavailable"};
      entries.set(input.key, {token: "owner"});
      return {state: "owner", token: "owner"};
    },
    async finish({key, token, matches, now}) {
      if (entries.get(key)?.token !== token) return false;
      entries.set(key, {matches, expires: now + (matches.length ? 900000 : 120000)});
      return true;
    },
    async fail({key, token, now}) {
      this.failures++;
      if (entries.get(key)?.token === token) entries.set(key, {retry: now + 5000});
    },
    async readShows(ids) { this.reads.push(ids); return ids.map(id => this.known.get(id)); },
    async admitMissing(ids) { this.admissions.push(ids); },
  };
}

async function request(handler, body, options = {}) {
  const req = {method: "POST", headers: {"content-type": "application/json"},
    socket: {remoteAddress: "127.0.0.1"}, body, ...options};
  const res = {headers: {}, set(k, v) { this.headers[k] = v; }, status(s) { this.code = s; return this; },
    json(value) { this.body = value; }};
  await handler(req, res);
  return res;
}

test("separate concurrent clients coalesce and hash equivalent text without erasing accents or punctuation", async () => {
  const store = memoryStore();
  const started = Promise.withResolvers();
  const release = Promise.withResolvers();
  const waiter = Promise.withResolvers();
  const resumeWaiter = Promise.withResolvers();
  const calls = [];
  const searchTMDB = async input => {
    calls.push(input);
    started.resolve();
    await release.promise;
    return {page: input.page, results: [result(8, "Café!") ]};
  };
  const config = {store, searchTMDB, now: () => instant, sleep: async () => { waiter.resolve(); await resumeWaiter.promise; }};
  const a = request(createSearchHandler(config), {query: "   CAFE\u0301!  "});
  await started.promise;
  const b = request(createSearchHandler(config), {query: "café!", language: "en-US", page: 1},
    {socket: {remoteAddress: "192.0.2.42"}});
  await waiter.promise;
  release.resolve();
  const first = await a;
  resumeWaiter.resolve();
  const second = await b;
  assert.equal(first.code, 200);
  assert.deepEqual(first.body, second.body);
  assert.equal(calls.length, 1);
  assert.equal(store.claims[0].key, store.claims[1].key);
  assert.match(store.claims[0].key, /^[a-f0-9]{64}$/);
  assert.notEqual(store.claims[0].clientKey, store.claims[1].clientKey);
  assert.deepEqual(store.admissions, [[8]]);
  for (const body of [{query: "cafe!"}, {query: "café"}, {query: "café!", language: "fr-FR"}, {query: "café!", page: 2}]) {
    assert.equal((await request(createSearchHandler(config), body)).code, 200);
  }
  assert.equal(calls.length, 5);
});

function known(id, lifecycle) {
  const fullSeries = lifecycle === "ended";
  const n = fullSeries ? 5 : 2;
  return {showID: id, name: "Other language", overview: "Old synopsis", posterPath: "/old.jpg", seasonCount: n,
    genres: [{id: 18, name: "Drama"}], status: fullSeries ? "Ended" : "Returning Series",
    readiness: {ruleVersion: 1, lifecycle, fullSeries, fullSeasons: Array.from({length: n}, (_, i) => i+1),
      fullSeasonCount: n, verifiedSeasonCount: n, watchThroughSeason: n,
      label: fullSeries ? "Full series" : "2 full seasons", sourceObservedAt: time, verifiedAt: time,
      expiresAt: fullSeries ? null : new Date(instant + 60000).toISOString()}};
}

test("fresh title matches reflect current evidence, expiry and corrections without another upstream call", async () => {
  const store = memoryStore();
  store.known.set(1396, known(1396, "ended"));
  store.known.set(95396, known(95396, "ongoing"));
  let t = instant, calls = 0;
  const handler = createSearchHandler({store, now: () => t, searchTMDB: async () => {
    calls++;
    return response([result(95396, "Severance"), result(1396, "Breaking Bad"), result(9999, "Unknown"), result(9999, "Dup")]);
  }});
  const run = () => request(handler, {query: "a"});
  const first = await run();
  assert.equal(first.code, 200);
  assert.deepEqual(first.body.cards.map(c => [c.name, c.readiness?.label]),
    [["Severance","2 full seasons"], ["Breaking Bad","Full series"], ["Unknown", undefined]]);
  assert.equal(first.body.cards[0].posterPath, "/localized.jpg");
  assert.equal(first.body.cards[0].overview, "Localized synopsis");
  t += 60000;
  const expired = await run();
  assert.equal(expired.body.cards[0].readiness, undefined);
  assert.equal(expired.body.cards[1].readiness.label, "Full series");
  store.known.get(1396).readiness.invalidatedAt = time;
  assert.equal((await run()).body.cards[1].readiness, undefined);
  assert.deepEqual(store.reads, Array(3).fill([95396,1396,9999]));
  assert.deepEqual(store.admissions, [[9999]]);
  assert.equal(calls, 1);
});

test("request validation rejects invalid input before storage and ignores spoofed client identity", async () => {
  const store = memoryStore();
  const handler = createSearchHandler({store, searchTMDB: async () => response([])});
  for (const [body, options, expected] of [
    [{query: "x"}, {method: "GET"}, 405], [{query: "x"}, {headers: {}}, 415],
    [{query: "x"}, {originalUrl:"/searchCatalog?raw=value"}, 400], [{query: "x"}, {rawBody: Buffer.alloc(2049)}, 413],
    [{query: ""},{},400],[{query:"a\u0000"}, {},400],[{query:"Z".repeat(101)}, {},413],
    [{query:"x",uid:"private"}, {},400],[{query:"x",page:11}, {},400],[{query:"x",page:0}, {},400],
    [{query:"x",page:"1"}, {},400],[{query:"x",language:"../"}, {},400],
  ]) assert.equal((await request(handler, body, options)).code, expected);
  assert.equal(store.claims.length, 0);
  for (const value of ["192.0.2.1", "198.51.100.12"]) {
    assert.equal((await request(handler, {query:"X"}, {headers: {"content-type":"application/json","x-forwarded-for":value}})).code, 200);
  }
  assert.equal(store.claims[0].clientKey, store.claims[1].clientKey);
});

test("only successful empty matches are cached, and failed or rate-limited responses carry no private text", async () => {
  const store = memoryStore();
  let t = instant, calls = 0;
  const handler = createSearchHandler({store, now: () => t, searchTMDB: async () => {
    calls++;
    if (calls === 1) throw new Error("private query, URL and credential");
    if (calls === 2) return {results: null};
    return response([]);
  }});
  for (const offset of [0, 1, 6000]) {
    t = instant + offset;
    const res = await request(handler, {query:"a"});
    assert.equal(res.code, 503);
    assert.deepEqual(res.body, {error: "Search temporarily unavailable"});
  }
  assert.equal(calls, 2);
  t += 6000;
  assert.deepEqual((await request(handler, {query: "a"})).body.cards, []);
  assert.deepEqual((await request(handler, {query: "a"})).body.cards, []);
  assert.equal(calls, 3);
  assert.deepEqual(store.reads, []);
  t += 120001;
  assert.equal((await request(handler, {query: "a"})).code, 200);
  assert.equal(calls, 4);
  store.claim = async () => ({state:"limited"});
  assert.equal((await request(handler, {query: "a"})).code, 429);
  assert.equal(calls, 4);
});

test("a cold fill admits at most four missing titles and returns results if admission fails", async () => {
  const store = memoryStore();
  let ids;
  const warnings = [];
  store.admitMissing = async missing => { ids = missing; throw new Error("queue unavailable"); };
  store.known.set(1, known(1, "ended"));
  const handler = createSearchHandler({store, now: () => instant, onAdmissionFailure: (...args) => warnings.push(args),
    searchTMDB: async () => response(Array.from({length: 27}, (_, i) => result(i + 1, "Title")))});
  const res = await request(handler, {query: "Catalog"});
  assert.equal(res.code, 200);
  assert.equal(res.body.cards.length, 20);
  assert.deepEqual(ids, [2,3,4,5]);
  assert.deepEqual(warnings, [[]]); // The diagnostic receives no error, title, IDs, or query.
  const [saved] = store.entries.values();
  assert.ok(saved.matches.every(m => !Object.hasOwn(m, "readiness")));
  // Extra fields on an old cached row are ignored when rendering today's response.
  saved.matches[1].readiness = store.known.get(1).readiness;
  saved.matches[1].secret = "private marker";
  assert.doesNotMatch(JSON.stringify((await request(handler, {query: "Catalog"})).body.cards[1]), /readiness|private marker/);
  assert.equal(warnings.length, 1);
});

test("a full catalog reports only the refusal outcome and still returns results", async () => {
  for (const outcome of [
    {status: "catalog_full", admitted: 0, refused: 3, workCount: 950, showCount: 940},
    {status: "count_failed", admitted: 0, refused: 3},
    {status: "admitted", admitted: 2, refused: 1},
  ]) {
    const store = memoryStore();
    store.admitMissing = async () => outcome;
    const refusals = [];
    const failures = [];
    const handler = createSearchHandler({store, now: () => instant,
      onAdmissionFailure: () => failures.push(true),
      onAdmissionsRefused: (...args) => refusals.push(args),
      searchTMDB: async () => response([result(1, "Title"), result(2, "Title"), result(3, "Title")])});
    const res = await request(handler, {query: "Catalog"});
    assert.equal(res.code, 200);
    assert.equal(res.body.cards.length, 3);
    assert.deepEqual(failures, []);
    assert.deepEqual(refusals, outcome.status === "admitted" ? [] :
      [[{status: outcome.status, admissionsRefused: 3}]]);
  }
});

test("fixed upstream route bounds response size and transport time with no redirects", async () => {
  const seen = [];
  const search = createTMDBSearch({apiKey:"dummy", fetchImpl: async (url, options) => {
    seen.push({url, options});
    return new Response(JSON.stringify(response([])));
  }});
  assert.deepEqual(await search({query:"Café & Co.",language:"fr-FR",page:1}), response([]));
  assert.equal(seen.length, 1);
  assert.equal(seen[0].url.origin + seen[0].url.pathname, "https://api.themoviedb.org/3/search/tv");
  assert.equal(seen[0].url.searchParams.get("query"), "Café & Co.");
  assert.equal(seen[0].url.searchParams.get("language"), "fr-FR");
  assert.equal(seen[0].options.redirect,"error");
  assert.ok(seen[0].options.signal instanceof AbortSignal);
  const tooLarge = createTMDBSearch({apiKey:"dummy",fetchImpl: async () => new Response("a".repeat(262145))});
  await assert.rejects(tooLarge({query:"a",language:"en-US",page:1}), /too large/);
});

test("contradictory empty first pages, failed evidence batches and lost leases cannot masquerade as success", async () => {
  const run = (store, payload) => request(createSearchHandler({store, now: () => instant, searchTMDB: async () => payload}), {query:"x"});
  const malformed = memoryStore();
  assert.equal((await run(malformed, {page: 1, total_results: 3, total_pages: 1, results: []})).code, 503);
  assert.equal(malformed.failures, 1);
  const noEvidence = memoryStore();
  noEvidence.readShows = async () => { throw new Error("private storage path"); };
  assert.equal((await run(noEvidence, response([result(1, "First")]))).code, 503);
  const superseded = memoryStore();
  superseded.finish = async () => false;
  assert.equal((await run(superseded, response([result(2, "Second")]))).code, 503);
  assert.deepEqual(superseded.reads, []);
});

test("empty Search pages honor advertised pagination before caching a negative result", async () => {
  for (const [page, total_pages, total_results, expected] of [
    [1, 3, 0, 503], [1, 3, undefined, 503], [2, 3, undefined, 503], [2, 3, 40, 503],
    [1, 0, 4, 503], [1, "3", 0, 503], [2, -1, 0, 503],
    [1, 0, 0, 200], [1, 1, 0, 200], [2, 1, 8, 200], [3, 2, 21, 200],
  ]) {
    const store = memoryStore();
    const handler = createSearchHandler({store, now: () => instant,
      searchTMDB: async () => ({page, total_pages, total_results, results: []})});
    const got = await request(handler, {query:"x",page});
    assert.equal(got.code, expected, JSON.stringify({page,total_pages,total_results}));
    const [entry] = store.entries.values();
    assert.equal(Array.isArray(entry.matches), expected === 200);
    if (expected === 200) assert.deepEqual(got.body.cards, []);
  }
});

test("warm Search checks current work and change coverage in the same batch as the public summaries", async () => {
  const {createSearchStore} = require("../search-store");
  const {CONTROL, workPath, showPath} = require("../catalog-store");
  const row = known(1396, "ended");
  const before = new Date(instant - 60 * 3600000).toISOString();
  row.readinessV2 = {...row.readiness, ruleVersion: 2, sourceObservedAt: before, verifiedAt: before,
    seasonProofs: row.readiness.fullSeasons.map(seasonNumber => ({seasonNumber, observedAt: before}))};
  const docs = new Map([[CONTROL, {feedCurrent:true, feedHealthyThrough:time}], [showPath(1396), row],
    [workPath(1396), {active:{proofVersion:2}}]]);
  let reads = 0, upstream = 0;
  const db = {doc: path => path, getAll: async (...paths) => {
    assert.deepEqual(paths, [CONTROL, showPath(1396), workPath(1396)]);
    reads++;
    return paths.map(path => ({data: () => docs.get(path)}));
  }};
  const store = memoryStore();
  store.readShows = createSearchStore(db).readShows;
  const handler = createSearchHandler({store, now: () => instant, searchTMDB: async () => {
    upstream++;
    return response([result(1396, "Localized")]);
  }});
  const run = async () => (await request(handler, {query: "test"})).body.cards[0];
  assert.equal((await run()).readinessV2.label, "Full series");
  docs.get(workPath(1396)).window = {startDate:"2026-12-04",endDate:"2026-12-04"};
  const held = await run();
  assert.equal(held.name, "Localized");
  assert.equal(held.readinessV2, null);
  assert.equal(held.readiness, undefined);
  delete docs.get(workPath(1396)).window;
  docs.get(CONTROL).feedCurrent = false;
  assert.equal((await run()).readinessV2, null);
  assert.equal(reads, 3);
  assert.equal(upstream, 1);
});

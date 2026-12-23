"use strict";

const assert = require("node:assert/strict");
const test = require("node:test");
const {allowAll, allowInstall, guardOf} = require("./guard-fixture.cjs");
const {createMemoryCache} = require("../memory-cache");
const {createSearchHandler, createTMDBSearch} = require("../search-catalog");

const instant = Date.parse("2026-12-04T00:00:00Z");
const time = new Date(instant).toISOString();
const result = (id, name) => ({id, name, overview: "Localized synopsis", poster_path: "/localized.jpg"});
const response = rows => ({page: 1, results: rows});

function memoryStore() {
  const entries = new Map();
  return {
    claims: [], reads: [], admissions: [], failures: 0, releases: 0, known: new Map(), entries,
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
    // A release after a refusal: no backoff.
    async release({key, token}) {
      this.releases++;
      if (entries.get(key)?.token === token) entries.delete(key);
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
  const config = {guard: allowAll, store, searchTMDB, now: () => instant, sleep: async () => { waiter.resolve(); await resumeWaiter.promise; }};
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
  const handler = createSearchHandler({guard: allowAll, store, now: () => t, searchTMDB: async () => {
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
  const handler = createSearchHandler({guard: allowAll, store, searchTMDB: async () => response([])});
  for (const [body, options, expected] of [
    [{query: "x"}, {method: "GET"}, 405], [{query: "x"}, {headers: {}}, 415],
    [{query: "x"}, {originalUrl:"/searchCatalog?raw=value"}, 400], [{query: "x"}, {rawBody: Buffer.alloc(2049)}, 413],
    [{query: ""},{},400],[{query:"a\u0000"}, {},400],[{query:"Z".repeat(101)}, {},413],
    [{query:"x",uid:"private"}, {},400],[{query:"x",page:11}, {},400],[{query:"x",page:0}, {},400],
    [{query:"x",page:"1"}, {},400],[{query:"x",language:"../"}, {},400],
  ]) assert.equal((await request(handler, body, options)).code, expected);
  assert.equal(store.claims.length, 0);
  // Only the entry Google's front end appends (the last) is trusted; entries a
  // caller puts in front of it are ignored. See client-peer.js.
  for (const value of ["192.0.2.1, 198.51.100.12", "203.0.113.99,198.51.100.12", "198.51.100.13"]) {
    assert.equal((await request(handler, {query:"X"}, {headers: {"content-type":"application/json","x-forwarded-for":value}})).code, 200);
  }
  assert.equal(store.claims[0].clientKey, store.claims[1].clientKey);
  assert.notEqual(store.claims[1].clientKey, store.claims[2].clientKey);
});

test("only successful empty matches are cached, and failed or rate-limited responses carry no private text", async () => {
  const store = memoryStore();
  let t = instant, calls = 0;
  const handler = createSearchHandler({guard: allowAll, store, now: () => t, searchTMDB: async () => {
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
  const handler = createSearchHandler({guard: allowAll, store, now: () => instant, onAdmissionFailure: (...args) => warnings.push(args),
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
    const handler = createSearchHandler({guard: allowAll, store, now: () => instant,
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
  const run = (store, payload) => request(createSearchHandler({guard: allowAll, store, now: () => instant, searchTMDB: async () => payload}), {query:"x"});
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
    const handler = createSearchHandler({guard: allowAll, store, now: () => instant,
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
  store.readShows = createSearchStore(db, {admissionThreshold: 950}).readShows;
  const handler = createSearchHandler({guard: allowAll, store, now: () => instant, searchTMDB: async () => {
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

// ---- Request guard and in-memory answer cache (spec pipeline steps 0-8) -----

test("the Search factory requires a guard and accepts only a memory cache or null", () => {
  const store = memoryStore();
  assert.throws(() => createSearchHandler({store, searchTMDB: async () => response([])}), /request guard/);
  assert.throws(() => createSearchHandler({store, searchTMDB: async () => response([]), guard: allowAll, cache: {get() {}}}), /cache/);
});

test("Search checks method and size, then the guard, before parsing or touching Firestore", async () => {
  const store = memoryStore();
  let guarded = 0;
  const handler = createSearchHandler({store, searchTMDB: async () => response([]), guard: guardOf(() => {
    guarded++;
    return {ok: false, status: 401, body: {error: "Unauthorized"}, reason: "unauthorized"};
  })});
  const wrongMethod = await request(handler, {query: "x"}, {method: "GET"});
  assert.equal(wrongMethod.code, 405);
  assert.equal(wrongMethod.headers.Allow, "POST");
  assert.equal((await request(handler, {query: "x"}, {rawBody: Buffer.alloc(2049)})).code, 413);
  assert.equal(guarded, 0);
  for (const [body, options] of [[{query: ""}, {}], [{query: "x", page: 99}, {}], [{query: "x"}, {headers: {}}]]) {
    const res = await request(handler, body, options);
    assert.equal(res.code, 401);
    assert.deepEqual(res.body, {error: "Unauthorized"});
    assert.equal(res.headers["Cache-Control"], "no-store");
  }
  assert.equal(guarded, 3);
  assert.equal(store.claims.length, 0);
});

test("Search passes guard refusals through with Retry-After on 429", async () => {
  const store = memoryStore();
  const limited = {ok: false, status: 429, body: {error: "Search limit reached"}, retryAfterSeconds: 9, reason: "network"};
  const res = await request(createSearchHandler({store, searchTMDB: async () => response([]), guard: guardOf(() => limited)}),
    {query: "x"});
  assert.equal(res.code, 429);
  assert.deepEqual(res.body, {error: "Search limit reached"});
  assert.equal(res.headers["Retry-After"], "9");
  const off = await request(createSearchHandler({store, searchTMDB: async () => response([]),
    guard: guardOf(() => ({ok: false, status: 503, body: {error: "Search temporarily unavailable"}, reason: "killSwitch"}))}),
  {query: "x"});
  assert.equal(off.code, 503);
  assert.equal(off.headers["Retry-After"], undefined);
  assert.equal(store.claims.length, 0);
});

test("Search claims carry the client network, the install bucket and the pool", async () => {
  const {createHash} = require("node:crypto");
  const sha = value => createHash("sha256").update(value).digest("hex");
  const installKey = sha("install:uid-2");
  const store = memoryStore();
  const run = (guard, query, options) => request(createSearchHandler({store, guard, now: () => instant,
    searchTMDB: async () => response([])}), {query}, options);
  const forwarded = {headers: {"content-type": "application/json", "x-forwarded-for": "198.51.100.20"}};
  await run(allowInstall(installKey, {newInstall: true}), "a", forwarded);
  await run(allowInstall(installKey), "b", forwarded);
  await run(allowAll, "c", forwarded);
  await run(allowAll, "d");
  assert.deepEqual(store.claims.map(c => [c.clientKey, c.installBucket, c.pool]), [
    [sha("198.51.100.20"), sha("install:" + installKey).slice(0, 3), "new"],
    [sha("198.51.100.20"), sha("install:" + installKey).slice(0, 3), "established"],
    [sha("198.51.100.20"), null, "unverified"],
    // No X-Forwarded-For: the socket address, as clientPeer falls back.
    [sha("127.0.0.1"), null, "unverified"],
  ]);
});

test("Search caches the assembled 200 response after readShows, for 60 s", async () => {
  const store = memoryStore();
  store.known.set(1, known(1, "ended"));
  let t = instant;
  let upstream = 0;
  const handler = createSearchHandler({store, guard: allowAll, cache: createMemoryCache(), now: () => t,
    searchTMDB: async ({page}) => { upstream++; return {page, results: [result(1, "One"), result(2, "Two")]}; }});
  const first = await request(handler, {query: "one"});
  assert.equal(first.code, 200);
  for (let i = 0; i < 99; i++) {
    t = instant + i * 500;
    const res = await request(handler, {query: "one"});
    assert.deepEqual(res.body, first.body);
  }
  // 100 requests: one claim, one readShows (2n + 1 reads), one upstream call.
  assert.equal(store.claims.length, 1);
  assert.equal(store.reads.length, 1);
  assert.equal(upstream, 1);
  // The cache key is the parsed query, language and page.
  assert.equal((await request(handler, {query: "one", page: 2})).code, 200);
  assert.equal(store.claims.length, 2);
  assert.equal(upstream, 2);
  // After the TTL the next request reads Firestore again (a store hit there).
  t = instant + 60_000;
  await request(handler, {query: "one"});
  assert.equal(store.claims.length, 3);
  assert.equal(store.reads.length, 3);
  assert.equal(upstream, 2);
});

test("Search never caches 429s or errors", async () => {
  const store = memoryStore();
  const cache = createMemoryCache();
  let fail = true;
  const handler = createSearchHandler({store, guard: allowAll, cache, now: () => instant,
    searchTMDB: async () => { if (fail) throw new Error("down"); return response([]); }});
  assert.equal((await request(handler, {query: "q"})).code, 503);
  assert.equal(cache.size, 0);
  store.claim = async input => { store.claims.push(input); return {state: "limited", reason: "install"}; };
  assert.equal((await request(handler, {query: "r"})).code, 429);
  assert.equal(cache.size, 0);
  fail = false;
});

test("Search spends the per-instance cap only on requests that reach Firestore", async () => {
  const store = memoryStore();
  let open = true;
  const guard = guardOf(allowAll, () => (open ? {ok: true} :
    {ok: false, status: 429, body: {error: "Search limit reached"}, retryAfterSeconds: 3, reason: "instance"}));
  const handler = createSearchHandler({store, guard, cache: createMemoryCache(), now: () => instant,
    searchTMDB: async ({page}) => ({page, results: []})});
  assert.equal((await request(handler, {query: "a"})).code, 200);
  open = false;
  assert.equal((await request(handler, {query: "a"})).code, 200);
  assert.equal(guard.admits, 1);
  const refused = await request(handler, {query: "b"});
  assert.equal(refused.code, 429);
  assert.deepEqual(refused.body, {error: "Search limit reached"});
  assert.equal(refused.headers["Retry-After"], "3");
  assert.equal(store.claims.length, 1);
});

test("8 concurrent identical searches on one instance share one Firestore claim", async () => {
  const store = memoryStore();
  const gate = Promise.withResolvers();
  let upstream = 0;
  const guard = guardOf(allowAll);
  const handler = createSearchHandler({store, guard, now: () => instant,
    searchTMDB: async ({page}) => { upstream++; await gate.promise; return {page, results: [result(1, "One")]}; }});
  const pending = Array.from({length: 8}, () => request(handler, {query: "one"}));
  await new Promise(resolve => setImmediate(resolve));
  gate.resolve();
  const results = await Promise.all(pending);
  assert.ok(results.every(res => res.code === 200));
  assert.ok(results.every(res => JSON.stringify(res.body) === JSON.stringify(results[0].body)));
  assert.equal(store.claims.length, 1);
  assert.equal(store.reads.length, 1);
  assert.equal(guard.admits, 1);
  assert.equal(upstream, 1);
});

test("Search waiters make their own attempt after a leader's 429", async () => {
  const store = memoryStore();
  const release = Promise.withResolvers();
  const claim = store.claim.bind(store);
  store.claim = async input => {
    if (store.claims.length === 0) {
      store.claims.push(input);
      await release.promise;
      return {state: "limited", reason: "install"};
    }
    return claim(input);
  };
  const handler = createSearchHandler({store, guard: allowAll, now: () => instant,
    searchTMDB: async ({page}) => ({page, results: []})});
  const leader = request(handler, {query: "q"});
  await new Promise(resolve => setImmediate(resolve));
  const waiter = request(handler, {query: "q"});
  await new Promise(resolve => setImmediate(resolve));
  release.resolve();
  assert.equal((await leader).code, 429);
  assert.equal((await waiter).code, 200);
  assert.equal(store.claims.length, 2);
});

test("Search joins only an in-flight request younger than 15 s", async () => {
  const store = memoryStore();
  let t = instant;
  const gate = Promise.withResolvers();
  let upstream = 0;
  const handler = createSearchHandler({store, guard: allowAll, now: () => t, sleep: async () => {},
    searchTMDB: async ({page}) => { if (upstream++ === 0) await gate.promise; return {page, results: []}; }});
  const leader = request(handler, {query: "slow"});
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(store.claims.length, 1);
  t = instant + 14_999;
  const joined = request(handler, {query: "slow"});
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(store.claims.length, 1);
  // At 15 s the new request runs on its own; here it meets the leader's
  // Firestore lease and waits there, then gives up with a 503.
  t = instant + 15_000;
  const bypass = await request(handler, {query: "slow"});
  assert.equal(bypass.code, 503);
  assert.ok(store.claims.length > 1);
  gate.resolve();
  assert.equal((await leader).code, 200);
  assert.equal((await joined).code, 200);
  assert.deepEqual((await joined).body, (await leader).body);
});

// ---- TMDB rate limit and breaker (search-budgets spec, AC14 and AC15) -------

function fakeClock(start) {
  let time = start;
  const timers = [];
  const settle = () => new Promise(resolve => setImmediate(resolve));
  return {
    now: () => time,
    sleep: ms => new Promise(resolve => timers.push({at: time + Math.max(0, ms), resolve})),
    async advance(ms) {
      const until = time + ms;
      await settle();
      for (;;) {
        timers.sort((a, b) => a.at - b.at);
        if (!timers.length || timers[0].at > until) break;
        const timer = timers.shift();
        time = Math.max(time, timer.at);
        timer.resolve();
        await settle();
      }
      time = until;
      await settle();
    },
  };
}

test("AC14: 50 parallel misses stay within the TMDB rate; the rest get 429 and release their leases", async () => {
  const {createTMDBLimiter} = require("../tmdb-limiter");
  const clock = fakeClock(instant);
  const store = memoryStore();
  const tmdbLimiter = createTMDBLimiter({perSecond: 2.5, inFlight: 2, now: clock.now, sleep: clock.sleep});
  const starts = [];
  let active = 0;
  let maxActive = 0;
  const handler = createSearchHandler({guard: allowAll, store, now: clock.now, tmdbLimiter,
    searchTMDB: async ({page}) => {
      starts.push(clock.now());
      maxActive = Math.max(maxActive, ++active);
      await clock.sleep(250);
      active--;
      return {page, results: []};
    }});
  // Different queries, so the in-flight join doesn't merge them.
  const pending = Array.from({length: 50}, (_, i) => request(handler, {query: "miss " + i}));
  await clock.advance(5000);
  const responses = await Promise.all(pending);
  const ok = responses.filter(res => res.code === 200);
  const limited = responses.filter(res => res.code === 429);
  assert.equal(ok.length + limited.length, 50);
  assert.deepEqual(starts.map(t => t - instant), [0, 400, 800]);
  assert.ok(maxActive <= 2);
  assert.equal(limited.length, 47);
  assert.ok(limited.every(res => res.body.error === "Search limit reached"));
  // Every refused miss gave its lease back, with no backoff: a later request
  // can claim it at once.
  assert.equal(store.releases, 47);
  assert.equal(store.failures, 0);
  assert.ok([...store.entries.values()].every(entry => !entry.token && !entry.retry));
});

test("AC15: a TMDB 429 opens the breaker, refuses the miss with 429 and releases the lease", async () => {
  const store = memoryStore();
  const trips = [];
  const opened = [];
  store.tripBreaker = async ({now}) => { trips.push(now); };
  let calls = 0;
  const handler = createSearchHandler({guard: allowAll, store, now: () => instant, onBreakerOpened: event => opened.push(event),
    searchTMDB: createTMDBSearch({apiKey: "offline", fetchImpl: async () => { calls++; return new Response("{}", {status: 429}); }})});
  const res = await request(handler, {query: "throttled"});
  assert.equal(res.code, 429);
  assert.deepEqual(res.body, {error: "Search limit reached"});
  assert.equal(calls, 1);
  assert.deepEqual(trips, [instant]);
  assert.deepEqual(opened, [{opened: true}]);
  assert.equal(store.releases, 1);
  assert.equal(store.failures, 0);
  // A failed breaker write still refuses the miss, and says so in the event.
  store.tripBreaker = async () => { throw new Error("write failed"); };
  assert.equal((await request(handler, {query: "throttled again"})).code, 429);
  assert.deepEqual(opened.at(-1), {opened: false});
  // Other TMDB failures don't touch the breaker.
  const other = createSearchHandler({guard: allowAll, store, now: () => instant, onBreakerOpened: event => opened.push(event),
    searchTMDB: createTMDBSearch({apiKey: "offline", fetchImpl: async () => new Response("{}", {status: 500})})});
  assert.equal((await request(other, {query: "server error"})).code, 503);
  assert.equal(opened.length, 2);
});

test("the Search factory accepts only a TMDB limiter or null", () => {
  assert.throws(() => createSearchHandler({store: memoryStore(), guard: allowAll, searchTMDB: async () => response([]),
    tmdbLimiter: {}}), /tmdbLimiter/);
});

// ---- Status mapping, Retry-After and logs (search-budgets spec, AC18, AC19, AC24)

const {createSearchReporter, retryAfterFor} = require("../search-catalog");
const SECONDS_TO = (now, ms) => Math.ceil((ms - (now % ms)) / 1000);

function refusingHandler({reason, at, random, limiter = false}) {
  const store = memoryStore();
  if (limiter) store.claim = async input => { store.claims.push(input); return {state: "owner", token: "owner"}; };
  else store.claim = async input => { store.claims.push(input); return {state: "limited", reason}; };
  const refused = [];
  const handler = createSearchHandler({guard: allowAll, store, now: () => at, random,
    tmdbLimiter: limiter ? {acquire: async () => ({ok: false})} : null, onLimited: event => refused.push(event),
    searchTMDB: async () => assert.fail("a refusal calls TMDB")});
  return {handler, refused, store};
}

test("an IPv6 caller's search carries its /48 as well as its /64, and an IPv4 caller's has no /48", async () => {
  const {createHash} = require("node:crypto");
  const sha = value => createHash("sha256").update(value).digest("hex");
  const store = memoryStore();
  const handler = createSearchHandler({store, guard: allowAll, now: () => instant, searchTMDB: async () => response([])});
  const addresses = ["2001:db8:1:2::1", "2001:db8:1:3::1", "2001:db8:9:2::1", "198.51.100.20", "::ffff:198.51.100.20"];
  for (const [i, address] of addresses.entries()) {
    await request(handler, {query: "q" + i}, {headers: {"content-type": "application/json", "x-forwarded-for": address}});
  }
  assert.deepEqual(store.claims.map(c => [c.clientKey, c.wideBucket]), [
    [sha("2001:db8:1:2::/64"), sha("2001:db8:1::/48").slice(0, 3)],
    [sha("2001:db8:1:3::/64"), sha("2001:db8:1::/48").slice(0, 3)],
    [sha("2001:db8:9:2::/64"), sha("2001:db8:9::/48").slice(0, 3)],
    [sha("198.51.100.20"), null], [sha("198.51.100.20"), null]]);
});

test("AC18: every refusal is a 429 with the same body and a Retry-After in its tier's jitter range", async () => {
  const hourly = ["networkHour", "wideHour", "install", "upstream", "newInstall", "unverified"];
  // Offsets into the hour and day, and random draws from both ends.
  const moments = [instant + 1, instant + 59_999, instant + 30 * 60_000 + 12_345, instant + 23 * 3_600_000 + 59 * 60_000];
  const draws = [0, 0.37, 0.999999];
  const bodies = new Set();
  for (const reason of ["network", ...hourly, "upstreamDay", "breaker", "tmdbRate"]) {
    for (const at of moments) {
      for (const r of draws) {
        const {handler, refused, store} = refusingHandler({reason, at, random: () => r, limiter: reason === "tmdbRate"});
        const res = await request(handler, {query: "q"});
        const label = reason + " at " + (at - instant) + " r=" + r;
        assert.equal(res.code, 429, label);
        bodies.add(JSON.stringify(res.body));
        assert.match(res.headers["Retry-After"], /^[1-9][0-9]*$/, label);
        const seconds = Number(res.headers["Retry-After"]);
        assert.ok(seconds >= 1 && seconds <= 310, label);
        if (reason === "network") {
          const wait = Math.min(SECONDS_TO(at, 60_000), 60);
          assert.ok(seconds >= wait + 1 && seconds <= wait + 10, label + ": " + seconds);
          assert.notEqual(seconds, SECONDS_TO(at, 60_000), label);
        } else if (reason === "tmdbRate") {
          assert.ok(seconds >= 1 && seconds <= 5, label);
          assert.equal(store.releases, 1, label + ": the lease is released");
        } else {
          assert.ok(seconds >= 60 && seconds <= 300, label);
          // The breaker has no window: it reopens at its own retryAt.
          if (reason !== "breaker") {
            assert.notEqual(seconds, SECONDS_TO(at, reason === "upstreamDay" ? 86_400_000 : 3_600_000), label);
          }
        }
        assert.deepEqual(refused, [{reason}], label);
      }
    }
  }
  assert.deepEqual([...bodies], [JSON.stringify({error: "Search limit reached"})]);
});

test("AC18: a draw that lands on the exact seconds to the boundary is moved off it", () => {
  // 120 s to the top of the hour; a draw of 60 + 60 would say exactly that.
  const at = Date.UTC(2026, 11, 4, 10, 58, 0);
  const onBoundary = () => 60 / 241 + 1e-9;
  assert.equal(SECONDS_TO(at, 3_600_000), 120);
  for (const reason of ["upstream", "install", "networkHour", "wideHour", "newInstall", "unverified"]) {
    assert.equal(retryAfterFor(reason, at, onBoundary), 121, reason);
  }
  // At the top of the range it moves down instead.
  const late = Date.UTC(2026, 11, 4, 10, 55, 0); // 300 s to the hour
  assert.equal(retryAfterFor("upstream", late, () => 0.9999999), 299);
  // The day boundary for the daily cap.
  const evening = Date.UTC(2026, 11, 4, 23, 57, 0); // 180 s to midnight UTC
  assert.equal(retryAfterFor("upstreamDay", evening, () => 120 / 241 + 1e-9), 181);
  // The network minute: never the bare wait, at most 60 + 10.
  assert.equal(retryAfterFor("network", Date.UTC(2026, 11, 4, 10, 0, 15), () => 0), 46);
  assert.equal(retryAfterFor("network", Date.UTC(2026, 11, 4, 10, 0, 0), () => 0.9999999), 70);
});

test("AC19: 503 only for outages, with Retry-After where a retry is expected", async () => {
  // A recent failed fill's backoff with 3 s left.
  const backoff = memoryStore();
  backoff.claim = async () => ({state: "unavailable", retryAfterMs: 3000});
  const unavailable = await request(createSearchHandler({guard: allowAll, store: backoff, now: () => instant,
    searchTMDB: async () => assert.fail("no TMDB call")}), {query: "q"});
  assert.equal(unavailable.code, 503);
  assert.deepEqual(unavailable.body, {error: "Search temporarily unavailable"});
  assert.equal(unavailable.headers["Retry-After"], "3");
  // The remainder is rounded up and clamped to 1-5 s.
  for (const [ms, header] of [[1, "1"], [4001, "5"], [9000, "5"]]) {
    backoff.claim = async () => ({state: "unavailable", retryAfterMs: ms});
    const res = await request(createSearchHandler({guard: allowAll, store: backoff, now: () => instant,
      searchTMDB: async () => response([])}), {query: "q"});
    assert.equal(res.headers["Retry-After"], header, String(ms));
  }
  // The lease wait ran out: 503 with 2 s.
  const held = memoryStore();
  held.claim = async () => ({state: "wait"});
  const waited = await request(createSearchHandler({guard: allowAll, store: held, now: () => instant, sleep: async () => {},
    searchTMDB: async () => response([])}), {query: "q"});
  assert.equal(waited.code, 503);
  assert.equal(waited.headers["Retry-After"], "2");
  // A TMDB 5xx: 503, no header.
  const down = await request(createSearchHandler({guard: allowAll, store: memoryStore(), now: () => instant,
    searchTMDB: createTMDBSearch({apiKey: "offline", fetchImpl: async () => new Response("{}", {status: 502})})}), {query: "q"});
  assert.equal(down.code, 503);
  assert.equal(down.headers["Retry-After"], undefined);
  // A Firestore error that survived its retries: 503, no header.
  const broken = memoryStore();
  broken.claim = async () => { throw Object.assign(new Error("UNAVAILABLE"), {code: 14}); };
  const failed = await request(createSearchHandler({guard: allowAll, store: broken, now: () => instant,
    searchTMDB: async () => response([])}), {query: "q"});
  assert.equal(failed.code, 503);
  assert.equal(failed.headers["Retry-After"], undefined);
  assert.deepEqual(failed.body, {error: "Search temporarily unavailable"});
});

test("the handler reports each served caller's network source without the address", async () => {
  const sources = [];
  const handler = createSearchHandler({guard: allowAll, store: memoryStore(), now: () => instant,
    onCallerNetwork: event => sources.push(event), searchTMDB: async () => response([])});
  await request(handler, {query: "a"}, {headers: {"content-type": "application/json", "x-forwarded-for": "203.0.113.9, 198.51.100.4"}});
  await request(handler, {query: "b"});
  assert.deepEqual(sources, [{source: "forwarded", entries: 2}, {source: "socket", entries: 0}]);
  assert.doesNotMatch(JSON.stringify(sources), /203\.0|198\.51|127\.0/);
});

// Every key the new Search log lines may carry (AC24).
const ALLOWED_LOG_KEYS = new Set(["reason", "code", "count", "profile", "shards", "source", "entries", "opened"]);

test("AC24: the Search reporter logs counts at most once a minute, with only the allowed keys", () => {
  let t = instant;
  const lines = [];
  const log = {info: (message, fields) => lines.push({level: "info", message, fields}),
    warn: (message, fields) => lines.push({level: "warn", message, fields})};
  const reporter = createSearchReporter({log, now: () => t});
  reporter.refused({reason: "upstream"});
  reporter.refused({reason: "upstream"});
  reporter.refused({reason: "network"});
  reporter.refused({reason: "wideHour"});
  reporter.refused({reason: "a query someone typed"});
  reporter.retried({code: 10});
  reporter.failed({code: 14});
  reporter.failed({});
  reporter.breakerOpened({opened: true});
  reporter.breakerOpened({opened: false});
  reporter.networkSource({source: "forwarded", entries: 1});
  reporter.networkSource({source: "forwarded", entries: 1});
  reporter.networkSource({source: "198.51.100.7", entries: 900});
  reporter.flush();
  assert.deepEqual(lines, [], "nothing before a minute has passed");
  t += 60_000;
  reporter.flush();
  assert.deepEqual(lines.map(l => [l.level, l.message, l.fields]), [
    ["warn", "Search budget refused", {reason: "upstream", count: 2}],
    ["warn", "Search budget refused", {reason: "network", count: 1}],
    ["warn", "Search budget refused", {reason: "wideHour", count: 1}],
    ["warn", "Search budget refused", {reason: "unknown", count: 1}],
    ["info", "Search store retried", {code: 10, count: 1}],
    ["warn", "Search store failed", {code: 14, count: 1}],
    ["warn", "Search store failed", {code: "none", count: 1}],
    ["warn", "Search TMDB breaker", {opened: 1}],
    ["info", "Search caller network source", {source: "forwarded", entries: 1, count: 2}],
    ["info", "Search caller network source", {source: "unknown", entries: 10, count: 1}],
  ]);
  for (const {fields} of lines) {
    for (const key of Object.keys(fields)) assert.ok(ALLOWED_LOG_KEYS.has(key), key);
  }
  assert.doesNotMatch(JSON.stringify(lines), /198\.51|query someone/);
  // The next minute reports only what happened since.
  reporter.refused({reason: "breaker"});
  t += 30_000;
  reporter.flush();
  assert.equal(lines.length, 10);
  t += 30_000;
  reporter.flush();
  assert.deepEqual(lines.slice(10).map(l => l.fields), [{reason: "breaker", count: 1}]);
  assert.throws(() => createSearchReporter({log: {}}), TypeError);
});

test("a refusal stays a 429 when releasing the lease fails, and other failures stay 503", async () => {
  const store = memoryStore();
  store.release = async () => { throw Object.assign(new Error("UNAVAILABLE"), {code: 14}); };
  const refused = await request(createSearchHandler({guard: allowAll, store, now: () => instant,
    tmdbLimiter: {acquire: async () => ({ok: false})}, searchTMDB: async () => assert.fail("no TMDB call")}), {query: "q"});
  assert.equal(refused.code, 429);
  assert.deepEqual(refused.body, {error: "Search limit reached"});
  assert.ok(Number(refused.headers["Retry-After"]) >= 1);
  // A TMDB failure whose fail() also throws is still the TMDB failure's 503.
  const broken = memoryStore();
  broken.fail = async () => { throw new Error("fail write failed"); };
  const down = await request(createSearchHandler({guard: allowAll, store: broken, now: () => instant,
    searchTMDB: async () => { throw new Error("TMDB down"); }}), {query: "q"});
  assert.equal(down.code, 503);
  assert.equal(down.headers["Retry-After"], undefined);
});

"use strict";

// The "recommendations" kind of showDetail: the real handler, guard, stores and
// TMDB transport over an in-memory Firestore and a local fetch.

const assert = require("node:assert/strict");
const {createHash, randomBytes} = require("node:crypto");
const test = require("node:test");
const {Firestore} = require("firebase-admin/firestore");
const {allowAll} = require("./guard-fixture.cjs");
const {fakeFirestore} = require("./firestore-fixture.cjs");
const {tracked} = require("./evidence-fixture.cjs");
const {CONTROL} = require("../catalog-store");
const {projectSettings} = require("../catalog-projects");
const {createMemoryCache} = require("../memory-cache");
const {createRequestGuard} = require("../request-guard");
const {createSearchHandler} = require("../search-catalog");
const {createSearchStore} = require("../search-store");
const {createShowDetailStore} = require("../show-detail-store");
const {createShowDetailHandler, createTMDBDetail, detailKey, parseRequest, projectRecommendations, providersKey,
  recommendationsKey, seasonKey} = require("../show-detail");

const KEY = "tmdb-secret-key-0123456789";
const HOUR = 3600000;
const DAY = 24 * HOUR;
const T = Date.parse("2026-12-05T08:00:00Z");
const SHOW = 95480;
const LIMITS = projectSettings("bingeable-prod").detailLimits;
const UNAVAILABLE = {error: "Show detail temporarily unavailable"};
const LIMITED = {error: "Show detail limit reached"};

const row = (id, overrides = {}) => ({adult: false, backdrop_path: `/b${id}.jpg`, id, name: "Show " + id,
  original_name: "Unlisted", overview: "About " + id, poster_path: `/p${id}.jpg`, media_type: "tv", genre_ids: [18],
  popularity: 9.1, vote_average: 7.5, vote_count: 321, ...overrides});
const pageOf = (results, overrides = {}) => ({page: 1, results, total_pages: results.length ? 2 : 1,
  total_results: results.length ? 40 : 0, ...overrides});

// Answers TMDB's paths; `recommendations(showID)` returns a body, an HTTP status or an Error.
function fakeTMDB(recommendations = () => pageOf([row(1), row(2)])) {
  const calls = [];
  const fetchImpl = async (url, options) => {
    calls.push({url, options, path: url.pathname});
    const [, id, rest] = /^\/3\/tv\/(\d+)(\/recommendations)?$/.exec(url.pathname);
    let body;
    if (rest) body = tmdb.recommendations(Number(id));
    else {
      body = {id: Number(id), name: "A Show", status: "Returning Series", next_episode_to_air: null, genres: [],
        seasons: [{id: 11, season_number: 1, name: "Season 1", air_date: "2020-01-01", episode_count: 1}],
        "watch/providers": {results: {}}, "season/1": {id: 11, season_number: 1, episodes: []}};
    }
    if (body instanceof Error) throw body;
    return typeof body === "number" ? new Response("{}", {status: body}) : new Response(JSON.stringify(body));
  };
  const tmdb = {recommendations, calls, fetchImpl, count: () => calls.filter(c => c.path.endsWith("/recommendations")).length};
  return tmdb;
}

function harness({db = fakeFirestore(), tmdb = fakeTMDB(), clock = {now: T}, guard = allowAll, cache = null,
  showEvidence = true} = {}) {
  const logs = {info: [], refused: [], storeFailure: []};
  const store = createShowDetailStore(db, {limits: LIMITS, showEvidence});
  const handler = createShowDetailHandler({guard, cache, store, now: () => clock.now, sleep: async () => {},
    tmdb: createTMDBDetail({apiKey: KEY, fetchImpl: tmdb.fetchImpl}),
    log: {info: e => logs.info.push(e), refused: e => logs.refused.push(e), storeFailure: e => logs.storeFailure.push(e)}});
  const post = (body, headers) => send(handler, body, headers);
  return {db, tmdb, clock, store, handler, logs, post, ask: (overrides, headers) => post(body(overrides), headers)};
}

async function send(handler, body, headers = {}) {
  const res = {headers: {}, set(k, v) { this.headers[k] = v; }, status(s) { this.code = s; return this; },
    json(value) { this.body = JSON.parse(JSON.stringify(value)); }};
  await handler({method: "POST", headers: {"content-type": "application/json", ...headers}, originalUrl: "/showDetail",
    socket: {remoteAddress: "203.0.113.7"}, body}, res);
  return res;
}

const body = (overrides = {}) => ({kind: "recommendations", showID: SHOW, language: "en-US", ...overrides});
const detail = (overrides = {}) => ({kind: "detail", showID: SHOW, region: "US", language: "en-US", ...overrides});
const seasons = (overrides = {}) => ({kind: "seasons", showID: SHOW, seasonNumbers: [1], language: "en-US", ...overrides});
const ids = res => res.body.cards.map(card => card.showID);
const stored = (db, showID = SHOW, language = "en-US") => db.docs.get("catalogDetailCache/" + recommendationsKey(showID, language));
// Puts shows with a verified season in the catalog, last refreshed at `at`.
function addToCatalog(db, showIDs, at = T - HOUR) {
  for (const id of showIDs) for (const [path, data] of tracked(id, new Date(at).toISOString())) db.docs.set(path, data);
}

// ---- Request ----------------------------------------------------------------

test("a recommendations request takes a show and a language, and nothing else", async () => {
  const parse = input => parseRequest({method: "POST", headers: {"content-type": "application/json"}, body: input});
  assert.deepEqual(parse(body()), {kind: "recommendations", showID: SHOW, language: "en-US"});
  assert.deepEqual(parse({kind: "recommendations", showID: 1}), {kind: "recommendations", showID: 1, language: "en-US"});
  const {ask, post, db, tmdb} = harness();
  for (const change of [{showID: 0}, {showID: "95480"}, {showID: 1.5}, {showID: 10_000_001}, {showID: undefined},
    {language: "xx-XX"}, {language: null}, {region: "US"}, {seasonNumbers: [1]}, {page: 1}, {extra: 1},
    {kind: "recommendation"}, {kind: "Recommendations"}, {kind: ["recommendations"]}]) {
    const res = await ask(change);
    assert.deepEqual([res.code, res.body], [400, {error: "Invalid request"}], JSON.stringify(change));
  }
  assert.equal((await post(JSON.parse('{"kind":"recommendations","showID":1,"__proto__":{"x":1}}'))).code, 400);
  assert.equal((await ask({}, {"content-length": "1025"})).code, 413);
  assert.equal(db.reads, 0);
  assert.equal(tmdb.calls.length, 0);
});

test("the TMDB call: page 1 in the language asked for, 5 s, no redirects, and one byte over 256 KiB is refused", async () => {
  const tmdb = fakeTMDB();
  const client = createTMDBDetail({apiKey: KEY, fetchImpl: tmdb.fetchImpl});
  await client.recommendations({showID: SHOW, language: "de-DE", timeoutMs: 15000});
  const {url, options} = tmdb.calls[0];
  assert.equal(url.origin + url.pathname, "https://api.themoviedb.org/3/tv/95480/recommendations");
  assert.deepEqual(Object.fromEntries(url.searchParams), {language: "de-DE", page: "1", api_key: KEY});
  assert.equal(options.redirect, "error");
  const waits = [];
  const original = AbortSignal.timeout;
  AbortSignal.timeout = ms => { waits.push(ms); return original.call(AbortSignal, ms); };
  try {
    await client.recommendations({showID: SHOW, language: "en-US", timeoutMs: 15000});
    await client.recommendations({showID: SHOW, language: "en-US", timeoutMs: 1200});
  } finally {
    AbortSignal.timeout = original;
  }
  assert.deepEqual(waits, [5000, 1200]);
  const sized = bytes => createTMDBDetail({apiKey: KEY, fetchImpl: async () => new Response('"' + "x".repeat(bytes - 2) + '"')})
    .recommendations({showID: SHOW, language: "en-US"});
  assert.equal((await sized(256 * 1024)).length, 256 * 1024 - 2);
  await assert.rejects(sized(256 * 1024 + 1), {tooLarge: true});
});

// ---- Response ---------------------------------------------------------------

test("shows in our catalog come first, TMDB's order is kept inside each group, and the others have no caption", async () => {
  const db = fakeFirestore();
  addToCatalog(db, [20, 40]);
  const tmdb = fakeTMDB(() => pageOf([row(10), row(20, {name: "Lokalisiert"}), row(30, {poster_path: null}), row(40)]));
  const res = await harness({db, tmdb}).ask();
  assert.equal(res.code, 200);
  assert.equal(res.headers["Cache-Control"], "no-store");
  assert.deepEqual(Object.keys(res.body), ["schemaVersion", "publishedAt", "stale", "cards"]);
  assert.deepEqual([res.body.schemaVersion, res.body.publishedAt, res.body.stale], [1, new Date(T).toISOString(), false]);
  assert.deepEqual(ids(res), [20, 40, 10, 30]);
  const [ours, , theirs] = res.body.cards;
  assert.equal(ours.name, "Lokalisiert");
  assert.equal(ours.readinessV2.label, "Season 1 complete");
  assert.deepEqual(ours.genres, [{id: 18, name: "Drama"}]);
  assert.deepEqual(theirs, {showID: 10, name: "Show 10", overview: "About 10", genres: [], posterPath: "/p10.jpg",
    backdropPath: "/b10.jpg", voteCount: 321, voteAverage: 7.5});
  assert.ok(!JSON.stringify(res.body).includes("servingContext"));
});

test("bad, repeated, adult and unmarked rows and the show itself are dropped one by one; the rest are kept", async () => {
  const unmarked = row(9);
  delete unmarked.adult;
  const tmdb = fakeTMDB(() => pageOf([row(1), null, "x", row(2, {name: " "}), row(3, {name: 7}), row("4"), row(-5), row(6.5),
    row(1, {name: "Again"}), row(SHOW), row(7, {adult: true}), row(8, {adult: "false"}), unmarked, row(11, {adult: null}),
    row(12, {overview: null, poster_path: "https://evil.example/x.jpg", vote_average: "high"})]));
  const res = await harness({tmdb}).ask();
  assert.equal(res.code, 200);
  assert.deepEqual(res.body.cards.map(card => [card.showID, card.name]), [[1, "Show 1"], [12, "Show 12"]]);
  assert.deepEqual(res.body.cards[1], {showID: 12, name: "Show 12", overview: "", genres: [], backdropPath: "/b12.jpg", voteCount: 321});
});

test("a page that can't be trusted is refused: wrong page, no list, too long, or empty against its own totals", () => {
  const list = Array.from({length: 20}, (_, i) => row(i + 1));
  assert.equal(projectRecommendations(pageOf(list), SHOW).length, 20);
  // No show ID is expected in the answer, and TMDB's totals may be missing.
  assert.deepEqual(projectRecommendations({page: 1, results: []}, SHOW), []);
  for (const raw of [pageOf(list, {page: 2}), pageOf(list, {page: "1"}), pageOf(list, {page: undefined}),
    pageOf([...list, row(21)]), {page: 1}, {page: 1, results: {}}, {page: 1, results: null}, null, [],
    pageOf([], {total_results: 40}), pageOf([], {total_pages: 2})]) {
    assert.throws(() => projectRecommendations(raw, SHOW), Error, JSON.stringify(raw)?.slice(0, 60));
  }
  for (const results of [[row(SHOW)], [row(1, {adult: true})], [null, {}]]) {
    assert.throws(() => projectRecommendations(pageOf(results), SHOW), /No usable/);
  }
});

test("when no row can be used, or the page is wrong, the old copy is kept and served as stale; without one it's a 503", async () => {
  for (const broken of [pageOf([row(7, {adult: true}), null]), pageOf([row(1)], {page: 3}), 500, new Error("socket")]) {
    const cold = harness({tmdb: fakeTMDB(() => broken)});
    const refused = await cold.ask();
    assert.deepEqual([refused.code, refused.body], [503, UNAVAILABLE]);
    assert.equal(stored(cold.db).payload, undefined);

    const {ask, clock, tmdb, db} = harness();
    await ask();
    tmdb.recommendations = () => broken;
    clock.now = T + 7 * DAY;
    const res = await ask();
    assert.deepEqual([res.code, res.body.stale, ids(res)], [200, true, [1, 2]]);
    assert.equal(stored(db).fetchedAt, T);
    assert.equal(tmdb.count(), 2);
  }
});

// ---- Captions ---------------------------------------------------------------

test("a show has the same card, caption included, as in Search at the same moment", async () => {
  const labels = [];
  for (const showEvidence of [true, false]) {
    for (const now of [T, T + 8 * DAY, T + 30 * DAY]) {
      const db = fakeFirestore();
      addToCatalog(db, [1, 2, 3]);
      // One waits for a refresh, and the change list names another.
      Object.assign(db.docs.get("catalogReadinessWork/2"), {forceSeasonRefresh: true});
      Object.assign(db.docs.get("catalogReadinessWork/3"), {window: {startDate: "2026-12-04", endDate: "2026-12-04"}});
      db.docs.set(CONTROL, {feedCurrent: true, feedHealthyThrough: new Date(T).toISOString()});
      const rows = [row(1), row(2), row(3), row(4)];
      const recommended = await harness({db, clock: {now}, showEvidence, tmdb: fakeTMDB(() => pageOf(rows))}).ask();
      const search = await send(createSearchHandler({guard: allowAll, now: () => now, sleep: async () => {},
        store: createSearchStore(db, {admissionThreshold: 0, showEvidence}),
        searchTMDB: async () => ({page: 1, results: rows, total_pages: 1, total_results: rows.length})}), {query: "show"});
      assert.deepEqual([recommended.code, search.code], [200, 200]);
      assert.deepEqual(recommended.body.cards, search.body.cards);
      labels.push(recommended.body.cards.map(card => card.readinessV2?.label ?? null));
    }
  }
  const [shown, hidden] = ["Season 1 complete", null];
  assert.deepEqual(labels, [[shown, hidden, shown, hidden], [shown, hidden, shown, hidden], [hidden, hidden, hidden, hidden],
    [shown, hidden, hidden, hidden], [hidden, hidden, hidden, hidden], [hidden, hidden, hidden, hidden]]);
});

test("captions are read for every answer, so a saved list never shows an old one", async () => {
  const db = fakeFirestore();
  addToCatalog(db, [2]);
  const {ask, tmdb} = harness({db});
  assert.equal((await ask()).body.cards[0].readinessV2.label, "Season 1 complete");
  assert.ok(!JSON.stringify(stored(db)).includes("complete"));
  Object.assign(db.docs.get("catalogReadinessWork/2"), {forceSeasonRefresh: true});
  assert.equal((await ask()).body.cards[0].readinessV2, null);
  // A show that joins the catalog moves to the front.
  addToCatalog(db, [1]);
  assert.deepEqual(ids(await ask()), [1, 2]);
  assert.equal(tmdb.count(), 1);
});

test("unknown shows are never queued for the catalog", async () => {
  const {ask, db} = harness();
  assert.equal((await ask()).code, 200);
  const collections = new Set([...db.docs.keys()].map(path => path.split("/")[0]));
  assert.deepEqual([...collections].sort(), ["catalogDetailBudgets", "catalogDetailCache"]);
});

// ---- Caching ----------------------------------------------------------------

test("a second request makes no TMDB call: with memory it reads nothing, without it it reads the saved list", async () => {
  const cache = createMemoryCache();
  const first = harness({cache});
  const answer = await first.ask();
  const before = first.db.reads;
  assert.deepEqual((await first.ask()).body, answer.body);
  assert.equal(first.db.reads, before);
  // Another instance: the saved list, its change index, and the catalog's three documents a pair of shows needs.
  const second = harness({db: first.db, cache: createMemoryCache()});
  assert.deepEqual((await second.ask()).body, answer.body);
  assert.equal(first.db.reads - before, 2 + (2 * 2 + 1));
  assert.equal(second.tmdb.count(), 0);
  assert.equal(first.tmdb.count(), 1);
  assert.deepEqual(first.logs.info.map(e => e.cache), ["miss", "memory"]);
  assert.deepEqual(second.logs.info, [{kind: "recommendations", cache: "hit", status: 200}]);
  // Memory lasts 60 s; after it the saved list still answers.
  first.clock.now = T + 60_000;
  assert.equal((await first.ask()).code, 200);
  assert.equal(first.tmdb.count(), 1);
});

test("a list is fresh for 7 days, stale for 7 more and deleted at 14; the stored payload is an object", async () => {
  const {ask, clock, db, tmdb} = harness();
  await ask();
  const entry = stored(db);
  assert.deepEqual(Object.keys(entry.payload), ["results"]);
  assert.deepEqual([entry.fetchedAt, entry.expiresAt, entry.purgeAt.getTime()], [T, T + 7 * DAY, T + 14 * DAY]);
  clock.now = T + 7 * DAY - 1;
  assert.equal((await ask()).body.stale, false);
  assert.equal(tmdb.count(), 1);
  tmdb.recommendations = () => 503;
  clock.now = T + 14 * DAY;
  assert.equal((await ask()).body.stale, true);
  clock.now = T + 14 * DAY + 6000;
  assert.equal((await ask()).code, 503);
  tmdb.recommendations = () => pageOf([row(5)]);
  clock.now += 6000;
  assert.deepEqual(ids(await ask()), [5]);
});

test("a truly empty answer is a 200 with no cards, fresh for one day", async () => {
  const {ask, clock, tmdb, db} = harness({tmdb: fakeTMDB(() => pageOf([]))});
  const res = await ask();
  assert.deepEqual([res.code, res.body.stale, res.body.cards], [200, false, []]);
  assert.equal(stored(db).expiresAt, T + DAY);
  clock.now = T + DAY - 1;
  assert.equal((await ask()).code, 200);
  assert.equal(tmdb.count(), 1);
  tmdb.recommendations = () => pageOf([row(1)]);
  clock.now = T + DAY;
  assert.deepEqual(ids(await ask()), [1]);
});

test("a stale answer isn't kept in memory", async () => {
  const cache = createMemoryCache();
  const {ask, clock, tmdb} = harness({cache});
  await ask();
  tmdb.recommendations = () => 500;
  clock.now = T + 8 * DAY;
  assert.equal((await ask()).body.stale, true);
  assert.equal(cache.size, 0);
});

test("a saved entry of the wrong shape is fetched again", async () => {
  const {ask, db, tmdb} = harness();
  await ask();
  for (const payload of [[row(1)], {results: "x"}, {}, null]) {
    db.docs.set("catalogDetailCache/" + recommendationsKey(SHOW, "en-US"), {...stored(db), payload});
    const calls = tmdb.count();
    assert.deepEqual(ids(await ask()), [1, 2], JSON.stringify(payload));
    assert.equal(tmdb.count(), calls + 1);
  }
});

test("two shows, two languages and a show page never share an answer, in memory or in Firestore", async () => {
  const tmdb = fakeTMDB(showID => pageOf([row(showID + 1)]));
  const cache = createMemoryCache();
  const {post, db} = harness({tmdb, cache});
  const inputs = [body(), body({showID: 7}), body({language: "fr-FR"}), detail(), seasons()];
  for (let round = 0; round < 2; round++) {
    const answers = [];
    for (const input of inputs) answers.push(await post(input));
    assert.ok(answers.every(res => res.code === 200));
    assert.deepEqual(answers.slice(0, 3).map(ids), [[SHOW + 1], [8], [SHOW + 1]]);
    assert.ok(answers.slice(3).every(res => res.body.cards === undefined && res.body.payload));
  }
  assert.equal(cache.size, 5);
  assert.deepEqual(tmdb.calls.filter(c => c.path.endsWith("/recommendations"))
    .map(c => [c.path, c.url.searchParams.get("language")]), [["/3/tv/95480/recommendations", "en-US"],
    ["/3/tv/7/recommendations", "en-US"], ["/3/tv/95480/recommendations", "fr-FR"]]);
  const keys = [recommendationsKey(SHOW, "en-US"), recommendationsKey(7, "en-US"), recommendationsKey(SHOW, "fr-FR"),
    detailKey(SHOW, "en-US"), providersKey(SHOW), seasonKey(SHOW, 1, "en-US")];
  assert.equal(keys[0], createHash("sha256").update("recommendations:95480:en-US").digest("hex"));
  assert.deepEqual([...db.docs.keys()].filter(path => path.startsWith("catalogDetailCache/")).sort(),
    keys.map(key => "catalogDetailCache/" + key).sort());
});

// ---- Refusals and failures ----------------------------------------------------

test("a show TMDB doesn't have is a 404, remembered for an hour", async () => {
  const {ask, clock, tmdb, logs} = harness({tmdb: fakeTMDB(() => 404), cache: createMemoryCache()});
  for (const at of [T, T + HOUR - 1]) {
    clock.now = at;
    const res = await ask();
    assert.deepEqual([res.code, res.body], [404, {error: "Show not found"}]);
  }
  assert.equal(tmdb.count(), 1);
  assert.deepEqual(logs.info.map(e => [e.cache, e.status]), [["notFound", 404], ["notFound", 404]]);
  clock.now = T + HOUR;
  await ask();
  assert.equal(tmdb.count(), 2);
});

test("a TMDB 429 opens the shared pause: 503, then 429 with Retry-After, and a saved copy is served as stale", async () => {
  const {ask, clock, tmdb, db, logs} = harness();
  await ask();
  tmdb.recommendations = () => 429;
  assert.equal((await ask({showID: 7})).code, 503);
  assert.equal(db.docs.get("catalogDetailBudgets/breaker").retryAt, T + 10 * 60000);
  const limited = await ask({showID: 8});
  assert.deepEqual([limited.code, limited.body, limited.headers["Retry-After"]], [429, LIMITED, "600"]);
  assert.deepEqual(logs.refused, [{kind: "recommendations", reason: "breaker"}]);
  // The saved list, past its 7 days, during another pause.
  clock.now = T + 8 * DAY;
  db.docs.set("catalogDetailBudgets/breaker", {retryAt: clock.now + 1000});
  const calls = tmdb.count();
  const stale = await ask();
  assert.deepEqual([stale.code, stale.body.stale, ids(stale)], [200, true, [1, 2]]);
  assert.equal(tmdb.count(), calls);
});

test("a failed claim or catalog read is a 503 with a fixed log line, and nothing is kept in memory", async () => {
  const cache = createMemoryCache();
  const {ask, db, tmdb, logs} = harness({cache});
  const getAll = db.getAll;
  db.getAll = async () => { throw new Error("shows/123 unreadable"); };
  const res = await ask();
  assert.deepEqual([res.code, res.body], [503, UNAVAILABLE]);
  assert.deepEqual(logs.storeFailure, [{kind: "recommendations", operation: "catalog"}]);
  assert.equal(cache.size, 0);
  // The list itself was saved, so trying again costs no TMDB call.
  db.getAll = getAll;
  assert.equal((await ask()).code, 200);
  assert.equal(tmdb.count(), 1);

  db.inject(() => { throw Object.assign(new Error("private path"), {code: 14}); });
  assert.equal((await ask({showID: 7})).code, 503);
  assert.deepEqual(logs.storeFailure.at(-1), {kind: "recommendations", operation: "claim", code: "unavailable"});
  assert.equal(tmdb.count(), 1);
});

test("log lines hold the kind and the outcome: no show, title, address or key", async () => {
  const {ask, tmdb, logs} = harness();
  await ask();
  tmdb.recommendations = () => 500;
  await ask({showID: 1234567});
  assert.deepEqual(logs.info, [{kind: "recommendations", cache: "miss", status: 200},
    {kind: "recommendations", cache: "none", status: 503}]);
  const text = JSON.stringify(logs);
  for (const secret of [KEY, String(SHOW), "1234567", "Show 1", "203.0.113.7"]) assert.ok(!text.includes(secret), secret);
});

// ---- Their own limit ----------------------------------------------------------

// The real guard, with a new verified install for each request.
function limitedHarness(options) {
  const clock = {now: T};
  const guard = createRequestGuard({name: "showDetail", now: () => clock.now, killSwitch: {isOff: async () => false},
    verifyCaller: async req => ({ok: true, mode: "enforce", installKey: req.headers.install, appCheckKey: req.headers.install,
      authTime: 0})});
  const made = harness({clock, guard, cache: createMemoryCache(), ...options});
  let install = 0;
  // Lists that another instance saved. The app-wide counters start again after
  // them; a test below covers those.
  const save = async showIDs => {
    const other = harness({db: made.db});
    for (const showID of showIDs) assert.equal((await other.ask({showID})).code, 200);
    for (const path of [...made.db.docs.keys()]) if (path.startsWith("catalogDetailBudgets/")) made.db.docs.delete(path);
  };
  return {...made, guard, save, send: input => made.post(input, {install: "i" + install++})};
}

test("four a second for each instance, saved lists included; memory answers don't count", async () => {
  const {send, save, tmdb, db, clock, guard, logs} = limitedHarness();
  // Two saved lists, and two that nobody has.
  await save([1, 2]);
  for (const showID of [1, 2, 3, 4]) assert.equal((await send(body({showID}))).code, 200);
  assert.equal(tmdb.count(), 2);
  for (const showID of [1, 2, 3, 4]) assert.equal((await send(body({showID}))).code, 200, "in memory");
  const reads = db.reads;
  const refused = await send(body({showID: 5}));
  assert.deepEqual([refused.code, refused.body, refused.headers["Retry-After"]], [429, LIMITED, "1"]);
  assert.equal(db.reads, reads, "a refusal reads nothing");
  assert.equal(tmdb.count(), 2);
  assert.equal(guard.stats().counts.recommendations, 1);
  assert.equal(logs.info.length, 8, "refusals are counted, not logged one by one");
  clock.now += 1000;
  assert.equal((await send(body({showID: 5}))).code, 200);
});

test("show pages and seasons still answer while recommendations are over their cap per instance, and the other way round", async () => {
  const {send, save} = limitedHarness();
  await save([1, 2, 3, 4, 5]);
  const codes = [];
  for (const showID of [1, 2, 3, 4, 5]) codes.push((await send(body({showID}))).code);
  assert.deepEqual(codes, [200, 200, 200, 200, 429]);
  assert.equal((await send(detail())).code, 200);
  assert.equal((await send(seasons())).code, 200);
  assert.equal((await send(body({showID: 5}))).code, 429);

  const pages = limitedHarness();
  while (pages.guard.admit().ok);
  assert.equal((await pages.send(detail())).code, 429);
  assert.equal((await pages.send(body())).code, 200);
});

test("uncached lists count in the same app-wide limits as show pages; saved pages still answer", async () => {
  const {send, db, clock, logs} = limitedHarness();
  await harness({db}).post(detail({showID: 7}));
  // One second's misses for the whole app, from two instances.
  clock.now += 1000;
  for (const showID of [1, 2, 3, 4]) assert.equal((await send(body({showID}))).code, 200);
  assert.equal((await harness({db, clock}).ask({showID: 5})).code, 200);
  assert.equal(db.docs.get("catalogDetailBudgets/second").count, LIMITS.perSecond);
  const refused = await send(detail());
  assert.deepEqual([refused.code, refused.headers["Retry-After"]], [429, "1"]);
  assert.deepEqual(logs.refused, [{kind: "detail", reason: "burst"}]);
  assert.equal((await send(detail({showID: 7}))).code, 200);
  clock.now += 1000;
  assert.equal((await send(detail())).code, 200);
});

test("identical requests at the same moment share one answer and one place under the limit", async () => {
  const {send, tmdb, logs} = limitedHarness();
  const results = await Promise.all(Array.from({length: 8}, () => send(body())));
  assert.ok(results.every(res => res.code === 200));
  assert.equal(tmdb.count(), 1);
  assert.equal(logs.info.filter(e => e.cache === "shared").length, 7);
});

test("the detail store takes showEvidence as a boolean only", () => {
  for (const showEvidence of ["true", 1, null]) {
    assert.throws(() => createShowDetailStore(fakeFirestore(), {showEvidence}), /showEvidence must be a boolean/);
  }
});

// ---- Against the emulator -------------------------------------------------------

const offline = /^127\.0\.0\.1:\d+$/.test(process.env.FIRESTORE_EMULATOR_HOST ?? "");

test("recommendations against the local Firestore emulator", {
  skip: offline ? false : "Set FIRESTORE_EMULATOR_HOST to a loopback Firestore emulator",
}, async t => {
  const db = new Firestore({projectId: "demo-recommendations-" + randomBytes(5).toString("hex")});
  t.after(() => db.terminate());
  for (const [path, data] of tracked(2, new Date(T - HOUR).toISOString())) await db.doc(path).set(data);
  const tmdb = fakeTMDB(showID => pageOf(showID === 7 ? [] : [row(1), row(2, {overview: null}), row(3, {adult: true})]));
  const first = harness({db, tmdb});
  const answer = await first.ask();
  assert.deepEqual([answer.code, ids(answer)], [200, [2, 1]]);
  assert.equal(answer.body.cards[0].readinessV2.label, "Season 1 complete");
  // Another instance answers from the saved list.
  const second = harness({db, tmdb, clock: {now: T + 7 * DAY - 1}});
  assert.deepEqual(ids(await second.ask()), [2, 1]);
  assert.equal(tmdb.count(), 1);
  const entry = (await db.doc("catalogDetailCache/" + recommendationsKey(SHOW, "en-US")).get()).data();
  assert.equal(entry.purgeAt.toMillis(), T + 14 * DAY);
  assert.deepEqual(entry.payload.results.map(match => match.showID), [1, 2]);
  // Stale through day 14, when TMDB fails.
  tmdb.recommendations = () => 500;
  const stale = await harness({db, tmdb, clock: {now: T + 14 * DAY}}).ask();
  assert.deepEqual([stale.code, stale.body.stale], [200, true]);
  tmdb.recommendations = () => pageOf([]);
  assert.deepEqual((await first.ask({showID: 7})).body.cards, []);
  // Nothing was added to the catalog.
  assert.equal((await db.collection("catalogReadinessWork").count().get()).data().count, 1);
  assert.equal((await db.collection("catalogSearchBudgets").count().get()).data().count, 0);
});

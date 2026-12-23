"use strict";

const assert = require("node:assert/strict");
const net = require("node:net");
const {after, test} = require("node:test");

// No real transport: a regression must not send a request from these tests.
let networkAttempts = 0;
const originalConnect = net.Socket.prototype.connect;
const originalFetch = globalThis.fetch;
function blockNetwork() {
  networkAttempts++;
  throw new Error("The offline refresh-error tests attempted a network request");
}
net.Socket.prototype.connect = blockNetwork;
globalThis.fetch = blockNetwork;
after(() => {
  net.Socket.prototype.connect = originalConnect;
  globalThis.fetch = originalFetch;
  assert.equal(networkAttempts, 0);
});

const {refreshErrorCode, INVALID_CODES, TRANSPORT_CODES, REFRESH_PHASES, MAX_REFRESH_FAILURES} =
  require("../refresh-errors");
const {classifyRefreshError} = require("../discover-verification");
const {createCatalogSource} = require("../catalog-source");
const {runCatalogJob} = require("./catalog-job-fixture.cjs");
const {CONTROL, workPath, createMemoryCatalogStore} = require("../catalog-store");

const coded = code => Object.assign(new Error("coded"), {code});
const tmdb = (status, message = "TMDB returned HTTP " + status) => Object.assign(new Error(message), {status, source: "tmdb"});

test("the code table: fixed codes, tagged HTTP statuses, the job's own messages, store errors, then UNKNOWN", () => {
  const table = [
    ...[...TRANSPORT_CODES, ...INVALID_CODES, "SEASON_BATCH_INVALID"].map(code => [coded(code), code]),
    [tmdb(404), "HTTP_404"],
    [tmdb(429), "HTTP_429"],
    [tmdb(503), "HTTP_503"],
    [new Error("Invalid series inventory for 1396"), "INVALID_SERIES_INVENTORY"],
    [new Error("Invalid series season numbers"), "INVALID_SEASON_NUMBERS"],
    [new Error("Missing staged season evidence"), "MISSING_STAGED_EVIDENCE"],
    [new Error("Missing staged series evidence"), "MISSING_STAGED_EVIDENCE"],
    [new Error("TMDB request budget unavailable"), "BUDGET_EXHAUSTED"],
    [new Error("Catalog worker lease lost"), "LEASE_LOST"],
    // Firestore and gRPC errors carry a numeric code.
    [Object.assign(new Error("14 UNAVAILABLE"), {code: 14}), "STORE_ERROR"],
    [new Error("anything else"), "UNKNOWN"],
    [new SyntaxError("Unexpected token"), "UNKNOWN"],
    [new TypeError("x is not a function"), "UNKNOWN"],
    [undefined, "UNKNOWN"],
    [null, "UNKNOWN"],
    ["a string", "UNKNOWN"],
    [{}, "UNKNOWN"],
  ];
  for (const [error, code] of table) assert.equal(refreshErrorCode(error), code, String(error?.message ?? error));
  // A fixed code wins over a status, and an unknown code string is not trusted.
  assert.equal(refreshErrorCode(Object.assign(tmdb(500), {code: "TMDB_TIMEOUT"})), "TMDB_TIMEOUT");
  assert.equal(refreshErrorCode(Object.assign(new Error("x"), {code: "NOT_A_CODE"})), "UNKNOWN");
  // Message matches are exact: a longer or prefixed message is unknown.
  assert.equal(refreshErrorCode(new Error("Invalid series inventory for 1396 secret")), "UNKNOWN");
  assert.equal(refreshErrorCode(new Error("Catalog worker lease lost: details")), "UNKNOWN");
  // A tagged error with an impossible status is not an HTTP code.
  assert.equal(refreshErrorCode(tmdb(42)), "UNKNOWN");
  assert.deepEqual(REFRESH_PHASES, ["history", "show", "seasons", "readEvidence", "publish"]);
  assert.equal(MAX_REFRESH_FAILURES, 10);
});

test("a store error that carries a status is not labelled HTTP", () => {
  const store = Object.assign(new Error("private database details"), {status: 503});
  assert.equal(refreshErrorCode(store), "STORE_ERROR");
  // Only the source's tag makes a status an HTTP answer.
  assert.equal(refreshErrorCode({...store, source: "store"}), "STORE_ERROR");
  assert.equal(refreshErrorCode(Object.assign(new Error("x"), {status: 503, source: "tmdb"})), "HTTP_503");
});

test("the source tags its HTTP and transport errors, and nothing else", async () => {
  const respond = {
    "/3/tv/1": () => new Response("{}", {status: 404}),
    "/3/tv/2": () => { throw new TypeError("fetch failed"); },
    "/3/tv/3": () => { throw new DOMException("timed out", "TimeoutError"); },
    "/3/tv/4": () => new Response("{not json"),
  };
  const source = createCatalogSource({apiKey: "offline", requestLimit: 4, fetchImpl: async url => respond[url.pathname]()});
  const outcomes = [];
  for (const id of [1, 2, 3, 4]) {
    const error = await source.show(id).catch(thrown => thrown);
    outcomes.push([error.source, refreshErrorCode(error)]);
  }
  assert.deepEqual(outcomes, [["tmdb", "HTTP_404"], ["tmdb", "TMDB_TRANSPORT"], ["tmdb", "TMDB_TIMEOUT"],
    ["tmdb", "TMDB_RESPONSE_MALFORMED"]]);
  const budget = await source.show(5).catch(thrown => thrown);
  assert.equal(budget.source, undefined);
  assert.equal(refreshErrorCode(budget), "BUDGET_EXHAUSTED");
});

test("the verification campaign classifies refresh errors exactly as before", () => {
  const cases = [
    [coded("INCOMPLETE_INVENTORY"), {invalid: true, transport: false}],
    [coded("TMDB_RESPONSE_MALFORMED"), {invalid: true, transport: false}],
    [coded("TMDB_TIMEOUT"), {invalid: false, transport: true}],
    [coded("SEASON_BATCH_TOO_LARGE"), {invalid: false, transport: true}],
    [coded("SEASON_BATCH_INVALID"), {invalid: false, transport: false}],
    [tmdb(503), {invalid: false, transport: true}],
    [new Error("Missing staged season evidence"), {invalid: true, transport: false}],
    [new Error("Catalog worker lease lost"), {invalid: false, transport: false}],
  ];
  for (const [error, expected] of cases) assert.deepEqual(classifyRefreshError(error), expected, error.message);
});

// ---- Sentinel: raw error text never reaches the run log ---------------------

const SECRET = "sentinel-7c1e-private-text";
const NOW = "2026-12-05T12:00:00.000Z";
const PAST = "2026-12-05T00:00:00.000Z";

// Each show fails at a different step, with the sentinel in its message.
function failingSource() {
  const day = NOW.slice(0, 10);
  return {
    remainingRequests: 100,
    async listChanges({startDate, page}) {
      // Measure mode reads yesterday too: its body is unreadable JSON.
      if (startDate < day) throw new SyntaxError("Unexpected token in " + SECRET);
      return {page, total_pages: 1, total_results: 0, results: []};
    },
    async discover() { return []; },
    async changes() { throw new Error("history failed: " + SECRET); },
    async show(id) {
      if (id === 1) throw Object.assign(new Error("TMDB returned " + SECRET), {status: 500, source: "tmdb"});
      if (id === 3) return {id, name: SECRET};
      if (id === 5) throw new SyntaxError(SECRET);
      if (id === 6) throw Object.assign(new Error("14 UNAVAILABLE: " + SECRET), {code: 14});
      if (id === 7) throw Object.assign(new Error("database " + SECRET), {status: 503});
      throw new Error("unexpected show " + id);
    },
    async season() { throw new Error("no season requests expected"); },
  };
}

async function failingStore() {
  const store = createMemoryCatalogStore();
  const {token} = await store.acquire("2026-12-04T00:00:00.000Z");
  const due = id => [workPath(id), {dueAt: PAST}];
  await store.apply(token, [due(1), due(3), due(5), due(6), due(7),
    // A window makes show 2 fail on its history request.
    [workPath(2), {dueAt: PAST, window: {startDate: "2026-12-04", endDate: "2026-12-04"}}],
    // A staged generation whose series evidence is missing.
    [workPath(4), {dueAt: PAST, stage: {slot: "a", observedAt: PAST, proofVersion: 2, parts: {}}}],
    [CONTROL, {token: null, leaseUntil: null, scanDone: true}]]);
  return store;
}

test("sentinel: refreshFailures and errors carry codes and phases, never raw messages", async () => {
  for (const feedMeasure of [false, true]) {
    const store = await failingStore();
    const run = await runCatalogJob({store, source: failingSource(), now: NOW, feedMeasure});
    const byID = Object.fromEntries(run.refreshFailures.map(({id, code, phase}) => [id, [code, phase]]));
    assert.deepEqual(byID, {
      1: ["HTTP_500", "show"],
      2: ["UNKNOWN", "history"],
      3: ["INVALID_SERIES_INVENTORY", "show"],
      4: ["MISSING_STAGED_EVIDENCE", "readEvidence"],
      5: ["UNKNOWN", "show"],
      6: ["STORE_ERROR", "show"],
      7: ["STORE_ERROR", "show"],
    });
    assert.equal(run.failed, 7);
    for (const {id, code} of run.refreshFailures) {
      assert.ok(run.errors.includes("Refresh failed for show " + id + " (" + code + ")"), id);
    }
    if (feedMeasure) {
      // The settle pass hit an unreadable body: logged by reason only.
      assert.equal(run.feedPasses.length, 1);
      assert.equal(run.feedPasses[0].stopped, "invalid_json");
      assert.equal(run.feedPasses[0].pages, 1);
    }
    const logged = JSON.stringify(run);
    assert.ok(!logged.includes(SECRET), logged);
    // A failed work document keeps no raw text either.
    for (const id of [1, 2, 3, 4, 5, 6, 7]) assert.ok(!JSON.stringify(await store.readWork(id)).includes(SECRET));
  }
});

test("refreshFailures keeps at most 10 entries; every failure still gets a coded error line", async () => {
  const store = createMemoryCatalogStore();
  const {token} = await store.acquire("2026-12-04T00:00:00.000Z");
  const ids = Array.from({length: 12}, (_, i) => 100 + i);
  await store.apply(token, [...ids.map(id => [workPath(id), {dueAt: PAST}]),
    [CONTROL, {token: null, leaseUntil: null, scanDone: true}]]);
  const source = {...failingSource(), show: async () => { throw coded("TMDB_TIMEOUT"); }};
  const run = await runCatalogJob({store, source, now: NOW});
  assert.equal(run.failed, 12);
  assert.deepEqual(run.refreshFailures, ids.slice(0, 10).map(id => ({id, code: "TMDB_TIMEOUT", phase: "show"})));
  assert.deepEqual(run.errors.filter(line => line.startsWith("Refresh failed")),
    ids.map(id => "Refresh failed for show " + id + " (TMDB_TIMEOUT)"));
  // The retry schedule is unchanged.
  assert.equal((await store.readWork(100)).failures, 1);
});

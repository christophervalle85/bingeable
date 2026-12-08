"use strict";

// Loads the real index.js with Firebase Admin and the logger replaced, then
// drives its exported functions: the deployed options, the request guard in
// front of both handlers, the aggregated rejection logs and the budget
// shutoff's Firestore writer. Nothing here talks to a network or emulator.

const assert = require("node:assert/strict");
const Module = require("node:module");
const path = require("node:path");
const test = require("node:test");
const {Message} = require("firebase-functions/v2/pubsub");
const {KILL_SWITCH_DOC} = require("../kill-switch");

const INDEX = path.join(__dirname, "..", "index.js");
const ENV = {
  APP_CHECK_APP_ID: "1:000000000000:ios:0000000000000000",
  BUDGET_ID: "budget-test",
  BILLING_ACCOUNT_ID: "000000-000000-000000",
  BUDGET_THRESHOLD_USD: "25",
  TMDB_API_KEY: "test-key",
  GCLOUD_PROJECT: "demo-bingeable",
  // emulators:exec sets this; outside the Functions emulator caller-identity
  // then refuses every request (tested below), so the other tests clear it.
  FIREBASE_AUTH_EMULATOR_HOST: undefined,
  FUNCTIONS_EMULATOR: undefined,
};

// A fake Admin Firestore holding documents by path. Only what index.js's
// protection path uses: doc().get() and runTransaction with get/set(merge).
function fakeFirestore() {
  const docs = new Map();
  const writes = [];
  const snapshot = docPath => ({exists: docs.has(docPath), data: () => (docs.has(docPath) ? {...docs.get(docPath)} : undefined)});
  const db = {
    docs, writes, reads: 0,
    doc: docPath => ({path: docPath, get: async () => { db.reads += 1; return snapshot(docPath); }}),
    collection: name => { throw new Error("unexpected collection " + name); },
    runTransaction: async fn => fn({
      get: async ref => snapshot(ref.path),
      set: (ref, data, options) => {
        writes.push({path: ref.path, data, options});
        docs.set(ref.path, options?.merge ? {...docs.get(ref.path), ...data} : data);
      },
    }),
  };
  return db;
}

// Requires a fresh copy of index.js with stubs for the modules it loads
// itself. Its own dependencies (handlers, guard, kill switch) are real.
function loadIndex({env = {}} = {}) {
  const db = fakeFirestore();
  const logs = [];
  const log = severity => (message, fields) => logs.push({severity, message, fields});
  const logger = {info: log("info"), warn: log("warn"), error: log("error"), debug: log("debug"), log: log("log")};
  const stubs = {
    "firebase-admin/app": {initializeApp: () => ({})},
    "firebase-admin/firestore": {getFirestore: () => db},
    "firebase-functions/logger": logger,
  };
  const saved = {};
  for (const [key, value] of Object.entries({...ENV, ...env})) {
    saved[key] = process.env[key];
    if (value === undefined) delete process.env[key];
    else process.env[key] = value;
  }
  // No network in these tests: the key-health probes would use global fetch.
  const originalFetch = globalThis.fetch;
  const fetches = [];
  globalThis.fetch = async url => {
    fetches.push(String(url));
    throw new Error("network disabled in tests");
  };
  const originalLoad = Module._load;
  Module._load = function load(request, parent, isMain) {
    if (parent?.filename === INDEX && Object.hasOwn(stubs, request)) return stubs[request];
    return originalLoad.call(this, request, parent, isMain);
  };
  let exported;
  try {
    delete require.cache[INDEX];
    exported = require(INDEX);
  } finally {
    Module._load = originalLoad;
    delete require.cache[INDEX];
  }
  const restore = () => {
    globalThis.fetch = originalFetch;
    for (const [key, value] of Object.entries(saved)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  };
  return {exported, db, logs, fetches, restore};
}

function response() {
  return {headers: {}, set(k, v) { this.headers[k] = v; return this; }, status(code) { this.code = code; return this; },
    json(body) { this.body = body; return this; }};
}

async function call(fn, body, headers = {}) {
  const req = {method: "POST", headers: {"content-type": "application/json", "x-forwarded-for": "198.51.100.20", ...headers},
    originalUrl: "/x", query: {}, body, socket: {remoteAddress: "169.254.1.1"}};
  const res = response();
  await fn(req, res);
  return res;
}

const detail = {kind: "detail", showID: 1399, region: "US"};
const search = {query: "lost"};

test("both catalog functions deploy with maxInstances 2 and concurrency 8; the budget handler is a Pub/Sub trigger", t => {
  const {exported, restore} = loadIndex();
  t.after(restore);
  for (const name of ["showDetail", "searchCatalog"]) {
    const endpoint = exported[name].__endpoint;
    assert.equal(endpoint.maxInstances, 2, name);
    assert.equal(endpoint.concurrency, 8, name);
    assert.deepEqual(endpoint.region, ["us-central1"], name);
    assert.deepEqual(endpoint.httpsTrigger.invoker, ["public"], name);
  }
  const budget = exported.catalogBudgetShutoff.__endpoint;
  assert.equal(budget.eventTrigger.eventType, "google.cloud.pubsub.topic.v1.messagePublished");
  assert.equal(budget.eventTrigger.eventFilters.topic, "catalog-budget-alerts");
  assert.equal(budget.eventTrigger.retry, true);
  assert.equal(budget.httpsTrigger, undefined);
  assert.deepEqual(budget.region, ["us-central1"]);
  assert.equal(budget.maxInstances, 1);
});

test("in enforce mode a request without tokens gets the shared 401 before its body is parsed (AC1)", async t => {
  const {exported, db, restore} = loadIndex({env: {CALLER_CHECK_MODE: undefined}});
  t.after(restore);
  for (const [fn, body] of [[exported.showDetail, detail], [exported.searchCatalog, search],
    [exported.showDetail, {kind: "nonsense"}], [exported.searchCatalog, {query: ""}]]) {
    const res = await call(fn, body);
    assert.equal(res.code, 401);
    assert.deepEqual(res.body, {error: "Unauthorized"});
    assert.equal(res.headers["Cache-Control"], "no-store");
  }
  // Method and size still come first.
  const wrong = response();
  await exported.showDetail({method: "GET", headers: {}, socket: {}}, wrong);
  assert.equal(wrong.code, 405);
  // One kill switch per instance (shared here, where both run in one process)
  // read once, and nothing else from Firestore.
  assert.equal(db.reads, 1);
});

test("the kill switch document turns both functions off with the existing 503 bodies (AC7)", async t => {
  const {exported, db, restore} = loadIndex({env: {CALLER_CHECK_MODE: "monitor"}});
  t.after(restore);
  db.docs.set(KILL_SWITCH_DOC, {showDetail: true, searchCatalog: true});
  const off = await call(exported.showDetail, detail);
  assert.equal(off.code, 503);
  assert.deepEqual(off.body, {error: "Show detail temporarily unavailable"});
  const searchOff = await call(exported.searchCatalog, search);
  assert.equal(searchOff.code, 503);
  assert.deepEqual(searchOff.body, {error: "Search temporarily unavailable"});
});

test("rejections are logged as one aggregated line per reason at most once a minute, without identifiers", async t => {
  t.mock.timers.enable({apis: ["Date"], now: Date.parse("2026-12-07T10:00:00Z")});
  const {exported, logs, fetches, restore} = loadIndex({env: {CALLER_CHECK_MODE: "enforce"}});
  t.after(restore);
  t.after(() => assert.deepEqual(fetches, [], "a test reached the network"));
  const secret = "eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiJ4In0.c2lnbmF0dXJl";
  for (let i = 0; i < 5; i++) {
    assert.equal((await call(exported.showDetail, detail, {"x-firebase-appcheck": secret,
      authorization: "Bearer " + secret})).code, 401);
  }
  assert.equal(logs.filter(l => l.message === "Catalog caller rejected").length, 0, "logged per request");
  t.mock.timers.tick(60_000);
  await call(exported.showDetail, detail);
  const rejected = logs.filter(l => l.message === "Catalog caller rejected");
  assert.deepEqual(rejected.map(l => l.fields), [{function: "showDetail", reason: "unauthorized", count: 6}]);
  assert.equal(rejected[0].severity, "warn");
  // The next minute reports only the change since.
  for (let i = 0; i < 2; i++) await call(exported.showDetail, detail);
  t.mock.timers.tick(60_000);
  await call(exported.showDetail, detail);
  assert.deepEqual(logs.filter(l => l.message === "Catalog caller rejected").map(l => l.fields.count), [6, 3]);
  // Nothing logged carries a token, an address or a header value.
  const text = JSON.stringify(logs);
  assert.equal(text.includes(secret), false);
  assert.equal(text.includes("198.51.100.20"), false);
  assert.deepEqual(logs.find(l => l.message === "Catalog caller check mode").fields, {mode: "enforce"});
});

test("monitor mode serves unverified callers and logs only an aggregated unverified count", async t => {
  t.mock.timers.enable({apis: ["Date"], now: Date.parse("2026-12-07T10:00:00Z")});
  const {exported, db, logs, restore} = loadIndex({env: {CALLER_CHECK_MODE: "monitor"}});
  t.after(restore);
  // The guard lets the request through; the fake database has no catalog
  // collections, so the handler then fails closed with its own 503.
  const res = await call(exported.searchCatalog, search);
  assert.equal(res.code, 503);
  assert.deepEqual(res.body, {error: "Search temporarily unavailable"});
  t.mock.timers.tick(60_000);
  await call(exported.searchCatalog, search);
  assert.deepEqual(logs.filter(l => l.message === "Catalog caller unverified").map(l => l.fields),
    [{function: "searchCatalog", count: 2}]);
  assert.equal(logs.filter(l => l.message === "Catalog caller rejected").length, 0);
  assert.equal(db.writes.length, 0);
});

test("an Auth emulator host outside the Functions emulator refuses every caller, even in monitor mode", async t => {
  const {exported, restore} = loadIndex({env: {CALLER_CHECK_MODE: "monitor", FIREBASE_AUTH_EMULATOR_HOST: "127.0.0.1:9099"}});
  t.after(restore);
  const res = await call(exported.showDetail, detail);
  assert.equal(res.code, 401);
  assert.deepEqual(res.body, {error: "Unauthorized"});
});

// ---- Budget shutoff ----------------------------------------------------------

const NOW = Date.parse("2026-12-07T10:00:00Z");
const INTERVAL = "2026-12-01T08:00:00Z";
const event = (data, attributes = {budgetId: ENV.BUDGET_ID, billingAccountId: ENV.BILLING_ACCOUNT_ID,
  schemaVersion: "1.0"}) =>
  ({data: {message: new Message({data: Buffer.from(JSON.stringify({currencyCode: "USD", ...data})).toString("base64"),
    attributes})}});

test("a budget message over the threshold merges both switches on with the trip details (AC8)", async t => {
  t.mock.timers.enable({apis: ["Date"], now: NOW});
  const {exported, db, logs, restore} = loadIndex();
  t.after(restore);
  db.docs.set(KILL_SWITCH_DOC, {operatorNote: "keep me"});
  await exported.catalogBudgetShutoff.run(event({costAmount: 25.01, costIntervalStart: INTERVAL, budgetAmount: 50,
    currencyCode: "USD"}));
  assert.deepEqual(db.writes.map(w => [w.path, w.options]), [[KILL_SWITCH_DOC, {merge: true}]]);
  assert.deepEqual(db.docs.get(KILL_SWITCH_DOC), {operatorNote: "keep me", showDetail: true, searchCatalog: true,
    trippedAt: new Date(NOW), trippedCostAmount: 25.01, trippedInterval: INTERVAL});
  const tripped = logs.find(l => l.message === "Catalog kill switch tripped by budget");
  assert.deepEqual(tripped.fields, {reason: null, costAmount: 25.01, costIntervalStart: INTERVAL});
  // A duplicate keeps the first trip.
  await exported.catalogBudgetShutoff.run(event({costAmount: 26, costIntervalStart: INTERVAL}));
  assert.equal(db.writes.length, 1);
  assert.deepEqual(logs.at(-1).fields, {reason: "already_tripped", costAmount: 26, costIntervalStart: INTERVAL});
});

test("an operator's clearedForInterval sticks for that month, matched as an instant, and is logged", async t => {
  t.mock.timers.enable({apis: ["Date"], now: NOW});
  const {exported, db, logs, restore} = loadIndex();
  t.after(restore);
  db.docs.set(KILL_SWITCH_DOC, {showDetail: false, searchCatalog: false, clearedForInterval: "2026-12-01T08:00:00.000Z"});
  await exported.catalogBudgetShutoff.run(event({costAmount: 90, costIntervalStart: INTERVAL}));
  assert.equal(db.writes.length, 0);
  assert.deepEqual(db.docs.get(KILL_SWITCH_DOC).showDetail, false);
  assert.deepEqual(logs.at(-1), {severity: "info", message: "Catalog kill switch left as is",
    fields: {reason: "cleared_for_interval", costAmount: 90, costIntervalStart: INTERVAL}});
});

test("under-threshold, other-budget and malformed messages never write, and are logged with their interval", async t => {
  t.mock.timers.enable({apis: ["Date"], now: NOW});
  const {exported, db, logs, restore} = loadIndex();
  t.after(restore);
  db.docs.set(KILL_SWITCH_DOC, {showDetail: true, searchCatalog: true});
  await exported.catalogBudgetShutoff.run(event({costAmount: 24.99, costIntervalStart: INTERVAL}));
  await exported.catalogBudgetShutoff.run(event({costAmount: 99, costIntervalStart: INTERVAL},
    {budgetId: "someone-else", billingAccountId: ENV.BILLING_ACCOUNT_ID}));
  await exported.catalogBudgetShutoff.run({data: {message: new Message({data: Buffer.from("not json").toString("base64"),
    attributes: {budgetId: ENV.BUDGET_ID, billingAccountId: ENV.BILLING_ACCOUNT_ID}})}});
  assert.equal(db.writes.length, 0);
  // Nothing ever clears a switch.
  assert.deepEqual(db.docs.get(KILL_SWITCH_DOC), {showDetail: true, searchCatalog: true});
  assert.deepEqual(logs.filter(l => l.message === "Catalog budget notification ignored").map(l => l.fields), [
    {reason: "below_threshold", costAmount: 24.99, costIntervalStart: INTERVAL},
    {reason: "other_budget", costAmount: null, costIntervalStart: INTERVAL},
    {reason: "malformed", costAmount: null, costIntervalStart: null},
  ]);
});

test("a failing Firestore write rejects, so Pub/Sub retries the message", async t => {
  t.mock.timers.enable({apis: ["Date"], now: NOW});
  const {exported, db, restore} = loadIndex();
  t.after(restore);
  db.runTransaction = async () => { throw Object.assign(new Error("unavailable"), {code: 14}); };
  await assert.rejects(exported.catalogBudgetShutoff.run(event({costAmount: 30, costIntervalStart: INTERVAL})),
    /unavailable/);
});

test("a clear with clearedAtCost re-arms the switch one threshold later (index wiring)", async t => {
  t.mock.timers.enable({apis: ["Date"], now: NOW});
  const {exported, db, logs, restore} = loadIndex();
  t.after(restore);
  db.docs.set(KILL_SWITCH_DOC, {showDetail: false, searchCatalog: false, clearedForInterval: INTERVAL, clearedAtCost: 40});
  await exported.catalogBudgetShutoff.run(event({costAmount: 64.99, costIntervalStart: INTERVAL}));
  assert.equal(db.writes.length, 0);
  await exported.catalogBudgetShutoff.run(event({costAmount: 65, costIntervalStart: INTERVAL}));
  assert.equal(db.docs.get(KILL_SWITCH_DOC).showDetail, true);
  assert.deepEqual(logs.find(l => l.message === "Catalog kill switch tripped by budget").fields,
    {reason: "rearmed", costAmount: 65, costIntervalStart: INTERVAL});
});

test("messages in another currency are ignored; the first per instance is an error, later ones info", async t => {
  t.mock.timers.enable({apis: ["Date"], now: NOW});
  const ignored = logs => logs.filter(l => l.message === "Catalog budget notification ignored")
    .map(l => [l.severity, l.fields.reason]);
  const first = loadIndex();
  try {
    // An under-threshold USD message first: its info log must not use up the
    // one error reserved for another currency.
    await first.exported.catalogBudgetShutoff.run(event({costAmount: 1, costIntervalStart: INTERVAL}));
    for (const currencyCode of ["EUR", undefined, null]) {
      await first.exported.catalogBudgetShutoff.run(event({costAmount: 500, costIntervalStart: INTERVAL, currencyCode}));
    }
    assert.equal(first.db.writes.length, 0);
    assert.deepEqual(ignored(first.logs).slice(1), [
      ["error", "other_currency"], ["info", "other_currency"], ["info", "other_currency"]]);
    assert.equal(ignored(first.logs)[0][0], "info");
  } finally {
    first.restore();
  }
  // A new instance reports its first one again.
  const second = loadIndex();
  try {
    await second.exported.catalogBudgetShutoff.run(event({costAmount: 500, costIntervalStart: INTERVAL, currencyCode: "GBP"}));
    assert.deepEqual(ignored(second.logs), [["error", "other_currency"]]);
  } finally {
    second.restore();
  }
});

test("a misconfigured budget handler logs one error and acknowledges every message", async t => {
  for (const env of [{BUDGET_ID: ""}, {BILLING_ACCOUNT_ID: undefined}, {BUDGET_THRESHOLD_USD: "0"},
    {BUDGET_THRESHOLD_USD: "not a number"}]) {
    const {exported, db, logs, restore} = loadIndex({env});
    try {
      for (let i = 0; i < 3; i++) {
        // Resolves (acknowledged), never rejects (which would retry forever).
        await exported.catalogBudgetShutoff.run(event({costAmount: 500, costIntervalStart: new Date().toISOString()}));
      }
      assert.equal(db.writes.length, 0, JSON.stringify(env));
      const errors = logs.filter(l => l.severity === "error");
      assert.equal(errors.length, 1, JSON.stringify(env));
      assert.equal(errors[0].message, "Catalog budget shutoff misconfigured; notifications are acknowledged and ignored");
      // The problem names the setting, never a value.
      assert.match(errors[0].fields.problem, /^createBudgetShutoff needs /);
      assert.equal(JSON.stringify(errors).includes(ENV.BILLING_ACCOUNT_ID), false);
    } finally {
      restore();
    }
  }
});

// ---- Scheduled catalog run: every 6 hours, only 12:00 UTC outside development ----

const slotEvent = hour => ({scheduleTime: `2026-12-07T${String(hour).padStart(2, "0")}:00:00Z`, jobName: "catalog"});
const tmdbFetches = fetches => fetches.filter(url => url.startsWith("https://api.themoviedb.org/"));

test("outside development, the 00:00, 06:00 and 18:00 runs return before any Firestore or TMDB access", async t => {
  // A production project, and an unresolved project ID, behave the same.
  for (const project of [{GCLOUD_PROJECT: "bingeable-prod"}, {GCLOUD_PROJECT: undefined, FIREBASE_CONFIG: undefined}]) {
    // With a valid limit, a run that got past the gate would reach Firestore.
    const env = {...project, CATALOG_SYNC_LIMIT: "30"};
    const {exported, db, logs, fetches, restore} = loadIndex({env});
    t.after(restore);
    for (const hour of [0, 6, 18]) {
      await exported.syncCatalogScheduled.run(slotEvent(hour));
    }
    assert.equal(db.reads, 0, JSON.stringify(env));
    assert.deepEqual(db.writes, [], JSON.stringify(env));
    assert.deepEqual(tmdbFetches(fetches), [], JSON.stringify(env));
    const skipped = logs.filter(log => log.message === "Catalog run skipped outside the daily slot");
    assert.deepEqual(skipped.map(log => log.fields), [{slotHour: 0}, {slotHour: 6}, {slotHour: 18}]);
    restore();
  }
});

test("the 12:00 UTC run proceeds outside development, and development proceeds at every slot", async t => {
  const runs = [["bingeable-prod", 12], [undefined, 12], ["bingeable-b8e5e", 6], ["bingeable-b8e5e", 18]];
  for (const [project, hour] of runs) {
    // Params are not loaded from .env files here, so the run's limit is set directly.
    const {exported, db, logs, fetches, restore} = loadIndex({env: {GCLOUD_PROJECT: project, FIREBASE_CONFIG: undefined,
      CATALOG_SYNC_LIMIT: "30"}});
    t.after(restore);
    // The fake Firestore and the disabled network make the run fail after the
    // gate; reaching the lease transaction and TMDB proves it was let through.
    await exported.syncCatalogScheduled.run(slotEvent(hour)).catch(() => {});
    assert.ok(db.writes.length > 0, project + " " + hour);
    assert.ok(tmdbFetches(fetches).length > 0, project + " " + hour);
    assert.ok(!logs.some(log => log.message === "Catalog run skipped outside the daily slot"), project + " " + hour);
    restore();
  }
});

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
// protection path and the shared TMDB pause use: doc().get() and
// runTransaction with get/set(merge).
function fakeFirestore() {
  const docs = new Map();
  const writes = [];
  const snapshot = docPath => ({exists: docs.has(docPath), data: () => (docs.has(docPath) ? {...docs.get(docPath)} : undefined)});
  const db = {
    docs, writes, reads: 0,
    doc: docPath => ({path: docPath, get: async () => { db.reads += 1; return snapshot(docPath); }}),
    collection: name => {
      if (name !== "catalogDetailBudgets") throw new Error("unexpected collection " + name);
      return {doc: id => db.doc(name + "/" + id)};
    },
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

// With `recordCatalog`, index.js gets recording wrappers for the catalog
// source and job. The source is the real one (so its budget is validated) over
// a fetch that never reaches the network: it fails, or with `throttle` answers
// HTTP 429. The job validates its options with the real runCatalogJob against
// a store that never grants the lease; with `throttle` it then makes one
// request through the source it was given. It returns a fixed report, so the
// run touches neither Firestore nor TMDB. `calls.created` holds each source
// returned, so a test can tell which one the job got.
const RECORDED_REPORT = Object.freeze({attempted: 0, published: 0, deferred: 0, failed: 0, errors: []});
// `report` replaces the fixed report; `fail` is thrown after the job's checks.
function catalogRecorder({throttle = false, report = RECORDED_REPORT, fail = null} = {}) {
  const realSource = require("../catalog-source");
  const realJob = require("../catalog-job");
  const calls = {sources: [], created: [], jobs: []};
  const offline = async () => {
    if (throttle) return new Response("{}", {status: 429});
    throw new Error("network disabled in tests");
  };
  return {
    calls,
    "./catalog-source": {...realSource, createCatalogSource: options => {
      const {apiKey, ...recorded} = options;
      calls.sources.push(recorded);
      const source = realSource.createCatalogSource({...options, fetchImpl: offline});
      calls.created.push(source);
      return source;
    }},
    "./catalog-job": {...realJob, runCatalogJob: async options => {
      const {store, ...recorded} = options;
      calls.jobs.push(recorded);
      await realJob.runCatalogJob({...options, store: {acquire: async () => null}});
      if (throttle) await assert.rejects(options.source.show(1), {status: 429});
      if (fail) throw fail;
      return structuredClone(report);
    }},
  };
}

// Requires a fresh copy of index.js with stubs for the modules it loads
// itself. Its own dependencies (handlers, guard, kill switch) are real.
// `recordCatalog` is true or the recorder's options. `extraStubs` replaces
// further modules index.js loads.
function loadIndex({env = {}, recordCatalog = false, extraStubs = {}} = {}) {
  const db = fakeFirestore();
  const logs = [];
  const log = severity => (message, fields) => logs.push({severity, message, fields});
  const logger = {info: log("info"), warn: log("warn"), error: log("error"), debug: log("debug"), log: log("log")};
  const recorder = recordCatalog ? catalogRecorder(recordCatalog === true ? {} : recordCatalog) : null;
  const stubs = {
    "firebase-admin/app": {initializeApp: () => ({})},
    "firebase-admin/firestore": {getFirestore: () => db},
    "firebase-functions/logger": logger,
    ...(recorder ? {"./catalog-source": recorder["./catalog-source"], "./catalog-job": recorder["./catalog-job"]} : {}),
    ...extraStubs,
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
  return {exported, db, logs, fetches, restore, catalog: recorder?.calls};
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

test("recommendations over their own limit are counted in the aggregated line, and show pages aren't refused", async t => {
  t.mock.timers.enable({apis: ["Date"], now: Date.parse("2026-12-07T10:00:00Z")});
  const {exported, logs, restore} = loadIndex({env: {CALLER_CHECK_MODE: "monitor"}});
  t.after(restore);
  // The fake database has no detail collections, so an admitted request ends in a 503.
  const recommendations = {kind: "recommendations", showID: 1399};
  const codes = [];
  for (let i = 0; i < 6; i++) codes.push((await call(exported.showDetail, recommendations)).code);
  assert.deepEqual(codes, [503, 503, 503, 503, 429, 429]);
  assert.equal((await call(exported.showDetail, detail)).code, 503);
  t.mock.timers.tick(60_000);
  await call(exported.showDetail, detail);
  assert.deepEqual(logs.filter(l => l.message === "Catalog caller rejected").map(l => l.fields),
    [{function: "showDetail", reason: "recommendations", count: 2}]);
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

// ---- Scheduled catalog run: every 6 hours, only 12:00 UTC in an unknown project ----

const slotEvent = hour => ({scheduleTime: `2026-12-07T${String(hour).padStart(2, "0")}:00:00Z`, jobName: "catalog"});
const tmdbFetches = fetches => fetches.filter(url => url.startsWith("https://api.themoviedb.org/"));

test("in an unknown project, the 00:00, 06:00 and 18:00 runs return before any Firestore or TMDB access", async t => {
  for (const project of [{GCLOUD_PROJECT: "bingeable-prod2"}, {GCLOUD_PROJECT: undefined, FIREBASE_CONFIG: undefined}]) {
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
    const skipped = logs.filter(log => log.message === "Catalog run skipped outside this project's slots");
    assert.deepEqual(skipped.map(log => log.fields), [{slotHour: 0}, {slotHour: 6}, {slotHour: 18}]);
    restore();
  }
});

test("development and production run at every slot, and an unknown project at 12:00 UTC", async t => {
  const runs = [[undefined, 12], ...[0, 6, 12, 18].flatMap(hour => [["bingeable-prod", hour], ["bingeable-b8e5e", hour]])];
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
    assert.ok(!logs.some(log => log.message === "Catalog run skipped outside this project's slots"), project + " " + hour);
    restore();
  }
});

// ---- Per-run caps in the run log ---------------------------------------------

const runLog = logs => logs.find(log => log.message === "Catalog readiness run completed");

// Loads index.js for one project with the catalog recorder, runs one slot and
// returns the source and job options it used, the logs, and the error if the
// run threw.
async function scheduledRun(t, env, hour = 12, recorder = {}) {
  const loaded = loadIndex({env: {FIREBASE_CONFIG: undefined, DISCOVER_VERIFICATION_CAMPAIGN: undefined, ...env},
    recordCatalog: recorder});
  t.after(loaded.restore);
  let error = null;
  try {
    await loaded.exported.syncCatalogScheduled.run(slotEvent(hour));
  } catch (thrown) {
    error = thrown;
  } finally {
    loaded.restore();
  }
  return {...loaded, error};
}

function assertRun({catalog, logs, fetches, error}, {titleLimit, requestLimit, throttled = false, requests = 0}, label) {
  assert.equal(error, null, label);
  assert.deepEqual(catalog.sources.map(options => options.requestLimit), [requestLimit], label);
  assert.deepEqual(catalog.jobs.map(options => options.titleLimit), [titleLimit], label);
  // The job runs on the very source built with that budget.
  assert.equal(catalog.created.length, 1, label);
  assert.equal(catalog.jobs[0].source, catalog.created[0], label + ": the job got another source");
  const report = runLog(logs)?.fields;
  assert.ok(report, label + ": no run report");
  assert.equal(report.titleLimit, titleLimit, label);
  assert.equal(report.requestLimit, requestLimit, label);
  assert.ok(Number.isSafeInteger(report.durationMs) && report.durationMs >= 0, label + ": " + report.durationMs);
  assert.equal(report.tmdbThrottled, throttled, label);
  assert.equal(report.tmdbRequests, requests, label);
  // The job's own report keys are passed through unchanged.
  for (const [key, value] of Object.entries(RECORDED_REPORT)) assert.deepEqual(report[key], value, label + " " + key);
  assert.deepEqual(tmdbFetches(fetches), [], label);
}

test("AC2: development with CATALOG_SYNC_LIMIT=500 runs 60 shows and 200 requests and logs both", async t => {
  for (const hour of [6, 12]) {
    const run = await scheduledRun(t, {GCLOUD_PROJECT: "bingeable-b8e5e", CATALOG_SYNC_LIMIT: "500"}, hour);
    assertRun(run, {titleLimit: 60, requestLimit: 200}, "dev " + hour);
  }
});

test("AC2: a run TMDB throttles is logged with tmdbThrottled true and the request it made", async t => {
  for (const [project, caps] of [["bingeable-b8e5e", {titleLimit: 60, requestLimit: 200}],
    ["bingeable-prod", {titleLimit: 60, requestLimit: 200}]]) {
    const before = Date.now();
    const run = await scheduledRun(t, {GCLOUD_PROJECT: project, CATALOG_SYNC_LIMIT: "500"}, 12, {throttle: true});
    assertRun(run, {...caps, throttled: true, requests: 1}, project + " throttled");
    assert.equal(run.catalog.created[0].remainingRequests, 0, project);
    // The pause Search and Show Detail obey is open for 10 minutes.
    assert.deepEqual(run.db.writes.map(write => write.path), ["catalogDetailBudgets/breaker"], project);
    const {retryAt} = run.db.docs.get("catalogDetailBudgets/breaker");
    assert.ok(retryAt >= before + 600000 && retryAt <= Date.now() + 600000, project);
    assert.ok(run.logs.some(log => log.message === "Catalog job opened the shared TMDB pause"), project);
  }
});

test("a run TMDB doesn't throttle leaves the shared pause alone", async t => {
  const run = await scheduledRun(t, {GCLOUD_PROJECT: "bingeable-prod"});
  assert.equal(run.error, null);
  assert.deepEqual(run.db.writes, []);
});

test("a pause that can't be opened is logged with a code only, and the run still finishes", async t => {
  const detailStore = require("../show-detail-store");
  const loaded = loadIndex({env: {GCLOUD_PROJECT: "bingeable-prod", FIREBASE_CONFIG: undefined}, recordCatalog: {throttle: true},
    extraStubs: {"./show-detail-store": {...detailStore, tripTMDBBreaker: async () => {
      throw Object.assign(new Error("secret detail"), {code: 14});
    }}}});
  t.after(loaded.restore);
  await loaded.exported.syncCatalogScheduled.run(slotEvent(12));
  loaded.restore();
  const failure = loaded.logs.find(log => log.message === "Catalog job could not open the shared TMDB pause");
  assert.deepEqual([failure?.severity, failure?.fields], ["error", {code: 14}]);
  assert.equal(JSON.stringify(loaded.logs).includes("secret detail"), false);
  assert.equal(runLog(loaded.logs)?.fields.tmdbThrottled, true);
});

// ---- Run health decides the log severity --------------------------------------

const DEV_RUN = {GCLOUD_PROJECT: "bingeable-b8e5e", CATALOG_SYNC_LIMIT: "500"};
const runLogs = logs => logs.filter(log => log.message.startsWith("Catalog readiness run"));

test("a run whose only news is a parked show still gone logs at info with an ok health", async t => {
  const report = {...RECORDED_REPORT, attempted: 1, parked: 1, unchanged: 0, outOfBudget: 0,
    parking: {newlyParked: 0, unparked: 0}, refreshFailures: [], errors: []};
  const run = await scheduledRun(t, DEV_RUN, 12, {report});
  assert.equal(run.error, null);
  const [log] = runLogs(run.logs);
  assert.deepEqual([log.severity, log.message], ["info", "Catalog readiness run completed"]);
  assert.deepEqual(log.fields.health, {status: "ok", reasons: []});
  assert.equal(log.fields.parked, 1);
});

test("a refresh failure or a failed count logs the follow-up warning with its reasons", async t => {
  const errors = ["Refresh failed for show 42 (HTTP_404)", "Overdue count unavailable"];
  const run = await scheduledRun(t, DEV_RUN, 12, {report: {...RECORDED_REPORT, attempted: 1, failed: 1, errors}});
  const [log] = runLogs(run.logs);
  assert.deepEqual([log.severity, log.message], ["warn", "Catalog readiness run requires follow-up"]);
  assert.deepEqual(log.fields.health, {status: "degraded", reasons: ["refresh_failed", "count_failed"]});
  assert.deepEqual(log.fields.errors, errors);
});

test("a run that throws logs one error with a code, never the message, and still throws", async t => {
  for (const [fail, reason] of [[new Error("Catalog worker lease lost"), "lease_lost"],
    [new Error("request to https://api.example/?api_key=secret failed"), "run_threw"]]) {
    const run = await scheduledRun(t, DEV_RUN, 12, {fail});
    assert.equal(run.error, fail, reason);
    const logs = runLogs(run.logs);
    assert.equal(logs.length, 1, reason);
    assert.deepEqual([logs[0].severity, logs[0].message], ["error", "Catalog readiness run failed"], reason);
    assert.deepEqual(logs[0].fields.health, {status: "failed", reasons: [reason]}, reason);
    assert.ok(!JSON.stringify(logs[0].fields).includes("secret"), reason);
    assert.equal(logs[0].fields.titleLimit, 60, reason);
  }
});

test("AC2: development with CATALOG_SYNC_LIMIT=30 runs 30 shows with 200 requests (the .env lowers shows only)", async t => {
  const run = await scheduledRun(t, {GCLOUD_PROJECT: "bingeable-b8e5e", CATALOG_SYNC_LIMIT: "30"});
  assertRun(run, {titleLimit: 30, requestLimit: 200}, "dev 30");
});

test("production runs 60 shows and 200 requests whatever CATALOG_SYNC_LIMIT says", async t => {
  for (const limit of ["500", "30", "0", undefined]) {
    const run = await scheduledRun(t, {GCLOUD_PROJECT: "bingeable-prod", CATALOG_SYNC_LIMIT: limit}, 18);
    assertRun(run, {titleLimit: 60, requestLimit: 200}, "prod " + limit);
  }
});

// Every development switch, as the shared settings file could set them.
const DEV_SWITCHES = ["CATALOG_GENRE_INTAKE", "DETAIL_CHANGE_INVALIDATION", "CATALOG_FEED_MEASURE", "CATALOG_SHOW_EVIDENCE",
  "CATALOG_CONTINUE_VISIBLE"];
const switches = value => Object.fromEntries(DEV_SWITCHES.map(name => [name, value]));

test("development switches change nothing in production or an unknown project", async t => {
  const production = {titleLimit: 60, publishBrowse: true, admissionThreshold: 950, genreIntake: false,
    detailChangeInvalidation: true, feedMeasure: false, showEvidence: true, continueVisible: true};
  const closed = {titleLimit: 30, publishBrowse: false, admissionThreshold: 0, genreIntake: false,
    detailChangeInvalidation: false, feedMeasure: false, showEvidence: false, continueVisible: false};
  const realSearchStore = require("../search-store");
  const realDetailStore = require("../show-detail-store");
  const {projectSettings} = require("../catalog-projects");
  for (const [project, expected, searchAdds] of [["bingeable-prod", production, 0], ["bingeable-prod2", closed, 0],
    [undefined, closed, 0]]) {
    for (const env of [switches("true"), switches("false"), switches(undefined),
      {...switches("true"), DISCOVER_VERIFICATION_CAMPAIGN: "discover-20261204-18-v1", CATALOG_SYNC_LIMIT: "1"}]) {
      const label = project + " " + JSON.stringify(env);
      const run = await scheduledRun(t, {GCLOUD_PROJECT: project, ...env});
      assert.equal(run.error, null, label);
      assert.equal(run.catalog.jobs.length, 1, label);
      const {source, now, ...options} = run.catalog.jobs[0];
      assert.deepEqual(options, expected, label);

      // The stores behind Search and Show Detail, built on the first request.
      const stores = {};
      const {exported, restore} = loadIndex({env: {GCLOUD_PROJECT: project, FIREBASE_CONFIG: undefined,
        CALLER_CHECK_MODE: "monitor", ...env}, extraStubs: {
        "./search-store": {...realSearchStore, createSearchStore: (db, given) => {
          stores.search = given;
          return realSearchStore.createSearchStore(db, given);
        }},
        "./show-detail-store": {...realDetailStore, createShowDetailStore: (db, given) => {
          stores.detail = given;
          return realDetailStore.createShowDetailStore(db, given);
        }}}});
      t.after(restore);
      await call(exported.searchCatalog, search);
      await call(exported.showDetail, detail);
      restore();
      assert.equal(stores.search.admissionThreshold, searchAdds, label);
      assert.equal(stores.search.showEvidence, expected.showEvidence, label);
      assert.equal(stores.detail.showEvidence, expected.showEvidence, label);
      assert.equal(stores.search.limits, projectSettings(project).searchLimits, label);
      assert.equal(stores.detail.limits, projectSettings(project).detailLimits, label);
    }
  }
});

test("development still follows each switch", async t => {
  for (const value of [true, false]) {
    const run = await scheduledRun(t, {GCLOUD_PROJECT: "bingeable-b8e5e", CATALOG_SYNC_LIMIT: "500", ...switches(String(value))});
    const {source, now, ...options} = run.catalog.jobs[0];
    assert.deepEqual(options, {titleLimit: 60, publishBrowse: true, admissionThreshold: 950, genreIntake: value,
      detailChangeInvalidation: value, feedMeasure: value, showEvidence: value, continueVisible: value});
  }
});

test("a full catalog is logged with its counts and how many shows were refused", async t => {
  const admissions = {admitted: 0, refused: 3, skippedReason: "catalog_full", workCount: 950, showCount: 948};
  const run = await scheduledRun(t, {GCLOUD_PROJECT: "bingeable-prod"}, 12, {report: {...RECORDED_REPORT, admissions}});
  assert.deepEqual(runLog(run.logs).fields.admissions, admissions);
  const warning = run.logs.find(log => log.message === "Catalog is nearing its size limit");
  assert.deepEqual([warning?.severity, warning?.fields],
    ["warn", {workCount: 950, showCount: 948, refused: 3, admissionThreshold: 950}]);
});

test("AC2: an unresolved project at 12:00 keeps 30 shows and 100 requests", async t => {
  for (const env of [{GCLOUD_PROJECT: undefined}, {GCLOUD_PROJECT: undefined, FIREBASE_CONFIG: "/path/to/config.json"}]) {
    const run = await scheduledRun(t, {...env, CATALOG_SYNC_LIMIT: "500"});
    assertRun(run, {titleLimit: 30, requestLimit: 100}, JSON.stringify(env));
    const warning = run.logs.find(log => log.message === "Project has no catalog settings; using the closed ones");
    assert.deepEqual([warning?.severity, warning?.fields], ["warn", {projectResolved: false}]);
  }
});

test("AC2: with a verification campaign set in development, the regular job isn't called", async t => {
  // Both take the campaign path. The known campaign builds its one source with
  // its own 100-request budget (never the regular run's 200), its refreshes
  // fail offline, and its Discover publish fails against the fake Firestore.
  // An unknown campaign is refused before any source is built.
  const cases = [
    ["discover-20261204-18-v1", [100], "Campaign Discover page unavailable"],
    ["not-a-campaign", [], "Unknown development verification campaign"],
  ];
  for (const [campaign, budgets, message] of cases) {
    const run = await scheduledRun(t, {GCLOUD_PROJECT: "bingeable-b8e5e", CATALOG_SYNC_LIMIT: "500",
      DISCOVER_VERIFICATION_CAMPAIGN: campaign}, 18);
    assert.deepEqual(run.catalog.jobs, [], campaign);
    assert.equal(runLog(run.logs), undefined, campaign);
    assert.deepEqual(run.catalog.sources.map(options => options.requestLimit), budgets, campaign);
    assert.equal(run.error?.message, message, campaign);
  }
});

test("CATALOG_FEED_MEASURE reaches the job only in development, and defaults to false", async t => {
  const runs = [
    ["bingeable-b8e5e", "true", 18, true],
    ["bingeable-b8e5e", "false", 18, false],
    ["bingeable-b8e5e", undefined, 18, false],
    ["bingeable-prod", "true", 12, false],
    [undefined, "true", 12, false],
  ];
  for (const [project, value, hour, expected] of runs) {
    const run = await scheduledRun(t, {GCLOUD_PROJECT: project, CATALOG_SYNC_LIMIT: "30", CATALOG_FEED_MEASURE: value}, hour);
    const label = project + " " + value;
    assert.equal(run.error, null, label);
    // The real runCatalogJob validated the option as a boolean.
    assert.deepEqual(run.catalog.jobs.map(options => options.feedMeasure), [expected], label);
  }
  const param = require("firebase-functions/params").declaredParams.find(declared => declared.name === "CATALOG_FEED_MEASURE");
  assert.equal(param?.options?.default, false);
});

test("CATALOG_SHOW_EVIDENCE reaches the job, the search store and the detail store alike in development, and defaults to false", async t => {
  const runs = [
    ["bingeable-b8e5e", "true", 18, true],
    ["bingeable-b8e5e", "false", 18, false],
    ["bingeable-b8e5e", undefined, 18, false],
    [undefined, "true", 12, false],
  ];
  const realSearchStore = require("../search-store");
  const realDetailStore = require("../show-detail-store");
  for (const [project, value, hour, expected] of runs) {
    const env = {GCLOUD_PROJECT: project, CATALOG_SYNC_LIMIT: "30", CATALOG_SHOW_EVIDENCE: value};
    const run = await scheduledRun(t, env, hour);
    const label = project + " " + value;
    assert.equal(run.error, null, label);
    // The real runCatalogJob validated the option as a boolean.
    assert.deepEqual(run.catalog.jobs.map(options => options.showEvidence), [expected], label);
    // The other switches are not affected by this one.
    assert.deepEqual(run.catalog.jobs.map(options => options.feedMeasure), [false], label);

    // Search and Show Detail build theirs on the first request, with the real factory's validation.
    const stores = [];
    const detailStores = [];
    const {exported, restore} = loadIndex({env: {FIREBASE_CONFIG: undefined, CALLER_CHECK_MODE: "monitor", ...env},
      extraStubs: {"./search-store": {...realSearchStore, createSearchStore: (db, options) => {
        stores.push(options);
        return realSearchStore.createSearchStore(db, options);
      }}, "./show-detail-store": {...realDetailStore, createShowDetailStore: (db, options) => {
        detailStores.push(options);
        return realDetailStore.createShowDetailStore(db, options);
      }}}});
    t.after(restore);
    await call(exported.searchCatalog, search);
    await call(exported.searchCatalog, search);
    await call(exported.showDetail, detail);
    restore();
    assert.deepEqual(stores.map(options => options.showEvidence), [expected], label);
    assert.deepEqual(detailStores.map(options => options.showEvidence), [expected], label);
  }
  const param = require("firebase-functions/params").declaredParams.find(declared => declared.name === "CATALOG_SHOW_EVIDENCE");
  assert.equal(param?.options?.default, false);
});

test("in development, visible continuation requires per-show evidence and an explicit opt-in", async t => {
  for (const [project, evidence, enabled, expected] of [
    ["bingeable-b8e5e", "true", "true", true],
    ["bingeable-b8e5e", "true", undefined, false],
    ["bingeable-b8e5e", "true", "false", false],
    ["bingeable-b8e5e", "false", "true", false],
    [undefined, "true", "true", false],
  ]) {
    const run = await scheduledRun(t, {GCLOUD_PROJECT: project, CATALOG_SYNC_LIMIT: "30", CATALOG_SHOW_EVIDENCE: evidence,
      CATALOG_CONTINUE_VISIBLE: enabled}, 12);
    assert.equal(run.error, null);
    assert.deepEqual(run.catalog.jobs.map(job => job.continueVisible), [expected]);
  }
  const param = require("firebase-functions/params").declaredParams.find(p => p.name === "CATALOG_CONTINUE_VISIBLE");
  assert.equal(param?.options?.default, false);
});

test("the catalog job refuses a showEvidence that is not a boolean", async () => {
  const {runCatalogJob} = require("../catalog-job");
  for (const showEvidence of ["true", 1, null]) {
    await assert.rejects(runCatalogJob({store: {acquire: async () => assert.fail("no lease is taken")}, source: {},
      admissionThreshold: 950, showEvidence}), /showEvidence must be a boolean/);
  }
});

test("CATALOG_SYNC_LIMIT defaults to 60 at deploy, the development show cap", t => {
  const {restore} = loadIndex();
  t.after(restore);
  const param = require("firebase-functions/params").declaredParams.find(declared => declared.name === "CATALOG_SYNC_LIMIT");
  assert.equal(param?.options?.default, 60);
});

test("AC13: the startup log names the search limits profile and the shard count", () => {
  for (const [env, profile] of [[{GCLOUD_PROJECT: "bingeable-b8e5e"}, "development"],
    [{GCLOUD_PROJECT: "bingeable-prod"}, "production"], [{GCLOUD_PROJECT: "demo-bingeable"}, "closed"],
    [{GCLOUD_PROJECT: undefined}, "closed"]]) {
    const {logs, restore} = loadIndex({env});
    restore();
    const lines = logs.filter(l => l.message === "Search limits");
    assert.deepEqual(lines.map(l => [l.severity, l.fields]), [["info", {profile, shards: 10}]], JSON.stringify(env));
  }
});

test("AC24: searchCatalog logs counts-only network sources at most once a minute", async t => {
  t.mock.timers.enable({apis: ["Date"], now: Date.parse("2026-12-07T10:00:00Z")});
  const {exported, logs, restore} = loadIndex({env: {CALLER_CHECK_MODE: "monitor"}});
  t.after(restore);
  // The fake database has no Search collections, so each request fails
  // before any Firestore call (no store failure is counted) and gets a 503
  // without Retry-After.
  for (let i = 0; i < 2; i++) {
    const res = await call(exported.searchCatalog, search);
    assert.equal(res.code, 503);
    assert.equal(res.headers["Retry-After"], undefined);
  }
  const searchLines = () => logs.filter(l => l.message.startsWith("Search ") && l.message !== "Search limits");
  assert.deepEqual(searchLines(), [], "nothing logged per request");
  t.mock.timers.tick(60_000);
  await call(exported.searchCatalog, search);
  assert.deepEqual(searchLines().map(l => [l.severity, l.message, l.fields]), [
    ["info", "Search caller network source", {source: "forwarded", entries: 1, count: 3}],
  ]);
  const allowed = new Set(["reason", "code", "count", "profile", "shards", "source", "entries", "opened"]);
  for (const line of logs.filter(l => l.message.startsWith("Search "))) {
    for (const key of Object.keys(line.fields ?? {})) assert.ok(allowed.has(key), line.message + ": " + key);
  }
  assert.equal(JSON.stringify(logs).includes("198.51.100.20"), false);
  assert.equal(JSON.stringify(logs).includes("lost"), false);
});

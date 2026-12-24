"use strict";

// Loads the real index.js with Firebase Admin and the logger replaced, as
// account-deletion-wiring.test.js does, and checks the two functions and the
// budget shutoff.

const assert = require("node:assert/strict");
const Module = require("node:module");
const path = require("node:path");
const test = require("node:test");
const {Message} = require("firebase-functions/v2/pubsub");
const {DEV_PROJECT, PRODUCTION_PROJECT} = require("../catalog-projects");
const {KILL_SWITCH_DOC} = require("../kill-switch");
const {LIMITS, NEW_RECORDS} = require("../season-alerts-devices");
const {SWITCH} = require("../season-alerts-store");
const {memoryFirestore} = require("./password-reset-fixture.cjs");
const {bearer, captureLogs, fakeAuth, keyOf, request, response, NEW_YORK} = require("./season-alerts-phones-fixture.cjs");

const INDEX = path.join(__dirname, "..", "index.js");
const APP = "1:000000000000:ios:0000000000000000";
const ENV = {GCLOUD_PROJECT: PRODUCTION_PROJECT, CALLER_CHECK_MODE: "monitor", APP_CHECK_APP_ID: APP, TMDB_API_KEY: "test-key", TMDB_LANGUAGE: "en-US",
  BUDGET_ID: "budget", BILLING_ACCOUNT_ID: "billing", BUDGET_THRESHOLD_USD: "50", FIREBASE_AUTH_EMULATOR_HOST: undefined,
  FUNCTIONS_EMULATOR: undefined};
const SET = {action: "set", deviceKey: keyOf("one"), registration: "token", registrationKind: "token", timeZone: NEW_YORK, shows: []};
const APP_CHECK = {"x-firebase-appcheck": "a.b.c"};

function loadIndex(t, env = {}, extraStubs = {}) {
  const db = memoryFirestore();
  const auth = fakeAuth();
  auth.add("ana");
  const {logs, log} = captureLogs();
  const stubs = {
    "firebase-admin/app": {initializeApp: () => ({})},
    "firebase-admin/firestore": {getFirestore: () => db},
    "firebase-admin/auth": {getAuth: () => auth},
    "firebase-functions/logger": log,
    "./caller-identity": {...require("../caller-identity"), defaultVerifiers: () => ({verifyIdToken: async () => { throw new Error("not used"); },
      verifyAppCheck: async token => { if (token !== "a.b.c") throw new Error("no"); return {appId: APP}; }}),
    defaultKeyHealth: () => ({auth: {healthy: async () => true}, appCheck: {healthy: async () => true}})},
    ...extraStubs,
  };
  for (const [key, value] of Object.entries({...ENV, ...env})) {
    const saved = process.env[key];
    t.after(() => { if (saved === undefined) delete process.env[key]; else process.env[key] = saved; });
    if (value === undefined) delete process.env[key];
    else process.env[key] = value;
  }
  const originalLoad = Module._load;
  Module._load = function load(name, parent, isMain) {
    if (parent?.filename === INDEX && Object.hasOwn(stubs, name)) return stubs[name];
    return originalLoad.call(this, name, parent, isMain);
  };
  // Some modules are only loaded when a function runs.
  t.after(() => {
    Module._load = originalLoad;
    delete require.cache[INDEX];
  });
  delete require.cache[INDEX];
  return {functions: require(INDEX), db, auth, logs};
}

async function call(fn, body, options) {
  const res = response();
  await fn(request(body, options), res);
  return [res.code, res.body];
}

test("the endpoint is public with two instances and no secret", t => {
  const endpoint = loadIndex(t).functions.seasonAlerts.__endpoint;
  assert.deepEqual([endpoint.maxInstances, endpoint.concurrency, endpoint.timeoutSeconds, endpoint.availableMemoryMb, endpoint.region,
    endpoint.httpsTrigger.invoker], [2, 8, 20, 256, ["us-central1"], ["public"]]);
  assert.deepEqual(endpoint.secretEnvironmentVariables ?? [], []);
});

test("the run is hourly at three minutes past, one at a time, and over before the next one", t => {
  const endpoint = loadIndex(t).functions.runSeasonAlerts.__endpoint;
  assert.deepEqual([endpoint.scheduleTrigger.schedule, endpoint.scheduleTrigger.timeZone, endpoint.maxInstances, endpoint.concurrency,
    endpoint.timeoutSeconds, endpoint.availableMemoryMb], ["3 * * * *", "Etc/UTC", 1, 1, 1800, 512]);
  assert.deepEqual(endpoint.secretEnvironmentVariables, [{key: "TMDB_API_KEY"}]);
});

test("App Check is needed for a set whatever the check mode is, except in development", async t => {
  const authorization = bearer("ana");
  for (const mode of ["monitor", "enforce", "off", undefined]) {
    const {functions: {seasonAlerts}, db} = loadIndex(t, {CALLER_CHECK_MODE: mode});
    assert.deepEqual(await call(seasonAlerts, SET, {authorization}), [401, {error: "unauthenticated"}], mode);
    assert.deepEqual(await call(seasonAlerts, SET, {authorization, headers: {"x-firebase-appcheck": "x.y.z"}}), [401, {error: "unauthenticated"}], mode);
    // Through, as far as the switch, which is off.
    assert.deepEqual(await call(seasonAlerts, SET, {authorization, headers: APP_CHECK}), [503, {error: "unavailable"}], mode);
    assert.equal(db.docs.size, 0);
  }
  const {functions: development} = loadIndex(t, {GCLOUD_PROJECT: DEV_PROJECT});
  assert.equal((await call(development.seasonAlerts, SET, {authorization}))[0], 503);
  assert.equal((await call(development.seasonAlerts, SET))[0], 401);
  const strict = loadIndex(t, {GCLOUD_PROJECT: DEV_PROJECT, CALLER_CHECK_MODE: "enforce"});
  assert.equal((await call(strict.functions.seasonAlerts, SET, {authorization}))[0], 401);
});

test("a limit shared by everyone is in the log once it's reached", async t => {
  const {functions: {seasonAlerts}, db, logs} = loadIndex(t);
  db.docs.set(SWITCH, {enabled: true});
  const [, perDay] = NEW_RECORDS.all;
  db.docs.set(LIMITS + "/all", {records: {day: {window: Math.floor(Date.now() / 86_400_000), count: perDay - 1}}});
  assert.deepEqual(await call(seasonAlerts, SET, {authorization: bearer("ana"), headers: APP_CHECK}), [200, {status: "on"}]);
  assert.deepEqual(logs.filter(({level}) => level === "warn"),
      [{level: "warn", message: "Season alerts limit reached", fields: {limit: "new_records"}}]);
});

test("an Auth emulator host outside the emulator refuses every sign-in, and removals still work", async t => {
  const {functions: {seasonAlerts}, db} = loadIndex(t, {FIREBASE_AUTH_EMULATOR_HOST: "127.0.0.1:9099"});
  assert.equal((await call(seasonAlerts, SET, {authorization: bearer("ana"), headers: APP_CHECK}))[0], 401);
  assert.deepEqual(await call(seasonAlerts, {action: "remove", deviceKey: keyOf("one")}), [200, {status: "off"}]);
  assert.equal(db.docs.size, 0);
});

test("the run gets Google's sender, and checks shows with its own allowance and TMDB's key", async t => {
  const real = {run: require("../season-alerts-run"), source: require("../catalog-source"), check: require("../season-alerts-check")};
  const seen = {};
  const {functions, db, logs} = loadIndex(t, {}, {
    "firebase-admin/messaging": {getMessaging: () => ({send: async () => { throw Object.assign(new Error("no"), {code: "messaging/server-unavailable"}); }})},
    "./season-alerts-run": {...real.run, runSeasonAlerts: async options => { seen.run = options; await options.checkShows(123); }},
    "./season-alerts-check": {...real.check, runSeasonAlertChecks: async options => { seen.checks = options; }},
    "./catalog-source": {...real.source, createCatalogSource: options => { seen.source = options; }},
  });
  await functions.runSeasonAlerts.run({});
  assert.deepEqual(await seen.run.sender.send({data: {}, expiresAt: 0}), {ok: false, kind: "temporary", code: "messaging/server-unavailable"});
  assert.equal(seen.checks.deadline, 123);
  assert.equal(seen.checks.store, seen.run.shows);
  seen.checks.createSource({requestLimit: 17, other: "ignored"});
  assert.deepEqual(seen.source, {apiKey: "test-key", language: "en-US", requestLimit: 17});
  assert.deepEqual([db.docs.size, logs.filter(({level}) => level === "error")], [0, []]);
});

test("the budget shutoff also turns season alerts off, again after a lost write, and an operator's clearing is kept", async t => {
  const now = Date.parse("2026-12-07T10:00:00Z");
  t.mock.timers.enable({apis: ["Date"], now});
  const interval = "2026-12-01T08:00:00Z";
  const {functions: {catalogBudgetShutoff}, db, logs} = loadIndex(t);
  const spend = costAmount => catalogBudgetShutoff.run({data: {message: new Message({
    data: Buffer.from(JSON.stringify({currencyCode: "USD", costAmount, costIntervalStart: interval})).toString("base64"),
    attributes: {budgetId: "budget", billingAccountId: "billing"}})}});
  const on = {enabled: true, blockedShows: [5]};
  const told = () => logs.filter(({message}) => message === "Season alerts switched off by budget").length;
  db.docs.set(SWITCH, on);
  await spend(49);
  assert.deepEqual(db.docs.get(SWITCH), on);
  // The first message gets as far as the catalog's switch.
  db.hooks = [undefined, () => { throw Object.assign(new Error("lost"), {code: 14}); }];
  await assert.rejects(spend(50));
  assert.deepEqual([db.docs.get(KILL_SWITCH_DOC).searchCatalog, db.docs.get(SWITCH).enabled], [true, true]);
  await spend(50);
  assert.deepEqual(db.docs.get(SWITCH), {enabled: false, blockedShows: [5]});
  await spend(51);
  assert.equal(told(), 1);
  db.docs.set(KILL_SWITCH_DOC, {showDetail: false, searchCatalog: false, clearedForInterval: interval});
  db.docs.set(SWITCH, on);
  await spend(60);
  assert.equal(db.docs.get(SWITCH).enabled, true);
});

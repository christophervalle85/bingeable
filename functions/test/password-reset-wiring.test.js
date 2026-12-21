"use strict";

// Loads the real index.js with Firebase Admin and the logger replaced, as
// catalog-wiring.test.js does, and checks the deployed options and settings.

const assert = require("node:assert/strict");
const Module = require("node:module");
const path = require("node:path");
const test = require("node:test");
const {memoryFirestore, HASH_KEY} = require("./password-reset-fixture.cjs");

const INDEX = path.join(__dirname, "..", "index.js");
const ENDPOINTS = ["requestPasswordReset", "verifyPasswordResetCode", "completePasswordReset"];
const ENV = {GCLOUD_PROJECT: "demo-bingeable", PASSWORD_RESET_HASH_KEY: HASH_KEY, PASSWORD_RESET_FROM: "codes@example.test",
  PASSWORD_RESET_RECIPIENTS: "a@example.test", PASSWORD_RESET_DAILY_SENDS: "5", FIREBASE_AUTH_EMULATOR_HOST: undefined,
  FUNCTIONS_EMULATOR: undefined};

function loadIndex(t, env = {}) {
  const db = memoryFirestore();
  const logs = [];
  const log = (...entry) => logs.push(entry);
  const created = [];
  const real = require("../password-reset");
  const stubs = {
    "firebase-admin/app": {initializeApp: () => ({})},
    "firebase-admin/firestore": {getFirestore: () => db},
    "firebase-functions/logger": {info: log, warn: log, error: log},
    "./password-reset": {...real, createPasswordReset: options => {
      created.push(options);
      return real.createPasswordReset(options);
    }},
  };
  for (const [key, value] of Object.entries({...ENV, ...env})) {
    const saved = process.env[key];
    t.after(() => { if (saved === undefined) delete process.env[key]; else process.env[key] = saved; });
    if (value === undefined) delete process.env[key];
    else process.env[key] = value;
  }
  const originalLoad = Module._load;
  Module._load = function load(request, parent, isMain) {
    if (parent?.filename === INDEX && Object.hasOwn(stubs, request)) return stubs[request];
    return originalLoad.call(this, request, parent, isMain);
  };
  try {
    delete require.cache[INDEX];
    return {exported: require(INDEX), db, logs, created};
  } finally {
    Module._load = originalLoad;
    delete require.cache[INDEX];
  }
}

async function call(fn, body) {
  const res = {headers: {}, set(k, v) { this.headers[k] = v; return this; }, status(code) { this.code = code; return this; },
    json(reply) { this.body = reply; return this; }};
  await fn({method: "POST", headers: {"content-type": "application/json"}, originalUrl: "/", body, socket: {}}, res);
  return res;
}

test("the reset endpoints are public with two instances, and the email worker is a retried Firestore trigger", t => {
  const {exported} = loadIndex(t);
  for (const name of ENDPOINTS) {
    const endpoint = exported[name].__endpoint;
    assert.deepEqual([endpoint.maxInstances, endpoint.timeoutSeconds, endpoint.region, endpoint.httpsTrigger.invoker],
      [2, 20, ["us-central1"], ["public"]], name);
    assert.deepEqual(endpoint.secretEnvironmentVariables, [{key: "PASSWORD_RESET_HASH_KEY"}], name);
  }
  const worker = exported.sendPasswordResetCode.__endpoint;
  assert.equal(worker.eventTrigger.eventType, "google.cloud.firestore.document.v1.created");
  assert.equal(worker.eventTrigger.eventFilterPathPatterns.document, "passwordResetJobs/{jobId}");
  assert.equal(worker.eventTrigger.retry, true);
  assert.equal(worker.httpsTrigger, undefined);
});

test("the reset settings add no declared parameter, so other functions still deploy without them", t => {
  const {exported} = loadIndex(t);
  const {declaredParams} = require("firebase-functions/params");
  assert.ok(declaredParams.some(({name}) => name === "TMDB_API_KEY"));
  assert.deepEqual(declaredParams.map(({name}) => name).filter(name => name.startsWith("PASSWORD_RESET")), []);
  for (const name of ["showDetail", "searchCatalog", "syncCatalogScheduled"]) {
    assert.deepEqual(exported[name].__endpoint.secretEnvironmentVariables, [{key: "TMDB_API_KEY"}], name);
  }
});

test("without an email provider every endpoint answers 503 and reads nothing", async t => {
  const {exported, db} = loadIndex(t);
  db.failure = new Error("read");
  const id = "a".repeat(43);
  for (const [name, body] of [["requestPasswordReset", {email: "a@example.test"}],
    ["verifyPasswordResetCode", {challengeId: id, code: "12345678"}],
    ["completePasswordReset", {challengeId: id, ticket: id, newPassword: "a new password"}]]) {
    const res = await call(exported[name], body);
    assert.deepEqual([res.code, res.body], [503, {error: "unavailable"}], name);
  }
});

test("a missing or malformed From address is logged once, without its value", async t => {
  for (const from of [undefined, "Bingeable <codes@example.test>"]) {
    const {exported, logs} = loadIndex(t, {PASSWORD_RESET_FROM: from});
    for (let i = 0; i < 3; i++) await call(exported.requestPasswordReset, {email: "a@example.test"});
    assert.equal(logs.filter(([message]) => message === "Password reset is misconfigured: check PASSWORD_RESET_FROM").length, 1);
    assert.equal(JSON.stringify(logs).includes("codes@example.test"), false);
  }
  const {exported, logs} = loadIndex(t);
  await call(exported.requestPasswordReset, {email: "a@example.test"});
  assert.equal(logs.some(([message]) => /misconfigured/.test(message)), false);
});

test("only production may email anyone, and unsigned tokens are never accepted outside the emulator", async t => {
  const built = async env => {
    const {exported, created} = loadIndex(t, env);
    await call(exported.requestPasswordReset, {});
    await call(exported.requestPasswordReset, {});
    assert.equal(created.length, 1);
    return created[0];
  };
  const options = await built();
  assert.deepEqual([options.development, options.recipients, options.dailySends, options.hashKey, options.mailer, options.acceptTokens],
    [true, "a@example.test", "5", HASH_KEY, null, true]);
  assert.equal((await built({GCLOUD_PROJECT: "bingeable-prod"})).development, false);
  assert.equal((await built({GCLOUD_PROJECT: undefined})).development, true);
  assert.equal((await built({FIREBASE_AUTH_EMULATOR_HOST: "127.0.0.1:9099"})).acceptTokens, false);
  assert.equal((await built({FIREBASE_AUTH_EMULATOR_HOST: "127.0.0.1:9099", FUNCTIONS_EMULATOR: "true"})).acceptTokens, true);
});

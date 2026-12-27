"use strict";

// Loads the real index.js with Firebase Admin and the logger replaced, as
// catalog-wiring.test.js does, and checks the deployed options and settings.

const assert = require("node:assert/strict");
const Module = require("node:module");
const path = require("node:path");
const test = require("node:test");
const {memoryFirestore, memoryAuth, HASH_KEY} = require("./password-reset-fixture.cjs");
const {COMPLETE_MS} = require("../password-reset");
const {resendServer, KEY} = require("./resend-server.cjs");

const INDEX = path.join(__dirname, "..", "index.js");
const ENDPOINTS = ["requestPasswordReset", "verifyPasswordResetCode", "completePasswordReset"];
const ENV = {GCLOUD_PROJECT: "demo-bingeable", PASSWORD_RESET_HASH_KEY: HASH_KEY, RESEND_API_KEY: KEY, PASSWORD_RESET_FROM: "codes@example.test",
  PASSWORD_RESET_RECIPIENTS: "a@example.test", PASSWORD_RESET_DAILY_SENDS: "5", FIREBASE_AUTH_EMULATOR_HOST: undefined,
  FUNCTIONS_EMULATOR: undefined};

// `resendURL` is where the transport sends instead of to Resend.
function loadIndex(t, env = {}, {resendURL, auth} = {}) {
  const db = memoryFirestore();
  const logs = [];
  const log = (...entry) => logs.push(entry);
  const created = [];
  const transports = [];
  const real = require("../password-reset");
  const {createResendTransport} = require("../resend-transport");
  const stubs = {
    "firebase-admin/app": {initializeApp: () => ({})},
    "firebase-admin/firestore": {getFirestore: () => db},
    "firebase-functions/logger": {info: log, warn: log, error: log},
    "./password-reset": {...real, createPasswordReset: options => {
      created.push(options);
      return real.createPasswordReset(auth ? {...options, auth: () => auth} : options);
    }},
    "./resend-transport": {createResendTransport: options => {
      transports.push(options);
      return createResendTransport({...options, url: resendURL});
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
    return {exported: require(INDEX), db, logs, created, transports};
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
      [2, name === "completePasswordReset" ? 45 : 20, ["us-central1"], ["public"]], name);
  }
  const worker = exported.sendPasswordResetCode.__endpoint;
  assert.equal(worker.eventTrigger.eventType, "google.cloud.firestore.document.v1.created");
  assert.equal(worker.eventTrigger.eventFilterPathPatterns.document, "passwordResetJobs/{jobId}");
  assert.equal(worker.eventTrigger.retry, true);
  assert.equal(worker.httpsTrigger, undefined);
});

test("a completion always has time to answer, and its follow-up can be tried again for a day", t => {
  const {exported} = loadIndex(t);
  assert.ok(COMPLETE_MS + 1000 < exported.completePasswordReset.__endpoint.timeoutSeconds * 1000);
  // Firebase delivers a failed event again for 24 hours when this is on.
  assert.equal(exported.sendPasswordResetCode.__endpoint.eventTrigger.retry, true);
});

test("each function has only the secrets it needs", t => {
  const {exported} = loadIndex(t);
  const reset = [...ENDPOINTS, "sendPasswordResetCode"];
  const confirmation = ["sendEmailConfirmation", "confirmEmail"];
  for (const [name, {__endpoint}] of Object.entries(exported)) {
    const keys = (__endpoint.secretEnvironmentVariables ?? []).map(({key}) => key);
    const expected = reset.includes(name) ? ["PASSWORD_RESET_HASH_KEY", "RESEND_API_KEY"]
      : confirmation.includes(name) ? ["EMAIL_CONFIRMATION_HASH_KEY", "RESEND_API_KEY"] : [];
    assert.deepEqual(keys.filter(key => key !== "TMDB_API_KEY"), expected, name);
  }
  assert.ok([...reset, ...confirmation, "endEmailChanges"].every(name => exported[name]));
});

test("the reset settings add no declared parameter, so other functions still deploy without them", t => {
  const {exported} = loadIndex(t);
  const {declaredParams} = require("firebase-functions/params");
  assert.ok(declaredParams.some(({name}) => name === "TMDB_API_KEY"));
  assert.deepEqual(declaredParams.map(({name}) => name).filter(name => /^(?:PASSWORD_RESET|RESEND)/.test(name)), []);
  for (const name of ["showDetail", "searchCatalog", "syncCatalogScheduled"]) {
    assert.deepEqual(exported[name].__endpoint.secretEnvironmentVariables, [{key: "TMDB_API_KEY"}], name);
  }
});

test("without a usable key for Resend every endpoint answers 503, reads nothing and logs the setting's name once", async t => {
  for (const key of [undefined, "", " \n", "re_first\nre_second", "re_\u201cquoted\u201d"]) {
    const {exported, db, logs} = loadIndex(t, {RESEND_API_KEY: key});
    db.failure = new Error("read");
    const id = "a".repeat(43);
    for (const [name, body] of [["requestPasswordReset", {email: "a@example.test"}],
      ["verifyPasswordResetCode", {challengeId: id, code: "12345678"}],
      ["completePasswordReset", {challengeId: id, ticket: id, newPassword: "a new password"}]]) {
      const res = await call(exported[name], body);
      assert.deepEqual([res.code, res.body], [503, {error: "unavailable"}], name);
    }
    assert.equal(logs.filter(([message]) => message === "Password reset is misconfigured: check RESEND_API_KEY").length, 1);
    assert.doesNotMatch(JSON.stringify(logs), /re_/);
  }
});

test("a code requested from the deployed functions reaches Resend with the configured key and sender", async t => {
  const server = await resendServer(t);
  const auth = memoryAuth([{uid: "known", email: "a@example.test"}]);
  const {exported, db, logs, transports} = loadIndex(t, {RESEND_API_KEY: KEY + "\n"}, {resendURL: server.url, auth});
  await db.doc("config/passwordReset").set({enabled: true});
  const asked = await call(exported.requestPasswordReset, {email: "a@example.test"});
  assert.equal(asked.code, 202);
  const [job] = (await db.collection("passwordResetJobs").get()).docs;
  // The worker's own function, without the event wrapper.
  await exported.sendPasswordResetCode.run({params: {jobId: job.id}});
  assert.equal(server.requests.length, 1);
  const [{headers, body}] = server.requests;
  assert.deepEqual([headers.authorization, body.from, body.to], ["Bearer " + KEY, "codes@example.test", ["a@example.test"]]);
  const code = /^\d{8}$/m.exec(body.text)[0];
  assert.equal((await call(exported.verifyPasswordResetCode, {challengeId: asked.body.challengeId, code})).code, 200);
  assert.equal(JSON.stringify(logs).includes(KEY), false);
  // Nothing but the key is a setting; the address of the service is fixed in the code.
  assert.deepEqual(transports.map(options => Object.keys(options)), [["apiKey", "onInvalidKey"]]);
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
  assert.deepEqual([options.development, options.recipients, options.dailySends, options.hashKey, options.acceptTokens],
    [true, "a@example.test", "5", HASH_KEY, true]);
  assert.deepEqual(Object.keys(options.mailer), ["sendResetCode", "sendPasswordChanged"]);
  assert.equal((await built({GCLOUD_PROJECT: "bingeable-prod"})).development, false);
  assert.equal((await built({GCLOUD_PROJECT: undefined})).development, true);
  assert.equal((await built({PASSWORD_RESET_DAILY_SENDS: undefined})).dailySends, undefined);
  assert.equal((await built({FIREBASE_AUTH_EMULATOR_HOST: "127.0.0.1:9099"})).acceptTokens, false);
  assert.equal((await built({FIREBASE_AUTH_EMULATOR_HOST: "127.0.0.1:9099", FUNCTIONS_EMULATOR: "true"})).acceptTokens, true);
});

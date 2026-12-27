"use strict";

// Loads the real index.js with Firebase Admin and the logger replaced, as
// password-reset-wiring.test.js does, and checks the options and settings.

const assert = require("node:assert/strict");
const Module = require("node:module");
const path = require("node:path");
const test = require("node:test");
const {CONFIRM_MS, SEND_MS} = require("../email-confirmation");
const {END_MS} = require("../end-email-changes");
const {memoryAuth, memoryFirestore, token} = require("./password-reset-fixture.cjs");
const {CONFIRM_KEY} = require("./email-confirmation-fixture.cjs");
const {resendServer, KEY} = require("./resend-server.cjs");

const {DEV_PROJECT, PRODUCTION_PROJECT} = require("../catalog-projects");
const INDEX = path.join(__dirname, "..", "index.js");
const EMAIL = "a@example.test";
const ENV = {GCLOUD_PROJECT: DEV_PROJECT, EMAIL_CONFIRMATION_HASH_KEY: CONFIRM_KEY, RESEND_API_KEY: KEY,
  EMAIL_CONFIRMATION_FROM: "codes@example.test", EMAIL_CONFIRMATION_RECIPIENTS: EMAIL, EMAIL_CONFIRMATION_DAILY_SENDS: undefined,
  EMAIL_CONFIRMATION_SUPPORT_ADDRESS: undefined, CALLER_CHECK_MODE: "monitor", FIREBASE_AUTH_EMULATOR_HOST: undefined, FUNCTIONS_EMULATOR: undefined};

function loadIndex(t, env = {}, {resendURL, users = [{uid: "known", email: EMAIL, emailVerified: false}]} = {}) {
  const db = memoryFirestore();
  const auth = memoryAuth(users);
  const logs = [];
  const log = (...entry) => logs.push(entry);
  const created = [];
  const real = require("../email-confirmation");
  const {createResendTransport} = require("../resend-transport");
  const stubs = {
    "firebase-admin/app": {initializeApp: () => ({})},
    "firebase-admin/auth": {getAuth: () => auth},
    "firebase-admin/firestore": {getFirestore: () => db},
    "firebase-functions/logger": {info: log, warn: log, error: log},
    "./mail-domain": {createDomainCheck: () => async () => "ok"},
    "./email-confirmation": {...real, createEmailConfirmation: options => {
      created.push(options);
      return real.createEmailConfirmation({...options, updateAccount: (...args) => auth.updateUser(...args)});
    }},
    "./resend-transport": {createResendTransport: options => createResendTransport({...options, url: resendURL})},
  };
  for (const [key, value] of Object.entries({...ENV, ...env})) {
    const saved = process.env[key];
    t.after(() => { if (saved === undefined) delete process.env[key]; else process.env[key] = saved; });
    if (value === undefined) delete process.env[key];
    else process.env[key] = value;
  }
  // index.js asks for Auth only when a request comes in, so this stays in place.
  const originalLoad = Module._load;
  Module._load = function load(request, parent, isMain) {
    if (parent?.filename === INDEX && Object.hasOwn(stubs, request)) return stubs[request];
    return originalLoad.call(this, request, parent, isMain);
  };
  t.after(() => { Module._load = originalLoad; });
  delete require.cache[INDEX];
  const exported = require(INDEX);
  delete require.cache[INDEX];
  return {exported, db, auth, logs, created};
}

async function call(fn, body, headers = {}) {
  const res = {headers: {}, set(k, v) { this.headers[k] = v; return this; }, status(code) { this.code = code; return this; },
    json(reply) { this.body = reply; return this; }};
  await fn({method: "POST", headers: {"content-type": "application/json", authorization: token("known", "password", Math.floor(Date.now() / 1000)),
    ...headers}, originalUrl: "/", body, socket: {}}, res);
  return [res.code, res.body];
}

test("the endpoints are public, bounded, and have time to answer", t => {
  const {exported} = loadIndex(t);
  for (const [name, seconds, instances, longest] of [["sendEmailConfirmation", 45, 2, SEND_MS], ["confirmEmail", 60, 2, CONFIRM_MS],
    ["endEmailChanges", 20, 1, END_MS]]) {
    const {timeoutSeconds, maxInstances, region, httpsTrigger} = exported[name].__endpoint;
    assert.deepEqual([timeoutSeconds, maxInstances, region, httpsTrigger.invoker], [seconds, instances, ["us-central1"], ["public"]], name);
    assert.ok(longest + 1000 < seconds * 1000, name);
  }
});

test("the settings add no declared parameter, so other functions still deploy without them", t => {
  loadIndex(t);
  const {declaredParams} = require("firebase-functions/params");
  assert.deepEqual(declaredParams.map(({name}) => name).filter(name => /^(?:EMAIL_CONFIRMATION|RESEND)/.test(name)), []);
});

test("the settings reach the feature, and only production may email anyone", async t => {
  const built = async env => {
    const {exported, created} = loadIndex(t, env);
    for (let i = 0; i < 2; i++) await call(exported.sendEmailConfirmation, {});
    assert.equal(created.length, 1);
    return created[0];
  };
  const options = await built();
  assert.deepEqual([options.development, options.recipients, options.dailySends, options.hashKey, options.acceptTokens],
    [true, EMAIL, undefined, CONFIRM_KEY, true]);
  assert.equal((await built({GCLOUD_PROJECT: PRODUCTION_PROJECT})).development, false);
  assert.equal((await built({FIREBASE_AUTH_EMULATOR_HOST: "127.0.0.1:9099"})).acceptTokens, false);
});

test("without a key or a From address both answer 503 and the setting's name is logged once", async t => {
  for (const [name, value] of [["RESEND_API_KEY", undefined], ["EMAIL_CONFIRMATION_FROM", "Bingeable <codes@example.test>"]]) {
    const {exported, logs} = loadIndex(t, {[name]: value});
    for (let i = 0; i < 2; i++) {
      assert.deepEqual(await call(exported.sendEmailConfirmation, {purpose: "confirm"}), [503, {error: "unavailable"}]);
      assert.deepEqual(await call(exported.confirmEmail, {challengeId: "a".repeat(43), code: "12345678"}), [503, {error: "unavailable"}]);
    }
    assert.equal(logs.filter(([message]) => message === "Email confirmation is misconfigured: check " + name).length, 1);
    assert.equal(JSON.stringify(logs).includes("codes@"), false);
  }
});

test("production is told once when there is no support address, and still works", async t => {
  const line = "Email confirmation is misconfigured: check EMAIL_CONFIRMATION_SUPPORT_ADDRESS";
  for (const [project, address, times] of [[PRODUCTION_PROJECT, undefined, 1], [PRODUCTION_PROJECT, "help@example.test", 0], [DEV_PROJECT, undefined, 0]]) {
    const {exported, logs, created} = loadIndex(t, {GCLOUD_PROJECT: project, EMAIL_CONFIRMATION_SUPPORT_ADDRESS: address});
    for (let i = 0; i < 2; i++) await call(exported.sendEmailConfirmation, {purpose: "confirm"});
    assert.equal(logs.filter(([message]) => message === line).length, times, project);
    assert.notEqual(created[0].mailer, null);
  }
});

test("a code asked for from the deployed function reaches Resend and confirms the address", async t => {
  const server = await resendServer(t);
  const {exported, db, auth, logs} = loadIndex(t, {}, {resendURL: server.url});
  await db.doc("config/emailConfirmation").set({enabled: true});
  const [status, {challengeId}] = await call(exported.sendEmailConfirmation, {purpose: "confirm"});
  assert.equal(status, 202);
  const [{headers, body}] = server.requests;
  assert.deepEqual([headers.authorization, body.from, body.to, body.subject],
    ["Bearer " + KEY, "codes@example.test", [EMAIL], "Confirm your email for Bingeable"]);
  const code = /^\d{8}$/m.exec(body.text)[0];
  assert.deepEqual(await call(exported.confirmEmail, {challengeId, code}), [200, {status: "confirmed", email: EMAIL}]);
  assert.equal(auth.accounts.get("known").emailVerified, true);
  for (const secret of [KEY, CONFIRM_KEY, code, EMAIL, challengeId]) assert.equal(JSON.stringify(logs).includes(secret), false);
});

test("ending pending changes needs no settings and no switch", async t => {
  const {exported, db, auth} = loadIndex(t, {EMAIL_CONFIRMATION_HASH_KEY: undefined, RESEND_API_KEY: undefined, EMAIL_CONFIRMATION_FROM: undefined});
  db.failure = new Error("not needed");
  assert.deepEqual(await call(exported.endEmailChanges, {}), [200, {status: "ended"}]);
  assert.equal(auth.links.length, 1);
});

test("with App Check enforced, a request without its token is refused by all three", async t => {
  const {exported, db, auth} = loadIndex(t, {CALLER_CHECK_MODE: "enforce", APP_CHECK_APP_ID: "1:000000000000:ios:0000000000000000"});
  await db.doc("config/emailConfirmation").set({enabled: true});
  for (const [name, body] of [["sendEmailConfirmation", {purpose: "confirm"}], ["confirmEmail", {challengeId: "a".repeat(43), code: "12345678"}],
    ["endEmailChanges", {}]]) {
    assert.deepEqual(await call(exported[name], body), [401, {error: "unauthorized"}], name);
  }
  assert.deepEqual(auth.calls, []);
});

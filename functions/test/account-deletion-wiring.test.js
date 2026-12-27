"use strict";

// Loads the real index.js with Firebase Admin and the logger replaced, as
// password-reset-wiring.test.js does, and checks the deployed endpoint.

const assert = require("node:assert/strict");
const Module = require("node:module");
const path = require("node:path");
const test = require("node:test");
const {memoryAuth, memoryFirestore, token} = require("./password-reset-fixture.cjs");
const {CONFIRM} = require("./account-deletion-fixture.cjs");
const {DEADLINE_MS} = require("../account-deletion");
const {ID_TOKEN_CERT_URL} = require("../caller-identity");
const {KILL_SWITCH_DOC} = require("../kill-switch");

const INDEX = path.join(__dirname, "..", "index.js");
// Nothing for password reset is set.
const ENV = {GCLOUD_PROJECT: "demo-bingeable", CALLER_CHECK_MODE: "monitor", FIREBASE_AUTH_EMULATOR_HOST: undefined,
  FUNCTIONS_EMULATOR: undefined, PASSWORD_RESET_HASH_KEY: undefined, PASSWORD_RESET_FROM: undefined,
  PASSWORD_RESET_RECIPIENTS: undefined, PASSWORD_RESET_DAILY_SENDS: undefined};

function loadIndex(t, env = {}) {
  const db = memoryFirestore();
  const auth = memoryAuth([{uid: "known", email: "known@example.test"}, {uid: "guest", email: undefined}]);
  const real = require("../account-deletion");
  const log = () => {};
  const created = [];
  const stubs = {
    "firebase-admin/app": {initializeApp: () => ({})},
    "firebase-admin/firestore": {getFirestore: () => db},
    "firebase-functions/logger": {info: log, warn: log, error: log},
    "./account-deletion": {createAccountDeletion: options => {
      created.push(options);
      return real.createAccountDeletion({...options, auth: () => auth});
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
    return {deleteAccount: require(INDEX).deleteAccount, db, auth, created};
  } finally {
    Module._load = originalLoad;
    delete require.cache[INDEX];
  }
}

async function call(fn, authorization) {
  const res = {headers: {}, set(k, v) { this.headers[k] = v; return this; }, status(code) { this.code = code; return this; },
    json(reply) { this.body = reply; return this; }};
  await fn({method: "POST", headers: {"content-type": "application/json", ...(authorization && {authorization})},
    originalUrl: "/", body: CONFIRM, socket: {}}, res);
  return [res.code, res.body];
}

test("the endpoint is public with one instance, time for a large account, and no secret", t => {
  const endpoint = loadIndex(t).deleteAccount.__endpoint;
  assert.deepEqual([endpoint.maxInstances, endpoint.concurrency, endpoint.timeoutSeconds, endpoint.region, endpoint.httpsTrigger.invoker],
    [1, 8, 120, ["us-central1"], ["public"]]);
  assert.deepEqual(endpoint.secretEnvironmentVariables ?? [], []);
});

test("a deletion that runs long is answered before the function times out", t => {
  const {timeoutSeconds} = loadIndex(t).deleteAccount.__endpoint;
  assert.ok(DEADLINE_MS + 5000 <= timeoutSeconds * 1000, `${DEADLINE_MS} ms of ${timeoutSeconds} s`);
});

test("the endpoint is built once, with Firebase Admin's Auth and a check of the ID token keys", async t => {
  const {fetch} = globalThis;
  t.after(() => { globalThis.fetch = fetch; });
  const fetched = [];
  globalThis.fetch = async url => { fetched.push(url); return {ok: false}; };
  const {deleteAccount, db, created} = loadIndex(t);
  await call(deleteAccount);
  await call(deleteAccount);
  assert.equal(created.length, 1);
  const [options] = created;
  assert.equal(options.db, db);
  // No app is initialized here, which only the real getAuth complains about.
  assert.throws(() => options.auth(), {code: "app/no-app"});
  assert.equal(await options.keyHealth.healthy(), false);
  assert.deepEqual(fetched, [ID_TOKEN_CERT_URL]);
});

test("an account can be deleted with the catalog switched off and password reset never set up", async t => {
  const {deleteAccount, db, auth} = loadIndex(t);
  await db.doc(KILL_SWITCH_DOC).set({showDetail: true, searchCatalog: true});
  await db.doc("users/known").set({username: "sam"});
  assert.deepEqual(await call(deleteAccount, token("known")), [200, {status: "deleted"}]);
  assert.deepEqual([db.docs.has("users/known"), auth.accounts.has("known")], [false, false]);
  assert.equal(db.reads.includes(KILL_SWITCH_DOC), false);
});

test("a valid account token is needed whatever the catalog's check mode is", async t => {
  for (const mode of ["monitor", "enforce", "off", undefined]) {
    const {deleteAccount, db} = loadIndex(t, {CALLER_CHECK_MODE: mode});
    assert.deepEqual(await call(deleteAccount), [401, {error: "unauthorized"}], mode);
    assert.deepEqual(await call(deleteAccount, token("guest", "anonymous")), [403, {error: "not_allowed"}], mode);
    assert.equal(db.docs.size, 0);
  }
});

test("an Auth emulator host outside the emulator refuses every token", async t => {
  const host = {FIREBASE_AUTH_EMULATOR_HOST: "127.0.0.1:9099"};
  const outside = loadIndex(t, host);
  assert.deepEqual(await call(outside.deleteAccount, token("known")), [401, {error: "unauthorized"}]);
  assert.equal(outside.auth.accounts.has("known"), true);
  const inside = loadIndex(t, {...host, FUNCTIONS_EMULATOR: "true"});
  assert.deepEqual(await call(inside.deleteAccount, token("known")), [200, {status: "deleted"}]);
});

test("markers and email records expire through TTL policies, and the fields accounts are found by stay indexed", () => {
  const {fieldOverrides} = require("../../firebase/firestore.indexes.json");
  const override = (group, field) => fieldOverrides.find(o => o.collectionGroup === group && o.fieldPath === field);
  for (const [group, field] of [["deletions", "expiresAt"], ["accountChanges", "expiresAt"], ["emailConfirmations", "purgeAt"],
    ["emailConfirmationLimits", "purgeAt"]]) assert.equal(override(group, field)?.ttl, true, group);
  for (const group of ["usernames", "passwordResetChallenges", "passwordResetJobs", "emailConfirmations", "alertDevices"]) assert.equal(override(group, "uid"), undefined, group);
});

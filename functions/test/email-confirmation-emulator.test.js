"use strict";

// Confirming and changing an address against the Auth and Firestore emulators,
// with the Admin SDK, the direct write and two instances.

const assert = require("node:assert/strict");
const {randomBytes, randomUUID} = require("node:crypto");
const test = require("node:test");
const {deleteApp, initializeApp} = require("firebase-admin/app");
const {getAuth} = require("firebase-admin/auth");
const {Firestore} = require("firebase-admin/firestore");
const {createAccountDeletion} = require("../account-deletion");
const {createAccountWriter} = require("../account-writer");
const {CONFIRMATIONS, LOCKS} = require("../account-changes");
const {createEndEmailChanges} = require("../end-email-changes");
const {harness} = require("./email-confirmation-fixture.cjs");
const {resetHarness, wrong} = require("./password-reset-fixture.cjs");

const loopback = /^127\.0\.0\.1:\d+$/;
const authHost = process.env.FIREBASE_AUTH_EMULATOR_HOST;
const skip = loopback.test(process.env.FIRESTORE_EMULATOR_HOST ?? "") && loopback.test(authHost ?? "") ? false
  : "Start the loopback Auth and Firestore emulators";
const errorOf = ([code, body]) => [code, body.error];

async function identity(method, body) {
  const response = await fetch(`http://${authHost}/identitytoolkit.googleapis.com/v1/${method}?key=emulator`, {
    method: "POST", headers: {"Content-Type": "application/json"}, body: JSON.stringify(body)});
  return {ok: response.ok, body: await response.json()};
}
const signIn = (email, password) => identity("accounts:signInWithPassword", {email, password, returnSecureToken: true});

// The emulator can take seconds to break a lock conflict, so each instance runs
// one transaction at a time and conflicts are between the instances.
function oneAtATime(db) {
  const run = db.runTransaction.bind(db);
  let queue = Promise.resolve();
  db.runTransaction = (...args) => {
    const result = queue.then(() => run(...args));
    queue = result.catch(() => {});
    return result;
  };
  return db;
}

async function setUp(t, {emailVerified = false} = {}) {
  const project = process.env.GCLOUD_PROJECT || "demo-bingeable";
  const app = initializeApp({projectId: project}, randomUUID());
  const projectId = "demo-confirm-" + randomBytes(5).toString("hex");
  const databases = [];
  const database = () => {
    databases.push(oneAtATime(new Firestore({projectId})));
    return databases.at(-1);
  };
  t.after(async () => {
    await Promise.all(databases.map(db => db.terminate()));
    await deleteApp(app);
  });
  const auth = getAuth(app);
  const updateAccount = createAccountWriter({projectID: project, emulatorHost: authHost});
  const real = {auth: () => auth, updateAccount, now: Date.now, sleep: ms => new Promise(resolve => setTimeout(resolve, ms))};
  const h = await harness({db: database(), real: true, ...real});
  const [email, next] = [`from-${randomUUID()}@example.test`, `to-${randomUUID()}@example.test`];
  const password = randomUUID();
  const {uid} = await auth.createUser({email, password, emailVerified});
  const session = await signIn(email, password);
  const headers = {authorization: "Bearer " + session.body.idToken};
  const ask = body => h.send(body, {headers});
  const confirm = (body, options) => h.confirm(body, {headers, ...options});
  /** Asks for a change and resolves to what confirming it needs. */
  const change = async () => {
    const [code, {challengeId}] = await ask({purpose: "change", email: next});
    assert.equal(code, 202);
    return {challengeId, code: h.lastCode(), email: next};
  };
  return {...h, real, auth, email, next, password, uid, session: session.body, headers, ask, confirm, change, database,
    second: h.build({...real, db: database()}), user: () => auth.getUser(uid)};
}

test("confirming keeps the session, and changing ends it and moves the sign-in to the new address", {skip}, async t => {
  const h = await setUp(t);
  const [, {challengeId}] = await h.ask({purpose: "confirm"});
  assert.deepEqual(await h.confirm({challengeId, code: h.lastCode()}), [200, {status: "confirmed", email: h.email}]);
  assert.equal((await h.user()).emailVerified, true);
  assert.equal((await h.auth.verifyIdToken(h.session.idToken, true)).uid, h.uid);
  assert.deepEqual(await h.confirm(await h.change()), [200, {status: "changed", email: h.next}]);
  const user = await h.user();
  assert.deepEqual([user.email, user.emailVerified], [h.next, true]);
  assert.equal((await signIn(h.email, h.password)).ok, false);
  assert.equal((await signIn(h.next, h.password)).ok, true);
  await assert.rejects(h.auth.verifyIdToken(h.session.idToken, true), {code: "auth/id-token-revoked"});
  assert.deepEqual(h.outbox.map(({to}) => to), [h.email, h.next, h.email]);
  assert.deepEqual([await h.all(LOCKS), h.errors()], [[], []]);
});

test("the address is stored exactly as the code was sent to it, however it was typed", {skip}, async t => {
  const h = await setUp(t);
  const name = `V-${randomUUID()}`;
  const [, {challengeId}] = await h.ask({purpose: "change", email: `${name}@Fa\u00df.example`});
  const written = `${name.toLowerCase()}@xn--fa-hia.example`;
  assert.equal(h.outbox.at(-1).to, written);
  assert.deepEqual(await h.confirm({challengeId, code: h.lastCode(), email: `${name}@fa\u00df.EXAMPLE`}), [200, {status: "changed", email: written}]);
  assert.equal((await h.user()).email, written);
  assert.equal((await h.auth.getUserByEmail(written)).uid, h.uid);
  assert.equal((await signIn(written, h.password)).ok, true);
});

test("a taken address changes nothing and is reported after the right code", {skip}, async t => {
  const h = await setUp(t);
  const right = await h.change();
  await h.auth.createUser({email: h.next, password: randomUUID()});
  assert.deepEqual(await h.confirm(right), [409, {error: "email_in_use"}]);
  assert.equal((await h.user()).email, h.email);
  assert.equal((await h.auth.verifyIdToken(h.session.idToken, true)).uid, h.uid);
});

test("twenty wrong tries over two instances count five", {skip}, async t => {
  const h = await setUp(t);
  const right = await h.change();
  const answers = await Promise.all(Array.from({length: 20}, (_, i) =>
    h.confirm({...right, code: wrong(right.code)}, {network: `203.0.113.${i}`, ...(i % 2 && {via: h.second})})));
  assert.equal(answers.filter(([, {error}]) => error === "wrong_code").length, 4);
  assert.equal((await h.all(CONFIRMATIONS))[0].attempts, 5);
  assert.deepEqual(errorOf(await h.confirm(right, {via: h.build({...h.real})})), [429, "too_many_tries"]);
});

test("a reset and a change over two instances: exactly one wins, in either order", {skip}, async t => {
  for (const first of ["reset", "change", "both"]) {
    const h = await setUp(t);
    const reset = await resetHarness({db: h.database(), auth: h.auth, updateAccount: h.real.updateAccount, now: Date.now, sleep: h.real.sleep});
    const {challengeId, code} = await reset.start(h.email);
    const {ticket} = (await reset.verify(challengeId, code)).body;
    const right = await h.change();
    const password = randomUUID();
    const calls = {reset: async () => (await reset.complete(challengeId, ticket, password)).code, change: async () => (await h.confirm(right))[0]};
    const codes = {};
    const order = first === "both" ? [["reset", "change"]] : first === "reset" ? [["reset"], ["change"]] : [["change"], ["reset"]];
    for (const names of order) await Promise.all(names.map(async name => { codes[name] = await calls[name](); }));
    assert.equal(Object.values(codes).filter(status => status === 200).length, 1, JSON.stringify([first, codes]));
    if (first !== "both") assert.equal(codes[first], 200);
    const {email} = await h.user();
    assert.equal(email, codes.change === 200 ? h.next : h.email);
    assert.equal((await signIn(email, codes.reset === 200 ? password : h.password)).ok, true);
  }
});

test("an account deleted during a change is gone for good, with its records", {skip}, async t => {
  const h = await setUp(t);
  const right = await h.change();
  const remove = createAccountDeletion({db: h.database(), auth: () => h.auth, keyHealth: {healthy: async () => true}, log: {info() {}, error() {}}});
  const deleteWith = async idToken => {
    const res = {set() { return this; }, status(code) { this.code = code; return this; }, json() { return this; }};
    await remove({method: "POST", originalUrl: "/", body: {confirm: "delete-account"}, socket: {remoteAddress: "169.254.1.1"},
      headers: {"content-type": "application/json", authorization: "Bearer " + idToken}}, res);
    return res.code;
  };
  const [[status], deleted] = await Promise.all([h.confirm(right), deleteWith(h.session.idToken)]);
  assert.ok([200, 401, 410, 503].includes(status), String(status));
  // When the change came first it ended the session, so the person signs in again.
  if (deleted !== 200) {
    assert.deepEqual([deleted, status], [401, 200]);
    assert.equal(await deleteWith((await signIn(h.next, h.password)).body.idToken), 200);
  }
  await assert.rejects(h.user(), {code: "auth/user-not-found"});
  assert.deepEqual([await h.all(CONFIRMATIONS), await h.all(LOCKS)], [[], []]);
});

test("pending changes are ended for someone who is signed in", {skip}, async t => {
  const h = await setUp(t);
  const link = new URL(await h.auth.generateVerifyAndChangeEmailLink(h.email, h.next));
  const end = createEndEmailChanges({auth: () => h.auth, keyHealth: {healthy: async () => true}, isGenuineApp: async () => true,
    log: {info() {}, error() {}}});
  assert.deepEqual((await h.post("endEmailChanges", {}, {headers: h.headers, via: {endEmailChanges: end}})).slice(0, 2), [200, {status: "ended"}]);
  assert.ok(link.searchParams.get("oobCode"));
  assert.equal((await h.user()).email, h.email);
});

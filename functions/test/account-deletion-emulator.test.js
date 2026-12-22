"use strict";

// Real ID tokens from the Auth emulator, and client writes that go through
// firebase/firestore.rules.

const assert = require("node:assert/strict");
const {randomUUID} = require("node:crypto");
const test = require("node:test");
const {deleteApp, initializeApp} = require("firebase-admin/app");
const {getAuth} = require("firebase-admin/auth");
const {Firestore} = require("firebase-admin/firestore");
const {deletionHarness} = require("./account-deletion-fixture.cjs");

const loopback = /^127\.0\.0\.1:\d+$/;
const firestoreHost = process.env.FIRESTORE_EMULATOR_HOST;
const authHost = process.env.FIREBASE_AUTH_EMULATOR_HOST;
const offline = loopback.test(firestoreHost ?? "") && loopback.test(authHost ?? "");
const skip = offline ? false : "Start the loopback Auth and Firestore emulators";
// The project the emulators run the rules for.
const projectId = process.env.GCLOUD_PROJECT || "demo-bingeable";
const root = `projects/${projectId}/databases/(default)/documents`;

async function signUp(body) {
  const response = await fetch(`http://${authHost}/identitytoolkit.googleapis.com/v1/accounts:signUp?key=emulator`, {
    method: "POST", headers: {"Content-Type": "application/json"}, body: JSON.stringify({...body, returnSecureToken: true}),
  });
  assert.equal(response.status, 200);
  const {localId: uid, idToken} = await response.json();
  return {uid, idToken, bearer: "Bearer " + idToken};
}
const newAccount = () => signUp({email: `deletion-${randomUUID()}@example.test`, password: randomUUID()});

/** Commits `writes` as `user` through the rules and resolves to the status. */
async function commit(user, writes) {
  const response = await fetch(`http://${firestoreHost}/v1/${root}:commit`, {
    method: "POST", headers: {"Content-Type": "application/json", Authorization: user.bearer}, body: JSON.stringify({writes}),
  });
  await response.arrayBuffer();
  return response.status;
}
const time = {timestampValue: "2026-01-01T00:00:00Z"};
const stamps = fields => fields.map(fieldPath => ({fieldPath, setToServerValue: "REQUEST_TIME"}));
const profileWithName = (user, username) => [
  {update: {name: `${root}/users/${user.uid}`, fields: {schemaVersion: {integerValue: "1"}, username: {stringValue: username}}},
    updateTransforms: stamps(["createdAt", "updatedAt"]), currentDocument: {exists: false}},
  {update: {name: `${root}/usernames/${username}`, fields: {uid: {stringValue: user.uid}}},
    updateTransforms: stamps(["createdAt"]), currentDocument: {exists: false}},
];
const photo = user => [{update: {name: `${root}/users/${user.uid}/profile/photo`,
  fields: {schemaVersion: {integerValue: "1"}, jpeg: {bytesValue: "/9j/"}}}, updateTransforms: stamps(["updatedAt"])}];
const show = (user, id) => [{update: {name: `${root}/users/${user.uid}/library/${id}`, fields: {
  schemaVersion: {integerValue: "1"}, showID: {integerValue: String(id)}, shelf: {stringValue: "waiting"},
  name: {stringValue: "Show"}, overview: {stringValue: ""}, addedAt: time, updatedAt: time}}}];

async function setUp(t) {
  const app = initializeApp({projectId}, randomUUID());
  const db = new Firestore({projectId});
  t.after(async () => {
    await db.terminate();
    await deleteApp(app);
  });
  const auth = getAuth(app);
  return {db, auth, ...deletionHarness({db, auth})};
}

test("a deleted account is gone, its token can't write again, and its username is free", {skip}, async t => {
  const h = await setUp(t);
  const user = await newAccount();
  const username = "u" + randomUUID().replaceAll("-", "").slice(0, 12);
  for (const writes of [profileWithName(user, username), photo(user), show(user, 1), show(user, 2), show(user, 3)]) {
    assert.equal(await commit(user, writes), 200);
  }
  const res = await h.send(user.bearer);
  assert.deepEqual([res.code, res.body], [200, {status: "deleted"}]);
  const home = h.db.doc(`users/${user.uid}`);
  assert.equal((await home.get()).exists, false);
  assert.deepEqual(await home.listCollections(), []);
  assert.equal((await h.db.doc(`usernames/${username}`).get()).exists, false);
  await assert.rejects(h.auth.getUser(user.uid), {code: "auth/user-not-found"});
  // The ID token itself is still valid for the rules.
  const another = username + "x";
  for (const writes of [profileWithName(user, another), photo(user), show(user, 4)]) assert.equal(await commit(user, writes), 403);
  const again = await h.send(user.bearer);
  assert.deepEqual([again.code, again.body], [401, {error: "unauthorized"}]);
  const next = await newAccount();
  assert.equal(await commit(next, profileWithName(next, username)), 200);
});

test("guest, revoked and disabled sessions and a made-up token are refused", {skip}, async t => {
  const h = await setUp(t);
  const unauthorized = [401, {error: "unauthorized"}];
  const answer = async bearer => { const {code, body} = await h.send(bearer); return [code, body]; };
  const guest = await signUp({});
  assert.deepEqual(await answer(guest.bearer), [403, {error: "not_allowed"}]);
  const revoked = await newAccount();
  // Sessions are revoked by whole seconds.
  await new Promise(resolve => setTimeout(resolve, 1100));
  await h.auth.revokeRefreshTokens(revoked.uid);
  assert.deepEqual(await answer(revoked.bearer), unauthorized);
  const disabled = await newAccount();
  await h.auth.updateUser(disabled.uid, {disabled: true});
  assert.deepEqual(await answer(disabled.bearer), unauthorized);
  assert.deepEqual(await answer("Bearer a.b.c"), unauthorized);
  for (const {uid} of [guest, revoked, disabled]) {
    await h.auth.getUser(uid);
    assert.equal((await h.db.doc(`deletions/${uid}`).get()).exists, false);
  }
});

test("two calls at once with a real session leave nothing behind", {skip}, async t => {
  const h = await setUp(t);
  const user = await newAccount();
  assert.equal(await commit(user, show(user, 1)), 200);
  const codes = (await Promise.all([h.send(user.bearer), h.send(user.bearer)])).map(({code}) => code).sort();
  // The later one may find its account already gone.
  assert.ok(codes[0] === 200 && [200, 401].includes(codes[1]), String(codes));
  assert.deepEqual(await h.db.doc(`users/${user.uid}`).listCollections(), []);
  await assert.rejects(h.auth.getUser(user.uid), {code: "auth/user-not-found"});
});

"use strict";

// Password resets against the local Auth and Firestore emulators: a phone that
// was signed in before one gets no more alerts.

const assert = require("node:assert/strict");
const {randomBytes, randomUUID} = require("node:crypto");
const test = require("node:test");
const {deleteApp, initializeApp} = require("firebase-admin/app");
const {getAuth} = require("firebase-admin/auth");
const {Firestore} = require("firebase-admin/firestore");
const {resetHarness} = require("./password-reset-fixture.cjs");
const {phoneHarness, keyOf, MORNING, NEW_YORK} = require("./season-alerts-phones-fixture.cjs");

const loopback = /^127\.0\.0\.1:\d+$/;
const authHost = process.env.FIREBASE_AUTH_EMULATOR_HOST;
const offline = loopback.test(process.env.FIRESTORE_EMULATOR_HOST ?? "") && loopback.test(authHost ?? "");
const skip = offline ? false : "Start the loopback Auth and Firestore emulators";
const projectId = process.env.GCLOUD_PROJECT || "demo-bingeable";

async function post(path, body) {
  const response = await fetch(`http://${authHost}/identitytoolkit.googleapis.com/v1/accounts:${path}?key=emulator`, {
    method: "POST", headers: {"Content-Type": "application/json"}, body: JSON.stringify(body)});
  assert.equal(response.status, 200, path);
  return response.json();
}
const signIn = (path, body) => post(path, {...body, returnSecureToken: true}).then(({localId, idToken}) => ({uid: localId, bearer: "Bearer " + idToken}));

// How each kind of reset changes the password.
const RESETS = {
  code: async ({email, password, auth, db}) => {
    const reset = await resetHarness({db, auth});
    const {challengeId, code} = await reset.start(email);
    const {body: {ticket}} = await reset.verify(challengeId, code);
    assert.equal((await reset.complete(challengeId, ticket, password)).code, 200);
  },
  link: async ({email, password}) => {
    await post("sendOobCode", {requestType: "PASSWORD_RESET", email});
    const {oobCodes} = await (await fetch(`http://${authHost}/emulator/v1/projects/${projectId}/oobCodes`)).json();
    await post("resetPassword", {oobCode: oobCodes.findLast(code => code.email === email).oobCode, newPassword: password});
  },
};

for (const [kind, reset] of Object.entries(RESETS)) {
  test(`a password reset by ${kind} stops the alerts of every phone but the one that signs in again`, {skip}, async t => {
    const app = initializeApp({projectId}, randomUUID());
    const db = new Firestore({projectId: "demo-resets-" + randomBytes(5).toString("hex")});
    t.after(async () => {
      await db.terminate();
      await deleteApp(app);
    });
    const auth = getAuth(app);
    const h = phoneHarness(db, {auth, start: MORNING - 3_600_000});
    await h.turnOn();
    await h.startsOn(7, "2027-03-11");
    const email = `alerts-${randomUUID()}@example.test`;
    const before = await signIn("signUp", {email, password: randomUUID()});
    await h.saveToLibrary(before.uid, {7: 1});
    const turnOn = (phone, {bearer}) => h.call({action: "set", deviceKey: keyOf(phone), registration: phone, registrationKind: "token",
      timeZone: NEW_YORK, shows: [[7, 1]]}, {authorization: bearer});
    for (const phone of ["stranger", "own"]) assert.equal((await turnOn(phone, before)).code, 200);
    // Sessions are revoked by whole seconds.
    await new Promise(resolve => setTimeout(resolve, 1100));
    const password = "a new password " + randomUUID();
    await reset({email, password, auth, db});
    assert.deepEqual((await turnOn("late", before)).body, {error: "unauthenticated"});
    assert.equal((await turnOn("own", await signIn("signInWithPassword", {email, password}))).code, 200);
    const {sent, report} = await h.run({now: MORNING});
    assert.deepEqual([sent.map(({registration}) => registration), report.fields.removed], [["own"], 1]);
  });
}

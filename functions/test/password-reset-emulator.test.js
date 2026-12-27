"use strict";

const assert = require("node:assert/strict");
const {randomBytes, randomUUID} = require("node:crypto");
const test = require("node:test");
const {deleteApp, initializeApp} = require("firebase-admin/app");
const {getAuth} = require("firebase-admin/auth");
const {Firestore} = require("firebase-admin/firestore");
const {resetHarness, wrong} = require("./password-reset-fixture.cjs");
const {CHALLENGES} = require("../password-reset-store");
const {createResetMailer} = require("../reset-mail");
const {createResendTransport} = require("../resend-transport");
const {resendServer, refusal, KEY} = require("./resend-server.cjs");

const loopback = /^127\.0\.0\.1:\d+$/;
const authHost = process.env.FIREBASE_AUTH_EMULATOR_HOST;
const offline = loopback.test(process.env.FIRESTORE_EMULATOR_HOST ?? "") && loopback.test(authHost ?? "");
const skip = offline ? false : "Start the loopback Auth and Firestore emulators";

// The emulator can take seconds to break a lock conflict, and a crowd of
// transactions can keep blocking each other. So each instance runs one
// transaction at a time: conflicts are always between the two instances.
// password-reset.test.js covers the case where every call overlaps.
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

async function identity(method, body) {
  const response = await fetch(`http://${authHost}/identitytoolkit.googleapis.com/v1/${method}?key=emulator`, {
    method: "POST", headers: {"Content-Type": "application/json"}, body: JSON.stringify(body),
  });
  return {ok: response.ok, body: await response.json()};
}
const signIn = (email, password) => identity("accounts:signInWithPassword", {email, password, returnSecureToken: true});

async function setUp(t, options = {}) {
  const app = initializeApp({projectId: process.env.GCLOUD_PROJECT || "demo-bingeable"}, randomUUID());
  const projectId = "demo-reset-" + randomBytes(5).toString("hex");
  const databases = [];
  const database = () => {
    const db = oneAtATime(new Firestore({projectId}));
    databases.push(db);
    return db;
  };
  t.after(async () => {
    await Promise.all(databases.map(db => db.terminate()));
    await deleteApp(app);
  });
  const auth = getAuth(app);
  const h = await resetHarness({db: database(), auth, ...options});
  const email = `reset-${randomUUID()}@example.test`;
  const password = randomUUID();
  const {uid} = await auth.createUser({email, password});
  // A second instance: its own Firestore client and store.
  return {...h, email, password, uid, second: h.build({db: database()})};
}

test("the new password works and the old password and sessions stop working", {skip}, async t => {
  const h = await setUp(t);
  const session = await signIn(h.email, h.password);
  assert.equal(session.ok, true);
  const {auth_time: signedInAt} = await h.auth.verifyIdToken(session.body.idToken);
  // Sessions are revoked by whole seconds.
  await new Promise(resolve => setTimeout(resolve, 1100));
  const asked = await h.post("requestPasswordReset", {}, {headers: {authorization: "Bearer " + session.body.idToken}});
  assert.equal(asked.code, 202);
  await h.work();
  assert.equal(h.mailer.outbox[0].to, h.email);
  const {challengeId} = asked.body;
  const {ticket} = (await h.verify(challengeId, h.lastCode())).body;
  const next = randomUUID();
  assert.equal((await h.complete(challengeId, ticket, next)).code, 200);
  assert.equal((await signIn(h.email, h.password)).ok, false);
  assert.equal((await signIn(h.email, next)).ok, true);
  // The emulator accepts any refresh token, so this checks the cut-off that
  // Firebase refuses older sessions by.
  assert.ok(Date.parse((await h.auth.getUser(h.uid)).tokensValidAfterTime) / 1000 > signedInAt);
  await assert.rejects(h.auth.verifyIdToken(session.body.idToken, true), {code: "auth/id-token-revoked"});
  const stale = await h.post("requestPasswordReset", {}, {headers: {authorization: "Bearer " + session.body.idToken}});
  assert.deepEqual([stale.code, stale.body], [401, {error: "unauthorized"}]);
});

test("a finished reset confirms the address and ends the sessions that were open", {skip}, async t => {
  // With the real clock and the real wait.
  const h = await setUp(t, {now: Date.now, sleep: undefined});
  assert.equal((await h.auth.getUser(h.uid)).emailVerified, false);
  const {challengeId, code} = await h.start(h.email);
  const {ticket} = (await h.verify(challengeId, code)).body;
  const {updateUser} = h.auth;
  let session;
  // The session starts just before the password changes.
  h.auth.updateUser = async (...args) => {
    session = await signIn(h.email, h.password);
    return updateUser.apply(h.auth, args);
  };
  const next = randomUUID();
  assert.equal((await h.complete(challengeId, ticket, next)).code, 200);
  await assert.rejects(h.auth.verifyIdToken(session.body.idToken, true), {code: "auth/id-token-revoked"});
  const account = await h.auth.getUser(h.uid);
  assert.deepEqual([account.email, account.emailVerified], [h.email, true]);
  const again = await signIn(h.email, next);
  await h.auth.verifyIdToken(again.body.idToken, true);
  assert.deepEqual([await h.jobs(), h.logs.filter(({level}) => level === "error")], [[], []]);
});

test("an address changed while the password was is set back", {skip}, async t => {
  const h = await setUp(t);
  const {challengeId, code} = await h.start(h.email);
  const {ticket} = (await h.verify(challengeId, code)).body;
  const revoke = h.auth.revokeRefreshTokens;
  h.auth.revokeRefreshTokens = async uid => {
    h.auth.revokeRefreshTokens = revoke;
    await h.auth.updateUser(uid, {email: `other-${randomUUID()}@example.test`, emailVerified: false});
    return h.auth.revokeRefreshTokens(uid);
  };
  const next = randomUUID();
  assert.equal((await h.complete(challengeId, ticket, next)).code, 200);
  const account = await h.auth.getUser(h.uid);
  assert.deepEqual([account.email, account.emailVerified], [h.email, true]);
  assert.equal((await signIn(h.email, next)).ok, true);
  assert.deepEqual(await h.jobs(), []);
});

test("a reset that couldn't end pending changes leaves one follow-up, and either instance can do it", {skip}, async t => {
  const h = await setUp(t);
  const {challengeId, code} = await h.start(h.email);
  const {ticket} = (await h.verify(challengeId, code)).body;
  const end = h.auth.generateVerifyAndChangeEmailLink;
  h.auth.generateVerifyAndChangeEmailLink = async () => "";
  assert.deepEqual((await h.complete(challengeId, ticket)).body, {status: "changed"});
  const jobs = await h.jobs();
  assert.equal(jobs.length, 1);
  assert.equal(JSON.stringify(jobs[0].data()).includes("@"), false);
  await assert.rejects(h.second.sendPasswordResetCode(jobs[0].id));
  h.auth.generateVerifyAndChangeEmailLink = end;
  await Promise.all([h.api, h.second].map(instance => instance.sendPasswordResetCode(jobs[0].id)));
  assert.deepEqual(await h.jobs(), []);
  assert.equal(h.mailer.outbox.length, 2);
});

test("a follow-up is done for an account that was disabled in the meantime", {skip}, async t => {
  const h = await setUp(t);
  const {challengeId, code} = await h.start(h.email);
  const {ticket} = (await h.verify(challengeId, code)).body;
  const end = h.auth.generateVerifyAndChangeEmailLink;
  h.auth.generateVerifyAndChangeEmailLink = async () => "";
  assert.equal((await h.complete(challengeId, ticket)).code, 200);
  h.auth.generateVerifyAndChangeEmailLink = end;
  await h.auth.updateUser(h.uid, {disabled: true});
  h.logs.length = 0;
  await h.work();
  assert.deepEqual([await h.jobs(), h.logs.filter(({level}) => level === "error")], [[], []]);
  assert.equal((await h.auth.getUser(h.uid)).disabled, true);
});

test("an anonymous session is refused, and unusable Firebase accounts answer like unknown ones", {skip}, async t => {
  const h = await setUp(t);
  const guest = await identity("accounts:signUp", {returnSecureToken: true});
  const refused = await h.post("requestPasswordReset", {}, {headers: {authorization: "Bearer " + guest.body.idToken}});
  assert.deepEqual([refused.code, refused.body], [401, {error: "unauthorized"}]);
  const disabled = `disabled-${randomUUID()}@example.test`;
  const passwordless = `passwordless-${randomUUID()}@example.test`;
  await h.auth.createUser({email: disabled, password: randomUUID(), disabled: true});
  await h.auth.createUser({email: passwordless});
  const answers = [];
  for (const email of [`unknown-${randomUUID()}@example.test`, disabled, passwordless, h.email]) {
    const {code, body} = await h.post("requestPasswordReset", {email});
    await h.work();
    const tried = await h.verify(body.challengeId, "00000000");
    answers.push([code, body.expiresIn, body.resendIn, tried.code, tried.body]);
  }
  for (const answer of answers) assert.deepEqual(answer, [202, 600, 60, 422, {error: "wrong_code", attemptsLeft: 4}]);
  assert.deepEqual(h.mailer.outbox.map(({to}) => to), [h.email]);
});

test("20 wrong codes at once record exactly five tries, and the right code then fails", {skip}, async t => {
  const h = await setUp(t);
  const {challengeId, code} = await h.start(h.email);
  const results = await Promise.all(Array.from({length: 20}, (_, i) =>
    h.verify(challengeId, wrong(code), {via: i % 2 ? h.second : h.api, network: `203.0.113.${i + 1}`})));
  assert.deepEqual(results.map(({code: status}) => status).sort(), [...Array(4).fill(422), ...Array(16).fill(429)]);
  assert.deepEqual(results.filter(res => res.code === 422).map(res => res.body.attemptsLeft).sort(), [1, 2, 3, 4]);
  const [challenge] = (await h.db.collection(CHALLENGES).get()).docs;
  assert.equal(challenge.data().attempts, 5);
  const right = await h.verify(challengeId, code);
  assert.deepEqual([right.code, right.body], [429, {error: "too_many_tries"}]);
});

test("the right code sent at once gives one ticket, and the ticket works once", {skip}, async t => {
  const h = await setUp(t);
  const {challengeId, code} = await h.start(h.email);
  const via = i => ({via: i % 2 ? h.second : h.api, network: `203.0.113.${i + 1}`});
  const verified = await Promise.all(Array.from({length: 10}, (_, i) => h.verify(challengeId, code, via(i))));
  assert.deepEqual(new Set(verified.map(res => res.code)), new Set([200]));
  assert.equal(new Set(verified.map(res => res.body.ticket)).size, 1);
  const {ticket} = verified[0].body;
  const passwords = Array.from({length: 8}, () => randomUUID());
  const completed = await Promise.all(passwords.map((password, i) => h.complete(challengeId, ticket, password, via(i))));
  assert.deepEqual(completed.map(res => res.code).sort(), [200, ...Array(7).fill(410)]);
  assert.equal((await signIn(h.email, passwords[completed.findIndex(res => res.code === 200)])).ok, true);
});

test("resets finished at once on two instances stop new requests", {skip}, async t => {
  const h = await setUp(t, {dailySends: "10"});
  const ready = [];
  for (let i = 0; i < 4; i++) {
    const email = `finish-${randomUUID()}@example.test`;
    await h.auth.createUser({email, password: randomUUID()});
    const {challengeId, code} = await h.start(email);
    ready.push({challengeId, ticket: (await h.verify(challengeId, code)).body.ticket});
  }
  // Eight are allowed: four requests, and now four finished resets.
  const finished = await Promise.all(ready.map(({challengeId, ticket}, i) =>
    h.complete(challengeId, ticket, randomUUID(), {via: i % 2 ? h.second : h.api, network: `203.0.113.${i + 1}`})));
  assert.deepEqual(finished.map(({code}) => code), Array(4).fill(200));
  assert.equal(h.mailer.outbox.length, 8);
  const refused = await h.post("requestPasswordReset", {email: h.email}, {network: "203.0.113.50"});
  assert.deepEqual([refused.code, refused.body], [503, {error: "unavailable"}]);
});

test("requests sent at once to two instances stay within the network and account limits", {skip}, async t => {
  const h = await setUp(t);
  const ask = (email, i, network) => h.post("requestPasswordReset", {email}, {via: i % 2 ? h.second : h.api, network});
  const accepted = async calls => (await Promise.all(calls)).map(res => res.code).sort();
  for (let i = 0; i < 9; i++) await ask(`n${i}@example.test`, i);
  assert.deepEqual(await accepted([0, 1, 2, 3].map(i => ask(`m${i}@example.test`, i))), [202, 429, 429, 429]);
  for (let i = 0; i < 2; i++) await ask(h.email, i, `203.0.113.${i + 1}`);
  assert.deepEqual(await accepted([0, 1, 2, 3].map(i => ask(h.email, i, `203.0.113.${i + 10}`))), [202, 429, 429, 429]);
  assert.equal((await h.jobs()).length, 13);
});

test("a job delivered to two instances at once sends one working code", {skip}, async t => {
  const h = await setUp(t);
  const {body: {challengeId}} = await h.post("requestPasswordReset", {email: h.email});
  const [{id}] = await h.jobs();
  await Promise.all([h.api, h.second, h.api, h.second].map(instance => instance.sendPasswordResetCode(id)));
  assert.equal(h.mailer.outbox.length, 1);
  assert.equal((await h.verify(challengeId, h.lastCode())).code, 200);
});

/** The flow with its emails going to a pretend Resend. */
async function setUpWithResend(t) {
  const resend = await resendServer(t);
  const transport = createResendTransport({apiKey: KEY, url: resend.url, retryWaitMs: 5});
  const h = await setUp(t, {mailer: createResetMailer({from: "codes@example.test", transport})});
  const emails = () => resend.requests.map(({body}) => body);
  const lastCode = () => /^\d{8}$/m.exec(emails().at(-1).text)[0];
  /** The codes of the failed steps. */
  const failures = () => h.logs.filter(({message}) => message === "Password reset step failed").map(({fields}) => fields);
  return {...h, resend, emails, lastCode, failures};
}

test("a password is reset with the code that Resend was given, and the notice follows", {skip}, async t => {
  const h = await setUpWithResend(t);
  const {body: {challengeId}} = await h.post("requestPasswordReset", {email: h.email});
  await h.work();
  const code = h.lastCode();
  const {ticket} = (await h.verify(challengeId, code)).body;
  const next = randomUUID();
  // The notice is refused once and then accepted.
  h.resend.answers.push(refusal(429, "rate_limit_exceeded", h.email));
  assert.equal((await h.complete(challengeId, ticket, next)).code, 200);
  assert.equal((await signIn(h.email, next)).ok, true);
  assert.deepEqual(h.emails().map(({from, to, subject}) => [from, to, subject]), [
    ["codes@example.test", [h.email], "Your Bingeable code"],
    ["codes@example.test", [h.email], "Your password was changed"],
    ["codes@example.test", [h.email], "Your password was changed"]]);
  const keys = h.resend.requests.map(({headers}) => headers["idempotency-key"]);
  assert.deepEqual([keys[0] === keys[1], keys[1] === keys[2]], [false, true]);
  assert.deepEqual(h.failures(), []);
  const logged = JSON.stringify(h.logs);
  for (const secret of [h.email, "example.test", code, challengeId, ticket, next, KEY, "Your ", h.uid]) {
    assert.equal(logged.includes(secret), false, secret);
  }
});

test("an email Resend refuses is logged by its code only, never sent again, and Send again works", {skip}, async t => {
  const h = await setUpWithResend(t);
  const {body: {challengeId}} = await h.post("requestPasswordReset", {email: h.email});
  const [{id}] = await h.jobs();
  // The reply repeats everything that must stay out of the logs.
  h.resend.answers.push((req, res) => {
    const {headers, body} = h.resend.requests.at(-1);
    refusal(429, "daily_quota_exceeded", JSON.stringify([headers.authorization, body]))(req, res);
  });
  await h.api.sendPasswordResetCode(id);
  await h.api.sendPasswordResetCode(id);
  assert.equal(h.resend.requests.length, 1);
  assert.deepEqual([h.failures(), await h.jobs()], [[{step: "send", code: "mail/daily-quota"}], []]);
  const lost = h.lastCode();
  h.clock.now += 60_000;
  assert.equal((await h.post("requestPasswordReset", {challengeId})).code, 202);
  await h.work();
  const {ticket} = (await h.verify(challengeId, h.lastCode())).body;
  // A notice that can't be sent doesn't undo the change.
  h.resend.answers.push(refusal(403, "validation_error", h.email));
  assert.deepEqual((await h.complete(challengeId, ticket)).body, {status: "changed"});
  assert.deepEqual(h.failures().at(-1), {step: "notice", code: "mail/sender-refused"});
  const logged = JSON.stringify(h.logs);
  for (const secret of [h.email, "example.test", lost, challengeId, ticket, KEY, "quota_exceeded", h.uid]) {
    assert.equal(logged.includes(secret), false, secret);
  }
});

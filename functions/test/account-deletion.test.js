"use strict";

const assert = require("node:assert/strict");
const {randomBytes} = require("node:crypto");
const test = require("node:test");
const {Firestore} = require("firebase-admin/firestore");
const {memoryAuth, memoryFirestore, resetHarness, token, failure, START} = require("./password-reset-fixture.cjs");
const {deletionHarness, onCall, CONFIRM} = require("./account-deletion-fixture.cjs");
const {CONFIRMATIONS, LOCKS} = require("../account-changes");
const {CHALLENGES, JOBS} = require("../password-reset-store");
const {ownerLimitRef} = require("../season-alerts-devices");

const offline = /^127\.0\.0\.1:\d+$/.test(process.env.FIRESTORE_EMULATOR_HOST ?? "");
const MINUTE = 60_000;
const HOUR = 60 * MINUTE;
const UID = "uidPrivate123";
const EMAIL = "sam.private@example.test";
const USERNAME = "sam_private";
const DELETED = [200, {status: "deleted"}];
const INCOMPLETE = [500, {error: "incomplete"}];
const UNAUTHORIZED = [401, {error: "unauthorized"}];

const alertLimits = uid => ownerLimitRef(memoryFirestore(), uid).path;

const users = () => [{uid: UID, email: EMAIL}, {uid: "other", email: "other@example.test"},
  {uid: "guest", email: undefined, providerData: []}];

const MINE = {
  [`users/${UID}`]: {username: USERNAME}, [`users/${UID}/profile/photo`]: {jpeg: "x"},
  ...Object.fromEntries([1, 2, 3].map(id => [`users/${UID}/library/${id}`, {showID: id}])),
  "alertDevices/phone": {uid: UID}, "alertDevices/tablet": {uid: UID}, [alertLimits(UID)]: {lookups: {window: 1, count: 5}},
  [`usernames/${USERNAME}`]: {uid: UID}, [`${CHALLENGES}/mine`]: {uid: UID, job: "mine"}, [`${JOBS}/mine`]: {email: EMAIL},
  [`${CONFIRMATIONS}/first`]: {uid: UID}, [`${CONFIRMATIONS}/second`]: {uid: UID}, [`${LOCKS}/${UID}`]: {call: "mine"},
};
const THEIRS = {
  "users/other": {username: "other_name"}, "users/other/library/1": {showID: 1}, "users/other/profile/photo": {jpeg: "y"},
  "usernames/other_name": {uid: "other"}, [`${CHALLENGES}/other`]: {uid: "other", job: "other"},
  [`${JOBS}/other`]: {email: "other@example.test"},
  [`${CONFIRMATIONS}/other`]: {uid: "other"}, [`${LOCKS}/other`]: {call: "other"},
  "alertDevices/other": {uid: "other"}, "alertDevices/guest": {shows: {1: 1}}, [alertLimits("other")]: {lookups: {window: 1, count: 5}},
  // Not tied to any account yet.
  [`${CHALLENGES}/pending`]: {uid: null, job: "pending"}, [`${JOBS}/pending`]: {email: "nobody@example.test"},
};

const answer = res => [res.code, res.body];
const marker = async h => (await h.db.doc(`deletions/${UID}`).get()).data();
async function stored(h, documents) {
  const found = {};
  for (const path of Object.keys(documents)) {
    const snapshot = await h.db.doc(path).get();
    if (snapshot.exists) found[path] = snapshot.data();
  }
  return found;
}
async function assertAllGone(h, message) {
  assert.deepEqual(await stored(h, MINE), {}, message);
  assert.deepEqual(await stored(h, THEIRS), THEIRS, message);
  assert.equal(h.auth.accounts.has(UID), false, message);
  assert.equal(h.auth.accounts.has("other"), true, message);
}

async function setUp(db, options) {
  const auth = memoryAuth(users());
  const clock = {now: START};
  for (const [path, data] of Object.entries({...MINE, ...THEIRS})) await db.doc(path).set(data);
  return {db, auth, clock, ...deletionHarness({db, auth, now: () => clock.now, ...options})};
}
const memory = options => setUp(memoryFirestore(), options);

// Each case runs in memory, and against the Firestore emulator when one is
// running. `create()` gives a new database with both accounts' data in it.
function both(name, body) {
  test(name, () => body(memory));
  test(name + " (Firestore emulator)", {
    skip: offline ? false : "Set FIRESTORE_EMULATOR_HOST to a loopback Firestore emulator",
  }, async () => {
    const databases = [];
    try {
      await body(options => {
        const db = new Firestore({projectId: "demo-deletion-" + randomBytes(5).toString("hex")});
        databases.push(db);
        return setUp(db, options);
      });
    } finally {
      await Promise.all(databases.map(db => db.terminate()));
    }
  });
}

both("deletes the profile, photo, library, username, phones, reset and email records and Auth user, and nobody else's", async create => {
  const h = await create();
  const res = await h.send(token(UID));
  assert.deepEqual([...answer(res), res.headers["Cache-Control"]], [...DELETED, "no-store"]);
  await assertAllGone(h);
  const data = await marker(h);
  assert.deepEqual(Object.keys(data).sort(), ["deletedAt", "expiresAt"]);
  assert.deepEqual([data.deletedAt.toMillis(), data.expiresAt.toMillis()], [START, START + 2 * HOUR]);
  assert.deepEqual(answer(await h.send(token(UID))), UNAUTHORIZED);
  await assertAllGone(h);
});

// How to interrupt each step: the object it calls, the method and which call.
const STEPS = {
  marker: null, season_alerts: ["db", "runTransaction", 1], usernames: ["db", "runTransaction", 2],
  library: ["db", "recursiveDelete", 1], profile: ["db", "recursiveDelete", 2], resets: ["db", "runTransaction", 3],
  confirmations: ["db", "runTransaction", 4], usernames_again: ["db", "runTransaction", 5],
  season_alerts_again: ["db", "runTransaction", 6],
  document: ["db", "recursiveDelete", 3], auth_user: ["auth", "deleteUser", 1],
};
function interrupt(h, step, run) {
  if (STEPS[step]) return onCall(h[STEPS[step][0]], STEPS[step][1], STEPS[step][2], run);
  const collection = h.db.collection.bind(h.db);
  h.db.collection = name => (name !== "deletions" ? collection(name) : {doc: id => {
    h.db.collection = collection;
    const ref = collection(name).doc(id);
    return {set: data => run(() => ref.set(data))};
  }});
}

both("a failure at any step leaves the Auth user, and trying again finishes", async create => {
  for (const step of Object.keys(STEPS)) {
    const h = await create();
    interrupt(h, step, async () => { throw failure(13); });
    assert.deepEqual(answer(await h.send(token(UID))), INCOMPLETE, step);
    assert.equal(h.auth.accounts.has(UID), true, step);
    assert.deepEqual(h.logs.filter(({level}) => level === "error"),
      [{level: "error", message: "Account deletion step failed", fields: {step, code: 13}}]);
    assert.deepEqual(answer(await h.send(token(UID))), DELETED, step);
    await assertAllGone(h, step);
  }
});

both("a step that went through but lost its reply is safe to repeat", async create => {
  for (const step of Object.keys(STEPS)) {
    const h = await create();
    interrupt(h, step, async original => {
      await original();
      throw new Error("lost");
    });
    assert.deepEqual(answer(await h.send(token(UID))), INCOMPLETE, step);
    // Once the Auth user is gone the token no longer works, and nothing is left to do.
    assert.deepEqual(answer(await h.send(token(UID))), step === "auth_user" ? UNAUTHORIZED : DELETED, step);
    await assertAllGone(h, step);
  }
});

both("writes made between the two passes are removed", async create => {
  const h = await create();
  const late = {[`users/${UID}`]: {username: "late_name"}, [`users/${UID}/library/9`]: {showID: 9},
    [`users/${UID}/profile/photo`]: {jpeg: "late"}, "usernames/late_name": {uid: UID}};
  interrupt(h, "resets", async original => {
    const count = await original();
    for (const [path, data] of Object.entries(late)) await h.db.doc(path).set(data);
    return count;
  });
  assert.deepEqual(answer(await h.send(token(UID))), DELETED);
  assert.deepEqual(await stored(h, late), {});
  await assertAllGone(h);
});

both("the marker comes first, the profile document just before the Auth user, and nothing after it", async create => {
  const h = await create();
  const profileExists = async () => (await h.db.doc(`users/${UID}`).get()).exists;
  const seen = [];
  interrupt(h, "usernames", async original => { seen.push(Boolean(await marker(h))); return original(); });
  interrupt(h, "document", async original => { seen.push(await profileExists()); return original(); });
  interrupt(h, "auth_user", async original => {
    seen.push(await profileExists());
    assert.deepEqual(await stored(h, MINE), {});
    for (const method of ["runTransaction", "recursiveDelete", "collection", "doc"]) {
      h.db[method] = () => { throw new Error("used after the Auth user"); };
    }
    return original();
  });
  assert.deepEqual(answer(await h.send(token(UID))), DELETED);
  assert.deepEqual(seen, [true, true, false]);
});

both("what a phone's last call wrote about the limits during the deletion goes too", async create => {
  const h = await create();
  interrupt(h, "library", async original => {
    await h.db.doc(alertLimits(UID)).set({shows: {window: 1, count: 2}});
    return original();
  });
  assert.deepEqual(answer(await h.send(token(UID))), DELETED);
  await assertAllGone(h);
});

both("a username held by someone else survives, whatever the profile says", async create => {
  const h = await create();
  await h.db.doc(`users/${UID}`).set({username: "other_name"});
  assert.deepEqual(answer(await h.send(token(UID))), DELETED);
  await assertAllGone(h);
});

test("a username that changes hands while it is being released survives", async () => {
  const h = await memory();
  // The transaction reads the claim before this runs and commits after it.
  // The first transaction deletes the account's phones.
  h.db.hooks.push(undefined, stage => stage === "before" && queueMicrotask(() => h.db.docs.set(`usernames/${USERNAME}`, {uid: "other"})));
  assert.deepEqual(answer(await h.send(token(UID))), DELETED);
  assert.equal(h.db.aborted, 1);
  assert.deepEqual(h.db.docs.get(`usernames/${USERNAME}`), {uid: "other"});
});

both("two calls at once delete the account once and don't fail each other", async create => {
  const h = await create();
  const results = await Promise.all([h.send(token(UID)), h.send(token(UID))]);
  assert.deepEqual(results.map(answer), [DELETED, DELETED]);
  await assertAllGone(h);
});

both("an account without a profile, username or reset records can be deleted", async create => {
  const h = await create();
  for (const path of Object.keys(MINE)) await h.db.doc(path).delete();
  assert.deepEqual(answer(await h.send(token(UID))), DELETED);
  await assertAllGone(h);
});

both("an unfinished deletion renews its marker on every attempt", async create => {
  const h = await create();
  for (const at of [START, START + 3 * HOUR]) {
    h.clock.now = at;
    h.auth.fail.deleteUser = failure("auth/internal-error");
    assert.deepEqual(answer(await h.send(token(UID))), INCOMPLETE);
    assert.equal((await marker(h)).expiresAt.toMillis(), at + 2 * HOUR);
  }
});

both("an open password reset ends with the account, and a waiting email isn't sent", async create => {
  const h = await create();
  const reset = await resetHarness({db: h.db, auth: h.auth});
  await h.db.doc(`${JOBS}/pending`).delete();
  await h.db.doc(`${JOBS}/other`).delete();
  await h.db.doc(`${JOBS}/mine`).delete();
  const {challengeId, code} = await reset.start(EMAIL);
  const {ticket} = (await reset.verify(challengeId, code)).body;
  assert.equal((await reset.post("requestPasswordReset", {email: EMAIL})).code, 202);
  assert.deepEqual(answer(await h.send(token(UID))), DELETED);
  assert.deepEqual((await h.db.collection(CHALLENGES).get()).docs.filter(doc => doc.data().uid === UID), []);
  await reset.work();
  assert.equal(reset.mailer.outbox.length, 1);
  assert.deepEqual(answer(await reset.verify(challengeId, code)), [410, {error: "start_again"}]);
  assert.deepEqual(answer(await reset.complete(challengeId, ticket)), [410, {error: "start_again"}]);
});

/** Checks that a refused call changed nothing. */
async function assertUntouched(h, run) {
  const before = structuredClone(h.db.docs);
  await run();
  assert.deepEqual(h.db.docs, before);
  assert.equal(h.auth.calls.includes("deleteUser"), false);
}

test("missing, malformed, unknown, revoked and disabled tokens all get the same 401", async () => {
  const h = await memory();
  await assertUntouched(h, async () => {
    const missing = await h.send(null);
    const expected = answer(missing);
    assert.deepEqual([...expected, missing.headers["Cache-Control"]], [...UNAUTHORIZED, "no-store"]);
    for (const header of ["", "Bearer", "Bearer x", "Basic a.b.c", "Bearer a.b.c d", token("nobody"), "Bearer a." + "b".repeat(5000) + ".c"]) {
      assert.deepEqual(answer(await h.send(header)), expected, header.slice(0, 20));
    }
    h.auth.accounts.get(UID).revoked = true;
    assert.deepEqual(answer(await h.send(token(UID))), expected, "revoked");
    Object.assign(h.auth.accounts.get(UID), {revoked: false, disabled: true});
    assert.deepEqual(answer(await h.send(token(UID))), expected, "disabled");
    for (const code of ["auth/id-token-expired", "auth/argument-error"]) {
      h.auth.fail.verifyIdToken = failure(code);
      assert.deepEqual(answer(await h.send(token(UID))), expected, code);
    }
  });
});

test("a guest or any other kind of sign-in is not allowed", async () => {
  const h = await memory();
  await assertUntouched(h, async () => {
    for (const header of [token("guest", "anonymous"), token(UID, "apple.com"), token(UID, "")]) {
      assert.deepEqual(answer(await h.send(header)), [403, {error: "not_allowed"}]);
    }
  });
});

test("a token that couldn't be checked is 503, not 401", async () => {
  for (const [code, healthy] of [["auth/argument-error", false], ["auth/internal-error", true], ["app/network-error", true]]) {
    const h = await memory({keyHealth: {healthy: async () => healthy}});
    h.auth.fail.verifyIdToken = failure(code);
    await assertUntouched(h, async () =>
      assert.deepEqual(answer(await h.send(token(UID))), [503, {error: "unavailable"}], code));
  }
  const h = await memory({verifyTimeoutMs: 5});
  h.auth.verifyIdToken = () => new Promise(() => {});
  assert.deepEqual(answer(await h.send(token(UID))), [503, {error: "unavailable"}]);
});

test("no token is accepted when unsigned ones could be", async () => {
  const h = await memory({acceptTokens: false});
  await assertUntouched(h, async () => assert.deepEqual(answer(await h.send(token(UID))), UNAUTHORIZED));
  assert.deepEqual(h.auth.calls, []);
});

test("only a POST with exactly the confirmation is accepted, so a uid in the body is refused", async () => {
  const h = await memory();
  await assertUntouched(h, async () => {
    for (const body of [null, [], "delete-account", {}, {confirm: "yes"}, {confirm: true}, {uid: "other"},
      {...CONFIRM, uid: "other"}, {...CONFIRM, email: EMAIL}, {...CONFIRM, username: USERNAME}]) {
      assert.deepEqual(answer(await h.send(token(UID), {body})), [400, {error: "invalid_request"}], JSON.stringify(body));
    }
    assert.equal((await h.send(token(UID), {originalUrl: "/?uid=other"})).code, 400);
    const get = await h.send(token(UID), {method: "GET"});
    assert.deepEqual([...answer(get), get.headers.Allow], [405, {error: "method_not_allowed"}, "POST"]);
    assert.deepEqual(answer(await h.send(token(UID), {headers: {"content-type": "text/plain"}})),
      [415, {error: "unsupported_media_type"}]);
  });
  assert.deepEqual(h.auth.calls, []);
});

test("a network over its limit is refused before its token is looked at", async () => {
  const h = await memory();
  let refused;
  for (let i = 0; i < 200 && refused?.code !== 429; i++) refused = await h.send(token("nobody"));
  assert.deepEqual([...answer(refused), refused.headers["Retry-After"]],
    [429, {error: "rate_limited", retryAfter: 60}, "60"]);
  h.auth.calls.length = 0;
  assert.equal((await h.send(token(UID))).code, 429);
  assert.deepEqual(h.auth.calls, []);
  assert.deepEqual(answer(await h.send(token(UID), {network: "203.0.113.9"})), DELETED);
});

test("an account can try again several times, then waits, without holding up others", async () => {
  const h = await memory();
  h.auth.fail.deleteUser = failure("auth/internal-error");
  const attempt = i => h.send(token(UID), {network: `203.0.113.${i}`});
  let tries = 0;
  while ((await attempt(tries)).code === 500) tries++;
  assert.ok(tries >= 5 && tries < 20, String(tries));
  const refused = await attempt(100);
  assert.deepEqual([...answer(refused), refused.headers["Retry-After"]],
    [429, {error: "rate_limited", retryAfter: 60}, "60"]);
  h.auth.fail = {};
  assert.equal((await h.send(token("other"), {network: "203.0.113.101"})).code, 200);
  h.clock.now += MINUTE;
  assert.deepEqual(answer(await attempt(102)), DELETED);
});

test("a step that hangs is answered, and the steps after it don't run", async () => {
  const h = await memory({deadlineMs: 30});
  interrupt(h, "library", () => new Promise(() => {}));
  assert.deepEqual(answer(await h.send(token(UID))), INCOMPLETE);
  assert.equal(h.auth.calls.includes("deleteUser"), false);
  assert.ok(h.db.docs.has(`users/${UID}`));
});

test("logs hold outcomes and counts, never an email, username, uid or token", async () => {
  const h = await memory();
  const secret = token(UID);
  const text = `message text ${UID} ${EMAIL} ${USERNAME} ${secret}`;
  const failures = logs => logs.filter(({level}) => level === "error").map(({fields}) => fields);
  // A code is logged only in a known shape; one that could name someone becomes "unknown".
  const codes = [["auth/internal-error", "auth/internal-error"], ["ECONNRESET", "ECONNRESET"], [14, 14], [undefined, "unknown"],
    ...[`users/${UID}`, `auth/${UID}`, `auth/${USERNAME}`, EMAIL, USERNAME, text].map(code => [code, "unknown"])];
  for (const [code, logged] of codes) {
    const leaky = Object.assign(new Error(text), {code, details: text});
    for (const step of Object.keys(STEPS)) {
      const failing = await memory({retry: {attempts: 1}});
      interrupt(failing, step, async () => { throw leaky; });
      assert.deepEqual(answer(await failing.send(secret)), INCOMPLETE);
      assert.deepEqual(failures(failing.logs), [{step, code: logged}]);
      h.logs.push(...failing.logs);
    }
    const unverified = await memory();
    unverified.auth.fail.verifyIdToken = leaky;
    assert.equal((await unverified.send(secret)).code, 503);
    assert.deepEqual(failures(unverified.logs), [{step: "verify", code: logged}]);
    h.logs.push(...unverified.logs);
  }
  await h.send(token("guest", "anonymous"));
  assert.deepEqual(answer(await h.send(secret)), DELETED);
  h.clock.now += MINUTE;
  await h.send(null);
  assert.deepEqual(h.logs.find(({message}) => message === "Account deletion finished"),
    {level: "info", message: "Account deletion finished", fields: {season_alerts: 3, usernames: 1, resets: 2, confirmations: 3,
      usernames_again: 0, season_alerts_again: 0}});
  const outcomes = h.logs.filter(({message}) => message === "Account deletion outcomes").map(({fields}) => fields.outcome);
  for (const outcome of ["incomplete", "unavailable", "not_allowed", "deleted", "unauthorized"]) assert.ok(outcomes.includes(outcome), outcome);
  const logged = JSON.stringify(h.logs);
  for (const value of [UID, EMAIL, USERNAME, secret.slice(7), "message text", "198.51.100.20"]) {
    assert.equal(logged.includes(value), false, value);
  }
});

"use strict";

// One change at a time per account: the lock, and how the password reset uses it.

const assert = require("node:assert/strict");
const test = require("node:test");
const {readLock, releaseLock, untilNextSecond, LOCKS, LOCK_MS} = require("../account-changes");
const {COMPLETE_MS} = require("../password-reset");
const {LIMITS, SWITCH_DOC} = require("../password-reset-store");
const {memoryAuth, memoryFirestore, resetHarness, failure, HASH_KEY, START, PATIENT_DEADLINES} = require("./password-reset-fixture.cjs");

const LOCK = LOCKS + "/known";
const EMAIL = "known@example.test";
const busy = seconds => [429, {error: "rate_limited", retryAfter: seconds}];

test("a lock is taken once, ends by itself after two minutes, and only its holder can give it back", async () => {
  const db = memoryFirestore();
  const take = (call, at) => db.runTransaction(async tx => {
    const lock = await readLock(tx, db, "known", at);
    if (!lock.busy) lock.take(call);
    return lock.busy;
  });
  assert.equal(await take("first", START), null);
  assert.deepEqual(await take("second", START + 1000), {outcome: "rate_limited", retryAfter: 119});
  await releaseLock(db, {uid: "known", call: "second"});
  assert.ok(db.docs.has(LOCK));
  assert.deepEqual(await take("second", START + LOCK_MS - 1), {outcome: "rate_limited", retryAfter: 1});
  assert.equal(await take("second", START + LOCK_MS), null);
  await releaseLock(db, {uid: "known", call: "first"});
  assert.equal(db.docs.get(LOCK).call, "second");
  await releaseLock(db, {uid: "known", call: "second"});
  assert.equal(db.docs.has(LOCK), false);
  // Nothing about the change itself is kept.
  await take("third", START);
  assert.deepEqual(Object.keys(db.docs.get(LOCK)).sort(), ["call", "expiresAt"]);
  assert.ok(COMPLETE_MS < LOCK_MS);
});

test("sessions are ended in the next whole second", () => {
  assert.deepEqual([0, 1, 999].map(ms => untilNextSecond(START + ms)), [1010, 1009, 11]);
});

/** A reset whose code was right. */
async function ready(options) {
  const h = await resetHarness({db: memoryFirestore(), auth: memoryAuth([{uid: "known", email: EMAIL}]), ...options});
  const {challengeId, code} = await h.start(EMAIL);
  const {ticket} = (await h.verify(challengeId, code)).body;
  const finish = async options => {
    const {code: status, body} = await h.complete(challengeId, ticket, undefined, options);
    return [status, body];
  };
  return {...h, finish, locked: () => h.db.docs.has(LOCK)};
}

test("a reset that finds the account being changed is told to wait, and its ticket still works afterwards", async () => {
  const h = await ready();
  h.db.docs.set(LOCK, {call: "someone", expiresAt: new Date(START + 90_000)});
  h.auth.calls.length = 0;
  assert.deepEqual(await h.finish(), busy(90));
  assert.deepEqual([h.auth.calls, h.mailer.outbox.length], [[], 1]);
  assert.equal(h.db.docs.get(LOCK).call, "someone");
  h.clock.now += 90_000;
  assert.deepEqual(await h.finish(), [200, {status: "changed"}]);
  assert.equal(h.locked(), false);
});

test("the lock is held while the password changes, and given back once the outcome is known", async () => {
  const outcomes = {
    changed: [{}, 200], "a refused password": [{updateUser: failure("auth/weak-password")}, 400],
    "no such account": [{updateUser: failure("auth/user-not-found")}, 410],
    "a failed first read": [{getUser: failure("auth/internal-error")}, 503],
    "a write Firebase refused": [{updateUser: Object.assign(failure("auth/internal-error"), {refused: true})}, 429],
    "a failed clean-up": [{generateVerifyAndChangeEmailLink: failure("auth/internal-error")}, 200],
  };
  for (const [name, [fail, status]] of Object.entries(outcomes)) {
    const h = await ready();
    const held = [];
    const {updateUser} = h.auth;
    h.auth.updateUser = (...args) => { held.push(h.locked()); return updateUser(...args); };
    h.auth.fail = fail;
    assert.equal((await h.finish())[0], status, name);
    assert.deepEqual([held, h.locked()], [fail.getUser ? [] : [true], false], name);
  }
});

test("after a write Firebase refused, the same ticket works again and nothing is counted, even with the switch off", async () => {
  for (const [error, answer] of [[Object.assign(failure("auth/internal-error"), {refused: true}), busy(30)],
    [failure("auth/weak-password"), [400, {error: "weak_password"}]]]) {
    const h = await ready();
    const counts = async () => (await h.db.collection(LIMITS).get()).docs.map(doc => doc.data().at.length).sort();
    const {updateUser} = h.auth;
    h.auth.updateUser = async () => {
      h.auth.updateUser = updateUser;
      await h.db.doc(SWITCH_DOC).set({enabled: false});
      throw error;
    };
    const before = await counts();
    assert.deepEqual(await h.finish(), answer);
    assert.equal(h.locked(), false);
    // Only the network's try stays counted.
    assert.deepEqual((await counts()).length, before.length + 1);
    assert.equal((await counts()).reduce((sum, n) => sum + n), before.reduce((sum, n) => sum + n) + 1);
    assert.deepEqual((await h.jobs()).length, 0);
    await h.db.doc(SWITCH_DOC).set({enabled: true});
    assert.deepEqual(await h.finish(), [200, {status: "changed"}]);
  }
});

test("after a write without an answer the lock stays until it expires", async () => {
  const h = await ready();
  h.auth.updateUser = () => new Promise(() => {});
  const via = h.build({completeDeadlines: {...PATIENT_DEADLINES, updateMs: 50}});
  assert.equal((await h.finish({via}))[0], 503);
  assert.equal(h.db.docs.get(LOCK).expiresAt.getTime(), START + LOCK_MS);
});

test("a reset writes through the direct client, which gets the time that is left", async () => {
  const calls = [];
  const h = await ready();
  const via = h.build({hashKey: HASH_KEY, completeDeadlines: {...PATIENT_DEADLINES, updateMs: 5000},
    updateAccount: async (...args) => { calls.push(args); }});
  h.auth.calls.length = 0;
  assert.equal((await h.finish({via}))[0], 200);
  const [[uid, properties, {timeoutMs}]] = calls;
  assert.deepEqual([calls.length, uid, properties], [1, "known", {password: "a new password", email: EMAIL, emailVerified: true}]);
  assert.ok(timeoutMs > 3000 && timeoutMs <= 5000);
  assert.equal(h.auth.calls.includes("updateUser"), false);
});

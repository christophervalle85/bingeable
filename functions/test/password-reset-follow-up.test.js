"use strict";

// What a finished reset does after the password: the address is confirmed,
// other sessions end, pending changes of address end, and what fails is done
// again by a follow-up job.

const assert = require("node:assert/strict");
const test = require("node:test");
const {memoryAuth, memoryFirestore, resetHarness, token, failure, HASH_KEY, START, PATIENT_DEADLINES} =
  require("./password-reset-fixture.cjs");
const {createAccountDeletion} = require("../account-deletion");
const {withDeadline} = require("../account-request");
const {createPasswordResetStore, CHALLENGES, FOLLOW_UP_MS, JOBS, LATE_WRITE_MS, SWITCH_DOC} = require("../password-reset-store");

const MINUTE = 60_000;
const HOUR = 60 * MINUTE;
const DAY = 24 * HOUR;
const EMAIL = "known@example.test";
const CHANGED = [200, {status: "changed"}];
const AGAIN = {message: "Password reset email job will be tried again"};
const LINK = /link-code|https?:|oobCode/;
const never = () => new Promise(() => {});

/** A reset whose code was right. `finish` completes it, and `steps` lists what that did, in order. */
async function ready(options = {}) {
  const auth = memoryAuth([{uid: "known", email: EMAIL}, {uid: "second", email: "second@example.test"}]);
  const steps = [];
  const h = await resetHarness({db: memoryFirestore(), auth, sleep: async ms => { steps.push(["sleep", ms]); }, ...options});
  const {challengeId, code} = await h.start(EMAIL);
  const {ticket} = (await h.verify(challengeId, code)).body;
  for (const name of ["getUser", "updateUser", "revokeRefreshTokens", "generateVerifyAndChangeEmailLink"]) {
    const run = auth[name];
    auth[name] = (...args) => { steps.push([name, ...args]); return run(...args); };
  }
  const send = h.mailer.sendPasswordChanged;
  h.mailer.sendPasswordChanged = message => { steps.push(["notice", message.to, message.signedOut]); return send(message); };
  const finish = async options => {
    const {code: status, body} = await h.complete(challengeId, ticket, "a new password", options);
    return [status, body];
  };
  const errors = () => h.logs.filter(({level}) => level === "error").map(({message, fields}) => fields ?? message);
  return {...h, steps, names: () => steps.map(([name]) => name), finish, errors, challengeId,
    account: auth.accounts.get("known")};
}

const ROUND = ["sleep", "revokeRefreshTokens", "generateVerifyAndChangeEmailLink", "getUser"];

test("a finished reset confirms the address with the password, then ends sessions and pending changes, in this order", async () => {
  const h = await ready();
  h.auth.changes.set(EMAIL, "other@example.test");
  h.clock.now = START + 250;
  assert.deepEqual(await h.finish(), CHANGED);
  const [nobody] = h.steps.filter(([name]) => name === "generateVerifyAndChangeEmailLink").map(args => args[2]);
  assert.match(nobody, /^[0-9a-f]{32}@example\.invalid$/);
  assert.deepEqual(h.steps, [
    ["getUser", "known"],
    ["updateUser", "known", {password: "a new password", email: EMAIL, emailVerified: true}],
    // To the next whole second, and a little more.
    ["sleep", 760],
    ["revokeRefreshTokens", "known"],
    ["generateVerifyAndChangeEmailLink", EMAIL, nobody],
    ["getUser", "known"],
    ["notice", EMAIL, true],
  ]);
  assert.deepEqual([h.account.email, h.account.emailVerified, h.auth.changes.get(EMAIL)], [EMAIL, true, nobody]);
  assert.deepEqual([await h.jobs(), h.errors()], [[], []]);
});

test("other sessions are ended only after the wait, which lasts into the next second", async () => {
  for (const [offset, wait] of [[0, 1010], [1, 1009], [999, 11]]) {
    let wake;
    const h = await ready({sleep: ms => {
      assert.equal(ms, wait);
      return new Promise(resolve => { wake = resolve; });
    }});
    h.clock.now = START + offset;
    const done = h.finish();
    // Enough turns to reach the wait, and to pass it if it isn't kept.
    for (let i = 0; i < 500; i++) await new Promise(resolve => setImmediate(resolve));
    assert.ok(wake, "it waits");
    assert.deepEqual(h.names(), ["getUser", "updateUser"]);
    wake();
    assert.deepEqual(await done, CHANGED);
    assert.equal(h.account.revoked, true);
  }
});

test("a password Firebase refuses leaves the address, sessions and pending changes alone", async () => {
  const h = await ready();
  h.auth.fail.updateUser = failure("auth/weak-password");
  assert.deepEqual(await h.finish(), [400, {error: "weak_password"}]);
  assert.deepEqual(h.names(), ["getUser", "updateUser"]);
  assert.deepEqual([h.account.emailVerified, await h.jobs()], [undefined, []]);
});

test("ending pending changes is tried twice, and a second try that works needs no follow-up", async () => {
  const h = await ready();
  const {generateVerifyAndChangeEmailLink: end} = h.auth;
  let tries = 0;
  h.auth.generateVerifyAndChangeEmailLink = async (...args) => {
    if (++tries === 1) throw failure("auth/internal-error");
    return end(...args);
  };
  assert.deepEqual(await h.finish(), CHANGED);
  assert.equal(tries, 2);
  assert.deepEqual([await h.jobs(), h.errors()], [[], []]);
});

test("when pending changes can't be ended the answer is still changed, and one follow-up is queued", async () => {
  const cases = {
    refused: [async () => { throw failure("auth/internal-error"); }, "auth/internal-error"],
    "an empty answer": [async () => "", "app/empty-reply"],
    "no answer": [async () => undefined, "app/empty-reply"],
    "too slow": [never, "ETIMEDOUT"],
  };
  for (const [name, [end, code]] of Object.entries(cases)) {
    const h = await ready();
    const works = h.auth.generateVerifyAndChangeEmailLink;
    let tries = 0;
    h.auth.generateVerifyAndChangeEmailLink = () => { tries++; return end(); };
    const via = h.build({completeDeadlines: {...PATIENT_DEADLINES, stepMs: 50}});
    assert.deepEqual(await h.finish({via}), CHANGED, name);
    assert.equal(tries, 2, name);
    assert.deepEqual(h.errors(), [{step: "cancel", code}], name);
    assert.equal(h.mailer.outbox.at(-1).subject, "Your password was changed");
    assert.match(h.mailer.outbox.at(-1).text, /signed out/);
    assert.equal((await h.jobs()).length, 1, name);

    h.auth.generateVerifyAndChangeEmailLink = works;
    h.steps.length = 0;
    await h.work();
    assert.deepEqual(h.names(), ["getUser", "generateVerifyAndChangeEmailLink"], name);
    assert.deepEqual(await h.jobs(), [], name);
    assert.match(h.auth.changes.get(EMAIL), /@example\.invalid$/);
  }
});

test("a failed sign-out of other sessions or a failed second read queues one follow-up, which signs nobody out", async () => {
  const cases = {
    revokeRefreshTokens: ["revoke", false],
    getUser: ["read", true],
  };
  for (const [method, [step, signedOut]] of Object.entries(cases)) {
    const h = await ready();
    const {updateUser} = h.auth;
    h.auth.updateUser = async (...args) => {
      await updateUser(...args);
      h.auth.fail[method] = failure("auth/internal-error");
    };
    assert.deepEqual(await h.finish(), CHANGED);
    assert.deepEqual(h.errors(), [{step, code: "auth/internal-error"}]);
    assert.deepEqual(h.steps.at(-1), ["notice", EMAIL, signedOut]);
    assert.equal(h.names().includes("generateVerifyAndChangeEmailLink"), true);
    assert.equal((await h.jobs()).length, 1);
    h.auth.fail = {};
    h.steps.length = 0;
    await h.work();
    assert.deepEqual([h.names(), await h.jobs()], [["getUser", "generateVerifyAndChangeEmailLink"], []]);
  }
});

test("a sign-out that fails after the reply isn't started again", async () => {
  const h = await ready();
  const pending = [];
  h.auth.revokeRefreshTokens = () => new Promise((_, reject) => { pending.push(reject); });
  const via = h.build({completeDeadlines: {...PATIENT_DEADLINES, stepMs: 50}});
  assert.deepEqual(await h.finish({via}), CHANGED);
  assert.equal(pending.length, 2);
  for (const reject of pending) reject(failure("auth/internal-error"));
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(pending.length, 2);
  assert.deepEqual(h.errors(), [{step: "revoke", code: "ETIMEDOUT"}]);
});

test("a password write without an answer keeps today's reply and queues a follow-up that waits for a late write", async () => {
  const failing = async () => { throw failure("auth/internal-error"); };
  for (const [update, code] of [[never, "ETIMEDOUT"], [failing, "auth/internal-error"]]) {
    const h = await ready();
    h.auth.updateUser = update;
    const via = h.build({completeDeadlines: {...PATIENT_DEADLINES, updateMs: 50}});
    assert.deepEqual(await h.finish({via}), [503, {error: "unavailable"}]);
    assert.deepEqual(h.errors(), [{step: "complete", code}]);
    assert.equal(h.names().includes("revokeRefreshTokens"), false);
    assert.equal(h.mailer.outbox.length, 1);
    const jobs = await h.jobs();
    assert.equal(jobs.length, 1);
    // The ticket stays spent.
    assert.deepEqual(await h.finish(), [410, {error: "start_again"}]);
    assert.equal((await h.jobs()).length, 1);

    // It ends pending changes at once, and once more after the write can have arrived.
    await assert.rejects(h.work(), AGAIN);
    h.clock.now += LATE_WRITE_MS - 1;
    await assert.rejects(h.work(), AGAIN);
    assert.equal(h.auth.links.length, 2);
    h.clock.now += 1;
    await h.work();
    assert.deepEqual([h.auth.links.length, await h.jobs()], [3, []]);
    assert.equal(h.names().includes("revokeRefreshTokens"), false);
    // Waiting isn't a failure.
    assert.equal(h.errors().length, 1);
  }
});

test("an address that changed during the reset is set back, and the steps are repeated once", async () => {
  // At each of the points where it can happen.
  for (const point of ["sleep", "revokeRefreshTokens", "generateVerifyAndChangeEmailLink"]) {
    const h = await ready({sleep: async () => { h.steps.push(["sleep"]); move("sleep"); }});
    let moved = false;
    const move = at => {
      if (at !== point || moved) return;
      moved = true;
      h.account.email = "other@example.test";
      h.account.emailVerified = false;
    };
    for (const name of ["revokeRefreshTokens", "generateVerifyAndChangeEmailLink"]) {
      const run = h.auth[name];
      h.auth[name] = async (...args) => { const result = await run(...args); move(name); return result; };
    }
    assert.deepEqual(await h.finish(), CHANGED, point);
    // Without the second try that an address without an account causes.
    const names = h.names().filter((name, i, all) => name !== all[i - 1]);
    assert.deepEqual(names, ["getUser", "updateUser", ...ROUND, "updateUser", ...ROUND, "notice"], point);
    const second = h.steps.findLast(([name]) => name === "updateUser");
    assert.deepEqual(second, ["updateUser", "known", {email: EMAIL, emailVerified: true}]);
    assert.deepEqual([h.account.email, h.account.emailVerified], [EMAIL, true]);
    assert.match(h.auth.changes.get(EMAIL), /@example\.invalid$/);
    assert.deepEqual(h.steps.at(-1), ["notice", EMAIL, true]);
    assert.deepEqual(await h.jobs(), [], point);
  }
});

test("an address that can't be set back is logged as an error, once per try, and followed up", async () => {
  const h = await ready();
  const {updateUser} = h.auth;
  h.auth.updateUser = async (...args) => {
    await updateUser(...args);
    h.account.email = "other@example.test";
    h.auth.fail.updateUser = failure("auth/email-already-exists");
  };
  assert.deepEqual(await h.finish(), CHANGED);
  assert.equal(h.steps.filter(([name]) => name === "updateUser").length, 2);
  assert.deepEqual(h.steps.at(-1), ["notice", EMAIL, true]);
  const different = "Password reset account has a different address than the one confirmed";
  const missing = {step: "cancel", code: "auth/email-not-found"};
  assert.deepEqual(h.errors(), [missing, {step: "address", code: "auth/email-already-exists"}, missing, different]);
  assert.equal((await h.jobs()).length, 1);
  // Reported once more, by the run that ends it.
  await assert.rejects(h.work(), AGAIN);
  assert.equal(h.errors().length, 4);
  h.clock.now += LATE_WRITE_MS;
  await h.work();
  assert.deepEqual([h.errors().at(-1), h.errors().length], [different, 5]);
  // The job stays, to find the account by, and isn't run again.
  const [kept] = await h.jobs();
  assert.deepEqual([kept.data().uid, kept.data().review], ["known", "other_address"]);
  h.steps.length = 0;
  for (const via of [h.api, h.build({mailer: null})]) await via.sendPasswordResetCode(kept.id);
  assert.deepEqual([h.steps, h.errors().length, (await h.jobs()).length], [[], 5, 1]);
  assert.match(h.auth.changes.get("other@example.test"), /@example\.invalid$/);
  // The follow-up reports it and changes nothing.
  assert.equal(h.account.email, "other@example.test");
});

test("an account deleted at any point gets no notice, no follow-up and no error", async () => {
  for (const point of ["updateUser", "revokeRefreshTokens", "generateVerifyAndChangeEmailLink", "getUser"]) {
    const h = await ready();
    const run = h.auth[point];
    let calls = 0;
    h.auth[point] = async (...args) => {
      // The first read comes before the password.
      if (point !== "getUser" || ++calls === 2) h.auth.accounts.delete("known");
      return run(...args);
    };
    const expected = point === "updateUser" ? [410, {error: "start_again"}] : CHANGED;
    assert.deepEqual(await h.finish(), expected, point);
    assert.equal(h.mailer.outbox.length, 1, point);
    assert.deepEqual([await h.jobs(), h.errors()], [[], []], point);
  }
});

test("a follow-up is tried again until it works, and its account may be gone by then", async () => {
  const queued = async () => {
    const h = await ready();
    h.auth.fail.generateVerifyAndChangeEmailLink = failure("auth/internal-error");
    assert.deepEqual(await h.finish(), CHANGED);
    h.logs.length = 0;
    return h;
  };
  const h = await queued();
  for (const method of ["generateVerifyAndChangeEmailLink", "getUser"]) {
    h.auth.fail = {[method]: failure("auth/internal-error")};
    h.clock.now += HOUR;
    await assert.rejects(h.work(), AGAIN);
    assert.equal((await h.jobs()).length, 1);
  }
  assert.deepEqual(h.errors(), Array(2).fill({step: "follow_up", code: "auth/internal-error"}));
  h.auth.fail = {};
  const [{id}] = await h.jobs();
  await h.api.sendPasswordResetCode(id);
  assert.deepEqual(await h.jobs(), []);
  // Delivered again, it does nothing.
  h.steps.length = 0;
  await h.api.sendPasswordResetCode(id);
  assert.deepEqual([h.steps, h.mailer.outbox.length], [[], 2]);

  const gone = await queued();
  gone.auth.accounts.delete("known");
  await gone.work();
  assert.deepEqual([await gone.jobs(), gone.errors()], [[], []]);
});

test("a follow-up ends after 20 hours with an error, while the trigger still delivers it", async () => {
  const h = await ready();
  h.auth.fail.generateVerifyAndChangeEmailLink = failure("auth/internal-error");
  assert.deepEqual(await h.finish(), CHANGED);
  const [job] = await h.jobs();
  // Firebase delivers it again for 24 hours, up to 10 minutes apart.
  assert.ok(FOLLOW_UP_MS + 10 * MINUTE < DAY);
  // The clean-up of old documents comes after its end, and takes the challenge no earlier.
  const [challenge] = (await h.db.collection(CHALLENGES).get()).docs;
  assert.ok(job.data().purgeAt.toMillis() >= START + DAY);
  assert.ok(challenge.data().purgeAt.toMillis() >= job.data().purgeAt.toMillis());
  h.clock.now = START + FOLLOW_UP_MS - 1;
  await assert.rejects(h.work(), AGAIN);
  h.clock.now += 1;
  h.steps.length = 0;
  await h.work();
  const ended = "Password reset follow-up ended without finishing";
  assert.deepEqual([h.steps, h.errors().at(-1)], [[], ended]);
  // Its job stays, to find the account by, and isn't run again.
  const [kept] = await h.jobs();
  assert.deepEqual([kept.data().uid, kept.data().review, kept.data().purgeAt], ["known", "unfinished", job.data().purgeAt]);
  for (const via of [h.api, h.build({mailer: null})]) await via.sendPasswordResetCode(kept.id);
  assert.deepEqual([h.steps, h.errors().filter(message => message === ended).length, (await h.jobs()).length], [[], 1, 1]);
});

test("a follow-up whose account has no address any more waits for a late write and is then reported", async () => {
  for (const arrives of [false, true]) {
    const h = await ready();
    const {updateUser} = h.auth;
    let land;
    h.auth.updateUser = (...args) => { land = () => updateUser(...args); return never(); };
    const via = h.build({completeDeadlines: {...PATIENT_DEADLINES, updateMs: 50}});
    assert.equal((await h.finish({via}))[0], 503);
    h.account.email = undefined;
    h.logs.length = 0;
    h.steps.length = 0;
    await assert.rejects(h.work(), AGAIN);
    // There is no address to end changes for, and nothing to report yet.
    assert.deepEqual([h.names(), h.errors(), (await h.jobs()).length], [["getUser"], [], 1]);
    if (arrives) await land();
    h.clock.now += LATE_WRITE_MS;
    await h.work();
    const reviews = (await h.jobs()).map(job => job.data().review);
    assert.deepEqual(reviews, arrives ? [] : ["other_address"]);
    assert.deepEqual(h.errors(), arrives ? [] : ["Password reset account has a different address than the one confirmed"]);
  }
});

test("a follow-up that can't be queued is logged and changes no answer", async () => {
  const fail = async (h, options) => {
    // The first transaction is the one that spends the ticket.
    h.db.hooks.push(() => {}, () => { throw failure(7); });
    const answer = await h.finish(options);
    assert.equal(h.db.hooks.length, 0);
    assert.ok(h.errors().some(fields => fields.step === "follow_up" && fields.code === 7));
    return answer;
  };
  const cancel = await ready();
  cancel.auth.fail.generateVerifyAndChangeEmailLink = failure("auth/internal-error");
  assert.deepEqual(await fail(cancel), CHANGED);
  const write = await ready();
  write.auth.fail.updateUser = failure("auth/internal-error");
  assert.deepEqual(await fail(write), [503, {error: "unavailable"}]);
});

test("when everything after the password hangs, the answer still comes in time and one follow-up is queued", async () => {
  const h = await ready();
  for (const name of ["revokeRefreshTokens", "generateVerifyAndChangeEmailLink"]) h.auth[name] = never;
  const {getUser} = h.auth;
  let reads = 0;
  h.auth.getUser = uid => (++reads === 1 ? getUser(uid) : never());
  // The limit of one step is far off, so only that of all of them together can end it.
  const via = h.build({completeDeadlines: {...PATIENT_DEADLINES, stepMs: 10_000, cleanUpMs: 200}});
  const startedAt = performance.now();
  assert.deepEqual(await withDeadline(h.finish({via}), 5_000), CHANGED);
  assert.ok(performance.now() - startedAt < 2_000);
  assert.deepEqual(h.errors(), ["revoke", "cancel", "read"].map(step => ({step, code: "ETIMEDOUT"})));
  assert.deepEqual([h.steps.at(-1), (await h.jobs()).length], [["notice", EMAIL, false], 1]);
});

test("a follow-up that hangs while it is queued doesn't hold up the answer", async () => {
  const cases = {
    generateVerifyAndChangeEmailLink: CHANGED,
    updateUser: [503, {error: "unavailable"}],
  };
  for (const [method, answer] of Object.entries(cases)) {
    const h = await ready();
    h.auth.fail[method] = failure("auth/internal-error");
    let transactions = 0;
    // The first is the one that spends the ticket.
    const db = {...h.db, runTransaction: body => (++transactions === 1 ? h.db.runTransaction(body) : never())};
    const via = h.build({db, completeDeadlines: {...PATIENT_DEADLINES, queueMs: 200}});
    assert.deepEqual(await withDeadline(h.finish({via}), 5_000), answer, method);
    assert.equal(transactions, 2);
    assert.ok(h.errors().some(({step, code}) => step === "follow_up" && code === "ETIMEDOUT"), method);
  }
});

test("a set-back without an answer that arrives later is followed up like any late write", async () => {
  let land = () => {};
  const h = await ready({sleep: async () => land()});
  const {updateUser, revokeRefreshTokens} = h.auth;
  h.auth.revokeRefreshTokens = async uid => {
    h.auth.revokeRefreshTokens = revokeRefreshTokens;
    h.account.email = "other@example.test";
    return revokeRefreshTokens(uid);
  };
  let writes = 0;
  h.auth.updateUser = (...args) => {
    if (++writes === 1) return updateUser(...args);
    // Arrives while the steps are being repeated.
    land = () => updateUser(...args);
    return never();
  };
  const via = h.build({completeDeadlines: {...PATIENT_DEADLINES, stepMs: 50}});
  assert.deepEqual(await h.finish({via}), CHANGED);
  assert.equal(h.account.email, EMAIL);
  assert.deepEqual(h.errors(), [{step: "cancel", code: "auth/email-not-found"}, {step: "address", code: "ETIMEDOUT"}]);
  const jobs = await h.jobs();
  assert.equal(jobs.length, 1);
  assert.equal(jobs[0].data().settledAt, h.clock.now + LATE_WRITE_MS);
});

test("without usable settings a follow-up stays and is tried again, and an email job is dropped", async () => {
  for (const broken of [{mailer: null}, {hashKey: "short"}]) {
    const h = await ready();
    h.auth.fail.generateVerifyAndChangeEmailLink = failure("auth/internal-error");
    assert.deepEqual(await h.finish(), CHANGED);
    h.auth.fail = {};
    const [{id}] = await h.jobs();
    const via = h.build(broken);
    h.logs.length = 0;
    h.steps.length = 0;
    await assert.rejects(via.sendPasswordResetCode(id), AGAIN);
    assert.deepEqual([h.errors(), h.steps], [[{step: "follow_up", code: "app/not-configured"}], []]);
    assert.equal([id, "\"known"].some(secret => JSON.stringify(h.logs).includes(secret)), false);
    // Once they are right again, it is done.
    await h.api.sendPasswordResetCode(id);
    assert.deepEqual([h.names(), await h.jobs()], [["getUser", "generateVerifyAndChangeEmailLink"], []]);

    await h.post("requestPasswordReset", {email: "second@example.test"});
    const [email] = await h.jobs();
    await via.sendPasswordResetCode(email.id);
    assert.deepEqual(await h.jobs(), []);

    // It doesn't wait for ever.
    await h.db.collection(JOBS).doc("old").set({followUp: true, uid: "known", expiresAt: h.clock.now});
    await via.sendPasswordResetCode("old");
    const [old] = await h.jobs();
    assert.deepEqual([old.data().review, h.errors().at(-1)], ["unfinished", "Password reset follow-up ended without finishing"]);
  }
});

test("a follow-up that fails for a disabled account is reported once and ends", async () => {
  const h = await ready();
  h.auth.fail.generateVerifyAndChangeEmailLink = failure("auth/user-disabled");
  assert.deepEqual(await h.finish(), CHANGED);
  h.account.disabled = true;
  h.logs.length = 0;
  await h.work();
  assert.deepEqual([await h.jobs(), h.errors()], [[], [{step: "follow_up", code: "auth/user-disabled"}]]);
});

test("a queue write whose reply was lost still leaves one follow-up", async () => {
  const h = await ready();
  h.auth.fail.generateVerifyAndChangeEmailLink = failure("auth/internal-error");
  h.db.hooks.push(() => {}, stage => { if (stage === "after") throw failure(14); });
  assert.deepEqual(await h.finish(), CHANGED);
  assert.equal((await h.jobs()).length, 1);
});

test("turning the feature off doesn't stop a follow-up", async () => {
  const h = await ready();
  h.auth.generateVerifyAndChangeEmailLink = async () => {
    await h.db.doc(SWITCH_DOC).set({enabled: false});
    throw failure("auth/internal-error");
  };
  assert.deepEqual(await h.finish(), CHANGED);
  assert.equal((await h.jobs()).length, 1);
  await assert.rejects(h.work(), AGAIN);
  h.auth.generateVerifyAndChangeEmailLink = async () => "https://auth.example.test/";
  await h.work();
  assert.deepEqual(await h.jobs(), []);
});

test("deleting the account deletes its follow-up, and none is queued once its records are gone", async () => {
  const h = await ready();
  h.auth.fail.generateVerifyAndChangeEmailLink = failure("auth/internal-error");
  assert.deepEqual(await h.finish(), CHANGED);
  // Late in its life, after documents past their time have been cleaned up.
  h.clock.now = (await h.jobs())[0].data().purgeAt.toMillis() - 1;
  for (const [path, data] of h.db.docs) if (data.purgeAt < new Date(h.clock.now)) h.db.docs.delete(path);
  // By now it has ended, and is only kept.
  await h.work();
  assert.deepEqual((await h.jobs()).map(job => job.data().review), ["unfinished"]);
  h.account.revoked = false;
  const deleteAccount = createAccountDeletion({db: h.db, auth: () => h.auth, keyHealth: {healthy: async () => true},
    log: {info() {}, warn() {}, error() {}}, now: () => h.clock.now, retry: {sleep: async () => {}}});
  const res = await h.post("deleteAccount", {confirm: "delete-account"}, {via: {deleteAccount},
    headers: {authorization: token("known")}});
  assert.equal(res.code, 200);
  assert.deepEqual([await h.jobs(), (await h.db.collection(CHALLENGES).get()).docs.length], [[], 0]);
  const store = createPasswordResetStore(h.db, {hashKey: HASH_KEY, dailySends: 10});
  await store.queueFollowUp({challengeId: h.challengeId, uid: "known", sentTo: "x", lateWrite: false});
  assert.deepEqual([await h.jobs(), (await h.db.collection(CHALLENGES).get()).docs.length], [[], 0]);
});

test("the link that ends pending changes is never logged, stored, emailed or returned", async () => {
  const h = await ready();
  const works = h.auth.generateVerifyAndChangeEmailLink;
  const replies = [];
  // Even an error that repeats the link, in its message or its code, stays out.
  const leaky = async (...args) => {
    const link = await works(...args);
    throw Object.assign(new Error(link), {code: link, link});
  };
  h.auth.generateVerifyAndChangeEmailLink = leaky;
  replies.push(await h.finish());
  const stored = [JSON.stringify([...h.db.docs])];
  const [job] = await h.jobs();
  assert.deepEqual(Object.keys(job.data()).toSorted(), ["expiresAt", "followUp", "purgeAt", "review",
    "sentTo", "settledAt", "uid"]);
  await assert.rejects(h.work(), error => error.message === AGAIN.message && error.cause === undefined && !LINK.test(error.stack));
  h.auth.generateVerifyAndChangeEmailLink = works;
  await h.work();
  // And a reset where all goes well.
  const {challengeId, code} = await h.start(EMAIL);
  const {ticket} = (await h.verify(challengeId, code)).body;
  const {code: status, body, headers} = await h.complete(challengeId, ticket);
  replies.push([status, body, headers]);
  h.clock.now += MINUTE;
  await h.verify(challengeId, code);
  stored.push(JSON.stringify([...h.db.docs]));
  assert.ok(h.auth.links.length >= 6 && h.auth.links.every(link => LINK.test(link)));
  for (const text of [...stored, JSON.stringify(h.logs), JSON.stringify(h.mailer.outbox), JSON.stringify(replies)]) {
    assert.doesNotMatch(text, LINK);
    assert.doesNotMatch(text, /example\.invalid/);
  }
  assert.equal(stored.some(text => text.includes("example.test")), false);
  assert.equal(JSON.stringify(h.logs).includes("\"known"), false);
});

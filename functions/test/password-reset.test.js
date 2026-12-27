"use strict";

const assert = require("node:assert/strict");
const {createHmac, randomBytes} = require("node:crypto");
const test = require("node:test");
const {Firestore} = require("firebase-admin/firestore");
const {memoryAuth, memoryFirestore, resetHarness, token, failure, wrong, HASH_KEY, START, PATIENT_DEADLINES} = require("./password-reset-fixture.cjs");
const {LOCK_MS} = require("../account-changes");
const {recipientPolicy, errorCode, CODE_MAIL_TIMEOUT_MS} = require("../password-reset");
const {LONGEST_SEND_MS} = require("../resend-transport");
const {createResetGate} = require("../password-reset-gate");
const {createPasswordResetStore, newCode, waitFor, CHALLENGES, JOBS, LIMITS, SWITCH_DOC} = require("../password-reset-store");
const {createResetMailer, createMemoryMailer, isAddress} = require("../reset-mail");

const host = process.env.FIRESTORE_EMULATOR_HOST;
const offline = /^127\.0\.0\.1:\d+$/.test(host ?? "");
const MINUTE = 60_000;
const HOUR = 60 * MINUTE;
const DAY = 24 * HOUR;
const UNAVAILABLE = {error: "unavailable"};
const START_AGAIN = {error: "start_again"};

const users = () => [
  {uid: "known", email: "known@example.test"}, {uid: "second", email: "second@example.test"},
  {uid: "disabled", email: "disabled@example.test", disabled: true},
  {uid: "guest", email: undefined, providerData: []},
  {uid: "apple", email: "apple@example.test", providerData: [{providerId: "apple.com"}]},
];

// Each case runs against the in-memory database, and against the Firestore
// emulator when one is running.
function both(name, body, options = {}) {
  test(name, async () => body(await resetHarness({db: memoryFirestore(), auth: memoryAuth(users()), ...options})));
  test(name + " (Firestore emulator)", {
    skip: offline ? false : "Set FIRESTORE_EMULATOR_HOST to a loopback Firestore emulator",
  }, async () => {
    const db = new Firestore({projectId: "demo-reset-" + randomBytes(5).toString("hex")});
    try {
      await body(await resetHarness({db, auth: memoryAuth(users()), ...options}));
    } finally {
      await db.terminate();
    }
  });
}

const network = i => `203.0.113.${i}`;

/** Requests and checks a code; resolves to what completing needs. */
async function verified(h, email, options) {
  const {challengeId, code} = await h.start(email, options);
  return {challengeId, ticket: (await h.verify(challengeId, code, options)).body.ticket};
}
const challenges = async h => (await h.db.collection(CHALLENGES).get()).docs.map(doc => doc.data());

both("a code sent by email changes the password once, signs other sessions out and sends a notice", async h => {
  const {challengeId, code} = await h.start("known@example.test");
  assert.deepEqual((await h.jobs()), []);
  assert.deepEqual(h.mailer.outbox.map(({to, subject}) => [to, subject]), [["known@example.test", "Your Bingeable code"]]);
  const verified = await h.verify(challengeId, code);
  assert.equal(verified.code, 200);
  assert.equal(verified.body.expiresIn, 300);
  const done = await h.complete(challengeId, verified.body.ticket);
  assert.deepEqual([done.code, done.body], [200, {status: "changed"}]);
  const account = h.auth.accounts.get("known");
  assert.deepEqual([account.password, account.revoked], ["a new password", true]);
  assert.equal(h.mailer.outbox.at(-1).subject, "Your password was changed");
  const again = await h.complete(challengeId, verified.body.ticket, "another password");
  assert.deepEqual([again.code, again.body], [410, START_AGAIN]);
  assert.equal(account.password, "a new password");
});

both("every kind of account gets the same answers, before and after the email job, with no Auth call", async h => {
  const seen = {};
  const addresses = ["known", "nobody", "disabled", "guest", "apple"];
  for (const [i, name] of addresses.entries()) {
    const options = {network: network(i + 1)};
    const answers = [];
    h.auth.calls.length = 0;
    const first = await h.post("requestPasswordReset", {email: name + "@example.test"}, options);
    const {challengeId} = first.body;
    assert.match(challengeId, /^[\w-]{43}$/);
    const answer = ({code, body, headers}) => answers.push([code, {...body, ...(body.challengeId && {challengeId: "id"})}, headers]);
    answer(first);
    answer(await h.verify(challengeId, "00000000", options));
    assert.deepEqual(h.auth.calls, []);
    await h.work();
    assert.equal((await h.jobs()).length, 0);
    answer(await h.verify(challengeId, "00000001", options));
    answer(await h.post("requestPasswordReset", {challengeId}, options));
    h.clock.now += MINUTE;
    answer(await h.post("requestPasswordReset", {challengeId}, options));
    await h.work();
    for (let i = 2; i < 6; i++) answer(await h.verify(challengeId, "0000000" + i, options));
    answer(await h.complete(challengeId, "x".repeat(43), "a new password", options));
    seen[name] = answers;
  }
  assert.deepEqual(seen.known[0].slice(0, 2), [202, {challengeId: "id", expiresIn: 600, resendIn: 60}]);
  assert.deepEqual(seen.known.map(([code, body]) => [code, body.error, body.attemptsLeft]).slice(1), [
    [422, "wrong_code", 4], [422, "wrong_code", 3], [429, "rate_limited", undefined], [202, undefined, undefined],
    [422, "wrong_code", 2], [422, "wrong_code", 1], [429, "too_many_tries", undefined], [429, "too_many_tries", undefined],
    [410, "start_again", undefined]]);
  for (const name of addresses) assert.deepEqual(seen[name], seen.known, name);
  assert.deepEqual(h.mailer.outbox.map(({to}) => to), ["known@example.test", "known@example.test"]);
});

both("a resend replaces the code and keeps the wrong tries; two resends a minute apart", async h => {
  const {challengeId, code} = await h.start("known@example.test");
  assert.equal((await h.verify(challengeId, wrong(code))).body.attemptsLeft, 4);
  const early = await h.post("requestPasswordReset", {challengeId});
  assert.deepEqual([early.code, early.body, early.headers["Retry-After"]], [429, {error: "rate_limited", retryAfter: 60}, "60"]);
  h.clock.now += MINUTE;
  const resent = await h.post("requestPasswordReset", {challengeId});
  assert.deepEqual([resent.code, resent.body], [202, {challengeId, expiresIn: 600, resendIn: 60}]);
  // The older code is refused at once, even before the new one is sent.
  assert.equal((await h.verify(challengeId, code)).body.attemptsLeft, 3);
  await h.work();
  assert.equal((await h.verify(challengeId, h.lastCode())).code, 200);
  h.clock.now += MINUTE;
  assert.equal((await h.post("requestPasswordReset", {challengeId})).code, 202);
  h.clock.now += MINUTE;
  assert.deepEqual((await h.post("requestPasswordReset", {challengeId})).body, START_AGAIN);
});

both("a resend before the first email job has run still reaches the account, with one email", async h => {
  const {body: {challengeId}} = await h.post("requestPasswordReset", {email: "known@example.test"});
  const [first] = await h.jobs();
  h.clock.now += MINUTE;
  await h.post("requestPasswordReset", {challengeId});
  await h.api.sendPasswordResetCode(first.id);
  assert.equal(h.mailer.outbox.length, 0);
  await h.work();
  assert.equal(h.mailer.outbox.length, 1);
  assert.equal((await h.verify(challengeId, h.lastCode())).code, 200);
});

both("codes, challenges, tickets and the lost-reply window end on time", async h => {
  const first = await h.start("known@example.test");
  h.clock.now += 10 * MINUTE - 1;
  assert.equal((await h.verify(first.challengeId, wrong(first.code))).code, 422);
  h.clock.now += 1;
  const late = await h.verify(first.challengeId, first.code);
  assert.deepEqual([late.code, late.body], [410, {error: "expired"}]);
  h.clock.now += 12 * MINUTE;
  // The challenge has 8 minutes left, so its new code does too.
  assert.equal((await h.post("requestPasswordReset", {challengeId: first.challengeId})).body.expiresIn, 480);
  h.clock.now += 8 * MINUTE;
  assert.deepEqual((await h.post("requestPasswordReset", {challengeId: first.challengeId})).body, {error: "expired"});

  const second = await h.start("known@example.test");
  const verified = await h.verify(second.challengeId, second.code);
  h.clock.now += MINUTE - 1;
  const replay = await h.verify(second.challengeId, second.code);
  assert.deepEqual([replay.code, replay.body], [200, {ticket: verified.body.ticket, expiresIn: 241}]);
  h.clock.now += 1;
  assert.deepEqual((await h.verify(second.challengeId, second.code)).body, START_AGAIN);
  h.clock.now += 4 * MINUTE;
  assert.deepEqual((await h.complete(second.challengeId, verified.body.ticket)).body, START_AGAIN);

  const third = await h.start("known@example.test");
  const {ticket} = (await h.verify(third.challengeId, third.code)).body;
  h.clock.now += 5 * MINUTE - 1;
  assert.equal((await h.complete(third.challengeId, ticket)).code, 200);
});

both("other people's challenges never use up an account's tries, and a change closes them", async h => {
  const mine = await h.start("known@example.test");
  const theirs = await h.start("known@example.test", {network: network(1)});
  for (let i = 0; i < 6; i++) await h.verify(theirs.challengeId, wrong(theirs.code), {network: network(1)});
  const pending = (await h.post("requestPasswordReset", {email: "known@example.test"}, {network: network(2)})).body;
  const other = await h.start("second@example.test", {network: network(3)});
  // `start` ran the pending job too.
  const {ticket} = (await h.verify(mine.challengeId, mine.code)).body;
  assert.equal((await h.complete(mine.challengeId, ticket)).code, 200);
  for (const challengeId of [theirs.challengeId, pending.challengeId]) {
    assert.deepEqual((await h.verify(challengeId, "00000000", {network: network(4)})).body, START_AGAIN);
  }
  assert.equal((await h.verify(other.challengeId, h.mailer.outbox.find(({to}) => to === "second@example.test")
    .text.match(/^\d{8}$/m)[0])).code, 200);
});

both("a job delivered twice sends one email and keeps the code that was sent", async h => {
  const {body: {challengeId}} = await h.post("requestPasswordReset", {email: "known@example.test"});
  const [{id}] = await h.jobs();
  await Promise.all([h.api.sendPasswordResetCode(id), h.api.sendPasswordResetCode(id)]);
  await h.api.sendPasswordResetCode(id);
  assert.equal(h.mailer.outbox.length, 1);
  assert.equal((await h.verify(challengeId, h.lastCode())).code, 200);
});

both("a completion is refused without a reason when the account can no longer be reset", async h => {
  const changes = {
    deleting: () => h.db.doc("deletions/known").set({deletedAt: 1}),
    disabled: account => { account.disabled = true; },
    passwordless: account => { account.providerData = [{providerId: "apple.com"}]; },
    moved: account => { account.email = "moved@example.test"; },
    gone: () => h.auth.accounts.delete("known"),
  };
  const original = structuredClone(h.auth.accounts.get("known"));
  for (const [name, change] of Object.entries(changes)) {
    h.clock.now += DAY;
    h.auth.accounts.set("known", structuredClone(original));
    const {challengeId, code} = await h.start("known@example.test");
    const {ticket} = (await h.verify(challengeId, code)).body;
    await change(h.auth.accounts.get("known"));
    h.auth.calls.length = 0;
    const res = await h.complete(challengeId, ticket);
    assert.deepEqual([res.code, res.body], [410, START_AGAIN], name);
    assert.equal(h.auth.calls.includes("updateUser"), false, name);
    if (name === "deleting") await h.db.doc("deletions/known").delete();
  }
});

// The same cases as "a deletion marker blocks writes until it expires" in firebase/profile-rules.test.cjs.
both("a deletion marker stops a code and a completion until it expires, or for good without an expiry", async h => {
  const deletion = h.db.doc("deletions/known");
  const markers = {
    none: [null, false],
    live: [offset => ({expiresAt: new Date(offset + HOUR)}), true],
    "about to expire": [offset => ({expiresAt: new Date(offset + 1)}), true],
    "expiring now": [offset => ({expiresAt: new Date(offset)}), false],
    expired: [offset => ({expiresAt: new Date(offset - HOUR)}), false],
    "without expiresAt": [offset => ({deletedAt: new Date(offset - DAY)}), true],
    "with an unusable expiresAt": [() => ({expiresAt: 1}), true],
  };
  for (const [name, [data, blocks]] of Object.entries(markers)) {
    h.clock.now += 2 * DAY;
    const {challengeId, code} = await h.start("known@example.test");
    const {ticket} = (await h.verify(challengeId, code)).body;
    if (data) await deletion.set(data(h.clock.now));
    const sent = h.mailer.outbox.length;
    await h.post("requestPasswordReset", {email: "known@example.test"});
    await h.work();
    assert.equal(h.mailer.outbox.length - sent, blocks ? 0 : 1, name);
    assert.equal((await h.complete(challengeId, ticket)).code, blocks ? 410 : 200, name);
    await deletion.delete();
  }
});

both("network, account and app-wide limits hold across two instances and open again at the window's edge", async h => {
  const second = h.build();
  const request = (email, net, i) => h.post("requestPasswordReset", {email}, {network: net, via: i % 2 ? second : h.api});
  const refused = (res, retryAfter) => assert.deepEqual([res.code, res.body, res.headers["Retry-After"]],
    [429, {error: "rate_limited", retryAfter}, String(retryAfter)]);

  for (let i = 0; i < 10; i++) assert.equal((await request(`a${i}@example.test`, network(1), i)).code, 202);
  refused(await request("b@example.test", network(1), 0), 3600);
  h.clock.now += HOUR - 1;
  refused(await request("b@example.test", network(1), 1), 1);
  h.clock.now += 1;
  for (let i = 0; i < 10; i++) assert.equal((await request(`c${i}@example.test`, network(1), i)).code, 202);
  h.clock.now += HOUR;
  refused(await request("d@example.test", network(1), 1), 3600);
  h.clock.now += 21 * HOUR;
  refused(await request("d@example.test", network(1), 0), 3600);
  h.clock.now += HOUR - 1000;
  refused(await request("d@example.test", network(1), 1), 1);

  h.clock.now += DAY;
  const account = i => request(i % 2 ? "Known@Example.test" : "known@example.test", network(10 + i), i);
  for (let i = 0; i < 3; i++) assert.equal((await account(i)).code, 202);
  refused(await account(3), 3600);
  h.clock.now += HOUR;
  for (let i = 0; i < 3; i++) assert.equal((await account(i)).code, 202);
  h.clock.now += HOUR;
  refused(await account(7), 3600);

  h.clock.now += DAY;
  // An IPv6 /48 gets three times the allowance of each /64 in it.
  for (let i = 0; i < 30; i++) {
    assert.equal((await request(`e${i}@example.test`, `2001:db8:1:${i % 3}::${i + 1}`, i)).code, 202);
  }
  refused(await request("f@example.test", "2001:db8:1:9::1", 0), 3600);
  for (let i = 30; i < 100; i++) assert.equal((await request(`e${i}@example.test`, network(i), i)).code, 202);
  const full = await request("f@example.test", network(200), 1);
  assert.deepEqual([full.code, full.body], [503, UNAVAILABLE]);
  h.clock.now += HOUR;
  assert.equal((await request("f@example.test", network(200), 1)).code, 202);
});

both("verifying and completing have their own network limits, even for unknown challenges", async h => {
  const second = h.build();
  const unknown = "u".repeat(43);
  const other = {network: network(1)};
  for (let i = 0; i < 30; i++) {
    const via = i % 2 ? second : h.api;
    assert.deepEqual((await h.verify(unknown, "12345678", {via})).body, START_AGAIN);
    assert.deepEqual((await h.complete(unknown, "ticket", "a new password", {via, ...other})).body, START_AGAIN);
  }
  for (const res of [await h.verify(unknown, "12345678"), await h.complete(unknown, "ticket", "a new password", other)]) {
    assert.deepEqual([res.code, res.body], [429, {error: "rate_limited", retryAfter: 3600}]);
  }
  assert.equal((await h.verify(unknown, "12345678", {network: network(9)})).code, 410);
  assert.equal((await challenges(h)).length, 0);
  h.clock.now += HOUR;
  assert.equal((await h.verify(unknown, "12345678")).code, 410);
});

both("the switch document must say enabled, and turning it off also drops queued emails", async h => {
  const {challengeId, code} = await h.start("known@example.test");
  await h.post("requestPasswordReset", {email: "second@example.test"});
  for (const setting of [{}, {enabled: false}, {enabled: "true"}]) {
    await h.db.doc(SWITCH_DOC).set(setting);
    for (const res of [await h.post("requestPasswordReset", {email: "known@example.test"}),
      await h.verify(challengeId, code), await h.complete(challengeId, "x".repeat(43))]) {
      assert.deepEqual([res.code, res.body], [503, {error: "unavailable"}]);
    }
  }
  await h.work();
  assert.equal((await h.jobs()).length, 0);
  assert.equal(h.mailer.outbox.length, 1);
});

// ---- In-memory only ------------------------------------------------------------

const memory = options => resetHarness({db: memoryFirestore(), auth: memoryAuth(users()), ...options});

test("requests are checked for method, type, size, fields and shape", async () => {
  const h = await memory();
  const id = "a".repeat(43);
  const cases = [
    ["requestPasswordReset", {email: "a@example.test"}, {method: "GET"}, 405, "method_not_allowed"],
    ["requestPasswordReset", {email: "a@example.test"}, {headers: {"content-type": "text/plain"}}, 415, "unsupported_media_type"],
    ["requestPasswordReset", {email: "a@example.test"}, {originalUrl: "/?email=a"}, 400, "invalid_request"],
    ["requestPasswordReset", {email: "a@example.test"}, {rawBody: Buffer.alloc(8193)}, 400, "invalid_request"],
    ["requestPasswordReset", {email: "a@example.test", extra: "1"}, {}, 400, "invalid_request"],
    ["requestPasswordReset", {email: "a@example.test", challengeId: id}, {}, 400, "invalid_request"],
    ["requestPasswordReset", {email: ["a@example.test"]}, {}, 400, "invalid_request"],
    ["requestPasswordReset", {challengeId: "../x"}, {}, 400, "invalid_request"],
    ["requestPasswordReset", null, {}, 400, "invalid_request"],
    ["requestPasswordReset", [], {}, 400, "invalid_request"],
    ["requestPasswordReset", {}, {}, 401, "unauthorized"],
    ["verifyPasswordResetCode", {challengeId: id}, {}, 400, "invalid_request"],
    ["verifyPasswordResetCode", {challengeId: id, code: 12345678}, {}, 400, "invalid_request"],
    ["verifyPasswordResetCode", {challengeId: id, code: "1234 5678"}, {}, 400, "invalid_request"],
    ["completePasswordReset", {challengeId: id, ticket: id}, {}, 400, "invalid_request"],
    ["completePasswordReset", {challengeId: id, ticket: id, newPassword: "short 7"}, {}, 400, "weak_password"],
    ["completePasswordReset", {challengeId: id, ticket: id, newPassword: "é".repeat(513)}, {}, 400, "weak_password"],
    ["completePasswordReset", {challengeId: id, ticket: id, newPassword: "é".repeat(512)}, {}, 410, "start_again"],
  ];
  for (const [name, body, options, code, error] of cases) {
    const res = await h.post(name, body, options);
    assert.deepEqual([res.code, res.body], [code, {error}], JSON.stringify([name, body]).slice(0, 120));
    assert.equal(res.headers["Cache-Control"], "no-store");
  }
});

test("only one plain address is accepted", async () => {
  const h = await memory();
  const bad = ["", "a", "a@b", "a@example.test ", " a@example.test", "a@example.test\r\nBcc: b@example.test",
    "a@example.test,b@example.test", "a@example.test;b@example.test", "A <a@example.test>", "a@b@example.test",
    "\"a b\"@example.test", "a@example..test", "a@example.test\u0000", "a\u200b@example.test", "a@exam ple.test",
    "a".repeat(243) + "@example.test"];
  for (const email of bad) {
    const res = await h.post("requestPasswordReset", {email});
    assert.deepEqual([res.code, res.body], [400, {error: "invalid_email"}], JSON.stringify(email));
  }
  assert.equal(h.db.docs.size, 1);
  for (const email of ["a@example.test", "first.last+tag@mail.example.test", "josé@example.test"]) assert.equal(isAddress(email), true);
});

test("Settings uses the address of the account its ID token belongs to", async () => {
  const h = await memory();
  const ask = authorization => h.post("requestPasswordReset", {}, {headers: {authorization}});
  assert.equal((await ask(token("known"))).code, 202);
  await h.work();
  assert.equal(h.mailer.outbox[0].to, "known@example.test");
  h.auth.accounts.get("second").revoked = true;
  for (const header of ["", "Bearer", "Bearer x", "Basic abc", token("guest", "anonymous"), token("known", ""), token("second"),
    token("missing")]) {
    const res = await ask(header);
    assert.deepEqual([res.code, res.body], [401, {error: "unauthorized"}], header);
  }
  // A token that couldn't be checked isn't a refused token.
  h.auth.fail.verifyIdToken = failure("auth/internal-error");
  assert.equal((await ask(token("known"))).code, 503);
  // Firebase reports a bad token and a failed key download with one code.
  h.auth.fail.verifyIdToken = failure("auth/argument-error");
  assert.equal((await ask(token("known"))).code, 401);
  const outage = h.build({keyHealth: {healthy: async () => false}});
  const down = await h.post("requestPasswordReset", {}, {via: outage, headers: {authorization: token("known")}});
  assert.deepEqual([down.code, down.body], [503, UNAVAILABLE]);
  h.auth.fail = {};
  // Off means no Auth call at all.
  await h.db.doc(SWITCH_DOC).set({enabled: false});
  h.auth.calls.length = 0;
  assert.equal((await ask(token("known"))).code, 503);
  assert.deepEqual(h.auth.calls, []);
  await h.db.doc(SWITCH_DOC).set({enabled: true});
  const closed = h.build({acceptTokens: false});
  assert.equal((await h.post("requestPasswordReset", {}, {via: closed, headers: {authorization: token("known")}})).code, 401);
});

test("a storage failure, a missing mailer or an unusable setting answers 503", async () => {
  const h = await memory({retry: {sleep: async () => {}, retryBudget: null}});
  const {challengeId, code} = await h.start("known@example.test");
  const {ticket} = (await h.verify(challengeId, code)).body;
  h.auth.calls.length = 0;
  h.db.failure = failure(14);
  for (const res of [await h.post("requestPasswordReset", {email: "known@example.test"}), await h.verify(challengeId, code),
    await h.complete(challengeId, ticket)]) {
    assert.deepEqual([res.code, res.body], [503, {error: "unavailable"}]);
  }
  assert.deepEqual(h.auth.calls, []);
  h.db.failure = null;
  for (const extra of [{mailer: null}, {hashKey: undefined}, {hashKey: "short"}, {dailySends: "many"}]) {
    const via = h.build(extra);
    assert.equal((await h.post("requestPasswordReset", {email: "known@example.test"}, {via})).code, 503);
  }
  const hung = h.build({db: {...h.db, runTransaction: () => new Promise(() => {})}, storeTimeoutMs: 5});
  assert.equal((await h.post("requestPasswordReset", {email: "known@example.test"}, {via: hung})).code, 503);
});

test("a commit whose reply was lost is counted, sent and spent once", async () => {
  const h = await memory({retry: {sleep: async () => {}}});
  const lose = () => h.db.hooks.push(stage => { if (stage === "after") throw failure(14); });
  lose();
  const {body: {challengeId}} = await h.post("requestPasswordReset", {email: "known@example.test"});
  assert.equal((await challenges(h)).length, 1);
  lose();
  await h.work();
  assert.equal(h.mailer.outbox.length, 1);
  h.clock.now += MINUTE;
  lose();
  assert.equal((await h.post("requestPasswordReset", {challengeId})).code, 202);
  await h.work();
  const {ticket} = (await h.verify(challengeId, h.lastCode())).body;
  lose();
  assert.equal((await h.complete(challengeId, ticket)).code, 200);
});

test("the notice mentions other devices only when their sessions were revoked", async () => {
  for (const fail of [{}, {revokeRefreshTokens: failure("auth/internal-error")}]) {
    const h = await memory();
    const {challengeId, code} = await h.start("known@example.test");
    const {ticket} = (await h.verify(challengeId, code)).body;
    h.auth.fail = fail;
    assert.equal((await h.complete(challengeId, ticket)).code, 200);
    assert.equal(/signed out/.test(h.mailer.outbox.at(-1).text), !fail.revokeRefreshTokens);
  }
});

test("no notice is sent when the account was deleted while its password was being changed", async () => {
  const h = await memory();
  const {challengeId, code} = await h.start("known@example.test");
  const {ticket} = (await h.verify(challengeId, code)).body;
  const revoke = h.auth.revokeRefreshTokens;
  h.auth.revokeRefreshTokens = uid => { h.auth.accounts.delete(uid); return revoke(uid); };
  const res = await h.complete(challengeId, ticket);
  assert.deepEqual([res.code, res.body], [200, {status: "changed"}]);
  assert.equal(h.mailer.outbox.length, 1);
  assert.deepEqual(h.logs.filter(({level}) => level === "error"), []);
});

test("a lookup failure keeps the job for another delivery; a send failure does not send twice", async () => {
  const h = await memory();
  const {body: {challengeId}} = await h.post("requestPasswordReset", {email: "known@example.test"});
  const [{id}] = await h.jobs();
  h.auth.fail.getUserByEmail = failure("auth/internal-error");
  await assert.rejects(h.api.sendPasswordResetCode(id), {message: "Password reset email job will be tried again"});
  h.auth.fail = {};
  assert.equal((await h.jobs()).length, 1);
  let sends = 0;
  const failing = h.build({mailer: {sendResetCode: async () => { sends++; throw failure("known@example.test"); }}});
  await failing.sendPasswordResetCode(id);
  await failing.sendPasswordResetCode(id);
  assert.equal(sends, 1);
  h.clock.now += MINUTE;
  await h.post("requestPasswordReset", {challengeId});
  await h.work();
  assert.equal((await h.verify(challengeId, h.lastCode())).code, 200);
  // A job that waited past its challenge's life is dropped without a lookup.
  await h.post("requestPasswordReset", {email: "second@example.test"});
  h.clock.now += 30 * MINUTE;
  h.auth.calls.length = 0;
  await h.work();
  assert.deepEqual([(await h.jobs()).length, h.auth.calls.length], [0, 0]);
});

test("a mailer that never finishes is told to stop, and the password change still gets its answer", async () => {
  const h = await memory();
  const {challengeId, code} = await h.start("known@example.test");
  const {ticket} = (await h.verify(challengeId, code)).body;
  let signal;
  const via = h.build({mailer: {sendPasswordChanged: options => { ({signal} = options); return new Promise(() => {}); }}});
  const startedAt = performance.now();
  const res = await h.complete(challengeId, ticket, undefined, {via});
  assert.deepEqual([res.code, res.body], [200, {status: "changed"}]);
  assert.ok(performance.now() - startedAt < 4_000);
  assert.equal(signal.aborted, true);
  assert.deepEqual(h.logs.filter(({level}) => level === "error").map(({fields}) => fields), [{step: "notice", code: "ETIMEDOUT"}]);
});

test("each email's time limit reaches the transport, and a code email has time for a second attempt", async () => {
  const signals = [];
  const outbox = [];
  const mailer = createResetMailer({from: "codes@example.test", transport: async (message, {signal}) => {
    outbox.push(message);
    signals.push(signal);
  }});
  const h = await memory({mailer});
  const {body: {challengeId}} = await h.post("requestPasswordReset", {email: "known@example.test"});
  await h.work();
  const {ticket} = (await h.verify(challengeId, /^\d{8}$/m.exec(outbox[0].text)[0])).body;
  assert.equal((await h.complete(challengeId, ticket)).code, 200);
  assert.deepEqual(signals.map(signal => [signal instanceof AbortSignal, signal.aborted]), [[true, false], [true, false]]);
  assert.notEqual(signals[0], signals[1]);
  assert.ok(LONGEST_SEND_MS < CODE_MAIL_TIMEOUT_MS);
});

const limitPath = (scope, key) => LIMITS + "/" +
  createHmac("sha256", HASH_KEY).update(JSON.stringify(["limit", scope, key])).digest("base64url");
const GLOBAL = limitPath("global", "requests");
const SENDS = limitPath("sends", "all");

test("refused calls never read the limits everyone shares", async () => {
  const h = await memory();
  const shared = async call => {
    h.db.reads.length = 0;
    const {code} = await call();
    return [code, h.db.reads.includes(GLOBAL), h.db.reads.includes(SENDS)];
  };
  const ask = (body, net) => () => h.post("requestPasswordReset", body, {network: net});
  const {challengeId, code} = await h.start("known@example.test");
  // Accepted calls do read them.
  assert.deepEqual(await shared(ask({email: "a@example.test"}, network(1))), [202, true, false]);
  assert.deepEqual(await shared(ask({challengeId}, network(1))), [429, false, false]);
  assert.deepEqual(await shared(ask({challengeId: "u".repeat(43)}, network(1))), [410, false, false]);
  for (let i = 0; i < 9; i++) await ask({email: `b${i}@example.test`}, network(2))();
  await ask({email: "b9@example.test"}, network(2))();
  assert.deepEqual(await shared(ask({email: "c@example.test"}, network(2))), [429, false, false]);
  h.clock.now += MINUTE;
  assert.deepEqual(await shared(ask({challengeId}, network(2))), [429, false, false]);
  for (let i = 0; i < 2; i++) await ask({email: "known@example.test"}, network(3))();
  assert.deepEqual(await shared(ask({email: "known@example.test"}, network(3))), [429, false, false]);

  const {ticket} = (await h.verify(challengeId, code)).body;
  assert.deepEqual(await shared(() => h.complete(challengeId, "x".repeat(43))), [410, false, false]);
  for (let i = 0; i < 30; i++) await h.complete(challengeId, "x".repeat(43), undefined, {network: network(4)});
  h.clock.now += MINUTE;
  assert.deepEqual(await shared(() => h.complete(challengeId, ticket, undefined, {network: network(4)})), [429, false, false]);
  assert.deepEqual(await shared(() => h.complete(challengeId, ticket)), [200, true, true]);
});

const addAccount = (h, uid) => h.auth.accounts.set(uid, {uid, email: `${uid}@example.test`, disabled: false,
  providerData: [{providerId: "password"}]});
/** How many events the limit on new requests and the day's sends hold. */
const counted = async h => Promise.all([GLOBAL, SENDS].map(async path => (await h.db.doc(path).get()).data()?.at.length ?? 0));

both("finished resets stop new requests before the day's emails run out, so nobody waits for a code in vain", async h => {
  const outcomes = [];
  for (let i = 0; i < 26; i++) {
    addAccount(h, `person${i}`);
    const sent = h.mailer.outbox.length;
    const options = {network: network(i)};
    const {code, body} = await h.post("requestPasswordReset", {email: `person${i}@example.test`}, options);
    await h.work();
    outcomes.push([code, h.mailer.outbox.length - sent]);
    if (code !== 202) {
      assert.deepEqual(body, UNAVAILABLE);
      continue;
    }
    const {ticket} = (await h.verify(body.challengeId, h.lastCode(), options)).body;
    assert.equal((await h.complete(body.challengeId, ticket, undefined, options)).code, 200);
  }
  // Every accepted request got its code; the rest were told straight away.
  assert.deepEqual(outcomes, [...Array(20).fill([202, 1]), ...Array(6).fill([503, 0])]);
  assert.equal(h.mailer.outbox.length, 40);
  // The same for an address without an account.
  assert.deepEqual((await h.post("requestPasswordReset", {email: "nobody@example.test"}, {network: network(99)})).body, UNAVAILABLE);
}, {dailySends: "50"});

both("a reset under way can be finished after new requests have stopped", async h => {
  // Four are allowed. One has a ticket, one a code, and two are waiting for theirs.
  const first = await verified(h, "known@example.test");
  const second = await h.start("second@example.test");
  for (const uid of ["third", "fourth"]) {
    addAccount(h, uid);
    assert.equal((await h.post("requestPasswordReset", {email: `${uid}@example.test`})).code, 202);
  }
  h.clock.now += MINUTE;
  assert.deepEqual((await h.post("requestPasswordReset", {email: "nobody@example.test"})).body, UNAVAILABLE);
  assert.deepEqual((await h.post("requestPasswordReset", {challengeId: second.challengeId})).body, UNAVAILABLE);
  assert.equal((await h.complete(first.challengeId, first.ticket, "first new password")).code, 200);
  await h.work();
  assert.deepEqual(h.mailer.outbox.map(({to}) => to.split("@")[0]).toSorted(), ["fourth", "known", "known", "second", "third"]);
  // The day's emails are used up, and the others still finish.
  const {ticket} = (await h.verify(second.challengeId, second.code)).body;
  assert.equal((await h.complete(second.challengeId, ticket, "second new password")).code, 200);
  assert.deepEqual(["known", "second"].map(uid => h.auth.accounts.get(uid).password), ["first new password", "second new password"]);
}, {dailySends: "5"});

both("a password Firebase refuses counts nothing towards the day, however often", async h => {
  const {challengeId, ticket} = await verified(h, "known@example.test");
  assert.deepEqual(await counted(h), [1, 1]);
  h.auth.fail.updateUser = failure("auth/weak-password");
  for (let i = 0; i < 3; i++) {
    assert.equal((await h.complete(challengeId, ticket)).code, 400);
    assert.deepEqual(await counted(h), [1, 1]);
  }
  h.auth.fail = {};
  assert.equal((await h.complete(challengeId, ticket)).code, 200);
  assert.deepEqual(await counted(h), [2, 2]);
});

both("release takes back only what its own consume counted, once", async h => {
  const store = createPasswordResetStore(h.db, {hashKey: HASH_KEY, dailySends: 1000, now: () => h.clock.now,
    retry: {sleep: async () => {}}});
  const read = async () => Promise.all([GLOBAL, SENDS].map(async path => (await h.db.doc(path).get()).data()));
  const holds = async times => {
    for (const {at} of await read()) assert.deepEqual(at.map(time => time - asked), times);
  };
  const asked = h.clock.now;
  addAccount(h, "third");
  const [known, second, third] = [await verified(h, "known@example.test"), await verified(h, "second@example.test"),
    await verified(h, "third@example.test")];
  // Two at the same millisecond, one a second later, and the release later still.
  h.clock.now = asked + 1000;
  const {call} = await store.consume({...known, network: null});
  await store.consume({...second, network: null});
  h.clock.now = asked + 2000;
  await store.consume({...third, network: null});
  h.clock.now = asked + 3000;
  await store.release({challengeId: known.challengeId, call: "another call"});
  await holds([0, 0, 0, 1000, 1000, 2000]);
  const purge = (await read()).map(({purgeAt}) => purgeAt.toMillis());
  for (let i = 0; i < 3; i++) {
    await store.release({challengeId: known.challengeId, call});
    await holds([0, 0, 0, 1000, 2000]);
  }
  assert.deepEqual((await read()).map(({purgeAt}) => purgeAt.toMillis()), purge);
  // Late, after the ticket was spent again.
  const again = await store.consume({...known, network: null});
  await store.release({challengeId: known.challengeId, call});
  await holds([0, 0, 0, 1000, 2000, 3000]);
  // Nothing left to take back: the counters have been cleaned up.
  for (const path of [GLOBAL, SENDS]) await h.db.doc(path).delete();
  await store.release({challengeId: known.challengeId, call: again.call});
  assert.deepEqual(await read(), [undefined, undefined]);
});

test("nothing is taken back once another reset of the same account has finished", async () => {
  const h = await memory();
  const first = await verified(h, "known@example.test");
  const update = h.auth.updateUser;
  // The second one starts and finishes while Firebase is refusing the first one's password.
  h.auth.updateUser = async () => {
    h.auth.updateUser = update;
    const second = await verified(h, "known@example.test");
    // The first one took so long that its lock has expired.
    h.clock.now += LOCK_MS;
    assert.equal((await h.complete(second.challengeId, second.ticket, "the second password")).code, 200);
    throw failure("auth/weak-password");
  };
  assert.equal((await h.complete(first.challengeId, first.ticket)).code, 400);
  assert.equal(h.auth.accounts.get("known").password, "the second password");
  assert.deepEqual(await counted(h), [4, 4]);
});

test("a release whose reply was lost takes back one count", async () => {
  const h = await memory({retry: {sleep: async () => {}}});
  const {challengeId, ticket} = await verified(h, "known@example.test");
  h.auth.fail.updateUser = failure("auth/weak-password");
  // The first transaction is the consume, the second the release.
  h.db.hooks.push(() => {}, stage => { if (stage === "after") throw failure(14); });
  assert.equal((await h.complete(challengeId, ticket)).code, 400);
  assert.equal(h.db.hooks.length, 0);
  assert.deepEqual(await counted(h), [1, 1]);
});

test("resets finished at the same moment are each counted once", async () => {
  const h = await memory();
  const ready = [];
  for (let i = 0; i < 8; i++) {
    addAccount(h, `person${i}`);
    ready.push(await verified(h, `person${i}@example.test`, {network: network(i)}));
  }
  const results = await Promise.all(ready.map(({challengeId, ticket}, i) =>
    h.complete(challengeId, ticket, undefined, {network: network(i)})));
  assert.deepEqual(results.map(({code}) => code), Array(8).fill(200));
  assert.ok(h.db.aborted > 0);
  assert.deepEqual(await counted(h), [16, 16]);
});

both("a finished reset stops counting exactly 24 hours later", async h => {
  const ready = [await verified(h, "known@example.test"), await verified(h, "second@example.test")];
  h.clock.now += MINUTE;
  for (const {challengeId, ticket} of ready) assert.equal((await h.complete(challengeId, ticket)).code, 200);
  const ask = async i => (await h.post("requestPasswordReset", {email: `nobody${i}@example.test`}, {network: network(i)})).code;
  // The two requests have expired and the two finished resets haven't.
  h.clock.now += DAY - 1;
  assert.deepEqual([await ask(1), await ask(2), await ask(3)], [202, 202, 503]);
  h.clock.now += 1;
  assert.deepEqual([await ask(4), await ask(5), await ask(6)], [202, 202, 503]);
}, {dailySends: "5"});

test("a flood is answered from memory, before Firestore or Auth", async () => {
  const h = await memory();
  const settings = () => h.post("requestPasswordReset", {}, {headers: {authorization: token("second")}});
  for (let i = 0; i < 30; i++) await settings();
  h.db.reads.length = 0;
  h.auth.calls.length = 0;
  const res = await settings();
  assert.deepEqual([res.code, res.body, res.headers["Retry-After"]], [429, {error: "rate_limited", retryAfter: 60}, "60"]);
  assert.deepEqual([h.db.reads, h.auth.calls], [[], []]);
  assert.equal((await h.verify("u".repeat(43), "12345678", {network: network(1)})).code, 410);
});

test("the in-memory limit covers networks, /48s and the instance, and stays small", () => {
  let now = 0;
  const gate = createResetGate({now: () => now, maxNetworks: 5});
  const times = (count, net) => Array.from({length: count}, (_, i) => gate.admit(typeof net === "function" ? net(i) : net));
  assert.ok(times(30, "192.0.2.1").every(refusal => refusal === null));
  const minute = {outcome: "rate_limited", retryAfter: 60};
  assert.deepEqual(gate.admit("192.0.2.1"), minute);
  // Refused calls aren't counted, so the wait ends on time.
  now = MINUTE;
  assert.equal(gate.admit("192.0.2.1"), null);
  assert.ok(times(90, i => `2001:db8:1:${i % 3}::/64`).every(refusal => refusal === null));
  assert.deepEqual(gate.admit("2001:db8:1:9::/64"), minute);
  assert.ok(times(209, i => `198.51.100.${i}`).every(refusal => refusal === null));
  // Only the instance is full: that isn't the caller's limit.
  assert.deepEqual(gate.admit("203.0.113.9"), {outcome: "unavailable"});
  assert.equal(gate.size, 5);
  const hourly = createResetGate({now: () => now});
  for (let i = 0; i < 120; i++) { now += 2 * 1000; assert.equal(hourly.admit(null), null); }
  now += MINUTE;
  assert.ok(hourly.admit(null).retryAfter > 50 * 60);
});

test("the day's requests stop at 80% of its emails, the same for every address and whether or not mail was sent", async () => {
  for (const names of [["known"], ["nobody"]]) {
    const h = await memory({dailySends: "10"});
    const answers = [];
    for (let i = 0; i < 9; i++) {
      // A different network, and a new address every third request.
      const {code, body} = await h.post("requestPasswordReset", {email: `${names[0]}${i > 2 ? i : ""}@example.test`},
        {network: network(i + 1)});
      answers.push([code, body.error]);
      await h.work();
    }
    assert.deepEqual(answers, [...Array(8).fill([202, undefined]), [503, "unavailable"]]);
    assert.equal(h.mailer.outbox.length, names[0] === "known" ? 3 : 0);
    // Refused requests don't extend it.
    h.clock.now += DAY;
    assert.equal((await h.post("requestPasswordReset", {email: "z@example.test"})).code, 202);
  }
  const resend = await memory({dailySends: "2"});
  const {challengeId} = await resend.start("known@example.test");
  resend.clock.now += MINUTE;
  assert.deepEqual((await resend.post("requestPasswordReset", {challengeId})).body, UNAVAILABLE);
});

test("a resend recovers when the first job ran after its code had expired", async () => {
  const h = await memory();
  const {body: {challengeId}} = await h.post("requestPasswordReset", {email: "known@example.test"});
  h.clock.now += 10 * MINUTE;
  await h.work();
  assert.deepEqual([(await h.jobs()).length, h.mailer.outbox.length], [0, 0]);
  assert.equal((await h.post("requestPasswordReset", {challengeId})).code, 202);
  await h.work();
  assert.equal((await h.verify(challengeId, h.lastCode())).code, 200);
});

test("a challenge closed by a later completion can't be reopened", async () => {
  const h = await memory();
  const first = await h.start("known@example.test");
  const {ticket} = (await h.verify(first.challengeId, first.code)).body;
  // While the first completion is under way, for longer than its lock lasts, a
  // newer challenge finishes. Then Firebase refuses the first one's password.
  const {getUser} = h.auth;
  h.auth.getUser = async uid => {
    h.auth.getUser = getUser;
    const second = await h.start("known@example.test");
    const verified = await h.verify(second.challengeId, second.code);
    h.clock.now += LOCK_MS;
    assert.equal((await h.complete(second.challengeId, verified.body.ticket)).code, 200);
    h.auth.fail.updateUser = failure("auth/invalid-password");
    return getUser(uid);
  };
  assert.equal((await h.complete(first.challengeId, ticket)).code, 400);
  h.auth.fail = {};
  assert.deepEqual((await h.complete(first.challengeId, ticket, "an older password")).body, START_AGAIN);
  assert.equal(h.auth.accounts.get("known").password, "a new password");
});

test("a release tried again after a lost reply doesn't reopen a ticket spent since", async () => {
  const h = await memory();
  const {challengeId, code} = await h.start("known@example.test");
  const {ticket} = (await h.verify(challengeId, code)).body;
  h.auth.fail.updateUser = failure("auth/invalid-password");
  let finished = null;
  // The first release commits but its reply is lost. Before it is tried again,
  // a second completion uses the reopened ticket.
  const via = h.build({retry: {attempts: 3, retryBudget: null, sleep: async () => {
    h.auth.fail = {};
    finished = await h.complete(challengeId, ticket);
  }}});
  h.db.hooks.push(undefined, stage => { if (stage === "after") throw failure(14); });
  assert.deepEqual((await h.complete(challengeId, ticket, "a refused password", {via})).body, {error: "weak_password"});
  assert.equal(finished.code, 200);
  assert.deepEqual((await h.complete(challengeId, ticket, "a third password")).body, START_AGAIN);
  assert.equal(h.auth.accounts.get("known").password, "a new password");
});

test("completing stops waiting for Firebase in time to reply", async () => {
  const never = () => new Promise(() => {});
  const ready = async () => {
    const h = await memory();
    const {challengeId, code} = await h.start("known@example.test");
    return {h, challengeId, ticket: (await h.verify(challengeId, code)).body.ticket};
  };
  const slow = await ready();
  const {updateUser} = slow.h.auth;
  slow.h.auth.updateUser = never;
  const via = slow.h.build({completeDeadlines: {...PATIENT_DEADLINES, updateMs: 20}});
  const late = await slow.h.complete(slow.challengeId, slow.ticket, undefined, {via});
  assert.deepEqual([late.code, late.body], [503, UNAVAILABLE]);
  // It may have changed, so the ticket is not given back.
  slow.h.auth.updateUser = updateUser;
  assert.deepEqual((await slow.h.complete(slow.challengeId, slow.ticket)).body, START_AGAIN);

  const stuck = await ready();
  stuck.h.auth.revokeRefreshTokens = never;
  const done = await stuck.h.complete(stuck.challengeId, stuck.ticket, undefined,
    {via: stuck.h.build({completeDeadlines: {...PATIENT_DEADLINES, stepMs: 20}})});
  assert.deepEqual([done.code, done.body], [200, {status: "changed"}]);
  assert.doesNotMatch(stuck.h.mailer.outbox.at(-1).text, /signed out/);
  assert.ok(stuck.h.logs.some(({fields}) => fields?.step === "revoke" && fields.code === "ETIMEDOUT"));
});

test("20 overlapping wrong codes record exactly five tries, and overlapping right ones share a ticket that works once", async () => {
  const h = await memory();
  const second = h.build();
  const via = i => ({via: i % 2 ? second : h.api, network: network(i + 1)});
  const guessed = await h.start("known@example.test");
  const tries = await Promise.all(Array.from({length: 20}, (_, i) => h.verify(guessed.challengeId, wrong(guessed.code), via(i))));
  assert.ok(h.db.aborted >= 19, "the calls overlapped");
  assert.deepEqual(tries.map(res => res.code).sort(), [...Array(4).fill(422), ...Array(16).fill(429)]);
  assert.equal((await challenges(h))[0].attempts, 5);
  assert.deepEqual((await h.verify(guessed.challengeId, guessed.code)).body, {error: "too_many_tries"});

  const {challengeId, code} = await h.start("known@example.test");
  const verified = await Promise.all(Array.from({length: 20}, (_, i) => h.verify(challengeId, code, via(i))));
  assert.equal(new Set(verified.map(res => res.body.ticket)).size, 1);
  assert.ok(verified[0].body.ticket);
  const done = await Promise.all(Array.from({length: 20}, (_, i) =>
    h.complete(challengeId, verified[0].body.ticket, `new password ${i}`, via(i))));
  assert.deepEqual(done.map(res => res.code).sort(), [200, ...Array(19).fill(410)]);
  assert.equal(h.auth.accounts.get("known").password, `new password ${done.findIndex(res => res.code === 200)}`);

  const asked = await Promise.all(Array.from({length: 20}, (_, i) =>
    h.post("requestPasswordReset", {email: "second@example.test"}, via(i))));
  assert.equal(asked.filter(res => res.code === 202).length, 3);
});

test("failures after the password change don't fail the reset; a password Firebase refuses can be replaced", async () => {
  const h = await memory();
  const {challengeId, code} = await h.start("known@example.test");
  const {ticket} = (await h.verify(challengeId, code)).body;
  h.auth.fail.updateUser = failure("auth/invalid-password");
  const refused = await h.complete(challengeId, ticket);
  assert.deepEqual([refused.code, refused.body], [400, {error: "weak_password"}]);
  h.auth.fail = {revokeRefreshTokens: failure("auth/internal-error")};
  const via = h.build({mailer: {...h.mailer, sendPasswordChanged: async () => { throw failure("ECONNRESET"); }}});
  assert.equal((await h.complete(challengeId, ticket, "a new password", {via})).code, 200);
  assert.deepEqual(h.logs.filter(({level}) => level === "error").map(({fields}) => fields),
    [{step: "revoke", code: "auth/internal-error"}, {step: "notice", code: "ECONNRESET"}]);


  // An update that may have gone through leaves the ticket spent.
  h.auth.fail = {updateUser: failure("auth/internal-error")};
  const next = await h.start("known@example.test");
  const second = (await h.verify(next.challengeId, next.code)).body.ticket;
  assert.equal((await h.complete(next.challengeId, second)).code, 503);
  h.auth.fail = {};
  assert.deepEqual((await h.complete(next.challengeId, second)).body, START_AGAIN);
});

test("email goes only to allowed recipients, under the account and daily caps", async () => {
  const h = await memory({recipients: "Known@example.test", dailySends: "5"});
  assert.equal((await h.post("requestPasswordReset", {email: "second@example.test"})).code, 202);
  await h.work();
  assert.equal(h.mailer.outbox.length, 0);

  // Four requests are allowed. Two resets finish before the last two codes are
  // sent, so the sixth email would be the last request's code.
  const daily = await memory({dailySends: "5"});
  const ready = [await verified(daily, "known@example.test"), await verified(daily, "second@example.test")];
  for (const uid of ["third", "fourth"]) {
    addAccount(daily, uid);
    assert.equal((await daily.post("requestPasswordReset", {email: `${uid}@example.test`})).code, 202);
  }
  for (const {challengeId, ticket} of ready) assert.equal((await daily.complete(challengeId, ticket)).code, 200);
  await daily.work();
  assert.equal(daily.mailer.outbox.length, 5);
  assert.equal(daily.logs.filter(({message}) => message === "Password reset emails reached the daily limit").length, 1);
  // The account is recorded even so, for a resend.
  assert.deepEqual((await challenges(daily)).map(({uid}) => uid).sort(), ["fourth", "known", "second", "third"]);

  // An account keeps its own six a day when its address changes.
  const moved = await memory();
  for (let i = 0; i < 6; i++) {
    moved.clock.now += HOUR;
    await moved.start("known@example.test", {network: network(i)});
  }
  moved.auth.accounts.get("known").email = "moved@example.test";
  const {body: {challengeId: capped}} = await moved.post("requestPasswordReset", {email: "moved@example.test"});
  await moved.work();
  assert.equal(moved.mailer.outbox.length, 6);
  assert.ok(capped);
  assert.deepEqual((await challenges(moved)).map(({uid, codeHash}) => [uid, codeHash === null]),
    [...Array(6).fill(["known", false]), ["known", true]]);

  // Three requests with a resend each use an account's six emails.
  const account = await memory();
  for (let i = 0; i < 3; i++) {
    const {challengeId} = await account.start("known@example.test", {network: network(i)});
    account.clock.now += MINUTE;
    assert.equal((await account.post("requestPasswordReset", {challengeId}, {network: network(i)})).code, 202);
    await account.work();
  }
  account.clock.now += HOUR;
  assert.equal((await account.post("requestPasswordReset", {email: "known@example.test"}, {network: network(9)})).code, 429);
  assert.equal(account.mailer.outbox.length, 6);

  const allowed = (settings, email = "a@example.test") => recipientPolicy(settings).allows(email);
  assert.equal(allowed({}), false);
  assert.equal(allowed({recipients: "*", development: true}), false);
  assert.equal(allowed({recipients: "*", development: false}), true);
  assert.equal(allowed({recipients: "b@example.test, A@example.test", development: true}), true);
  const daySends = (dailySends, development) => recipientPolicy({dailySends, development}).dailySends;
  for (const unset of [undefined, ""]) assert.deepEqual([daySends(unset, false), daySends(unset, true)], [30, 5]);
  assert.deepEqual([daySends("500", true), daySends("3", true), daySends("90", false)], [5, 3, 90]);
});

test("nothing stored or logged reveals an address, code, ID, ticket, password or uid", async () => {
  const h = await memory();
  const {challengeId, code} = await h.start("known@example.test");
  await h.verify(challengeId, wrong(code));
  const {ticket} = (await h.verify(challengeId, code)).body;
  await h.complete(challengeId, ticket, "a very secret password");
  h.auth.fail.getUserByEmail = failure("known@example.test");
  await h.post("requestPasswordReset", {email: "known@example.test"}, {network: network(1)});
  await assert.rejects(h.work(), error => !/secret detail|known/.test(error.message));
  h.clock.now += MINUTE;
  await h.verify(challengeId, code);
  const logged = JSON.stringify(h.logs);
  for (const secret of [challengeId, code, ticket, "known@", "\"known", "secret", "198.51.100.20", "203.0.113.1"]) {
    assert.equal(logged.includes(secret), false, secret);
  }
  assert.ok(h.logs.some(({fields}) => fields?.outcome === "verify.wrong_try" && fields.count === 1));
  // Only a waiting job holds the address; no document holds a code, an ID or a ticket.
  const stored = JSON.stringify([...h.db.docs].filter(([path]) => !path.startsWith(JOBS + "/")));
  for (const secret of [challengeId, code, ticket, "example.test", "198.51.100.20"]) assert.equal(stored.includes(secret), false);
  for (const [path, data] of h.db.docs) {
    if ([CHALLENGES, JOBS, LIMITS].includes(path.split("/")[0])) assert.ok(data.purgeAt instanceof Date, path);
  }
  assert.equal(errorCode({code: "known@example.test"}), "unknown");
  assert.deepEqual([errorCode({code: 14}), errorCode({code: "auth/internal-error"}), errorCode({code: "mail/timeout"}), errorCode(null)],
    [14, "auth/internal-error", "mail/timeout", "unknown"]);
});

test("rolling windows count an event until exactly one window later", () => {
  const windows = [[1000, 2], [5000, 3]];
  assert.equal(waitFor([], windows, 0), 0);
  assert.equal(waitFor([0, 400], windows, 999), 1);
  assert.equal(waitFor([0, 400], windows, 1000), 0);
  assert.equal(waitFor([0, 400, 1000], windows, 1400), 3600);
  assert.equal(waitFor([0, 400, 1000], windows, 5000), 0);
});

test("codes are eight digits, and the store refuses a weak key or a missing daily cap", () => {
  for (let i = 0; i < 200; i++) assert.match(newCode(), /^\d{8}$/);
  assert.throws(() => createPasswordResetStore({}, {hashKey: "x".repeat(31), dailySends: 1}), TypeError);
  assert.throws(() => createPasswordResetStore({}, {hashKey: HASH_KEY}), TypeError);
});

test("the emails put the code on its own line, carry no links and go to one recipient", async () => {
  const mailer = createMemoryMailer();
  await mailer.sendResetCode({to: "a@example.test", code: "01234567", expiresMinutes: 10});
  await mailer.sendPasswordChanged({to: "a@example.test", signedOut: true});
  const [code, changed] = mailer.outbox;
  assert.match(code.text, /^01234567$/m);
  assert.match(code.html, />01234567</);
  assert.match(code.text, /works for 10 minutes/);
  assert.match(changed.text, /other devices were signed out/);
  await mailer.sendPasswordChanged({to: "a@example.test", signedOut: false});
  assert.match(mailer.outbox[2].text, /password was changed/);
  assert.doesNotMatch(mailer.outbox[2].text + mailer.outbox[2].html, /signed out/);
  for (const message of [code, changed]) {
    assert.deepEqual([message.from, message.to], ["codes@example.test", "a@example.test"]);
    assert.doesNotMatch(message.text + message.html + message.subject, /https?:|href|a@example/);
  }
  await assert.rejects(mailer.sendPasswordChanged({to: "a@example.test\nBcc: b@example.test"}), TypeError);
  await assert.rejects(mailer.sendResetCode({to: "a@example.test", code: "<b>", expiresMinutes: 10}), TypeError);
  assert.equal(createResetMailer({from: "codes@example.test", transport: null}), null);
  assert.equal(createResetMailer({from: "", transport: async () => {}}), null);
});

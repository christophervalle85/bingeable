"use strict";

// Changing an account's address, and what happens when something else is
// changing the same account.

const assert = require("node:assert/strict");
const {randomBytes} = require("node:crypto");
const test = require("node:test");
const {Firestore} = require("firebase-admin/firestore");
const {CONFIRMATIONS, LOCKS, LOCK_MS} = require("../account-changes");
const {createAccountDeletion} = require("../account-deletion");
const {CONFIRM_MS, SEND_MS, CODE_MAIL_TIMEOUT_MS} = require("../email-confirmation");
const {LIMITS} = require("../email-confirmation-store");
const {JOBS} = require("../password-reset-store");
const {LONGEST_SEND_MS} = require("../resend-transport");
const {harness, failure, PATIENT_TIMES, ANA, OTHER} = require("./email-confirmation-fixture.cjs");
const {memoryFirestore, resetHarness, token, wrong, START} = require("./password-reset-fixture.cjs");

const offline = /^127\.0\.0\.1:\d+$/.test(process.env.FIRESTORE_EMULATOR_HOST ?? "");
const MINUTE = 60_000;
const HOUR = 60 * MINUTE;
const NEW = "new@example.test";
const CHANGED = [200, {status: "changed", email: NEW}];
const CODE_MAIL = "Confirm your new email for Bingeable";
const NOTICE = "Your Bingeable email was changed";
const UNCLEAR = "A change to your Bingeable email";
const START_AGAIN = [410, {error: "start_again"}];
const stopped = (signInWith, code = "unavailable", status = 503) => [status, {error: code, signInWith}];
const network = i => ({network: `203.0.113.${i}`});
const errorOf = ([code, body]) => [code, body.error];
const confirmed = [{uid: "ana", email: ANA, emailVerified: true}, {uid: "ben", email: "ben@example.test", emailVerified: true}];

function both(name, body, options = {}) {
  test(name, async () => body(await harness(options)));
  test(name + " (Firestore emulator)", {skip: offline ? false : "Set FIRESTORE_EMULATOR_HOST to a loopback Firestore emulator"}, async () => {
    const db = new Firestore({projectId: "demo-change-" + randomBytes(5).toString("hex")});
    try {
      await body(await harness({db, real: true, ...options}));
    } finally {
      await db.terminate();
    }
  });
}
/** The names of what was done to the account since `from`. */
const names = (h, from = 0) => h.steps.slice(from).map(([name]) => name);
const DONE = ["getUserByEmail", "revokeRefreshTokens", "generateVerifyAndChangeEmailLink", "write"];

both("a right code changes the address: sessions and earlier changes end first, and the old address is told", async h => {
  const right = await h.start({}, NEW);
  assert.deepEqual(h.outbox.map(({to, subject}) => [to, subject]), [[NEW, CODE_MAIL]]);
  const askedAt = h.clock.now;
  assert.deepEqual(await h.confirm(right), CHANGED);
  assert.deepEqual([h.account.email, h.account.emailVerified, h.account.password], [NEW, true, "old password"]);
  assert.deepEqual(names(h, 1), [...DONE, "mail"]);
  const [, , [, from, to], [, written]] = h.steps.slice(1);
  assert.deepEqual([from, written], [ANA, {email: NEW, emailVerified: true}]);
  assert.match(to, /^[0-9a-f]{32}@example\.invalid$/);
  assert.deepEqual([h.outbox.at(-1).to, h.outbox.at(-1).subject], [ANA, NOTICE]);
  // The sign-out waited for the next whole second, so the session that asked is over too.
  assert.ok(Math.floor(h.clock.now / 1000) > Math.floor(askedAt / 1000));
  assert.deepEqual(await h.send({purpose: "confirm"}, {signedInAt: askedAt / 1000}), [401, {error: "unauthorized"}]);
  assert.deepEqual(await h.send({purpose: "confirm"}), [200, {status: "already_confirmed"}]);
  assert.deepEqual([await h.all(LOCKS), h.errors()], [[], []]);
}, {users: confirmed});

test("an address that wasn't confirmed gets no notice", async () => {
  const h = await harness();
  assert.deepEqual(await h.confirm(await h.start({}, NEW)), CHANGED);
  assert.deepEqual(h.outbox.map(({to}) => to), [NEW]);
});

test("asking for a change needs a sign-in from the last five minutes", async () => {
  const h = await harness();
  const signedInAt = START / 1000;
  h.clock.now = START + 5 * MINUTE;
  assert.equal((await h.send({purpose: "change", email: NEW}, {signedInAt}))[0], 202);
  h.clock.now += 1;
  assert.deepEqual(await h.send({purpose: "change", email: NEW}, {signedInAt}), [403, {error: "sign_in_again"}]);
  assert.deepEqual(await h.send({purpose: "change", email: NEW}, {signedInAt: null}), [403, {error: "sign_in_again"}]);
  // Confirming the current address doesn't, and neither does a code that was asked for in time.
  assert.equal((await h.send({purpose: "confirm"}, {signedInAt}))[0], 202);
});

both("sending again takes the same new address, without another sign-in", async h => {
  const signedInAt = START / 1000;
  const {challengeId} = await h.start({}, NEW);
  h.clock.now += 6 * MINUTE;
  assert.deepEqual(await h.send({challengeId}, {signedInAt}), START_AGAIN);
  assert.deepEqual(await h.send({challengeId, email: OTHER}, {signedInAt}), START_AGAIN);
  assert.equal((await h.send({challengeId, email: NEW}, {signedInAt}))[0], 202);
  assert.deepEqual(await h.confirm({challengeId, code: h.lastCode(), email: NEW}, {signedInAt}), CHANGED);
});

both("the new address has to be the one the code was sent to, and the kind of code has to match", async h => {
  const right = await h.start({}, NEW);
  assert.deepEqual(await h.confirm({...right, email: OTHER}), [422, {error: "wrong_code", attemptsLeft: 4}]);
  assert.deepEqual(await h.confirm({challengeId: right.challengeId, code: right.code}), [400, {error: "invalid_request"}]);
  assert.deepEqual(await h.confirm({...right, email: "New@Example.TEST"}), CHANGED);
  const own = await h.start({uid: "cleo"});
  assert.deepEqual(await h.confirm({...own, email: OTHER}, {uid: "cleo"}), [400, {error: "invalid_request"}]);
}, {users: [{uid: "ana", email: ANA, emailVerified: false}, {uid: "cleo", email: "cleo@example.test", emailVerified: false}]});

test("a malformed address and the account's own are refused under the field", async () => {
  const h = await harness();
  for (const email of ["", "new", "new@", "a b@example.test", "New <new@example.test>", "ANA@example.test"]) {
    assert.deepEqual(await h.send({purpose: "change", email}), [400, {error: "invalid_email"}], email);
  }
});

both("that an address is taken is said only after a right code, and nothing is changed", async h => {
  assert.equal((await h.send({purpose: "change", email: "ben@example.test"}))[0], 202);
  const right = {challengeId: (await h.start({}, "ben@example.test")).challengeId, code: h.lastCode(), email: "ben@example.test"};
  assert.deepEqual(errorOf(await h.confirm({...right, code: wrong(right.code)})), [422, "wrong_code"]);
  const from = h.steps.length;
  // The session goes on: there is no `signInWith`.
  assert.deepEqual(await h.confirm(right), [409, {error: "email_in_use"}]);
  assert.deepEqual(names(h, from), ["getUserByEmail"]);
  assert.deepEqual([h.account.email, await h.all(LOCKS)], [ANA, []]);
});

test("an address taken in the meantime is reported with the old one to sign in with", async () => {
  const h = await harness();
  const right = await h.start({}, NEW);
  const {generateVerifyAndChangeEmailLink: cancel} = h.auth;
  h.auth.generateVerifyAndChangeEmailLink = (...args) => { h.auth.accounts.get("ben").email = NEW; return cancel(...args); };
  assert.deepEqual(await h.confirm(right), stopped("old", "email_in_use", 409));
  assert.deepEqual([h.account.email, await h.all(LOCKS)], [ANA, []]);
});

test("when sessions or earlier changes can't be ended, the address stays and the reply says how to sign in", async () => {
  for (const [name, step, tries] of [["revokeRefreshTokens", "revoke", 2], ["generateVerifyAndChangeEmailLink", "cancel", 2]]) {
    const h = await harness();
    const right = await h.start({}, NEW);
    h.auth.fail[name] = failure("auth/internal-error");
    assert.deepEqual(await h.confirm(right), stopped("old"));
    assert.equal(names(h).filter(entry => entry === name).length, tries);
    assert.equal(names(h).includes("write"), false);
    assert.deepEqual([h.account.email, await h.all(LOCKS), h.errors()], [ANA, [], [{step, code: "auth/internal-error"}]]);
  }
  // A link that comes back empty ended nothing.
  const h = await harness();
  const right = await h.start({}, NEW);
  h.auth.generateVerifyAndChangeEmailLink = async () => "";
  assert.deepEqual(await h.confirm(right), stopped("old"));
  assert.equal(h.account.email, ANA);
});

test("a second try that works is enough", async () => {
  const h = await harness();
  const right = await h.start({}, NEW);
  for (const name of ["revokeRefreshTokens", "generateVerifyAndChangeEmailLink"]) {
    const run = h.auth[name];
    h.auth[name] = async () => { h.auth[name] = run; throw failure("auth/internal-error"); };
  }
  assert.deepEqual(await h.confirm(right), CHANGED);
});

test("a write without an answer is looked up: changed, or unknown with the lock kept", async () => {
  for (const [arrives, expected] of [["at once", CHANGED], ["late", CHANGED], [null, stopped("either")]]) {
    const h = await harness({users: confirmed});
    const right = await h.start({}, NEW);
    const land = properties => Object.assign(h.account, properties);
    const via = h.build({
      updateAccount: async (uid, properties) => {
        if (arrives === "at once") land(properties);
        if (arrives === "late") h.late = properties;
        throw failure("ETIMEDOUT");
      },
      sleep: async ms => { h.clock.now += ms; if (h.late) land(h.late); },
    });
    assert.deepEqual(await h.confirm(right, {via}), expected, String(arrives));
    assert.equal((await h.all(LOCKS)).length, arrives ? 0 : 1);
    // The old address is told either way, in one email.
    assert.deepEqual(h.outbox.map(({to, subject}) => [to, subject]), [[NEW, CODE_MAIL], [ANA, arrives ? NOTICE : UNCLEAR]]);
    if (!arrives) assert.ok(h.logs.some(({level, message}) => level === "error" && message === "Email change ended without a known result"));
  }
});

test("the old address is told about an unclear change only if it was confirmed and may be sent email", async () => {
  const unclear = async () => { throw failure("ETIMEDOUT"); };
  for (const [options, extra] of [[{}, {}], [{users: confirmed}, {recipients: NEW}]]) {
    const h = await harness(options);
    const right = await h.start({}, NEW);
    assert.deepEqual(await h.confirm(right, {via: h.build({updateAccount: unclear, ...extra})}), stopped("either"));
    assert.deepEqual(h.outbox.map(({to}) => to), [NEW]);
  }
  // Nor when that email can't be sent does the answer change.
  const h = await harness({users: confirmed});
  const right = await h.start({}, NEW);
  const via = h.build({updateAccount: unclear, mailer: {...h.mailer, sendChangeUnclear: async () => { throw failure("mail/refused"); }}});
  assert.deepEqual(await h.confirm(right, {via}), stopped("either"));
  assert.deepEqual(h.errors().filter(Boolean), [{step: "change", code: "ETIMEDOUT"}, {step: "notice", code: "mail/refused"}]);
});

test("the notice of a change goes only to someone who may be sent email", async () => {
  const h = await harness({users: confirmed, recipients: NEW});
  assert.deepEqual(await h.confirm(await h.start({}, NEW)), CHANGED);
  assert.deepEqual(h.outbox.map(({to}) => to), [NEW]);
});

test("a notice goes to the old address as it is emailed, and its pending changes are ended as it is stored", async () => {
  const [stored, written] = ["V@fa\u00df.example", "v@xn--fa-hia.example"];
  const unclear = async () => { throw failure("ETIMEDOUT"); };
  for (const [email, told, options, answer] of [[stored, [written], {}, CHANGED], [stored, [written], {updateAccount: unclear}, stopped("either")],
    ["v@g%6dail.example", [], {}, CHANGED]]) {
    const h = await harness({users: [{uid: "ana", email, emailVerified: true}], recipients: `${NEW},${written}`});
    const right = await h.start({}, NEW);
    assert.deepEqual(await h.confirm(right, {via: h.build(options)}), answer);
    assert.deepEqual(h.outbox.map(({to}) => to), [NEW, ...told]);
    assert.deepEqual(h.steps.filter(([name]) => name === "generateVerifyAndChangeEmailLink").map(([, from]) => from), [email]);
    assert.deepEqual(h.errors().filter(fields => fields?.step === "notice"), []);
  }
});

test("the address that got the code is exactly the one that is written, however it was typed", async () => {
  const spellings = ["v@fa\u00df.example", "V@xn--fa-hia.example", "v@FA\u00df.EXAMPLE", "\u212aay@example.test", "New@Example.TEST"];
  for (const asked of spellings) {
    for (const given of spellings) {
      const h = await harness();
      const [, {challengeId}] = await h.send({purpose: "change", email: asked});
      const {to} = h.outbox[0];
      const [status, body] = await h.confirm({challengeId, code: h.lastCode(), email: given});
      const written = h.steps.filter(([name]) => name === "write").map(([, {email}]) => email);
      const looked = h.steps.filter(([name]) => name === "getUserByEmail").map(([, email]) => email);
      if (status === 200) assert.deepEqual([written, looked, body.email, h.account.email], [[to], [to], to, to]);
      else assert.deepEqual([status, body.error, written], [422, "wrong_code", []]);
      if (asked === given) assert.equal(status, 200);
    }
  }
  const h = await harness();
  for (const email of ["v@g%6dail.example", "v@xn--a.example"]) {
    assert.deepEqual(await h.send({purpose: "change", email}), [400, {error: "invalid_email"}]);
    assert.deepEqual(await h.confirm({challengeId: "a".repeat(43), code: "12345678", email}), [400, {error: "invalid_email"}]);
  }
  assert.equal(h.outbox.length, 0);
});

test("a finished change that is asked for again answers 401, because its sessions are over", async () => {
  const h = await harness();
  const right = await h.start({}, NEW);
  const signedInAt = Math.floor(h.clock.now / 1000);
  assert.deepEqual(await h.confirm(right, {signedInAt}), CHANGED);
  assert.deepEqual(await h.confirm(right, {signedInAt}), [401, {error: "unauthorized"}]);
  assert.deepEqual(await h.confirm(right), START_AGAIN);
});

test("a write Firebase refused gives the lock back", async () => {
  const h = await harness();
  const right = await h.start({}, NEW);
  const via = h.build({updateAccount: async () => { throw Object.assign(failure("auth/internal-error"), {refused: true}); }});
  assert.deepEqual(await h.confirm(right, {via}), stopped("old"));
  assert.deepEqual(await h.all(LOCKS), []);
});

test("an account whose address changed since the code was sent, or whose sessions ended, isn't changed", async () => {
  const other = await harness();
  const right = await other.start({}, NEW);
  other.account.email = OTHER;
  assert.deepEqual(await other.confirm(right), START_AGAIN);
  assert.equal(names(other).includes("write"), false);
  // The sessions end between the check of the token and the use of the code.
  const h = await harness();
  const again = await h.start({}, NEW);
  const {verifyIdToken} = h.auth;
  h.auth.verifyIdToken = async (...args) => {
    const decoded = await verifyIdToken(...args);
    h.clock.now += 2000;
    await h.auth.revokeRefreshTokens("ana");
    return decoded;
  };
  assert.deepEqual(await h.confirm(again), START_AGAIN);
  assert.equal(h.account.email, ANA);
});

test("a notice that can't be sent changes no answer", async () => {
  const h = await harness({users: confirmed});
  const right = await h.start({}, NEW);
  const via = h.build({mailer: {...h.mailer, sendEmailChanged: async () => { throw failure("mail/refused"); }}});
  assert.deepEqual(await h.confirm(right, {via}), CHANGED);
  assert.deepEqual(h.errors(), [{step: "notice", code: "mail/refused"}]);
});

test("calls that hang end in time, with an answer", async () => {
  const never = () => new Promise(() => {});
  const times = {...PATIENT_TIMES, checkMs: 300, endMs: 600, writeMs: 900, settleMs: 1200, stepMs: 100};
  for (const [name, expected] of [["revokeRefreshTokens", stopped("old")], ["generateVerifyAndChangeEmailLink", stopped("old")],
    ["getUser", [503, {error: "unavailable"}]], ["updateUser", stopped("either")]]) {
    const h = await harness();
    const right = await h.start({}, NEW);
    h.auth[name] = never;
    const startedAt = performance.now();
    assert.deepEqual(await h.confirm(right, {via: h.build({confirmDeadlines: times})}), expected, name);
    assert.ok(performance.now() - startedAt < 3000, name);
  }
});

test("each call has its own time, and all of them together end at the deadline", async () => {
  const never = () => new Promise(() => {});
  const took = async (times, prepare) => {
    const h = await harness();
    const right = await h.start({}, NEW);
    const expected = prepare(h) ?? stopped("old");
    const startedAt = performance.now();
    assert.deepEqual(await h.confirm(right, {via: h.build({confirmDeadlines: {...PATIENT_TIMES, ...times}})}), expected);
    return performance.now() - startedAt;
  };
  const hang = name => h => { h.auth[name] = never; };
  // Two tries of 60 ms each, with the deadline an hour away.
  for (const name of ["revokeRefreshTokens", "generateVerifyAndChangeEmailLink"]) assert.ok(await took({stepMs: 60}, hang(name)) < 600, name);
  // Without a limit of its own, a call ends at the deadline, counted from the start of the request.
  const late = await took({endMs: 500}, h => {
    h.auth.revokeRefreshTokens = never;
    const {getUserByEmail} = h.auth;
    h.auth.getUserByEmail = async email => { await new Promise(resolve => setTimeout(resolve, 400)); return getUserByEmail(email); };
  });
  assert.ok(late > 450 && late < 850, String(late));
  const write = await took({writeMs: 150}, h => { h.auth.updateUser = never; return stopped("either"); });
  assert.ok(write < 650, String(write));
});

// ---- Limits of a change

both("a change from a confirmed address takes two of the day's emails before its code is sent", async h => {
  const right = await h.start({}, NEW);
  // One is left. Another change needs two, and sending this code again needs one.
  assert.deepEqual(errorOf(await h.send({purpose: "change", email: OTHER}, {uid: "ben", ...network(1)})), [503, "daily_limit"]);
  h.clock.now += MINUTE;
  assert.equal((await h.send({challengeId: right.challengeId, email: NEW}))[0], 202);
  assert.deepEqual(errorOf(await h.send({purpose: "confirm"}, {uid: "cleo", ...network(2)})), [503, "daily_limit"]);
  assert.deepEqual(await h.confirm({...right, code: h.lastCode()}), CHANGED);
  assert.deepEqual(h.outbox.map(({subject}) => subject), [CODE_MAIL, CODE_MAIL, NOTICE]);
}, {dailySends: "3", users: [...confirmed, {uid: "cleo", email: "cleo@example.test", emailVerified: false}]});

test("a change from an address that isn't confirmed takes one, unless it's confirmed before sending again", async () => {
  const h = await harness({dailySends: "3"});
  const {challengeId} = await h.start({}, NEW);
  h.account.emailVerified = true;
  h.clock.now += MINUTE;
  assert.equal((await h.send({challengeId, email: NEW}))[0], 202);
  assert.deepEqual(errorOf(await h.send({purpose: "confirm"}, {uid: "cleo"})), [401, "unauthorized"]);
  h.auth.accounts.set("cleo", {uid: "cleo", email: "cleo@example.test", emailVerified: false});
  assert.deepEqual(errorOf(await h.send({purpose: "confirm"}, {uid: "cleo"})), [503, "daily_limit"]);
});

both("three different addresses a day for an account", async h => {
  for (const [i, email] of ["a@example.test", "b@example.test", "c@example.test"].entries()) {
    await h.start(network(i), email);
    h.clock.now += HOUR;
  }
  assert.deepEqual(errorOf(await h.send({purpose: "change", email: "d@example.test"}, network(4))), [429, "rate_limited"]);
  // One of the three can still be used.
  assert.equal((await h.send({purpose: "change", email: "A@example.test"}, network(4)))[0], 202);
  h.clock.now = START + 25 * HOUR - 1;
  assert.deepEqual(errorOf(await h.send({purpose: "change", email: "d@example.test"}, network(5))), [429, "rate_limited"]);
  h.clock.now += 1;
  assert.equal((await h.send({purpose: "change", email: "d@example.test"}, network(5)))[0], 202);
});

// ---- Next to a password reset, and to a deletion

/** Both features over the same database, account and clock. */
async function withReset(h, options = {}) {
  const reset = await resetHarness({db: h.db, auth: h.auth, now: () => h.clock.now, sleep: async ms => { h.clock.now += ms; }, ...options});
  const {challengeId, code} = await reset.start(ANA, network(50));
  const {ticket} = (await reset.verify(challengeId, code, network(50))).body;
  return {...reset, finish: async options => {
    const {code: status, body} = await reset.complete(challengeId, ticket, "a new password", {...network(50), ...options});
    return [status, body];
  }};
}

both("a reset that comes during a change waits, and then finds another address", async h => {
  const reset = await withReset(h);
  const right = await h.start({}, NEW);
  let during;
  const {revokeRefreshTokens} = h.auth;
  h.auth.revokeRefreshTokens = async uid => { during = await reset.finish(); return revokeRefreshTokens(uid); };
  assert.deepEqual(await h.confirm(right), CHANGED);
  h.auth.revokeRefreshTokens = revokeRefreshTokens;
  assert.deepEqual(errorOf(during), [429, "rate_limited"]);
  assert.deepEqual(await reset.finish(), START_AGAIN);
  assert.deepEqual([h.account.email, h.account.password], [NEW, "old password"]);
});

both("a change that comes during a reset can't start, and its session is over afterwards", async h => {
  const reset = await withReset(h);
  const right = await h.start({}, NEW);
  const signedInAt = Math.floor(h.clock.now / 1000);
  const during = [];
  let next;
  const {revokeRefreshTokens} = h.auth;
  h.auth.revokeRefreshTokens = async uid => {
    during.push(await h.confirm(right));
    // Nor with a code asked for since the reset began.
    next = await h.start(network(60), OTHER);
    during.push(await h.confirm(next));
    return revokeRefreshTokens(uid);
  };
  assert.deepEqual(await reset.finish(), [200, {status: "changed"}]);
  h.auth.revokeRefreshTokens = revokeRefreshTokens;
  assert.deepEqual(during.map(errorOf), [[410, "start_again"], [429, "rate_limited"]]);
  for (const code of [right, next]) assert.deepEqual(await h.confirm(code, {signedInAt}), [401, {error: "unauthorized"}]);
  assert.deepEqual([h.account.email, h.account.password], [ANA, "a new password"]);
});

test("of a reset and a change at the same moment exactly one wins, whichever starts first", async () => {
  const winners = new Set();
  for (let i = 0; i < 20; i++) {
    const h = await harness();
    const reset = await withReset(h);
    const right = await h.start({}, NEW);
    // The change starts from none to nineteen steps later, so each gets to be first.
    const later = async () => { for (let step = 0; step < i; step++) await new Promise(resolve => setImmediate(resolve)); };
    const signedInAt = Math.floor(h.clock.now / 1000);
    const answers = await Promise.all([reset.finish(), later().then(() => h.confirm(right, {signedInAt}))]);
    const won = answers.map(([code]) => code === 200);
    assert.equal(won.filter(Boolean).length, 1, JSON.stringify(answers));
    winners.add(won[0] ? "reset" : "change");
    assert.deepEqual([h.account.email, h.account.password], won[0] ? [ANA, "a new password"] : [NEW, "old password"]);
  }
  assert.equal(winners.size, 2);
});

both("a finished reset closes the account's open codes, and nobody else's", async h => {
  const reset = await withReset(h);
  const right = await h.start({}, NEW);
  const other = await h.start({uid: "cleo", ...network(1)});
  assert.deepEqual(await reset.finish(), [200, {status: "changed"}]);
  // Even for a session that began after it.
  assert.deepEqual(await h.confirm(right), START_AGAIN);
  assert.equal((await h.confirm(other, {uid: "cleo"}))[0], 200);
  assert.equal((await h.all(CONFIRMATIONS)).filter(({codeHash}) => codeHash !== null).length, 0);
  assert.equal(h.account.email, ANA);
}, {users: [{uid: "ana", email: ANA}, {uid: "cleo", email: "cleo@example.test", emailVerified: false}]});

test("a reset's follow-up waits for a change under way instead of reporting its address", async () => {
  const h = await harness();
  const reset = await withReset(h);
  h.auth.fail.generateVerifyAndChangeEmailLink = failure("auth/internal-error");
  assert.deepEqual(await reset.finish(), [200, {status: "changed"}]);
  h.auth.fail = {};
  const right = await h.start({}, NEW);
  const {updateUser} = h.auth;
  let during;
  h.auth.updateUser = async (...args) => {
    await updateUser(...args);
    during = await reset.work().then(() => "done", ({message}) => message);
  };
  assert.deepEqual(await h.confirm(right), CHANGED);
  assert.equal(during, "Password reset email job will be tried again");
  assert.deepEqual(await reset.jobs(), []);
  assert.equal(reset.logs.some(({message}) => /different address/.test(message)), false);
});

test("two changes of one account at the same moment: one wins and the other is told to wait or start again", async () => {
  const h = await harness();
  const right = await h.start({}, NEW);
  const answers = await Promise.all([h.confirm(right), h.confirm(right)]);
  assert.equal(answers.filter(([code]) => code === 200).length, 1, JSON.stringify(answers));
  assert.equal(names(h).filter(name => name === "write").length, 1);
});

both("a finished change ends the open follow-ups of earlier resets and keeps those someone has to look at", async h => {
  const jobs = h.db.collection(JOBS);
  await jobs.doc("open").set({followUp: true, uid: "ana"});
  await jobs.doc("review").set({followUp: true, uid: "ana", review: "other_address"});
  await jobs.doc("ben").set({followUp: true, uid: "ben"});
  assert.deepEqual(await h.confirm(await h.start({}, NEW)), CHANGED);
  assert.deepEqual((await jobs.get()).docs.map(({id}) => id).sort(), ["ben", "review"]);
});

test("a lock left by a change of unknown outcome ends after two minutes", async () => {
  const h = await harness();
  const right = await h.start({}, NEW);
  const via = h.build({updateAccount: async () => { throw failure("ETIMEDOUT"); }});
  assert.deepEqual(await h.confirm(right, {via}), stopped("either"));
  const next = await h.start(network(1), OTHER);
  assert.deepEqual(errorOf(await h.confirm(next)), [429, "rate_limited"]);
  h.clock.now += LOCK_MS;
  assert.deepEqual(await h.confirm(next), [200, {status: "changed", email: OTHER}]);
});

test("an account deleted during a change answers 401 and leaves nothing to undo", async () => {
  for (const name of ["revokeRefreshTokens", "generateVerifyAndChangeEmailLink", "updateUser"]) {
    const h = await harness({users: confirmed});
    const right = await h.start({}, NEW);
    const run = h.auth[name];
    h.auth[name] = async (...args) => { h.auth.accounts.delete("ana"); return run(...args); };
    const [code] = await h.confirm(right);
    // Without the account there is no pending change to end either, which isn't told apart.
    assert.equal(code, name === "generateVerifyAndChangeEmailLink" ? 503 : 401, name);
    assert.deepEqual([await h.all(LOCKS), h.outbox.length, h.auth.accounts.has("ana")], [[], 1, false]);
  }
});

test("a deletion that runs in the middle of a change leaves no account and no record", async () => {
  for (const name of ["getUserByEmail", "revokeRefreshTokens", "updateUser"]) {
    const h = await harness({users: confirmed});
    const right = await h.start({}, NEW);
    const remove = createAccountDeletion({db: h.db, auth: () => h.auth, keyHealth: {healthy: async () => true}, now: () => h.clock.now,
      log: {info() {}, error() {}}});
    // The deletion's own request was let in before the change ended the session.
    const authorization = token("ana", "password", Math.floor(h.clock.now / 1000) + 60);
    const run = h.auth[name];
    let deleted;
    h.auth[name] = async (...args) => {
      h.auth[name] = run;
      deleted = (await h.post("deleteAccount", {confirm: "delete-account"}, {via: {deleteAccount: remove}, headers: {authorization}}))[0];
      return run(...args);
    };
    assert.equal((await h.confirm(right))[0], 401, name);
    assert.equal(deleted, 200, name);
    assert.deepEqual([await h.all(CONFIRMATIONS), await h.all(LOCKS), h.auth.accounts.has("ana"), h.outbox.length], [[], [], false, 1], name);
    // What the address used of its limits stays.
    assert.ok((await h.all(LIMITS)).length > 0);
  }
});

both("an address's limit outlives the account", async h => {
  const ask = i => {
    h.auth.accounts.set("again" + i, {uid: "again" + i, email: ANA, emailVerified: false});
    return h.send({purpose: "confirm"}, {uid: "again" + i, ...network(i)});
  };
  const remove = createAccountDeletion({db: h.db, auth: () => h.auth, keyHealth: {healthy: async () => true}, now: () => h.clock.now,
    log: {info() {}, error() {}}});
  for (let i = 0; i < 3; i++) {
    assert.equal((await ask(i))[0], 202);
    assert.equal((await h.post("deleteAccount", {confirm: "delete-account"}, {uid: "again" + i, via: {deleteAccount: remove}}))[0], 200);
  }
  assert.deepEqual(errorOf(await ask(3)), [429, "rate_limited"]);
}, {users: confirmed.slice(1)});

test("links, addresses, codes and account IDs stay out of logs, answers and stored records", async () => {
  const h = await harness({users: confirmed});
  const right = await h.start({}, NEW);
  const answers = [await h.confirm({...right, code: wrong(right.code)})];
  h.auth.fail.revokeRefreshTokens = Object.assign(new Error(ANA), {code: ANA});
  answers.push(await h.confirm(right));
  h.auth.fail = {};
  const next = await h.start(network(1), NEW);
  answers.push(await h.confirm(next));
  assert.deepEqual(answers.at(-1), CHANGED);
  assert.ok(h.auth.links.length > 0);
  const stored = JSON.stringify([...h.db.docs].filter(([path]) => !path.startsWith("config/")));
  for (const text of [JSON.stringify(h.logs), JSON.stringify(answers), stored]) {
    for (const secret of [...h.auth.links, "example.invalid", "link-code", ANA, right.code, next.code]) assert.equal(text.includes(secret), false, secret);
  }
  for (const secret of [NEW, right.challengeId, next.challengeId]) assert.equal(JSON.stringify(h.logs).includes(secret) || stored.includes(secret), false, secret);
  assert.equal(JSON.stringify(h.logs).includes("ana"), false);
});

test("the time limits leave room for an answer", () => {
  assert.ok(LONGEST_SEND_MS < CODE_MAIL_TIMEOUT_MS);
  assert.ok(SEND_MS + 1000 < 45_000 && CONFIRM_MS + 1000 < 60_000);
  assert.ok(CONFIRM_MS < LOCK_MS);
});

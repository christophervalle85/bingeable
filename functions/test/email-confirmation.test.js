"use strict";

// Confirming the address an account has, and the limits both endpoints share.

const assert = require("node:assert/strict");
const {randomBytes} = require("node:crypto");
const http = require("node:http");
const test = require("node:test");
const {Firestore} = require("firebase-admin/firestore");
const {CONFIRMATIONS, LOCKS} = require("../account-changes");
const {createConfirmationMailer} = require("../confirmation-mail");
const {recipientPolicy} = require("../password-reset");
const {createEmailConfirmationStore, LIMITS, SWITCH_DOC} = require("../email-confirmation-store");
const {createPasswordResetStore} = require("../password-reset-store");
const {createResendTransport} = require("../resend-transport");
const {harness, failure, CONFIRM_KEY, ANA, OTHER} = require("./email-confirmation-fixture.cjs");
const {memoryFirestore, resetHarness, wrong, START} = require("./password-reset-fixture.cjs");
const {newMarker} = require("../deletion-marker");

const offline = /^127\.0\.0\.1:\d+$/.test(process.env.FIRESTORE_EMULATOR_HOST ?? "");
const MINUTE = 60_000;
const HOUR = 60 * MINUTE;
const DAY = 24 * HOUR;
const UNAVAILABLE = [503, {error: "unavailable"}];
const START_AGAIN = [410, {error: "start_again"}];
const CONFIRMED = [200, {status: "confirmed", email: ANA}];
const network = i => ({network: `203.0.113.${i}`});

// Each case runs against the in-memory database, and against the Firestore
// emulator when one is running.
function both(name, body, options = {}) {
  test(name, async () => body(await harness(options)));
  test(name + " (Firestore emulator)", {skip: offline ? false : "Set FIRESTORE_EMULATOR_HOST to a loopback Firestore emulator"}, async () => {
    const db = new Firestore({projectId: "demo-confirm-" + randomBytes(5).toString("hex")});
    try {
      await body(await harness({db, real: true, ...options}));
    } finally {
      await db.terminate();
    }
  });
}
/** More accounts, `person0` and on, that haven't confirmed their address. */
const crowd = count => Array.from({length: count}, (_, i) => ({uid: `person${i}`, email: `person${i}@example.test`, emailVerified: false}));
const errorOf = ([code, body]) => [code, body.error];
/** How many events each limit holds, sorted. */
const counts = async h => (await h.all(LIMITS)).map(({at}) => at.length).sort();

both("a code sent to the account's address confirms it once and keeps the person signed in", async h => {
  const [code, body] = await h.send({purpose: "confirm"});
  assert.equal(code, 202);
  assert.match(body.challengeId, /^[\w-]{43}$/);
  assert.deepEqual({...body, challengeId: "id"}, {challengeId: "id", expiresIn: 600, resendIn: 60});
  assert.deepEqual(h.outbox.map(({to, subject}) => [to, subject]), [[ANA, "Confirm your email for Bingeable"]]);
  const right = {challengeId: body.challengeId, code: h.lastCode()};
  assert.deepEqual(await h.confirm(right), CONFIRMED);
  assert.equal(h.account.emailVerified, true);
  // Only the flag is written, and nobody is signed out.
  assert.deepEqual(h.steps, [["mail", "Confirm your email for Bingeable"], ["write", {emailVerified: true}]]);
  assert.deepEqual(await h.confirm(right), START_AGAIN);
  assert.deepEqual(await h.send({purpose: "confirm"}), [200, {status: "already_confirmed"}]);
  assert.equal(h.outbox.length, 1);
  assert.deepEqual(await h.all(LOCKS), []);
  assert.deepEqual(h.errors(), []);
});

both("a code lasts ten minutes and five wrong tries", async h => {
  const first = await h.start();
  h.clock.now += 10 * MINUTE;
  assert.deepEqual(await h.confirm(first), [410, {error: "expired"}]);
  const second = await h.start();
  h.clock.now += 10 * MINUTE - 1;
  for (const attemptsLeft of [4, 3, 2, 1]) {
    assert.deepEqual(await h.confirm({...second, code: wrong(second.code)}), [422, {error: "wrong_code", attemptsLeft}]);
  }
  assert.deepEqual(errorOf(await h.confirm({...second, code: wrong(second.code)})), [429, "too_many_tries"]);
  assert.deepEqual(errorOf(await h.confirm(second)), [429, "too_many_tries"]);
  assert.equal(h.account.emailVerified, false);
});

both("a code can be sent again after a minute: the older one stops working and the wrong tries stay", async h => {
  const {challengeId, code} = await h.start();
  await h.confirm({challengeId, code: wrong(code)});
  h.clock.now += MINUTE - 1;
  assert.deepEqual(await h.send({challengeId}), [429, {error: "rate_limited", retryAfter: 1}]);
  h.clock.now += 1;
  assert.equal((await h.send({challengeId}))[0], 202);
  const next = h.lastCode();
  if (next !== code) assert.deepEqual(await h.confirm({challengeId, code}), [422, {error: "wrong_code", attemptsLeft: 3}]);
  assert.deepEqual(await h.confirm({challengeId, code: next}), CONFIRMED);
});

both("only the account's newest code works", async h => {
  const first = await h.start();
  const second = await h.start();
  assert.deepEqual(await h.confirm(first), START_AGAIN);
  assert.deepEqual(await h.confirm(second), CONFIRMED);
});

both("a code works only for the account that asked for it, in a session at least as new", async h => {
  const right = await h.start({signedInAt: START / 1000});
  assert.deepEqual(await h.confirm(right, {uid: "ben"}), START_AGAIN);
  assert.deepEqual(await h.confirm(right, {signedInAt: START / 1000 - 1}), START_AGAIN);
  assert.deepEqual(await h.confirm(right, {signedInAt: START / 1000 + 1}), CONFIRMED);
  assert.equal(h.auth.accounts.get("ben").emailVerified, true);
});

both("an address that changed since the code was sent isn't confirmed", async h => {
  const right = await h.start();
  h.account.email = OTHER;
  assert.deepEqual(await h.confirm(right), START_AGAIN);
  assert.equal(h.account.emailVerified, false);
  assert.deepEqual(await h.all(LOCKS), []);
});

test("an address that changes while it's being confirmed loses its mark again", async () => {
  const h = await harness();
  const right = await h.start();
  const {updateUser} = h.auth;
  h.auth.updateUser = async (uid, properties) => {
    h.auth.updateUser = updateUser;
    h.account.email = OTHER;
    return updateUser(uid, properties);
  };
  assert.deepEqual(await h.confirm(right), START_AGAIN);
  assert.deepEqual([h.account.email, h.account.emailVerified], [OTHER, false]);
});

test("a confirmation Firebase refused gives the lock back", async () => {
  const h = await harness();
  const right = await h.start();
  const via = h.build({updateAccount: async () => { throw Object.assign(failure("auth/internal-error"), {refused: true}); }});
  assert.deepEqual(await h.confirm(right, {via}), UNAVAILABLE);
  assert.deepEqual([await h.all(LOCKS), h.account.emailVerified], [[], false]);
  // Its code is used up.
  assert.deepEqual(await h.confirm(right), START_AGAIN);
});

test("an account whose address can't be written as a domain gets no code", async () => {
  const h = await harness({users: [{uid: "ana", email: "v@g%6dail.example", emailVerified: false}]});
  assert.deepEqual(await h.send({purpose: "confirm"}), [422, {error: "undeliverable_domain", reason: "missing"}]);
  assert.equal(h.outbox.length, 0);
});

test("a confirmation without an answer counts when it did arrive, and keeps the lock when it can't be told", async () => {
  for (const arrives of [true, false]) {
    const h = await harness();
    const right = await h.start();
    h.auth.updateUser = async (uid, properties) => {
      if (arrives) Object.assign(h.account, properties);
      throw failure("app/network-error");
    };
    assert.deepEqual(await h.confirm(right), arrives ? CONFIRMED : UNAVAILABLE);
    assert.equal((await h.all(LOCKS)).length, arrives ? 0 : 1);
    assert.deepEqual(h.errors(), [{step: "confirm", code: "app/network-error"}]);
  }
});

test("guests, other providers, revoked tokens and callers App Check doesn't know are refused before Firestore is asked about them", async () => {
  const h = await harness({isGenuineApp: async req => !req.headers["x-other-app"]});
  const send = options => h.send({purpose: "confirm"}, options);
  assert.deepEqual(await send({provider: "anonymous"}), [403, {error: "not_allowed"}]);
  assert.deepEqual(await send({uid: "apple", provider: "apple.com"}), [403, {error: "not_allowed"}]);
  assert.deepEqual(await send({headers: {authorization: undefined}}), [401, {error: "unauthorized"}]);
  h.auth.calls.length = 0;
  assert.deepEqual(await send({headers: {"x-other-app": "1"}}), [401, {error: "unauthorized"}]);
  assert.deepEqual(h.auth.calls, []);
  const signedInAt = START / 1000;
  h.clock.now += 1000;
  await h.auth.revokeRefreshTokens("ana");
  assert.deepEqual(await send({signedInAt}), [401, {error: "unauthorized"}]);
  assert.deepEqual([(await h.all(CONFIRMATIONS)).length, h.outbox.length], [0, 0]);
  const unknown = await harness({isGenuineApp: async () => { throw failure(14); }});
  assert.deepEqual(await unknown.send({purpose: "confirm"}), UNAVAILABLE);
});

test("anything but the exact fields is refused", async () => {
  const h = await harness();
  const id = "a".repeat(43);
  for (const body of [{}, {purpose: "change"}, {purpose: "confirm", email: OTHER}, {purpose: "other"}, {purpose: "confirm", challengeId: id},
    {challengeId: "short"}, {email: OTHER}, {purpose: true}, []]) {
    assert.deepEqual(await h.send(body), [400, {error: "invalid_request"}], JSON.stringify(body));
  }
  for (const body of [{challengeId: id}, {challengeId: id, code: "1234567"}, {challengeId: id, code: "1234 5678"}, {challengeId: "b", code: "12345678"}]) {
    assert.deepEqual(await h.confirm(body), [400, {error: "invalid_request"}], JSON.stringify(body));
  }
  const [code, body, headers] = await h.post("sendEmailConfirmation", {purpose: "confirm"}, {method: "GET"});
  assert.deepEqual([code, body, headers.Allow, headers["Cache-Control"]], [405, {error: "method_not_allowed"}, "POST", "no-store"]);
  assert.deepEqual(await h.confirm({challengeId: id, code: "12345678"}), START_AGAIN);
});

both("both endpoints are off until the switch holds exactly true", async h => {
  const right = await h.start();
  for (const value of [{enabled: false}, {enabled: "true"}, {}]) {
    await h.db.doc(SWITCH_DOC).set(value);
    assert.deepEqual(await h.send({purpose: "confirm"}), UNAVAILABLE);
    assert.deepEqual(await h.confirm(right), UNAVAILABLE);
  }
  await h.db.doc(SWITCH_DOC).delete();
  assert.deepEqual(await h.send({purpose: "confirm"}), UNAVAILABLE);
  await h.db.doc(SWITCH_DOC).set({enabled: true});
  assert.deepEqual(await h.confirm(right), CONFIRMED);
});

test("the switch is read before the token is checked, and again before a code is stored or used", async () => {
  const off = await harness();
  await off.db.doc(SWITCH_DOC).set({enabled: false});
  assert.deepEqual(await off.send({purpose: "confirm"}), UNAVAILABLE);
  assert.deepEqual(off.auth.calls, []);
  // It goes off while the domain is being looked up.
  const h = await harness({checkDomain: async () => { await h.db.doc(SWITCH_DOC).set({enabled: false}); return "ok"; }});
  assert.deepEqual(await h.send({purpose: "confirm"}), UNAVAILABLE);
  assert.deepEqual([h.outbox.length, (await h.all(CONFIRMATIONS)).length], [0, 0]);
});

test("the two features, and the two kinds of code, never share a hash", async () => {
  const options = {hashKey: CONFIRM_KEY, dailySends: 5};
  assert.notEqual(createEmailConfirmationStore(memoryFirestore(), options).addressKey(ANA),
    createPasswordResetStore(memoryFirestore(), options).addressKey(ANA));
  const h = await harness();
  const right = await h.start();
  const [path] = [...h.db.docs.keys()].filter(key => key.startsWith(CONFIRMATIONS));
  h.db.docs.set(path, {...h.db.docs.get(path), purpose: "change"});
  assert.deepEqual(errorOf(await h.confirm({...right, email: ANA})), [422, "wrong_code"]);
});

test("a domain that doesn't exist or takes no mail is refused before anything is sent or counted for it", async () => {
  const h = await harness();
  for (const reason of ["missing", "no_mail"]) {
    h.domains.set("example.test", reason);
    assert.deepEqual(await h.send({purpose: "confirm"}), [422, {error: "undeliverable_domain", reason}]);
  }
  assert.deepEqual([h.outbox.length, (await h.all(CONFIRMATIONS)).length], [0, 0]);
  // Only the two network limits: a corrected address has all its codes left.
  assert.equal((await h.all(LIMITS)).length, 1);
  h.domains.set("example.test", "unknown");
  assert.equal((await h.send({purpose: "confirm"}))[0], 202);
});

test("a caller over a limit causes no lookup", async () => {
  let lookups = 0;
  const h = await harness({checkDomain: async () => { lookups++; return "ok"; }});
  for (let i = 0; i < 3; i++) await h.start();
  assert.deepEqual(errorOf(await h.send({purpose: "confirm"})), [429, "rate_limited"]);
  assert.equal(lookups, 3);
});

test("an email that may have been sent stays counted, and one still being handled counts as sent", async () => {
  const h = await harness();
  const answers = [failure("mail/timeout"), failure("mail/in-progress")];
  const via = h.build({mailer: {...h.mailer, sendConfirmCode: async () => { throw answers.shift(); }}});
  assert.deepEqual(await h.send({purpose: "confirm"}, {via}), [503, {error: "send_failed"}]);
  assert.equal((await h.send({purpose: "confirm"}, {via}))[0], 202);
  assert.deepEqual(await counts(h), [2, 2, 2, 2, 2]);
  await h.start();
  assert.deepEqual(errorOf(await h.send({purpose: "confirm"})), [429, "rate_limited"]);
  assert.deepEqual(h.errors(), [{step: "send", code: "mail/timeout"}, {step: "send", code: "mail/in-progress"}]);
});

both("an email that was certainly refused gives the account and the address theirs back, but not the shared limits", async h => {
  const refuse = async () => { throw Object.assign(failure("mail/key-refused"), {refused: true}); };
  const via = h.build({mailer: {...h.mailer, sendConfirmCode: refuse, sendChangeCode: refuse}});
  // The network, the hour and the day each count it; the account and the address don't.
  assert.deepEqual(await h.send({purpose: "confirm"}, {via}), [503, {error: "send_failed"}]);
  assert.deepEqual(await counts(h), [0, 0, 1, 1, 1]);
  for (const name of ["a", "b", "c", "d"]) {
    assert.deepEqual(errorOf(await h.send({purpose: "change", email: name + "@example.test"}, {via})), [503, "send_failed"]);
  }
  // Nothing of that stands in the way of three codes, and one sent again and refused is given back alone.
  await h.start();
  const {challengeId} = await h.start();
  h.clock.now += MINUTE;
  assert.deepEqual(errorOf(await h.send({challengeId}, {via})), [503, "send_failed"]);
  await h.start();
  assert.deepEqual(errorOf(await h.send({purpose: "confirm"}, network(1))), [429, "rate_limited"]);
});

test("refused emails, one after another, still end at the limits everyone shares", async () => {
  const refuse = async () => { throw Object.assign(failure("mail/key-refused"), {refused: true}); };
  const h = await harness();
  const via = h.build({mailer: {...h.mailer, sendConfirmCode: refuse}});
  for (let i = 0; i < 15; i++) {
    if (i === 8) h.clock.now += MINUTE;
    assert.deepEqual(errorOf(await h.send({purpose: "confirm"}, {via, ...network(i)})), [503, "send_failed"]);
  }
  assert.deepEqual(errorOf(await h.send({purpose: "confirm"}, {via, ...network(20)})), [429, "rate_limited"]);
  const one = await harness();
  const same = one.build({mailer: {...one.mailer, sendConfirmCode: refuse}});
  for (let i = 0; i < 10; i++) {
    if (i === 8) one.clock.now += MINUTE;
    assert.equal((await one.send({purpose: "confirm"}, {via: same}))[0], 503);
  }
  assert.deepEqual(errorOf(await one.send({purpose: "confirm"}, {via: same})), [429, "rate_limited"]);
});

test("what was given back is given back once, also when the reply is lost or the switch goes off", async () => {
  const h = await harness({retry: {attempts: 3, retryBudget: null, sleep: async () => {}}});
  await h.start();
  const via = h.build({mailer: {...h.mailer, sendConfirmCode: async () => {
    await h.db.doc(SWITCH_DOC).set({enabled: false});
    h.db.hooks.push(stage => { if (stage === "after") throw failure(14); });
    throw Object.assign(failure("mail/key-refused"), {refused: true});
  }}});
  // At the same moment as the first, whose own count has to stay.
  assert.deepEqual(await h.send({purpose: "confirm"}, {via}), [503, {error: "send_failed"}]);
  assert.equal(h.db.hooks.length, 0);
  assert.deepEqual(await counts(h), [1, 1, 2, 2, 2]);
  assert.deepEqual(h.errors(), [{step: "send", code: "mail/key-refused"}]);
});

test("whether a refusal is given back depends on what Resend answers: its key is, the address isn't", async t => {
  let answer;
  const server = http.createServer((req, res) => { req.resume(); res.writeHead(answer[0], {"Content-Type": "application/json"}).end(JSON.stringify(answer[1])); });
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
  t.after(() => { server.closeAllConnections(); server.close(); });
  const mailer = createConfirmationMailer({from: "codes@example.test",
    transport: createResendTransport({apiKey: "re_test", url: `http://127.0.0.1:${server.address().port}/`, retryWaitMs: 1})});
  for (const [reply, code, given] of [[[422, {name: "validation_error"}], "mail/refused", false], [[408, {}], "mail/refused", false],
    [[401, {name: "missing_api_key"}], "mail/key-refused", true]]) {
    answer = reply;
    const h = await harness({mailer});
    // An hour apart, so what stops the fourth is the number of addresses in a day.
    const ask = async name => { h.clock.now += HOUR; return errorOf(await h.send({purpose: "change", email: name + "@example.test"})); };
    for (const name of ["a", "b", "c"]) assert.deepEqual(await ask(name), [503, "send_failed"]);
    assert.deepEqual(h.errors(), Array(3).fill({step: "send", code}));
    // The account, its three addresses, the network, the hour and the day.
    assert.deepEqual(await counts(h), given ? [0, 0, 0, 0, 1, 3, 3] : [1, 1, 1, 1, 3, 3, 3]);
    assert.deepEqual(await ask("d"), given ? [503, "send_failed"] : [429, "rate_limited"]);
  }
});

both("an address that got a code counts, also when sending it again was refused", async h => {
  const refuse = async () => { throw Object.assign(failure("mail/key-refused"), {refused: true}); };
  const via = h.build({mailer: {...h.mailer, sendChangeCode: refuse}});
  const {challengeId, email} = await h.start({}, "a@example.test");
  h.clock.now += MINUTE;
  assert.deepEqual(errorOf(await h.send({challengeId, email}, {via})), [503, "send_failed"]);
  for (const name of ["b", "c"]) {
    h.clock.now += HOUR;
    await h.start({}, name + "@example.test");
  }
  h.clock.now += HOUR;
  assert.deepEqual(errorOf(await h.send({purpose: "change", email: "d@example.test"})), [429, "rate_limited"]);
});

test("giving back has a time limit, and the answer doesn't depend on it", async () => {
  const h = await harness();
  const via = h.build({sendDeadlines: {prepareMs: 3000, giveBackMs: 100}, mailer: {...h.mailer, sendConfirmCode: async () => {
    h.db.runTransaction = () => new Promise(() => {});
    throw Object.assign(failure("mail/key-refused"), {refused: true});
  }}});
  const startedAt = performance.now();
  assert.deepEqual(await h.send({purpose: "confirm"}, {via}), [503, {error: "send_failed"}]);
  assert.ok(performance.now() - startedAt < 1500);
  assert.deepEqual(h.errors(), [{step: "send", code: "mail/key-refused"}, {step: "give_back", code: "ETIMEDOUT"}]);
});

test("someone outside the list of recipients gets no email in development", async () => {
  const h = await harness({recipients: "someone@example.test", development: true, dailySends: undefined});
  assert.deepEqual(await h.send({purpose: "confirm"}), UNAVAILABLE);
  assert.equal(h.outbox.length, 0);
});

test("without a mailer or a usable hash key both endpoints answer 503 and read nothing", async () => {
  for (const broken of [{mailer: null}, {hashKey: "short"}, {hashKey: undefined}]) {
    const h = await harness();
    const via = h.build(broken);
    h.db.reads.length = 0;
    assert.deepEqual(await h.send({purpose: "confirm"}, {via}), UNAVAILABLE);
    assert.deepEqual(await h.confirm({challengeId: "a".repeat(43), code: "12345678"}, {via}), UNAVAILABLE);
    assert.deepEqual([h.db.reads, h.auth.calls], [[], []]);
  }
});

// ---- Limits. Each is used up exactly, refused once more, and free again at its end.

both("three codes an hour and six a day for an account", async h => {
  for (let i = 0; i < 3; i++) await h.start(network(i));
  // The address has had its three of the day too, so an hour wouldn't be enough.
  assert.deepEqual(await h.send({purpose: "confirm"}, network(9)), [429, {error: "rate_limited", retryAfter: 3600, tryAgain: "tomorrow"}]);
  h.clock.now += HOUR - 1;
  // Its address allows three a day too, so the rest go to a new one each.
  h.account.email = "ana2@example.test";
  assert.deepEqual(errorOf(await h.send({purpose: "confirm"}, network(9))), [429, "rate_limited"]);
  h.clock.now += 1;
  for (let i = 0; i < 3; i++) await h.start(network(i));
  h.account.email = "ana3@example.test";
  h.clock.now += HOUR;
  assert.deepEqual(errorOf(await h.send({purpose: "confirm"}, network(9))), [429, "rate_limited"]);
  h.clock.now = START + DAY - 1;
  assert.deepEqual(await h.send({purpose: "confirm"}, network(9)), [429, {error: "rate_limited", retryAfter: 1}]);
  h.clock.now += 1;
  await h.start(network(9));
});

both("three codes a day and six in thirty days for an address, whichever accounts ask", async h => {
  const ask = i => {
    h.auth.accounts.set("guest" + i, {uid: "guest" + i, email: ANA, emailVerified: false});
    return h.send({purpose: "confirm"}, {uid: "guest" + i, ...network(i)});
  };
  for (let i = 0; i < 3; i++) assert.equal((await ask(i))[0], 202);
  h.clock.now += DAY - 1;
  assert.deepEqual(errorOf(await ask(3)), [429, "rate_limited"]);
  h.clock.now += 1;
  for (let i = 4; i < 7; i++) assert.equal((await ask(i))[0], 202);
  h.clock.now += DAY;
  // A wait of days is "later", and one of up to a day "tomorrow".
  assert.deepEqual(await ask(7), [429, {error: "rate_limited", retryAfter: 3600, tryAgain: "later"}]);
  h.clock.now = START + 29 * DAY;
  assert.deepEqual(await ask(7), [429, {error: "rate_limited", retryAfter: 3600, tryAgain: "tomorrow"}]);
  h.clock.now = START + 30 * DAY - HOUR;
  assert.deepEqual(await ask(7), [429, {error: "rate_limited", retryAfter: 3600}]);
  h.clock.now = START + 30 * DAY - 1;
  assert.deepEqual(errorOf(await ask(8)), [429, "rate_limited"]);
  h.clock.now += 1;
  assert.equal((await ask(9))[0], 202);
});

both("what is kept about an address can be cleaned up thirty days after its last code, and the other limits after a day", async h => {
  await h.start();
  h.clock.now += HOUR;
  await h.start();
  const kept = (await h.all(LIMITS)).map(({purgeAt}) => purgeAt.toMillis() - h.clock.now).sort((a, b) => a - b);
  assert.deepEqual(kept, [DAY, DAY, DAY, DAY, 30 * DAY]);
});

test("the two spellings of an international domain are one address for the limits", async () => {
  const h = await harness({users: crowd(4)});
  const ask = (i, email) => h.send({purpose: "change", email}, {uid: "person" + i, ...network(i)});
  for (const [i, email] of ["v@fa\u00df.example", "V@xn--fa-hia.example", "v@FA\u00df.example"].entries()) assert.equal((await ask(i, email))[0], 202);
  assert.deepEqual(errorOf(await ask(3, "v@xn--fa-hia.example")), [429, "rate_limited"]);
  assert.deepEqual(new Set(h.outbox.map(({to}) => to)), new Set(["v@xn--fa-hia.example"]));
});

test("ten calls a minute and sixty an hour for an account, answered before Firestore counts them", async () => {
  const h = await harness();
  let sent = 0;
  const attempt = () => h.confirm({challengeId: "a".repeat(43), code: "12345678"}, {network: `203.0.${sent % 200}.${Math.floor(sent++ / 200)}`});
  for (let minute = 0; minute < 6; minute++) {
    for (let i = 0; i < 10; i++) assert.deepEqual(await attempt(), START_AGAIN);
    const before = (await counts(h)).length;
    // In the last of these minutes the hour is used up too.
    assert.deepEqual(await attempt(), [429, {error: "rate_limited", retryAfter: minute === 5 ? 55 * 60 : 60}]);
    assert.equal((await counts(h)).length, before);
    h.clock.now += MINUTE;
  }
  assert.deepEqual(await attempt(), [429, {error: "rate_limited", retryAfter: 54 * 60}]);
  h.clock.now = START + HOUR;
  assert.deepEqual(await attempt(), START_AGAIN);
});

test("calls without a valid sign-in don't use up what others may call", async () => {
  const h = await harness();
  for (let i = 0; i < 320; i++) {
    assert.deepEqual(await h.send({purpose: "confirm"}, {provider: "anonymous", network: `198.51.${i % 200}.1`}), [403, {error: "not_allowed"}]);
  }
  assert.equal((await h.send({purpose: "confirm"}))[0], 202);
});

both("ten requests an hour and twenty a day from a network", async h => {
  const ask = i => h.send({purpose: "confirm"}, {uid: "person" + i});
  for (let i = 0; i < 10; i++) assert.equal((await ask(i))[0], 202);
  assert.deepEqual(errorOf(await ask(10)), [429, "rate_limited"]);
  h.clock.now += HOUR;
  for (let i = 10; i < 20; i++) assert.equal((await ask(i))[0], 202);
  h.clock.now += HOUR;
  assert.deepEqual(errorOf(await ask(20)), [429, "rate_limited"]);
  assert.equal((await h.send({purpose: "confirm"}, {uid: "person20", ...network(1)}))[0], 202);
}, {users: crowd(21)});

test("an IPv6 /48 gets three times a network's tries", async () => {
  const h = await harness({users: crowd(91)});
  const attempt = i => h.confirm({challengeId: "a".repeat(43), code: "12345678"}, {uid: "person" + i, network: `2001:db8:1:${i % 9}::1`});
  for (let i = 0; i < 90; i++) {
    if (i % 25 === 0) h.clock.now += MINUTE;
    assert.deepEqual(await attempt(i), START_AGAIN);
  }
  assert.deepEqual(errorOf(await attempt(90)), [429, "rate_limited"]);
});

both("thirty tries an hour from a network", async h => {
  const right = await h.start();
  const other = {challengeId: "a".repeat(43), code: "12345678"};
  for (let i = 0; i < 30; i++) {
    if (i % 5 === 0) h.clock.now += MINUTE;
    assert.deepEqual(await h.confirm(other, {uid: "person" + i}), START_AGAIN);
  }
  assert.deepEqual(errorOf(await h.confirm(right)), [429, "rate_limited"]);
  assert.deepEqual(await h.confirm(right, network(1)), CONFIRMED);
}, {users: [{uid: "ana", email: ANA, emailVerified: false}, ...crowd(30)]});

both("fifteen codes an hour for everyone together, then the day's limit", async h => {
  const ask = i => h.send({purpose: "confirm"}, {uid: "person" + i, ...network(i)});
  for (let i = 0; i < 15; i++) assert.equal((await ask(i))[0], 202);
  assert.deepEqual(await ask(15), [429, {error: "rate_limited", retryAfter: 3600}]);
  assert.ok(h.logs.some(({level, message}) => level === "warn" && message === "Email confirmation emails reached the hourly limit"));
  h.clock.now += HOUR;
  for (let i = 15; i < 20; i++) assert.equal((await ask(i))[0], 202);
  assert.deepEqual(await ask(20), [503, {error: "daily_limit"}]);
  assert.ok(h.logs.some(({level, message}) => level === "error" && message === "Email confirmation emails reached the daily limit"));
  h.clock.now = START + DAY - 1;
  assert.deepEqual(errorOf(await ask(21)), [503, "daily_limit"]);
  h.clock.now += 1;
  assert.equal((await ask(22))[0], 202);
}, {users: crowd(23), dailySends: "20"});

test("production sends 35 a day unless told otherwise, and development never more than 5", () => {
  const limit = options => recipientPolicy({defaultSends: 35, ...options}).dailySends;
  assert.deepEqual([limit({development: false}), limit({development: false, dailySends: "20"}), limit({development: true}),
    limit({development: true, dailySends: "35"})], [35, 20, 5, 5]);
});

both("a used-up day here leaves password resets working, and the other way round", async h => {
  const reset = await resetHarness({db: h.db, auth: h.auth, now: () => h.clock.now, dailySends: "1"});
  assert.equal((await h.send({purpose: "confirm"}))[0], 202);
  assert.deepEqual(errorOf(await h.send({purpose: "confirm"}, {uid: "ben2", ...network(1)})), [503, "daily_limit"]);
  assert.equal((await reset.post("requestPasswordReset", {email: "ben@example.test"})).code, 202);
  h.clock.now += DAY;
  assert.equal((await reset.post("requestPasswordReset", {email: "ben@example.test"})).code, 202);
  assert.equal((await reset.post("requestPasswordReset", {email: ANA}, {network: "203.0.113.7"})).code, 503);
  assert.equal((await h.send({purpose: "confirm"}))[0], 202);
}, {dailySends: "1", users: [{uid: "ana", email: ANA, emailVerified: false}, {uid: "ben", email: "ben@example.test"},
  {uid: "ben2", email: "ben2@example.test", emailVerified: false}]});

// ---- Codes, privacy and deletion

both("a code of one feature fails in the other, even with the same key", async h => {
  const reset = await resetHarness({db: h.db, auth: h.auth, now: () => h.clock.now, hashKey: CONFIRM_KEY});
  const asked = await reset.start(ANA);
  const mine = await h.start();
  const answer = async (id, code) => { const {code: status, body} = await reset.verify(id, code); return [status, body.error]; };
  assert.deepEqual(await h.confirm(asked), START_AGAIN);
  assert.deepEqual(await answer(mine.challengeId, mine.code), [410, "start_again"]);
  // Nor does the code itself, with the other's challenge.
  assert.deepEqual(errorOf(await h.confirm({challengeId: mine.challengeId, code: asked.code})), [422, "wrong_code"]);
  assert.deepEqual(await answer(asked.challengeId, mine.code), [422, "wrong_code"]);
  assert.deepEqual(await h.confirm(mine), CONFIRMED);
});

test("twenty wrong tries at the same moment count five", async () => {
  const h = await harness();
  const right = await h.start();
  // Four instances, so that no answer comes from an instance's own limit.
  const instances = Array.from({length: 4}, () => h.build());
  const answers = await Promise.all(Array.from({length: 20}, (_, i) =>
    h.confirm({...right, code: wrong(right.code)}, {...network(i), via: instances[i % 4]})));
  const counts = answers.map(([, body]) => body.error).reduce((sum, name) => ({...sum, [name]: (sum[name] ?? 0) + 1}), {});
  assert.deepEqual(counts, {wrong_code: 4, too_many_tries: 16});
  assert.deepEqual(errorOf(await h.confirm(right)), [429, "too_many_tries"]);
  assert.ok(h.db.aborted > 0);
});

test("the right code twice at the same moment confirms once", async () => {
  const h = await harness();
  const right = await h.start();
  const answers = await Promise.all([h.confirm(right), h.confirm(right)]);
  assert.equal(answers.filter(([code]) => code === 200).length, 1);
  assert.equal(h.steps.filter(([step]) => step === "write").length, 1);
});

test("a send or a check whose reply was lost is counted once", async () => {
  const h = await harness({retry: {attempts: 3, retryBudget: null, sleep: async () => {}}});
  const lose = stage => { if (stage === "after") throw failure(14); };
  h.db.hooks.push(undefined, lose);
  const right = await h.start();
  assert.equal(h.db.hooks.length, 0);
  assert.equal((await h.all(CONFIRMATIONS)).length, 1);
  assert.equal(h.outbox.length, 1);
  assert.deepEqual(await counts(h), [1, 1, 1, 1, 1]);
  h.db.hooks.push(lose);
  assert.deepEqual(await h.confirm(right), CONFIRMED);
  assert.equal(h.db.hooks.length, 0);
  // The network's one try is new.
  assert.deepEqual(await counts(h), [1, 1, 1, 1, 1, 1]);
});

both("nothing is started or confirmed for an account that is being deleted", async h => {
  const right = await h.start();
  await h.db.doc("deletions/ana").set(newMarker(h.clock.now));
  assert.deepEqual(await h.send({purpose: "confirm"}), UNAVAILABLE);
  assert.deepEqual(await h.confirm(right), UNAVAILABLE);
  assert.equal(h.account.emailVerified, false);
  assert.deepEqual(await h.all(LOCKS), []);
});

test("logs and stored records hold no address, code, challenge or account ID", async () => {
  const h = await harness();
  const right = await h.start();
  await h.confirm({...right, code: wrong(right.code)});
  await h.confirm(right);
  h.auth.fail.getUser = Object.assign(new Error(`about ${ANA}`), {code: `auth/${ANA}`});
  h.clock.now += MINUTE;
  await h.send({purpose: "confirm"});
  const logged = JSON.stringify(h.logs);
  for (const secret of [ANA, "ana", right.code, right.challengeId, CONFIRM_KEY]) assert.equal(logged.includes(secret), false, secret);
  assert.deepEqual(h.errors(), [{step: "send", code: "unknown"}]);
  const stored = JSON.stringify([...h.db.docs].filter(([path]) => !path.startsWith("config/")));
  for (const secret of [ANA, right.code, right.challengeId, CONFIRM_KEY]) assert.equal(stored.includes(secret), false, secret);
});

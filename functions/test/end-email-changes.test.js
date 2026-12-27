"use strict";

// The endpoint that ends pending changes of address after a reset by link.

const assert = require("node:assert/strict");
const test = require("node:test");
const {createEndEmailChanges} = require("../end-email-changes");
const {harness, failure, ANA} = require("./email-confirmation-fixture.cjs");
const {START} = require("./password-reset-fixture.cjs");

const MINUTE = 60_000;
const ENDED = [200, {status: "ended"}];
const end = async (h, options) => (await h.post("endEmailChanges", {}, options)).slice(0, 2);
const cancels = h => h.steps.filter(([name]) => name === "generateVerifyAndChangeEmailLink");

test("it ends the pending changes of the caller's current address, and sends and stores nothing", async () => {
  const h = await harness();
  h.db.docs.clear();
  assert.deepEqual(await end(h), ENDED);
  const [[, from, to]] = cancels(h);
  assert.equal(from, ANA);
  assert.match(to, /^[0-9a-f]{32}@example\.invalid$/);
  assert.deepEqual([h.steps.length, h.outbox.length, h.db.docs.size], [1, 0, 0]);
  assert.deepEqual([h.account.email, h.account.emailVerified, h.account.password], [ANA, false, "old password"]);
  assert.doesNotMatch(JSON.stringify(h.logs), /example|link-code|ana/);
});

test("it needs the genuine app, and a password account, however long ago it signed in", async () => {
  const h = await harness();
  const signedInAt = START / 1000;
  assert.deepEqual(await end(h, {provider: "anonymous"}), [403, {error: "not_allowed"}]);
  assert.deepEqual(await end(h, {provider: "apple.com"}), [403, {error: "not_allowed"}]);
  assert.deepEqual(await end(h, {headers: {authorization: undefined}}), [401, {error: "unauthorized"}]);
  const via = {endEmailChanges: createEndEmailChanges({auth: () => h.auth, keyHealth: {healthy: async () => true}, now: () => h.clock.now,
    isGenuineApp: async () => false, log: {info() {}, error() {}}})};
  assert.deepEqual(await end(h, {via}), [401, {error: "unauthorized"}]);
  assert.deepEqual((await h.post("endEmailChanges", {email: ANA})).slice(0, 2), [400, {error: "invalid_request"}]);
  assert.deepEqual(cancels(h), []);
  h.clock.now += 24 * 60 * MINUTE;
  assert.deepEqual(await end(h, {signedInAt}), ENDED);
});

test("calls without a valid sign-in don't use up what others may call", async () => {
  const h = await harness();
  for (let i = 0; i < 320; i++) {
    assert.deepEqual(await end(h, {provider: "anonymous", network: `198.51.${i % 200}.1`}), [403, {error: "not_allowed"}]);
  }
  assert.deepEqual(await end(h, {network: "203.0.113.1"}), ENDED);
});

test("it is tried twice, and a failure is answered and logged without details", async () => {
  const h = await harness();
  const run = h.auth.generateVerifyAndChangeEmailLink;
  h.auth.generateVerifyAndChangeEmailLink = async (...args) => {
    h.auth.generateVerifyAndChangeEmailLink = run;
    throw failure("auth/internal-error");
  };
  assert.deepEqual(await end(h), ENDED);
  h.auth.fail.generateVerifyAndChangeEmailLink = Object.assign(new Error(ANA), {code: "auth/internal-error"});
  assert.deepEqual(await end(h), [503, {error: "unavailable"}]);
  assert.deepEqual(h.errors(), [{step: "end", code: "auth/internal-error"}]);
});

test("a new sign-in isn't held up by what an older one used", async () => {
  const h = await harness();
  const signedInAt = START / 1000;
  for (let i = 0; i < 10; i++) {
    if (i && i % 3 === 0) h.clock.now += MINUTE;
    assert.deepEqual(await end(h, {signedInAt}), ENDED);
  }
  assert.equal((await end(h, {signedInAt}))[0], 429);
  h.clock.now += 1000;
  await h.auth.revokeRefreshTokens("ana");
  assert.deepEqual(await end(h, {signedInAt}), [401, {error: "unauthorized"}]);
  assert.deepEqual(await end(h), ENDED);
});

test("three calls a minute and ten an hour for a sign-in, and thirty a minute for a network", async () => {
  const h = await harness();
  const signedInAt = START / 1000;
  for (let i = 0; i < 10; i++) {
    if (i && i % 3 === 0) {
      assert.deepEqual((await end(h, {signedInAt}))[1].error, "rate_limited");
      h.clock.now += MINUTE;
    }
    assert.deepEqual(await end(h, {signedInAt}), ENDED);
  }
  h.clock.now += MINUTE;
  assert.equal((await end(h, {signedInAt}))[0], 429);
  h.clock.now = START + 60 * MINUTE;
  assert.deepEqual(await end(h, {signedInAt}), ENDED);
  const crowd = await harness({users: Array.from({length: 31}, (_, i) => ({uid: `p${i}`, email: `p${i}@example.test`}))});
  for (let i = 0; i < 30; i++) assert.deepEqual(await end(crowd, {uid: `p${i}`}), ENDED);
  crowd.auth.calls.length = 0;
  const [code, body, headers] = await crowd.post("endEmailChanges", {}, {uid: "p30"});
  assert.deepEqual([code, body, headers["Retry-After"], crowd.auth.calls], [429, {error: "rate_limited", retryAfter: 60}, "60", []]);
});

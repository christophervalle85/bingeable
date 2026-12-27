"use strict";

const {refused} = require("./loopback-only.cjs");
const assert = require("node:assert/strict");
const https = require("node:https");
const net = require("node:net");
const test = require("node:test");
const {inspect} = require("node:util");
const {createResendTransport} = require("../resend-transport");
const {errorCode} = require("../account-request");
const {resendServer, reply, refusal, KEY} = require("./resend-server.cjs");

const MESSAGE = {from: "codes@example.test", to: "someone@example.test", subject: "Your Bingeable code",
  text: "01234567\n", html: "<p>01234567</p>"};

const unhandled = [];
process.on("unhandledRejection", error => unhandled.push(error));

async function setUp(t, options = {}) {
  const server = await resendServer(t);
  const send = createResendTransport({apiKey: KEY, url: server.url, retryWaitMs: 5, ...options});
  /** The code it rejected with, or "accepted". Every rejection is checked for anything private. */
  const outcome = async (...args) => {
    try {
      await send(MESSAGE, ...args);
      return "accepted";
    } catch (error) {
      const shown = inspect(error, {depth: 10, showHidden: true}) + error.stack + JSON.stringify(error);
      for (const secret of [KEY, "someone@", "codes@", "01234567", "A message about"]) assert.equal(shown.includes(secret), false, secret);
      assert.equal(error.cause, undefined);
      assert.equal(errorCode(error), error.code, "the code can be logged");
      return error.code;
    }
  };
  return {...server, send, outcome};
}

test("an email is one POST with the key, a user agent and a new idempotency key", async t => {
  const h = await setUp(t);
  assert.deepEqual([await h.outcome(), await h.outcome()], ["accepted", "accepted"]);
  assert.equal(h.requests.length, 2);
  const [{method, path, headers, body}, second] = h.requests;
  assert.deepEqual([method, path, headers.authorization, headers["content-type"]],
    ["POST", "/emails", "Bearer " + KEY, "application/json"]);
  assert.ok(headers["user-agent"]);
  assert.deepEqual(body, {...MESSAGE, to: [MESSAGE.to]});
  assert.match(headers["idempotency-key"], /^[0-9a-f-]{36}$/);
  assert.notEqual(second.headers["idempotency-key"], headers["idempotency-key"]);
});

test("refusals that a second attempt can't fix are not tried again", async t => {
  const h = await setUp(t);
  for (const [answer, code] of [
    [refusal(401, "missing_api_key"), "mail/key-refused"],
    [refusal(401, "validation_error", "API key is invalid"), "mail/key-refused"],
    [refusal(400, "validation_error", "API key is invalid"), "mail/key-refused"],
    [refusal(403, "restricted_api_key"), "mail/key-refused"],
    [refusal(403, "suspended_api_key"), "mail/key-refused"],
    [refusal(403, "validation_error"), "mail/sender-refused"],
    [refusal(429, "daily_quota_exceeded"), "mail/daily-quota"],
    [refusal(429, "monthly_quota_exceeded"), "mail/monthly-quota"],
    [refusal(409, "concurrent_idempotent_requests"), "mail/in-progress"],
    [refusal(409, "invalid_idempotent_request"), "mail/refused"],
    [refusal(400, "validation_error"), "mail/refused"],
    [refusal(422, "missing_required_field"), "mail/refused"],
    [refusal(403, "constructor"), "mail/refused"],
    [refusal(403, ["restricted_api_key"]), "mail/refused"],
    [reply(403, "error code: 1010"), "mail/refused"],
    [reply(404, "null"), "mail/refused"],
    [reply(422, "x".repeat(100_000)), "mail/refused"],
  ]) {
    h.requests.length = 0;
    h.answers.push(answer);
    assert.deepEqual([await h.outcome(), h.requests.length], [code, 1], code);
  }
});

test("a failure that may pass is tried once more, with the same key and the same bytes", async t => {
  const h = await setUp(t, {attemptTimeoutMs: 150});
  const failures = [
    [refusal(500, "application_error"), "mail/provider-error"],
    [reply(503, "<html>"), "mail/provider-error"],
    [refusal(429, "rate_limit_exceeded"), "mail/rate-limited"],
    [reply(429, "not JSON"), "mail/rate-limited"],
    [req => req.socket.destroy(), "mail/connection"],
    [() => {}, "mail/timeout"],
  ];
  for (const [answer, code] of failures) {
    for (const [answers, expected] of [[[answer], "accepted"], [[answer, answer], code]]) {
      h.requests.length = 0;
      h.answers.push(...answers);
      assert.deepEqual([await h.outcome(), h.requests.length], [expected, 2], code);
      const [first, second] = h.requests;
      assert.equal(second.headers["idempotency-key"], first.headers["idempotency-key"]);
      assert.equal(second.raw, first.raw);
    }
  }
  // The second attempt's own answer is the one reported.
  h.answers.push(() => {}, refusal(409, "concurrent_idempotent_requests"));
  assert.equal(await h.outcome(), "mail/in-progress");
});

test("the second attempt waits first", async t => {
  const h = await setUp(t, {retryWaitMs: 200});
  h.answers.push(refusal(429, "rate_limit_exceeded"));
  assert.equal(await h.outcome(), "accepted");
  assert.ok(h.requests[1].at - h.requests[0].at >= 190);
});

test("an accepted email counts as sent even when the reply can't be read", async t => {
  const h = await setUp(t);
  for (const answer of [reply(200, "not JSON"), reply(200, ""), (_req, res) => { res.writeHead(200); res.write("{"); }]) {
    h.requests.length = 0;
    h.answers.push(answer);
    assert.deepEqual([await h.outcome(), h.requests.length], ["accepted", 1]);
  }
});

test("a reply that is cut off or stalls after its status still gives that status's code", async t => {
  const h = await setUp(t, {attemptTimeoutMs: 150});
  const partial = then => (req, res) => {
    res.writeHead(403, {"Content-Type": "application/json", "Content-Length": "500"});
    res.write("{\"name\":", () => then(req));
  };
  for (const then of [() => {}, req => req.socket.destroy()]) {
    h.requests.length = 0;
    h.answers.push(partial(then));
    assert.deepEqual([await h.outcome(), h.requests.length], ["mail/refused", 1]);
  }
});

test("a redirect is not followed", async t => {
  const elsewhere = await resendServer(t);
  const h = await setUp(t);
  for (const status of [301, 303, 307, 308]) {
    h.answers.push(reply(status, "", {Location: elsewhere.url}));
    assert.equal(await h.outcome(), "mail/refused");
  }
  assert.equal(elsewhere.requests.length, 0);
});

test("nothing is tried once the caller's time is up", async t => {
  const h = await setUp(t, {retryWaitMs: 60_000});
  // While waiting for an answer.
  h.answers.push(() => {});
  assert.deepEqual([await h.outcome({signal: AbortSignal.timeout(100)}), h.requests.length], ["mail/timeout", 1]);
  // While waiting to try again.
  h.answers.push(refusal(500, "application_error"));
  assert.deepEqual([await h.outcome({signal: AbortSignal.timeout(300)}), h.requests.length], ["mail/provider-error", 2]);
  // Before it started.
  assert.deepEqual([await h.outcome({signal: AbortSignal.abort()}), h.requests.length], ["mail/timeout", 2]);
});

test("without a usable key there is no transport, and the key isn't repeated", () => {
  for (const apiKey of [undefined, null, 5, "", "  ", "re_a b", "re_a\nre_b", "re_a\0", "re_\u201ca\u201d", "a".repeat(257)]) {
    const calls = [];
    assert.equal(createResendTransport({apiKey, onInvalidKey: (...args) => calls.push(args)}), null);
    assert.deepEqual(calls, [[]]);
  }
  assert.equal(createResendTransport(), null);
  assert.equal(typeof createResendTransport({apiKey: KEY + "\n"}), "function");
});

test("a failure says that the email certainly wasn't sent only when every attempt was refused, and not because of the address", async t => {
  const server = await resendServer(t);
  const send = createResendTransport({apiKey: KEY, url: server.url, retryWaitMs: 1, attemptTimeoutMs: 200});
  const busy = refusal(429, "rate_limit_exceeded");
  const down = refusal(500, "internal_server_error");
  for (const [answers, code, refused] of [[[refusal(422, "validation_error")], "mail/refused", false],
    [[refusal(408, "timeout")], "mail/refused", false], [[busy, refusal(422, "validation_error")], "mail/refused", false],
    [[refusal(401, "missing_api_key")], "mail/key-refused", true], [[busy, busy], "mail/rate-limited", true],
    [[down, busy], "mail/rate-limited", false], [[() => {}, busy], "mail/rate-limited", false], [[busy, down], "mail/provider-error", false],
    [[refusal(409, "concurrent_idempotent_requests")], "mail/in-progress", false]]) {
    server.answers.push(...answers);
    await assert.rejects(send(MESSAGE), {code, refused});
  }
});

// Last, because it empties the list that fails this file.
test("tests can't reach Resend or any other machine", async () => {
  assert.deepEqual([refused, unhandled], [[], []]);
  await assert.rejects(createResendTransport({apiKey: KEY, retryWaitMs: 1})(MESSAGE), {code: "mail/connection"});
  assert.deepEqual(refused, ["api.resend.com", "api.resend.com"]);
  for (const connect of [() => net.connect(80, "192.0.2.1"), () => net.connect({host: "192.0.2.1", port: 80}),
    () => https.get("https://192.0.2.1/x")]) {
    const message = await new Promise(resolve => connect().on("error", error => resolve(error.message)));
    assert.equal(message, "Tests may only connect to this machine");
  }
  assert.equal(refused.length, 5);
  refused.length = 0;
});

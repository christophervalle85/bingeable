"use strict";

// The direct call that sets a password or an address, against a pretend
// Firebase on this machine and against the Auth emulator.

require("./loopback-only.cjs");
const assert = require("node:assert/strict");
const {randomUUID} = require("node:crypto");
const {createServer} = require("node:http");
const test = require("node:test");
const {deleteApp, initializeApp} = require("firebase-admin/app");
const {getAuth} = require("firebase-admin/auth");
const {createAccountWriter, WRITE_TIMEOUT_MS} = require("../account-writer");
const {errorCode} = require("../account-request");

const authHost = process.env.FIREBASE_AUTH_EMULATOR_HOST;
const skip = /^127\.0\.0\.1:\d+$/.test(authHost ?? "") ? false : "Start the loopback Auth emulator";

/** A server that hands each request to `answer(res)`, and a writer that uses it. */
async function setUp(t, answer, options = {}) {
  const requests = [];
  const server = createServer((req, res) => {
    let raw = "";
    const request = {method: req.method, url: req.url, headers: req.headers, closed: false};
    res.on("close", () => { request.closed = !res.writableFinished; });
    req.on("data", chunk => { raw += chunk; }).on("end", () => {
      requests.push(Object.assign(request, {body: JSON.parse(raw)}));
      answer(res);
    });
  });
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
  t.after(() => new Promise(resolve => {
    server.close(resolve);
    server.closeAllConnections();
  }));
  const tokens = [];
  const clock = {now: 0};
  const credential = () => ({getAccessToken: async () => {
    tokens.push(`token-${tokens.length + 1}`);
    return {access_token: tokens.at(-1), expires_in: 3600};
  }});
  const update = createAccountWriter({projectID: "demo-project", credential, api: `http://127.0.0.1:${server.address().port}`,
    now: () => clock.now, ...options});
  return {update, requests, tokens, clock};
}
const reply = (status, body) => res => {
  res.writeHead(status, {"Content-Type": "application/json"});
  res.end(typeof body === "string" ? body : JSON.stringify(body));
};
const refusal = message => reply(400, {error: {code: 400, message, errors: [{message: "about someone@example.test"}]}});

test("a write is one POST with the server's own credential and nothing but the given fields", async t => {
  const h = await setUp(t, reply(200, {localId: "known"}));
  await h.update("known", {email: "a@example.test", emailVerified: true, password: "a new password"});
  const [{method, url, headers, body}] = h.requests;
  assert.deepEqual([method, url, headers.authorization, headers["x-goog-user-project"]],
    ["POST", "/v1/projects/demo-project/accounts:update", "Bearer token-1", "demo-project"]);
  assert.deepEqual(body, {localId: "known", email: "a@example.test", emailVerified: true, password: "a new password"});
  assert.equal(h.requests.length, 1);
});

test("a token is used again until five minutes before it ends", async t => {
  const h = await setUp(t, reply(200, {}));
  for (const at of [0, 55 * 60_000 - 1, 55 * 60_000]) {
    h.clock.now = at;
    await h.update("known", {emailVerified: true});
  }
  assert.deepEqual(h.requests.map(({headers}) => headers.authorization), ["Bearer token-1", "Bearer token-1", "Bearer token-2"]);
});

test("a write without an answer is stopped at its time limit, closed and never sent again", async t => {
  const h = await setUp(t, () => {});
  const startedAt = performance.now();
  await assert.rejects(h.update("known", {email: "a@example.test"}, {timeoutMs: 100}), {code: "ETIMEDOUT", refused: false});
  assert.ok(performance.now() - startedAt < 1500);
  await new Promise(resolve => setTimeout(resolve, 600));
  assert.deepEqual([h.requests.length, h.requests[0].closed], [1, true]);
  assert.equal(WRITE_TIMEOUT_MS, 8000);
});

test("a lost connection, a server error and a redirect leave the outcome open and aren't tried again", async t => {
  const cases = [[res => res.socket.destroy(), "app/network-error"], [reply(500, {}), "auth/internal-error"],
    [reply(503, {error: {message: "UNAVAILABLE"}}), "auth/internal-error"], [reply(408, {}), "auth/internal-error"],
    [res => { res.writeHead(307, {Location: "/elsewhere"}); res.end(); }, "auth/internal-error"]];
  for (const [answer, code] of cases) {
    const h = await setUp(t, answer);
    await assert.rejects(h.update("known", {email: "a@example.test"}), {code, refused: false});
    await new Promise(resolve => setTimeout(resolve, 100));
    assert.equal(h.requests.length, 1);
  }
});

test("a refusal has the Admin SDK's code, says that nothing changed and repeats nothing from the reply", async t => {
  const cases = {
    EMAIL_EXISTS: "auth/email-already-exists", USER_NOT_FOUND: "auth/user-not-found", INVALID_EMAIL: "auth/invalid-email",
    "WEAK_PASSWORD : Password should be at least 6 characters": "auth/invalid-password",
    "PASSWORD_DOES_NOT_MEET_REQUIREMENTS : Missing something": "auth/password-does-not-meet-requirements",
    "SOMETHING_NEW about someone@example.test": "auth/internal-error",
  };
  for (const [message, code] of Object.entries(cases)) {
    const h = await setUp(t, refusal(message));
    await assert.rejects(h.update("known", {email: "a@example.test"}), error => {
      assert.deepEqual([error.code, error.refused, errorCode(error)], [code, true, code]);
      assert.doesNotMatch(JSON.stringify([error.message, error.stack, {...error}]), /someone|a@example/);
      return true;
    });
  }
  for (const body of ["not JSON", "null", "x".repeat(20_000)]) {
    const h = await setUp(t, reply(403, body));
    await assert.rejects(h.update("known", {email: "a@example.test"}), {code: "auth/internal-error", refused: true});
  }
});

test("without a credential or a project, or with another field, nothing is sent", async t => {
  const broken = [
    [{credential: () => { throw new Error("no"); }}, {emailVerified: true}, "app/invalid-credential"],
    [{credential: () => ({getAccessToken: () => new Promise(() => {})})}, {emailVerified: true}, "app/invalid-credential"],
    [{projectID: null}, {emailVerified: true}, "app/invalid-argument"],
    [{}, {disabled: true}, "app/invalid-argument"],
  ];
  for (const [options, properties, code] of broken) {
    const h = await setUp(t, reply(200, {}), options);
    await assert.rejects(h.update("known", properties, {timeoutMs: 50}), {code, refused: true});
    assert.equal(h.requests.length, 0);
  }
});

test("the Auth emulator accepts the same writes and refuses an address that is taken", {skip}, async t => {
  const projectId = process.env.GCLOUD_PROJECT || "demo-bingeable";
  const app = initializeApp({projectId}, randomUUID());
  t.after(() => deleteApp(app));
  const auth = getAuth(app);
  const update = createAccountWriter({projectID: projectId, emulatorHost: authHost});
  const [first, second] = [`writer-${randomUUID()}@example.test`, `writer-${randomUUID()}@example.test`];
  const {uid} = await auth.createUser({email: first, password: randomUUID()});
  await auth.createUser({email: second, password: randomUUID()});
  await update(uid, {email: first, emailVerified: true, password: randomUUID()});
  assert.equal((await auth.getUser(uid)).emailVerified, true);
  await assert.rejects(update(uid, {email: second, emailVerified: true}), {code: "auth/email-already-exists", refused: true});
  await assert.rejects(update(uid, {password: "short"}), {code: "auth/invalid-password", refused: true});
  await assert.rejects(update("nobody" + randomUUID(), {emailVerified: true}), {code: "auth/user-not-found", refused: true});
  const other = `writer-${randomUUID()}@example.test`;
  await update(uid, {email: other, emailVerified: true});
  const account = await auth.getUser(uid);
  assert.deepEqual([account.email, account.emailVerified], [other, true]);
});

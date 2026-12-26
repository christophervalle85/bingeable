"use strict";

// Each function is started as when deployed (early-checks-server.cjs) and gets
// requests over a plain socket, so a test can hold back a body: an answer to the
// headers alone can't have waited for it.

const assert = require("node:assert/strict");
const {fork} = require("node:child_process");
const {channel} = require("node:diagnostics_channel");
const {once} = require("node:events");
const net = require("node:net");
const path = require("node:path");
const {describe, test} = require("node:test");
const {gzipSync} = require("node:zlib");
const {MAX_BODY_BYTES: ACCOUNT} = require("../account-request");
const {createEarlyChecks, refusalStatus, REQUEST_START} = require("../early-request-checks");
const {MAX_BODY_BYTES: SEARCH} = require("../search-catalog");
const {MAX_BODY_BYTES: ALERTS} = require("../season-alerts-endpoint");
const {limits: {MAX_BODY_BYTES: DETAIL}} = require("../show-detail");

const ANSWER_WITHIN_MS = 10_000;
// What each function answers here to a small request, and to one that turns out
// too large after it was read. No one is signed in and password reset is off.
const PUBLIC = {
  searchCatalog: {limit: SEARCH, body: {query: "dark"}, answer: 401, tooLarge: 413},
  showDetail: {limit: DETAIL, body: {kind: "detail", showID: 1, region: "US"}, answer: 401, tooLarge: 413},
  deleteAccount: {limit: ACCOUNT, body: {confirm: "delete-account"}, answer: 401, tooLarge: 400},
  requestPasswordReset: {limit: ACCOUNT, body: {email: "a@example.test"}, answer: 503, tooLarge: 400},
  verifyPasswordResetCode: {limit: ACCOUNT, body: {challengeId: "a", code: "12345678"}, answer: 503, tooLarge: 400},
  completePasswordReset: {limit: ACCOUNT, body: {challengeId: "a", ticket: "b", newPassword: "c"}, answer: 503, tooLarge: 400},
  seasonAlerts: {limit: ALERTS, body: {action: "remove", deviceKey: "A".repeat(43)}, answer: 200, tooLarge: 413},
};
const EVENTS = ["syncCatalogScheduled", "catalogBudgetShutoff", "sendPasswordResetCode", "runSeasonAlerts"];

async function start(t, target) {
  const env = {...process.env, FUNCTION_TARGET: target, K_SERVICE: target.toLowerCase(), GCLOUD_PROJECT: "demo-bingeable",
    CALLER_CHECK_MODE: "enforce", APP_CHECK_APP_ID: "1:000000000000:ios:0000000000000000", TMDB_API_KEY: "test-key",
    BUDGET_ID: "budget", BILLING_ACCOUNT_ID: "billing"};
  for (const name of ["FIREBASE_AUTH_EMULATOR_HOST", "FIRESTORE_EMULATOR_HOST", "FUNCTIONS_EMULATOR"]) delete env[name];
  const child = fork(path.join(__dirname, "early-checks-server.cjs"), {env, execArgv: []});
  t.after(() => child.kill());
  const [started] = await once(child, "message");
  return {...started, happened: async () => {
    child.send("events");
    return (await once(child, "message"))[0];
  }};
}

// A connection that sends text or bytes as given and reads answers one by one.
function connect(t, port) {
  const socket = net.connect(port, "127.0.0.1");
  t.after(() => socket.destroy());
  let received = "";
  socket.setEncoding("latin1");
  socket.on("data", text => { received += text; });
  socket.on("error", () => {});
  const answer = async () => {
    const until = Date.now() + ANSWER_WITHIN_MS;
    while (Date.now() < until) {
      // Said before the answer when the caller asked first.
      received = received.replace(/^HTTP\/1\.1 100 Continue\r\n\r\n/, "");
      const start = received.indexOf("\r\n\r\n") + 4;
      const [, status] = /^HTTP\/1\.1 (\d{3})/.exec(received) ?? [];
      const [, length] = /^content-length: (\d+)$/im.exec(received.slice(0, start).replaceAll("\r", "")) ?? [];
      const end = start + Number(length);
      if (start > 3 && received.length >= end) {
        const body = received.slice(start, end);
        received = received.slice(end);
        return {status: Number(status), body};
      }
      await new Promise(resolve => setTimeout(resolve, 5));
    }
    throw new Error("No answer to the request. Received: " + JSON.stringify(received));
  };
  return {write: data => socket.write(data), answer, hangUp: () => socket.resetAndDestroy()};
}

const head = fields => ["POST / HTTP/1.1", "Host: localhost",
  ...Object.entries({"Content-Type": "application/json", ...fields}).map(([name, value]) => `${name}: ${value}`), "", ""].join("\r\n");
const sized = body => head({"Content-Length": Buffer.byteLength(body)}) + body;
const chunked = body => head({"Transfer-Encoding": "chunked"}) + `${Buffer.byteLength(body).toString(16)}\r\n${body}\r\n0\r\n\r\n`;
const padded = (body, bytes) => JSON.stringify(body).padEnd(bytes);

// Each test has its own process, so a few can run side by side.
describe("a deployed function", {concurrency: 4}, () => {
  for (const [name, {limit, body, answer, tooLarge}] of Object.entries(PUBLIC)) {
    test(`${name} refuses a compressed body before it is read`, async t => {
      const server = await start(t, name);
      const connection = connect(t, server.port);
      const bytes = gzipSync(JSON.stringify(body));
      connection.write(head({"Content-Encoding": "gzip", "Content-Length": bytes.length}));
      assert.deepEqual(await connection.answer(), {status: 415, body: ""});
      connection.write(bytes);
      // The same connection still works.
      connection.write(sized(JSON.stringify(body)));
      assert.equal((await connection.answer()).status, answer);
      const {events, logs} = await server.happened();
      assert.deepEqual(events, ["parsed", "called"]);
      assert.deepEqual(logs.filter(({message}) => message.startsWith("Request refused")),
        [{level: "info", message: "Request refused before its body was read", fields: {outcome: "encoded", count: 1}}]);
    });

    test(`${name} refuses a body one byte too large before it is read`, async t => {
      const server = await start(t, name);
      const connection = connect(t, server.port);
      connection.write(head({"Content-Length": limit + 1}));
      assert.deepEqual(await connection.answer(), {status: 413, body: ""});
      const {events, reads} = await server.happened();
      assert.deepEqual([events, reads], [[], []]);
      connection.write(padded(body, limit + 1));
      connection.write(sized(JSON.stringify(body)));
      assert.equal((await connection.answer()).status, answer);
      assert.deepEqual((await server.happened()).events, ["parsed", "called"]);
    });

    test(`${name} still answers a normal request, up to the largest size and without a declared one`, async t => {
      const server = await start(t, name);
      const connection = connect(t, server.port);
      for (const request of [sized(JSON.stringify(body)), sized(padded(body, limit)), chunked(JSON.stringify(body))]) {
        connection.write(request);
        assert.equal((await connection.answer()).status, answer);
      }
      connection.write(chunked(padded(body, limit + 1)));
      assert.equal((await connection.answer()).status, tooLarge);
      const {events, logs} = await server.happened();
      assert.deepEqual(events, Array(4).fill(["parsed", "called"]).flat());
      assert.deepEqual(logs.filter(({message}) => /^Request refused|^Early request checks/.test(message)), []);
    });
  }

  for (const name of EVENTS) {
    test(`${name} gets a compressed or large body as before`, async t => {
      const server = await start(t, name);
      assert.equal(server.listening, false);
      const event = {message: {data: "x".repeat(ACCOUNT)}};
      const connection = connect(t, server.port);
      connection.write(sized(JSON.stringify(event)));
      assert.deepEqual(await connection.answer(), {status: 200, body: JSON.stringify(event)});
      const small = gzipSync('{"a":1}');
      connection.write(head({"Content-Encoding": "gzip", "Content-Length": small.length, "Content-Type": "application/cloudevents+json"}));
      connection.write(small);
      assert.deepEqual(await connection.answer(), {status: 200, body: '{"a":1}'});
      connection.write(head({"Content-Length": 3, "Content-Type": "application/protobuf"}) + "abc");
      assert.deepEqual(await connection.answer(), {status: 200, body: "abc"});
    });
  }

  test("every function is covered here, so a new public one can't be left out", async t => {
    const {triggers} = await start(t, "searchCatalog");
    const named = kind => Object.keys(triggers).filter(name => triggers[name] === kind).sort();
    assert.deepEqual([named("https"), named("event")], [Object.keys(PUBLIC).sort(), [...EVENTS].sort()]);
  });

  test("a burst of refusals is one log line, and other requests on the connection are answered in order", async t => {
    const server = await start(t, "searchCatalog");
    const connection = connect(t, server.port);
    const refused = head({"Content-Encoding": "gzip", "Content-Length": 3}) + "abc";
    connection.write(refused + sized('{"query":"dark"}') + refused + refused);
    const statuses = [];
    for (let i = 0; i < 4; i += 1) statuses.push((await connection.answer()).status);
    assert.deepEqual(statuses, [415, 401, 415, 415]);
    const {logs} = await server.happened();
    assert.equal(logs.filter(({message}) => message.startsWith("Request refused")).length, 1);
  });

  test("a caller that asks first or hangs up halfway is refused like any other", async t => {
    const server = await start(t, "searchCatalog");
    const asking = connect(t, server.port);
    asking.write(head({"Content-Encoding": "gzip", "Content-Length": 3, Expect: "100-continue"}));
    assert.equal((await asking.answer()).status, 415);
    const leaving = connect(t, server.port);
    leaving.write(head({"Content-Length": SEARCH + 1}) + "part");
    assert.equal((await leaving.answer()).status, 413);
    leaving.hangUp();
    const next = connect(t, server.port);
    next.write(sized('{"query":"dark"}'));
    assert.equal((await next.answer()).status, 401);
    assert.deepEqual((await server.happened()).events, ["parsed", "called"]);
  });
});

test("only an encoding other than identity or a declared length over the limit is refused", () => {
  for (const encoding of ["gzip", "GZIP", "deflate", "br", "zstd", "identity, gzip", "gzip, identity", "unknown"]) {
    assert.equal(refusalStatus({"content-encoding": encoding, "content-length": "5"}, 10), 415, encoding);
  }
  for (const encoding of [undefined, "", "identity", "Identity"]) {
    assert.equal(refusalStatus({"content-encoding": encoding, "content-length": "10"}, 10), null, encoding);
  }
  assert.equal(refusalStatus({"content-length": "11"}, 10), 413);
  assert.equal(refusalStatus({"transfer-encoding": "chunked"}, 10), null);
  assert.equal(refusalStatus({}, 10), null);
});

test("a request that wasn't checked is served, and reported once when deployed", async () => {
  for (const [deployed, expected] of [[true, 1], [false, 0]]) {
    const errors = [];
    const early = createEarlyChecks({target: "one", deployed, log: {error: (...entry) => errors.push(entry)}});
    const handler = early("one", 10, () => "served");
    // Nothing usable in the announcement must not throw. Node would do that a moment later.
    channel(REQUEST_START).publish({});
    await new Promise(setImmediate);
    assert.deepEqual([handler({}, {}), handler({}, {})], ["served", "served"]);
    assert.deepEqual(errors, Array(expected).fill(["Early request checks did not run", {function: "one"}]));
  }
});

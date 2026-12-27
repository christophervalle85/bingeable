"use strict";

// Each function is started as when deployed (early-checks-server.cjs) and gets
// requests over a plain socket, so a test can hold back a body: an answer to the
// headers alone can't have waited for it, and one to part of a body can't have
// waited for the rest.

const assert = require("node:assert/strict");
const {fork} = require("node:child_process");
const {channel} = require("node:diagnostics_channel");
const {once} = require("node:events");
const http = require("node:http");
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
// What each function answers here to a request it accepts the size of. No one is
// signed in, and password reset and email confirmation are off.
const PUBLIC = {
  searchCatalog: {limit: SEARCH, body: {query: "dark"}, answer: 401},
  showDetail: {limit: DETAIL, body: {kind: "detail", showID: 1, region: "US"}, answer: 401},
  deleteAccount: {limit: ACCOUNT, body: {confirm: "delete-account"}, answer: 401},
  requestPasswordReset: {limit: ACCOUNT, body: {email: "a@example.test"}, answer: 503},
  verifyPasswordResetCode: {limit: ACCOUNT, body: {challengeId: "a", code: "12345678"}, answer: 503},
  completePasswordReset: {limit: ACCOUNT, body: {challengeId: "a", ticket: "b", newPassword: "c"}, answer: 503},
  sendEmailConfirmation: {limit: ACCOUNT, body: {purpose: "confirm"}, answer: 503},
  confirmEmail: {limit: ACCOUNT, body: {challengeId: "a".repeat(43), code: "12345678"}, answer: 503},
  endEmailChanges: {limit: ACCOUNT, body: {}, answer: 401},
  seasonAlerts: {limit: ALERTS, body: {action: "remove", deviceKey: "A".repeat(43)}, answer: 200},
};
const REFUSED = "Request refused because of its body";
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
  return {write: data => socket.write(data), answer, end: () => socket.end(), received: () => received, hangUp: () => socket.resetAndDestroy()};
}

// Long enough for what was written to arrive on its own.
const pause = () => new Promise(resolve => setTimeout(resolve, 20));

const head = fields => ["POST / HTTP/1.1", "Host: localhost",
  ...Object.entries({"Content-Type": "application/json", ...fields}).map(([name, value]) => `${name}: ${value}`), "", ""].join("\r\n");
const sized = body => head({"Content-Length": Buffer.byteLength(body)}) + body;
// A body of which only the pieces' lengths are known, and the end when it comes.
const undeclared = head({"Transfer-Encoding": "chunked"});
const END = "0\r\n\r\n";
const piece = text => `${Buffer.byteLength(text).toString(16)}\r\n${text}\r\n`;
const pieces = (body, count) => Array.from({length: count}, (_, i) =>
  piece(body.slice(Math.floor(i * body.length / count), Math.floor((i + 1) * body.length / count))));
const padded = (body, bytes) => JSON.stringify(body).padEnd(bytes);

// Each test has its own process, so a few can run side by side.
describe("a deployed function", {concurrency: 4}, () => {
  for (const [name, {limit, body, answer}] of Object.entries(PUBLIC)) {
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
      assert.deepEqual(logs.filter(({message}) => message === REFUSED),
        [{level: "info", message: REFUSED, fields: {outcome: "encoded", count: 1}}]);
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

    test(`${name} refuses a body without a declared length once it passes the limit`, async t => {
      const server = await start(t, name);
      const connection = connect(t, server.port);
      connection.write(undeclared);
      for (const part of pieces(padded(body, limit), 4)) {
        connection.write(part);
        await pause();
      }
      assert.equal(connection.received(), "");
      connection.write(piece(" "));
      // The end is held back until the answer is in.
      assert.deepEqual(await connection.answer(), {status: 413, body: ""});
      connection.write(piece("more") + END);
      // The same connection still works, and gave one answer to the first request.
      connection.write(sized(JSON.stringify(body)));
      assert.equal((await connection.answer()).status, answer);
      assert.equal(connection.received(), "");
      const {events, logs} = await server.happened();
      assert.deepEqual(events, ["parsed", "called"]);
      assert.deepEqual(logs.filter(({message}) => message === REFUSED),
        [{level: "info", message: REFUSED, fields: {outcome: "too_large", count: 1}}]);
    });

    test(`${name} is unharmed by a caller that hangs up partway through a body without a declared length`, async t => {
      const server = await start(t, name);
      const before = connect(t, server.port);
      // The answer to the first request shows that the second has arrived too.
      before.write(sized(JSON.stringify(body)) + undeclared + piece("{"));
      assert.equal((await before.answer()).status, answer);
      before.hangUp();
      const after = connect(t, server.port);
      after.write(undeclared + piece(" ".repeat(limit + 1)));
      assert.equal((await after.answer()).status, 413);
      after.write(piece("more"));
      after.hangUp();
      await pause();
      const next = connect(t, server.port);
      next.write(sized(JSON.stringify(body)));
      assert.equal((await next.answer()).status, answer);
      const {events, logs} = await server.happened();
      // Only the one still being read when its caller left has failed.
      assert.deepEqual(events, ["parsed", "called", "failed", "parsed", "called"]);
      assert.equal(logs.filter(({message}) => message === REFUSED).length, 1);
    });

    test(`${name} still answers a normal request, up to the largest size and without a declared one`, async t => {
      const server = await start(t, name);
      const connection = connect(t, server.port);
      for (const request of [sized(JSON.stringify(body)), sized(padded(body, limit)), undeclared + piece(JSON.stringify(body)) + END]) {
        connection.write(request);
        assert.equal((await connection.answer()).status, answer);
      }
      connection.write(undeclared);
      for (const part of pieces(padded(body, limit), 5)) {
        connection.write(part);
        await pause();
      }
      connection.write(END);
      assert.equal((await connection.answer()).status, answer);
      const {events, logs} = await server.happened();
      assert.deepEqual(events, Array(4).fill(["parsed", "called"]).flat());
      assert.deepEqual(logs.filter(({message}) => message === REFUSED || message.startsWith("Early request checks")), []);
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
      connection.write(undeclared);
      for (const part of pieces(JSON.stringify(event), 3)) {
        connection.write(part);
        await pause();
      }
      connection.write(END);
      assert.deepEqual(await connection.answer(), {status: 200, body: JSON.stringify(event)});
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
    assert.equal(logs.filter(({message}) => message === REFUSED).length, 1);
  });

  test("pieces of a body without a declared length reach the function whole and in order", async t => {
    const server = await start(t, "seasonAlerts");
    // Letters of two and three bytes, cut anywhere, and pieces from one byte up.
    const text = JSON.stringify({action: "remove", deviceKey: "A".repeat(43), note: "é€".repeat(3000)});
    const bytes = Buffer.from(text);
    const connection = connect(t, server.port);
    connection.write(undeclared);
    for (let at = 0, size = 1; at < bytes.length; at += size, size = Math.min(size * 3, 4000)) {
      const part = bytes.subarray(at, at + size);
      connection.write(Buffer.concat([Buffer.from(`${part.length.toString(16)}\r\n`), part, Buffer.from("\r\n")]));
      await pause();
    }
    connection.write(END);
    await connection.answer();
    assert.equal((await server.happened()).bodies[0], text);
  });

  test("a body nobody reads is neither counted nor started", async t => {
    const server = await start(t, "searchCatalog");
    const connection = connect(t, server.port);
    // Without a type no parser takes it, so the function answers with none.
    connection.write("POST / HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n" + piece(" ".repeat(SEARCH + 1)) + END);
    assert.equal((await connection.answer()).status, 401);
    assert.deepEqual((await server.happened()).events, ["called"]);
  });

  test("unusual requests are refused or served like any other, and the next caller is answered", async t => {
    const server = await start(t, "searchCatalog");
    const large = piece(" ".repeat(SEARCH + 1));
    const next = async () => {
      const connection = connect(t, server.port);
      connection.write(sized('{"query":"dark"}'));
      assert.equal((await connection.answer()).status, 401);
      return (await server.happened()).events;
    };
    // What may follow a refusal: a piece that isn't one, fields after the end, or the caller's side closing.
    for (const finish of [c => c.write("not a size\r\n"), c => c.write("0\r\nNote: a\r\n\r\n"), c => c.end()]) {
      const connection = connect(t, server.port);
      connection.write(undeclared + large);
      assert.deepEqual(await connection.answer(), {status: 413, body: ""});
      finish(connection);
      assert.deepEqual(await next(), ["parsed", "called"]);
    }
    const upgrading = connect(t, server.port);
    upgrading.write(head({"Transfer-Encoding": "chunked", Connection: "Upgrade", Upgrade: "websocket"}) + large + END);
    assert.deepEqual(await upgrading.answer(), {status: 413, body: ""});
    assert.deepEqual(await next(), ["parsed", "called"]);
    // Two lengths at once: Node turns it down itself.
    const both = connect(t, server.port);
    both.write(head({"Content-Length": 2, "Transfer-Encoding": "chunked"}) + piece("{}") + END);
    for (let i = 0; i < 100 && !both.received(); i += 1) await pause();
    assert.match(both.received(), /^HTTP\/1\.1 400 /);
    assert.deepEqual(await next(), ["parsed", "called"]);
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

test("counting leaves a slow reader its whole body, and a refused one hears nothing more", async t => {
  const log = {info() {}, error() {}};
  createEarlyChecks({target: "one", deployed: true, log})("one", 2048, () => {});
  let onRequest;
  // A small buffer, so a body that isn't being discarded would get stuck.
  const server = http.createServer({highWaterMark: 1024}, (req, res) => onRequest(req, res)).listen(0, "127.0.0.1");
  t.after(() => server.close());
  await once(server, "listening");
  const {port} = server.address();
  const heard = [];
  let kept = 0;
  let request;
  const read = (req, res) => {
    const parts = [];
    request = req;
    req.on("data", part => { parts.push(part); kept += part.length; });
    req.on("close", () => {});
    for (const name of ["end", "aborted", "error"]) req.on(name, () => heard.push(name));
    req.on("end", () => res.end(Buffer.concat(parts)));
  };

  // The reader starts after the body has arrived.
  onRequest = (req, res) => setTimeout(read, 50, req, res);
  const connection = connect(t, port);
  const body = "0123456789abcdef".repeat(2048 / 16);
  connection.write(undeclared + pieces(body, 3).join("") + END);
  assert.deepEqual(await connection.answer(), {status: 200, body});
  assert.deepEqual(heard.splice(0), ["end"]);

  // The rest of a refused body is discarded, however it compares to the buffer.
  onRequest = read;
  kept = 0;
  connection.write(undeclared + pieces(body + " ", 3).join(""));
  assert.deepEqual(await connection.answer(), {status: 413, body: ""});
  for (let i = 0; i < 8; i += 1) {
    connection.write(piece(body));
    await pause();
  }
  assert.equal(kept, body.length + 1);
  // Nothing is left that would hold on to what was read.
  assert.equal(request.listenerCount("close"), 0);
  connection.write(END + sized("next"));
  assert.deepEqual(await connection.answer(), {status: 200, body: "next"});
  assert.deepEqual(heard.splice(0), ["end"]);

  // The caller leaves while the refusal waits behind an earlier answer.
  let first;
  onRequest = (req, res) => { first ??= res; if (first !== res) read(req, res); };
  const leaving = connect(t, port);
  kept = 0;
  leaving.write(sized("first") + undeclared + piece(body + " "));
  for (let i = 0; i < 100 && !kept; i += 1) await pause();
  assert.equal(kept, body.length + 1);
  leaving.hangUp();
  await once(first, "close");
  await pause();
  assert.deepEqual(heard, []);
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

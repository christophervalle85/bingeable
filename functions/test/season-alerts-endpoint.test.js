"use strict";

// The endpoint's own checks, over stores that only record what they are asked.

const assert = require("node:assert/strict");
const test = require("node:test");
const {createResetGate} = require("../password-reset-gate");
const {createSeasonAlertsEndpoint, COMMIT_BY_MS} = require("../season-alerts-endpoint");
const {bearer, captureLogs, failure, fakeAuth, keyOf, request, response, NEW_YORK} = require("./season-alerts-phones-fixture.cjs");

const KEY = keyOf("one");
const SET = Object.freeze({action: "set", deviceKey: KEY, registration: "fcm:token-1", registrationKind: "token",
  timeZone: NEW_YORK, shows: [[7, 1000], [8, 900]]});
const REMOVE = Object.freeze({action: "remove", deviceKey: KEY});
const NOW = Date.UTC(2027, 2, 10);

function harness({outcome = {outcome: "on", isNew: true, unseen: [7, 8]}, set, remove, follow,
  lookups = Infinity, ...options} = {}) {
  const calls = [];
  const auth = fakeAuth();
  auth.add("ana");
  auth.add("guest", {guest: true});
  const {logs, log} = captureLogs();
  const time = {now: NOW, clock: 0};
  const via = createSeasonAlertsEndpoint({
    devices: {
      set: async args => { calls.push(["set", args]); return set ? set(args) : outcome; },
      remove: async args => { calls.push(["remove", args]); if (remove) await remove(); },
      countLookups: async ({count}) => count <= lookups,
      followLimits: args => ({limitsOf: args}),
      listFollowed: async ({deviceKey}) => { calls.push(["listFollowed", deviceKey]); },
    },
    shows: {follow: async (ids, args) => { calls.push(["follow", ids, args]); return follow ? follow() : {added: ids.length, refused: 0}; }},
    auth: () => auth, keyHealth: {healthy: async () => true}, isGenuineApp: async () => true, log,
    now: () => time.now, clock: () => time.clock, ...options});
  return {calls, auth, logs, time, async send(body, sent = {authorization: bearer("ana")}) {
    const res = response();
    await via(request(body, sent), res);
    return res;
  }};
}
const answer = ({code, body}) => [code, body];
const INVALID = [400, {error: "invalid"}];
const UNAUTHENTICATED = [401, {error: "unauthenticated"}];

test("a set answers on, with the owner taken from the sign-in only", async () => {
  const h = harness();
  const res = await h.send(SET);
  assert.deepEqual([answer(res), res.headers["Cache-Control"]], [[200, {status: "on"}], "no-store"]);
  const [[, saved], [, ids, {limits}], [last]] = h.calls;
  const {inTime, ...fields} = saved;
  assert.equal(inTime(), true);
  assert.deepEqual(fields, {deviceKey: KEY, replaces: undefined, registration: "fcm:token-1", registrationKind: "token",
    timeZone: NEW_YORK, shows: [[7, 1000], [8, 900]], owner: {uid: "ana", guest: false, authTime: 1_700_000_000},
    network: "198.51.100.20", now: NOW});
  assert.deepEqual([ids, limits.limitsOf, last], [[7, 8], {owner: fields.owner, now: NOW}, "listFollowed"]);
  await h.send(SET, {authorization: bearer("guest", "anonymous")});
  assert.equal(h.calls[3][1].owner.guest, true);
});

test("a wrong, missing or extra field is refused", async () => {
  const h = harness();
  const {shows: _shows, ...missing} = SET;
  const bodies = [missing, {...SET, uid: "someone"}, {...SET, action: "SET"}, {...SET, action: undefined}, null, [], "text",
    ...["short", KEY.slice(0, 42), KEY + "A", KEY.slice(0, 42) + "B", 5, null].map(deviceKey => ({...SET, deviceKey})),
    ...["short", KEY, null, undefined].map(replaces => ({...SET, replaces})),
    ...["", "with space", "a".repeat(1025), "caf\u00e9", 7].map(registration => ({...SET, registration})),
    {...SET, registrationKind: "installation"}, {...SET, timeZone: "Mars/Base"}, {...SET, timeZone: ["UTC"]},
    ...[null, {}, "7", [7], [["7", 1]], [[7]], [[7, 1, 1]], [[0, 1]], [[1.5, 1]], [[7, -1]], [[7, null]], [{0: 7, 1: 1}],
      Array.from({length: 1001}, (_, i) => [i + 1, 1])].map(shows => ({...SET, shows})),
    {...REMOVE, uid: "someone"}, {action: "remove"}, {action: "remove", deviceKey: "short"}];
  for (const [i, body] of bodies.entries()) {
    // One caller each, so the limits stay out of it.
    h.auth.add("person-" + i);
    assert.deepEqual(answer(await h.send(body, {authorization: bearer("person-" + i), network: "203.0.113." + i})), INVALID, JSON.stringify(body));
  }
  for (const rest of [{method: "GET"}, {originalUrl: "/?uid=someone"}, {headers: {"content-type": "text/plain"}}]) {
    assert.deepEqual(answer(await h.send(SET, {authorization: bearer("ana"), ...rest})), INVALID);
  }
  assert.deepEqual(h.calls, []);
});

test("an empty list, a full one and a show listed twice are fine", async () => {
  const h = harness();
  const shows = async list => {
    assert.equal((await h.send({...SET, shows: list})).code, 200);
    return h.calls.findLast(([name]) => name === "set")[1].shows;
  };
  assert.deepEqual(await shows([]), []);
  assert.equal((await shows(Array.from({length: 1000}, (_, i) => [9_000_000 + i, 1_700_000_000_000 + i]))).length, 1000);
  assert.deepEqual(await shows([[7, 5], [7, 3], [10_000_001, 5]]), [[7, 5]]);
});

test("a body over 32 KB is refused before anything else", async () => {
  const h = harness();
  assert.deepEqual(answer(await h.send({...SET, registration: "a".repeat(33_000)}, {})), [413, {error: "invalid"}]);
  assert.deepEqual(answer(await h.send(SET, {headers: {"content-length": "40000"}})), [413, {error: "invalid"}]);
});

test("without a valid sign-in the list isn't read, and the answer is the same whatever is wrong", async () => {
  const h = harness();
  h.auth.add("reset", {validAfter: 1_700_000_001});
  h.auth.add("disabled", {disabled: true});
  const unread = Object.defineProperty({...SET}, "shows", {enumerable: true, get() { throw new Error("read"); }});
  for (const authorization of [undefined, "Bearer nonsense", bearer("nobody"), bearer("reset"), bearer("disabled")]) {
    assert.deepEqual(answer(await h.send(unread, {authorization, rawBody: Buffer.alloc(9)})), UNAUTHENTICATED, authorization);
  }
  const outside = harness({acceptTokens: false});
  assert.deepEqual(answer(await outside.send(SET)), UNAUTHENTICATED);
  const script = harness({isGenuineApp: async () => false});
  assert.deepEqual(answer(await script.send(SET)), UNAUTHENTICATED);
  for (const {calls} of [h, outside, script]) assert.deepEqual(calls, []);
  // Another app's call never gets as far as Auth.
  script.auth.verifyIdToken = async () => { throw new Error("asked"); };
  assert.deepEqual([answer(await script.send(SET)), script.logs.some(({level}) => level === "error")], [UNAUTHENTICATED, false]);
});

test("only password and guest sign-ins are accepted", async () => {
  const h = harness();
  for (const provider of ["google.com", "custom", "phone", null]) {
    assert.deepEqual(answer(await h.send(SET, {authorization: bearer("ana", provider)})), [403, {error: "refused"}]);
  }
  assert.deepEqual(h.calls, []);
});

test("a sign-in that can't be checked is a fault, not a refusal", async () => {
  const h = harness();
  h.auth.verifyIdToken = async () => { throw failure("app/network-error"); };
  assert.deepEqual(answer(await h.send(SET)), [503, {error: "unavailable"}]);
  const down = harness({isGenuineApp: async () => { throw new Error("secret detail"); }});
  assert.deepEqual(answer(await down.send(SET)), [503, {error: "unavailable"}]);
  assert.deepEqual(down.logs[0], {level: "error", message: "Season alerts step failed", fields: {step: "set", code: "unknown"}});
});

test("the store's refusals get the agreed answers", async () => {
  for (const [outcome, expected, wait] of [[{outcome: "key_used"}, [409, {error: "key_used"}]], [{outcome: "refused"}, [403, {error: "refused"}]],
    [{outcome: "unavailable"}, [503, {error: "unavailable"}]], [{outcome: "busy", wait: 61_500}, [429, {error: "busy"}], "62"]]) {
    const h = harness({outcome});
    const res = await h.send(SET);
    assert.deepEqual([answer(res), res.headers["Retry-After"]], [expected, wait]);
    assert.equal(h.calls.length, 1);
  }
});

test("a set isn't saved once its time is up", async () => {
  const seen = [];
  const h = harness({set: ({inTime}) => {
    for (const clock of [COMMIT_BY_MS - 1, COMMIT_BY_MS]) {
      h.time.clock = clock;
      seen.push(inTime());
    }
    h.time.clock = 0;
    return {outcome: "unavailable"};
  }});
  assert.equal((await h.send(SET)).code, 503);
  assert.deepEqual(seen, [true, false]);
  // The app gives up after 20 seconds.
  assert.ok(COMMIT_BY_MS <= 15_000);
});

test("shows that can't be followed now don't turn a saved phone into a failure", async () => {
  const broken = harness({follow: () => { throw failure(14); }});
  assert.equal((await broken.send(SET)).code, 200);
  assert.deepEqual(broken.logs[0].fields, {step: "follow", code: 14});
  const full = harness({follow: () => ({added: 1, refused: 1})});
  assert.equal((await full.send(SET)).code, 200);
  // Not noted as followed, so the next call tries them again.
  const often = harness({lookups: 1});
  assert.equal((await often.send(SET)).code, 200);
  assert.deepEqual(often.calls.map(([name]) => name), ["set"]);
  for (const {calls} of [broken, full, often]) assert.equal(calls.some(([name]) => name === "listFollowed"), false);
});

test("calls are limited per sign-in, per key and per network", async () => {
  const h = harness();
  const codes = async (count, body, options) => {
    const all = [];
    for (let i = 0; i < count; i++) all.push(await h.send(body(i), options(i)));
    return all;
  };
  const byOwner = await codes(7, i => ({...SET, deviceKey: keyOf("owner " + i)}), () => ({authorization: bearer("ana")}));
  assert.deepEqual(byOwner.map(({code}) => code), [...Array(6).fill(200), 429]);
  assert.equal(byOwner[6].headers["Retry-After"], "60");
  for (let i = 0; i < 100; i++) h.auth.add("user-" + i);
  h.time.now += 3_600_000;
  const byKey = await codes(7, () => SET, i => ({authorization: bearer("user-" + i)}));
  assert.deepEqual(byKey.map(({code}) => code), [...Array(6).fill(200), 429]);
  h.time.now += 3_600_000;
  const byNetwork = await codes(61, i => ({...SET, deviceKey: keyOf("net " + i)}), i => ({authorization: bearer("user-" + i)}));
  assert.deepEqual([byNetwork[59].code, byNetwork[60].code], [200, 429]);
});

test("calls without a sign-in, and removals, never use up what the endpoint takes for sets", async () => {
  const h = harness();
  const many = async (count, body, options) => {
    const codes = new Set();
    for (let i = 0; i < count; i++) codes.add((await h.send(body, {...options, network: `203.0.${i >> 8}.${i & 255}`})).code);
    return [...codes];
  };
  assert.deepEqual(await many(400, SET, {}), [401]);
  assert.deepEqual(await many(400, REMOVE, {}), [200]);
  assert.equal((await h.send(SET)).code, 200);
  // Signed in, one instance takes 300 a minute. Removals still work after that.
  let codes = [];
  for (let i = 0; i < 300; i++) {
    h.auth.add("user-" + i);
    codes.push((await h.send({...SET, deviceKey: keyOf("many " + i)}, {authorization: bearer("user-" + i), network: "192.0.2." + (i % 250)})).code);
  }
  assert.deepEqual([codes.slice(0, 299).every(code => code === 200), codes[299]], [true, 503]);
  assert.equal((await h.send(REMOVE, {})).code, 200);
});

test("without a limit for the whole instance, a call's cost doesn't grow with the calls before it", () => {
  // Counts how often the times of earlier calls are looked at.
  let looks = 0;
  const now = () => ({valueOf: () => { looks++; return NOW; }});
  const cost = instanceCalls => {
    const gate = createResetGate({now, instanceCalls});
    for (let i = 0; i < 200; i++) gate.admit("network-" + i);
    looks = 0;
    assert.equal(gate.admit("another"), null);
    return looks;
  };
  assert.ok(cost(Infinity) < 20);
  assert.ok(cost(300) > 200);
});

test("a removal needs nothing but the key", async () => {
  const h = harness({acceptTokens: false, isGenuineApp: async () => { throw new Error("down"); }});
  h.auth.verifyIdToken = async () => { throw new Error("down"); };
  for (const options of [{}, {authorization: "Bearer nonsense"}, {authorization: bearer("ana")}, {headers: {"x-firebase-appcheck": "no"}}]) {
    assert.deepEqual(answer(await h.send(REMOVE, options)), [200, {status: "off"}]);
  }
  assert.deepEqual(h.calls[0], ["remove", {deviceKey: KEY, now: NOW}]);
});

test("removals are limited per network, with a short wait", async () => {
  const h = harness();
  for (let i = 0; i < 60; i++) assert.equal((await h.send(REMOVE, {})).code, 200);
  const res = await h.send(REMOVE, {});
  assert.deepEqual([answer(res), res.headers["Retry-After"]], [[429, {error: "busy"}], "60"]);
  assert.equal((await h.send(REMOVE, {network: "203.0.113.9"})).code, 200);
});

test("a removal that fails is logged as one", async () => {
  const h = harness({remove: async () => { throw failure(14); }});
  assert.deepEqual(answer(await h.send(REMOVE, {})), [503, {error: "unavailable"}]);
  assert.deepEqual(h.logs, [{level: "error", message: "Season alerts step failed", fields: {step: "remove", code: 14}},
    {level: "info", message: "Season alerts outcomes", fields: {outcome: "remove_unavailable", count: 1}}]);
});

test("logs hold no key, registration, account, time zone or show", async () => {
  const h = harness({set: () => { throw new Error([KEY, "fcm:token-1", "ana", NEW_YORK, "[7,1000]"].join(" ")); }});
  await h.send(SET);
  await h.send({...SET, deviceKey: "bad"});
  const text = JSON.stringify(h.logs);
  for (const secret of [KEY, "fcm:token-1", "ana", NEW_YORK, "7,1000", "198.51"]) assert.equal(text.includes(secret), false, secret);
});

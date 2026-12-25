"use strict";

const test = require("node:test");
const {allowAll} = require("./guard-fixture.cjs");
const assert = require("node:assert/strict");
const {createRequestGuard, isNewInstall, MESSAGES, UNAUTHORIZED, DEFAULT_LIMITS, NEW_INSTALL_WINDOW_MS, MAX_BUCKETS,
  TIER_SHARES} = require("../request-guard");
const {createShowDetailHandler} = require("../show-detail");
const {createSearchHandler} = require("../search-catalog");

const HOUR = 3_600_000;

// Requests carry their test identity in headers the fake verifier reads. The
// network comes from the real clientPeer via X-Forwarded-For.
function request({ip = "198.51.100.1", install, appCheck} = {}) {
  const headers = {"x-forwarded-for": ip};
  if (install) headers["x-test-install"] = install;
  if (appCheck) headers["x-test-app-check"] = appCheck;
  return {headers, socket: {remoteAddress: "169.254.8.1"}};
}

// enforce: both tokens must be present. monitor: always ok; keys only for
// verified tokens, and a token starting "random" never verifies.
function fakeVerifier(mode = "enforce") {
  const verifier = async req => {
    verifier.calls += 1;
    const install = req.headers["x-test-install"];
    const appCheck = req.headers["x-test-app-check"] ?? (install ? "ac-" + install : undefined);
    const verified = value => (value && !value.startsWith("random") ? "key-" + value : null);
    const installKey = verified(install);
    const appCheckKey = verified(appCheck);
    const ok = mode === "enforce" ? Boolean(installKey && appCheckKey) : true;
    return {ok, mode, installKey, appCheckKey, authTime: installKey ? 0 : null};
  };
  verifier.calls = 0;
  return verifier;
}

function setup({mode = "enforce", off = false, limits, maxBuckets, name = "showDetail", verifyCaller} = {}) {
  const clock = {t: 100 * HOUR};
  const killSwitch = {off, isOff: async () => killSwitch.off};
  const verifier = verifyCaller ?? fakeVerifier(mode);
  const guard = createRequestGuard({name, killSwitch, verifyCaller: verifier, now: () => clock.t, limits, maxBuckets});
  return {guard, clock, killSwitch, verifier};
}

const LIMITED = {error: MESSAGES.showDetail.limited};

test("defaults are the spec's starting values", () => {
  assert.deepEqual({...DEFAULT_LIMITS.install}, {perSecond: 2, burst: 10, perHour: 300});
  assert.deepEqual({...DEFAULT_LIMITS.appCheck}, {perSecond: 6, burst: 30, perHour: 900});
  assert.deepEqual({...DEFAULT_LIMITS.network}, {perSecond: 20, burst: 100, perHour: 3000});
  assert.deepEqual({...DEFAULT_LIMITS.wide}, {perSecond: 60, burst: 300, perHour: 9000});
  assert.deepEqual({...DEFAULT_LIMITS.instance}, {perSecond: 20, burst: 40});
  assert.deepEqual({...DEFAULT_LIMITS.recommendations}, {perSecond: 4, burst: 4});
  assert.equal(MAX_BUCKETS, 50_000);
  assert.equal(Object.values(TIER_SHARES).reduce((a, b) => a + b, 0), 1);
});

test("an allowed request returns its identity and peer", async () => {
  const {guard} = setup();
  const decision = await guard(request({install: "a"}));
  assert.equal(decision.ok, true);
  assert.equal(decision.mode, "enforce");
  assert.equal(decision.installKey, "key-a");
  assert.equal(decision.authTime, 0);
  assert.equal(decision.newInstall, false);
  assert.deepEqual(decision.peer, {network: "198.51.100.1", source: "forwarded", entries: 1});
  assert.equal("appCheckKey" in decision, false);
});

test("kill switch on: 503 with the function's existing body, before anything else runs", async () => {
  for (const name of ["showDetail", "searchCatalog"]) {
    const {guard, verifier} = setup({off: true, name});
    const decision = await guard(request({install: "a"}));
    assert.deepEqual(decision, {ok: false, status: 503, body: {error: MESSAGES[name].unavailable}, reason: "killSwitch"});
    assert.equal(verifier.calls, 0);
    assert.equal(guard.stats().buckets, 0);
  }
});

test("a kill switch that throws or answers oddly fails closed", async () => {
  let failed = 0;
  const guard = createRequestGuard({name: "showDetail", killSwitch: {isOff: async () => { throw new Error("x"); }},
    verifyCaller: fakeVerifier(), log: {killSwitchFailed: () => { failed += 1; }}});
  assert.equal((await guard(request({install: "a"}))).status, 503);
  assert.equal(failed, 1);
  const odd = createRequestGuard({name: "showDetail", killSwitch: {isOff: async () => undefined},
    verifyCaller: fakeVerifier()});
  assert.equal((await odd(request({install: "a"}))).status, 503);
});

test("bad tokens get one identical 401, and still debit the network", async () => {
  const {guard} = setup({limits: {network: {burst: 3}}});
  const noAppCheck = await guard(request({install: "a", appCheck: "random-x"}));
  const noIDToken = await guard(request({appCheck: "ac-real"}));
  const nothing = await guard(request());
  for (const decision of [noAppCheck, noIDToken, nothing]) {
    assert.deepEqual(decision, {ok: false, status: 401, body: {error: UNAUTHORIZED}, reason: "unauthorized"});
  }
  // The three rejected requests used the network's burst of 3.
  const valid = await guard(request({install: "b"}));
  assert.equal(valid.status, 429);
  assert.equal(valid.reason, "network");
});

test("the network limit runs before tokens are verified", async () => {
  const {guard, verifier} = setup({limits: {network: {burst: 5}}});
  for (let i = 0; i < 20; i++) await guard(request());
  assert.equal(verifier.calls, 5);
  assert.equal(guard.stats().counts.network, 15);
});

test("in enforce mode, ok without both verified keys is a 401; unknown modes enforce", async () => {
  for (const result of [{ok: true, mode: "enforce", installKey: "k", appCheckKey: null},
    {ok: true, mode: "enforce", installKey: null, appCheckKey: "k"},
    {ok: true, mode: "bogus", installKey: null, appCheckKey: null},
    {ok: true, installKey: "k", appCheckKey: ""},
    {ok: true, mode: "enforce", installKey: "k".repeat(5000), appCheckKey: "k"},
    {ok: "true", mode: "monitor", installKey: null, appCheckKey: null},
    null, "ok"]) {
    const {guard} = setup({verifyCaller: async () => result});
    assert.equal((await guard(request())).status, 401, JSON.stringify(result)?.slice(0, 80));
  }
});

test("a verifier that throws is a 503 with the unavailable body, not a 401", async () => {
  let failed = 0;
  const guard = createRequestGuard({name: "searchCatalog", killSwitch: {isOff: async () => false},
    verifyCaller: async () => { throw new Error("JWKS fetch failed"); }, log: {verifyFailed: () => { failed += 1; }}});
  assert.deepEqual(await guard(request()),
    {ok: false, status: 503, body: {error: MESSAGES.searchCatalog.unavailable}, reason: "verifyFailed"});
  assert.equal(failed, 1);
});

test("AC5: one install at 1,000 requests/min is limited; other installs are not", async () => {
  const {guard, clock} = setup();
  let allowed = 0;
  let first429 = null;
  const start = clock.t;
  for (let i = 0; i < 1000; i++) {
    clock.t = start + i * 60; // 1,000 per minute
    const decision = await guard(request({ip: "203.0.113.5", install: "flood"}));
    if (decision.ok) allowed += 1;
    else {
      first429 ??= i;
      assert.equal(decision.status, 429);
      assert.equal(decision.reason, "install");
      assert.deepEqual(decision.body, LIMITED);
      assert.ok(decision.retryAfterSeconds >= 1);
    }
    // Another install elsewhere, and a neighbour on the same address, keep working.
    if (i % 100 === 0) {
      assert.equal((await guard(request({ip: "192.0.2.9", install: "other"}))).ok, true, `other at ${i}`);
      assert.equal((await guard(request({ip: "203.0.113.5", install: "neighbour"}))).ok, true, `neighbour at ${i}`);
    }
  }
  // Burst of 10, then 2/s: 10 + 2 x 60 s.
  // (Each 60 ms step also refills 0.12 of a token.)
  assert.ok(first429 >= 10 && first429 <= 12, `first 429 at ${first429}`);
  assert.ok(allowed <= 10 + 2 * 60 + 1, `allowed ${allowed}`);
  // The hourly window caps a slower, steadier caller too.
  let hourly = 0;
  for (let s = 0; s < 3600; s += 1) {
    clock.t = start + 60_000 + s * 1000;
    if ((await guard(request({ip: "203.0.113.6", install: "steady"}))).ok) hourly += 1;
  }
  assert.ok(hourly <= 300 + 300, `steady install served ${hourly} in an hour`);
  assert.ok(hourly >= 590, `steady install served only ${hourly}`);
});

test("AC5: one App Check token shared by many installs hits its own limit", async () => {
  const {guard} = setup();
  const results = [];
  for (let i = 0; i < 40; i++) {
    results.push(await guard(request({ip: `192.0.2.${i}`, install: `i${i}`, appCheck: "shared-token"})));
  }
  assert.equal(results.filter(decision => decision.ok).length, 30);
  assert.ok(results.slice(30).every(decision => decision.reason === "appCheck"));
});

test("AC5: many installs behind one network hit the network limit", async () => {
  const {guard, clock} = setup({limits: {instance: {perSecond: 1000, burst: 1000}}});
  const burst = [];
  for (let i = 0; i < 200; i++) burst.push(await guard(request({ip: "203.0.113.50", install: `burst${i}`})));
  assert.equal(burst.filter(decision => decision.ok).length, 100);
  assert.ok(burst.slice(100).every(decision => decision.reason === "network"));
  // Sustained: 100 installs at 1 request/min each is 6,000/h against 3,000/h.
  const start = clock.t + HOUR;
  let refused = 0;
  for (let minute = 0; minute < 120; minute++) {
    for (let i = 0; i < 100; i++) {
      clock.t = start + minute * 60_000 + i * 600;
      const decision = await guard(request({ip: "203.0.113.51", install: `steady${i}`}));
      if (!decision.ok) {
        assert.equal(decision.reason, "network");
        refused += 1;
      }
    }
  }
  assert.ok(refused > 2000, `only ${refused} refused`);
});

test("AC5: 50 installs behind one address at normal use never trip a limit", async () => {
  // Normal use: each install opens a show every 3 minutes (detail, then seasons
  // 300 ms later): 40 requests/h per install, 2,000/h for the address. The
  // network's hourly allowance sustains 60/h per install for 50 installs.
  const {guard, clock} = setup();
  const start = clock.t;
  const events = [];
  for (let i = 0; i < 50; i++) {
    for (let at = (i * 3600) % 180_000; at < 3 * HOUR; at += 180_000) {
      events.push({at, install: `user${i}`}, {at: at + 300, install: `user${i}`});
    }
  }
  events.sort((a, b) => a.at - b.at);
  for (const {at, install} of events) {
    clock.t = start + at;
    const decision = await guard(request({ip: "203.0.113.77", install}));
    assert.equal(decision.ok, true, `${install} refused at ${at} ms: ${decision.reason}`);
  }
  assert.equal(guard.stats().counts.allowed, events.length);
});

test("AC5: five installs opening shows at the same moment fit in the bursts", async () => {
  const {guard} = setup();
  // A show with 40 seasons is a detail plus 5 season requests, sent together.
  for (let i = 0; i < 5; i++) {
    for (let r = 0; r < 6; r++) assert.equal((await guard(request({ip: "203.0.113.78", install: `u${i}`}))).ok, true);
  }
});

test("AC12: in monitor mode, unverified and random tokens never create buckets", async () => {
  const {guard} = setup({mode: "monitor", limits: {instance: {perSecond: 1000, burst: 1000}}});
  for (let i = 0; i < 90; i++) {
    const decision = await guard(request({install: `random-${i}`, appCheck: `random-ac-${i}`}));
    assert.equal(decision.ok, true);
    assert.equal(decision.installKey, null);
  }
  // A verified App Check token without a verified uid doesn't key a bucket either.
  for (let i = 0; i < 5; i++) await guard(request({install: `random-u${i}`, appCheck: `real-ac-${i}`}));
  assert.equal(guard.stats().buckets, 1, "only the network bucket");
  // They are served under the network limit.
  for (let i = 0; i < 10; i++) await guard(request({install: `random-z${i}`}));
  assert.equal((await guard(request({install: "random-last"}))).reason, "network");
  assert.equal(guard.stats().counts.unverified, guard.stats().counts.allowed);
  // A verified uid does get its own buckets.
  await guard(request({ip: "192.0.2.200", install: "verified"}));
  assert.equal(guard.stats().buckets, 4);
  assert.equal(guard.stats().counts.unverified, guard.stats().counts.allowed - 1);
});

test("monitor mode still limits a verified install", async () => {
  const {guard} = setup({mode: "monitor"});
  const results = [];
  for (let i = 0; i < 12; i++) results.push(await guard(request({install: "v"})));
  assert.equal(results.filter(decision => decision.ok).length, 10);
  assert.equal(results[11].reason, "install");
});

test("guard(req) no longer spends the per-instance cap; admit() does, for requests that reach Firestore", async () => {
  const {guard, clock} = setup();
  for (let i = 0; i < 50; i++) assert.equal((await guard(request({ip: `192.0.2.${i}`, install: `i${i}`}))).ok, true);
  const admitted = [];
  for (let i = 0; i < 50; i++) admitted.push(guard.admit());
  assert.equal(admitted.filter(decision => decision.ok).length, 40);
  for (const decision of admitted.slice(40)) {
    assert.deepEqual(decision, {ok: false, status: 429, body: LIMITED, retryAfterSeconds: 1, reason: "instance"});
  }
  assert.equal(guard.stats().counts.instance, 10);
  clock.t += 1000;
  let refilled = 0;
  for (let i = 0; i < 30; i++) if (guard.admit().ok) refilled += 1;
  assert.equal(refilled, 20);
});

test("recommendations have a per-instance cap of their own, and neither cap takes from the other", () => {
  const {guard, clock} = setup();
  const admitted = (cap, tries) => Array.from({length: tries}, () => guard.admit(cap)).filter(decision => decision.ok).length;
  assert.equal(admitted("recommendations", 10), 4);
  assert.deepEqual(guard.admit("recommendations"),
    {ok: false, status: 429, body: LIMITED, retryAfterSeconds: 1, reason: "recommendations"});
  assert.equal(guard.stats().counts.recommendations, 7);
  // Show pages still have their whole cap, and using it up changes nothing here.
  assert.equal(admitted("instance", 50), 40);
  assert.equal(guard.stats().counts.instance, 10);
  clock.t += 1000;
  assert.equal(admitted("recommendations", 10), 4);
  // Four a second, however long the quiet before.
  clock.t += 60_000;
  assert.equal(admitted("recommendations", 10), 4);
  for (const cap of ["install", "network", "other", null]) assert.throws(() => guard.admit(cap), TypeError);
});

test("memory stays bounded: each tier's map is capped and idle buckets are swept", async () => {
  const {guard, clock} = setup({maxBuckets: 100, mode: "monitor"});
  const networkCap = Math.floor(100 * TIER_SHARES.network);
  for (let i = 0; i < 1000; i++) {
    await guard(request({ip: `10.${i >> 8}.${i & 255}.1`}));
    assert.ok(guard.stats().buckets <= networkCap);
  }
  assert.equal(guard.stats().buckets, networkCap);
  // Once their buckets have refilled, idle callers are dropped two per request.
  clock.t += 2 * 1000;
  for (let i = 0; i < 10; i++) await guard(request({ip: "192.0.2.1"}));
  assert.ok(guard.stats().buckets <= networkCap - 2 * 10 + 1, `still ${guard.stats().buckets}`);
});

test("churning network buckets can't evict an install's bucket and reset its limit", async () => {
  const {guard} = setup({maxBuckets: 100});
  for (let i = 0; i < 10; i++) assert.equal((await guard(request({ip: "192.0.2.1", install: "victim-limit"}))).ok, true);
  assert.equal((await guard(request({ip: "192.0.2.1", install: "victim-limit"}))).reason, "install");
  // Thousands of fresh addresses, each with no tokens: only the network tier grows.
  for (let i = 0; i < 2000; i++) await guard(request({ip: `10.${i >> 8}.${i & 255}.9`}));
  // The exhausted install bucket is still there: the install is still limited.
  assert.equal((await guard(request({ip: "192.0.2.2", install: "victim-limit"}))).reason, "install");
});

test("IPv6 callers rotating /64s inside one /48 hit the /48 tier; IPv4 has no such tier", async () => {
  const {guard} = setup({mode: "monitor"});
  const results = [];
  // 400 requests from 400 different /64s of 2001:db8:5::/48, no tokens.
  for (let i = 0; i < 400; i++) results.push(await guard(request({ip: `2001:db8:5:${i.toString(16)}::1`})));
  assert.equal(results.filter(decision => decision.ok).length, DEFAULT_LIMITS.wide.burst);
  assert.ok(results.slice(DEFAULT_LIMITS.wide.burst).every(decision => decision.reason === "wide" && decision.status === 429));
  assert.equal(guard.stats().counts.wide, 400 - DEFAULT_LIMITS.wide.burst);
  // Another /48 is unaffected.
  assert.equal((await guard(request({ip: "2001:db8:6:1::1"}))).ok, true);
  const {guard: v4} = setup({mode: "monitor"});
  for (let i = 0; i < 400; i++) assert.equal((await v4(request({ip: `198.18.${i >> 8}.${i & 255}`}))).ok, true);
  assert.equal(v4.stats().counts.wide, 0);
});

test("one IPv6 /64 is still limited by its own network bucket first", async () => {
  const {guard} = setup({mode: "monitor"});
  const results = [];
  for (let i = 0; i < 150; i++) results.push(await guard(request({ip: `2001:db8:7:1::${(i + 1).toString(16)}`})));
  assert.equal(results.filter(decision => decision.ok).length, DEFAULT_LIMITS.network.burst);
  assert.equal(results.at(-1).reason, "network");
});

test("an evicted bucket comes back full, so the cap only ever loosens a limit", async () => {
  const {guard} = setup({maxBuckets: 3});
  for (let i = 0; i < 10; i++) await guard(request({ip: "192.0.2.1", install: "a"}));
  assert.equal((await guard(request({ip: "192.0.2.1", install: "a"}))).reason, "install");
});

test("Retry-After is whole seconds, at least 1, at most an hour", async () => {
  const {guard} = setup({limits: {install: {perSecond: 0.0001, burst: 1, perHour: 1}}});
  await guard(request({install: "slow"}));
  assert.equal((await guard(request({install: "slow"}))).retryAfterSeconds, 3600);
});

test("bad construction is a programming error", () => {
  const killSwitch = {isOff: async () => false};
  const verifyCaller = async () => ({});
  assert.throws(() => createRequestGuard({name: "discover", killSwitch, verifyCaller}), TypeError);
  assert.throws(() => createRequestGuard({name: "showDetail", verifyCaller}), TypeError);
  assert.throws(() => createRequestGuard({name: "showDetail", killSwitch}), TypeError);
  assert.throws(() => createRequestGuard({name: "showDetail", killSwitch, verifyCaller, limits: {install: {burst: 0}}}),
    TypeError);
  assert.throws(() => createRequestGuard({name: "showDetail", killSwitch, verifyCaller, maxBuckets: 0}), TypeError);
});

test("new installs are those authenticated under 24 hours ago (auth_time in seconds); unknown counts as new", () => {
  const now = Date.UTC(2026, 11, 7, 12); // ms
  const seconds = ms => Math.floor(ms / 1000);
  assert.equal(NEW_INSTALL_WINDOW_MS, 24 * HOUR);
  assert.equal(isNewInstall(seconds(now - HOUR), now), true);
  assert.equal(isNewInstall(seconds(now - 2 * 24 * HOUR), now), false);
  assert.equal(isNewInstall(seconds(now - 24 * HOUR) + 1, now), true);
  assert.equal(isNewInstall(seconds(now - 24 * HOUR), now), false);
  assert.equal(isNewInstall(seconds(now + 5000), now), true);
  assert.equal(isNewInstall(null, now), true);
  assert.equal(isNewInstall(NaN, now), true);
});

test("the guard reads authTime as seconds: a 1-hour-old account is new, a 2-day-old one isn't", async () => {
  const now = Date.UTC(2026, 11, 7, 12);
  const decide = async authTime => createRequestGuard({name: "showDetail", now: () => now,
    killSwitch: {isOff: async () => false},
    verifyCaller: async () => ({ok: true, mode: "enforce", installKey: "a".repeat(64), appCheckKey: "b".repeat(64),
      authTime, reason: null})})(request());
  const hourOld = await decide(Math.floor((now - HOUR) / 1000));
  assert.equal(hourOld.ok, true);
  assert.equal(hourOld.newInstall, true);
  assert.equal(hourOld.authTime, Math.floor((now - HOUR) / 1000));
  assert.equal((await decide(Math.floor((now - 2 * 24 * HOUR) / 1000))).newInstall, false);
});

// The guard's bodies must stay identical to each handler's own errors.
const jsonRequest = body => ({method: "POST", headers: {"content-type": "application/json"}, body, query: {},
  originalUrl: "/", socket: {remoteAddress: "192.0.2.1"}});

function response() {
  const res = {statusCode: 0, body: null, headers: {}};
  res.set = (name, value) => { res.headers[name] = value; return res; };
  res.status = code => { res.statusCode = code; return res; };
  res.json = body => { res.body = body; return res; };
  return res;
}

test("Show Detail's own 503 and 429 bodies match the guard's", async () => {
  const run = async claim => {
    const store = {readCoverage: async () => null, claim};
    const res = response();
    await createShowDetailHandler({guard: allowAll, store, tmdb: {}})(jsonRequest({kind: "detail", showID: 1, region: "US"}), res);
    return res;
  };
  const unavailable = await run(async () => { throw new Error("down"); });
  assert.equal(unavailable.statusCode, 503);
  assert.deepEqual(unavailable.body, {error: MESSAGES.showDetail.unavailable});
  const limited = await run(async () => ({state: "limited", retryAfterMs: 1000}));
  assert.equal(limited.statusCode, 429);
  assert.deepEqual(limited.body, {error: MESSAGES.showDetail.limited});
});

test("Search's own 503 and 429 bodies match the guard's", async () => {
  const run = async claim => {
    const res = response();
    await createSearchHandler({guard: allowAll, store: {claim}, searchTMDB: async () => ({})})(jsonRequest({query: "lost"}), res);
    return res;
  };
  const unavailable = await run(async () => { throw new Error("down"); });
  assert.equal(unavailable.statusCode, 503);
  assert.deepEqual(unavailable.body, {error: MESSAGES.searchCatalog.unavailable});
  const limited = await run(async () => ({state: "limited"}));
  assert.equal(limited.statusCode, 429);
  assert.deepEqual(limited.body, {error: MESSAGES.searchCatalog.limited});
});

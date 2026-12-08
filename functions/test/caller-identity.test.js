"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const {createCallerVerifier, createKeyHealthProbe, defaultKeyHealth, defaultVerifiers, resolveCallerCheckMode,
  MAX_TOKEN_LENGTH, APP_CHECK_JWKS_URL, ID_TOKEN_CERT_URL} = require("../caller-identity");
const {createRequestGuard, MESSAGES} = require("../request-guard");

const APP_ID = "1:123456789:ios:abcdef";
const APP_CHECK = "aaaa.bbbb.cccc";
const OTHER_APP_CHECK = "dddd.eeee.ffff";
const ID_TOKEN = "hhhh.iiii.jjjj";
const OTHER_ID_TOKEN = "kkkk.llll.mmmm";

// Fakes standing in for getAppCheck().verifyToken and getAuth().verifyIdToken.
// They reject like firebase-admin does, with a message that contains the token.
function fakes({apps = {[APP_CHECK]: APP_ID, [OTHER_APP_CHECK]: APP_ID},
  users = {[ID_TOKEN]: {uid: "user-1", auth_time: 1_765_000_000}, [OTHER_ID_TOKEN]: {uid: "user-2", auth_time: 1_765_000_100}}} = {}) {
  const calls = {appCheck: [], idToken: []};
  return {
    calls,
    verifyAppCheck: async token => {
      calls.appCheck.push(token);
      if (!(token in apps)) throw Object.assign(new Error(`Decoding App Check token failed: ${token}`), {code: "app-check/invalid-argument"});
      return {appId: apps[token], token: {app_id: apps[token]}};
    },
    verifyIdToken: async token => {
      calls.idToken.push(token);
      if (!(token in users)) throw Object.assign(new Error(`Firebase ID token has expired: ${token}`), {code: "auth/id-token-expired"});
      return {...users[token]};
    },
  };
}

const request = (appCheck, idToken, extra = {}) => ({headers: {
  ...(appCheck === undefined ? {} : {"x-firebase-appcheck": appCheck}),
  ...(idToken === undefined ? {} : {authorization: `Bearer ${idToken}`}),
  ...extra,
}});

function verifier(options = {}) {
  const deps = fakes(options.fakes);
  const verify = createCallerVerifier({appId: APP_ID, env: {CALLER_CHECK_MODE: "enforce"}, ...deps, ...options});
  return {verify, calls: deps.calls};
}

const keyShape = /^[0-9a-f]{64}$/;

test("mode: case-insensitive; unset or unknown is enforce; off only inside the Functions emulator", () => {
  for (const raw of [undefined, null, "", "ENFORCE", "disabled", "of", 1, "enforce"]) {
    assert.equal(resolveCallerCheckMode(raw, {}), "enforce", String(raw));
  }
  assert.equal(resolveCallerCheckMode("monitor", {}), "monitor");
  assert.equal(resolveCallerCheckMode(" monitor ", {}), "monitor");
  assert.equal(resolveCallerCheckMode("MONITOR", {}), "monitor");
  assert.equal(resolveCallerCheckMode("Monitor", {}), "monitor");
  assert.equal(resolveCallerCheckMode("Enforce", {}), "enforce");
  assert.equal(resolveCallerCheckMode("OFF", {}), "enforce");
  assert.equal(resolveCallerCheckMode("OFF", {FUNCTIONS_EMULATOR: "true"}), "off");
  assert.equal(resolveCallerCheckMode("off", {}), "enforce");
  assert.equal(resolveCallerCheckMode("off", {FUNCTIONS_EMULATOR: "1"}), "enforce");
  assert.equal(resolveCallerCheckMode("off", {FUNCTIONS_EMULATOR: "true"}), "off");
});

test("the mode comes from CALLER_CHECK_MODE unless passed explicitly", async () => {
  const deps = fakes();
  const fromEnv = createCallerVerifier({appId: APP_ID, env: {CALLER_CHECK_MODE: "monitor"}, ...deps});
  assert.equal((await fromEnv(request())).mode, "monitor");
  const unset = createCallerVerifier({appId: APP_ID, env: {}, ...deps});
  assert.equal((await unset(request())).mode, "enforce");
  const explicit = createCallerVerifier({mode: "enforce", appId: APP_ID, env: {CALLER_CHECK_MODE: "monitor"}, ...deps});
  assert.equal((await explicit(request())).mode, "enforce");
});

test("enforce: both tokens valid returns hashed keys and auth_time", async () => {
  const {verify, calls} = verifier();
  const result = await verify(request(APP_CHECK, ID_TOKEN));
  assert.equal(result.ok, true);
  assert.equal(result.mode, "enforce");
  assert.equal(result.reason, null);
  assert.equal(result.authTime, 1_765_000_000);
  assert.match(result.installKey, keyShape);
  assert.match(result.appCheckKey, keyShape);
  assert.notEqual(result.installKey, result.appCheckKey);
  assert.deepEqual(Object.keys(result).sort(), ["appCheckKey", "authTime", "installKey", "mode", "ok", "reason"]);
  assert.deepEqual(calls, {appCheck: [APP_CHECK], idToken: [ID_TOKEN]});
});

test("keys are stable per uid and per App Check token, and differ between them", async () => {
  const {verify} = verifier();
  const a = await verify(request(APP_CHECK, ID_TOKEN));
  const again = await verify(request(APP_CHECK, ID_TOKEN));
  const otherUser = await verify(request(APP_CHECK, OTHER_ID_TOKEN));
  const otherAppCheck = await verify(request(OTHER_APP_CHECK, ID_TOKEN));
  assert.equal(a.installKey, again.installKey);
  assert.equal(a.appCheckKey, again.appCheckKey);
  assert.notEqual(a.installKey, otherUser.installKey);
  assert.equal(a.appCheckKey, otherUser.appCheckKey);
  assert.equal(a.installKey, otherAppCheck.installKey);
  assert.notEqual(a.appCheckKey, otherAppCheck.appCheckKey);
});

test("AC1 enforce: a missing, malformed or invalid App Check token is rejected before the ID token is checked", async () => {
  for (const appCheck of [undefined, "", "not-a-jwt", "a.b", "a.b.c.d", "bad.tok.en!", "unknown.app.check"]) {
    const {verify, calls} = verifier();
    const result = await verify(request(appCheck, ID_TOKEN));
    assert.deepEqual(result, {ok: false, mode: "enforce", installKey: null, appCheckKey: null, authTime: null,
      reason: "app_check"}, String(appCheck));
    assert.deepEqual(calls.idToken, [], "the ID token is not verified after App Check fails");
  }
});

test("AC1 enforce: an App Check token for another app ID is rejected", async () => {
  const {verify} = verifier({fakes: {apps: {[APP_CHECK]: "1:123456789:ios:someoneelse"}}});
  const result = await verify(request(APP_CHECK, ID_TOKEN));
  assert.equal(result.ok, false);
  assert.equal(result.reason, "app_check");
  assert.equal(result.appCheckKey, null);
});

test("a missing configured app ID fails closed without calling the verifier", async () => {
  for (const appId of [undefined, "", null, 7]) {
    const deps = fakes();
    const verify = createCallerVerifier({...deps, appId, env: {}});
    const result = await verify(request(APP_CHECK, ID_TOKEN));
    assert.equal(result.ok, false, String(appId));
    assert.equal(result.reason, "app_check");
    assert.deepEqual(deps.calls.appCheck, []);
  }
});

test("AC2 enforce: missing, forged, expired and wrong-project ID tokens get the same rejection", async () => {
  const bodies = new Set();
  const cases = [
    request(APP_CHECK, undefined),
    request(APP_CHECK, "forged.id.token"),
    request(APP_CHECK, "expired.id.token"),
    request(APP_CHECK, "otherproject.id.token"),
    request(APP_CHECK, undefined, {authorization: `Basic ${ID_TOKEN}`}),
    request(APP_CHECK, undefined, {authorization: ID_TOKEN}),
    request(APP_CHECK, undefined, {authorization: `Bearer ${ID_TOKEN} extra`}),
    request(APP_CHECK, undefined, {authorization: [`Bearer ${ID_TOKEN}`]}),
  ];
  for (const req of cases) {
    const {verify} = verifier();
    const result = await verify(req);
    assert.equal(result.ok, false);
    assert.equal(result.reason, "auth");
    assert.equal(result.installKey, null);
    assert.equal(result.authTime, null);
    bodies.add(JSON.stringify({...result, appCheckKey: null}));
  }
  assert.equal(bodies.size, 1, "every ID token failure looks the same");
});

test("the Bearer scheme is case-insensitive and surrounding whitespace is ignored", async () => {
  const {verify} = verifier();
  const result = await verify(request(APP_CHECK, undefined, {authorization: `  bearer ${ID_TOKEN} `}));
  assert.equal(result.ok, true);
});

test("an ID token without a usable uid is rejected; a bad auth_time is reported as null", async () => {
  for (const decoded of [{}, {uid: ""}, {uid: 42}, {uid: "x".repeat(129)}]) {
    const {verify} = verifier({fakes: {users: {[ID_TOKEN]: decoded}}});
    const result = await verify(request(APP_CHECK, ID_TOKEN));
    assert.equal(result.ok, false, JSON.stringify(decoded));
    assert.equal(result.reason, "auth");
  }
  for (const authTime of [undefined, "1765000000", -1, 0, 1.5]) {
    const {verify} = verifier({fakes: {users: {[ID_TOKEN]: {uid: "u", auth_time: authTime}}}});
    const result = await verify(request(APP_CHECK, ID_TOKEN));
    assert.equal(result.ok, true);
    assert.equal(result.authTime, null, String(authTime));
  }
});

test("oversized tokens are rejected without reaching a verifier", async () => {
  const huge = "a".repeat(MAX_TOKEN_LENGTH) + ".b.c";
  const {verify, calls} = verifier();
  assert.equal((await verify(request(huge, ID_TOKEN))).reason, "app_check");
  assert.equal((await verify(request(APP_CHECK, huge))).reason, "auth");
  assert.deepEqual(calls.appCheck, [APP_CHECK]);
  assert.deepEqual(calls.idToken, []);
});

test("a verifier that throws something unexpected fails closed", async () => {
  const verify = createCallerVerifier({appId: APP_ID, env: {},
    verifyAppCheck: async () => { throw new TypeError("boom"); },
    verifyIdToken: async () => ({uid: "u"})});
  assert.equal((await verify(request(APP_CHECK, ID_TOKEN))).ok, false);
  const verifyAuth = createCallerVerifier({appId: APP_ID, env: {},
    verifyAppCheck: async () => ({appId: APP_ID}),
    verifyIdToken: () => { throw new Error("sync failure"); }});
  const result = await verifyAuth(request(APP_CHECK, ID_TOKEN));
  assert.equal(result.ok, false);
  assert.equal(result.reason, "auth");
});

test("monitor: failures are served, counted by reason, and never produce keys", async () => {
  const env = {CALLER_CHECK_MODE: "monitor"};
  const cases = [
    [request(undefined, undefined), "app_check", false, false],
    [request("random.app.check", "random.id.token"), "app_check", false, false],
    [request("random.app.check", ID_TOKEN), "app_check", false, true],
    [request(APP_CHECK, "random.id.token"), "auth", true, false],
    [request(APP_CHECK, ID_TOKEN), null, true, true],
  ];
  for (const [req, reason, hasAppCheckKey, hasInstallKey] of cases) {
    const {verify} = verifier({env});
    const result = await verify(req);
    const label = JSON.stringify(req.headers);
    assert.equal(result.ok, true, label);
    assert.equal(result.mode, "monitor");
    assert.equal(result.reason, reason, label);
    assert.equal(result.appCheckKey !== null, hasAppCheckKey, label);
    assert.equal(result.installKey !== null, hasInstallKey, label);
  }
});

test("AC12 monitor: random tokens never create new keys (no fresh limiter buckets)", async () => {
  const {verify} = verifier({env: {CALLER_CHECK_MODE: "monitor"}});
  const keys = new Set();
  for (let i = 0; i < 200; i += 1) {
    const result = await verify(request(`rand${i}.app.check`, `rand${i}.id.token`));
    assert.equal(result.ok, true);
    keys.add(result.installKey);
    keys.add(result.appCheckKey);
  }
  assert.deepEqual([...keys], [null]);
});

test("off: accepted only in the Functions emulator, and checks nothing there", async () => {
  const inEmulator = verifier({env: {CALLER_CHECK_MODE: "off", FUNCTIONS_EMULATOR: "true"}});
  assert.deepEqual(await inEmulator.verify(request()), {ok: true, mode: "off", installKey: null, appCheckKey: null,
    authTime: null, reason: null});
  assert.deepEqual(inEmulator.calls, {appCheck: [], idToken: []});

  const deployed = verifier({env: {CALLER_CHECK_MODE: "off"}});
  const result = await deployed.verify(request());
  assert.equal(result.mode, "enforce");
  assert.equal(result.ok, false);
});

test("the Auth emulator host outside the emulator rejects everything, in every mode", async () => {
  for (const mode of ["enforce", "monitor", "off", undefined]) {
    const {verify, calls} = verifier({env: {CALLER_CHECK_MODE: mode, FIREBASE_AUTH_EMULATOR_HOST: "127.0.0.1:9099"}});
    const result = await verify(request(APP_CHECK, ID_TOKEN));
    assert.equal(result.ok, false, String(mode));
    assert.equal(result.installKey, null);
    assert.equal(result.appCheckKey, null);
    assert.deepEqual(calls, {appCheck: [], idToken: []});
  }
  const env = {CALLER_CHECK_MODE: "enforce", FIREBASE_AUTH_EMULATOR_HOST: "127.0.0.1:9099", FUNCTIONS_EMULATOR: "true"};
  const {verify} = verifier({env});
  assert.equal((await verify(request(APP_CHECK, ID_TOKEN))).ok, true, "allowed inside the emulator");
});

test("the Auth emulator check is read on every call, not only at construction", async () => {
  const env = {CALLER_CHECK_MODE: "enforce"};
  const {verify} = verifier({env});
  assert.equal((await verify(request(APP_CHECK, ID_TOKEN))).ok, true);
  env.FIREBASE_AUTH_EMULATOR_HOST = "127.0.0.1:9099";
  assert.equal((await verify(request(APP_CHECK, ID_TOKEN))).ok, false);
});

test("token values never appear in the verdict or the error hook", async () => {
  const events = [];
  const deps = fakes();
  for (const mode of ["enforce", "monitor"]) {
    const verify = createCallerVerifier({...deps, appId: APP_ID, env: {CALLER_CHECK_MODE: mode},
      onVerifierError: event => events.push(event)});
    for (const req of [request(APP_CHECK, ID_TOKEN), request("secret1.app.check", "secret2.id.token"),
      request(APP_CHECK, "secret3.id.token")]) {
      const text = JSON.stringify(await verify(req));
      for (const token of [APP_CHECK, ID_TOKEN, "secret1", "secret2", "secret3"]) {
        assert.ok(!text.includes(token), `${mode} verdict leaks ${token}`);
      }
    }
  }
  const text = JSON.stringify(events);
  assert.ok(!text.includes("secret"), "error hook leaks a token");
  assert.deepEqual(events[0], {stage: "app_check", code: "app-check/invalid-argument"});
  assert.ok(events.some(e => e.stage === "auth" && e.code === "auth/id-token-expired"));
});

test("the error hook reports odd codes as unknown and can't break verification", async () => {
  const events = [];
  const verify = createCallerVerifier({appId: APP_ID, env: {},
    verifyAppCheck: async () => { throw Object.assign(new Error("x"), {code: "Bearer abc.def.ghi"}); },
    verifyIdToken: async () => ({uid: "u"}), onVerifierError: event => events.push(event)});
  await verify(request(APP_CHECK, ID_TOKEN));
  assert.deepEqual(events, [{stage: "app_check", code: "unknown"}]);

  const throwing = createCallerVerifier({appId: APP_ID, env: {CALLER_CHECK_MODE: "monitor"},
    ...fakes(), onVerifierError: () => { throw new Error("logger down"); }});
  const result = await throwing(request("bad.app.check", ID_TOKEN));
  assert.equal(result.ok, true);
  assert.equal(result.reason, "app_check");
});

test("a request without headers is handled like one without tokens", async () => {
  const {verify} = verifier();
  for (const req of [undefined, {}, {headers: null}]) {
    const result = await verify(req);
    assert.equal(result.ok, false);
    assert.equal(result.reason, "app_check");
  }
});

test("the factory needs both verifiers; defaultVerifiers loads firebase-admin lazily", () => {
  assert.throws(() => createCallerVerifier({appId: APP_ID}), TypeError);
  const verifiers = defaultVerifiers();
  assert.equal(typeof verifiers.verifyAppCheck, "function");
  assert.equal(typeof verifiers.verifyIdToken, "function");
  assert.ok(!Object.keys(require.cache).some(path => path.includes("firebase-admin/lib/app-check")),
    "building the verifiers must not load firebase-admin");
});

// ---- Key-fetch outages (keyHealth) -------------------------------------------

// firebase-admin 12.7.0 reports a JWKS / certificate fetch failure with the
// same codes it uses for a forged token.
const keyFetchFailure = stage => Object.assign(new Error("Error fetching public keys for Google certs: " + APP_CHECK),
  {code: stage === "app_check" ? "app-check/invalid-argument" : "auth/argument-error"});

function health({appCheck = true, auth = true} = {}) {
  const calls = {appCheck: 0, auth: 0};
  return {calls, appCheck: {healthy: async () => { calls.appCheck++; return appCheck; }},
    auth: {healthy: async () => { calls.auth++; return auth; }}};
}

test("the probes use the key URLs firebase-admin itself fetches", () => {
  const read = file => require("node:fs").readFileSync(require("node:path").join(__dirname, "..", "node_modules",
    "firebase-admin", file), "utf8");
  assert.ok(read("lib/app-check/token-verifier.js").includes(`'${APP_CHECK_JWKS_URL}'`));
  assert.ok(read("lib/auth/token-verifier.js").includes(`'${ID_TOKEN_CERT_URL}'`));
});

test("enforce: an ambiguous App Check failure while the JWKS can't be fetched throws (guard answers 503)", async () => {
  const keyHealth = health({appCheck: false});
  const hooks = [];
  const verify = createCallerVerifier({appId: APP_ID, env: {CALLER_CHECK_MODE: "enforce"}, keyHealth,
    onVerifierError: event => hooks.push(event),
    verifyAppCheck: async () => { throw keyFetchFailure("app_check"); }, verifyIdToken: async () => ({uid: "u"})});
  await assert.rejects(verify(request(APP_CHECK, ID_TOKEN)), error => !String(error.message).includes(APP_CHECK));
  assert.deepEqual(hooks, [{stage: "app_check", code: "app-check/invalid-argument"}]);
  assert.equal(keyHealth.calls.appCheck, 1);
});

test("enforce: an ambiguous ID token failure while the certificates can't be fetched throws", async () => {
  for (const error of [keyFetchFailure("auth"), Object.assign(new Error("x"), {code: "auth/internal-error"}),
    new TypeError("fetch failed")]) {
    const verify = createCallerVerifier({appId: APP_ID, env: {CALLER_CHECK_MODE: "enforce"}, keyHealth: health({auth: false}),
      verifyAppCheck: async () => ({appId: APP_ID}), verifyIdToken: async () => { throw error; }});
    await assert.rejects(verify(request(APP_CHECK, ID_TOKEN)), /unavailable/);
  }
});

test("enforce: with healthy keys the same failure is an ordinary rejection", async () => {
  const keyHealth = health();
  const verify = createCallerVerifier({appId: APP_ID, env: {CALLER_CHECK_MODE: "enforce"}, keyHealth,
    verifyAppCheck: async () => { throw keyFetchFailure("app_check"); }, verifyIdToken: async () => ({uid: "u"})});
  const verdict = await verify(request(APP_CHECK, ID_TOKEN));
  assert.equal(verdict.ok, false);
  assert.equal(verdict.reason, "app_check");
});

test("unambiguous failures (expired, revoked) never consult the probe", async () => {
  const keyHealth = health({appCheck: false, auth: false});
  const verify = createCallerVerifier({appId: APP_ID, env: {CALLER_CHECK_MODE: "enforce"}, keyHealth,
    verifyAppCheck: async () => ({appId: APP_ID}),
    verifyIdToken: async () => { throw Object.assign(new Error("expired"), {code: "auth/id-token-expired"}); }});
  assert.equal((await verify(request(APP_CHECK, ID_TOKEN))).reason, "auth");
  assert.deepEqual(keyHealth.calls, {appCheck: 0, auth: 0});
});

test("monitor: a key outage never throws; the caller is served under the network limit", async () => {
  const verify = createCallerVerifier({appId: APP_ID, env: {CALLER_CHECK_MODE: "monitor"}, keyHealth: health({appCheck: false}),
    verifyAppCheck: async () => { throw keyFetchFailure("app_check"); }, verifyIdToken: async () => ({uid: "u"})});
  const verdict = await verify(request(APP_CHECK, ID_TOKEN));
  assert.equal(verdict.ok, true);
  assert.equal(verdict.appCheckKey, null);
});

test("through the real guard: key outage -> 503 unavailable body; healthy keys -> 401 Unauthorized", async () => {
  const run = async keyHealth => {
    const verifyCaller = createCallerVerifier({appId: APP_ID, env: {CALLER_CHECK_MODE: "enforce"}, keyHealth,
      verifyAppCheck: async () => { throw keyFetchFailure("app_check"); }, verifyIdToken: async () => ({uid: "u"})});
    const guard = createRequestGuard({name: "showDetail", killSwitch: {isOff: async () => false}, verifyCaller});
    return guard({...request(APP_CHECK, ID_TOKEN), socket: {remoteAddress: "192.0.2.1"}});
  };
  const outage = await run(health({appCheck: false}));
  assert.deepEqual(outage, {ok: false, status: 503, body: {error: MESSAGES.showDetail.unavailable}, reason: "verifyFailed"});
  const forged = await run(health());
  assert.deepEqual(forged, {ok: false, status: 401, body: {error: "Unauthorized"}, reason: "unauthorized"});
});

test("the probe fetches at most once per 30 s, one at a time, and treats errors, non-2xx and timeouts as unhealthy", async () => {
  let clock = 0;
  const urls = [];
  let answer = {ok: true};
  let release;
  const fetchImpl = async (url, options) => {
    urls.push(url);
    assert.ok(options.signal instanceof AbortSignal);
    assert.equal(options.redirect, "error");
    if (answer === "hold") await new Promise(resolve => { release = resolve; });
    if (answer instanceof Error) throw answer;
    return answer === "hold" ? {ok: true} : answer;
  };
  const probe = createKeyHealthProbe({url: APP_CHECK_JWKS_URL, fetchImpl, now: () => clock});
  assert.equal(await probe.healthy(), true);
  answer = {ok: false, status: 503};
  clock = 29_999;
  assert.equal(await probe.healthy(), true, "fetched again before 30 s");
  assert.equal(urls.length, 1);
  clock = 30_000;
  // The refresh runs in the background; the next call sees it.
  await probe.healthy();
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(await probe.healthy(), false);
  assert.equal(urls.length, 2);
  answer = new Error("getaddrinfo ENOTFOUND");
  clock = 60_000;
  await probe.healthy();
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(await probe.healthy(), false);
  // One fetch in flight at a time.
  answer = "hold";
  clock = 90_000;
  const a = probe.healthy();
  clock = 130_000;
  const b = probe.healthy();
  assert.equal(urls.length, 4);
  release();
  await Promise.all([a, b]);
  assert.deepEqual([...new Set(urls)], [APP_CHECK_JWKS_URL]);
});

test("a cold probe waits for its first fetch; a hung fetch times out as unhealthy", async () => {
  const probe = createKeyHealthProbe({url: ID_TOKEN_CERT_URL, timeoutMs: 20,
    fetchImpl: (url, {signal}) => new Promise((_, reject) => {
      // AbortSignal.timeout's timer doesn't hold the event loop open; this does.
      const keepAlive = setTimeout(() => {}, 1_000);
      signal.addEventListener("abort", () => { clearTimeout(keepAlive); reject(signal.reason); });
    })});
  assert.equal(await probe.healthy(), false);
  const health2 = defaultKeyHealth({fetchImpl: async url => ({ok: url === ID_TOKEN_CERT_URL})});
  assert.equal(await health2.appCheck.healthy(), false);
  assert.equal(await health2.auth.healthy(), true);
  assert.throws(() => createKeyHealthProbe({url: "http://example.com"}), TypeError);
  assert.throws(() => createCallerVerifier({appId: APP_ID, ...fakes(), keyHealth: {}}), TypeError);
});

"use strict";

const assert = require("node:assert/strict");
const {createHash, randomBytes} = require("node:crypto");
const test = require("node:test");
const {allowAll} = require("./guard-fixture.cjs");
const {Firestore} = require("firebase-admin/firestore");
const searchStore = require("../search-store");
const {SEARCH_LIMITS, DEV_SEARCH_LIMITS, projectSettings} = require("../catalog-projects");
const {isTransientFirestoreError} = require("../firestore-retry");

const host = process.env.FIRESTORE_EMULATOR_HOST;
const offline = /^127\.0\.0\.1:\d+$/.test(host ?? "");
const hash = text => createHash("sha256").update(text).digest("hex");
const start = Date.UTC(2026, 0, 1);
// The emulator reports a lock conflict (ABORTED, or a closed transaction)
// 2-9 s in, later on a busy host; tests against it widen the contention retry
// window (production keeps the 3 s default, see firestore-retry.js).
const EMULATOR = Object.freeze({contentionBudgetMs: 15000});
const {shardCap} = searchStore;
// The store requires a catalog size limit; most tests here aren't about it.
const createSearchStore = (db, options) => searchStore.createSearchStore(db, {admissionThreshold: 950, ...options});
const request = (key, now = start, client = "first") => ({key: hash(key), clientKey: hash(client), now});

// ---- In-memory Firestore (no emulator) -----------------------------------------
// Only what search-store.js uses. Transactions run one at a time and apply
// their writes at commit. `db.transactions` counts runTransaction calls;
// `db.inject(fn)` queues a hook for the next transaction: it gets
// {stage: "before"|"after"} and may throw, before the body runs or after the
// commit (an ambiguous error such as DEADLINE_EXCEEDED).
function fakeFirestore() {
  const docs = new Map();
  const hooks = [];
  let queue = Promise.resolve();
  const snapshot = path => ({exists: docs.has(path), data: () => (docs.has(path) ? structuredClone(docs.get(path)) : undefined)});
  const ref = path => ({path, id: path.split("/").pop(), get: async () => { db.reads++; return snapshot(path); }});
  const db = {
    docs, transactions: 0, reads: 0,
    inject: hook => hooks.push(hook),
    collection: name => ({doc: id => ref(name + "/" + id)}),
    doc: path => ref(path),
    getAll: async (...refs) => refs.map(r => { db.reads++; return snapshot(r.path); }),
    runTransaction(fn) {
      db.transactions++;
      const hook = hooks.shift();
      const run = queue.then(async () => {
        hook?.({stage: "before"});
        const writes = [];
        const tx = {
          get: async r => { db.reads++; return snapshot(r.path); },
          getAll: async (...refs) => refs.map(r => { db.reads++; return snapshot(r.path); }),
          set: (r, data) => writes.push([r.path, data]),
          create: (r, data) => writes.push([r.path, data]),
          update: (r, data) => writes.push([r.path, {...docs.get(r.path), ...data}]),
        };
        const result = await fn(tx);
        for (const [path, data] of writes) docs.set(path, structuredClone(data));
        hook?.({stage: "after"});
        return result;
      });
      queue = run.catch(() => {});
      return run;
    },
  };
  return db;
}

const coded = (code, message = "injected") => Object.assign(new Error(message), {code});
const onceAt = (stage, error) => info => { if (info.stage === stage) throw error; };
const noRetryWait = {sleep: async () => {}, retryBudget: null};

test("AC7: a fresh hit is a plain read with no transaction; leases and backoffs are never served", async () => {
  const db = fakeFirestore();
  const store = createSearchStore(db, noRetryWait);
  const query = request("plain hit");
  const path = "catalogSearchCache/" + query.key;
  db.docs.set(path, {matches: [{showID: 1}], expiresAt: start + 1});
  assert.deepEqual(await store.claim(query), {state: "hit", matches: [{showID: 1}]});
  assert.equal(db.transactions, 0);
  // A valid lease means wait, a backoff means unavailable: still no transaction.
  db.docs.set(path, {token: "other", leaseUntil: start + 1, matches: [{showID: 2}]});
  assert.deepEqual(await store.claim(query), {state: "wait"});
  db.docs.set(path, {retryAt: start + 1, matches: [{showID: 3}]});
  assert.equal((await store.claim(query)).state, "unavailable");
  assert.equal(db.transactions, 0);
  // Malformed or expired entries go on to the transaction, which checks again.
  for (const entry of [{matches: "nope", expiresAt: start + 1}, {matches: [], expiresAt: start}]) {
    db.docs.set(path, entry);
    const before = db.transactions;
    assert.equal((await store.claim(query)).state, "owner");
    assert.equal(db.transactions, before + 1);
    db.docs.set(path, {});
  }
});

test("AC7: through the handler, a hit spends one step-6 token and runs no transaction", async () => {
  const {createSearchHandler} = require("../search-catalog");
  const {guardOf} = require("./guard-fixture.cjs");
  const db = fakeFirestore();
  const guard = guardOf(allowAll);
  const key = hash(JSON.stringify(["lost", "en-US", 1]));
  db.docs.set("catalogSearchCache/" + key, {matches: [], expiresAt: start + 1});
  const res = {headers: {}, set(k, v) { this.headers[k] = v; }, status(code) { this.code = code; return this; },
    json(body) { this.body = body; }};
  await createSearchHandler({guard, store: createSearchStore(db, noRetryWait), now: () => start,
    searchTMDB: async () => assert.fail("a hit calls TMDB")})({method: "POST", headers: {"content-type": "application/json"},
    socket: {remoteAddress: "127.0.0.1"}, body: {query: "Lost"}}, res);
  assert.equal(res.code, 200);
  assert.deepEqual(res.body.cards, []);
  assert.equal(guard.admits, 1);
  assert.equal(db.transactions, 0);
});

test("AC16: a closed or aborted claim transaction is retried and the miss counted once", async () => {
  for (const error of [coded(3, "3 INVALID_ARGUMENT: Transaction is invalid or closed"), coded(10), coded(14), coded(4)]) {
    const db = fakeFirestore();
    const retried = [];
    const store = createSearchStore(db, {...noRetryWait, onRetry: info => retried.push(info.code)});
    db.inject(onceAt("before", error));
    const claim = await store.claim(request("retried " + error.code));
    assert.equal(claim.state, "owner");
    assert.deepEqual(retried, [error.code]);
    assert.equal(db.transactions, 2);
    const owned = db.docs.get("catalogSearchCache/" + request("retried " + error.code).key);
    assert.equal(owned.token, claim.token);
  }
});

test("AC16: RESOURCE_EXHAUSTED, plain INVALID_ARGUMENT and uncoded errors are not retried", async () => {
  for (const error of [coded(8, "RESOURCE_EXHAUSTED"), coded(3, "INVALID_ARGUMENT"), new Error("no code")]) {
    const db = fakeFirestore();
    const store = createSearchStore(db, noRetryWait);
    db.inject(onceAt("before", error));
    await assert.rejects(store.claim(request("fatal")), thrown => thrown === error);
    assert.equal(db.transactions, 1);
  }
  // Three transient failures in a row: the claim fails after 3 attempts.
  const db = fakeFirestore();
  for (let i = 0; i < 3; i++) db.inject(onceAt("before", coded(10)));
  await assert.rejects(createSearchStore(db, noRetryWait).claim(request("down")), {code: 10});
  assert.equal(db.transactions, 3);
});

test("AC17: a claim whose commit went through before DEADLINE_EXCEEDED is the owner, counted once", async () => {
  const db = fakeFirestore();
  const store = createSearchStore(db, noRetryWait);
  const query = request("ambiguous");
  db.inject(onceAt("after", coded(4, "DEADLINE_EXCEEDED")));
  const claim = await store.claim(query);
  assert.equal(claim.state, "owner");
  assert.equal(db.transactions, 2);
  assert.equal(db.docs.get("catalogSearchCache/" + query.key).token, claim.token);
  const counters = [...db.docs].filter(([path]) => path.startsWith("catalogSearchBudgets/"));
  assert.ok(counters.length > 0);
  // An unverified caller: its network bucket, one shard's totals and its
  // pool each went up by exactly 1; the new-install pool didn't move.
  const expected = {count: 1, hourCount: 1, dayCount: 1, unverifiedHourCount: 1, unverifiedDayCount: 1,
    newHourCount: 0, newDayCount: 0};
  for (const [path, data] of counters) {
    for (const [field, value] of Object.entries(data)) {
      if (/count$/i.test(field)) assert.equal(value, expected[field], path + " " + field);
    }
  }
  // finish and fail are safe to retry the same way.
  db.inject(onceAt("after", coded(4)));
  assert.equal(await store.finish({...query, token: claim.token, matches: []}), true);
  assert.equal(db.transactions, 4);
  assert.deepEqual(await store.claim(query), {state: "hit", matches: []});
  const other = request("ambiguous fail");
  const second = await store.claim(other);
  db.inject(onceAt("after", coded(14)));
  assert.equal(await store.fail({...other, token: second.token}), true);
});

// ---- Review fixes: late retries, SDK attempts, refusal cost, install cap ----

const CLOSED = () => coded(3, "3 INVALID_ARGUMENT: Transaction is invalid or closed");

test("AC17: a verified caller's ambiguous commit counts its install, network, /48 and shard once", async () => {
  for (const pool of ["established", "new"]) {
    const db = fakeFirestore();
    const store = createSearchStore(db, noRetryWait);
    const query = {...request("ambiguous " + pool, start, "net-" + pool), wideBucket: "b48", installBucket: "b0b", pool};
    db.inject(onceAt("after", coded(4, "DEADLINE_EXCEEDED")));
    const claim = await store.claim(query);
    assert.equal(claim.state, "owner", pool);
    assert.equal(db.transactions, 2, pool);
    assert.equal(db.docs.get("catalogSearchCache/" + query.key).token, claim.token, pool);
    assert.deepEqual(db.docs.get("catalogSearchBudgets/install-b0b"), {window: Math.floor(start / HOUR), count: 1}, pool);
    assert.deepEqual(db.docs.get("catalogSearchBudgets/wide-b48"), {window: Math.floor(start / HOUR), count: 1}, pool);
    const network = db.docs.get("catalogSearchBudgets/client-" + query.clientKey.slice(0, 3));
    assert.equal(network.count, 1, pool);
    assert.equal(network.hourCount, 1, pool);
    assert.equal(shardSum(db, "hourCount"), 1, pool);
    assert.equal(shardSum(db, "dayCount"), 1, pool);
    assert.equal(shardSum(db, "newHourCount"), pool === "new" ? 1 : 0, pool);
    assert.equal(shardSum(db, "unverifiedHourCount"), 0, pool);
  }
});

test("a retry 11 s late uses the time it commits: by default it gives up, with a wider window it leases from then", async () => {
  // Production default (3 s): the late retry never runs, nothing is counted.
  let t = 0;
  const strictDb = fakeFirestore();
  strictDb.inject(info => { if (info.stage === "before") { t += 11000; throw CLOSED(); } });
  const strict = createSearchStore(strictDb, {...noRetryWait, clock: () => t});
  await assert.rejects(strict.claim(request("late")), {code: 3});
  assert.equal(strictDb.transactions, 1);
  assert.equal([...strictDb.docs.keys()].some(path => path.startsWith("catalogSearchBudgets/")), false);
  assert.equal(strictDb.docs.has("catalogSearchCache/" + request("late").key), false);

  // A 15 s window (tests, the local fixture): the retry commits 11 s later,
  // so the lease runs 10 s from then and the owner's finish still lands.
  t = 0;
  const db = fakeFirestore();
  db.inject(info => { if (info.stage === "before") { t += 11000; throw CLOSED(); } });
  const store = createSearchStore(db, {...noRetryWait, contentionBudgetMs: 15000, clock: () => t});
  const query = request("late");
  const claim = await store.claim(query);
  assert.equal(claim.state, "owner");
  assert.equal(db.transactions, 2);
  assert.equal(db.docs.get("catalogSearchCache/" + query.key).leaseUntil, start + 11000 + 10000);
  assert.equal(shardSum(db, "hourCount"), 1);
  // The handler's clock has moved on 11 s plus the TMDB call.
  assert.equal(await store.finish({...query, token: claim.token, matches: [], now: start + 11000 + 4000}), true);
  assert.deepEqual(await store.claim({...query, now: start + 16000}), {state: "hit", matches: []});
});

test("finish and fail also measure the lease against the time of each attempt", async () => {
  let t = 0;
  const db = fakeFirestore();
  const store = createSearchStore(db, {...noRetryWait, contentionBudgetMs: 15000, clock: () => t});
  const query = request("slow finish");
  const claim = await store.claim(query);
  // The first finish attempt is closed 11 s in; by the retry the lease (10 s)
  // has expired, so the fence refuses the late write.
  db.inject(info => { if (info.stage === "before") { t += 11000; throw CLOSED(); } });
  assert.equal(await store.finish({...query, token: claim.token, matches: []}), false);
});

test("each search transaction runs once in the SDK: 3 attempts in all for ABORTED, 1 for RESOURCE_EXHAUSTED", async () => {
  // A stub that behaves like the SDK: it retries ABORTED and
  // RESOURCE_EXHAUSTED itself, up to `maxAttempts` (default 5, which would
  // give 15 and 5 here).
  for (const [error, expected] of [[coded(10, "ABORTED"), 3], [coded(8, "RESOURCE_EXHAUSTED"), 1]]) {
    const db = fakeFirestore();
    const options = [];
    let bodies = 0;
    db.runTransaction = async (fn, opts) => {
      options.push(opts);
      for (let attempt = 1; ; attempt++) {
        bodies++;
        if (attempt >= (opts?.maxAttempts ?? 5)) throw error;
      }
    };
    await assert.rejects(createSearchStore(db, noRetryWait).claim(request("attempts")), thrown => thrown === error);
    assert.equal(bodies, expected, error.message);
    assert.ok(options.every(opts => opts?.maxAttempts === 1), error.message);
  }
  // finish, fail, release, admitMissing and the breaker trip too.
  const db = fakeFirestore();
  const seen = [];
  const run = db.runTransaction;
  db.runTransaction = (fn, opts) => { seen.push(opts); return run(fn, opts); };
  const store = createSearchStore(db, noRetryWait);
  const query = request("options");
  const {token} = await store.claim(query);
  await store.finish({...query, token, matches: []});
  await store.fail({...query, token});
  await store.release({...query, token});
  await store.tripBreaker({now: start});
  assert.ok(seen.length >= 5 && seen.every(opts => opts?.maxAttempts === 1));
});

test("RESOURCE_EXHAUSTED fails the claim at once instead of waiting on the SDK's backoff", async t => {
  // Fake timers: any real wait (the SDK's 60 s RESOURCE_EXHAUSTED backoff, or
  // a retry sleep) would never fire, so the claim would stay pending.
  t.mock.timers.enable({apis: ["setTimeout"]});
  const db = fakeFirestore();
  const exhausted = coded(8, "RESOURCE_EXHAUSTED");
  let bodies = 0;
  // Like the SDK: back off before each further attempt it's allowed.
  db.runTransaction = async (fn, opts) => {
    for (let attempt = 1; ; attempt++) {
      bodies++;
      if (attempt >= (opts?.maxAttempts ?? 5)) throw exhausted;
      await new Promise(resolve => setTimeout(resolve, 60000));
    }
  };
  const failures = [];
  const store = createSearchStore(db, {retryBudget: null, clock: () => start, onFailure: f => failures.push(f)});
  const pending = store.claim(request("exhausted")).then(() => "resolved", error => error);
  const outcome = await Promise.race([pending, new Promise(resolve => setImmediate(() => resolve("pending")))]);
  assert.equal(outcome, exhausted);
  assert.equal(bodies, 1);
  assert.deepEqual(failures, [{code: 8}]);
});

test("a released lease (after a TMDB rate refusal) lets the next caller claim at once", async () => {
  const {createSearchHandler} = require("../search-catalog");
  const db = fakeFirestore();
  let allow = false;
  let lookups = 0;
  const handler = createSearchHandler({guard: allowAll, store: createSearchStore(db, noRetryWait), now: () => start,
    tmdbLimiter: {acquire: async () => (allow ? {ok: true, release() {}} : {ok: false})},
    searchTMDB: async ({page}) => { lookups++; return {page, results: []}; }});
  const search = async () => {
    const res = searchResponse();
    await handler({method: "POST", headers: {"content-type": "application/json"}, socket: {remoteAddress: "127.0.0.1"},
      body: {query: "busy"}}, res);
    return res;
  };
  assert.equal((await search()).code, 429);
  const entry = db.docs.get("catalogSearchCache/" + hash(JSON.stringify(["busy", "en-US", 1])));
  assert.equal(entry.leaseUntil, undefined);
  assert.equal(entry.retryAt, undefined, "no 5 s backoff after a refusal");
  allow = true;
  const next = await search();
  assert.equal(next.code, 200, "the same key right after is served, not 503");
  assert.equal(lookups, 1);
  // The refused miss stays counted: fail-safe.
  assert.equal(shardSum(db, "hourCount"), 2);
});

test("the per-install hourly cap refuses without writing, and another bucket or the next hour admits", async () => {
  const db = fakeFirestore();
  const store = createSearchStore(db, {...noRetryWait, limits: DEV_SEARCH_LIMITS});
  const mine = (name, now) => ({...request(name, now, "net-" + name), installBucket: "a1a"});
  for (let i = 0; i < DEV_SEARCH_LIMITS.installPerHour; i++) {
    assert.equal((await store.claim(mine("i" + i, start))).state, "owner", "miss " + i);
  }
  const over = mine("over", start);
  const before = structuredClone([...db.docs]);
  assert.deepEqual(await store.claim(over), {state: "limited", reason: "install"});
  assert.deepEqual([...db.docs], before, "a refused claim writes nothing");
  assert.equal(db.docs.get("catalogSearchBudgets/install-a1a").count, DEV_SEARCH_LIMITS.installPerHour);
  assert.equal((await store.claim({...request("other", start, "net-other"), installBucket: "a1b"})).state, "owner");
  assert.equal((await store.claim(mine("next hour", start + HOUR))).state, "owner");
});

test("once every probed shard refuses a pool, the next claims from it cost one read for 5 s", async () => {
  const limits = {...DEV_SEARCH_LIMITS, upstreamPerHour: 40, upstreamPerDay: 400, shards: 2};
  const db = fakeFirestore();
  const window = Math.floor(start / HOUR);
  for (let i = 0; i < 2; i++) {
    db.docs.set("catalogSearchBudgets/upstream-shard-" + i, {hourWindow: window, hourCount: 15, unverifiedHourCount: 5});
  }
  const store = createSearchStore(db, {...noRetryWait, limits});
  const cost = async query => {
    const [reads, transactions] = [db.reads, db.transactions];
    const result = await store.claim(query);
    return {result, reads: db.reads - reads, transactions: db.transactions - transactions};
  };
  // The first refusal probes both shards: 1 plain read, 1 breaker read and
  // 3 reads per probe (cache, network bucket, shard).
  const first = await cost(unverified("u1", start));
  assert.deepEqual(first.result, {state: "limited", reason: "unverified"});
  assert.equal(first.transactions, 2);
  assert.equal(first.reads, 8);
  // Then the same pool is refused for the plain read alone.
  for (const at of [start + 1, start + 4999]) {
    const again = await cost(unverified("u-again-" + at, at));
    assert.deepEqual(again.result, {state: "limited", reason: "unverified"});
    assert.equal(again.transactions, 0);
    assert.equal(again.reads, 1);
  }
  // Another pool still probes, and is admitted (established callers aren't
  // limited by the unverified share).
  const other = await cost(established("e1", 1, start + 10));
  assert.equal(other.result.state, "owner");
  // After 5 s the pool is probed again.
  const later = await cost(unverified("u-later", start + 5000));
  assert.equal(later.result.state, "limited");
  assert.equal(later.transactions, 2);
  // A hit is still served while the pool is remembered as refused.
  db.docs.set("catalogSearchCache/" + unverified("cached", start).key, {matches: [], expiresAt: start + HOUR});
  assert.equal((await store.claim(unverified("cached", start + 5001))).state, "hit");
});

test("a remembered refusal ends with the hour or UTC day that refused it", async () => {
  const limits = {...DEV_SEARCH_LIMITS, upstreamPerHour: 40, upstreamPerDay: 400, shards: 2};
  // Hourly: refused at :59:58, admitted at the top of the next hour.
  const hourly = fakeFirestore();
  const late = start + HOUR - 2000;
  for (let i = 0; i < 2; i++) {
    hourly.docs.set("catalogSearchBudgets/upstream-shard-" + i,
      {hourWindow: Math.floor(late / HOUR), hourCount: 20, dayWindow: Math.floor(late / DAY), dayCount: 20});
  }
  const store = createSearchStore(hourly, {...noRetryWait, limits});
  assert.deepEqual(await store.claim(established("h1", 1, late)), {state: "limited", reason: "upstream"});
  assert.deepEqual(await store.claim(established("h2", 2, late + 1999)), {state: "limited", reason: "upstream"});
  const transactions = hourly.transactions;
  assert.equal((await store.claim(established("h3", 3, start + HOUR))).state, "owner");
  assert.ok(hourly.transactions > transactions);
  // Daily: refused 2 s before midnight UTC, admitted at midnight.
  const daily = fakeFirestore();
  const lateDay = start + DAY - 2000;
  for (let i = 0; i < 2; i++) {
    daily.docs.set("catalogSearchBudgets/upstream-shard-" + i,
      {hourWindow: Math.floor(lateDay / HOUR), hourCount: 0, dayWindow: Math.floor(lateDay / DAY), dayCount: 200});
  }
  const dayStore = createSearchStore(daily, {...noRetryWait, limits});
  assert.deepEqual(await dayStore.claim(established("d1", 1, lateDay)), {state: "limited", reason: "upstreamDay"});
  assert.deepEqual(await dayStore.claim(established("d2", 2, lateDay + 1999)), {state: "limited", reason: "upstreamDay"});
  assert.equal((await dayStore.claim(established("d3", 3, start + DAY))).state, "owner");
});

test("a breaker further out than one opening counts as closed for Search", async () => {
  const db = fakeFirestore();
  db.docs.set(BREAKER, {retryAt: start + DAY});
  assert.equal((await createSearchStore(db, noRetryWait).claim(established("far", 1, start))).state, "owner");
  // Within one opening plus a minute of clock skew it's honoured.
  const near = fakeFirestore();
  near.docs.set(BREAKER, {retryAt: start + SEARCH_LIMITS.breakerMs + 60000});
  assert.deepEqual(await createSearchStore(near, noRetryWait).claim(established("near", 1, start)),
    {state: "limited", reason: "breaker"});
});

test("shared Search storage against the local Firestore emulator", {
  skip: offline ? false : "Set FIRESTORE_EMULATOR_HOST to a loopback Firestore emulator",
}, async t => {
  const projectId = "demo-search-" + randomBytes(5).toString("hex");
  const db = new Firestore({projectId});
  t.after(() => db.terminate());
  // These subtests check exact expiry and lease boundaries against
  // synthetic times. Each write adds the real time its attempt took, so a
  // clock that never moves keeps those boundaries exact (the late-commit case
  // has its own fake-clock test).
  const frozen = {...EMULATOR, clock: () => 0};
  const first = createSearchStore(db, frozen);
  const second = createSearchStore(db, frozen);
  const docs = db.collection("catalogSearchCache");

  await t.test("two independent stores reuse one fill, then respect result and empty expiries", async () => {
    const query = request("severance");
    const [a, b] = await Promise.all([first.claim(query), second.claim({...query, clientKey: hash("second")})]);
    assert.deepEqual([a.state, b.state].sort(), ["owner", "wait"]);
    const token = a.token ?? b.token;
    const matches = [{showID: 95396, name: "Severance"}];
    assert.equal(await first.finish({...query, token, matches}), true);
    assert.deepEqual(await second.claim({...query, now: start + 899999}), {state: "hit", matches});
    const replacement = await second.claim({...query, now: start + 900000});
    assert.equal(replacement.state, "owner");
    assert.equal(await second.finish({...query, token: replacement.token, matches: [], now: start + 900001}), true);
    assert.deepEqual(await first.claim({...query, now: start + 1020000}), {state: "hit", matches: []});
    assert.equal((await first.claim({...query, now: start + 1020001})).state, "owner");
    const doc = (await docs.doc(query.key).get()).data();
    assert.ok(doc.purgeAt.toMillis() > start);
  });

  await t.test("expired ownership fences late writers and failures back off without returning an empty success", async () => {
    const query = request("retry", start + 2 * 3600000);
    const {token} = await first.claim(query);
    const later = {...query, now: query.now + 10001};
    const replacement = await second.claim(later);
    assert.equal(replacement.state, "owner");
    assert.equal(await first.finish({...later, token, matches: []}), false);
    assert.equal(await first.fail({...later, token}), false);
    assert.equal(await second.fail({...later, token: replacement.token}), true);
    assert.deepEqual(await second.claim({...later, now: later.now + 4999}), {state: "unavailable", retryAfterMs: 1});
    assert.equal((await second.claim({...later, now: later.now + 5000})).state, "owner");
  });

  await t.test("network and shared quotas reject excess misses before a new cache document is created", async () => {
    const now = start + 3 * 3600000;
    for (let i = 0; i < SEARCH_LIMITS.networkPerMinute; i++) {
      assert.equal((await first.claim(request("guest-" + i, now))).state, "owner");
    }
    const denied = request("over the minute", now);
    assert.deepEqual(await second.claim(denied), {state: "limited", reason: "network"});
    assert.equal((await docs.doc(denied.key).get()).exists, false);
    // Every shard's unverified share spent: a new network is refused too.
    const window = Math.floor(now / 3600000);
    const unverifiedHour = Math.floor(SEARCH_LIMITS.upstreamPerHour * SEARCH_LIMITS.unverifiedShare);
    for (let i = 0; i < SEARCH_LIMITS.shards; i++) {
      await db.doc("catalogSearchBudgets/upstream-shard-" + i).set({hourWindow: window, hourCount: 20,
        unverifiedHourCount: shardCap(unverifiedHour, i, SEARCH_LIMITS.shards)});
    }
    const overflow = request("pool overflow", now, "another client");
    assert.deepEqual(await second.claim(overflow), {state: "limited", reason: "unverified"});
    assert.equal((await docs.doc(overflow.key).get()).exists, false);
    assert.equal((await db.doc("catalogSearchBudgets/upstream").get()).exists, false);
  });

  await t.test("missing titles join the worker queue once within a six-hour admission budget", async () => {
    const work = db.collection("catalogReadinessWork");
    await work.doc("9").set({dueAt: null, active: "settled"});
    await Promise.all([first.admitMissing([9, 1, 2, 3, 4], start), second.admitMissing([1, 2, 3], start)]);
    assert.deepEqual((await work.doc("9").get()).data(), {dueAt: null, active: "settled"});
    assert.equal((await work.doc("4").get()).exists, false);
    for (const ids of [[4, 5, 6, 7], [8, 10, 11, 12], [13, 14]]) await first.admitMissing(ids, start);
    assert.equal((await work.get()).size, 13); // Includes the previously settled title.
    assert.equal((await work.doc("14").get()).exists, false);
    await second.admitMissing([14], start + 6 * 3600000);
    assert.equal((await work.doc("14").get()).exists, true);
  });

  await t.test("cache, budgets and queue remain inaccessible via the guest client API", async () => {
    const root = "http://" + host + "/v1/projects/" + projectId + "/databases/(default)/documents/";
    for (const path of ["catalogSearchCache/" + hash("severance"), "catalogSearchBudgets/upstream", "catalogReadinessWork/14"]) {
      assert.equal((await fetch(root + path)).status, 403);
      assert.equal((await fetch(root + path, {method: "PATCH", headers: {"Content-Type": "application/json"},
        body: JSON.stringify({fields: {count: {integerValue: "1"}}})})).status, 403);
    }
  });
});

test("two HTTP clients share Severance and see a later Firestore correction", {
  skip: offline ? false : "Requires a loopback Firestore emulator",
  timeout: 60_000, // A request that never reaches the gate fails instead of hanging.
}, async t => {
  const {startSearchFixture} = require("./search-fixture.cjs");
  // Request A takes the lease and is held at the lookup gate. Request B finds
  // the lease and sleeps on the wait path; its first sleep opens the gate and
  // lets A finish before B polls again, so B's next claim is a cache hit.
  let first;
  const waits = [];
  const fixture = await startSearchFixture({holdLookups: true, onWait: async ms => {
    waits.push(ms);
    if (waits.length === 1) {
      fixture.releaseLookups();
      await first;
    }
  }});
  t.after(() => fixture.close());
  const url = "http://127.0.0.1:" + fixture.port + "/demo-search/us-central1/searchCatalog";
  async function search(query) {
    const response = await fetch(url, {method: "POST", headers: {"Content-Type": "application/json"},
      body: JSON.stringify({query, language: "en-US", page: 1})});
    assert.equal(response.status, 200);
    return (await response.json()).cards;
  }
  // Different raw text, so the handler's in-flight join doesn't merge them;
  // both normalise to the same shared cache key.
  first = search(" Severance ");
  first.catch(() => {}); // Asserted below; don't let an early failure go unhandled.
  await fixture.waitForHeldLookup();
  const two = await search("SEVERANCE");
  const one = await first;
  assert.equal(waits.length, 1, "request B slept on the wait path exactly once");
  assert.ok(waits[0] > 0);
  assert.deepEqual(one, two);
  assert.equal(one[0].readiness.label, "2 full seasons");
  assert.equal(fixture.lookups(), 1);
  await fixture.db.doc("shows/95396").update({"readiness.invalidatedAt": new Date()});
  assert.equal((await search("severance"))[0].readiness, undefined);
  assert.equal(fixture.lookups(), 1);
  assert.equal((await search("breaking bad"))[0].readiness.label, "Full series");
  const unknown = (await search("Q"))[0];
  assert.equal(unknown.name, "Q");
  assert.equal(unknown.readiness, undefined);
  assert.ok((await fixture.db.doc("catalogReadinessWork/99001").get()).exists);
});

// Shared catalog size limit (genre-discovery-intake phase 1). Each scenario
// uses its own demo project, because the limit counts whole collections.
test("Search admissions respect the shared catalog size limit in the local Firestore emulator", {
  skip: offline ? false : "Set FIRESTORE_EMULATOR_HOST to a loopback Firestore emulator",
}, async t => {
  const {createSearchHandler} = require("../search-catalog");
  const databases = [];
  t.after(() => Promise.all(databases.map(db => db.terminate())));
  const ids = (from, count) => Array.from({length: count}, (_, i) => from + i);
  async function catalog(workIDs, showIDs = []) {
    const db = new Firestore({projectId: "demo-limit-" + randomBytes(5).toString("hex")});
    databases.push(db);
    const writes = [...workIDs.map(id => ["catalogReadinessWork/" + id, {dueAt: null, active: "settled"}]),
      ...showIDs.map(id => ["shows/" + id, {showID: id, name: "Show " + id}])];
    for (let i = 0; i < writes.length; i += 400) {
      const batch = db.batch();
      for (const [path, data] of writes.slice(i, i + 400)) batch.set(db.doc(path), data);
      await batch.commit();
    }
    return db;
  }
  const work = (db, id) => db.doc("catalogReadinessWork/" + id).get();
  const workSize = async db => (await db.collection("catalogReadinessWork").count().get()).data().count;

  await t.test("at 950 a cold admission creates no work records and spends no budget", async () => {
    const db = await catalog(ids(1, 950));
    const store = createSearchStore(db, {...EMULATOR, admissionThreshold: 950});
    const result = await store.admitMissing(ids(5001, 4), start);
    assert.equal(result.status, "catalog_full");
    assert.equal(result.admitted, 0);
    assert.equal(result.refused, 4);
    assert.equal(await workSize(db), 950);
    assert.equal((await db.doc("catalogSearchBudgets/newTitles").get()).exists, false);
  });

  await t.test("a cold search at 950 still returns its results without an admission warning", async () => {
    const db = await catalog([], ids(1, 950));
    let warnings = 0;
    const handler = createSearchHandler({guard: allowAll, store: createSearchStore(db, {...EMULATOR, admissionThreshold: 950}),
      now: () => start, onAdmissionFailure: () => warnings++,
      searchTMDB: async ({page}) => ({page, total_pages: 1, total_results: 2,
        results: [{id: 7001, name: "Unknown One", overview: ""}, {id: 7002, name: "Unknown Two", overview: ""}]})});
    let status;
    let body;
    const res = {set() {}, status(code) {
      status = code;
      return {json(value) { body = value; }};
    }};
    await handler({method: "POST", headers: {"content-type": "application/json"}, body: {query: "unknown"},
      socket: {remoteAddress: "127.0.0.1"}}, res);
    assert.equal(status, 200);
    assert.deepEqual(body.cards.map(card => [card.showID, card.readiness]), [[7001, undefined], [7002, undefined]]);
    assert.equal(warnings, 0);
    assert.equal(await workSize(db), 0);
  });

  await t.test("at 946 all 4 missing titles are created; at 948 only 2", async () => {
    const roomy = await catalog(ids(1, 946));
    const store = createSearchStore(roomy, {...EMULATOR, admissionThreshold: 950});
    assert.deepEqual(await store.admitMissing(ids(5001, 4), start), {status: "admitted", admitted: 4, refused: 0});
    for (const id of ids(5001, 4)) {
      assert.deepEqual((await work(roomy, id)).data(), {dueAt: new Date(start).toISOString()});
    }
    assert.equal(await workSize(roomy), 950);
    assert.equal((await roomy.doc("catalogSearchBudgets/newTitles").get()).data().count, 4);

    // The larger of the two counts decides, here the shows collection.
    const tight = await catalog(ids(1, 10), ids(1, 948));
    const partial = await createSearchStore(tight, {...EMULATOR, admissionThreshold: 950}).admitMissing(ids(5001, 4), start);
    assert.equal(partial.status, "admitted");
    assert.equal(partial.admitted, 2);
    assert.equal(partial.refused, 2);
    assert.equal(await workSize(tight), 12);
    assert.equal((await tight.doc("catalogSearchBudgets/newTitles").get()).data().count, 2);
  });

  await t.test("titles known only as show documents are not re-admitted under a threshold", async () => {
    const db = await catalog([], [5001]);
    const result = await createSearchStore(db, {...EMULATOR, admissionThreshold: 950}).admitMissing([5001, 5002], start);
    assert.equal(result.admitted, 1);
    assert.equal((await work(db, 5001)).exists, false);
    assert.equal((await work(db, 5002)).exists, true);
  });

  await t.test("with a limit of 0 Search adds nothing, even to an empty catalog, and touches no document", async () => {
    const untouchable = new Proxy({}, {get() { throw new Error("the database was used"); }});
    const store = createSearchStore({collection: () => ({doc: () => ({})}), doc: () => untouchable,
      runTransaction: () => assert.fail("no transaction")}, {...EMULATOR, admissionThreshold: 0});
    assert.deepEqual(await store.admitMissing(ids(5001, 4), start), {status: "disabled", admitted: 0, refused: 4});
    const db = await catalog([]);
    await createSearchStore(db, {...EMULATOR, admissionThreshold: 0}).admitMissing(ids(5001, 4), start);
    assert.equal(await workSize(db), 0);
  });

  await t.test("the 12-per-6h budget still caps admissions when the catalog has room", async () => {
    const db = await catalog(ids(1, 10));
    const store = createSearchStore(db, {...EMULATOR, admissionThreshold: 950});
    const results = [];
    for (const batch of [ids(5001, 4), ids(5005, 4), ids(5009, 4), ids(5013, 4)]) {
      results.push(await store.admitMissing(batch, start));
    }
    assert.deepEqual(results.map(r => r.status), ["admitted", "admitted", "admitted", "budget_exhausted"]);
    assert.equal(await workSize(db), 22);
    for (const id of ids(5013, 4)) assert.equal((await work(db, id)).exists, false);
    // The next window has budget again.
    assert.equal((await store.admitMissing([5013], start + 6 * 3600000)).admitted, 1);
  });

  await t.test("concurrent admissions with room for 4 add at most 4 titles", async () => {
    const db = await catalog(ids(1, 946));
    const a = createSearchStore(db, {...EMULATOR, admissionThreshold: 950});
    const b = createSearchStore(db, {...EMULATOR, admissionThreshold: 950});
    const results = await Promise.all([a.admitMissing(ids(5001, 4), start), b.admitMissing(ids(6001, 4), start)]);
    assert.equal(results.reduce((sum, r) => sum + r.admitted, 0), 4);
    assert.equal(await workSize(db), 950);
  });

  await t.test("a failing count admits nothing and returns quietly", async () => {
    const real = await catalog(ids(1, 10));
    // Only the work collection's aggregate fails; document reads use the real database.
    const db = new Proxy(real, {get(target, key) {
      if (key === "collection") {
        return name => {
          const collection = target.collection(name);
          if (name !== "catalogReadinessWork") return collection;
          return new Proxy(collection, {get(inner, prop) {
            if (prop === "count") return () => { throw new Error("count unavailable"); };
            const value = Reflect.get(inner, prop);
            return typeof value === "function" ? value.bind(inner) : value;
          }});
        };
      }
      const value = Reflect.get(target, key);
      return typeof value === "function" ? value.bind(target) : value;
    }});
    const result = await createSearchStore(db, {...EMULATOR, admissionThreshold: 950}).admitMissing(ids(5001, 4), start);
    assert.equal(result.status, "count_failed");
    assert.equal(result.admitted, 0);
    assert.equal(await workSize(real), 10);
    assert.equal((await real.doc("catalogSearchBudgets/newTitles").get()).exists, false);
  });
});

// ---- Sharded budget, pools and windows (search-budgets spec, AC8-AC12) ------
// Unit tests over the in-memory Firestore; the emulator block below checks
// the same budget under real concurrency.

const HOUR = 3600000;
const DAY = 24 * HOUR;
// Different network and install bucket per miss, so only the global budget
// and the pools decide.
const bucketOf = i => (0x100 + i).toString(16);
const established = (name, i, now) => ({...request(name, now, "net-" + name), installBucket: bucketOf(i)});
const newInstall = (name, i, now) => ({...established(name, i, now), pool: "new"});
const unverified = (name, now) => request(name, now, "net-" + name);
// Start shard i % n for the i-th claim: spreads claims evenly.
function roundRobin(n) {
  let i = 0;
  return () => (i++ % n) / n;
}
const shardDocs = db => [...db.docs].filter(([path]) => path.startsWith("catalogSearchBudgets/upstream-shard-"));
const shardSum = (db, field) => shardDocs(db).reduce((sum, [, data]) => sum + (data[field] ?? 0), 0);

test("shardCap splits a total exactly", () => {
  for (const [total, n] of [[20, 4], [300, 10], [3000, 10], [75, 10], [7, 3], [600, 1], [5, 5]]) {
    const caps = Array.from({length: n}, (_, i) => shardCap(total, i, n));
    assert.equal(caps.reduce((a, b) => a + b, 0), total, total + "/" + n);
    assert.ok(Math.max(...caps) - Math.min(...caps) <= 1);
  }
});

test("AC8: misses spread over shard documents and no single global document", async () => {
  const db = fakeFirestore();
  const store = createSearchStore(db, noRetryWait);
  for (let i = 0; i < 12; i++) assert.equal((await store.claim(established("ac8-" + i, i, start))).state, "owner");
  assert.equal(db.docs.has("catalogSearchBudgets/upstream"), false);
  assert.equal(db.docs.has("catalogSearchBudgets/upstream-new"), false);
  assert.equal(shardSum(db, "hourCount"), 12);
  assert.equal(shardSum(db, "dayCount"), 12);
  assert.ok(shardDocs(db).every(([path]) => /upstream-shard-[0-9]$/.test(path)));
  for (const [, data] of shardDocs(db)) {
    assert.deepEqual(Object.keys(data).sort(), ["dayCount", "dayWindow", "hourCount", "hourWindow", "newDayCount",
      "newHourCount", "unverifiedDayCount", "unverifiedHourCount"]);
  }
});

test("AC8: the start shard is random, never derived from the caller or the query", async () => {
  const picks = [];
  for (const r of [0, 0.15, 0.5, 0.999]) {
    const db = fakeFirestore();
    await createSearchStore(db, {...noRetryWait, random: () => r}).claim(established("same", 1, start));
    picks.push(shardDocs(db).map(([path]) => path.split("-").pop()).join());
  }
  assert.deepEqual(picks, ["0", "1", "5", "9"]);
});

test("AC9: with 20 an hour over 4 shards, claims 1-20 are owners and the 21st is refused", async () => {
  const limits = {...DEV_SEARCH_LIMITS, upstreamPerHour: 20, upstreamPerDay: 100, shards: 4};
  const db = fakeFirestore();
  const store = createSearchStore(db, {...noRetryWait, limits, random: roundRobin(4)});
  for (let i = 0; i < 20; i++) assert.equal((await store.claim(established("ac9-" + i, i, start))).state, "owner", "claim " + i);
  assert.deepEqual(await store.claim(established("ac9-over", 21, start)), {state: "limited", reason: "upstream"});
  assert.equal(shardSum(db, "hourCount"), 20);
  // 30 at once on a fresh hour: never more than 20 owners.
  const later = start + HOUR;
  const results = await Promise.all(Array.from({length: 30}, (_, i) => store.claim(established("ac9c-" + i, i, later))));
  assert.ok(results.filter(r => r.state === "owner").length <= 20);
  assert.ok(results.filter(r => r.state === "owner").length >= 17, "at most 3 probes may refuse near the end");
  assert.ok(results.every(r => r.state === "owner" || (r.state === "limited" && r.reason === "upstream")));
});

test("AC9: a full shard commits nothing and the claim tries at most 3 shards", async () => {
  const limits = {...DEV_SEARCH_LIMITS, upstreamPerHour: 40, upstreamPerDay: 400, shards: 4};
  const db = fakeFirestore();
  const window = Math.floor(start / HOUR);
  for (let i = 0; i < 4; i++) db.docs.set("catalogSearchBudgets/upstream-shard-" + i, {hourWindow: window, hourCount: 10});
  const store = createSearchStore(db, {...noRetryWait, limits, random: () => 0});
  const query = established("all full", 1, start);
  assert.deepEqual(await store.claim(query), {state: "limited", reason: "upstream"});
  assert.equal(db.transactions, 3);
  assert.equal(db.docs.has("catalogSearchCache/" + query.key), false);
  assert.equal(db.docs.has("catalogSearchBudgets/client-" + query.clientKey.slice(0, 3)), false);
  // The fourth shard has room, but random start 0 probes shards 0, 1, 2 only.
  db.docs.set("catalogSearchBudgets/upstream-shard-3", {hourWindow: window, hourCount: 9});
  assert.equal((await store.claim(query)).state, "limited");
  // From start shard 2 the probes reach shard 3.
  assert.equal((await createSearchStore(db, {...noRetryWait, limits, random: () => 0.5}).claim(query)).state, "owner");
});

test("AC10: new installs and unverified callers stop at their 25% while established callers reach the total", async () => {
  const limits = {...DEV_SEARCH_LIMITS, upstreamPerHour: 40, upstreamPerDay: 400, shards: 2};
  const db = fakeFirestore();
  const store = createSearchStore(db, {...noRetryWait, limits});
  for (let i = 0; i < 10; i++) assert.equal((await store.claim(newInstall("n" + i, i, start))).state, "owner", "new " + i);
  assert.deepEqual(await store.claim(newInstall("n-over", 50, start)), {state: "limited", reason: "newInstall"});
  for (let i = 0; i < 10; i++) assert.equal((await store.claim(unverified("u" + i, start))).state, "owner", "unverified " + i);
  assert.deepEqual(await store.claim(unverified("u-over", start)), {state: "limited", reason: "unverified"});
  for (let i = 0; i < 20; i++) {
    assert.equal((await store.claim(established("e" + i, 100 + i, start))).state, "owner", "established " + i);
  }
  assert.deepEqual(await store.claim(established("e-over", 200, start)), {state: "limited", reason: "upstream"});
  assert.equal(shardSum(db, "hourCount"), 40);
  assert.equal(shardSum(db, "newHourCount"), 10);
  assert.equal(shardSum(db, "unverifiedHourCount"), 10);
  assert.equal(shardSum(db, "newDayCount"), 10);
  // The next hour the pools are open again; the day counts carry on.
  assert.equal((await store.claim(newInstall("n-next", 51, start + HOUR))).state, "owner");
  assert.equal(shardSum(db, "dayCount"), 41);
});

test("AC10: established callers may use what the other pools leave", async () => {
  const limits = {...DEV_SEARCH_LIMITS, upstreamPerHour: 40, upstreamPerDay: 400, shards: 2};
  const db = fakeFirestore();
  const store = createSearchStore(db, {...noRetryWait, limits});
  for (let i = 0; i < 40; i++) assert.equal((await store.claim(established("e" + i, i, start))).state, "owner", "established " + i);
  assert.deepEqual(await store.claim(newInstall("n", 99, start)), {state: "limited", reason: "upstream"});
  assert.deepEqual(await store.claim(unverified("u", start)), {state: "limited", reason: "upstream"});
});

test("AC10: a stale window counts as 0", async () => {
  const limits = {...DEV_SEARCH_LIMITS, upstreamPerHour: 40, upstreamPerDay: 400, shards: 2};
  const db = fakeFirestore();
  const hour = Math.floor(start / HOUR);
  const day = Math.floor(start / DAY);
  for (let i = 0; i < 2; i++) {
    db.docs.set("catalogSearchBudgets/upstream-shard-" + i, {hourWindow: hour - 1, hourCount: 20, newHourCount: 5,
      unverifiedHourCount: 5, dayWindow: day - 1, dayCount: 200, newDayCount: 50, unverifiedDayCount: 50});
  }
  const store = createSearchStore(db, {...noRetryWait, limits, random: () => 0});
  assert.equal((await store.claim(newInstall("fresh", 1, start))).state, "owner");
  assert.deepEqual(db.docs.get("catalogSearchBudgets/upstream-shard-0"), {hourWindow: hour, hourCount: 1, newHourCount: 1,
    unverifiedHourCount: 0, dayWindow: day, dayCount: 1, newDayCount: 1, unverifiedDayCount: 0});
  // A network bucket from before the hour fields existed reads them as 0.
  const query = unverified("legacy", start);
  db.docs.set("catalogSearchBudgets/client-" + query.clientKey.slice(0, 3), {window: Math.floor(start / 60000), count: 3});
  assert.equal((await store.claim(query)).state, "owner");
  assert.deepEqual(db.docs.get("catalogSearchBudgets/client-" + query.clientKey.slice(0, 3)),
    {window: Math.floor(start / 60000), count: 4, hourWindow: hour, hourCount: 1});
});

test("AC11: near the day cap the next claim is refused, and the next UTC day admits", async () => {
  const limits = {...DEV_SEARCH_LIMITS, upstreamPerHour: 40, upstreamPerDay: 60, shards: 2};
  const db = fakeFirestore();
  const store = createSearchStore(db, {...noRetryWait, limits});
  const day = Math.floor(start / DAY);
  db.docs.set("catalogSearchBudgets/upstream-shard-0", {dayWindow: day, dayCount: 30});
  db.docs.set("catalogSearchBudgets/upstream-shard-1", {dayWindow: day, dayCount: 29});
  assert.equal((await store.claim(established("last", 1, start))).state, "owner");
  assert.deepEqual(await store.claim(established("over", 2, start + HOUR)), {state: "limited", reason: "upstreamDay"});
  assert.equal((await store.claim(established("tomorrow", 3, start + DAY))).state, "owner");
});

test("AC12: one network is refused at its hourly cap while the global count is still within 20%", async () => {
  const db = fakeFirestore();
  const store = createSearchStore(db, {...noRetryWait, limits: DEV_SEARCH_LIMITS});
  const net = (name, i, now) => ({...request(name, now, "one network"), installBucket: bucketOf(i)});
  // 20 a minute for 6 minutes: 120, the hourly cap.
  for (let minute = 0; minute < 6; minute++) {
    for (let i = 0; i < 20; i++) {
      const n = minute * 20 + i;
      assert.equal((await store.claim(net("h" + n, n, start + minute * 60000))).state, "owner", "miss " + n);
    }
    if (minute === 0) {
      assert.deepEqual(await store.claim(net("minute-over", 999, start)), {state: "limited", reason: "network"});
    }
  }
  assert.deepEqual(await store.claim(net("hour-over", 998, start + 10 * 60000)), {state: "limited", reason: "networkHour"});
  assert.ok(shardSum(db, "hourCount") <= 0.2 * DEV_SEARCH_LIMITS.upstreamPerHour);
  // Another network still gets through, and the next hour this one does too.
  assert.equal((await store.claim(established("elsewhere", 997, start + 10 * 60000))).state, "owner");
  assert.equal((await store.claim(net("next hour", 996, start + HOUR))).state, "owner");
});

for (const [name, profile, cap] of [["production", "bingeable-prod", 135], ["development", "bingeable-b8e5e", 360]]) {
  test(name + ": IPv6 networks inside one /48 stop at " + cap + " searches an hour together, whatever shard they land on", async () => {
    const db = fakeFirestore();
    const {searchLimits: limits} = projectSettings(profile);
    let turn = 0;
    // Each claim starts on the next shard.
    const store = createSearchStore(db, {...noRetryWait, limits, random: () => (turn++ % limits.shards) / limits.shards});
    // Six networks and many installs, so no other limit is reached.
    const caller = (key, i, now, wideBucket = "a48") =>
      ({...request(key, now, "net " + i % 6), wideBucket, installBucket: bucketOf(i)});
    for (let i = 0; i < cap; i++) {
      assert.equal((await store.claim(caller("w" + i, i, start + Math.floor(i / 40) * 60000))).state, "owner", "miss " + i);
    }
    const wide = "catalogSearchBudgets/wide-a48";
    assert.deepEqual(db.docs.get(wide), {window: Math.floor(start / HOUR), count: cap});
    assert.ok(shardDocs(db).length === limits.shards && shardSum(db, "hourCount") === cap);
    const at = start + 20 * 60000;
    const before = structuredClone([...db.docs]);
    const transactions = db.transactions;
    for (let i = 0; i < limits.shards; i++) {
      assert.deepEqual(await store.claim({...caller("over" + i, 900 + i, at), clientKey: hash("unseen " + i)}),
        {state: "limited", reason: "wideHour"});
    }
    // One shard tried per refusal, and nothing counted anywhere.
    assert.equal(db.transactions - transactions, limits.shards);
    assert.deepEqual([...db.docs], before);
    // The refusal is this /48's alone, and ends with the hour.
    assert.equal((await store.claim(caller("other", 1, at, "b48"))).state, "owner");
    assert.equal((await store.claim({...request("four", at, "ipv4"), installBucket: bucketOf(2)})).state, "owner");
    assert.equal((await store.claim(caller("next", 3, start + HOUR))).state, "owner");
    assert.deepEqual(db.docs.get(wide), {window: Math.floor(start / HOUR) + 1, count: 1});
  });
}

test("one IPv6 network still stops at its own hourly limit, without using up its /48's count", async () => {
  const db = fakeFirestore();
  const {searchLimits: limits} = projectSettings("bingeable-prod");
  const store = createSearchStore(db, {...noRetryWait, limits});
  const hourWindow = Math.floor(start / HOUR);
  const caller = (key, client) => ({...request(key, start, client), wideBucket: "c48", installBucket: bucketOf(1)});
  db.docs.set("catalogSearchBudgets/client-" + hash("home").slice(0, 3), {hourWindow, hourCount: limits.networkPerHour - 1});
  db.docs.set("catalogSearchBudgets/wide-c48", {window: hourWindow, count: limits.networkPerHour - 1});
  assert.equal((await store.claim(caller("last", "home"))).state, "owner");
  for (const key of ["over", "over again"]) {
    assert.deepEqual(await store.claim(caller(key, "home")), {state: "limited", reason: "networkHour"});
  }
  assert.equal(db.docs.get("catalogSearchBudgets/wide-c48").count, limits.networkPerHour);
  assert.equal((await store.claim(caller("neighbour", "next door"))).state, "owner");
});

test("the /48 limit counts new, established and unverified searches alike, and costs one read and one write", async () => {
  const {searchLimits: limits} = projectSettings("bingeable-prod");
  const window = Math.floor(start / HOUR);
  for (const caller of [unverified, newInstall, established]) {
    const claim = (key, wideBucket) => {
      const base = caller === unverified ? caller(key, start) : caller(key, 7, start);
      return {...base, ...(wideBucket ? {wideBucket} : {})};
    };
    const cost = async wideBucket => {
      const db = fakeFirestore();
      if (wideBucket) db.docs.set("catalogSearchBudgets/wide-d48", {window, count: 5});
      const documents = db.docs.size;
      const store = createSearchStore(db, {...noRetryWait, limits});
      assert.equal((await store.claim(claim("cost", wideBucket))).state, "owner");
      if (wideBucket) assert.deepEqual(db.docs.get("catalogSearchBudgets/wide-d48"), {window, count: 6});
      else assert.ok(![...db.docs.keys()].some(path => path.includes("/wide-")));
      return [db.reads, db.docs.size - documents];
    };
    const [reads, created] = await cost();
    // The /48's document existed already, so no other document is created.
    assert.deepEqual(await cost("d48"), [reads + 1, created]);
    const db = fakeFirestore();
    db.docs.set("catalogSearchBudgets/wide-d49", {window, count: limits.widePerHour});
    const store = createSearchStore(db, {...noRetryWait, limits});
    assert.deepEqual(await store.claim(claim("full", "d49")), {state: "limited", reason: "wideHour"});
    assert.equal(db.docs.size, 1);
  }
});

test("a full shard counts nothing against the /48, and the claim on the next one counts it once", async () => {
  const db = fakeFirestore();
  const {searchLimits: limits} = projectSettings("bingeable-prod");
  const store = createSearchStore(db, {...noRetryWait, limits, random: () => 0});
  const window = Math.floor(start / HOUR);
  db.docs.set("catalogSearchBudgets/upstream-shard-0", {hourWindow: window, hourCount: limits.upstreamPerHour});
  assert.equal((await store.claim({...established("moved on", 1, start), wideBucket: "e48"})).state, "owner");
  assert.equal(db.transactions, 2);
  assert.deepEqual(db.docs.get("catalogSearchBudgets/wide-e48"), {window, count: 1});
});

test("the store validates its limits and refuses anything above the ceiling", () => {
  const db = fakeFirestore();
  const production = projectSettings("bingeable-prod").searchLimits;
  for (const limits of [SEARCH_LIMITS, DEV_SEARCH_LIMITS, production, {...DEV_SEARCH_LIMITS, upstreamPerHour: 20, shards: 4}]) {
    assert.doesNotThrow(() => createSearchStore(db, {limits}));
  }
  for (const [limits, pattern] of [
    [{...production, upstreamPerHour: 601}, /above the ceiling/],
    [{...production, upstreamPerDay: 5001}, /above the ceiling/],
    [{...production, unverifiedShare: 0.26}, /above the ceiling/],
    [{...DEV_SEARCH_LIMITS, upstreamPerHour: 601}, /above the ceiling/],
    [{...DEV_SEARCH_LIMITS, networkPerMinute: 21}, /above the ceiling/],
    [{...DEV_SEARCH_LIMITS, widePerHour: 361}, /above the ceiling/],
    [{...DEV_SEARCH_LIMITS, newInstallShare: 0.51}, /above the ceiling/],
    [{...DEV_SEARCH_LIMITS, tmdbPerSecond: 3}, /above the ceiling/],
    [{...DEV_SEARCH_LIMITS, installPerHour: 0}, /positive integer/],
    [{...DEV_SEARCH_LIMITS, installPerHour: 1.5}, /positive integer/],
    [{...DEV_SEARCH_LIMITS, upstreamPerDay: "5000"}, /positive integer/],
    [{...DEV_SEARCH_LIMITS, unverifiedShare: -0.1}, /0-1/],
    [{...DEV_SEARCH_LIMITS, unverifiedShare: NaN}, /0-1/],
    [{...DEV_SEARCH_LIMITS, shards: 0}, /shards/],
    [{...DEV_SEARCH_LIMITS, shards: 51}, /shards/],
    [{...DEV_SEARCH_LIMITS, shards: 2.5}, /shards/],
    [{...DEV_SEARCH_LIMITS, upstreamPerHour: 20, shards: 10}, /below the shard count/],
    [{...DEV_SEARCH_LIMITS, breakerMs: 10}, /breakerMs/],
    [{...DEV_SEARCH_LIMITS, breakerMs: 599999}, /breakerMs/],
    [{...DEV_SEARCH_LIMITS, breakerMs: 86400001}, /breakerMs/],
    [{...DEV_SEARCH_LIMITS, extra: 1}, /exactly/],
    [{networkPerMinute: 1}, /exactly/],
    [null, /object/],
  ]) {
    assert.throws(() => createSearchStore(db, {limits}), pattern, JSON.stringify(limits));
  }
});

test("the store refuses to start without a size limit, so a missing one never means unlimited", () => {
  for (const admissionThreshold of [undefined, null, -1, 1.5, Infinity, "950"]) {
    assert.throws(() => createSearchStore(fakeFirestore(), {admissionThreshold}), /admissionThreshold/, String(admissionThreshold));
  }
  assert.throws(() => searchStore.createSearchStore(fakeFirestore()), /admissionThreshold/);
});

test("pools must match the caller: unverified has no install bucket, the others need one", async () => {
  const store = createSearchStore(fakeFirestore(), noRetryWait);
  await assert.rejects(store.claim({...unverified("x", start), pool: "established"}), /pool/);
  await assert.rejects(store.claim({...unverified("x", start), pool: "new"}), /pool/);
  await assert.rejects(store.claim({...established("x", 1, start), pool: "unverified"}), /pool/);
  await assert.rejects(store.claim({...established("x", 1, start), pool: "vip"}), /pool/);
  await assert.rejects(store.claim({...unverified("x", start), clientKey: "not hex"}), /client key/);
  for (const wideBucket of ["ABC", "abcd", "", 7, "2001:db8:1::/48"]) {
    await assert.rejects(store.claim({...unverified("x", start), wideBucket}), /wide bucket/);
  }
  for (const installBucket of ["ABC", "abcd", "", 7]) {
    await assert.rejects(store.claim({...unverified("x", start), installBucket}), /install bucket/);
  }
});

test("AC16: through the handler, Firestore failing after its retries is a 503 with no Retry-After", async () => {
  const {createSearchHandler} = require("../search-catalog");
  const {createRetryBudget} = require("../firestore-retry");
  const run = async (db, storeOptions) => {
    const failures = [];
    const retries = [];
    const handler = createSearchHandler({guard: allowAll, now: () => start, searchTMDB: async () => assert.fail("no TMDB call"),
      store: createSearchStore(db, {...noRetryWait, onFailure: event => failures.push(event.code),
        onRetry: event => retries.push(event.code), ...storeOptions})});
    const res = searchResponse();
    await handler({method: "POST", headers: {"content-type": "application/json"}, socket: {remoteAddress: "127.0.0.1"},
      body: {query: "outage"}}, res);
    return {res, failures, retries};
  };
  // Three transient failures: three attempts, then 503.
  const down = fakeFirestore();
  for (let i = 0; i < 3; i++) down.inject(onceAt("before", coded(14)));
  const outage = await run(down);
  assert.equal(outage.res.code, 503);
  assert.deepEqual(outage.res.body, {error: "Search temporarily unavailable"});
  assert.equal(outage.res.headers["Retry-After"], undefined);
  assert.equal(down.transactions, 3);
  assert.deepEqual(outage.retries, [14, 14]);
  assert.deepEqual(outage.failures, [14]);
  // With the instance's retry budget spent, the first transient error is final.
  let now = 0;
  const budget = createRetryBudget({perSecond: 10, clock: () => now});
  while (budget.take());
  const spent = fakeFirestore();
  spent.inject(onceAt("before", coded(10)));
  const fast = await run(spent, {retryBudget: budget});
  assert.equal(fast.res.code, 503);
  assert.equal(fast.res.headers["Retry-After"], undefined);
  assert.equal(spent.transactions, 1, "no retry without budget");
  assert.deepEqual(fast.retries, []);
  // A non-transient error isn't retried either, and is still a plain 503.
  const fatal = fakeFirestore();
  fatal.inject(onceAt("before", coded(8, "RESOURCE_EXHAUSTED")));
  const exhausted = await run(fatal);
  assert.equal(exhausted.res.code, 503);
  assert.equal(fatal.transactions, 1);
  assert.deepEqual(exhausted.failures, [8]);
});

// ---- Shared TMDB breaker (AC15) ---------------------------------------------

const BREAKER = "catalogDetailBudgets/breaker";
const {createShowDetailStore, BREAKER_MS} = require("../show-detail-store");

function searchResponse() {
  return {headers: {}, set(k, v) { this.headers[k] = v; }, status(code) { this.code = code; return this; },
    json(body) { this.body = body; }};
}

test("AC15: one TMDB 429 opens the shared breaker; the next miss is refused without TMDB while hits are served", async () => {
  const {createSearchHandler, createTMDBSearch} = require("../search-catalog");
  const db = fakeFirestore();
  let t = start;
  let status = 429;
  const fetches = [];
  const searchTMDB = createTMDBSearch({apiKey: "offline", fetchImpl: async url => {
    fetches.push(url.searchParams.get("query"));
    return status === 200 ? new Response(JSON.stringify({page: 1, results: []})) : new Response("{}", {status});
  }});
  const handler = createSearchHandler({guard: allowAll, store: createSearchStore(db, noRetryWait), now: () => t, searchTMDB});
  const search = async query => {
    const res = searchResponse();
    await handler({method: "POST", headers: {"content-type": "application/json"}, socket: {remoteAddress: "127.0.0.1"},
      body: {query}}, res);
    return res;
  };
  // A cached answer, to show hits still work while the breaker is open.
  db.docs.set("catalogSearchCache/" + hash(JSON.stringify(["cached", "en-US", 1])), {matches: [], expiresAt: start + DAY});

  const first = await search("first");
  assert.equal(first.code, 429);
  assert.deepEqual(db.docs.get(BREAKER), {retryAt: start + SEARCH_LIMITS.breakerMs});
  // Its lease was released with no backoff (a refusal isn't the page's fault).
  const firstEntry = db.docs.get("catalogSearchCache/" + hash(JSON.stringify(["first", "en-US", 1])));
  assert.equal(firstEntry.leaseUntil, undefined);
  assert.equal(firstEntry.retryAt, undefined);

  status = 200;
  t = start + 1000;
  const refused = await search("second");
  assert.equal(refused.code, 429);
  assert.deepEqual(refused.body, {error: "Search limit reached"});
  assert.deepEqual(fetches, ["first"], "TMDB isn't called while the breaker is open");
  assert.equal(db.docs.has("catalogSearchCache/" + hash(JSON.stringify(["second", "en-US", 1]))), false);
  assert.equal((await search("cached")).code, 200);

  // Once it closes, misses reach TMDB again.
  t = start + SEARCH_LIMITS.breakerMs;
  assert.equal((await search("second")).code, 200);
  assert.deepEqual(fetches, ["first", "second"]);
});

test("AC15: a breaker written by Show Detail is honoured by Search, and the reverse", async () => {
  const db = fakeFirestore();
  await createShowDetailStore(db).tripBreaker({now: start});
  assert.deepEqual(db.docs.get(BREAKER), {retryAt: start + BREAKER_MS});
  const search = createSearchStore(db, noRetryWait);
  assert.deepEqual(await search.claim(established("during", 1, start + BREAKER_MS - 1)), {state: "limited", reason: "breaker"});
  assert.equal(shardDocs(db).length, 0, "a refused miss spends no budget");
  assert.equal((await search.claim(established("after", 2, start + BREAKER_MS))).state, "owner");
  // Search's trip lands in the same document and never shortens a longer one.
  await search.tripBreaker({now: start + BREAKER_MS});
  assert.deepEqual(db.docs.get(BREAKER), {retryAt: start + 2 * BREAKER_MS});
  await search.tripBreaker({now: start});
  assert.deepEqual(db.docs.get(BREAKER), {retryAt: start + 2 * BREAKER_MS});
  // A malformed breaker document counts as closed.
  const other = fakeFirestore();
  other.docs.set(BREAKER, {retryAt: "soon"});
  assert.equal((await createSearchStore(other, noRetryWait).claim(established("odd", 3, start))).state, "owner");
});

// The same budget in the emulator, under real concurrency. Each scenario gets
// its own demo project, because the budgets are global documents.
test("Search shards against the local Firestore emulator", {
  skip: offline ? false : "Set FIRESTORE_EMULATOR_HOST to a loopback Firestore emulator",
}, async t => {
  const databases = [];
  t.after(() => Promise.all(databases.map(db => db.terminate())));
  const fresh = () => {
    const db = new Firestore({projectId: "demo-search-shards-" + randomBytes(5).toString("hex")});
    databases.push(db);
    return db;
  };
  const budgets = async db => (await db.collection("catalogSearchBudgets").get()).docs;

  await t.test("AC8: 12 misses leave no upstream document and shard counts that add up to 12", async () => {
    const db = fresh();
    const store = createSearchStore(db, EMULATOR);
    for (let i = 0; i < 12; i++) assert.equal((await store.claim(established("e8-" + i, i, start))).state, "owner");
    const docs = await budgets(db);
    assert.equal(docs.some(doc => doc.id === "upstream" || doc.id === "upstream-new"), false);
    const shards = docs.filter(doc => doc.id.startsWith("upstream-shard-"));
    assert.equal(shards.reduce((sum, doc) => sum + doc.data().hourCount, 0), 12);
  });

  await t.test("AC9: 50 concurrent claims with one miss left admit at most one", async () => {
    const db = fresh();
    const limits = {...DEV_SEARCH_LIMITS, upstreamPerHour: 20, upstreamPerDay: 100, shards: 4};
    const window = Math.floor(start / HOUR);
    for (let i = 0; i < 4; i++) {
      await db.doc("catalogSearchBudgets/upstream-shard-" + i).set({hourWindow: window,
        hourCount: shardCap(20, i, 4) - (i === 2 ? 1 : 0)});
    }
    const store = createSearchStore(db, {...EMULATOR, limits});
    const settled = await Promise.allSettled(Array.from({length: 50}, (_, i) => store.claim(established("c" + i, i, start))));
    const owners = settled.filter(r => r.status === "fulfilled" && r.value.state === "owner");
    assert.ok(owners.length <= 1, owners.length + " owners");
    for (const r of settled) {
      if (r.status === "fulfilled") {
        assert.ok(["owner", "limited"].includes(r.value.state), r.value.state);
        if (r.value.state === "limited") assert.equal(r.value.reason, "upstream");
      } else {
        // 50 writers queue on the one shard with room. In the emulator some
        // lose their lock waits past the retry window (measured: none in most
        // runs, 30-40 in about 1 run in 4); that's a 503, never an overshoot.
        // Anything else is a bug.
        assert.ok(isTransientFirestoreError(r.reason), "unexpected rejection: " + (r.reason?.code ?? r.reason?.message));
      }
    }
    const shards = (await budgets(db)).filter(doc => doc.id.startsWith("upstream-shard-"));
    assert.ok(shards.reduce((sum, doc) => sum + doc.data().hourCount, 0) <= 20);
  });

  await t.test("AC15: Search and Show Detail share one TMDB breaker document", async () => {
    const db = fresh();
    const detail = createShowDetailStore(db);
    const search = createSearchStore(db, EMULATOR);
    await detail.tripBreaker({now: start});
    assert.deepEqual(await search.claim(established("held", 1, start + 1000)), {state: "limited", reason: "breaker"});
    // The other way: Search trips it, and Show Detail refuses its next miss.
    const db2 = fresh();
    await createSearchStore(db2, EMULATOR).tripBreaker({now: start});
    const refused = await createShowDetailStore(db2).claim({requests: [{key: hash("detail"), fresh: () => false}],
      peerBucket: "abc", now: start + 1000});
    assert.equal(refused.state, "limited");
    assert.equal(refused.reason, "breaker");
  });

  await t.test("AC9: 10 concurrent claims under the cap succeed without contention errors", async () => {
    const db = fresh();
    const store = createSearchStore(db, EMULATOR);
    const results = await Promise.all(Array.from({length: 10}, (_, i) => store.claim(established("ok" + i, i, start))));
    assert.ok(results.every(r => r.state === "owner"));
  });
});

// ---- Per-show caption lease (CATALOG_SHOW_EVIDENCE) -------------------------

const SHOW_T = "2026-12-05T00:00:00.000Z";
// A stored show last refreshed at SHOW_T: idle and ongoing, so its lease is 9 days.
function evidenceShow(id, fields = {}) {
  return {showID: id, name: "Stored " + id, seasonCount: 3, status: "returning", genres: [{id: 18, name: "Drama"}],
    readinessV2: {ruleVersion: 2, fullSeasons: [1], seasonProofs: [{seasonNumber: 1, observedAt: SHOW_T}],
      lifecycle: "ongoing", verifiedAt: SHOW_T, sourceObservedAt: SHOW_T, expiresAt: null, verifiedSeasonCount: 1,
      fullSeries: false, watchThroughSeason: 1, fullSeasonCount: null, label: "Season 1 complete"}, ...fields};
}
// The list state the old fence hides captions for, and a show the list named.
function listedCatalog(db, publishedAt, show = evidenceShow(1)) {
  db.docs.set("shows/1", show);
  db.docs.set("catalogReadinessWork/1", {active: {proofVersion: 2}, window: {startDate: "2026-12-04", endDate: "2026-12-04"}});
  db.docs.set("catalogJobs/sixHour", {feedCurrent: false,
    lastChangeGap: {from: "2026-12-04", through: "2026-12-05", observedThrough: new Date(publishedAt).toISOString()}});
}
async function searchCards(db, options, now, query = "stored") {
  const {createSearchHandler} = require("../search-catalog");
  db.docs.set("catalogSearchCache/" + hash(JSON.stringify([query, "en-US", 1])),
    {matches: [{showID: 1, name: "Localized"}], expiresAt: now + 1});
  const res = searchResponse();
  await createSearchHandler({guard: allowAll, store: createSearchStore(db, {...noRetryWait, ...options}), now: () => now,
    searchTMDB: async () => assert.fail("a hit calls TMDB")})({method: "POST",
    headers: {"content-type": "application/json"}, socket: {remoteAddress: "127.0.0.1"}, body: {query}}, res);
  assert.equal(res.code, 200);
  return res;
}

test("AC3: with the switch on, Search shows the caption of a listed show refreshed inside its lease", async () => {
  const now = Date.parse(SHOW_T) + 10 * 3600000;
  const off = fakeFirestore();
  listedCatalog(off, now);
  assert.equal((await searchCards(off, {}, now)).body.cards[0].readinessV2, null);
  assert.equal((await searchCards(off, {showEvidence: false}, now)).body.cards[0].readinessV2, null);
  const on = fakeFirestore();
  listedCatalog(on, now);
  const res = await searchCards(on, {showEvidence: true}, now);
  const card = res.body.cards[0];
  assert.equal(card.name, "Localized");
  assert.equal(card.readinessV2.label, "Season 1 complete");
  assert.equal(card.readinessV2.expiresAt, new Date(now + 48 * 3600000).toISOString());
  // One millisecond before the 9-day lease ends the caption ends with it; at its end there is none.
  const leaseEnd = Date.parse(SHOW_T) + 9 * DAY;
  assert.equal((await searchCards(on, {showEvidence: true}, leaseEnd - 1)).body.cards[0].readinessV2.expiresAt,
    new Date(leaseEnd).toISOString());
  assert.equal((await searchCards(on, {showEvidence: true}, leaseEnd)).body.cards[0].readinessV2, null);
});

test("AC26: Search works the lease out from the stored row, and never puts it in a response", async () => {
  const db = fakeFirestore();
  // Airing when stored (last aired the day before its refresh): a 48 h lease.
  const stored = evidenceShow(1, {lastAirDate: new Date(Date.parse(SHOW_T) - DAY)});
  const now = Date.parse(SHOW_T) + 3 * DAY;
  listedCatalog(db, now, stored);
  const store = createSearchStore(db, {...noRetryWait, showEvidence: true});
  const [row] = await store.readShows([1]);
  assert.equal(row.servingContext.freshUntil, Date.parse(SHOW_T) + 2 * DAY);
  assert.equal(row.servingContext.blocked, false);
  // Without the switch the context has no lease at all.
  const [plain] = await createSearchStore(db, noRetryWait).readShows([1]);
  assert.deepEqual(Object.keys(plain.servingContext), ["blocked", "invalidBefore", "assuredThrough"]);
  // Three days on the lease is over, whatever the merged search row looks like.
  const res = await searchCards(db, {showEvidence: true}, now);
  assert.equal(res.body.cards[0].readinessV2, null);
  const inside = await searchCards(db, {showEvidence: true}, Date.parse(SHOW_T) + DAY);
  assert.equal(inside.body.cards[0].readinessV2.expiresAt, new Date(Date.parse(SHOW_T) + 2 * DAY).toISOString());
  for (const body of [res.body, inside.body]) {
    const text = JSON.stringify(body);
    assert.ok(!text.includes("freshUntil") && !text.includes("servingContext"), text);
  }
});

test("AC2: the search store takes showEvidence as a boolean only", () => {
  const db = fakeFirestore();
  for (const showEvidence of [true, false, undefined]) assert.doesNotThrow(() => createSearchStore(db, {showEvidence}));
  for (const showEvidence of ["true", 1, null, {}]) {
    assert.throws(() => createSearchStore(db, {showEvidence}), /showEvidence must be a boolean/);
  }
});

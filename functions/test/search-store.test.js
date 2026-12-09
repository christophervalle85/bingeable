"use strict";

const assert = require("node:assert/strict");
const {createHash, randomBytes} = require("node:crypto");
const test = require("node:test");
const {allowAll} = require("./guard-fixture.cjs");
const {Firestore} = require("firebase-admin/firestore");
const {createSearchStore, LIMITS, NEW_INSTALL_LIMIT} = require("../search-store");

const host = process.env.FIRESTORE_EMULATOR_HOST;
const offline = /^127\.0\.0\.1:\d+$/.test(host ?? "");
const hash = text => createHash("sha256").update(text).digest("hex");
const start = Date.UTC(2026, 0, 1);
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
  for (const [path, data] of counters) {
    for (const [field, value] of Object.entries(data)) {
      if (/count$/i.test(field)) assert.equal(value, 1, path + " " + field);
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

test("shared Search storage against the local Firestore emulator", {
  skip: offline ? false : "Set FIRESTORE_EMULATOR_HOST to a loopback Firestore emulator",
}, async t => {
  const projectId = "demo-search-" + randomBytes(5).toString("hex");
  const db = new Firestore({projectId});
  t.after(() => db.terminate());
  const first = createSearchStore(db);
  const second = createSearchStore(db);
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
    assert.deepEqual(await second.claim({...later, now: later.now + 4999}), {state: "unavailable"});
    assert.equal((await second.claim({...later, now: later.now + 5000})).state, "owner");
  });

  await t.test("client and shared quotas reject excess misses before a new cache document is created", async () => {
    const now = start + 3 * 3600000;
    for (let i = 0; i < 6; i++) assert.equal((await first.claim(request("guest-" + i, now))).state, "owner");
    const denied = request("seventh", now);
    assert.equal((await second.claim(denied)).state, "limited");
    assert.equal((await docs.doc(denied.key).get()).exists, false);
    await db.doc("catalogSearchBudgets/upstream").set({window: Math.floor(now / 3600000), count: 99});
    const overflow = request("global overflow", now, "another client");
    assert.equal((await first.claim(request("hundredth", now, "another client"))).state, "owner");
    assert.equal((await second.claim(overflow)).state, "limited");
    assert.equal((await docs.doc(overflow.key).get()).exists, false);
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
    const store = createSearchStore(db, {admissionThreshold: 950});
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
    const handler = createSearchHandler({guard: allowAll, store: createSearchStore(db, {admissionThreshold: 950}),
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
    const store = createSearchStore(roomy, {admissionThreshold: 950});
    assert.deepEqual(await store.admitMissing(ids(5001, 4), start), {status: "admitted", admitted: 4, refused: 0});
    for (const id of ids(5001, 4)) {
      assert.deepEqual((await work(roomy, id)).data(), {dueAt: new Date(start).toISOString()});
    }
    assert.equal(await workSize(roomy), 950);
    assert.equal((await roomy.doc("catalogSearchBudgets/newTitles").get()).data().count, 4);

    // The larger of the two counts decides, here the shows collection.
    const tight = await catalog(ids(1, 10), ids(1, 948));
    const partial = await createSearchStore(tight, {admissionThreshold: 950}).admitMissing(ids(5001, 4), start);
    assert.equal(partial.status, "admitted");
    assert.equal(partial.admitted, 2);
    assert.equal(partial.refused, 2);
    assert.equal(await workSize(tight), 12);
    assert.equal((await tight.doc("catalogSearchBudgets/newTitles").get()).data().count, 2);
  });

  await t.test("titles known only as show documents are not re-admitted under a threshold", async () => {
    const db = await catalog([], [5001]);
    const result = await createSearchStore(db, {admissionThreshold: 950}).admitMissing([5001, 5002], start);
    assert.equal(result.admitted, 1);
    assert.equal((await work(db, 5001)).exists, false);
    assert.equal((await work(db, 5002)).exists, true);
  });

  await t.test("without a threshold Search admits above any size, as before", async () => {
    const db = await catalog(ids(1, 960));
    const store = createSearchStore(db);
    await store.admitMissing([...ids(5001, 4), 5], start);
    for (const id of ids(5001, 4)) assert.equal((await work(db, id)).exists, true);
    assert.deepEqual((await work(db, 5)).data(), {dueAt: null, active: "settled"});
    assert.equal(await workSize(db), 964);
  });

  await t.test("the 12-per-6h budget still caps admissions when the catalog has room", async () => {
    const db = await catalog(ids(1, 10));
    const store = createSearchStore(db, {admissionThreshold: 950});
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
    const a = createSearchStore(db, {admissionThreshold: 950});
    const b = createSearchStore(db, {admissionThreshold: 950});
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
    const result = await createSearchStore(db, {admissionThreshold: 950}).admitMissing(ids(5001, 4), start);
    assert.equal(result.status, "count_failed");
    assert.equal(result.admitted, 0);
    assert.equal(await workSize(real), 10);
    assert.equal((await real.doc("catalogSearchBudgets/newTitles").get()).exists, false);
  });
});

// Spec Layer 3: per-install miss caps and the new-install pool. Each scenario
// gets its own demo project, because the budgets are global documents.
test("Search install buckets and the new-install pool against the local Firestore emulator", {
  skip: offline ? false : "Set FIRESTORE_EMULATOR_HOST to a loopback Firestore emulator",
}, async t => {
  const databases = [];
  t.after(() => Promise.all(databases.map(db => db.terminate())));
  const fresh = () => {
    const db = new Firestore({projectId: "demo-search-pool-" + randomBytes(5).toString("hex")});
    databases.push(db);
    return {db, store: createSearchStore(db), budgets: db.collection("catalogSearchBudgets"),
      docs: db.collection("catalogSearchCache")};
  };
  const HOUR = 3600000;
  const count = async (budgets, name) => (await budgets.doc(name).get()).data()?.count;
  // A different network per miss, so the 6-per-minute client bucket stays out of the way.
  const miss = (name, now, extra = {}) => ({...request(name, now, "net-" + name), ...extra});

  await t.test("the per-install cap refuses the 11th miss in an hour and writes nothing", async () => {
    const {store, budgets, docs} = fresh();
    const now = start + HOUR;
    for (let i = 0; i < LIMITS.installPerHour; i++) {
      assert.equal((await store.claim(miss("i" + i, now, {installBucket: "a1a"}))).state, "owner", "miss " + i);
    }
    const over = miss("i-over", now, {installBucket: "a1a"});
    assert.deepEqual(await store.claim(over), {state: "limited", reason: "install"});
    assert.equal((await docs.doc(over.key).get()).exists, false);
    assert.equal(await count(budgets, "install-a1a"), LIMITS.installPerHour);
    assert.equal(await count(budgets, "upstream"), LIMITS.installPerHour);
    assert.equal((await store.claim(miss("other", now, {installBucket: "a1b"}))).state, "owner");
    assert.equal((await store.claim(miss("unverified", now))).state, "owner");
    assert.equal((await store.claim(miss("next-hour", now + HOUR, {installBucket: "a1a"}))).state, "owner");
  });

  await t.test("new installs stop at 25 an hour while established installs can reach the total of 100 (AC5)", async () => {
    const {store, budgets} = fresh();
    const now = start + 2 * HOUR;
    // Many distinct new installs: only 25 of their misses are admitted.
    for (let i = 0; i < NEW_INSTALL_LIMIT; i++) {
      const installBucket = i.toString(16).padStart(3, "0");
      assert.equal((await store.claim(miss("n" + i, now, {installBucket, pool: "new"}))).state, "owner", "new " + i);
    }
    assert.deepEqual(await store.claim(miss("n-over", now, {installBucket: "fff", pool: "new"})),
      {state: "limited", reason: "newInstall"});
    assert.equal(await count(budgets, "upstream-new"), NEW_INSTALL_LIMIT);
    // Established installs still get the rest of the hour: 75 more misses.
    for (let i = 0; i < LIMITS.upstreamPerHour - NEW_INSTALL_LIMIT; i++) {
      const installBucket = (0x800 + i).toString(16);
      assert.equal((await store.claim(miss("e" + i, now, {installBucket}))).state, "owner", "established " + i);
    }
    assert.equal(await count(budgets, "upstream"), LIMITS.upstreamPerHour);
    assert.deepEqual(await store.claim(miss("e-over", now, {installBucket: "eee"})), {state: "limited", reason: "upstream"});
    // The next hour the new-install share is back.
    assert.equal((await store.claim(miss("n-next", now + HOUR, {installBucket: "fff", pool: "new"}))).state, "owner");
    assert.deepEqual((await budgets.doc("upstream-new").get()).data(), {window: Math.floor((now + HOUR) / HOUR), count: 1});
  });

  await t.test("established installs may use the unused new-install share, up to the total", async () => {
    const {store, budgets} = fresh();
    const now = start + 3 * HOUR;
    const window = Math.floor(now / HOUR);
    // 99 established misses so far, none from new installs: the 100th is admitted.
    await budgets.doc("upstream").set({window, count: LIMITS.upstreamPerHour - 1});
    assert.equal((await store.claim(miss("est-100", now))).state, "owner");
    assert.equal(await count(budgets, "upstream-new"), undefined);
    assert.deepEqual(await store.claim(miss("est-101", now)), {state: "limited", reason: "upstream"});
    // Once the total is spent, new installs are refused too, whatever their share.
    assert.deepEqual(await store.claim(miss("new-after", now, {installBucket: "c0c", pool: "new"})),
      {state: "limited", reason: "upstream"});
  });

  await t.test("a new-install counter left from an earlier hour counts as empty", async () => {
    const {store, budgets} = fresh();
    const now = start + 4 * HOUR;
    const window = Math.floor(now / HOUR);
    await budgets.doc("upstream-new").set({window: window - 1, count: NEW_INSTALL_LIMIT});
    await budgets.doc("upstream").set({window, count: 1});
    assert.equal((await store.claim(miss("new-2", now, {installBucket: "c0d", pool: "new"}))).state, "owner");
    assert.deepEqual((await budgets.doc("upstream-new").get()).data(), {window, count: 1});
  });

  await t.test("malformed client keys, install buckets and pools are rejected", async () => {
    const {store} = fresh();
    await assert.rejects(store.claim({...miss("x", start), clientKey: "not hex"}), /client key/);
    await assert.rejects(store.claim({...miss("x", start), clientKey: undefined}), /client key/);
    for (const installBucket of ["ABC", "abcd", "", 7]) {
      await assert.rejects(store.claim(miss("x", start, {installBucket})), /install bucket/);
    }
    await assert.rejects(store.claim(miss("x", start, {pool: "vip"})), /pool/);
  });
});

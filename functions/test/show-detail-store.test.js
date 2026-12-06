"use strict";

const assert = require("node:assert/strict");
const {createHash, randomBytes} = require("node:crypto");
const test = require("node:test");
const {Firestore} = require("firebase-admin/firestore");
const {createShowDetailStore, LIMITS, LEASE_MS, BREAKER_MS, PURGE_AFTER} = require("../show-detail-store");
const {createShowDetailHandler, detailKey} = require("../show-detail");

const host = process.env.FIRESTORE_EMULATOR_HOST;
const offline = /^127\.0\.0\.1:\d+$/.test(host ?? "");
const hash = text => createHash("sha256").update(text).digest("hex");
// Midnight UTC; every offset below stays clear of the 11:55-12:15 worker window.
const start = Date.parse("2026-12-05T00:00:00Z");
const MINUTE = 60000;
const always = () => true;
const claimOf = (name, now = start, peerBucket = "abc") =>
  ({requests: [{key: hash(name), fresh: always}], peerBucket, now});
const fields = (now, extra = {}) => ({v: 1, payload: {id: 1}, fetchedAt: now, expiresAt: now + 3600000, ...extra});

test("Show Detail storage against the local Firestore emulator", {
  skip: offline ? false : "Set FIRESTORE_EMULATOR_HOST to a loopback Firestore emulator",
}, async t => {
  const projectId = "demo-detail-" + randomBytes(5).toString("hex");
  const db = new Firestore({projectId});
  t.after(() => db.terminate());
  const first = createShowDetailStore(db);
  const second = createShowDetailStore(db);
  const docs = db.collection("catalogDetailCache");
  const budgets = db.collection("catalogDetailBudgets");
  const resetBudgets = async () => {
    for (const doc of (await budgets.get()).docs) await doc.ref.delete();
  };
  // A failed subtest must not leave counters or a breaker behind for the next.
  t.afterEach(resetBudgets);

  await t.test("two stores coalesce one miss, then share the hit", async () => {
    const claim = claimOf("detail:1399:en-US");
    const [a, b] = await Promise.all([first.claim(claim), second.claim({...claim, peerBucket: "def"})]);
    assert.deepEqual([a.state, b.state].sort(), ["owner", "wait"]);
    const owner = a.state === "owner" ? a : b;
    const key = claim.requests[0].key;
    assert.deepEqual(owner.owned, [key]);
    assert.deepEqual(await first.finish({token: owner.token, writes: [{key, fields: fields(start)}], now: start + 1}), [key]);
    const hit = await second.claim({...claim, now: start + 2});
    assert.equal(hit.state, "hit");
    assert.deepEqual(hit.entries.get(key).payload, {id: 1});
    const stored = (await docs.doc(key).get()).data();
    assert.equal(stored.purgeAt.toMillis(), start + 1 + 7 * 24 * 3600000);
    assert.equal(stored.token, undefined);
    // Hits are free.
    assert.equal((await budgets.doc("hour").get()).data().count, 1);
    await resetBudgets();
  });

  await t.test("the lease fences late writers, and a failure keeps the old payload for stale serving", async () => {
    const claim = claimOf("detail:2:en-US", start + 2 * 3600000);
    const key = claim.requests[0].key;
    const seeded = await first.claim(claim);
    await first.finish({token: seeded.token, writes: [{key, fields: fields(claim.now, {expiresAt: claim.now + 1})}], now: claim.now});
    const expired = {...claim, now: claim.now + 10};
    const {token} = await first.claim(expired);
    const later = {...claim, now: expired.now + LEASE_MS + 1};
    const replacement = await second.claim(later);
    assert.equal(replacement.state, "owner");
    assert.deepEqual(replacement.entries.get(key).payload, {id: 1});
    assert.deepEqual(await first.finish({token, writes: [{key, fields: fields(later.now)}], now: later.now}), []);
    assert.equal(await first.fail({token, keys: [key], now: later.now}), 0);
    assert.equal(await second.fail({token: replacement.token, keys: [key], now: later.now}), 1);
    const backedOff = await second.claim({...later, now: later.now + 4999});
    assert.equal(backedOff.state, "unavailable");
    assert.deepEqual(backedOff.entries.get(key).payload, {id: 1});
    assert.equal((await second.claim({...later, now: later.now + 5000})).state, "owner");
    await resetBudgets();
  });

  await t.test("a batch claims only the keys that need a fetch, and each write touches its own entry", async () => {
    const now = start + 3 * 3600000;
    const keys = ["s1", "s2", "s3"].map(hash);
    const seed = await first.claim({requests: [{key: keys[0], fresh: always}], peerBucket: "abc", now});
    await first.finish({token: seed.token, writes: [{key: keys[0], fields: fields(now)}], now});
    const batch = await second.claim({requests: keys.map(key => ({key, fresh: always})), peerBucket: "abc", now: now + 1});
    assert.equal(batch.state, "owner");
    assert.deepEqual(batch.owned, keys.slice(1));
    const stale = {key: keys[0], fields: fields(now + 1, {payload: {id: "overwrite"}})};
    const written = await second.finish({token: batch.token, now: now + 2,
      writes: [stale, ...keys.slice(1).map(key => ({key, fields: fields(now + 2)}))]});
    assert.deepEqual(written, keys.slice(1));
    assert.deepEqual((await docs.doc(keys[0]).get()).data().payload, {id: 1});
    // A predicate that rejects the entry turns a hit into a miss.
    const invalidated = await first.claim({requests: [{key: keys[0], fresh: () => false}], peerBucket: "abc", now: now + 3});
    assert.equal(invalidated.state, "owner");
    await resetBudgets();
  });

  await t.test("the per-peer minute limit refuses the 61st miss and writes nothing", async () => {
    const now = start + 4 * 3600000;
    for (let i = 0; i < LIMITS.peerPerMinute; i++) {
      // Spread across seconds so the burst limit stays out of the way.
      const at = now + Math.floor(i / LIMITS.perSecond) * 1000;
      assert.equal((await first.claim(claimOf("peer-" + i, at, "0f0"))).state, "owner", "miss " + i);
    }
    const refused = claimOf("peer-over", now + 12000, "0f0");
    const result = await second.claim(refused);
    assert.deepEqual(result, {state: "limited", reason: "peer", retryAfterMs: MINUTE - 12000});
    assert.equal((await docs.doc(refused.requests[0].key).get()).exists, false);
    assert.equal((await budgets.doc("hour").get()).data().count, LIMITS.peerPerMinute);
    assert.equal((await second.claim(claimOf("other-peer", now + 12000, "0f1"))).state, "owner");
    assert.equal((await second.claim(claimOf("peer-later", now + MINUTE, "0f0"))).state, "owner");
    await resetBudgets();
  });

  await t.test("the burst, hourly and daily limits refuse further misses", async () => {
    const now = start + 5 * 3600000;
    for (let i = 0; i < LIMITS.perSecond; i++) assert.equal((await first.claim(claimOf("burst-" + i, now, "b0" + i))).state, "owner");
    assert.equal((await first.claim(claimOf("burst-over", now, "b10"))).reason, "burst");
    assert.equal((await first.claim(claimOf("burst-next", now + 1000, "b10"))).state, "owner");

    await budgets.doc("hour").set({window: Math.floor(now / 3600000), count: LIMITS.perHour});
    const hourly = await first.claim(claimOf("hourly", now + 2000, "c00"));
    assert.equal(hourly.reason, "hour");
    assert.equal(hourly.retryAfterMs, 3600000 - 2000);
    await budgets.doc("hour").delete();
    await budgets.doc("day").set({window: Math.floor(now / 86400000), count: LIMITS.perDay});
    const daily = await first.claim(claimOf("daily", now + 3000, "c00"));
    assert.equal(daily.reason, "day");
    assert.equal(daily.retryAfterMs, Date.parse("2026-12-06T00:00:00Z") - (now + 3000));
    assert.equal((await docs.doc(hash("daily")).get()).exists, false);
    await resetBudgets();
  });

  await t.test("the circuit breaker and the worker window refuse misses but not hits", async () => {
    const now = start + 6 * 3600000;
    const key = hash("cached");
    const seed = await first.claim({requests: [{key, fresh: always}], peerBucket: "abc", now});
    await first.finish({token: seed.token, writes: [{key, fields: fields(now, {expiresAt: now + 2 * 86400000})}], now});
    await first.tripBreaker({now});
    const tripped = await second.claim(claimOf("after-429", now + 1000));
    assert.deepEqual(tripped, {state: "limited", reason: "breaker", retryAfterMs: BREAKER_MS - 1000});
    assert.equal((await second.claim({requests: [{key, fresh: always}], peerBucket: "abc", now: now + 1000})).state, "hit");
    assert.equal((await second.claim(claimOf("after-breaker", now + BREAKER_MS))).state, "owner");

    const noon = Date.parse("2026-12-06T12:00:00Z");
    const windowed = await second.claim(claimOf("noon", noon));
    assert.deepEqual(windowed, {state: "limited", reason: "window", retryAfterMs: 15 * MINUTE});
    assert.equal((await docs.doc(hash("noon")).get()).exists, false);
    assert.equal((await second.claim({requests: [{key, fresh: always}], peerBucket: "abc", now: noon})).state, "hit");
    assert.equal((await second.claim(claimOf("after-noon", Date.parse("2026-12-06T12:15:00Z")))).state, "owner");
    await resetBudgets();
  });

  await t.test("the handler round-trips TMDB-shaped payloads through Firestore", async () => {
    const raw = {id: 77, name: "Round Trip", overview: "", genres: [], next_episode_to_air: null,
      seasons: [{id: 1, season_number: 1, episode_count: 1, air_date: "2020-01-01"}],
      "watch/providers": {results: {US: {flatrate: [{provider_id: 8, provider_name: "Netflix", logo_path: "/n.jpg"}],
        link: "https://www.themoviedb.org/tv/77/watch"}}}};
    let calls = 0;
    const tmdb = {
      async detail() { calls++; return raw; },
      async seasons() {
        calls++;
        return {id: 77, "season/1": {id: 9, season_number: 1, episodes: [{id: 5, episode_number: 1, air_date: "2020-01-01"}]}};
      },
    };
    const now = start + 7 * 3600000;
    const handler = createShowDetailHandler({store: first, tmdb, now: () => now});
    async function call(body) {
      const res = {headers: {}, set(k, v) { this.headers[k] = v; }, status(s) { this.code = s; return this; },
        json(value) { this.body = value; }};
      await handler({method: "POST", headers: {"content-type": "application/json"}, socket: {remoteAddress: "127.0.0.1"},
        body}, res);
      return res;
    }
    const miss = await call({kind: "detail", showID: 77, region: "US"});
    const hit = await call({kind: "detail", showID: 77, region: "US"});
    assert.equal(hit.code, 200);
    assert.deepEqual(hit.body, miss.body);
    assert.equal(hit.body.payload.next_episode_to_air, null);
    assert.equal(hit.body.payload["watch/providers"].results.US.flatrate[0].provider_id, 8);
    const stored = (await docs.doc(detailKey(77, "en-US")).get()).data();
    assert.equal(stored.nextEpisodePresent, true);
    const seasons = await call({kind: "seasons", showID: 77, seasonNumbers: [1]});
    assert.equal(seasons.code, 200);
    assert.equal(seasons.body.payload["season/1"].episodes[0].show_id, 77);
    assert.deepEqual((await call({kind: "seasons", showID: 77, seasonNumbers: [1]})).body, seasons.body);
    assert.equal(calls, 2);
    await resetBudgets();
  });

  await t.test("cache and budgets stay inaccessible through the client API", async () => {
    const root = "http://" + host + "/v1/projects/" + projectId + "/databases/(default)/documents/";
    for (const path of ["catalogDetailCache/" + hash("cached"), "catalogDetailBudgets/hour"]) {
      assert.equal((await fetch(root + path)).status, 403);
      assert.equal((await fetch(root + path, {method: "PATCH", headers: {"Content-Type": "application/json"},
        body: JSON.stringify({fields: {count: {integerValue: "1"}}})})).status, 403);
    }
  });

  // ---- QA hardening ---------------------------------------------------------

  await t.test("a new lease document carries token, lease and purgeAt, and no payload", async () => {
    const now = start + 8 * 3600000;
    const claim = claimOf("lease-shape", now);
    const owner = await first.claim(claim);
    assert.equal(owner.state, "owner");
    assert.equal(owner.entries.get(claim.requests[0].key), undefined);
    const stored = (await docs.doc(claim.requests[0].key).get()).data();
    assert.equal(stored.token, owner.token);
    assert.equal(stored.leaseUntil, now + LEASE_MS);
    assert.equal(stored.purgeAt.toMillis(), now + PURGE_AFTER);
    assert.equal(stored.payload, undefined);
    // The lease's last millisecond still fences; at leaseUntil it no longer owns.
    assert.equal((await second.claim({...claim, now: now + LEASE_MS - 1})).state, "wait");
    const key = claim.requests[0].key;
    assert.deepEqual(await first.finish({token: owner.token, writes: [{key, fields: fields(now)}], now: now + LEASE_MS}), []);
    assert.equal(await first.fail({token: owner.token, keys: [key], now: now + LEASE_MS}), 0);
    assert.equal((await docs.doc(key).get()).data().payload, undefined);
    assert.equal((await second.claim({...claim, now: now + LEASE_MS})).state, "owner");
    await resetBudgets();
  });

  await t.test("four concurrent stores on one key produce exactly one owner and one counted miss", async () => {
    const now = start + 9 * 3600000;
    const stores = [first, second, createShowDetailStore(db), createShowDetailStore(db)];
    const claim = claimOf("contended", now);
    // Under contention the emulator can reject a losing transaction outright
    // (INVALID_ARGUMENT); the handler turns that into a fail-closed 503.
    const results = await Promise.all(stores.map((store, i) => store.claim({...claim, peerBucket: "a0" + i})
      .then(result => result.state, () => "rejected")));
    assert.equal(results.filter(state => state === "owner").length, 1, results.join(","));
    assert.ok(results.every(state => ["owner", "wait", "rejected"].includes(state)), results.join(","));
    assert.equal((await budgets.doc("hour").get()).data().count, 1);
    assert.equal((await budgets.doc("second").get()).data().count, 1);
    assert.equal((await budgets.doc("day").get()).data().count, 1);
    await resetBudgets();
  });

  await t.test("a batch with any leased or backed-off key claims nothing", async () => {
    const now = start + 10 * 3600000;
    const [leased, backedOff, free] = ["b-leased", "b-backoff", "b-free"].map(hash);
    await first.claim({requests: [{key: leased, fresh: always}], peerBucket: "abc", now});
    const failing = await first.claim({requests: [{key: backedOff, fresh: always}], peerBucket: "abc", now});
    await first.fail({token: failing.token, keys: [backedOff], now});
    const hourBefore = (await budgets.doc("hour").get()).data().count;

    const waiting = await second.claim({requests: [leased, free].map(key => ({key, fresh: always})), peerBucket: "abc", now: now + 1});
    assert.deepEqual(waiting, {state: "wait"});
    const unavailable = await second.claim({requests: [backedOff, free].map(key => ({key, fresh: always})),
      peerBucket: "abc", now: now + 1});
    assert.equal(unavailable.state, "unavailable");
    assert.equal((await docs.doc(free).get()).exists, false);
    assert.equal((await budgets.doc("hour").get()).data().count, hourBefore);
    await resetBudgets();
  });

  await t.test("a refused miss leaves every counter untouched", async () => {
    const now = start + 13 * 3600000;
    await first.claim(claimOf("counted", now, "ddd"));
    const snapshot = async () => Object.fromEntries((await budgets.get()).docs.map(doc => [doc.id, doc.data()]));
    await budgets.doc("day").set({window: Math.floor(now / 86400000), count: LIMITS.perDay});
    const before = await snapshot();
    const refused = await second.claim(claimOf("refused", now + 1000, "ddd"));
    assert.equal(refused.state, "limited");
    assert.equal(refused.reason, "day");
    assert.deepEqual(await snapshot(), before);
    assert.equal((await docs.doc(hash("refused")).get()).exists, false);
    await resetBudgets();
  });

  await t.test("with several refusals, the one that clears last is reported", async () => {
    const now = start + 14 * 3600000 + 30 * 1000;
    await budgets.doc("peer-eee").set({window: Math.floor(now / MINUTE), count: LIMITS.peerPerMinute});
    await budgets.doc("hour").set({window: Math.floor(now / 3600000), count: LIMITS.perHour});
    const refused = await first.claim(claimOf("both", now, "eee"));
    assert.deepEqual(refused, {state: "limited", reason: "hour", retryAfterMs: 3600000 - 30 * 1000});
    await resetBudgets();
  });

  await t.test("the breaker is never shortened by a later trip", async () => {
    const now = start + 15 * 3600000;
    await first.tripBreaker({now: now + 5 * MINUTE});
    await second.tripBreaker({now});
    assert.equal((await budgets.doc("breaker").get()).data().retryAt, now + 5 * MINUTE + BREAKER_MS);
    const refused = await first.claim(claimOf("breaker-held", now + BREAKER_MS));
    assert.equal(refused.reason, "breaker");
    assert.equal(refused.retryAfterMs, 5 * MINUTE);
    await resetBudgets();
  });

  await t.test("release frees an owned lease without a backoff, and is fenced like finish", async () => {
    const now = Date.parse("2026-12-08T02:00:00Z");
    const claim = claimOf("release-me", now);
    const key = claim.requests[0].key;
    const seed = await first.claim(claim);
    await first.finish({token: seed.token, writes: [{key, fields: fields(now, {expiresAt: now + 1})}], now});
    const owner = await first.claim({...claim, now: now + 10});
    assert.equal(owner.state, "owner");
    assert.equal(await second.release({token: "someone-else", keys: [key], now: now + 20}), 0);
    assert.equal(await second.release({token: owner.token, keys: [key], now: now + 10 + LEASE_MS}), 0);
    assert.equal(await second.release({token: owner.token, keys: [key], now: now + 20}), 1);
    const stored = (await docs.doc(key).get()).data();
    assert.equal(stored.token, undefined);
    assert.equal(stored.leaseUntil, undefined);
    assert.equal(stored.retryAt, undefined);
    assert.deepEqual(stored.payload, {id: 1});
    // No backoff: the next caller owns it at once instead of waiting or getting "unavailable".
    assert.equal((await second.claim({...claim, now: now + 21})).state, "owner");
    await resetBudgets();
  });

  await t.test("a counter whose window is ahead of this clock is kept, never moved backwards", async () => {
    const now = Date.parse("2026-12-08T03:00:00Z");
    const hourWindow = Math.floor(now / 3600000);
    await budgets.doc("hour").set({window: hourWindow + 1, count: LIMITS.perHour});
    assert.equal((await first.claim(claimOf("skewed-full", now, "d00"))).reason, "hour");
    await budgets.doc("hour").set({window: hourWindow + 1, count: 3});
    assert.equal((await first.claim(claimOf("skewed-open", now, "d00"))).state, "owner");
    assert.deepEqual((await budgets.doc("hour").get()).data(), {window: hourWindow + 1, count: 4});
    await resetBudgets();
  });

  await t.test("malformed claims are rejected, so the handler fails closed", async () => {
    for (const peerBucket of ["ABC", "abcd", "ab", "", "../x", 123]) {
      await assert.rejects(first.claim(claimOf("malformed", start, peerBucket)), /peer bucket/);
    }
    await assert.rejects(first.claim({requests: [], peerBucket: "abc", now: start}), /Nothing to claim/);
    assert.equal((await docs.doc(hash("malformed")).get()).exists, false);
  });

  await t.test("the handler fails closed against the emulator store when the TMDB call would be refused", async () => {
    const now = Date.parse("2026-12-07T12:00:00Z");
    let calls = 0;
    const tmdb = {async detail() { calls++; return {id: 91}; }, async seasons() { calls++; return {id: 91}; }};
    const handler = createShowDetailHandler({store: first, tmdb, now: () => now});
    const res = {headers: {}, set(k, v) { this.headers[k] = v; }, status(s) { this.code = s; return this; },
      json(value) { this.body = value; }};
    await handler({method: "POST", headers: {"content-type": "application/json"}, socket: {remoteAddress: "127.0.0.1"},
      body: {kind: "detail", showID: 91, region: "US"}}, res);
    assert.equal(res.code, 429);
    assert.equal(res.headers["Retry-After"], String(15 * 60));
    assert.equal(calls, 0);
    assert.equal((await docs.doc(detailKey(91, "en-US")).get()).exists, false);
    assert.equal((await budgets.get()).size, 0);
  });
});

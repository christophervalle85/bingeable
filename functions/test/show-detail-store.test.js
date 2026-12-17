"use strict";

const assert = require("node:assert/strict");
const {createHash, randomBytes} = require("node:crypto");
const test = require("node:test");
const {allowAll} = require("./guard-fixture.cjs");
const {Firestore} = require("firebase-admin/firestore");
const {createShowDetailStore, LIMITS, NEW_INSTALL_LIMITS, LEASE_MS, BREAKER_MS, PURGE_AFTER, SHOWS_INDEX, COVERAGE_CACHE_MS} =
  require("../show-detail-store");
const {createShowDetailHandler, detailKey, providersKey, UpstreamError} = require("../show-detail");

const host = process.env.FIRESTORE_EMULATOR_HOST;
const offline = /^127\.0\.0\.1:\d+$/.test(host ?? "");
const hash = text => createHash("sha256").update(text).digest("hex");
// Midnight UTC; every offset below stays clear of the 11:55-12:15 worker window.
const start = Date.parse("2026-12-05T00:00:00Z");
const MINUTE = 60000;
const always = () => true;
// A refusal also carries the entries it read, so the caller can serve stale.
const refusalOf = result => {
  const {state, reason, retryAfterMs, entries} = result;
  assert.ok(entries instanceof Map);
  assert.ok(Object.hasOwn(result, "index"));
  return {state, reason, retryAfterMs};
};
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
    assert.deepEqual(refusalOf(result), {state: "limited", reason: "peer", retryAfterMs: MINUTE - 12000});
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
    assert.deepEqual(refusalOf(tripped), {state: "limited", reason: "breaker", retryAfterMs: BREAKER_MS - 1000});
    assert.equal((await second.claim({requests: [{key, fresh: always}], peerBucket: "abc", now: now + 1000})).state, "hit");
    assert.equal((await second.claim(claimOf("after-breaker", now + BREAKER_MS))).state, "owner");

    const noon = Date.parse("2026-12-06T12:00:00Z");
    const windowed = await second.claim(claimOf("noon", noon));
    assert.deepEqual(refusalOf(windowed), {state: "limited", reason: "window", retryAfterMs: 15 * MINUTE});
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
    const handler = createShowDetailHandler({guard: allowAll, store: first, tmdb, now: () => now});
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

  await t.test("a detail too large with credits spends a second miss on its retry without them", async () => {
    await resetBudgets();
    const raw = {id: 78, name: "Large Cast", overview: "", genres: [], next_episode_to_air: null, seasons: [],
      networks: [{id: 174, name: "AMC", logo_path: "/amc.png"}], created_by: [{id: 5, name: "Creator"}],
      "watch/providers": {results: {}}};
    const asked = [];
    const tmdb = {
      async detail({credits}) {
        asked.push(credits);
        if (credits !== false) throw new UpstreamError("Detail provider response too large", {tooLarge: true});
        return raw;
      },
    };
    const now = start + 8 * 3600000;
    const fallbacks = [];
    const handler = createShowDetailHandler({guard: allowAll, store: first, tmdb, now: () => now,
      log: {creditsFallback: show => fallbacks.push(show)}});
    const res = {headers: {}, set(k, v) { this.headers[k] = v; }, status(s) { this.code = s; return this; },
      json(value) { this.body = value; }};
    await handler({method: "POST", headers: {"content-type": "application/json"}, socket: {remoteAddress: "127.0.0.1"},
      body: {kind: "detail", showID: 78, region: "US"}}, res);
    assert.equal(res.code, 200);
    assert.deepEqual(asked, [true, false]);
    assert.deepEqual(fallbacks, [{showID: 78}]);
    assert.equal(Object.hasOwn(res.body.payload, "credits"), false);
    assert.deepEqual(res.body.payload.networks, [{id: 174, name: "AMC", logo_path: "/amc.png"}]);
    for (const name of ["hour", "day", "second"]) {
      assert.equal((await budgets.doc(name).get()).data().count, 2, name);
    }
    const stored = (await docs.doc(detailKey(78, "en-US")).get()).data();
    assert.equal(stored.token, undefined);
    assert.equal(stored.payload.credits, undefined);
    assert.equal(stored.payload.created_by[0].name, "Creator");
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
    assert.deepEqual(refusalOf(refused), {state: "limited", reason: "hour", retryAfterMs: 3600000 - 30 * 1000});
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

  await t.test("companions ride along with a miss, never alone, and skip another caller's lease", async () => {
    const now = Date.parse("2026-12-09T02:00:00Z");
    const [main, companion, leased] = ["main", "companion", "leased"].map(hash);
    // A fresh companion alone is not a miss.
    const seed = await first.claim({requests: [{key: companion, fresh: always}], peerBucket: "abc", now});
    await first.finish({token: seed.token, writes: [{key: companion, fields: fields(now)}], now});
    const alone = await first.claim({requests: [{key: main, fresh: always}], companions: [], peerBucket: "abc", now});
    await first.fail({token: alone.token, keys: [main], now});
    assert.equal((await second.claim({requests: [{key: companion, fresh: always}], companions: [main],
      peerBucket: "abc", now: now + 1})).state, "hit");
    // Another caller leases `leased`; a miss on `main` takes `companion` but not `leased`.
    await second.claim({requests: [{key: leased, fresh: always}], peerBucket: "abc", now: now + 2});
    const owner = await first.claim({requests: [{key: main, fresh: always}], companions: [companion, leased],
      peerBucket: "abc", now: now + 6000});
    assert.equal(owner.state, "owner");
    assert.deepEqual(owner.owned, [main, companion]);
    assert.equal((await docs.doc(companion).get()).data().token, owner.token);
    // One miss unit for the batch, companions included.
    assert.equal((await budgets.doc("hour").get()).data().count, 4);
    await resetBudgets();
  });

  await t.test("finish sets each entry's purgeAt and maintains the change index", async () => {
    const now = Date.parse("2026-12-09T03:00:00Z");
    const DAY = 86400000;
    const [detail, season] = ["idx-detail", "idx-season"].map(hash);
    const index = db.collection(SHOWS_INDEX);
    await index.doc("4242").set({showID: 4242, seasons: [5], languages: ["en-US"], changedAt: 7,
      purgeAt: new Date(now + 400 * DAY)});
    const owner = await first.claim({requests: [detail, season].map(key => ({key, fresh: always})), showID: 4242,
      peerBucket: "abc", now});
    assert.equal(owner.index.changedAt, 7);
    const written = await first.finish({token: owner.token, now, index: {showID: 4242, seasons: [2, 1],
      languages: ["fr-FR"], purgeAt: now + 180 * DAY}, writes: [
      {key: detail, fields: fields(now, {finished: true, purgeAt: now + 180 * DAY})},
      {key: season, fields: fields(now)},
    ]});
    assert.deepEqual(written, [detail, season]);
    assert.equal((await docs.doc(detail).get()).data().purgeAt.toMillis(), now + 180 * DAY);
    assert.equal((await docs.doc(season).get()).data().purgeAt.toMillis(), now + PURGE_AFTER);
    const stored = (await index.doc("4242").get()).data();
    assert.deepEqual(stored.seasons, [1, 2, 5]);
    assert.deepEqual(stored.languages, ["en-US", "fr-FR"]);
    assert.equal(stored.changedAt, 7, "a recorded change is kept");
    assert.equal(stored.purgeAt.toMillis(), now + 400 * DAY, "purgeAt never moves earlier");
    // A finish whose writes all lost their lease leaves the index alone.
    assert.deepEqual(await first.finish({token: "lost", now, index: {showID: 4343, seasons: [], languages: ["en-US"],
      purgeAt: now}, writes: [{key: detail, fields: fields(now)}]}), []);
    assert.equal((await index.doc("4343").get()).exists, false);
    await assert.rejects(first.finish({token: owner.token, now, index: {showID: 0, purgeAt: now}, writes: []}),
      /Invalid show index/);
    await resetBudgets();
  });

  await t.test("coverage is read from the job's control document and cached for 10 minutes", async () => {
    const isolated = new Firestore({projectId: "demo-detail-coverage-" + randomBytes(5).toString("hex")});
    t.after(() => isolated.terminate());
    const store = createShowDetailStore(isolated);
    const now = Date.parse("2026-12-09T04:00:00Z");
    assert.equal(await store.readCoverage({now}), null);
    await isolated.doc("catalogJobs/sixHour").set({detailCoverageFrom: "2026-12-01T00:00:00.000Z",
      detailCheckedThrough: "2026-12-08T00:00:00.000Z"});
    assert.equal(await store.readCoverage({now: now + COVERAGE_CACHE_MS - 1}), null, "still cached");
    const fresh = await createShowDetailStore(isolated).readCoverage({now: now + COVERAGE_CACHE_MS});
    assert.deepEqual(fresh, {from: Date.parse("2026-12-01T00:00:00Z"), through: Date.parse("2026-12-08T00:00:00Z")});
    for (const control of [{detailCoverageFrom: null, detailCheckedThrough: "2026-12-08T00:00:00.000Z"},
      {detailCoverageFrom: "2026-12-08T00:00:00.000Z", detailCheckedThrough: "2026-12-01T00:00:00.000Z"},
      {detailCoverageFrom: "nonsense", detailCheckedThrough: "2026-12-08T00:00:00.000Z"}]) {
      await isolated.doc("catalogJobs/sixHour").set(control);
      const later = now + 10 * COVERAGE_CACHE_MS + Math.floor(Math.random() * 1000);
      assert.equal(await store.readCoverage({now: later}), null, JSON.stringify(control));
    }
  });

  await t.test("the handler caches a finished show with separate providers and a change index", async () => {
    const now = Date.parse("2026-12-09T05:00:00Z");
    const raw = {id: 88, name: "Finished", overview: "", genres: [], status: "Canceled", next_episode_to_air: null,
      seasons: [{id: 1, season_number: 1, episode_count: 1, air_date: "2020-01-01"}],
      "watch/providers": {results: {US: {flatrate: [{provider_id: 8, provider_name: "Netflix"}]}}}};
    const calls = [];
    const tmdb = {
      async detail() { calls.push("detail"); return raw; },
      async providers() { calls.push("providers"); return {id: 88, results: {}}; },
      async seasons() { calls.push("seasons"); return {id: 88, "season/1": {id: 9, season_number: 1, episodes: []}}; },
    };
    let clock = now;
    const handler = createShowDetailHandler({guard: allowAll, store: first, tmdb, now: () => clock});
    async function call(body) {
      const res = {headers: {}, set(k, v) { this.headers[k] = v; }, status(s) { this.code = s; return this; },
        json(value) { this.body = value; }};
      await handler({method: "POST", headers: {"content-type": "application/json"}, socket: {remoteAddress: "127.0.0.1"},
        body}, res);
      return res;
    }
    assert.equal((await call({kind: "detail", showID: 88, region: "US"})).code, 200);
    assert.equal((await call({kind: "seasons", showID: 88, seasonNumbers: [1]})).code, 200);
    const detail = (await docs.doc(detailKey(88, "en-US")).get()).data();
    const providers = (await docs.doc(providersKey(88)).get()).data();
    assert.equal(detail.finished, true);
    assert.equal(detail.payload["watch/providers"], undefined);
    assert.equal(detail.purgeAt.toMillis(), now + 178 * 86400000);
    assert.equal(providers.purgeAt.toMillis(), now + 14 * 86400000);
    const index = (await db.collection(SHOWS_INDEX).doc("88").get()).data();
    assert.deepEqual([index.showID, index.seasons, index.languages], [88, [1], ["en-US"]]);
    // A week later only the providers entry is due: one providers call.
    clock = now + 7 * 86400000;
    const weekly = await call({kind: "detail", showID: 88, region: "US"});
    assert.equal(weekly.code, 200);
    assert.deepEqual(weekly.body.payload["watch/providers"].results, {});
    assert.deepEqual(calls, ["detail", "seasons", "providers"]);
    // A change recorded after the fetch makes the detail a miss again.
    await db.collection(SHOWS_INDEX).doc("88").update({changedAt: now + 1});
    clock = now + 8 * 86400000;
    await call({kind: "detail", showID: 88, region: "US"});
    assert.deepEqual(calls, ["detail", "seasons", "providers", "detail"]);
    await resetBudgets();
  });

  await t.test("concurrent finishes for different seasons and languages merge into one change index", async () => {
    const now = Date.parse("2026-12-09T06:00:00Z");
    const DAY = 86400000;
    const parts = [
      {name: "merge-s1", seasons: [1], languages: ["en-US"], purgeAt: now + 180 * DAY},
      {name: "merge-s2", seasons: [2], languages: ["fr-FR"], purgeAt: now + 14 * DAY},
      {name: "merge-s3", seasons: [3, 0], languages: ["de-DE"], purgeAt: now + 181 * DAY},
      {name: "merge-s4", seasons: [], languages: ["en-US"], purgeAt: now + 1},
    ];
    const owners = [];
    for (const part of parts) {
      owners.push(await first.claim({requests: [{key: hash(part.name), fresh: always}], showID: 5151,
        peerBucket: "abc", now}));
    }
    assert.ok(owners.every(owner => owner.state === "owner"));
    // Two store instances, all finishes at once: each transaction must see the
    // others. The emulator may reject a losing transaction outright
    // (INVALID_ARGUMENT); the handler then serves the data uncached. Whatever
    // committed must all be in the index.
    const results = await Promise.all(parts.map((part, i) => (i % 2 ? second : first).finish({token: owners[i].token, now,
      writes: [{key: hash(part.name), fields: fields(now, {finished: true, purgeAt: part.purgeAt})}],
      index: {showID: 5151, seasons: part.seasons, languages: part.languages, purgeAt: part.purgeAt}})
      .then(written => written, () => "rejected")));
    const committed = parts.filter((part, i) => Array.isArray(results[i]));
    assert.ok(committed.length >= 2, JSON.stringify(results));
    for (const [i, result] of results.entries()) if (result !== "rejected") assert.deepEqual(result, [hash(parts[i].name)]);
    const stored = (await db.collection(SHOWS_INDEX).doc("5151").get()).data();
    const union = list => [...new Set(committed.flatMap(part => part[list]))].sort();
    assert.deepEqual(stored.seasons, union("seasons").map(Number).sort((a, b) => a - b));
    assert.deepEqual(stored.languages, union("languages"));
    assert.equal(stored.purgeAt.toMillis(), Math.max(...committed.map(part => part.purgeAt)));
    assert.equal(stored.showID, 5151);
    await resetBudgets();
  });

  await t.test("a companion is owned by exactly one caller and each owner counts one miss", async () => {
    const DAY = 86400000;
    // Two rounds: the emulator serializes contended transactions with locks, so more rounds add time, not cases.
    for (let round = 0; round < 2; round++) {
      await resetBudgets();
      const now = Date.parse("2026-12-10T02:00:00Z") + round * DAY;
      const detail = hash("race-detail-" + round);
      const providers = hash("race-providers-" + round);
      // As above, the emulator may reject a losing transaction (fail closed).
      const rejected = {state: "rejected"};
      const [a, b] = await Promise.all([
        first.claim({requests: [{key: detail, fresh: always}], companions: [providers], peerBucket: "abc", now})
          .catch(() => rejected),
        second.claim({requests: [{key: providers, fresh: always}], peerBucket: "def", now}).catch(() => rejected),
      ]);
      const owners = [a, b].filter(claim => claim.state === "owner");
      assert.ok(owners.length >= 1, `round ${round}`);
      assert.ok([a, b].every(claim => ["owner", "wait", "rejected"].includes(claim.state)), `round ${round}`);
      // The providers key has one lease holder, and it is the owner that lists it.
      const holders = owners.filter(owner => owner.owned.includes(providers));
      assert.equal(holders.length, 1, `round ${round}`);
      assert.equal((await docs.doc(providers).get()).data().token, holders[0].token, `round ${round}`);
      // A detail key, when claimed, is never lost to the providers-only caller.
      if (a.state === "owner") assert.equal((await docs.doc(detail).get()).data().token, a.token);
      if (b.state === "owner") assert.deepEqual(b.owned, [providers]);
      // One miss unit per owner, companions free.
      assert.equal((await budgets.doc("hour").get()).data().count, owners.length, `round ${round}`);
    }
    await resetBudgets();
  });

  await t.test("a change index with a malformed changedAt reads as unchanged", async () => {
    const now = Date.parse("2026-12-09T07:00:00Z");
    await db.collection(SHOWS_INDEX).doc("6161").set({showID: 6161, changedAt: "2026-12-09"});
    const claim = await first.claim({requests: [{key: hash("malformed-changed"), fresh: always}], showID: 6161,
      peerBucket: "abc", now});
    assert.equal(claim.index.changedAt, undefined);
    assert.equal(claim.index.showID, 6161);
    // No index document: the claim's index is undefined.
    const none = await first.claim({requests: [{key: hash("no-index"), fresh: always}], showID: 6262,
      peerBucket: "abc", now});
    assert.equal(none.index, undefined);
    await assert.rejects(first.claim({requests: [{key: hash("x"), fresh: always}], showID: 0, peerBucket: "abc", now}),
      /Invalid show ID/);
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
    const handler = createShowDetailHandler({guard: allowAll, store: first, tmdb, now: () => now});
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

// Spec Layer 3: per-install miss caps and the new-install pool. Each scenario
// gets its own demo project, because the budgets are global documents.
test("Show Detail install buckets and the new-install pool against the local Firestore emulator", {
  skip: offline ? false : "Set FIRESTORE_EMULATOR_HOST to a loopback Firestore emulator",
}, async t => {
  const databases = [];
  t.after(() => Promise.all(databases.map(db => db.terminate())));
  const fresh = () => {
    const db = new Firestore({projectId: "demo-pool-" + randomBytes(5).toString("hex")});
    databases.push(db);
    return {db, store: createShowDetailStore(db), budgets: db.collection("catalogDetailBudgets"),
      docs: db.collection("catalogDetailCache")};
  };
  const HOUR = 3600000;
  const DAY = 24 * HOUR;
  const count = async (budgets, name) => (await budgets.doc(name).get()).data()?.count;
  const claim = (name, now, {peerBucket = "abc", installBucket = null, pool} = {}) =>
    ({requests: [{key: hash(name), fresh: always}], peerBucket, installBucket, now, ...(pool ? {pool} : {})});

  await t.test("one install bucket is refused its 61st miss in an hour; other installs and peers are not", async () => {
    const {store, budgets, docs} = fresh();
    const now = start + HOUR;
    for (let i = 0; i < LIMITS.installPerHour; i++) {
      // A different network each time, spread so the burst limit stays out of the way.
      const at = now + Math.floor(i / LIMITS.perSecond) * 1000;
      const peerBucket = i.toString(16).padStart(3, "0");
      assert.equal((await store.claim(claim("install-" + i, at, {peerBucket, installBucket: "a1a"}))).state, "owner", "miss " + i);
    }
    const at = now + 12000;
    const refused = claim("install-over", at, {peerBucket: "fff", installBucket: "a1a"});
    assert.deepEqual(refusalOf(await store.claim(refused)), {state: "limited", reason: "install", retryAfterMs: HOUR - 12000});
    assert.equal((await docs.doc(refused.requests[0].key).get()).exists, false);
    assert.equal(await count(budgets, "install-a1a"), LIMITS.installPerHour);
    assert.equal(await count(budgets, "peer-fff"), undefined);
    assert.equal((await store.claim(claim("other-install", at + 1000, {peerBucket: "ffe", installBucket: "a1b"}))).state, "owner");
    // Without a verified uid only the network bucket applies.
    assert.equal((await store.claim(claim("no-install", at + 1000, {peerBucket: "ffd"}))).state, "owner");
    assert.equal((await budgets.where("count", ">=", 0).get()).docs.filter(d => d.id.startsWith("install-")).length, 2);
    // The next hour the install has its allowance back.
    assert.equal((await store.claim(claim("install-next-hour", now + HOUR, {peerBucket: "ffc", installBucket: "a1a"}))).state,
      "owner");
  });

  await t.test("established misses may use the whole hour, including the unused new-install share", async () => {
    const {store, budgets} = fresh();
    const now = start + 2 * HOUR;
    const window = Math.floor(now / HOUR);
    // Past 75% of the hour, an established miss is still admitted...
    await budgets.doc("hour").set({window, count: LIMITS.perHour - 1});
    assert.equal((await store.claim(claim("est-last", now))).state, "owner");
    assert.equal(await count(budgets, "hour"), LIMITS.perHour);
    // ...and only the total stops it.
    const refused = await store.claim(claim("est-over", now + 1000));
    assert.deepEqual(refusalOf(refused), {state: "limited", reason: "hour", retryAfterMs: HOUR - 1000});
    // An established miss never touches the new-install counters.
    assert.equal(await count(budgets, "hour-new"), undefined);
    assert.equal(await count(budgets, "day-new"), undefined);
  });

  await t.test("new installs stop at 25% of the hour while established installs can reach the total", async () => {
    const {store, budgets} = fresh();
    const now = start + 3 * HOUR;
    const window = Math.floor(now / HOUR);
    // A new-install miss counts in the total and in the new-install subset.
    assert.equal((await store.claim(claim("new-first", now, {installBucket: "c0b", pool: "new"}))).state, "owner");
    assert.equal(await count(budgets, "hour"), 1);
    assert.equal(await count(budgets, "hour-new"), 1);
    assert.equal(await count(budgets, "day"), 1);
    assert.equal(await count(budgets, "day-new"), 1);
    await budgets.doc("hour").set({window, count: NEW_INSTALL_LIMITS.hour});
    await budgets.doc("hour-new").set({window, count: NEW_INSTALL_LIMITS.hour});
    const refused = await store.claim(claim("new-over", now + 1000, {installBucket: "c0c", pool: "new"}));
    assert.deepEqual(refusalOf(refused), {state: "limited", reason: "newInstallHour", retryAfterMs: HOUR - 1000});
    assert.equal(await count(budgets, "hour-new"), NEW_INSTALL_LIMITS.hour);
    // Established misses go on up to the total.
    assert.equal((await store.claim(claim("est", now + 1000))).state, "owner");
    await budgets.doc("hour").set({window, count: LIMITS.perHour - 1});
    assert.equal((await store.claim(claim("est-last", now + 2000))).state, "owner");
    assert.equal((await store.claim(claim("est-over", now + 3000))).reason, "hour");
  });

  await t.test("the daily budget is split the same way", async () => {
    const {store, budgets} = fresh();
    const now = start + 4 * HOUR;
    const day = Math.floor(now / DAY);
    await budgets.doc("day").set({window: day, count: NEW_INSTALL_LIMITS.day});
    await budgets.doc("day-new").set({window: day, count: NEW_INSTALL_LIMITS.day});
    const refused = await store.claim(claim("new-day-over", now + 1000, {installBucket: "d0d", pool: "new"}));
    assert.equal(refused.reason, "newInstallDay");
    assert.equal(refused.retryAfterMs, DAY - 4 * HOUR - 1000);
    assert.equal((await store.claim(claim("est-day", now + 1000))).state, "owner");
    await budgets.doc("day").set({window: day, count: LIMITS.perDay});
    assert.equal((await store.claim(claim("est-day-over", now + 2000))).reason, "day");
  });

  await t.test("a new-install counter left from an earlier window counts as empty", async () => {
    const {store, budgets} = fresh();
    const now = start + 5 * HOUR;
    const window = Math.floor(now / HOUR);
    await budgets.doc("hour").set({window, count: 3});
    await budgets.doc("hour-new").set({window: window - 1, count: NEW_INSTALL_LIMITS.hour});
    assert.equal((await store.claim(claim("new-fresh-window", now, {installBucket: "e0e", pool: "new"}))).state, "owner");
    assert.deepEqual((await budgets.doc("hour-new").get()).data(), {window, count: 1});
  });

  await t.test("malformed install buckets and pools are rejected, so the handler fails closed", async () => {
    const {store} = fresh();
    for (const installBucket of ["ABC", "abcd", "", 12, "../"]) {
      await assert.rejects(store.claim(claim("bad", start, {installBucket})), /install bucket/);
    }
    await assert.rejects(store.claim(claim("bad", start, {pool: "vip"})), /pool/);
  });
});

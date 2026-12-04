"use strict";

const assert = require("node:assert/strict");
const {createHash, randomBytes} = require("node:crypto");
const test = require("node:test");
const {Firestore} = require("firebase-admin/firestore");
const {createSearchStore} = require("../search-store");

const host = process.env.FIRESTORE_EMULATOR_HOST;
const offline = /^127\.0\.0\.1:\d+$/.test(host ?? "");
const hash = text => createHash("sha256").update(text).digest("hex");
const start = Date.UTC(2026, 0, 1);
const request = (key, now = start, client = "first") => ({key: hash(key), clientKey: hash(client), now});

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
}, async t => {
  const {startSearchFixture} = require("./search-fixture.cjs");
  const fixture = await startSearchFixture();
  t.after(() => fixture.close());
  const url = "http://127.0.0.1:" + fixture.port + "/demo-search/us-central1/searchCatalog";
  async function search(query) {
    const response = await fetch(url, {method: "POST", headers: {"Content-Type": "application/json"},
      body: JSON.stringify({query, language: "en-US", page: 1})});
    assert.equal(response.status, 200);
    return (await response.json()).cards;
  }
  const [one, two] = await Promise.all([search(" Severance "), search("SEVERANCE")]);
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

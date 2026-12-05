"use strict";

const assert = require("node:assert/strict");
const {randomBytes} = require("node:crypto");
const test = require("node:test");
const {BROWSE_MANIFEST_PATH, buildBrowseCatalog, planBrowseUpdate} = require("../discover-browse");
const {createMemoryCatalogStore, createFirestoreCatalogStore, CONTROL, showPath, workPath} = require("../catalog-store");
const {runCatalogJob} = require("../catalog-job");
const {DISCOVER_PATH} = require("../discover-page");

const time = hour => new Date(Date.UTC(2026, 11, 5, hour)).toISOString();
const comedy = {id: 35, name: "Comedy"};
const drama = {id: 18, name: "Drama"};
const show = id => ({showID: id, name: "Show " + id, voteCount: id, genres: [comedy], posterPath: "/poster.jpg"});
const prefix = "catalogPages/browse-v2-";
const work = {active: {proofVersion: 2}};
function verified(id, season = 1) {
  return {...show(id), seasonCount: 3, voteAverage: 1, readinessV2: {
    ruleVersion: 2, fullSeasons: [season], seasonProofs: [{seasonNumber: season, observedAt: time(0)}],
    lifecycle: "ongoing", verifiedAt: time(0), sourceObservedAt: time(0), expiresAt: null,
    verifiedSeasonCount: 1, fullSeries: false, watchThroughSeason: season === 1 ? 1 : 0,
    fullSeasonCount: null, label: "Season " + season + " complete",
  }};
}

test("browsing exhausts three distinct pages; unconfirmed titles and sparse proof stay in genres", () => {
  const shows = Array.from({length: 55}, (_, i) => show(i + 1));
  shows[0] = {...verified(1), genres: [drama, comedy, comedy], secret: "private"};
  shows[1] = verified(2, 2);
  shows.push({...show(56), genres: [{id: 1000000, name: "Unknown"}]});
  shows.push(verified(57));
  const featuredPage = {schemaVersion: 1, cards: [show(1), show(2), show(3)]};
  const input = {shows, works: new Map([[1, work], [2, work], [57, work]]), featuredPage, publishedAt: time(1)};
  const built = buildBrowseCatalog(input);
  assert.deepEqual(built, buildBrowseCatalog({...input, shows: [...shows].reverse()}));
  assert.deepEqual(built.manifest.rows.map(r => r.id), ["ready", "genre-35", "genre-18", "other"]);
  const ready = built.pages.get(prefix + "ready-0").cards;
  assert.deepEqual(ready.map(c => c.showID), [57, 1]);
  assert.deepEqual(built.manifest.featured, [ready[1], built.pages.get(prefix + "genre-35-2").cards.at(-2)]);
  assert.deepEqual(built.pages.get(prefix + "genre-18-0").cards, [ready[1]]);
  assert.deepEqual(built.pages.get(prefix + "other-0").cards.map(c => c.showID), [56]);
  const row = built.manifest.rows[1];
  const pages = row.pages.map((digest, i) => {
    const page = built.pages.get(prefix + row.id + "-" + i);
    assert.match(digest, /^[a-f0-9]{64}$/);
    assert.equal(page.digest, digest);
    assert.ok(!JSON.stringify(page).includes("private"));
    return page;
  });
  assert.deepEqual(pages.map(p => p.cards.length), [24, 24, 8]);
  assert.equal(new Set(pages.flatMap(p => p.cards.map(c => c.showID))).size, row.count);
});

test("an expired or pending canonical proof cannot reappear through an older ranked card", () => {
  const canonical = verified(1);
  const featuredPage = {schemaVersion: 1, cards: [canonical, verified(2)]};
  for (const [privateRow, now] of [[work, 48], [{...work, window: {}}, 1]]) {
    const {manifest, pages} = buildBrowseCatalog({shows: [canonical], featuredPage,
      works: new Map([[1, privateRow]]), publishedAt: time(now)});
    assert.deepEqual(manifest.rows.map(r => r.id), ["genre-35"]);
    assert.deepEqual(manifest.featured[0], pages.get(prefix + "genre-35-0").cards[0]);
    for (const card of manifest.featured) {
      assert.equal(card.readinessV2, null);
      assert.equal(card.readiness, undefined);
    }
  }
});

test("malformed deletion paths, oversized catalogs, superseded workers and older publications fail closed", async () => {
  const store = createMemoryCatalogStore({shows: [show(1)]});
  const first = await store.acquire(time(0));
  await store.publishBrowseCatalog(first.token, time(0));
  const previous = await store.readCampaign(BROWSE_MANIFEST_PATH);
  const second = await store.acquire(time(1));
  await assert.rejects(store.publishBrowseCatalog(first.token, time(2)), /lease lost/);
  assert.equal((await store.publishBrowseCatalog(second.token, time(0))).status, "newer_page");
  for (let batch = 0; batch < 4; batch++) {
    const extra = Array.from({length: 250}, (_, i) => show(2 + i + batch * 250));
    await store.apply(second.token, extra.map(row => [showPath(row.showID), row]));
  }
  const result = await store.publishBrowseCatalog(second.token, time(1));
  assert.equal(result.status, "overflow");
  assert.equal(result.showReads, 1001);
  assert.equal(result.writes, 0);
  assert.deepEqual(await store.readCampaign(BROWSE_MANIFEST_PATH), previous);
  const invalid = structuredClone(previous);
  invalid.rows[0].id = "other/private/data";
  assert.throws(() => planBrowseUpdate(invalid, {manifest: previous, pages: new Map()}), /previous browse row/);
  const prod = createFirestoreCatalogStore({projectId: "production"});
  await assert.rejects(prod.publishBrowseCatalog("token", time(0)), /development/);
});

async function exercisePublisher(store, titles) {
  const initial = await store.acquire(time(0));
  const {token} = initial;
  for (let i = 0; i < titles; i += 200) {
    const rows = Array.from({length: Math.min(200, titles - i)}, (_, n) => show(1 + i + n));
    await store.apply(token, rows.map(row => [showPath(row.showID), row]));
  }
  await store.apply(token, [[showPath(1), verified(1)], [workPath(1), work],
    [CONTROL, {scanDone: true}], [DISCOVER_PATH, {schemaVersion: 1, publishedAt: time(0), cards: [show(1)]}]]);
  const seed = await store.publishBrowseCatalog(token, time(0));
  assert.equal(seed.status, "published");
  assert.equal(seed.showReads, titles);
  assert.equal(seed.workReads, 1);
  assert.equal(seed.writes, 2 + Math.ceil(titles / 24));
  const before = await store.readCampaign(prefix + "genre-35-0");
  const quiet = await store.publishBrowseCatalog(token, time(1));
  assert.equal(quiet.writes, 1);
  assert.deepEqual(await store.readCampaign(prefix + "genre-35-0"), before);
  assert.equal((await store.readCampaign(BROWSE_MANIFEST_PATH)).publishedAt, time(1));

  await store.apply(token, [[CONTROL, {token: null, leaseUntil: null}]]);
  // A failed shared feed cannot extend the aged proof. The normal scheduled
  // route still refreshes the catalog without additional per-title requests.
  const calls = [];
  const source = {
    listChanges: async () => { calls.push("feed"); throw new Error("Unavailable"); },
    discover: async () => { calls.push("ranking"); return [1]; },
  };
  const run = await runCatalogJob({store, source, now: time(50), publishBrowse: true});
  assert.deepEqual(calls, ["feed", "ranking"]);
  assert.equal(run.browseCatalog.status, "published");
  assert.equal(run.browseCatalog.deletes, 1);
  assert.equal(run.browseCatalog.writes, 2);
  const after = await store.readCampaign(BROWSE_MANIFEST_PATH);
  assert.deepEqual(after.rows.map(row => row.id), ["genre-35"]);
  assert.equal(after.featured[0].readinessV2, null);
  assert.equal(await store.readCampaign(prefix + "ready-0"), undefined);
  assert.deepEqual(await store.readCampaign(prefix + "genre-35-0"), before);
  const last = await store.readCampaign(prefix + "genre-35-" + (after.rows[0].pages.length - 1));
  assert.deepEqual(last.cards.at(-1), after.featured[0]);
}

test("seeding and daily refresh preserve unchanged pages and remove revoked Ready paths", async () => {
  await exercisePublisher(createMemoryCatalogStore(), 53);
});

test("projected Firestore publisher atomically refreshes 26 genre pages in an isolated emulator", {
  skip: !/^127\.0\.0\.1:\d+$/.test(process.env.FIRESTORE_EMULATOR_HOST ?? ""),
}, async t => {
  const {Firestore} = require("firebase-admin/firestore");
  const db = new Firestore({projectId: "demo-browse-" + randomBytes(5).toString("hex")});
  t.after(() => db.terminate());
  await exercisePublisher(createFirestoreCatalogStore(db), 603);
});

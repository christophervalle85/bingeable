"use strict";

const assert = require("node:assert/strict");
const {randomBytes} = require("node:crypto");
const test = require("node:test");
const {BROWSE_MANIFEST_PATH, ROW_FRONT_SIZE, buildBrowseCatalog, planBrowseUpdate} = require("../discover-browse");
const {createMemoryCatalogStore, createFirestoreCatalogStore, CONTROL, showPath, workPath} = require("../catalog-store");
const {runCatalogJob} = require("./catalog-job-fixture.cjs");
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

function rowCards(built) {
  return new Map(built.manifest.rows.map(row => [row.id,
    row.pages.flatMap((_, i) => built.pages.get(prefix + row.id + "-" + i).cards.map(c => c.showID))]));
}

test("each row opens with shows no other row or Featured card leads with", () => {
  const crime = {id: 80, name: "Crime"};
  const mystery = {id: 9648, name: "Mystery"};
  // 60 popular titles share all four genres; each genre also has 10 titles of its own.
  const shared = Array.from({length: 60}, (_, i) => ({...show(1000 - i), genres: [comedy, drama, crime, mystery]}));
  const own = [comedy, drama, crime, mystery].flatMap((genre, g) =>
    Array.from({length: 10}, (_, i) => ({...show(100 + g * 10 + i), genres: [genre]})));
  const featuredPage = {schemaVersion: 1, cards: [show(1000), show(999)]};
  const input = {shows: [...shared, ...own], works: new Map(), featuredPage, publishedAt: time(1)};
  const built = buildBrowseCatalog(input);
  assert.deepEqual(built, buildBrowseCatalog({...input, shows: [...input.shows].reverse()}));

  const before = new Map([[35, 70], [18, 70], [80, 70], [9648, 70]]);
  const rows = rowCards(built);
  const fronts = [...rows.values()].map(ids => ids.slice(0, ROW_FRONT_SIZE));
  const leads = fronts.flat();
  assert.equal(new Set(leads).size, leads.length);
  assert.ok(!leads.includes(1000) && !leads.includes(999));
  for (const [genre, count] of before) {
    const ids = rows.get("genre-" + genre);
    assert.equal(ids.length, count);
    assert.equal(new Set(ids).size, count);
    assert.equal(built.manifest.rows.find(r => r.id === "genre-" + genre).count, count);
    // Same-size rows choose in display order, so Comedy takes the most popular unclaimed titles.
    const front = ids.slice(0, ROW_FRONT_SIZE);
    const rest = ids.slice(ROW_FRONT_SIZE);
    assert.deepEqual(front, [...front].sort((a, b) => b - a));
    assert.deepEqual(rest, [...rest].sort((a, b) => b - a));
  }
  assert.deepEqual(rows.get("genre-35").slice(0, ROW_FRONT_SIZE), [998, 997, 996, 995, 994, 993, 992, 991]);
  assert.deepEqual(rows.get("genre-18").slice(0, ROW_FRONT_SIZE), [990, 989, 988, 987, 986, 985, 984, 983]);
  // Featured titles still lead the rest of each row they belong to.
  assert.deepEqual(rows.get("genre-35").slice(ROW_FRONT_SIZE, ROW_FRONT_SIZE + 3), [1000, 999, 990]);
});

test("a small row chooses first and keeps every member when it runs short", () => {
  const western = {id: 37, name: "Western"};
  // 30 comedies; the three most popular are also the only Westerns.
  const shows = Array.from({length: 30}, (_, i) =>
    ({...show(500 - i), genres: i < 3 ? [comedy, western] : [comedy]}));
  const featuredPage = {schemaVersion: 1, cards: [show(500)]};
  const built = buildBrowseCatalog({shows, works: new Map(), featuredPage, publishedAt: time(1)});
  const rows = rowCards(built);
  // Western cannot avoid Featured: its only other titles lead, then the claimed one follows.
  assert.deepEqual(rows.get("genre-37"), [499, 498, 500]);
  const comedyIDs = rows.get("genre-35");
  assert.equal(comedyIDs.length, 30);
  assert.deepEqual(comedyIDs.slice(0, 3), [497, 496, 495]);
  assert.ok(comedyIDs.includes(500) && comedyIDs.includes(499) && comedyIDs.includes(498));
});

test("claim order runs from small rows to large without changing display order", () => {
  // 12 popular titles in Comedy and Drama, two of them Ready; then 30 comedies and 10 dramas of their own.
  const both = Array.from({length: 12}, (_, i) => ({...show(911 - i), genres: [comedy, drama]}));
  for (const id of [900, 901]) both[911 - id] = {...verified(id), voteCount: id, genres: [comedy, drama]};
  const shows = [...both,
    ...Array.from({length: 30}, (_, i) => ({...show(100 + i), genres: [comedy]})),
    ...Array.from({length: 10}, (_, i) => ({...show(200 + i), genres: [drama]}))];
  const works = new Map([[900, work], [901, work]]);
  const built = buildBrowseCatalog({shows, works, featuredPage: null, publishedAt: time(1)});
  assert.deepEqual(built.manifest.rows.map(r => r.id), ["ready", "genre-35", "genre-18"]);
  const rows = rowCards(built);
  assert.deepEqual(rows.get("ready"), [901, 900]);
  // Drama (22) claims before the larger Comedy (42), although Comedy is displayed first.
  assert.deepEqual(rows.get("genre-18").slice(0, ROW_FRONT_SIZE), [911, 910, 909, 908, 907, 906, 905, 904]);
  assert.deepEqual(rows.get("genre-35").slice(0, ROW_FRONT_SIZE), [903, 902, 129, 128, 127, 126, 125, 124]);
  assert.deepEqual(rows.get("genre-35").slice(ROW_FRONT_SIZE, ROW_FRONT_SIZE + 3), [911, 910, 909]);
  assert.deepEqual(built.manifest.rows.map(r => r.count), [2, 42, 22]);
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
  // Only projects the settings table opens may publish: the open ones get past
  // the check and reach the database.
  const publish = projectId => createFirestoreCatalogStore({projectId,
    runTransaction: async () => { throw new Error("reached the database"); }}).publishBrowseCatalog("token", time(0));
  for (const projectId of ["bingeable-b8e5e", "bingeable-prod"]) await assert.rejects(publish(projectId), /reached the database/);
  for (const projectId of ["production", "bingeable-prod2", ""]) await assert.rejects(publish(projectId), /off for this project/);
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

// ---- Caption report (catalog gap recovery, Phase 1) -------------------------

const {createHash} = require("node:crypto");
const {BROWSE_WORK_FIELDS} = require("../discover-browse");
const {captionFixture} = require("./caption-fixture.cjs");

test("the caption fixture's manifest and pages are byte-identical to the build before the caption report", () => {
  const built = buildBrowseCatalog(captionFixture());
  const bytes = JSON.stringify({manifest: built.manifest, pages: [...built.pages]});
  // Digest taken from this input with the code before this change (main at cc35c77).
  assert.equal(createHash("sha256").update(bytes).digest("hex"),
    "bed8088647f39e5f3891c1c1c8ebdf21aba3011bbc6a1e30cdea9d3ae66296cc");
  assert.ok(!bytes.includes("captions") && !bytes.includes("windowAt") && !bytes.includes("notAdopted"));
});

function captionSnapshot(publishedAt) {
  const zero = {fullSeasons: [], seasonProofs: [], watchThroughSeason: 0, verifiedSeasonCount: 0,
    fullSeasonCount: 0, exactUntil: time(72), label: null};
  function sample(id, fields, seasonCount = 3) {
    const {readinessV2} = verified(id);
    return {showID: id, name: "Show " + id, seasonCount, genres: [comedy], readinessV2: {...readinessV2, ...fields}};
  }
  const shows = [
    sample(1, {}), // Verified season, unknown total.
    sample(2, zero),
    sample(3, {...zero, fullSeasonCount: null, verifiedAt: null}),
    sample(4, {fullSeries: true, lifecycle: "ended", fullSeasonCount: 1, label: "Full series"}, 1),
    sample(5, {...zero, lifecycle: "upcoming"}),
    sample(6, {invalidatedAt: time(0)}),
    sample(7, {sourceObservedAt: time(-240)}),
    sample(8, {...zero, exactUntil: time(24)}), // Zero cannot be guaranteed through the public lease.
  ];
  return buildBrowseCatalog({shows, works: new Map(shows.map(row => [row.showID, work])),
    featuredPage: {schemaVersion: 1, cards: [show(1)]}, publishedAt, showEvidence: true});
}

test("published cards and caption counts agree with the Swift fixtures across a clock-only update", () => {
  const {snapshots} = require("../../bingeableTests/DiscoverCaptionFixtures.json");
  assert.equal(snapshots.length, 2);
  for (const [i, expected] of snapshots.entries()) {
    const {manifest, pages, captions} = captionSnapshot(time(1 + i * 6));
    assert.deepEqual(manifest, expected.manifest);
    assert.deepEqual(Object.fromEntries([...pages].map(([path, page]) => [path.split("/")[1], page])), expected.pages);
    assert.equal(captions.visible, Object.keys(expected.labels).length);
    assert.equal(captions.shown, expected.shown);
    assert.equal(captions.displayable, expected.displayable);
    assert.equal(captions.insufficientVerification, expected.insufficientVerification);
    assert.equal(captions.expired, 1);
    assert.equal(captions.other, 1);
  }
  const withoutExpiry = page => JSON.stringify(page.cards, (key, value) => key === "expiresAt" ? undefined : value);
  for (const [id, page] of Object.entries(snapshots[0].pages)) {
    const replacement = snapshots[1].pages[id];
    assert.notEqual(page.digest, replacement.digest);
    assert.equal(withoutExpiry(page), withoutExpiry(replacement));
  }
});

test("a withdrawn v2 verdict suppresses legacy captions and a v2 zero needs a declared season", () => {
  const readiness = {...verified(1).readinessV2, ruleVersion: 1, expiresAt: time(12)};
  const shows = [
    {...show(1), readiness},
    {...show(2), readiness, readinessV2: null},
    {...show(3), readinessV2: {...verified(3).readinessV2, fullSeasons: [], seasonProofs: [],
      watchThroughSeason: 0, verifiedSeasonCount: 0, fullSeasonCount: 0, exactUntil: time(72), label: null}},
  ];
  const {captions} = buildBrowseCatalog({shows, works: new Map([[3, work]]), publishedAt: time(1)});
  assert.equal(captions.visible, 3);
  assert.equal(captions.shown, 1);
  assert.equal(captions.displayable, 1);
  assert.equal(captions.insufficientVerification, 1);
});

test("captions counts Featured and each row's first 8 cards once, by reason, with window ages", () => {
  const fixture = captionFixture();
  const {manifest, pages, captions} = buildBrowseCatalog(fixture);
  // The visible set, worked out from the published manifest and pages.
  const visible = new Set(manifest.featured.map(card => card.showID));
  for (const row of manifest.rows) {
    for (const card of pages.get(prefix + row.id + "-0").cards.slice(0, ROW_FRONT_SIZE)) visible.add(card.showID);
  }
  const expected = {visible: visible.size, shown: 0, displayable: 2, insufficientVerification: 0,
    window: 0, pendingRefresh: 0, recheck: 0, cutoff: 0, expired: 0,
    notAdopted: 0, other: 0};
  for (const id of visible) {
    const reason = id === 99 ? "notAdopted" : fixture.cases.find(([caseID]) => caseID === id)[3];
    expected[reason ?? "shown"]++;
  }
  // Windows set at 04:00 and 08:00 are 6 h and 2 h old at 10:00; show 5's has no windowAt.
  assert.deepEqual(captions, {...expected, windowAgeMaxHours: 6, windowAgeMedianHours: 4, windowAgeUnknown: 1});
  assert.equal(captions.visible, 13);
  assert.equal(captions.shown, 2);
  // Shown cards are exactly those publishing a second-version summary.
  const shownCards = [...visible].filter(id => [...pages.values()].some(page =>
    page.cards.some(card => card.showID === id && card.readinessV2)));
  assert.equal(shownCards.length, captions.shown);
});

test("window ages: one window gives max and median alike; none gives null; future or bad windowAt is unknown", () => {
  const base = verified(1);
  const run = works => buildBrowseCatalog({shows: [base, verified(2), verified(3)], works, featuredPage: null,
    publishedAt: time(10)}).captions;
  const windowed = windowAt => ({...work, window: {startDate: "2026-12-05", endDate: "2026-12-05"}, windowAt});
  assert.deepEqual(pick(run(new Map([[1, windowed(time(7))], [2, work], [3, work]]))), [3, 3, 0]);
  assert.deepEqual(pick(run(new Map([[1, work], [2, work], [3, work]]))), [null, null, 0]);
  assert.deepEqual(pick(run(new Map([[1, windowed(time(11))], [2, windowed("not a time")], [3, windowed(time(9))]]))),
    [1, 1, 2]);
  function pick(captions) {
    return [captions.windowAgeMaxHours, captions.windowAgeMedianHours, captions.windowAgeUnknown];
  }
});

test("the browse publisher reads windowAt and reports captions in the run log only", async () => {
  assert.ok(BROWSE_WORK_FIELDS.includes("windowAt"));
  const store = createMemoryCatalogStore({shows: [verified(1)]});
  const {token} = await store.acquire(time(0));
  await store.apply(token, [[workPath(1), {...work, window: {startDate: "2026-12-05", endDate: "2026-12-05"},
    windowAt: time(0)}]]);
  const result = await store.publishBrowseCatalog(token, time(1));
  assert.equal(result.status, "published");
  assert.equal(result.captions.window, 1);
  assert.equal(result.captions.windowAgeMaxHours, 1);
  const manifest = await store.readCampaign(BROWSE_MANIFEST_PATH);
  assert.ok(!JSON.stringify(manifest).includes("captions"));
});

// ---- Per-show caption lease (CATALOG_SHOW_EVIDENCE) -------------------------

const {MAX_VISIBLE_IDS} = require("../discover-browse");

test("AC3: with the switch on, Browse shows captions the window, gap cutoff and heartbeat used to hide", () => {
  const fixture = captionFixture();
  const off = buildBrowseCatalog(fixture);
  const on = buildBrowseCatalog({...fixture, showEvidence: true});
  // Windowed (3, 4, 5), pre-cutoff (9) and heartbeat-expired (10) shows are all inside their lease.
  assert.deepEqual({window: off.captions.window, cutoff: off.captions.cutoff, expired: off.captions.expired},
    {window: 3, cutoff: 1, expired: 1});
  assert.deepEqual({window: on.captions.window, cutoff: on.captions.cutoff, expired: on.captions.expired},
    {window: 0, cutoff: 0, expired: 0});
  assert.equal(on.captions.shown, off.captions.shown + 5);
  const captioned = built => [...built.pages.values()].flatMap(page => page.cards)
    .filter(card => card.readinessV2).map(card => card.showID);
  assert.deepEqual([...new Set(captioned(off))].sort((a, b) => a - b), [1, 2]);
  assert.deepEqual([...new Set(captioned(on))].sort((a, b) => a - b), [1, 2, 3, 4, 5, 9, 10]);
  // Every caption ends within 48 h of the publish.
  for (const page of on.pages.values()) for (const card of page.cards) {
    if (!card.readinessV2) continue;
    assert.ok(card.readinessV2.expiresAt > fixture.publishedAt);
    assert.ok(Date.parse(card.readinessV2.expiresAt) <= Date.parse(fixture.publishedAt) + 48 * 3600000);
  }
});

test("AC15/AC27: the on-screen IDs and tier counts are returned only with the switch on, and never published", () => {
  const fixture = captionFixture();
  const off = buildBrowseCatalog(fixture);
  assert.deepEqual(Object.keys(off), ["manifest", "pages", "titleCount", "captions"]);
  const on = buildBrowseCatalog({...fixture, showEvidence: true});
  assert.deepEqual(Object.keys(on), ["manifest", "pages", "titleCount", "captions", "visibleIDs", "evidence"]);
  // The same set the caption report counts: Featured and each row's first 8.
  const visible = new Set(on.manifest.featured.map(card => card.showID));
  for (const row of on.manifest.rows) {
    for (const card of on.pages.get(prefix + row.id + "-0").cards.slice(0, ROW_FRONT_SIZE)) visible.add(card.showID);
  }
  assert.deepEqual([...on.visibleIDs].sort((a, b) => a - b), [...visible].sort((a, b) => a - b));
  assert.equal(on.visibleIDs.length, on.captions.visible);
  assert.ok(on.visibleIDs.length <= MAX_VISIBLE_IDS && on.visibleIDs.every(id => Number.isSafeInteger(id) && id > 0));
  // Tier counts under the three fixed names only: the 12 fixture shows with a second-version summary are all idle.
  assert.deepEqual(on.evidence, {tiers: {airing: 0, open: 12, closed: 0}, expired: 0});
  const bytes = JSON.stringify({manifest: on.manifest, pages: [...on.pages]});
  for (const word of ["freshUntil", "visibleIDs", "evidence", "tiers", "captions"]) assert.ok(!bytes.includes(word), word);
});

test("AC27: tier counts use fixed names whatever a show's status text is, and count leases that ran out", () => {
  const stamp = time(-24 * 40); // 40 days before the publish
  const aged = (id, fields) => {
    const row = verified(id);
    return {...row, ...fields, readinessV2: {...row.readinessV2, sourceObservedAt: stamp, verifiedAt: stamp,
      seasonProofs: [{seasonNumber: 1, observedAt: stamp}], ...fields.readinessV2}};
  };
  const shows = [verified(1), {...verified(2), lastAirDate: new Date(Date.parse(time(0)) - 86400000)},
    aged(3, {status: "returning"}), aged(4, {status: "ended", readinessV2: {lifecycle: "ended"}}),
    {...verified(5), status: "constructor"}, {...verified(6), status: "toString\n{\"evil\":1}"}, show(7)];
  const works = new Map(shows.map(row => [row.showID, work]));
  const built = buildBrowseCatalog({shows, works, featuredPage: null, publishedAt: time(1), showEvidence: true});
  assert.deepEqual(Object.keys(built.evidence), ["tiers", "expired"]);
  assert.deepEqual(Object.keys(built.evidence.tiers), ["airing", "open", "closed"]);
  assert.deepEqual(built.evidence, {tiers: {airing: 1, open: 4, closed: 1}, expired: 2});
  assert.equal(built.captions.expired, 2);
  assert.ok(!JSON.stringify([built.evidence, built.captions]).includes("constructor"));
});

test("AC15/AC28: the browse publish writes browseVisible only with the switch on, and only while it holds the lease", async () => {
  const store = createMemoryCatalogStore({shows: [verified(1), verified(2), show(3)]});
  const first = await store.acquire(time(0));
  await store.apply(first.token, [[workPath(1), work], [workPath(2), work]]);
  const off = await store.publishBrowseCatalog(first.token, time(1));
  assert.equal(off.status, "published");
  assert.equal(off.evidence, undefined);
  assert.equal(Object.hasOwn(await store.readDocument(CONTROL), "browseVisible"), false);

  const on = await store.publishBrowseCatalog(first.token, time(2), {showEvidence: true});
  assert.equal(on.status, "published");
  assert.deepEqual(on.evidence, {tiers: {airing: 0, open: 2, closed: 0}, expired: 0});
  assert.deepEqual((await store.readDocument(CONTROL)).browseVisible.sort(), [1, 2, 3]);
  // The run report carries counts, not the list.
  assert.ok(!Object.values(on).some(Array.isArray) && on.visibleIDs === undefined);
  assert.ok(!JSON.stringify(await store.readCampaign(BROWSE_MANIFEST_PATH)).includes("browseVisible"));

  // A run that lost its lease publishes nothing and leaves the list alone.
  await store.apply(first.token, [[showPath(4), verified(4)], [workPath(4), work]]);
  const second = await store.acquire(time(3));
  await assert.rejects(store.publishBrowseCatalog(first.token, time(4), {showEvidence: true}), /lease lost/);
  assert.deepEqual((await store.readDocument(CONTROL)).browseVisible.sort(), [1, 2, 3]);
  // A publish that writes no pages writes no list either.
  assert.equal((await store.publishBrowseCatalog(second.token, time(1), {showEvidence: true})).status, "newer_page");
  assert.deepEqual((await store.readDocument(CONTROL)).browseVisible.sort(), [1, 2, 3]);
  await store.publishBrowseCatalog(second.token, time(5), {showEvidence: true});
  assert.deepEqual((await store.readDocument(CONTROL)).browseVisible.sort(), [1, 2, 3, 4]);
});

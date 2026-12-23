"use strict";

const assert = require("node:assert/strict");
const test = require("node:test");
const {buildDiscoverPage, rankedIDs, DISCOVER_PATH} = require("../discover-page");
const {createMemoryCatalogStore, CONTROL} = require("../catalog-store");
const {runCatalogJob} = require("./catalog-job-fixture.cjs");
const {createCatalogSource} = require("../catalog-source");

const at = "2026-12-03T10:00:00.000Z";
const later = "2026-12-03T16:00:00.000Z";
const show = id => ({showID: id, name: "Title " + id});
const ended = {ruleVersion: 1, lifecycle: "ended", fullSeasons: [1, 2], fullSeries: true,
  verifiedSeasonCount: 2, fullSeasonCount: 2, watchThroughSeason: 2, label: "Full series",
  sourceObservedAt: at, verifiedAt: at, expiresAt: null};
const single = row => buildDiscoverPage([1], [{...show(1), ...row}], later).cards[0];

test("publication preserves first-seen rank, caps reads at 24 candidates, and replaces obsolete fields", async () => {
  const ids = Array.from({length: 35}, (_, i) => 35 - i);
  const store = createMemoryCatalogStore({shows: ids.filter(id => id !== 33).map(show)});
  const {token} = await store.acquire(at);
  await store.apply(token, [[DISCOVER_PATH, {oldPrivateField: "never copy", publishedAt: at, cards: []}]]);
  const ranking = [35, 34, ...ids];
  assert.deepEqual(rankedIDs(ranking), ids.slice(0, 24));
  assert.equal(await store.publishDiscoverPage(token, ranking, later), "published");
  const doc = await store.readDiscoverPage();
  assert.deepEqual(Object.keys(doc).sort(), ["cards", "publishedAt", "schemaVersion"]);
  assert.equal(doc.publishedAt, later);
  assert.deepEqual(doc.cards.map(card => card.showID), ids.slice(0, 24).filter(id => id !== 33));
});

test("card projection bounds text, validates artwork and dates, and only includes allowlisted public fields", () => {
  const card = single({name: " 🌎 ".repeat(300), overview: "x".repeat(5000),
    genres: [{id: 18, name: "Drama", details: {secret: "secret"}}, {id: 18, name: "Duplicate"}, {id: 2, name: 5}],
    posterPath: "https://attacker.invalid/secret", backdropPath: "/safe_name-12.jpg",
    episodeCount: 10, seasonCount: 2, voteCount: 50, voteAverage: 7.5,
    lastAirDate: {toDate: () => new Date(at)}, secret: "credential", profile: {email: "private"},
    readiness: {...ended, secret: "secret", episodes: ["secret"]}});
  assert.equal(Array.from(card.name).length, 200);
  assert.equal(card.overview.length, 400);
  assert.deepEqual(card.genres, [{id: 18, name: "Drama"}]);
  assert.equal(card.posterPath, undefined);
  assert.equal(card.backdropPath, "/safe_name-12.jpg");
  assert.equal(card.lastAirDate, at);
  assert.deepEqual(card.readiness, ended);
  assert.ok(!JSON.stringify(card).includes("secret") && !JSON.stringify(card).includes("private"));
  assert.equal(single({posterPath: "/../hidden.png", lastAirDate: "2026-02-30T00:00:00Z"}).lastAirDate, undefined);
  assert.equal(single({posterPath: "/../../host/image.jpg", voteAverage: 11}).posterPath, undefined);
});

test("legacy, invalidated, expired, inconsistent and unsupported summaries never publish positive readiness", () => {
  const temporary = {...ended, lifecycle: "ongoing", fullSeries: false, label: "2 full seasons", fullSeasonCount: null,
    expiresAt: "2026-12-04T10:00:00.000Z"};
  assert.deepEqual(single({seasonCount: 3, readiness: temporary}).readiness, temporary);
  for (const readiness of [undefined, {status: "Ended"}, {...ended, invalidatedAt: at}, {...ended, ruleVersion: 2},
    {...ended, fullSeasons: [1, 1]}, {...ended, sourceObservedAt: null}, {...ended, verifiedAt: null},
    {...ended, expiresAt: later}, {...ended, fullSeasonCount: 1}, {...ended, watchThroughSeason: 1},
    {...ended, label: "unexpected"}, {...ended, lifecycle: "ongoing"}, {...temporary, expiresAt: null},
    {...temporary, expiresAt: "2030-01-01T00:00:00.000Z"}, {...temporary, expiresAt: later}]) {
    const card = single({seasonCount: 2, readiness});
    assert.equal(card.name, "Title 1");
    assert.equal(card.readiness, undefined);
  }
  assert.equal(single({schemaVersion: 2, seasonCount: 2, readiness: ended}).readiness, undefined);
  assert.equal(single({seasonCount: 2, readiness: ended, sourceUpdatedAt: later}).readiness, undefined);
  assert.equal(single({seasonCount: 2, readiness: ended, status: "returning"}).readiness, undefined);
  const unconfirmed = single({seasonCount: 2, readiness: ended, nextEpisodeAirDate: later});
  assert.equal(unconfirmed.readiness, undefined);
});

test("an existing page survives unpublishable ranked records, a superseded lease and older output", async () => {
  const store = createMemoryCatalogStore({shows: [show(1)]});
  const first = await store.acquire(at);
  await store.publishDiscoverPage(first.token, [1], at);
  const initial = await store.readDiscoverPage();
  assert.equal(await store.publishDiscoverPage(first.token, [2, 3], later), "no_publishable_cards");
  assert.deepEqual(await store.readDiscoverPage(), initial);
  const second = await store.acquire(later);
  assert.equal(await store.publishDiscoverPage(second.token, [], at), "newer_page");
  await assert.rejects(store.publishDiscoverPage(first.token, [], later), /lease/);
  assert.deepEqual(await store.readDiscoverPage(), initial);
  assert.equal(await store.publishDiscoverPage(second.token, [], later), "published");
  assert.deepEqual(await store.readDiscoverPage(), {schemaVersion: 1, publishedAt: later, cards: []});
});

test("a failed or malformed ranking preserves the good page; a genuinely empty pair publishes empty", async () => {
  const store = createMemoryCatalogStore({shows: [show(1)]});
  const {token} = await store.acquire(at);
  await store.publishDiscoverPage(token, [1], at);
  await store.apply(token, [[CONTROL, {token: null, leaseUntil: null, scanDone: true}]]);
  const first = await store.readDiscoverPage();
  for (const [index, failure] of ["http", "invalid", "empty"].entries()) {
    const routes = [];
    const source = createCatalogSource({apiKey: "unused-offline", fetchImpl: async url => {
      routes.push(url.pathname);
      if (url.pathname === "/3/tv/changes") return new Response(JSON.stringify({page: 1, total_pages: 1, results: []}));
      assert.ok(["/3/trending/tv/week", "/3/tv/popular"].includes(url.pathname));
      if (url.pathname === "/3/tv/popular" && failure === "http") return {ok: false, status: 503};
      return {ok: true, json: () => ({results: url.pathname === "/3/tv/popular" && failure === "invalid" ? [{id: -1}] : []})};
    }});
    const result = await runCatalogJob({store, source, now: new Date(Date.parse(at) + (index + 1) * 3600000)});
    assert.equal(routes.length, 3);
    if (failure === "empty") {
      assert.deepEqual(result.errors, []);
      assert.deepEqual((await store.readDiscoverPage()).cards, []);
    } else {
      assert.deepEqual(result.errors, ["Discovery unavailable"]);
      assert.deepEqual(await store.readDiscoverPage(), first);
    }
  }
});

test("mixed ranking rows queue the valid titles from both lists and preserve the published page", async () => {
  const store = createMemoryCatalogStore({shows: [show(1)]});
  const {token} = await store.acquire(at);
  await store.publishDiscoverPage(token, [1], at);
  await store.apply(token, [[CONTROL, {token: null, leaseUntil: null, scanDone: true}]]);
  const firstPage = await store.readDiscoverPage();
  const routes = [];
  const source = createCatalogSource({apiKey: "offline", requestLimit: 3, fetchImpl: async url => {
    const path = url.pathname;
    routes.push(path);
    const pages = {
      "/3/tv/changes": {page: 1, total_pages: 1, results: []},
      "/3/trending/tv/week": {results: [{id: 1396}, {id: -1}]},
      "/3/tv/popular": {results: [null, {id: 1396}, {id: 2}]},
    };
    return new Response(JSON.stringify(pages[path]));
  }});
  const result = await runCatalogJob({store, source, now: later});
  assert.deepEqual(routes, ["/3/tv/changes", "/3/trending/tv/week", "/3/tv/popular"]);
  assert.deepEqual(result.errors, ["Discovery unavailable"]);
  assert.equal((await store.readWork(1396)).dueAt, later);
  assert.equal((await store.readWork(2)).dueAt, later);
  assert.equal(await store.readWork(-1), undefined);
  assert.deepEqual(await store.readDiscoverPage(), firstPage);
});

test("a failed ranking retains order while a pending change withdraws the old full-series label", async () => {
  const store = createMemoryCatalogStore({shows: [{...show(1), seasonCount: 2, readiness: ended}, show(2)]});
  const {token} = await store.acquire(at);
  await store.publishDiscoverPage(token, [2, 1], at);
  assert.equal((await store.readDiscoverPage()).cards[1].readiness.label, "Full series");
  await store.apply(token, [[CONTROL, {token: null, leaseUntil: null, scanDone: true}]]);
  const calls = [];
  const source = createCatalogSource({apiKey: "offline", requestLimit: 3, fetchImpl: async url => {
    calls.push(url.pathname);
    if (url.pathname === "/3/tv/changes") {
      return new Response(JSON.stringify({page: 1, total_pages: 1, results: [{id: 1}]}));
    }
    if (url.pathname === "/3/tv/popular") return {ok: false, status: 503};
    return {ok: true, json: () => ({results: [{id: 99, name: "Incomplete rank"}]})};
  }});
  const report = await runCatalogJob({store, source, now: later});
  assert.deepEqual(report.errors, ["Discovery unavailable"]);
  assert.equal(calls.length, 3);
  const page = await store.readDiscoverPage();
  assert.deepEqual(page.cards.map(card => card.showID), [2, 1]);
  assert.equal(page.cards[1].readiness, undefined);
  assert.equal(page.publishedAt, later);
  // Withdrawn by the change window, not by a feed gap.
  assert.equal(report.changeGaps, 0);
  assert.ok((await store.readWork(1)).window);
});

// ---- Caption reasons (catalog gap recovery, Phase 1) ------------------------

const {createHash} = require("node:crypto");
const {servingContext, publicReadiness, readinessResult, captionReason, CAPTION_REASONS} = require("../discover-page");
const {captionFixture} = require("./caption-fixture.cjs");

test("the Discover page for the caption fixture is byte-identical to the page before caption reasons", () => {
  const {cases, shows, works, control, publishedAt} = captionFixture();
  const page = buildDiscoverPage(cases.map(([id]) => id), shows, publishedAt,
    shows.map(row => servingContext(row, works.get(row.showID), control)));
  // Digest taken from this input with the code before this change (main at cc35c77).
  assert.equal(createHash("sha256").update(JSON.stringify(page)).digest("hex"),
    "667f24fe6e2c37ddaf9c0789f27e2595988a5e549f4f47cade8855816d840c7d");
});

test("each fixture card gets its expected caption reason, and null exactly when it shows a caption", () => {
  const {cases, works, control, publishedAt} = captionFixture();
  for (const [id, row, work, expected] of cases) {
    const reason = captionReason(row, work, control, publishedAt);
    assert.equal(reason, expected, "show " + id);
    assert.ok(reason === null || CAPTION_REASONS.includes(reason));
    const card = buildDiscoverPage([id], [row], publishedAt, [servingContext(row, work, control)]).cards[0];
    assert.equal(reason === null, card.readinessV2 != null, "show " + id);
  }
});

test("the reason is null exactly when the value is non-null, and the value is what publicReadiness returns", () => {
  const temporary = {...ended, lifecycle: "ongoing", fullSeries: false, label: "2 full seasons", fullSeasonCount: null,
    expiresAt: "2026-12-04T10:00:00.000Z"};
  const v1 = [ended, temporary, undefined, {status: "Ended"}, {...ended, invalidatedAt: at}, {...ended, ruleVersion: 2},
    {...ended, fullSeasons: [1, 1]}, {...ended, sourceObservedAt: null}, {...ended, verifiedAt: null},
    {...ended, expiresAt: later}, {...ended, fullSeasonCount: 1}, {...ended, watchThroughSeason: 1},
    {...ended, label: "unexpected"}, {...ended, lifecycle: "ongoing"}, {...temporary, expiresAt: null},
    {...temporary, expiresAt: "2030-01-01T00:00:00.000Z"}, {...temporary, expiresAt: later}];
  const rows = v1.map(readiness => ({...show(1), seasonCount: 2, readiness}));
  const {shows, works, control, publishedAt} = captionFixture();
  const contexts = [undefined, {invalidBefore: at}, {invalidBefore: "2026-12-04T00:00:00.000Z"}, {invalidBefore: "bad"}];
  let checked = 0;
  for (const [row, time, version, context] of [
    ...rows.flatMap(row => contexts.map(context => [row, later, 1, context])),
    ...shows.flatMap(row => [[row, publishedAt, 2, servingContext(row, works.get(row.showID), control)],
      [row, publishedAt, 2, {assuredThrough: publishedAt}], [row, publishedAt, 2, {}],
      [row, publishedAt, 2, {invalidBefore: publishedAt, assuredThrough: publishedAt}]]),
  ]) {
    if (version === 2 && !row.readinessV2) continue;
    const result = readinessResult(row, time, version, context);
    assert.equal(result.reason === null, result.value !== null, JSON.stringify(result));
    assert.ok(result.reason === null || ["cutoff", "expired", "other"].includes(result.reason), result.reason);
    assert.deepEqual(result.value, publicReadiness(row, time, version, context));
    checked++;
  }
  assert.ok(checked > 100, String(checked));
  // Each reason publicReadiness can give is reached.
  assert.equal(readinessResult({...show(1), seasonCount: 2, readiness: ended}, later, 1, {invalidBefore: later}).reason, "cutoff");
  assert.equal(readinessResult({...show(1), seasonCount: 3, readiness: temporary}, "2026-12-05T00:00:00.000Z", 1).reason,
    "expired");
  assert.equal(readinessResult({...show(1), seasonCount: 2, readiness: {...ended, label: "x"}}, later, 1).reason, "other");
});

test("servingContext blocks exactly as before the reasons were split out", () => {
  // The expression servingContext used before this change.
  function blockedBefore(row, work, control) {
    const gap = control?.lastChangeGap;
    const closed = gap && /^\d{4}-\d{2}-\d{2}$/.test(gap.through) ? Date.parse(gap.through) : NaN;
    const cutoff = gap?.observedThrough ?? (Number.isFinite(closed) ? new Date(closed + 86400000).toISOString() : null);
    const adopted = row && Object.hasOwn(row, "readinessV2");
    const iso = typeof cutoff === "string" && /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,9})?Z$/.test(cutoff) &&
      Number.isFinite(Date.parse(cutoff));
    return Boolean(work?.window || work?.forceSeasonRefresh || work?.dirtySeasons?.length ||
      work?.stage?.recheckThrough || (gap && !iso) ||
      (adopted ? work?.active?.proofVersion !== 2 : control?.feedCurrent === false));
  }
  const rows = [undefined, show(1), {...show(1), readinessV2: null}, {...show(1), readinessV2: {}}];
  const works = [undefined, {}, {window: {}}, {forceSeasonRefresh: true}, {dirtySeasons: []}, {dirtySeasons: [2]},
    {stage: {recheckThrough: at}}, {active: {proofVersion: 2}}, {active: {proofVersion: 1}},
    {active: {proofVersion: 2}, window: null, forceSeasonRefresh: false}];
  const controls = [undefined, {}, {feedCurrent: false}, {feedCurrent: true},
    {lastChangeGap: {through: "2026-12-01"}}, {lastChangeGap: {through: "bad"}},
    {lastChangeGap: {observedThrough: at}}, {lastChangeGap: {observedThrough: "bad"}, feedCurrent: true}];
  for (const row of rows) for (const work of works) for (const control of controls) {
    assert.equal(servingContext(row, work, control).blocked, blockedBefore(row, work, control),
      JSON.stringify({row, work, control}));
  }
});

// ---- Per-show caption lease (CATALOG_SHOW_EVIDENCE) -------------------------

const {captionCases, time: fixtureTime, PUBLISHED_AT: PUBLISHED} = require("./caption-fixture.cjs");
const {makeCard} = require("../discover-page");
const {freshUntil, CAPTION_LEASE} = require("../catalog-schedule");

const ON = {showEvidence: true};
const HOUR = 3600000;
const DAY = 24 * HOUR;
const v2Work = {active: {proofVersion: 2}};
const plus = (stamp, ms) => new Date(Date.parse(stamp) + ms).toISOString();
// A stored show last refreshed at `observedAt`, with one verified season.
function evidenceRow(observedAt, fields = {}, summary = {}) {
  return {showID: 1, name: "Show 1", seasonCount: 3, status: "returning", readinessV2: {
    ruleVersion: 2, fullSeasons: [1], seasonProofs: [{seasonNumber: 1, observedAt}], lifecycle: "ongoing",
    verifiedAt: observedAt, sourceObservedAt: observedAt, expiresAt: null, verifiedSeasonCount: 1, fullSeries: false,
    watchThroughSeason: 1, fullSeasonCount: null, label: "Season 1 complete", ...summary}, ...fields};
}
const TIER_ROWS = {
  airing: observedAt => evidenceRow(observedAt, {lastAirDate: new Date(Date.parse(observedAt) - DAY)}),
  open: observedAt => evidenceRow(observedAt),
  closed: observedAt => evidenceRow(observedAt, {status: "ended"}, {lifecycle: "ended"}),
};
// The stale list state the old fence hides captions for.
const staleControl = publishedAt => ({feedCurrent: false, feedHealthyThrough: "2026-11-01T00:00:00.000Z",
  lastChangeGap: {from: "2026-12-04", through: "2026-12-05", observedThrough: publishedAt}, repair: {through: publishedAt, after: null}});
const listed = {...v2Work, window: {startDate: "2026-12-04", endDate: "2026-12-05"}, windowAt: fixtureTime(1)};

test("AC3: with the switch on, a listed show refreshed inside its lease keeps its Discover caption", async () => {
  const observedAt = fixtureTime(0);
  const publishedAt = fixtureTime(10);
  const row = TIER_ROWS.open(observedAt);
  const control = staleControl(publishedAt);
  // Off: the window blocks it, and without the window the gap cutoff does.
  assert.equal(captionReason(row, listed, control, publishedAt), "window");
  assert.equal(captionReason(row, v2Work, control, publishedAt), "cutoff");
  assert.equal(captionReason(row, listed, control, publishedAt, ON), null);
  const store = createMemoryCatalogStore({shows: [row]});
  const {token} = await store.acquire(observedAt);
  await store.apply(token, [["catalogReadinessWork/1", listed], [CONTROL, control]]);
  assert.equal(await store.publishDiscoverPage(token, [1], publishedAt), "published");
  assert.equal((await store.readDiscoverPage()).cards[0].readinessV2, null);
  assert.equal(await store.publishDiscoverPage(token, [1], plus(publishedAt, 1), [], ON), "published");
  const card = (await store.readDiscoverPage()).cards[0];
  assert.equal(card.readinessV2.label, "Season 1 complete");
  assert.equal(card.readinessV2.expiresAt, plus(publishedAt, 48 * HOUR + 1));
  assert.ok(!JSON.stringify(await store.readDiscoverPage()).includes("freshUntil"));
});

test("AC4: expiresAt is the earlier of publish + 48 h and refresh + lease, and the caption ends with the lease", () => {
  const observedAt = fixtureTime(0);
  for (const [tier, build] of Object.entries(TIER_ROWS)) {
    const row = build(observedAt);
    const lease = CAPTION_LEASE[tier];
    assert.equal(freshUntil(row), Date.parse(observedAt) + lease, tier);
    const publish = at => readinessResult(row, at, 2, servingContext(row, v2Work, {}, ON));
    const leaseEnd = plus(observedAt, lease);
    // Published early, publish + 48 h comes first (for airing, the lease itself is 48 h).
    const early = plus(observedAt, HOUR);
    assert.equal(publish(early).value.expiresAt, tier === "airing" ? leaseEnd : plus(early, 48 * HOUR), tier);
    // Within 48 h of the lease's end, the lease comes first.
    for (const before of [47 * HOUR, HOUR, 1]) {
      const result = publish(plus(leaseEnd, -before));
      assert.equal(result.reason, null, tier + " " + before);
      assert.equal(result.value.expiresAt, leaseEnd, tier + " " + before);
    }
    // At the lease's end, and one millisecond past it, there is no caption.
    for (const after of [0, 1, DAY]) {
      assert.deepEqual(publish(plus(leaseEnd, after)), {value: null, reason: "expired"}, tier + " +" + after);
      assert.equal(captionReason(row, v2Work, {}, plus(leaseEnd, after), ON), "expired");
      assert.equal(makeCard(1, row, plus(leaseEnd, after), servingContext(row, v2Work, {}, ON)).readinessV2, null);
    }
  }
});

test("AC5: with the switch on, private refresh state and missing adoption still block, by today's names", () => {
  const publishedAt = fixtureTime(10);
  const row = TIER_ROWS.open(fixtureTime(0));
  const control = staleControl(publishedAt);
  const legacy = {showID: 1, name: "Show 1", seasonCount: 2, readiness: {...ended, sourceObservedAt: fixtureTime(0),
    verifiedAt: fixtureTime(0)}};
  for (const [stored, work, reason] of [
    [row, {...v2Work, forceSeasonRefresh: true}, "pendingRefresh"],
    [row, {...v2Work, dirtySeasons: [2]}, "pendingRefresh"],
    [row, {...v2Work, stage: {recheckThrough: fixtureTime(1)}}, "recheck"],
    [row, {active: {proofVersion: 1}}, "notAdopted"],
    [row, undefined, "notAdopted"],
    [legacy, v2Work, "notAdopted"],
    [{showID: 1, name: "Show 1"}, v2Work, "notAdopted"],
  ]) {
    assert.equal(captionReason(stored, work, control, publishedAt, ON), reason, reason);
    const context = servingContext(stored, work, control, ON);
    assert.equal(context.blocked, true, reason);
    const card = makeCard(1, stored, publishedAt, context);
    assert.ok(!card.readinessV2 && card.readiness === undefined, reason);
  }
  // The same rows with the caption fixture: only the list-wide reasons go away.
  const expected = new Map([[3, null], [4, null], [5, null], [9, null], [10, null]]);
  for (const [id, stored, work, off] of captionCases()) {
    const reason = captionReason(stored, work, captionFixture().control, PUBLISHED, ON);
    assert.equal(reason, expected.has(id) ? expected.get(id) : off, "show " + id);
    assert.ok(reason === null || CAPTION_REASONS.includes(reason));
    const card = buildDiscoverPage([id], [stored], PUBLISHED, [servingContext(stored, work, captionFixture().control, ON)]).cards[0];
    assert.equal(reason === null, card.readinessV2 != null, "show " + id);
  }
  // Structural checks are unchanged: an invalidated or mislabelled summary is "other".
  const invalidated = evidenceRow(fixtureTime(0), {}, {invalidatedAt: fixtureTime(1)});
  assert.equal(captionReason(invalidated, v2Work, {}, publishedAt, ON), "other");
  assert.equal(captionReason(evidenceRow(fixtureTime(0), {status: "ended"}), v2Work, {}, publishedAt, ON), "other");
});

test("AC18: the lease fails closed, and every published caption stays inside its bounds", () => {
  const observedAt = fixtureTime(0);
  const publishedAt = fixtureTime(10);
  const row = TIER_ROWS.open(observedAt);
  // A context whose lease is unusable shows nothing, whatever else it says.
  for (const lease of [undefined, null, NaN, Infinity, -Infinity, "2026-12-20T00:00:00.000Z", {}, 0,
    Date.parse(publishedAt), Date.parse(publishedAt) - 1, Date.parse(observedAt) + 32 * DAY + 1, 8.64e15]) {
    assert.deepEqual(readinessResult(row, publishedAt, 2, {assuredThrough: publishedAt, freshUntil: lease}),
      {value: null, reason: "expired"}, String(lease));
  }
  assert.equal(readinessResult(row, publishedAt, 2, {freshUntil: Date.parse(publishedAt) + 1}).value.expiresAt,
    plus(publishedAt, 1));
  // Rows whose status and dates are whatever TMDB sent.
  const junk = [undefined, null, NaN, 5, "", "nope", "9999-12-31", new Date(NaN), new Date(8.64e15), {}, [],
    {toDate: () => "x"}, {toDate: () => new Date(8.64e15)}, new Date(Date.parse(observedAt) - DAY)];
  const statuses = [undefined, null, 5, {}, "", "returning", "ended", "canceled", "Ended\n\"evil\"", "zzz"];
  let published = 0;
  for (const status of statuses) for (const next of junk) for (const last of junk) {
    for (const lifecycle of ["ongoing", "ended", "canceled", "unknown"]) {
      const stored = evidenceRow(observedAt, {status, nextEpisodeAirDate: next, lastAirDate: last}, {lifecycle});
      for (const offset of [HOUR, 47 * HOUR, 49 * HOUR, 8 * DAY, 10 * DAY, 31 * DAY, 33 * DAY, 400 * DAY]) {
        const at = plus(observedAt, offset);
        let card;
        assert.doesNotThrow(() => { card = makeCard(1, stored, at, servingContext(stored, v2Work, {}, ON)); });
        const expiresAt = card.readinessV2?.expiresAt;
        if (expiresAt === undefined) continue;
        published++;
        assert.ok(at < expiresAt && Date.parse(expiresAt) <= Date.parse(at) + 48 * HOUR, expiresAt);
        assert.ok(Date.parse(expiresAt) <= Date.parse(observedAt) + 32 * DAY, expiresAt);
      }
    }
  }
  assert.ok(published > 1000, String(published));
});

test("AC26: the lease comes from the stored row, never from the row a search result is merged into", () => {
  const observedAt = fixtureTime(0);
  // Airing when stored: its 48 h lease is over three days later.
  const known = TIER_ROWS.airing(observedAt);
  const at = plus(observedAt, 3 * DAY);
  const context = servingContext(known, v2Work, {}, ON);
  assert.equal(context.freshUntil, Date.parse(observedAt) + 2 * DAY);
  // Merged fields that would make the show look idle (a 9-day lease) change nothing.
  const merged = {...known, lastAirDate: null, nextEpisodeAirDate: null, name: "Localized"};
  assert.equal(freshUntil(merged), Date.parse(observedAt) + 9 * DAY);
  const card = makeCard(1, merged, at, context);
  assert.equal(card.readinessV2, null);
  assert.ok(!JSON.stringify(makeCard(1, merged, plus(observedAt, HOUR), context)).includes("freshUntil"));
});

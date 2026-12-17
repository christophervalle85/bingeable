"use strict";

// Refreshing every show by age, shows on screen first (CATALOG_SHOW_EVIDENCE).
// Offline: the real source adapter over a local callback and the in-memory
// store.

const assert = require("node:assert/strict");
const net = require("node:net");
const {after, test} = require("node:test");

let networkAttempts = 0;
const originalConnect = net.Socket.prototype.connect;
const originalFetch = globalThis.fetch;
function blockNetwork() {
  networkAttempts++;
  throw new Error("The offline evidence tests attempted a network request");
}
net.Socket.prototype.connect = blockNetwork;
globalThis.fetch = blockNetwork;
after(() => {
  net.Socket.prototype.connect = originalConnect;
  globalThis.fetch = originalFetch;
  assert.equal(networkAttempts, 0);
});

const {CONTROL, createMemoryCatalogStore, workPath, showPath} = require("../catalog-store");
const {refreshTier, evidenceDue} = require("../catalog-schedule");
const {DAY, HOUR, iso, plus, dayOf, page, idsFrom, title, tmdb, showRequests, seasonRequests, tracked,
  seed} = require("./evidence-fixture.cjs");

const TODAY = "2026-12-10";
const NOW = TODAY + "T06:01:00.000Z";
const control = store => store.readDocument(CONTROL);
const pickEpisode = episode => ({id: episode.id, season_number: episode.season_number,
  episode_number: episode.episode_number, episode_type: episode.episode_type, air_date: episode.air_date});

const fullSeries = id => title(id, {status: "Ended", seasons: [{airDate: "2024-01-01", episodes: 3},
  {airDate: "2025-01-06", episodes: 3}]});
const idle = id => title(id, {seasons: [{airDate: "2025-01-06", episodes: 3}, {airDate: "2025-06-02", episodes: 3}]});
// A season in progress: episode `next` (1-based) airs `inDays` days after TODAY.
function airing(id, {episodes, next, inDays}) {
  const airDate = dayOf(TODAY, inDays - (next - 1) * 7);
  const row = title(id, {seasons: [{airDate, episodes}]});
  const list = row.seasons[0].episodes;
  row.show.next_episode_to_air = pickEpisode(list[next - 1]);
  row.show.last_episode_to_air = pickEpisode(list[next - 2]);
  row.show.last_air_date = list[next - 2].air_date;
  return row;
}

test("AC7/AC6: every published refresh leaves a time no later than the refresh plus its tier's interval", async () => {
  const titles = [fullSeries(11), idle(12), airing(13, {episodes: 8, next: 8, inDays: 0}),
    airing(14, {episodes: 6, next: 4, inDays: 4})];
  const world = tmdb({titles, ranking: [11, 12, 13, 14]});
  const store = createMemoryCatalogStore();
  const report = await world.run(store, NOW, {publishBrowse: true});
  assert.deepEqual(report.errors, []);
  assert.equal(report.published, 4);
  const expected = {
    11: ["closed", plus(NOW, 30 * DAY)], // a full series is checked again in 30 days
    12: ["open", plus(NOW, 7 * DAY)],
    13: ["airing", "2026-12-11T00:00:00.000Z"], // tonight's finale, due before the 24 h age refresh
    14: ["airing", plus(NOW, DAY)],
  };
  const limit = {airing: DAY, open: 7 * DAY, closed: 30 * DAY};
  for (const [key, [tier, dueAt]] of Object.entries(expected)) {
    const id = Number(key);
    const stored = await store.readShow(id);
    const work = await store.readWork(id);
    assert.equal(stored.readinessV2.sourceObservedAt, NOW);
    // The stored document gives the tier the refresh scheduled by.
    assert.equal(refreshTier(stored), tier, key);
    assert.equal(work.dueAt, dueAt, key);
    assert.equal(work.refreshDueAt, dueAt, key);
    assert.ok(typeof work.dueAt === "string" && Date.parse(work.dueAt) <= Date.parse(NOW) + limit[tier], key);
    if (id !== 13) assert.equal(work.dueAt, iso(evidenceDue(stored, NOW)), key);
  }
  assert.equal((await store.readShow(11)).readinessV2.fullSeries, true);
  assert.deepEqual((await store.readWork(13)).finaleCheck, {season: 1, episode: 8, airDate: TODAY});
  // AC17's log fields, and AC15's on-screen list.
  assert.deepEqual(report.browseCatalog.evidence, {tiers: {airing: 2, open: 1, closed: 1}, expired: 0});
  assert.deepEqual(report.evidence, {visibleSlotsUsed: 4, rescheduled: 0, failingAttempted: 0});
  assert.deepEqual([report.browseCatalog.captions.cutoff, report.browseCatalog.captions.window], [0, 0]);
  assert.equal(report.changeSlotsUsed, 0);
  assert.deepEqual((await control(store)).browseVisible.sort(), [11, 12, 13, 14]);
  assert.ok(!JSON.stringify(report).includes("browseVisible") && !JSON.stringify(report.browseCatalog).includes("[11"));

  // Six hours on nothing is due, the heartbeat is lost and a gap newer than every refresh is on
  // record. The old fence would hide all four; both publishes use each show's own lease.
  const next = plus(NOW, 6 * HOUR);
  await seed(store, plus(NOW, 3 * HOUR), [[CONTROL, {feedCurrent: false,
    lastChangeGap: {from: "2026-12-09", through: TODAY, observedThrough: plus(NOW, 3 * HOUR)}}]]);
  const again = await world.run(store, next, {publishBrowse: true});
  assert.deepEqual([again.errors, again.attempted, again.discoverPage, again.browseCatalog.status], [[], 0, "published", "published"]);
  const cards = (await store.readDiscoverPage()).cards;
  assert.deepEqual(cards.map(card => [card.showID, card.readinessV2?.label, card.readinessV2?.expiresAt]), [
    [11, "Full series", plus(next, 2 * DAY)], [12, "2 full seasons", plus(next, 2 * DAY)],
    // Airing: the 48 h lease ends before publish + 48 h.
    [13, null, plus(NOW, 2 * DAY)], [14, null, plus(NOW, 2 * DAY)]]);
  assert.deepEqual([again.browseCatalog.captions.visible, again.browseCatalog.captions.shown, again.browseCatalog.captions.cutoff],
    [4, 4, 0]);

  // The same run with the switch off schedules nothing for idle shows and saves no list.
  const off = createMemoryCatalogStore();
  const plain = await tmdb({titles, ranking: [11, 12, 13, 14]}).run(off, NOW, {showEvidence: false, publishBrowse: true});
  assert.equal(plain.published, 4);
  assert.deepEqual(await Promise.all([11, 12, 13, 14].map(async id => (await off.readWork(id)).dueAt)),
    [null, null, "2026-12-11T00:00:00.000Z", null]);
  assert.equal(Object.hasOwn(await control(off), "browseVisible"), false);
  assert.equal(Object.hasOwn(await control(off), "scheduleSweep"), false);
  assert.equal(plain.browseCatalog.evidence, undefined);
});

test("AC12/AC24: a season copy is reused only while it stays inside 14 days until the next refresh, whatever the gap says", async () => {
  const start = "2026-12-01T06:01:00.000Z";
  const world = tmdb({titles: [fullSeries(11), idle(12)], ranking: [11, 12]});
  const store = createMemoryCatalogStore();
  await world.run(store, start);
  const first = world.take();
  assert.deepEqual([seasonRequests(first, 11), seasonRequests(first, 12)], [[1, 2], [1, 2]]);

  // Three days on, both are refreshed early. A gap newer than every copy is on record.
  const early = plus(start, 3 * DAY);
  const gap = {from: "2026-12-02", through: "2026-12-03", observedThrough: plus(start, 2 * DAY)};
  await seed(store, plus(early, -HOUR), [[CONTROL, {lastChangeGap: gap, repair: {through: gap.observedThrough, after: null}}],
    ...[11, 12].map(id => [workPath(id), {dueAt: early, refreshDueAt: early}])]);
  const second = await world.run(store, early);
  const requests = world.take();
  assert.deepEqual(showRequests(requests).sort(), [11, 12]);
  assert.equal(second.published, 2);
  // The idle show's 3-day-old copies last until its next refresh in 7 days: reused, header unchanged.
  assert.deepEqual(seasonRequests(requests, 12), []);
  // A closed show's next refresh is 30 days away: its seasons are read at every refresh.
  assert.deepEqual(seasonRequests(requests, 11), [1, 2]);
  const idleWork = await store.readWork(12);
  assert.equal(idleWork.active.observedAt, early);
  assert.deepEqual(Object.values(idleWork.active.parts).map(part => part.observedAt), [start, start]);
  // No gap repair was started, and both captions were published.
  assert.equal(idleWork.active.repairThrough, undefined);
  assert.equal(idleWork.forceSeasonRefresh, false);
  for (const id of [11, 12]) assert.ok((await store.readShow(id)).readinessV2.label, String(id));
  assert.deepEqual((await control(store)).lastChangeGap, gap);

  // Eight days after they were read, the copies would be 15 days old by the next refresh: read again.
  const late = plus(start, 8 * DAY);
  await seed(store, plus(late, -HOUR), [[workPath(12), {dueAt: late, refreshDueAt: late}]]);
  await world.run(store, late);
  assert.deepEqual(seasonRequests(world.take(), 12), [1, 2]);
  assert.deepEqual(Object.values((await store.readWork(12)).active.parts).map(part => part.observedAt), [late, late]);

  // With the switch off the same early refresh re-reads everything behind the gap cutoff.
  const off = createMemoryCatalogStore();
  const old = tmdb({titles: [idle(12)], ranking: [12]});
  await old.run(off, start, {showEvidence: false});
  old.take();
  await seed(off, plus(early, -HOUR), [[CONTROL, {lastChangeGap: gap}], [workPath(12), {dueAt: early, refreshDueAt: early}]]);
  await old.run(off, early, {showEvidence: false});
  assert.deepEqual(seasonRequests(old.take(), 12), [1, 2]);
});

test("AC24: open and closed shows re-read their seasons at each scheduled refresh; an airing show reuses a recent copy", async () => {
  // 12: idle. 11: a full series. 14: episode 4 of 6 airs in four days.
  const world = tmdb({titles: [fullSeries(11), idle(12), airing(14, {episodes: 6, next: 4, inDays: 4})], ranking: [11, 12, 14]});
  const store = createMemoryCatalogStore();
  await world.run(store, NOW);
  world.take();
  const dueAt = async id => (await store.readWork(id)).dueAt;
  assert.deepEqual([await dueAt(14), await dueAt(12), await dueAt(11)], [plus(NOW, DAY), plus(NOW, 7 * DAY), plus(NOW, 30 * DAY)]);
  // Each show's next refresh is the first six-hourly run after it comes due.
  const refreshAt = async (id, now) => {
    await world.run(store, now);
    const requests = world.take();
    assert.ok(showRequests(requests).includes(id), id + " " + now);
    assert.equal((await store.readWork(id)).active.observedAt, now, String(id));
    return seasonRequests(requests, id);
  };
  // Airing: the day-old copy lasts well past tomorrow's refresh.
  assert.deepEqual(await refreshAt(14, plus(NOW, DAY + 6 * HOUR)), []);
  // Open: seven days old and seven more to go is past 14 days, so both seasons are read again.
  assert.deepEqual(await refreshAt(12, plus(NOW, 7 * DAY + 6 * HOUR)), [1, 2]);
  assert.deepEqual(await refreshAt(11, plus(NOW, 30 * DAY + 6 * HOUR)), [1, 2]);
});

// Tracked shows whose evidence is 10 days old: due by age three days ago.
const OLD = plus(NOW, -10 * DAY);
const due = (id, dueAt) => tracked(id, OLD, {work: {dueAt, refreshDueAt: dueAt}});

test("AC14/AC21: due shows on screen go first, for half the run; a listed show gets no slot of its own", async () => {
  const ids = [1001, 1002, 1003, 1004, 2001, 2002, 2003, 2004, 2005];
  const writes = [
    // Not on screen, due longest.
    ...due(1001, plus(NOW, -5 * DAY)), ...due(1002, plus(NOW, -4 * DAY)), ...due(1003, plus(NOW, -3 * DAY)),
    ...due(1004, plus(NOW, -2 * DAY)),
    // On screen: due an hour ago, never scheduled, due two hours ago (ranked), not due, due half an hour ago.
    ...due(2001, plus(NOW, -HOUR)), ...due(2002, null), ...due(2003, plus(NOW, -2 * HOUR)),
    ...due(2004, plus(NOW, DAY)), ...due(2005, plus(NOW, -HOUR / 2)),
    // The schedule sweep is past these IDs this run, so 2002 still has no time.
    [CONTROL, {browseVisible: [2001, 2002, 2004, 2005, 9999], scheduleSweep: {after: "5000"}}],
  ];
  const store = createMemoryCatalogStore();
  await seed(store, plus(NOW, -HOUR), writes);
  // Yesterday's list names a show that is not on screen and not the oldest.
  const world = tmdb({titles: ids.map(id => idle(id)), ranking: [2003],
    feed: (_day, number) => page(number, 1, 1, [1004])});
  const report = await world.run(store, NOW, {titleLimit: 4});
  const requests = world.take();
  assert.deepEqual(report.errors, []);
  // Half of 4: the unscheduled show and the older of the due ones; then the oldest of the rest.
  assert.deepEqual(showRequests(requests), [2002, 2003, 1001, 1002]);
  assert.equal(report.attempted, 4);
  assert.equal(report.published, 4);
  assert.equal(report.evidence.visibleSlotsUsed, 2);
  assert.equal(report.changeSlotsUsed, 0);
  // The show without a time was refreshed in this run and now has one.
  assert.equal((await store.readWork(2002)).dueAt, plus(NOW, 7 * DAY));
  assert.ok((await store.readWork(1004)).window);
  assert.equal((await store.readWork(1004)).active.observedAt, OLD);

  // AC28: a stored list that is not a list of at most 600 positive integers is not used at all.
  for (const browseVisible of ["2001", {0: 2001}, [2001, -2], [2001, 1.5], [2001, "2005"], [2001, null],
    [...idsFrom(1, 600), 2001], undefined]) {
    const other = createMemoryCatalogStore();
    await seed(other, plus(NOW, -HOUR), [...writes, [CONTROL, {browseVisible, scheduleSweep: {after: "5000"}}]]);
    const fresh = tmdb({titles: ids.map(id => idle(id)), ranking: []});
    const result = await fresh.run(other, NOW, {titleLimit: 4});
    assert.equal(result.evidence.visibleSlotsUsed, 0, JSON.stringify(browseVisible)?.slice(0, 40));
    assert.deepEqual(showRequests(fresh.take()), [1001, 1002, 1003, 1004]);
  }
  // A valid list of exactly 600 is used.
  const full = createMemoryCatalogStore();
  await seed(full, plus(NOW, -HOUR), [...writes, [CONTROL, {browseVisible: [...idsFrom(1, 599), 2001],
    scheduleSweep: {after: "5000"}}]]);
  const last = tmdb({titles: ids.map(id => idle(id)), ranking: []});
  assert.equal((await last.run(full, NOW, {titleLimit: 4})).evidence.visibleSlotsUsed, 1);
  assert.deepEqual(showRequests(last.take()), [2001, 1001, 1002, 1003]);
});

test("AC15: the sweep gives idle and parked shows a time within one pass, and leaves failing ones alone", async () => {
  const recent = plus(NOW, -2 * DAY);
  const closed = {status: "ended", readinessV2: {...tracked(3, recent)[0][1].readinessV2, lifecycle: "ended"}};
  const store = createMemoryCatalogStore();
  await seed(store, plus(NOW, -HOUR), [
    ...tracked(1, OLD, {work: {dueAt: null, refreshDueAt: null}}), // idle
    tracked(2, OLD)[0], [workPath(2), {dueAt: null, campaignParkedAt: OLD, active: {observedAt: OLD, proofVersion: 2}}], // parked
    ...tracked(3, recent, {show: closed, work: {dueAt: null, refreshDueAt: null}}), // a full series
    ...tracked(4, recent, {work: {dueAt: plus(recent, 20 * DAY), refreshDueAt: plus(recent, 20 * DAY)}}), // too late
    ...tracked(5, OLD, {work: {dueAt: plus(NOW, 7 * DAY), refreshDueAt: plus(NOW, 7 * DAY), failures: 3}}), // on a failure retry
    ...tracked(6, recent), // already scheduled
    [showPath(7), {showID: 7, name: "Show 7"}], [workPath(7), {dueAt: null}], // no evidence yet
    [showPath(8), {showID: 8, name: "Show 8"}], // not tracked
  ]);
  const before = await Promise.all([5, 6].map(id => store.readWork(id)));
  // No requests at all, so nothing but the sweep touches a schedule.
  const report = await tmdb().run(store, NOW, {requestLimit: 0});
  assert.equal(report.attempted, 0);
  assert.equal(report.evidence.rescheduled, 5);
  const times = async id => { const {dueAt, refreshDueAt} = await store.readWork(id); return [dueAt, refreshDueAt]; };
  assert.deepEqual(await times(1), [plus(OLD, 7 * DAY), plus(OLD, 7 * DAY)]);
  assert.deepEqual(await times(2), [plus(OLD, 7 * DAY), plus(OLD, 7 * DAY)]);
  assert.deepEqual(await times(3), [plus(recent, 30 * DAY), plus(recent, 30 * DAY)]);
  assert.deepEqual(await times(4), [plus(recent, 7 * DAY), plus(recent, 7 * DAY)]);
  assert.deepEqual(await times(7), [NOW, NOW]);
  assert.deepEqual(await Promise.all([5, 6].map(id => store.readWork(id))), before);
  assert.equal(await store.readWork(8), undefined);
  assert.deepEqual((await control(store)).scheduleSweep, {after: null});
  // A second pass finds nothing to do.
  assert.equal((await tmdb().run(store, plus(NOW, 6 * HOUR), {requestLimit: 0})).evidence.rescheduled, 0);
});

test("a failing show is left to its retry only while it has a time a retry could have set", async () => {
  const retry = plus(NOW, 7 * DAY);
  const rows = {21: null, 22: "soon", 23: "9999-01-01T00:00:00.000Z", 24: plus(NOW, 7 * DAY + 1), 25: 12, 26: retry,
    27: plus(NOW, -DAY)};
  const store = createMemoryCatalogStore();
  await seed(store, plus(NOW, -HOUR), Object.entries(rows).flatMap(([id, dueAt]) =>
    tracked(Number(id), OLD, {work: {dueAt, refreshDueAt: dueAt, failures: 3}})));
  const report = await tmdb().run(store, NOW, {requestLimit: 0});
  assert.deepEqual(report.errors, []);
  assert.equal(report.evidence.rescheduled, 5);
  // No time, an unreadable one and one past any retry: due by age, with the failure count kept.
  for (const id of [21, 22, 23, 24, 25]) {
    const work = await store.readWork(id);
    assert.deepEqual([work.dueAt, work.refreshDueAt, work.failures], [plus(OLD, 7 * DAY), plus(OLD, 7 * DAY), 3], String(id));
  }
  // A week's wait, and a retry already due, are the job's own: left alone.
  for (const id of [26, 27]) assert.equal((await store.readWork(id)).dueAt, rows[id], String(id));
});

test("a storage failure in the sweep or the on-screen lane costs that step only; the run still publishes", async () => {
  const titles = [idle(2001), idle(1001)];
  async function run(breakStore) {
    const store = createMemoryCatalogStore();
    await seed(store, plus(NOW, -HOUR), [...due(2001, plus(NOW, -HOUR)), ...due(1001, plus(NOW, -2 * DAY)),
      ...tracked(3001, OLD, {work: {dueAt: null, refreshDueAt: null}}), [CONTROL, {browseVisible: [2001]}]]);
    breakStore(store);
    const world = tmdb({titles, ranking: []});
    const report = await world.run(store, NOW, {titleLimit: 2, publishBrowse: true});
    return {store, report, shows: showRequests(world.take())};
  }
  const sweep = await run(store => { store.scan = async () => { throw new Error("storage is down: /shows/1001 secret"); }; });
  assert.deepEqual(sweep.report.errors, ["Schedule sweep unavailable"]);
  assert.equal(sweep.report.evidence.rescheduled, 0);
  assert.equal((await sweep.store.readWork(3001)).dueAt, null);
  assert.equal(Object.hasOwn(await control(sweep.store), "scheduleSweep"), false);
  // The lane and both publishes went ahead.
  assert.deepEqual(sweep.shows, [2001, 1001]);
  assert.deepEqual([sweep.report.published, sweep.report.discoverPage, sweep.report.browseCatalog.status],
    [2, "published", "published"]);

  // A sweep whose write fails counts nothing as rescheduled.
  const write = await run(store => {
    const apply = store.apply.bind(store);
    store.apply = async (token, writes) => {
      if (writes.some(([path, fields]) => path === CONTROL && fields.scheduleSweep)) throw new Error("write refused");
      return apply(token, writes);
    };
  });
  assert.deepEqual(write.report.errors, ["Schedule sweep unavailable"]);
  assert.equal(write.report.evidence.rescheduled, 0);
  assert.equal((await write.store.readWork(3001)).dueAt, null);

  const lane = await run(store => {
    const readWork = store.readWork.bind(store);
    // The sweep reads the on-screen show first; the second read is the lane's.
    let reads = 0;
    store.readWork = async id => {
      if (id === 2001 && ++reads === 2) throw new Error("storage is down");
      return readWork(id);
    };
  });
  assert.deepEqual(lane.report.errors, ["Visible lane unavailable"]);
  assert.equal(lane.report.evidence.visibleSlotsUsed, 0);
  // The sweep ran: the unscheduled show got a time, and the two due ones their age refresh.
  assert.equal(lane.report.evidence.rescheduled, 3);
  assert.equal((await lane.store.readWork(3001)).dueAt, plus(OLD, 7 * DAY));
  // The oldest due shows were still refreshed, and both publishes went ahead.
  assert.deepEqual(lane.shows, [1001, 2001]);
  assert.deepEqual([lane.report.published, lane.report.discoverPage, lane.report.browseCatalog.status],
    [2, "published", "published"]);
  for (const text of [sweep, write, lane].map(result => JSON.stringify(result.report))) {
    assert.ok(!text.includes("storage is down") && !text.includes("secret") && !text.includes("refused"), text);
  }
});

test("AC28: a run that loses its lease during the sweep or the lane writes nothing more and stops", async () => {
  for (const step of ["sweep", "lane"]) {
    const store = createMemoryCatalogStore();
    await seed(store, plus(NOW, -HOUR), [...due(2001, plus(NOW, -HOUR)),
      ...tracked(3001, OLD, {work: {dueAt: null, refreshDueAt: null}}), [CONTROL, {browseVisible: [2001]}]]);
    const steal = async () => store.apply((await control(store)).token, [[CONTROL, {token: "another-worker"}]]);
    if (step === "sweep") {
      const scan = store.scan.bind(store);
      store.scan = async (...args) => { await steal(); return scan(...args); };
    } else {
      // The lane reads nothing that notices; the refresh that follows does.
      const due = store.due.bind(store);
      store.due = async (...args) => { await steal(); return due(...args); };
    }
    const world = tmdb({titles: [idle(2001)], ranking: []});
    await assert.rejects(world.run(store, NOW, {titleLimit: 2, publishBrowse: true}), /lease lost/, step);
    const state = await control(store);
    assert.equal(state.token, "another-worker", step);
    assert.equal(Object.hasOwn(state, "scheduleSweep"), step === "lane", step);
    assert.equal((await store.readWork(3001)).dueAt, step === "lane" ? plus(OLD, 7 * DAY) : null, step);
    assert.equal((await store.readWork(2001)).active.observedAt, OLD, step);
    // After a lost sweep write nothing more is asked of TMDB.
    if (step === "sweep") assert.deepEqual(showRequests(world.take()), []);
    assert.equal(await store.readDiscoverPage(), undefined, step);
    assert.deepEqual(state.browseVisible, [2001], step);
  }
});

test("AC15: the sweep covers 200 shows a run in document-ID order and starts again after the last", async () => {
  const ids = idsFrom(1001, 205);
  const store = createMemoryCatalogStore();
  await seed(store, plus(NOW, -HOUR), ids.flatMap(id => tracked(id, OLD, {work: {dueAt: null, refreshDueAt: null}})));
  const unscheduled = async () => (await Promise.all(ids.map(id => store.readWork(id))))
    .filter(work => typeof work.dueAt !== "string").length;
  const first = await tmdb().run(store, NOW, {requestLimit: 0});
  assert.equal(first.evidence.rescheduled, 200);
  assert.deepEqual((await control(store)).scheduleSweep, {after: "1200"});
  assert.equal(await unscheduled(), 5);
  const second = await tmdb().run(store, plus(NOW, 6 * HOUR), {requestLimit: 0});
  assert.equal(second.evidence.rescheduled, 5);
  assert.deepEqual((await control(store)).scheduleSweep, {after: null});
  assert.equal(await unscheduled(), 0);
  // A stored position that is not a document ID starts from the first show.
  for (const scheduleSweep of ["1100", {after: 1100}, {after: "../x"}, {after: "0"}, {after: ""}, []]) {
    const other = createMemoryCatalogStore();
    await seed(other, plus(NOW, -HOUR), [...tracked(1001, OLD, {work: {dueAt: null}}), [CONTROL, {scheduleSweep}]]);
    assert.equal((await tmdb().run(other, NOW, {requestLimit: 0})).evidence.rescheduled, 1, JSON.stringify(scheduleSweep));
  }
});

test("AC22: a show TMDB answers 404 for is retried weekly once its ordinary retries are used", async () => {
  async function failing(showEvidence) {
    const store = createMemoryCatalogStore();
    await seed(store, plus(NOW, -HOUR), [[workPath(50), {dueAt: NOW}], [workPath(51), {dueAt: NOW}]]);
    const world = tmdb();
    world.titles.set(51, 500);
    const log = [];
    let at = NOW;
    for (let run = 0; run < 4; run++) {
      const report = await world.run(store, at, {showEvidence});
      const [gone, broken] = await Promise.all([50, 51].map(id => store.readWork(id)));
      log.push({failures: gone.failures, wait: Date.parse(gone.dueAt) - Date.parse(at),
        otherWait: Date.parse(broken.dueAt) - Date.parse(at), failingAttempted: report.evidence?.failingAttempted,
        codes: report.refreshFailures.map(failure => failure.code).sort()});
      // The next run comes a minute after the 404 show is due again.
      at = plus(gone.dueAt, 60000);
    }
    return log;
  }
  const codes = ["HTTP_404", "HTTP_500"];
  assert.deepEqual(await failing(true), [
    {failures: 1, wait: 6 * HOUR, otherWait: 6 * HOUR, failingAttempted: 0, codes},
    {failures: 2, wait: 12 * HOUR, otherWait: 12 * HOUR, failingAttempted: 0, codes},
    // The third failure: a week for the 404, a day for anything else.
    {failures: 3, wait: 7 * DAY, otherWait: DAY, failingAttempted: 0, codes},
    {failures: 3, wait: 7 * DAY, otherWait: DAY, failingAttempted: 2, codes},
  ]);
  const off = await failing(false);
  assert.deepEqual(off.map(run => run.wait), [6 * HOUR, 12 * HOUR, DAY, DAY]);
  assert.deepEqual(off.map(run => run.failingAttempted), [undefined, undefined, undefined, undefined]);
});

test("a listed show whose edit was cosmetic goes back to an age refresh, never to no time at all", async () => {
  const observedAt = plus(NOW, -DAY);
  const yesterday = dayOf(NOW, -1);
  const [showWrite] = tracked(60, observedAt, {show: {status: "ended", seasonCount: 1, readiness: {fullSeries: true}}});
  showWrite[1].readinessV2 = {...showWrite[1].readinessV2, lifecycle: "ended"};
  // A full series the old schedule left idle: no refreshDueAt at all.
  const workWrite = [workPath(60), {dueAt: plus(NOW, -HOUR), window: {startDate: yesterday, endDate: yesterday},
    windowAt: plus(NOW, -HOUR), active: {slot: "a", observedAt, proofVersion: 2, parts: {}}}];
  async function check(showEvidence) {
    const store = createMemoryCatalogStore();
    // The schedule sweep is past this ID this run, so the change check alone decides the time.
    await seed(store, plus(NOW, -2 * HOUR), [showWrite, workWrite, [CONTROL, {scheduleSweep: {after: "7000"}}]]);
    const world = tmdb({titles: [fullSeries(60)]});
    const report = await world.run(store, NOW, {showEvidence});
    assert.equal(report.evidence?.rescheduled ?? 0, 0);
    const requests = world.take();
    assert.equal(requests.filter(request => request.path === "/3/tv/60/changes").length, 1);
    assert.deepEqual(showRequests(requests), []);
    assert.equal(report.attempted, 1);
    return store.readWork(60);
  }
  const on = await check(true);
  assert.equal(on.window, null);
  assert.deepEqual(on.lastCheck, {through: yesterday, at: NOW});
  assert.equal(on.dueAt, plus(observedAt, 30 * DAY));
  assert.equal(on.refreshDueAt, plus(observedAt, 30 * DAY));
  // Today's behaviour: the show drops out of the queue.
  assert.equal((await check(false)).dueAt, null);
});

test("AC17: a lease that ran out is counted as expired in the browse report", async () => {
  const store = createMemoryCatalogStore();
  // Idle shows refreshed 10 and 2 days ago: a 9-day lease.
  await seed(store, plus(NOW, -HOUR), [...tracked(1, OLD), ...tracked(2, plus(NOW, -2 * DAY))]);
  const report = await tmdb().run(store, NOW, {requestLimit: 0, publishBrowse: true});
  assert.deepEqual(report.browseCatalog.evidence, {tiers: {airing: 0, open: 2, closed: 0}, expired: 1});
  assert.deepEqual([report.browseCatalog.captions.shown, report.browseCatalog.captions.expired], [1, 1]);
});

const test = require("node:test");
const assert = require("node:assert/strict");
const {nextCatalogCheck} = require("../catalog-schedule");

test("check a prospective finale at the next eligible UTC day", () => {
  const show = {seasons: [{season_number: 1, episode_count: 8}],
    next_episode_to_air: {season_number: 1, episode_number: 8, air_date: "2026-12-04"}};
  const readiness = {fullSeries: false, fullSeasons: [], expiresAt: "2026-12-05T16:00:00Z"};
  const next = nextCatalogCheck({show, readiness, now: "2026-12-04T16:00:00Z"});
  assert.equal(next.dueAt, "2026-12-05T00:00:00.000Z");
});

test("space out checks when the recent finale is still unconfirmed", () => {
  const now = "2026-12-05T00:00:00Z";
  const show = {seasons: [{season_number: 1, episode_count: 10}],
    last_episode_to_air: {season_number: 1, episode_number: 10, air_date: "2026-12-04"}};
  const readiness = {fullSeries: false, fullSeasons: [], expiresAt: "2026-12-06T00:00:00Z"};
  for (const [attempt, hours] of [[0, 6], [1, 12], [2, 24]]) {
    const next = nextCatalogCheck({show, readiness, now, finaleCheck: {season: 1, episode: 10, airDate: "2026-12-04"}, unconfirmedChecks: attempt});
    assert.equal(Date.parse(next.dueAt), Date.parse(now) + hours * 3_600_000);
  }
});

test("an ordinary weekly episode does not enter the finale retry schedule", () => {
  const now = "2026-12-05T00:00:00Z";
  const show = {seasons: [{season_number: 1, episode_count: 10}],
    last_episode_to_air: {season_number: 1, episode_number: 2, air_date: "2026-12-04"},
    next_episode_to_air: {season_number: 1, episode_number: 3, air_date: "2026-12-11"}};
  const readiness = {fullSeries: false, fullSeasons: [], expiresAt: "2026-12-06T00:00:00Z"};
  const next = nextCatalogCheck({show, readiness, now});
  assert.equal(next.unconfirmedChecks, 0);
  assert.equal(next.dueAt, null);
});

test("a fully verified ended series has no scheduled follow-up", () => {
  const next = nextCatalogCheck({show: {}, readiness: {fullSeries: true}, now: new Date()});
  assert.deepEqual(next, {dueAt: null, unconfirmedChecks: 0, finaleCheck: null});
});

test("a postponed or unidentified next episode supersedes a formerly expected finale", () => {
  const last = {season_number: 1, episode_number: 8, air_date: "2026-12-04"};
  const show = {seasons:[{season_number:1, episode_count:8}], last_episode_to_air:last};
  const check = () => nextCatalogCheck({show, readiness:{fullSeries:false, fullSeasons:[]},
    now:"2026-12-05T08:00:00Z"});
  show.next_episode_to_air = {...last, air_date:"2026-12-15"};
  assert.equal(check().dueAt, "2026-12-16T00:00:00.000Z");
  for (const next of [{...last, air_date:null},{episode_number:8}, {...last, episode_type:"mid_season"}]) {
    show.next_episode_to_air = next;
    assert.equal(check().dueAt, null);
  }
});

// ---- Refresh tiers and the always-set schedule (CATALOG_SHOW_EVIDENCE) ------

const {nextEvidenceCheck, refreshTier, freshUntil, evidenceDue, seasonCopyStale, REFRESH_TIERS, REFRESH_INTERVAL,
  CAPTION_LEASE, MAX_CAPTION_LEASE} = require("../catalog-schedule");
const {mapShowDocument} = require("../catalog-metadata");

const HOUR = 3_600_000;
const DAY = 24 * HOUR;
// The show's last refresh, mid-afternoon so day boundaries differ from 24 h steps.
const T = "2026-12-10T15:30:00.000Z";
const refreshed = Date.parse(T);
const utc = offsetDays => new Date(Date.UTC(2026, 11, 10 + offsetDays));
const stored = fields => ({status: "returning", nextEpisodeAirDate: null, lastAirDate: null,
  readinessV2: {sourceObservedAt: T}, ...fields});

test("AC6: intervals and leases are the three fixed tiers", () => {
  assert.deepEqual(REFRESH_TIERS, ["airing", "open", "closed"]);
  assert.deepEqual(REFRESH_INTERVAL, {airing: DAY, open: 7 * DAY, closed: 30 * DAY});
  assert.deepEqual(CAPTION_LEASE, {airing: 2 * DAY, open: 9 * DAY, closed: 32 * DAY});
  assert.equal(MAX_CAPTION_LEASE, 32 * DAY);
});

test("AC6: the tier at each boundary, by UTC day, as of the last refresh", () => {
  const cases = [
    // A next episode on or before T + 7 d is airing, whatever the status.
    [{nextEpisodeAirDate: utc(7)}, "airing"],
    [{nextEpisodeAirDate: utc(8)}, "open"],
    [{nextEpisodeAirDate: utc(0)}, "airing"],
    [{nextEpisodeAirDate: utc(-40)}, "airing"], // overdue: nothing says it aired
    [{status: "ended", nextEpisodeAirDate: utc(7)}, "airing"],
    // A last air date on or after T - 7 d is airing.
    [{lastAirDate: utc(-7)}, "airing"],
    [{lastAirDate: utc(-8)}, "open"],
    [{status: "ended", lastAirDate: utc(-7)}, "airing"],
    [{status: "ended", lastAirDate: utc(-8)}, "closed"],
    [{status: "canceled", lastAirDate: utc(-8)}, "closed"],
    // Missing dates: the lifecycle decides.
    [{}, "open"],
    [{status: "in_production"}, "open"],
    [{status: "planned"}, "open"],
    [{status: "pilot"}, "open"],
    [{status: "something_new"}, "open"],
    [{status: undefined}, "open"],
    [{status: "ended"}, "closed"],
    [{status: "canceled"}, "closed"],
    // Closed needs no next episode date at all.
    [{status: "ended", nextEpisodeAirDate: utc(8)}, "open"],
    [{status: "canceled", nextEpisodeAirDate: utc(300)}, "open"],
    // Invalid dates count as missing for "airing", and never make a show closed.
    [{lastAirDate: "not a date", nextEpisodeAirDate: undefined}, "open"],
    [{status: "ended", lastAirDate: new Date(NaN)}, "closed"],
    [{status: "ended", nextEpisodeAirDate: "not a date"}, "open"],
    [{status: "ended", nextEpisodeAirDate: new Date(NaN)}, "open"],
  ];
  for (const [fields, expected] of cases) {
    assert.equal(refreshTier(stored(fields)), expected, JSON.stringify(fields));
    assert.equal(freshUntil(stored(fields)), refreshed + CAPTION_LEASE[expected], JSON.stringify(fields));
  }
  // Firestore Timestamps, Dates and ISO strings read alike.
  for (const value of [utc(-7), {toDate: () => utc(-7)}, utc(-7).toISOString(), "2026-12-03"]) {
    assert.equal(refreshTier(stored({status: "ended", lastAirDate: value})), "airing");
  }
  // The day boundary is the UTC day, not 7 x 24 h from the refresh time.
  assert.equal(refreshTier(stored({lastAirDate: new Date(Date.UTC(2026, 11, 3, 0, 0, 1))})), "airing");
  assert.equal(refreshTier(stored({lastAirDate: new Date(Date.UTC(2026, 11, 2, 23, 59, 59))})), "open");
  assert.equal(refreshTier(stored({nextEpisodeAirDate: new Date(Date.UTC(2026, 11, 17, 23, 59, 59))})), "airing");
});

test("AC6: a show document and the refresh that wrote it give the same tier", () => {
  const details = [
    {status: "Returning Series", next_episode_to_air: {air_date: "2026-12-12"}, last_air_date: "2026-12-05"},
    {status: "Returning Series", next_episode_to_air: null, last_air_date: "2026-08-09"},
    {status: "Ended", next_episode_to_air: null, last_air_date: "2013-09-29"},
    {status: "Canceled", next_episode_to_air: null, last_air_date: "2026-12-08"},
    {status: "In Production", next_episode_to_air: {air_date: "2027-03-01"}, last_air_date: null},
  ];
  const tiers = details.map(detail => {
    // What refreshTitle builds for its tier, and what it then stores.
    const written = {...mapShowDocument(7, detail, new Date(T)), readinessV2: {sourceObservedAt: T}};
    const document = structuredClone(written);
    // Firestore hands dates back as Timestamps.
    for (const key of ["nextEpisodeAirDate", "lastAirDate"]) {
      if (document[key]) document[key] = {toDate: () => written[key]};
    }
    assert.equal(refreshTier(document), refreshTier(written), detail.status);
    return refreshTier(written);
  });
  assert.deepEqual(tiers, ["airing", "open", "closed", "airing", "open"]);
});

test("AC18: garbage rows never throw, always get one of the three tiers, and never a lease past 32 days", () => {
  const junk = [undefined, null, NaN, 0, 5, -1, 1e308, true, "", "nope", "9999-12-31", "9999-12-31T00:00:00Z",
    "+275760-09-13T00:00:00.000Z", "2026-02-30", {}, [], new Date(NaN), new Date(8.64e15), new Date(-8.64e15),
    {toDate: () => { throw new Error("hostile"); }}, {toDate: () => "x"}, {toDate: () => new Date(NaN)},
    {toDate: () => new Date(8.64e15)}, "Ended", "ended", "canceled", "Returning Series\n{\"status\":\"ended\"}",
    "__proto__", Symbol.iterator];
  let rows = 0;
  for (const status of junk) for (const next of junk) for (const last of junk) {
    for (const observed of [T, undefined, null, NaN, "nope", {}, 12, "9999-12-31T00:00:00.000Z", new Date(NaN)]) {
      const row = {status, nextEpisodeAirDate: next, lastAirDate: last, readinessV2: {sourceObservedAt: observed}};
      const tier = refreshTier(row);
      assert.ok(REFRESH_TIERS.includes(tier), String(tier));
      const until = freshUntil(row);
      assert.equal(typeof until, "number");
      if (Number.isFinite(until)) assert.ok(until <= Date.parse(observed) + MAX_CAPTION_LEASE);
      // Closed only for a string ended or canceled status with no next episode date at all.
      if (tier === "closed") {
        assert.ok(typeof status === "string" && ["ended", "canceled"].includes(status.toLowerCase()) && next == null);
      }
      rows++;
    }
  }
  assert.ok(rows > 100000, String(rows));
  // Rows that are not rows at all.
  for (const row of [undefined, null, 5, "x", [], {readinessV2: null}, {readinessV2: 7}]) {
    assert.equal(refreshTier(row), "airing");
    assert.ok(Number.isNaN(freshUntil(row)));
  }
});

const finale = (airDate, extra = {}) => ({seasons: [{season_number: 1, episode_count: 8}],
  next_episode_to_air: {season_number: 1, episode_number: 8, air_date: airDate}, ...extra});
const pending = {fullSeries: false, fullSeasons: []};

test("AC7: the evidence schedule always has a time, no later than the last refresh plus the tier's interval", () => {
  // A full series gets T + 30 d instead of no follow-up.
  const full = nextEvidenceCheck({show: {}, readiness: {fullSeries: true}, now: T,
    stored: stored({status: "ended", lastAirDate: utc(-900)})});
  assert.deepEqual(full, {dueAt: new Date(refreshed + 30 * DAY).toISOString(), unconfirmedChecks: 0, finaleCheck: null});
  // An idle ongoing show: T + 7 d. An airing one: T + 24 h.
  assert.equal(nextEvidenceCheck({show: {seasons: []}, readiness: pending, now: T, stored: stored({})}).dueAt,
    new Date(refreshed + 7 * DAY).toISOString());
  assert.equal(nextEvidenceCheck({show: {seasons: []}, readiness: pending, now: T,
    stored: stored({lastAirDate: utc(-1)})}).dueAt, new Date(refreshed + DAY).toISOString());
  // A finale date earlier than the age refresh wins, with its finale fields.
  const soon = nextEvidenceCheck({show: finale("2026-12-10"), readiness: pending, now: T,
    stored: stored({nextEpisodeAirDate: utc(0)})});
  assert.equal(soon.dueAt, "2026-12-11T00:00:00.000Z");
  assert.deepEqual(soon.finaleCheck, {season: 1, episode: 8, airDate: "2026-12-10"});
  // A finale later than the age refresh does not hold the show back.
  const later = nextEvidenceCheck({show: finale("2026-12-30"), readiness: pending, now: T,
    stored: stored({nextEpisodeAirDate: utc(20)})});
  assert.equal(later.dueAt, new Date(refreshed + 7 * DAY).toISOString());
  // The finale retries (6, 12, 24 h) stay inside an airing show's day.
  const retry = nextEvidenceCheck({show: {seasons: [{season_number: 1, episode_count: 8}],
    last_episode_to_air: {season_number: 1, episode_number: 8, air_date: "2026-12-09"}}, readiness: pending, now: T,
  stored: stored({lastAirDate: utc(-1)})});
  assert.equal(retry.dueAt, new Date(refreshed + 6 * HOUR).toISOString());
  assert.equal(retry.unconfirmedChecks, 1);
  // Evidence older than its interval is due already: T + interval, in the past.
  const old = "2026-12-01T00:00:00.000Z";
  assert.equal(nextEvidenceCheck({show: {seasons: []}, readiness: pending, now: T,
    stored: stored({readinessV2: {sourceObservedAt: old}})}).dueAt, new Date(Date.parse(old) + 7 * DAY).toISOString());
});

test("AC20: a far-future air date cannot give a time that sorts before now", () => {
  for (const airDate of ["9999-12-31", "9999-12-30", "8000-01-01"]) {
    const show = finale(airDate);
    // The old schedule alone returns a year that sorts before every real date.
    const raw = nextCatalogCheck({show, readiness: pending, now: T}).dueAt;
    if (airDate === "9999-12-31") assert.ok(raw < T, raw);
    const next = nextEvidenceCheck({show, readiness: pending, now: T,
      stored: stored({nextEpisodeAirDate: new Date(airDate + "T00:00:00Z")})});
    assert.equal(next.dueAt, new Date(refreshed + 7 * DAY).toISOString(), airDate);
    assert.ok(next.dueAt > T && /^\d{4}-/.test(next.dueAt), next.dueAt);
  }
  // Whatever the stored row holds, the time is finite and within [T, now + 30 d].
  for (const row of [undefined, null, {}, stored({readinessV2: {sourceObservedAt: "9999-12-31T00:00:00.000Z"}}),
    stored({readinessV2: {sourceObservedAt: "nope"}}), stored({status: 7, lastAirDate: new Date(8.64e15)})]) {
    const next = nextEvidenceCheck({show: finale("9999-12-31"), readiness: pending, now: T, stored: row});
    const due = Date.parse(next.dueAt);
    assert.ok(/^\d{4}-\d\d-\d\dT/.test(next.dueAt) && due >= refreshed && due <= refreshed + 30 * DAY, next.dueAt);
  }
  assert.equal(evidenceDue(undefined, T), refreshed);
  assert.equal(evidenceDue(stored({status: "ended"}), T), refreshed + 30 * DAY);
});

test("AC24: a season copy is stale when it would pass 14 days before the tier's next refresh", () => {
  const now = "2026-12-20T00:00:00.000Z";
  const aged = days => new Date(Date.parse(now) - days * DAY).toISOString();
  const airing = stored({lastAirDate: utc(-1)});
  const open = stored({});
  const closed = stored({status: "ended"});
  // age + interval <= 14 d is reused: 13 d airing, 7 d open, never for closed.
  assert.equal(seasonCopyStale(airing, aged(13), now), false);
  assert.equal(seasonCopyStale(airing, new Date(Date.parse(aged(13)) - 1).toISOString(), now), true);
  assert.equal(seasonCopyStale(open, aged(7), now), false);
  assert.equal(seasonCopyStale(open, new Date(Date.parse(aged(7)) - 1).toISOString(), now), true);
  assert.equal(seasonCopyStale(closed, aged(0), now), true);
  // A copy with no readable age, or one from the future, is read again.
  for (const stamp of [undefined, null, "nope", 5, aged(-1)]) assert.equal(seasonCopyStale(airing, stamp, now), true);
});

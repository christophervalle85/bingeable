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

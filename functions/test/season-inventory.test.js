"use strict";

const assert = require("node:assert/strict");
const test = require("node:test");
const {inspectSeasonInventory} = require("../season-inventory");
const {evaluateSeasonProofs} = require("../catalog-readiness");
const {nextCatalogCheck} = require("../catalog-schedule");
const {runCatalogJob} = require("./catalog-job-fixture.cjs");
const {createMemoryCatalogStore} = require("../catalog-store");

const at = "2026-12-04T12:00:00.000Z";

function example(offset) {
  const header = {id: 102, season_number: 2, episode_count: 16, air_date: "2001-05-01"};
  const first = {id: 101, season_number: 1, episode_count: 61, air_date: "1999-10-20"};
  const show = {id: 9, name: "Numbering fixture", status: "Returning Series", number_of_seasons: 2,
    number_of_episodes: 77, next_episode_to_air: null, seasons: [first, header]};
  const season = {id: 102, season_number: 2, episodes: Array.from({length: 16}, (_, i) => ({
    id: 1000 + i, show_id: 9, season_number: 2, episode_number: offset + i + 1,
    air_date: "2001-12-01", episode_type: i === 15 ? "finale" : "standard",
  }))};
  return {show, header, season};
}

test("structural rejections report fixed reasons and disclose no values from the payload", () => {
  const cases = [
    ["season_identity", raw => { raw.id = -111; }],
    ["episode_count", raw => { raw.episodes.pop(); }],
    ["episode_identity", raw => { raw.episodes[0].show_id = "sensitive"; }],
    ["episode_number", raw => { raw.episodes[0].episode_number = "sensitive"; }],
    ["duplicate_episode_number", raw => { raw.episodes[0].episode_number = 2; }],
    ["episode_range", raw => { raw.episodes[0].episode_number = 40; }],
  ];
  for (const [reason, mutate] of cases) {
    const {show, header, season} = example(0);
    mutate(season);
    assert.deepEqual(inspectSeasonInventory(show, header, season), {reason});
  }
});

test("local numbering and legacy records without optional row IDs still verify a real terminal finale", () => {
  const {show, header, season} = example(0);
  delete season.id;
  for (const episode of season.episodes) {
    delete episode.id;
    delete episode.show_id;
  }
  assert.deepEqual(inspectSeasonInventory(show, header, season),
    {reason: null, numberOffset: 0, terminalNumber: 16});
  const result = evaluateSeasonProofs({show, seasons:[season]}, at, at, {2: {observedAt: at}});
  assert.deepEqual(result.fullSeasons, [2]);
  assert.equal(result.fullSeasonCount, null);
});

test("series-wide numbers require a contiguous range anchored to the preceding regular seasons", () => {
  const {show, header, season} = example(61);
  season.episodes.reverse();
  assert.deepEqual(inspectSeasonInventory(show, header, season), {reason: null, numberOffset: 61, terminalNumber: 77});
  const evaluate = () => evaluateSeasonProofs({show, seasons: [season]}, at, at, {2: {observedAt: at}});
  assert.deepEqual(evaluate().fullSeasons, [2]);
  const finale = season.episodes.find(episode => episode.episode_number === 77);
  finale.episode_type = "standard";
  assert.deepEqual(evaluate().fullSeasons, []);
  finale.episode_type = "finale";
  finale.air_date = at.slice(0, 10);
  assert.deepEqual(evaluate().fullSeasons, []);
  finale.air_date = "2001-08-19";
  show.seasons[0].episode_count = 60;
  assert.deepEqual(evaluate().fullSeasons, []);
});

test("shifted, gapped, unidentified, or duplicate-ID absolute evidence cannot prove a season", () => {
  for (const corrupt of [
    (_show, season) => { season.episodes.forEach(e => e.episode_number++); },
    (_show, season) => { season.episodes[5].episode_number = 80; },
    (_show, season) => { delete season.id; },
    (_show, season) => { delete season.episodes[5].show_id; },
    (_show, season) => { season.episodes[5].id = season.episodes[0].id; },
    (show) => { show.seasons.push({...show.seasons[0]}); },
    (show) => { show.seasons.shift(); },
  ]) {
    const {show, header, season} = example(61);
    corrupt(show, season);
    assert.ok(inspectSeasonInventory(show, header, season).reason);
  }
});

test("an absolute finale is scheduled only at the anchored terminal number", () => {
  const {show} = example(61);
  const episode = {id: 1001, season_number: 2, episode_number: 77, episode_type: "finale", air_date: "2026-12-06"};
  show.next_episode_to_air = episode;
  const check = () => nextCatalogCheck({show, readiness: {fullSeasons: [], fullSeries: false}, now: at});
  assert.equal(check().dueAt, "2026-12-07T00:00:00.000Z");
  episode.episode_number = 76;
  assert.equal(check().dueAt, null);
  episode.episode_number = 77;
  episode.episode_type = "mid_season";
  assert.equal(check().dueAt, null);
});

test("worker chunks preserve source numbers and withdraw retained absolute evidence when the earlier season count changes", async () => {
  const {show, season} = example(61);
  const store = createMemoryCatalogStore();
  let changes = [];
  const requested = [];
  const source = {
    listChanges: async () => ({page: 1, total_pages: 1, results: changes}),
    changes: async () => ({relevant: true, changedAt: at, affectedSeasons: [1]}),
    discover: async () => [show.id],
    show: async () => structuredClone(show),
    season: async (_id, number) => {
      requested.push(number);
      if (number === 2) return structuredClone(season);
      const first = show.seasons[0];
      return {id: first.id, season_number: 1, episodes: Array.from({length: first.episode_count}, (_, i) => ({
        id: i + 1, show_id: show.id, season_number: 1, episode_number: i + 1, air_date: "2001-01-01",
        episode_type: i === first.episode_count - 1 ? "finale" : "standard",
      }))};
    },
  };
  await runCatalogJob({store, source, now: at});
  const row = await store.readShow(show.id);
  assert.deepEqual(row.readinessV2.fullSeasons, [1, 2]);
  assert.equal(row.readinessV2.fullSeries, false);
  const part = (await store.readWork(show.id)).active.parts[2];
  assert.equal(part.seasonID, season.id);
  const chunk = await store.readEvidence(show.id, part.slot, "2-0");
  assert.deepEqual(chunk.episodes.map(e => e.episode_number), season.episodes.map(e => e.episode_number));
  assert.deepEqual(requested, [1, 2]);

  changes = [{id: show.id}];
  show.seasons[0].episode_count--;
  show.number_of_episodes--;
  await runCatalogJob({store, source, now: "2026-12-04T13:00:00Z"});
  assert.deepEqual(requested, [1, 2, 1]);
  const corrected = await store.readShow(show.id);
  assert.deepEqual(corrected.readinessV2.fullSeasons, [1]);
  assert.equal(corrected.readinessV2.fullSeasonCount, null);
});

test("an absolute episode offset requires distinct positive identities for every preceding season", () => {
  const {show, header, season} = example(61);
  header.season_number = 3;
  season.season_number = 3;
  for (const episode of season.episodes) episode.season_number = 3;
  show.seasons[0].episode_count = 30;
  const second = {id: 103, season_number: 2, episode_count: 31};
  show.seasons.splice(1, 0, second);
  show.number_of_seasons = 3;
  const inspect = () => inspectSeasonInventory(show, header, season);
  assert.equal(inspect().numberOffset, 61);
  for (const invalid of [show.seasons[0].id, 0, -1, undefined]) {
    second.id = invalid;
    assert.equal(inspect().reason, "episode_range");
  }
  second.id = 103;
  show.seasons.push({id: second.id, season_number: 4, episode_count: 5});
  assert.equal(inspect().reason, "episode_range");
  // Season-local numbers need no prefix and do not inherit its ambiguity.
  for (const episode of season.episodes) episode.episode_number -= 61;
  assert.equal(inspect().numberOffset, 0);
});

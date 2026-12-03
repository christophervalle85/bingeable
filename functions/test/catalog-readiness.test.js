const assert = require("node:assert/strict");
const test = require("node:test");
const pilot = require("../../bingeable/Data/Repositories/pilot-catalog.json");
const {evaluateReadiness} = require("../catalog-readiness");

function evidence(name) {
  return structuredClone(pilot.titles.find(({show}) => show.name === name));
}

function evaluate(title, now = pilot.captured_at) {
  return evaluateReadiness(title, pilot.captured_at, now);
}

test("ended status alone cannot verify Breaking Bad from a legacy catalog row", () => {
  const title = evidence("Breaking Bad");
  title.seasons = [];
  delete title.show.next_episode_to_air;
  const result = evaluate(title);
  assert.equal(result.lifecycle, "ended");
  assert.equal(result.fullSeries, false);
  assert.equal(result.label, null);
  assert.equal(result.fullSeasonCount, null);
});

test("gaps in the verified seasons keep a later season individually watchable", () => {
  const title = evidence("Breaking Bad");
  title.seasons[1].episodes.pop();
  const result = evaluate(title);
  assert.deepEqual(result.fullSeasons, [1, 3, 4, 5]);
  assert.equal(result.watchThroughSeason, 1);
  assert.equal(result.label, "Season 5 complete");
  assert.equal(result.fullSeasonCount, null);
  assert.equal(result.fullSeries, false);
});

test("specials do not add to the number of full seasons", () => {
  const title = evidence("Breaking Bad");
  title.show.seasons.push({season_number: 0, episode_count: 1});
  title.seasons.push({season_number: 0, episodes: []});
  const result = evaluate(title);
  assert.equal(result.fullSeries, true);
  assert.equal(result.fullSeasonCount, 5);
});

test("a split season, duplicate episode, or future finale cannot verify a full season", () => {
  for (const change of [
    (episodes) => { episodes.at(-1).episode_type = "mid_season"; },
    (episodes) => { episodes.at(-1).episode_number = episodes[0].episode_number; },
    (episodes) => { episodes.at(-1).air_date = "2026-12-04"; },
    (episodes) => { episodes.at(-1).air_date = "2026-12-03"; },
  ]) {
    const title = evidence("Severance");
    change(title.seasons[1].episodes);
    assert.deepEqual(evaluate(title).fullSeasons, [1]);
  }
});

test("known upcoming season differs from missing evidence", () => {
  const title = evidence("Severance");
  title.show.seasons = title.show.seasons.slice(0, 1);
  title.show.number_of_seasons = 1;
  title.show.number_of_episodes = title.show.seasons[0].episode_count;
  title.seasons = title.seasons.slice(0, 1);
  title.seasons[0].episodes.at(-1).air_date = "2026-12-05";
  assert.equal(evaluate(title).fullSeasonCount, 0);
  delete title.seasons[0].episodes.at(-1).air_date;
  assert.equal(evaluate(title).fullSeasonCount, null);
});

test("inconsistent series totals and cancellation both withhold Full series", () => {
  const title = evidence("Breaking Bad");
  title.show.number_of_episodes++;
  assert.equal(evaluate(title).fullSeries, false);
  title.show.number_of_episodes--;
  title.show.status = "Canceled";
  const result = evaluate(title);
  assert.equal(result.lifecycle, "canceled");
  assert.equal(result.fullSeries, false);
  assert.deepEqual(result.fullSeasons, [1, 2, 3, 4, 5]);
});

test("an old unverified capture cannot acquire a durable whole-series label", () => {
  assert.equal(evaluate(evidence("Breaking Bad"), "2027-12-03T05:53:02Z").fullSeries, false);
});

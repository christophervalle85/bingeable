"use strict";

const assert = require("node:assert/strict");
const test = require("node:test");
const {runCatalogJob} = require("./catalog-job-fixture.cjs");
const {createCatalogSource} = require("../catalog-source");
const {createMemoryCatalogStore} = require("../catalog-store");

test("a scoped correction publishes a series-numbered season and leaves unrelated rejected seasons quiet", async () => {
  const showID = 725;
  const headers = [3, 2, 1].map((count, i) => ({
    id: 100 + i, season_number: i + 1, episode_count: count, air_date: "2025-01-01",
  }));
  const show = {id: showID, name: "Recorded seasons", status: "Returning Series", seasons: headers,
    number_of_seasons: 3, number_of_episodes: 6, next_episode_to_air: null};
  const episode = (season, number, type) => ({id: 1000 + number, show_id: showID,
    season_number: season, episode_number: number, air_date: "2025-02-02", episode_type: type});
  const inventories = [
    [episode(1, 1, "standard"), episode(1, 2, "standard"), episode(1, 3, "finale")],
    [],
    [],
  ];
  const store = createMemoryCatalogStore();
  async function run(at, change) {
    const reads = [];
    const source = createCatalogSource({apiKey: "offline", fetchImpl: async url => {
      const path = url.pathname;
      let body;
      if (path === "/3/tv/changes") body = {page: 1, total_pages: 1, results: change ? [{id: showID}] : []};
      else if (path === "/3/trending/tv/week" || path === "/3/tv/popular") body = {results: [{id: showID}]};
      else if (path === "/3/tv/" + showID + "/changes") body = {changes: [change]};
      else if (path === "/3/tv/" + showID && url.searchParams.has("append_to_response")) {
        // One batch of appended seasons built from the same per-season data.
        body = structuredClone(show);
        for (const key of url.searchParams.get("append_to_response").split(",")) {
          const season = headers.find(row => key === "season/" + row.season_number);
          assert.ok(season, key);
          reads.push(season.season_number);
          body[key] = {id: season.id, season_number: season.season_number, episodes: inventories[season.season_number - 1]};
        }
      } else if (path === "/3/tv/" + showID) body = show;
      else {
        const season = headers.find(row => path === "/3/tv/" + showID + "/season/" + row.season_number);
        assert.ok(season, path);
        reads.push(season.season_number);
        body = {id: season.id, season_number: season.season_number, episodes: inventories[season.season_number - 1]};
      }
      return new Response(JSON.stringify(body));
    }});
    const result = await runCatalogJob({store, source, now: at});
    assert.deepEqual(result.errors, []);
    assert.equal(result.published, 1);
    const card = (await store.readDiscoverPage()).cards.find(card => card.showID === showID);
    return {proof: card.readinessV2, reads};
  }

  const firstAt = "2026-06-01T06:00:00.000Z";
  const correctionAt = "2026-06-01T12:00:00.000Z";
  const laterAt = "2026-06-01T18:00:00.000Z";
  const initial = await run(firstAt);
  assert.deepEqual(initial.proof.fullSeasons, [1]);
  inventories[1] = [episode(2, 4, "standard"), episode(2, 5, "finale")];
  const corrected = await run(correctionAt, {
    key: "episode", items: [{time: correctionAt, value: {season_number: 2}}],
  });
  assert.deepEqual(corrected.proof.fullSeasons, [1, 2]);
  assert.equal(corrected.proof.label, "2 full seasons");
  assert.deepEqual(corrected.reads, [2]);
  assert.equal(corrected.proof.fullSeasonCount, null);
  assert.equal(corrected.proof.fullSeries, false);
  const evidence = [{seasonNumber: 1, observedAt: firstAt}, {seasonNumber: 2, observedAt: correctionAt}];
  assert.deepEqual(corrected.proof.seasonProofs, evidence);

  const later = await run(laterAt, {key: "status", items: [{time: laterAt}]});
  assert.deepEqual(later.reads, []);
  assert.deepEqual(later.proof.fullSeasons, [1, 2]);
  assert.deepEqual(later.proof.seasonProofs, evidence);
});

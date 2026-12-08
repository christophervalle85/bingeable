// Local simulator fixture. Run with FIRESTORE_EMULATOR_HOST=127.0.0.1:PORT
// and pass the desired HTTP port as the first argument. No live TMDB transport.
"use strict";

const {randomBytes} = require("node:crypto");
const express = require("express");
const {Firestore} = require("firebase-admin/firestore");
const {createSearchHandler} = require("../search-catalog");
const {createSearchStore} = require("../search-store");
// No App Check or ID tokens in the local fixture: every caller is let
// through as an unverified one, limited by network only.
const {allowAll} = require("./guard-fixture.cjs");

const titles = [
  {id: 95396, name: "Severance", seasons: 2, ended: false},
  {id: 1396, name: "Breaking Bad", seasons: 5, ended: true},
  {id: 94605, name: "Arcane", seasons: 2, ended: true},
  {id: 99001, name: "Q"},
];

async function startSearchFixture(port = 0) {
  if (!/^127\.0\.0\.1:\d+$/.test(process.env.FIRESTORE_EMULATOR_HOST ?? "")) {
    throw new Error("The Search fixture requires a loopback Firestore emulator.");
  }
  const projectId = "demo-search-" + randomBytes(5).toString("hex");
  const db = new Firestore({projectId});
  const now = Date.now();
  const observed = new Date(now - 1000).toISOString();
  const batch = db.batch();
  for (const title of titles.filter(t => t.seasons)) {
    const fullSeasons = Array.from({length: title.seasons}, (_, index) => index + 1);
    batch.set(db.doc("shows/" + title.id), {
      schemaVersion: 1, showID: title.id, name: title.name, seasonCount: title.seasons,
      status: title.ended ? "ended" : "returning", sourceUpdatedAt: observed,
      readiness: {ruleVersion: 1, lifecycle: title.ended ? "ended" : "ongoing",
        fullSeasons, verifiedSeasonCount: title.seasons, fullSeasonCount: title.seasons,
        watchThroughSeason: title.seasons, fullSeries: title.ended, sourceObservedAt: observed,
        verifiedAt: observed, expiresAt: title.ended ? null : new Date(now + 3600000).toISOString(),
        label: title.ended ? "Full series" : title.seasons + " full seasons"},
    });
  }
  await batch.commit();
  let lookups = 0;
  const app = express();
  app.use(express.json({limit: "2kb"}));
  const handler = createSearchHandler({guard: allowAll, store: createSearchStore(db), searchTMDB: async ({query, page}) => {
    lookups++;
    if (query.toLowerCase() === "fixture outage") throw new Error("Fixture unavailable");
    const matches = titles.filter(t => t.name.toLowerCase().includes(query.toLowerCase()));
    return {page, results: matches.map(({id, name}) => ({id, name, overview: ""}))};
  }});
  app.post("/:appProject/us-central1/searchCatalog", handler);
  const server = await new Promise((resolve, reject) => {
    const listener = app.listen(port, "127.0.0.1", () => resolve(listener));
    listener.once("error", reject);
  });
  return {db, projectId, port: server.address().port, lookups: () => lookups, close: async () => {
    await new Promise(resolve => server.close(resolve));
    await db.terminate();
  }};
}

if (require.main === module) {
  startSearchFixture(Number(process.argv[2] ?? 5001)).then(fixture => {
    console.log("Local simulator Search fixture listening on port", fixture.port);
  }).catch(error => { console.error(error); process.exitCode = 1; });
}

module.exports = {startSearchFixture};

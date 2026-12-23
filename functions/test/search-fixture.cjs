// Local simulator fixture. Run with FIRESTORE_EMULATOR_HOST=127.0.0.1:PORT
// and pass the desired HTTP port as the first argument. No live TMDB transport.
"use strict";

const {randomBytes} = require("node:crypto");
const {setTimeout: sleepFor} = require("node:timers/promises");
const express = require("express");
const {Firestore} = require("firebase-admin/firestore");
const {createSearchHandler} = require("../search-catalog");
const {createSearchStore} = require("../search-store");
const {DEV_SEARCH_LIMITS} = require("../catalog-projects");
// No App Check or ID tokens in the local fixture: every caller is let
// through as an unverified one, under the development limits. The emulator
// reports a lock conflict (ABORTED, or a closed transaction) 2-9 s in, so the
// fixture widens the contention retry window (production keeps 3 s).
const {allowAll} = require("./guard-fixture.cjs");

const titles = [
  {id: 95396, name: "Severance", seasons: 2, ended: false},
  {id: 1396, name: "Breaking Bad", seasons: 5, ended: true},
  {id: 94605, name: "Arcane", seasons: 2, ended: true},
  {id: 99001, name: "Q"},
];

/**
 * Starts the fixture on 127.0.0.1. Takes `{port, holdLookups, onWait}` or,
 * as before, a bare port number.
 *
 * - `holdLookups`: every TMDB lookup waits at a gate until `releaseLookups()`.
 *   A lookup only runs after its request took the lease, so
 *   `waitForHeldLookup()` resolving means a request owns the lease and is held.
 * - `onWait(ms)`: called each time a request sleeps on the wait path (another
 *   request holds the lease), before the sleep. If it returns a promise, the
 *   sleep starts only after it settles, so a test can order the next poll.
 */
async function startSearchFixture(options = {}) {
  const {port = 0, holdLookups = false, onWait} = typeof options === "number" ? {port: options} : options;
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
  let releaseGate;
  const gate = holdLookups ? new Promise(resolve => { releaseGate = resolve; }) : null;
  let held = 0;
  const heldWaiters = [];
  const app = express();
  app.use(express.json({limit: "2kb"}));
  const sleep = async ms => {
    if (onWait) await onWait(ms);
    await sleepFor(ms);
  };
  const handler = createSearchHandler({guard: allowAll, store: createSearchStore(db, {admissionThreshold: 950, limits: DEV_SEARCH_LIMITS, contentionBudgetMs: 15000}), sleep, searchTMDB: async ({query, page}) => {
    lookups++;
    if (gate) {
      held++;
      heldWaiters.splice(0).forEach(resolve => resolve());
      await gate;
    }
    if (query.toLowerCase() === "fixture outage") throw new Error("Fixture unavailable");
    const matches = titles.filter(t => t.name.toLowerCase().includes(query.toLowerCase()));
    return {page, results: matches.map(({id, name}) => ({id, name, overview: ""}))};
  }});
  app.post("/:appProject/us-central1/searchCatalog", handler);
  const server = await new Promise((resolve, reject) => {
    const listener = app.listen(port, "127.0.0.1", () => resolve(listener));
    listener.once("error", reject);
  });
  return {db, projectId, port: server.address().port, lookups: () => lookups,
    // Resolves once at least one lookup is waiting at the gate (holdLookups).
    waitForHeldLookup: () => held > 0 ? Promise.resolve() : new Promise(resolve => heldWaiters.push(resolve)),
    // Opens the gate for held and later lookups. A no-op without holdLookups.
    releaseLookups: () => releaseGate?.(),
    close: async () => {
      releaseGate?.();
      await new Promise(resolve => server.close(resolve));
      await db.terminate();
    }};
}

if (require.main === module) {
  startSearchFixture({port: Number(process.argv[2] ?? 5001)}).then(fixture => {
    console.log("Local simulator Search fixture listening on port", fixture.port);
  }).catch(error => { console.error(error); process.exitCode = 1; });
}

module.exports = {startSearchFixture};

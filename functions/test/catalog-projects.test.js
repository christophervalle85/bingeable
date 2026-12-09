"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const {DEV_PROJECT, CATALOG_SYNC_LIMIT_DEFAULT, catalogAdmissionSettings, catalogRunCaps, nearAdmissionLimit} =
  require("../catalog-projects");
const {createCatalogSource, DEFAULT_REQUESTS} = require("../catalog-source");
const {runCatalogJob, DEFAULT_TITLES} = require("../catalog-job");

test("only the development project gets the catalog size limit", () => {
  assert.deepEqual(catalogAdmissionSettings({GCLOUD_PROJECT: DEV_PROJECT}),
    {projectID: DEV_PROJECT, admissionThreshold: 950, projectResolved: true});
  assert.equal(catalogAdmissionSettings({GCLOUD_PROJECT: "bingeable-prod"}).admissionThreshold, null);
  assert.equal(catalogAdmissionSettings({FIREBASE_CONFIG: JSON.stringify({projectId: DEV_PROJECT})}).admissionThreshold, 950);
  assert.equal(catalogAdmissionSettings({GCLOUD_PROJECT: "demo-x", FIREBASE_CONFIG: JSON.stringify({projectId: DEV_PROJECT})})
    .admissionThreshold, null);
});

test("an unresolved project keeps production behavior instead of throwing", () => {
  for (const env of [{}, {FIREBASE_CONFIG: "/path/to/config.json"}, {FIREBASE_CONFIG: "{}"}, {FIREBASE_CONFIG: "null"}]) {
    assert.deepEqual(catalogAdmissionSettings(env), {projectID: null, admissionThreshold: null, projectResolved: false});
  }
});

test("the size warning starts at 900 by the larger count", () => {
  assert.equal(nearAdmissionLimit({workCount: 899, showCount: 899}), false);
  assert.equal(nearAdmissionLimit({workCount: 900, showCount: 10}), true);
  assert.equal(nearAdmissionLimit({workCount: 10, showCount: 905}), true);
  assert.equal(nearAdmissionLimit({workCount: null, showCount: null}), false);
  assert.equal(nearAdmissionLimit(undefined), false);
});

// ---- Per-run caps (docs/specs/catalog-dev-run-caps.md) -----------------------

const PROJECTS = [DEV_PROJECT, "bingeable-prod", "demo-bingeable", "unknown-project", null, undefined, ""];

test("AC1: only the development project gets 60 shows and 200 requests per run", () => {
  assert.deepEqual(catalogRunCaps(DEV_PROJECT), {titles: 60, requests: 200});
  for (const projectID of PROJECTS.slice(1)) {
    assert.deepEqual(catalogRunCaps(projectID), {titles: 30, requests: 100}, String(projectID));
  }
  // Near misses of the development ID are other projects.
  for (const projectID of [DEV_PROJECT.toUpperCase(), " " + DEV_PROJECT, DEV_PROJECT + "-x"]) {
    assert.deepEqual(catalogRunCaps(projectID), {titles: 30, requests: 100}, projectID);
  }
});

test("AC1: each call returns its own caps object, so a caller can't change another's", () => {
  const caps = catalogRunCaps(DEV_PROJECT);
  caps.titles = 1000;
  assert.deepEqual(catalogRunCaps(DEV_PROJECT), {titles: 60, requests: 200});
});

test("AC1: CATALOG_SYNC_LIMIT's default is the development show cap, 60", () => {
  assert.equal(CATALOG_SYNC_LIMIT_DEFAULT, 60);
  assert.equal(CATALOG_SYNC_LIMIT_DEFAULT, catalogRunCaps(DEV_PROJECT).titles);
});

test("AC1b: every project's caps are accepted by createCatalogSource and runCatalogJob", async () => {
  // A store that never grants the lease: runCatalogJob validates its options,
  // then returns before any read or request.
  const store = {acquire: async () => null};
  const fetchImpl = async () => { throw new Error("no request expected"); };
  for (const projectID of PROJECTS) {
    const caps = catalogRunCaps(projectID);
    const source = createCatalogSource({apiKey: "offline", requestLimit: caps.requests, fetchImpl});
    assert.equal(source.remainingRequests, caps.requests, String(projectID));
    assert.deepEqual(await runCatalogJob({store, source, titleLimit: caps.titles}), {skipped: true}, String(projectID));
  }
});

test("AC1b: the production caps are the source and job defaults", () => {
  assert.deepEqual(catalogRunCaps("bingeable-prod"), {titles: DEFAULT_TITLES, requests: DEFAULT_REQUESTS});
  assert.equal(createCatalogSource({apiKey: "offline", fetchImpl: async () => {}}).remainingRequests,
    catalogRunCaps(null).requests);
});

// ---- Search limits (docs/specs/search-budgets.md section 4.2) ----------------

const {SEARCH_LIMITS, DEV_SEARCH_LIMITS, searchLimits, searchLimitsProfile, validateSearchLimits} =
  require("../catalog-projects");

test("AC13: only the development project gets the development search limits", () => {
  assert.deepEqual({...SEARCH_LIMITS}, {networkPerMinute: 10, networkPerHour: 45, installPerHour: 30,
    upstreamPerHour: 300, upstreamPerDay: 3000, newInstallShare: 0.25, unverifiedShare: 0.25, shards: 10,
    tmdbPerSecond: 1, tmdbInFlight: 2, breakerMs: 600000});
  assert.deepEqual({...DEV_SEARCH_LIMITS}, {...SEARCH_LIMITS, networkPerMinute: 20, networkPerHour: 120,
    installPerHour: 60, upstreamPerHour: 600, upstreamPerDay: 5000, tmdbPerSecond: 2.5});
  assert.equal(searchLimits(DEV_PROJECT), DEV_SEARCH_LIMITS);
  assert.equal(searchLimitsProfile(DEV_PROJECT), "development");
  for (const projectID of [...PROJECTS.slice(1), DEV_PROJECT.toUpperCase(), " " + DEV_PROJECT, DEV_PROJECT + "-x"]) {
    assert.equal(searchLimits(projectID), SEARCH_LIMITS, String(projectID));
    assert.equal(searchLimitsProfile(projectID), "production", String(projectID));
  }
  // Frozen, so no caller can loosen the shared object.
  assert.equal(Object.isFrozen(SEARCH_LIMITS), true);
  assert.equal(Object.isFrozen(DEV_SEARCH_LIMITS), true);
  // Both profiles pass the store's validation, and the network hour cap stays
  // within 20% of the hourly total (threat model C2).
  for (const limits of [SEARCH_LIMITS, DEV_SEARCH_LIMITS]) {
    assert.equal(validateSearchLimits(limits), limits);
    assert.ok(limits.networkPerHour <= 0.2 * limits.upstreamPerHour);
  }
});

test("AC13: no environment variable can change the search limits", () => {
  const fs = require("node:fs");
  const path = require("node:path");
  for (const fn of [searchLimits, searchLimitsProfile, validateSearchLimits]) {
    assert.doesNotMatch(fn.toString(), /process\.env|\benv\b/, fn.name);
  }
  for (const file of ["search-store.js", "firestore-retry.js"]) {
    assert.doesNotMatch(fs.readFileSync(path.join(__dirname, "..", file), "utf8"), /process\.env/, file);
  }
  const saved = process.env.SEARCH_UPSTREAM_PER_HOUR;
  process.env.SEARCH_UPSTREAM_PER_HOUR = "100000";
  try {
    assert.equal(searchLimits("bingeable-prod").upstreamPerHour, 300);
    assert.equal(searchLimits(DEV_PROJECT).upstreamPerHour, 600);
  } finally {
    if (saved === undefined) delete process.env.SEARCH_UPSTREAM_PER_HOUR;
    else process.env.SEARCH_UPSTREAM_PER_HOUR = saved;
  }
});

test("Show Detail's breaker opening never exceeds Search's, so Search honours its trips", () => {
  const {searchLimits} = require("../catalog-projects");
  const {BREAKER_MS} = require("../show-detail-store");
  // Search counts a retryAt further out than its own breakerMs (plus a minute
  // of skew) as a bad write and ignores it. Show Detail's trips must stay
  // inside that, in both profiles.
  for (const projectID of [DEV_PROJECT, "bingeable-prod"]) {
    assert.ok(Number.isSafeInteger(BREAKER_MS) && BREAKER_MS > 0);
    assert.ok(BREAKER_MS <= searchLimits(projectID).breakerMs, projectID);
  }
});

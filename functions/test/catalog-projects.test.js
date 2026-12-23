"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const {DEV_PROJECT, PRODUCTION_PROJECT, SWITCH, CATALOG_SYNC_LIMIT_DEFAULT, projectSettings, currentProject,
  settingValue, validateProjectSettings, nearAdmissionLimit, RUN_CEILING, SEARCH_CEILING, DETAIL_CEILING,
  validateSearchLimits, validateDetailLimits} = require("../catalog-projects");
const {createCatalogSource, MAX_REQUESTS} = require("../catalog-source");
const {runCatalogJob, MAX_TITLES} = require("../catalog-job");

const PROD = projectSettings(PRODUCTION_PROJECT);
const DEV = projectSettings(DEV_PROJECT);
// Empty, unresolved and misspelled IDs, other projects, and names every object has.
const UNKNOWN = ["", null, undefined, 7, "demo-bingeable", "unknown-project", "bingeable-prod ", "Bingeable-Prod",
  "bingeable-prod2", "bingeable-pro", DEV_PROJECT.toUpperCase(), " " + DEV_PROJECT, DEV_PROJECT + "-x",
  "constructor", "__proto__", "toString"];

// ---- Each column, written out ------------------------------------------------

test("the development column: every feature by switch, up to 950 shows", () => {
  assert.equal(DEV_PROJECT, "bingeable-b8e5e");
  assert.deepEqual({...DEV}, {
    profile: "development", publishBrowse: true, runsPerDay: 4, titles: 60, requests: 200, titleSetting: true,
    rankedAdmissionLimit: 950, searchAdmissionLimit: 950,
    showEvidence: SWITCH, continueVisible: SWITCH, genreIntake: SWITCH, detailChangeInvalidation: SWITCH,
    feedMeasure: SWITCH, verificationCampaign: SWITCH,
    searchLimits: {networkPerMinute: 20, networkPerHour: 120, widePerHour: 360, installPerHour: 60, upstreamPerHour: 600,
      upstreamPerDay: 5000, newInstallShare: 0.25, unverifiedShare: 0.25, shards: 10, tmdbPerSecond: 2.5,
      tmdbInFlight: 2, breakerMs: 600000},
    detailLimits: {peerPerMinute: 60, peerPerHour: 300, widePerHour: 900, installPerHour: 60, perHour: 1500, perDay: 10000,
      perSecond: 5, newInstallShare: 0.5, unverifiedShare: 0.25},
  });
});

test("the production column: fixed values only, and Search and genre intake add no shows", () => {
  assert.equal(PRODUCTION_PROJECT, "bingeable-prod");
  assert.deepEqual({...PROD}, {
    profile: "production", publishBrowse: true, runsPerDay: 4, titles: 60, requests: 200, titleSetting: false,
    rankedAdmissionLimit: 950, searchAdmissionLimit: 0,
    showEvidence: true, continueVisible: true, genreIntake: false, detailChangeInvalidation: true,
    feedMeasure: false, verificationCampaign: false,
    searchLimits: {networkPerMinute: 10, networkPerHour: 45, widePerHour: 135, installPerHour: 30, upstreamPerHour: 600,
      upstreamPerDay: 5000, newInstallShare: 0.5, unverifiedShare: 0.25, shards: 10, tmdbPerSecond: 1,
      tmdbInFlight: 2, breakerMs: 600000},
    detailLimits: {peerPerMinute: 60, peerPerHour: 300, widePerHour: 900, installPerHour: 60, perHour: 1500, perDay: 10000,
      perSecond: 5, newInstallShare: 0.5, unverifiedShare: 0.25},
  });
  assert.ok(!Object.values(PROD).includes(SWITCH), "no production value may come from a deploy setting");
});

test("any other project ID, empty or misspelled ones included, gets the closed column", () => {
  const closed = {
    profile: "closed", publishBrowse: false, runsPerDay: 1, titles: 30, requests: 100, titleSetting: false,
    rankedAdmissionLimit: 0, searchAdmissionLimit: 0,
    showEvidence: false, continueVisible: false, genreIntake: false, detailChangeInvalidation: false,
    feedMeasure: false, verificationCampaign: false,
    searchLimits: {networkPerMinute: 10, networkPerHour: 45, widePerHour: 135, installPerHour: 30, upstreamPerHour: 300,
      upstreamPerDay: 3000, newInstallShare: 0.25, unverifiedShare: 0.25, shards: 10, tmdbPerSecond: 1,
      tmdbInFlight: 2, breakerMs: 600000},
    detailLimits: {peerPerMinute: 60, peerPerHour: 300, widePerHour: 600, installPerHour: 60, perHour: 1000, perDay: 3000,
      perSecond: 5, newInstallShare: 0.25, unverifiedShare: 0.25},
  };
  for (const projectID of UNKNOWN) assert.deepEqual({...projectSettings(projectID)}, closed, String(projectID));
});

test("the table can't be changed at runtime", () => {
  for (const settings of [DEV, PROD, projectSettings(null)]) {
    for (const value of [settings, settings.searchLimits, settings.detailLimits]) assert.equal(Object.isFrozen(value), true);
  }
});

// ---- Mistakes in the table ---------------------------------------------------

test("a column with any setting missing, misspelled or extra throws", () => {
  for (const key of Object.keys(PROD)) {
    const {[key]: value, ...rest} = PROD;
    assert.throws(() => validateProjectSettings(rest), /must have exactly/, key);
    assert.throws(() => validateProjectSettings({...rest, [key + "s"]: value}), /must have exactly/, key);
    assert.throws(() => validateProjectSettings({...PROD, [key]: undefined}), TypeError, key + " undefined");
  }
  assert.throws(() => validateProjectSettings({...PROD, extra: 1}), /must have exactly/);
  for (const value of [undefined, null, "x"]) assert.throws(() => validateProjectSettings(value), /must be an object/);
  assert.equal(validateProjectSettings(PROD), PROD);
});

test("a column with a value out of range throws", () => {
  for (const [change, pattern] of [
    [{titles: 61}, /titles/], [{titles: 0}, /titles/], [{requests: 201}, /requests/], [{requests: 1.5}, /requests/],
    [{rankedAdmissionLimit: 951}, /rankedAdmissionLimit/], [{rankedAdmissionLimit: -1}, /rankedAdmissionLimit/],
    [{searchAdmissionLimit: Infinity}, /searchAdmissionLimit/], [{searchAdmissionLimit: null}, /searchAdmissionLimit/],
    [{runsPerDay: 3}, /runsPerDay/], [{runsPerDay: 8}, /runsPerDay/], [{publishBrowse: SWITCH}, /publishBrowse/],
    [{showEvidence: "true"}, /showEvidence/], [{genreIntake: 1}, /genreIntake/],
    [{verificationCampaign: true}, /verificationCampaign/],
    [{searchLimits: {...PROD.searchLimits, upstreamPerHour: 601}}, /above the ceiling/],
    [{detailLimits: {...PROD.detailLimits, perHour: 1501}}, /above the ceiling/],
    [{detailLimits: {...PROD.detailLimits, widePerHour: 901}}, /above the ceiling/],
  ]) {
    assert.throws(() => validateProjectSettings({...PROD, ...change}), pattern, JSON.stringify(change));
  }
});

test("a switch is read only where the table says so, and a missing setting throws", () => {
  const unread = () => assert.fail("the deploy setting was read");
  assert.equal(settingValue(true, unread), true);
  assert.equal(settingValue(false, unread), false);
  assert.equal(settingValue(SWITCH, () => true), true);
  assert.equal(settingValue(SWITCH, () => false), false);
  assert.throws(() => settingValue(undefined, unread), /Missing project setting/);
});

// ---- Limits and their ceilings -----------------------------------------------

test("the ceilings are the approved maximums", () => {
  assert.deepEqual({...RUN_CEILING}, {titles: 60, requests: 200, admissions: 950});
  assert.deepEqual({...SEARCH_CEILING}, {networkPerMinute: 20, networkPerHour: 120, widePerHour: 360, installPerHour: 60,
    upstreamPerHour: 600, upstreamPerDay: 5000, newInstallShare: 0.5, unverifiedShare: 0.25, tmdbPerSecond: 2.5,
    tmdbInFlight: 2});
  assert.deepEqual({...DETAIL_CEILING}, {peerPerMinute: 60, peerPerHour: 300, widePerHour: 900, installPerHour: 60, perHour: 1500,
    perDay: 10000, perSecond: 5, newInstallShare: 0.5, unverifiedShare: 0.25});
  // The job and the source accept no more than the same ceiling, and the
  // catalog size stays under what Discover can publish.
  assert.equal(MAX_TITLES, RUN_CEILING.titles);
  assert.equal(MAX_REQUESTS, RUN_CEILING.requests);
  assert.ok(RUN_CEILING.admissions < require("../discover-browse").MAX_BROWSE_SHOWS);
});

test("each project's limits pass the checks, and any value above its ceiling fails", () => {
  for (const settings of [DEV, PROD, projectSettings("")]) {
    assert.equal(validateSearchLimits(settings.searchLimits), settings.searchLimits, settings.profile);
    assert.equal(validateDetailLimits(settings.detailLimits), settings.detailLimits, settings.profile);
    // One network stays well under the shared hourly limit.
    assert.ok(settings.searchLimits.networkPerHour <= 0.2 * settings.searchLimits.upstreamPerHour, settings.profile);
    assert.ok(settings.detailLimits.peerPerHour <= 0.3 * settings.detailLimits.perHour, settings.profile);
  }
  for (const [validate, limits, ceiling] of [[validateSearchLimits, PROD.searchLimits, SEARCH_CEILING],
    [validateDetailLimits, PROD.detailLimits, DETAIL_CEILING]]) {
    for (const [key, max] of Object.entries(ceiling)) {
      assert.throws(() => validate({...limits, [key]: max + (Number.isInteger(max) ? 1 : 0.01)}), /above the ceiling/, key);
      for (const bad of [undefined, null, NaN, -1, String(max)]) {
        assert.throws(() => validate({...limits, [key]: bad}), TypeError, key + " " + bad);
      }
      const {[key]: _, ...missing} = limits;
      assert.throws(() => validate(missing), /must have exactly/, key);
    }
  }
});

test("every project's run size is accepted by the source and the job", async () => {
  // A store that never grants the lease: runCatalogJob validates its options,
  // then returns before any read or request.
  const store = {acquire: async () => null};
  const fetchImpl = async () => { throw new Error("no request expected"); };
  for (const {profile, titles, requests, rankedAdmissionLimit} of [DEV, PROD, projectSettings(null)]) {
    const source = createCatalogSource({apiKey: "offline", requestLimit: requests, fetchImpl});
    assert.equal(source.remainingRequests, requests, profile);
    assert.deepEqual(await runCatalogJob({store, source, titleLimit: titles, admissionThreshold: rankedAdmissionLimit}),
      {skipped: true}, profile);
  }
  assert.equal(CATALOG_SYNC_LIMIT_DEFAULT, DEV.titles);
});

test("no environment variable can change the limits", () => {
  const fs = require("node:fs");
  const path = require("node:path");
  for (const file of ["search-store.js", "show-detail-store.js", "firestore-retry.js"]) {
    assert.doesNotMatch(fs.readFileSync(path.join(__dirname, "..", file), "utf8"), /process\.env/, file);
  }
  for (const fn of [projectSettings, validateSearchLimits, validateDetailLimits]) {
    assert.doesNotMatch(fn.toString(), /process\.env|\benv\b/, fn.name);
  }
});

test("Show Detail's and the job's pause never exceeds Search's, so Search honours it", () => {
  const {BREAKER_MS} = require("../show-detail-store");
  // Search counts a retryAt further out than its own breakerMs (plus a minute
  // of skew) as a bad write and ignores it.
  assert.ok(Number.isSafeInteger(BREAKER_MS) && BREAKER_MS > 0);
  for (const settings of [DEV, PROD, projectSettings(null)]) {
    assert.ok(BREAKER_MS <= settings.searchLimits.breakerMs, settings.profile);
  }
});

// ---- Which project this is ---------------------------------------------------

test("the project comes from GCLOUD_PROJECT, then FIREBASE_CONFIG", () => {
  const config = JSON.stringify({projectId: DEV_PROJECT});
  assert.deepEqual(currentProject({GCLOUD_PROJECT: PRODUCTION_PROJECT}), {projectID: PRODUCTION_PROJECT, settings: PROD});
  assert.deepEqual(currentProject({FIREBASE_CONFIG: config}), {projectID: DEV_PROJECT, settings: DEV});
  assert.equal(currentProject({GCLOUD_PROJECT: "demo-x", FIREBASE_CONFIG: config}).settings.profile, "closed");
  for (const env of [{}, {FIREBASE_CONFIG: "/path/to/config.json"}, {FIREBASE_CONFIG: "{}"}, {FIREBASE_CONFIG: "null"}]) {
    const {projectID, settings} = currentProject(env);
    assert.deepEqual([projectID, settings.profile], [null, "closed"], JSON.stringify(env));
  }
});

test("the size warning starts at 900 by the larger count", () => {
  assert.equal(nearAdmissionLimit({workCount: 899, showCount: 899}), false);
  assert.equal(nearAdmissionLimit({workCount: 900, showCount: 10}), true);
  assert.equal(nearAdmissionLimit({workCount: 10, showCount: 905}), true);
  assert.equal(nearAdmissionLimit({workCount: null, showCount: null}), false);
  assert.equal(nearAdmissionLimit(undefined), false);
});

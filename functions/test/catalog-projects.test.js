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

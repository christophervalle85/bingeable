"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const {DEV_PROJECT, catalogAdmissionSettings, nearAdmissionLimit} = require("../catalog-projects");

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

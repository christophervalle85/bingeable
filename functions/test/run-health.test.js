"use strict";

const assert = require("node:assert/strict");
const {test} = require("node:test");
const {runHealth, thrownRunHealth, errorReason} = require("../run-health");

const clean = {attempted: 3, published: 1, deferred: 1, failed: 0, unchanged: 1, outOfBudget: 0, parked: 0, errors: []};

test("a clean run is ok", () => {
  assert.deepEqual(runHealth(clean), {status: "ok", reasons: []});
});

test("a skipped run is ok, whatever the reason", () => {
  for (const skippedReason of [undefined, "lease_held", "already_ran"]) {
    assert.deepEqual(runHealth({skipped: true, skippedReason}), {status: "ok", reasons: []}, String(skippedReason));
  }
});

test("expected states are counts and never raise the status", () => {
  const run = {...clean, deferred: 4, parked: 2, parking: {newlyParked: 0, unparked: 1},
    refresh: {deferrals: {batchLimit: 3, callLimit: 1, requests: 0, time: 0, newerWriter: 0, throttled: 0}}};
  for (const skippedReason of ["backlog", "no_time", "no_requests", "catalog_full", "browse_stats_stale"]) {
    const intake = {ran: false, skippedReason, backlogCauses: skippedReason === "backlog" ? ["overdue"] : []};
    assert.deepEqual(runHealth({...run, intake}), {status: "ok", reasons: []}, skippedReason);
  }
});

test("each known error message maps to its reason and makes the run degraded", () => {
  const cases = [
    ["Refresh failed for show 42 (HTTP_404)", "refresh_failed"],
    ["Refresh failed for show 7 (TMDB_TIMEOUT)", "refresh_failed"],
    ["Discover page publication failed", "publish_failed"],
    ["Browse catalog was not published", "publish_failed"],
    ["Browse catalog publication failed", "publish_failed"],
    ["Browse headroom not recorded", "publish_failed"],
    ["Discovery unavailable", "discovery_unavailable"],
    ["Ranking admissions failed", "admissions_failed"],
    ["Overdue count unavailable", "count_failed"],
    ["Missing TV change coverage from 2026-12-01 through 2026-12-02", "change_coverage_gap"],
    ["Change feed unavailable", "change_feed_unavailable"],
    ["Change hints unavailable", "change_hints_unavailable"],
    ["Change list day skipped", "change_day_skipped"],
    ["Schedule sweep unavailable", "sweep_unavailable"],
    ["Visible lane unavailable", "visible_lane_unavailable"],
    ["Genre intake request failed", "intake_failed"],
    ["Genre intake admissions failed", "intake_failed"],
    ["Genre intake cursor not recorded", "intake_failed"],
  ];
  for (const [message, reason] of cases) {
    assert.equal(errorReason(message), reason, message);
    assert.deepEqual(runHealth({...clean, errors: [message]}), {status: "degraded", reasons: [reason]}, message);
  }
});

test("an unknown message is still degraded, as other_error", () => {
  assert.deepEqual(runHealth({...clean, errors: ["Something new"]}), {status: "degraded", reasons: ["other_error"]});
  assert.equal(errorReason(42), "other_error");
});

test("reasons are unique, in the order first seen", () => {
  const errors = ["Refresh failed for show 1 (HTTP_500)", "Overdue count unavailable",
    "Refresh failed for show 2 (HTTP_404)", "Discover page publication failed"];
  assert.deepEqual(runHealth({...clean, errors}),
    {status: "degraded", reasons: ["refresh_failed", "count_failed", "publish_failed"]});
});

test("a missing or malformed report is failed or degraded, never ok", () => {
  for (const report of [null, undefined, "report"]) {
    assert.deepEqual(runHealth(report), {status: "failed", reasons: ["no_report"]}, String(report));
  }
  assert.deepEqual(runHealth({attempted: 0}), {status: "degraded", reasons: ["no_report"]});
});

test("a thrown run is failed, as lease_lost or run_threw, without the error's message", () => {
  assert.deepEqual(thrownRunHealth(new Error("Catalog worker lease lost")), {status: "failed", reasons: ["lease_lost"]});
  const secret = new Error("GET https://api.example/3/tv/1?api_key=secret failed");
  const health = thrownRunHealth(secret);
  assert.deepEqual(health, {status: "failed", reasons: ["run_threw"]});
  assert.ok(!JSON.stringify(health).includes("secret"));
  assert.deepEqual(thrownRunHealth(undefined), {status: "failed", reasons: ["run_threw"]});
});

test("a failed count in either admission path degrades the run only once", () => {
  const failed = {skippedReason: "count_failed"};
  for (const fields of [{admissions: failed}, {intake: failed}, {admissions: failed, intake: failed}]) {
    assert.deepEqual(runHealth({...clean, ...fields}), {status: "degraded", reasons: ["count_failed"]});
  }
});

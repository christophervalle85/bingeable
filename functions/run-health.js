"use strict";

// One place decides how a catalog run went, and so the log severity: "ok"
// (info), "degraded" (warning) or "failed" (error). Expected states, such as
// long-show pacing, a parked show rechecked or an intake skip, are counts in the
// report and never reasons here. Pure; no I/O.

const {refreshErrorCode} = require("./refresh-errors");

// The job's error messages, by prefix, and the reason each one stands for.
// Anything not listed is still degraded, as "other_error".
const ERROR_REASONS = [
  ["Refresh failed for show ", "refresh_failed"],
  ["Discover page publication failed", "publish_failed"],
  ["Browse catalog was not published", "publish_failed"],
  ["Browse catalog publication failed", "publish_failed"],
  ["Browse headroom not recorded", "publish_failed"],
  ["Discovery unavailable", "discovery_unavailable"],
  ["Ranking admissions failed", "admissions_failed"],
  ["Overdue count unavailable", "count_failed"],
  ["Missing TV change coverage", "change_coverage_gap"],
  ["Change feed unavailable", "change_feed_unavailable"],
  ["Change hints unavailable", "change_hints_unavailable"],
  ["Change list day skipped", "change_day_skipped"],
  ["Schedule sweep unavailable", "sweep_unavailable"],
  ["Visible lane unavailable", "visible_lane_unavailable"],
  ["Genre intake ", "intake_failed"],
];

function errorReason(message) {
  if (typeof message !== "string") return "other_error";
  const match = ERROR_REASONS.find(([prefix]) => message.startsWith(prefix));
  return match ? match[1] : "other_error";
}

// `stats` is the job's report. Reasons are unique, in the order first seen.
function runHealth(stats) {
  if (stats === null || typeof stats !== "object") return {status: "failed", reasons: ["no_report"]};
  if (stats.skipped === true) return {status: "ok", reasons: []};
  const reasons = [];
  const add = reason => { if (!reasons.includes(reason)) reasons.push(reason); };
  if (!Array.isArray(stats.errors)) add("no_report");
  else for (const message of stats.errors) add(errorReason(message));
  if (stats.admissions?.skippedReason === "count_failed" || stats.intake?.skippedReason === "count_failed") {
    add("count_failed");
  }
  return {status: reasons.length ? "degraded" : "ok", reasons};
}

// For a run that threw: a code from refresh-errors' fixed list, never the
// error's own message.
function thrownRunHealth(error) {
  return {status: "failed", reasons: [refreshErrorCode(error) === "LEASE_LOST" ? "lease_lost" : "run_threw"]};
}

module.exports = {runHealth, thrownRunHealth, errorReason};

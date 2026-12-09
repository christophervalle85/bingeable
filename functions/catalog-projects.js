"use strict";

// The only hosted project where development-only catalog behavior may run.
const DEV_PROJECT = "bingeable-b8e5e";
const DEV_ADMISSION_THRESHOLD = 950;
const ADMISSION_WARNING_SIZE = 900;
// Per-run caps for the scheduled catalog job: shows refreshed and TMDB
// requests. They live in code, not .env, so no environment file can raise
// production's. catalog-source.js and catalog-job.js accept up to the
// development caps; their defaults are the production caps.
const DEV_RUN_CAPS = Object.freeze({titles: 60, requests: 200});
const RUN_CAPS = Object.freeze({titles: 30, requests: 100});
// CATALOG_SYNC_LIMIT's deploy-time default. It can only lower the caps above.
const CATALOG_SYNC_LIMIT_DEFAULT = DEV_RUN_CAPS.titles;

function projectFromEnv(env) {
  if (env.GCLOUD_PROJECT) return env.GCLOUD_PROJECT;
  try {
    const config = JSON.parse(env.FIREBASE_CONFIG || "{}");
    return typeof config?.projectId === "string" && config.projectId ? config.projectId : null;
  } catch {
    // firebase-admin also accepts a file path here. Treat it as unresolved
    // rather than failing every function at module load.
    return null;
  }
}

// Only development limits catalog growth. An unresolved project keeps the
// production behavior (no limit) and reports it so the caller can log once.
function catalogAdmissionSettings(env = process.env) {
  const projectID = projectFromEnv(env);
  return {
    projectID,
    admissionThreshold: projectID === DEV_PROJECT ? DEV_ADMISSION_THRESHOLD : null,
    projectResolved: projectID !== null,
  };
}

// Development gets the larger caps. Production, and a project that can't be
// resolved (null, undefined or ""), keep the production caps.
function catalogRunCaps(projectID) {
  const caps = projectID === DEV_PROJECT ? DEV_RUN_CAPS : RUN_CAPS;
  return {titles: caps.titles, requests: caps.requests};
}

// Catalog Search miss limits (docs/specs/search-budgets.md section 4.2). Cache
// hits are free. Development gets the larger profile; production, and any
// project that can't be resolved, gets the production profile. Like the run
// caps, they live in code so no environment file can raise them.
const SEARCH_LIMITS = Object.freeze({networkPerMinute: 10, networkPerHour: 45, installPerHour: 30,
  upstreamPerHour: 300, upstreamPerDay: 3000, newInstallShare: 0.25, unverifiedShare: 0.25, shards: 10,
  tmdbPerSecond: 1, tmdbInFlight: 2, breakerMs: 600000});
const DEV_SEARCH_LIMITS = Object.freeze({...SEARCH_LIMITS, networkPerMinute: 20, networkPerHour: 120,
  installPerHour: 60, upstreamPerHour: 600, upstreamPerDay: 5000, tmdbPerSecond: 2.5});

function searchLimits(projectID) {
  return projectID === DEV_PROJECT ? DEV_SEARCH_LIMITS : SEARCH_LIMITS;
}

// For the startup log: which profile a project gets.
function searchLimitsProfile(projectID) {
  return projectID === DEV_PROJECT ? "development" : "production";
}

const SEARCH_COUNTS = ["networkPerMinute", "networkPerHour", "installPerHour", "upstreamPerHour", "upstreamPerDay",
  "tmdbInFlight"];
const SEARCH_SHARES = ["newInstallShare", "unverifiedShare"];
const MAX_SHARDS = 50;
const MAX_BREAKER_MS = 24 * 3600000;

/**
 * Checks a search limits object and returns it frozen. Counts are positive
 * safe integers and shares lie between 0 and 1. `shards` is 1-50 and every
 * total (hour, day, and each pool's share of them) is at least `shards`, so
 * no shard gets a zero cap. No value may be looser than the development
 * profile (for `breakerMs`, shorter is looser), so a test or a caller can
 * only tighten the limits.
 */
function validateSearchLimits(limits) {
  if (!limits || typeof limits !== "object") throw new TypeError("Search limits must be an object");
  const expected = Object.keys(SEARCH_LIMITS);
  const keys = Object.keys(limits);
  if (keys.length !== expected.length || !expected.every(key => Object.hasOwn(limits, key))) {
    throw new TypeError("Search limits must have exactly: " + expected.join(", "));
  }
  for (const key of SEARCH_COUNTS) {
    const value = limits[key];
    if (!Number.isSafeInteger(value) || value < 1) throw new TypeError("Search limit " + key + " must be a positive integer");
  }
  for (const key of SEARCH_SHARES) {
    const value = limits[key];
    if (typeof value !== "number" || !(value >= 0 && value <= 1)) throw new TypeError("Search limit " + key + " must be 0-1");
  }
  if (!Number.isSafeInteger(limits.shards) || limits.shards < 1 || limits.shards > MAX_SHARDS) {
    throw new TypeError("Search limit shards must be 1-" + MAX_SHARDS);
  }
  if (!(Number.isFinite(limits.tmdbPerSecond) && limits.tmdbPerSecond > 0)) {
    throw new TypeError("Search limit tmdbPerSecond must be positive");
  }
  // A shorter breaker is looser, so it may not go below the development
  // value (10 minutes); longer is stricter, up to a day.
  if (!Number.isSafeInteger(limits.breakerMs) || limits.breakerMs < DEV_SEARCH_LIMITS.breakerMs ||
      limits.breakerMs > MAX_BREAKER_MS) {
    throw new TypeError("Search limit breakerMs must be 10 minutes to 1 day");
  }
  for (const key of [...SEARCH_COUNTS, ...SEARCH_SHARES, "tmdbPerSecond"]) {
    if (limits[key] > DEV_SEARCH_LIMITS[key]) throw new TypeError("Search limit " + key + " is above the development profile");
  }
  for (const total of ["upstreamPerHour", "upstreamPerDay"]) {
    const pools = [limits[total], ...SEARCH_SHARES.filter(share => limits[share] > 0)
      .map(share => Math.floor(limits[total] * limits[share]))];
    if (pools.some(value => value < limits.shards)) throw new TypeError("Search limit " + total + " is below the shard count");
  }
  return Object.isFrozen(limits) ? limits : Object.freeze({...limits});
}

function nearAdmissionLimit(admissions) {
  const {workCount, showCount} = admissions ?? {};
  return Number.isSafeInteger(workCount) && Number.isSafeInteger(showCount) &&
    Math.max(workCount, showCount) >= ADMISSION_WARNING_SIZE;
}

module.exports = {DEV_PROJECT, DEV_ADMISSION_THRESHOLD, ADMISSION_WARNING_SIZE, CATALOG_SYNC_LIMIT_DEFAULT,
  catalogAdmissionSettings, catalogRunCaps, nearAdmissionLimit,
  SEARCH_LIMITS, DEV_SEARCH_LIMITS, searchLimits, searchLimitsProfile, validateSearchLimits};

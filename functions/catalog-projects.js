"use strict";

// Every catalog setting that differs between Firebase projects, in one table.
// The values live in code, so no environment file can loosen them, and a
// project that isn't listed gets the closed column.

const DEV_PROJECT = "bingeable-b8e5e";
const PRODUCTION_PROJECT = "bingeable-prod";
const ADMISSION_WARNING_SIZE = 900;

// The value comes from its deploy setting in .env. Only development uses this:
// functions/.env is shared by every project, so a setting meant for
// development could otherwise change production.
const SWITCH = "switch";

// ---- Fixed ceilings ----------------------------------------------------------
// The most any project may be given. A value above its ceiling stops the
// functions from loading, so a typo can't raise a limit far past what was
// approved. Raising a limit past its ceiling means changing both on purpose.

// Discover can't publish more than 1,000 shows (MAX_BROWSE_SHOWS), so
// admissions stop below that.
const RUN_CEILING = Object.freeze({titles: 60, requests: 200, admissions: 950});
const SEARCH_CEILING = Object.freeze({networkPerMinute: 20, networkPerHour: 120, widePerHour: 360, installPerHour: 60,
  upstreamPerHour: 600, upstreamPerDay: 5000, newInstallShare: 0.5, unverifiedShare: 0.25,
  tmdbPerSecond: 2.5, tmdbInFlight: 2});
const DETAIL_CEILING = Object.freeze({peerPerMinute: 60, peerPerHour: 300, widePerHour: 900, installPerHour: 60,
  perHour: 1500, perDay: 10000, perSecond: 5, newInstallShare: 0.5, unverifiedShare: 0.25});
const MAX_SHARDS = 50;
// A shorter breaker is looser, so it has a floor as well as a maximum.
const MIN_BREAKER_MS = 10 * 60000;
const MAX_BREAKER_MS = 24 * 3600000;

// ---- Request limits ----------------------------------------------------------
// Misses only: an answer that is already saved never counts.

// Catalog Search. The first set is the closed column's and the tightest. `network`
// is a caller's IPv4 address or IPv6 /64; `wide` is the /48 around an IPv6 one.
const SEARCH_LIMITS = Object.freeze({networkPerMinute: 10, networkPerHour: 45, widePerHour: 135, installPerHour: 30,
  upstreamPerHour: 300, upstreamPerDay: 3000, newInstallShare: 0.25, unverifiedShare: 0.25, shards: 10,
  tmdbPerSecond: 1, tmdbInFlight: 2, breakerMs: 600000});
const DEV_SEARCH_LIMITS = Object.freeze({...SEARCH_LIMITS, networkPerMinute: 20, networkPerHour: 120,
  widePerHour: 360, installPerHour: 60, upstreamPerHour: 600, upstreamPerDay: 5000, tmdbPerSecond: 2.5});
// To change the new-install share, edit it here and in OPEN_DETAIL_LIMITS.
const PRODUCTION_SEARCH_LIMITS = Object.freeze({...SEARCH_LIMITS, upstreamPerHour: 600, upstreamPerDay: 5000,
  newInstallShare: 0.5});

// Show Detail. Development runs production's limits. `peer` is a caller's
// network (an IPv4 address or an IPv6 /64); `wide` is the /48 around an IPv6 one.
const DETAIL_LIMITS = Object.freeze({peerPerMinute: 60, peerPerHour: 300, widePerHour: 600, installPerHour: 60,
  perHour: 1000, perDay: 3000, perSecond: 5, newInstallShare: 0.25, unverifiedShare: 0.25});
const OPEN_DETAIL_LIMITS = Object.freeze({...DETAIL_LIMITS, widePerHour: 900, perHour: 1500, perDay: 10000,
  newInstallShare: 0.5});

// ---- The table ---------------------------------------------------------------
//
// publishBrowse             publish the Discover browse shelves (the ranked page is always published)
// runsPerDay                how many of the job's four daily slots do work: 1, 2 or 4
// titles, requests          shows refreshed and TMDB requests, per run
// titleSetting              CATALOG_SYNC_LIMIT may lower `titles` (never raise it)
// rankedAdmissionLimit      catalog size at which popular shows stop being added; 0 adds none
// searchAdmissionLimit      the same for shows found through Search; 0 adds none
// showEvidence              captions backed by each show's own last refresh (job, Search and Show Detail)
// continueVisible           let on-screen shows finish a long refresh within the run
// genreIntake               add shows from TMDB's genre lists
// detailChangeInvalidation  mark cached show pages that TMDB lists as changed
// feedMeasure               log-only change-feed measurement
// verificationCampaign      allow a one-off verification campaign instead of a run

const PROJECTS = Object.freeze({
  [DEV_PROJECT]: Object.freeze({
    profile: "development",
    publishBrowse: true,
    runsPerDay: 4,
    titles: 60,
    requests: 200,
    titleSetting: true,
    rankedAdmissionLimit: 950,
    searchAdmissionLimit: 950,
    showEvidence: SWITCH,
    continueVisible: SWITCH,
    genreIntake: SWITCH,
    detailChangeInvalidation: SWITCH,
    feedMeasure: SWITCH,
    verificationCampaign: SWITCH,
    searchLimits: DEV_SEARCH_LIMITS,
    detailLimits: OPEN_DETAIL_LIMITS,
  }),
  [PRODUCTION_PROJECT]: Object.freeze({
    profile: "production",
    publishBrowse: true,
    runsPerDay: 4,
    titles: 60,
    requests: 200,
    titleSetting: false,
    rankedAdmissionLimit: 950,
    searchAdmissionLimit: 0,
    showEvidence: true,
    continueVisible: true,
    genreIntake: false,
    detailChangeInvalidation: true,
    feedMeasure: false,
    verificationCampaign: false,
    searchLimits: PRODUCTION_SEARCH_LIMITS,
    detailLimits: OPEN_DETAIL_LIMITS,
  }),
});

// Any other project, including an ID that is empty, misspelled or unresolved.
const CLOSED = Object.freeze({
  profile: "closed",
  publishBrowse: false,
  runsPerDay: 1,
  titles: 30,
  requests: 100,
  titleSetting: false,
  rankedAdmissionLimit: 0,
  searchAdmissionLimit: 0,
  showEvidence: false,
  continueVisible: false,
  genreIntake: false,
  detailChangeInvalidation: false,
  feedMeasure: false,
  verificationCampaign: false,
  searchLimits: SEARCH_LIMITS,
  detailLimits: DETAIL_LIMITS,
});

// CATALOG_SYNC_LIMIT's deploy-time default.
const CATALOG_SYNC_LIMIT_DEFAULT = PROJECTS[DEV_PROJECT].titles;

// ---- Checks ------------------------------------------------------------------

function requireKeys(name, value, expected) {
  if (!value || typeof value !== "object") throw new TypeError(name + " must be an object");
  const keys = Object.keys(value);
  if (keys.length !== expected.length || !expected.every(key => Object.hasOwn(value, key))) {
    throw new TypeError(name + " must have exactly: " + expected.join(", "));
  }
}

// Counts are positive whole numbers, shares lie between 0 and 1, and neither
// may be above its ceiling.
function requireLimits(name, limits, {counts, shares, ceiling}) {
  for (const key of counts) {
    if (!Number.isSafeInteger(limits[key]) || limits[key] < 1) {
      throw new TypeError(name + " " + key + " must be a positive integer");
    }
  }
  for (const key of shares) {
    if (typeof limits[key] !== "number" || !(limits[key] >= 0 && limits[key] <= 1)) {
      throw new TypeError(name + " " + key + " must be 0-1");
    }
  }
  for (const key of [...counts, ...shares]) {
    if (limits[key] > ceiling[key]) throw new TypeError(name + " " + key + " is above the ceiling");
  }
}

const frozen = limits => (Object.isFrozen(limits) ? limits : Object.freeze({...limits}));

const SHARES = ["newInstallShare", "unverifiedShare"];
const SEARCH_COUNTS = ["networkPerMinute", "networkPerHour", "widePerHour", "installPerHour", "upstreamPerHour",
  "upstreamPerDay", "tmdbInFlight"];
const DETAIL_COUNTS = ["peerPerMinute", "peerPerHour", "widePerHour", "installPerHour", "perHour", "perDay",
  "perSecond"];

/**
 * Checks a search limits object and returns it frozen. `shards` is 1-50 and
 * every total (hour, day, and each pool's share of them) is at least `shards`,
 * so no shard gets a zero cap. Nothing may be looser than SEARCH_CEILING, and
 * `breakerMs` is 10 minutes to 1 day.
 */
function validateSearchLimits(limits) {
  requireKeys("Search limits", limits, Object.keys(SEARCH_LIMITS));
  requireLimits("Search limit", limits, {counts: SEARCH_COUNTS, shares: SHARES, ceiling: SEARCH_CEILING});
  if (!Number.isSafeInteger(limits.shards) || limits.shards < 1 || limits.shards > MAX_SHARDS) {
    throw new TypeError("Search limit shards must be 1-" + MAX_SHARDS);
  }
  if (!(Number.isFinite(limits.tmdbPerSecond) && limits.tmdbPerSecond > 0)) {
    throw new TypeError("Search limit tmdbPerSecond must be positive");
  }
  if (limits.tmdbPerSecond > SEARCH_CEILING.tmdbPerSecond) {
    throw new TypeError("Search limit tmdbPerSecond is above the ceiling");
  }
  if (!Number.isSafeInteger(limits.breakerMs) || limits.breakerMs < MIN_BREAKER_MS || limits.breakerMs > MAX_BREAKER_MS) {
    throw new TypeError("Search limit breakerMs must be 10 minutes to 1 day");
  }
  for (const total of ["upstreamPerHour", "upstreamPerDay"]) {
    const pools = [limits[total], ...SHARES.filter(share => limits[share] > 0)
      .map(share => Math.floor(limits[total] * limits[share]))];
    if (pools.some(value => value < limits.shards)) throw new TypeError("Search limit " + total + " is below the shard count");
  }
  return frozen(limits);
}

/** Checks a Show Detail limits object against DETAIL_CEILING and returns it frozen. */
function validateDetailLimits(limits) {
  requireKeys("Show Detail limits", limits, Object.keys(DETAIL_LIMITS));
  requireLimits("Show Detail limit", limits, {counts: DETAIL_COUNTS, shares: SHARES, ceiling: DETAIL_CEILING});
  return frozen(limits);
}

const BOOLEANS = ["publishBrowse", "titleSetting"];
const SWITCHES = ["showEvidence", "continueVisible", "genreIntake", "detailChangeInvalidation", "feedMeasure",
  "verificationCampaign"];

/** Checks one column of the table. A missing, extra or out-of-range setting throws. */
function validateProjectSettings(settings) {
  requireKeys("Project settings", settings, Object.keys(CLOSED));
  if (typeof settings.profile !== "string" || !settings.profile) throw new TypeError("Project setting profile must be a name");
  for (const key of BOOLEANS) {
    if (typeof settings[key] !== "boolean") throw new TypeError("Project setting " + key + " must be a boolean");
  }
  for (const key of SWITCHES) {
    if (typeof settings[key] !== "boolean" && settings[key] !== SWITCH) {
      throw new TypeError("Project setting " + key + " must be a boolean or a switch");
    }
  }
  if (settings.verificationCampaign === true) {
    throw new TypeError("Project setting verificationCampaign must be false or a switch");
  }
  if (![1, 2, 4].includes(settings.runsPerDay)) throw new TypeError("Project setting runsPerDay must be 1, 2 or 4");
  for (const [key, min, max] of [["titles", 1, RUN_CEILING.titles], ["requests", 1, RUN_CEILING.requests],
    ["rankedAdmissionLimit", 0, RUN_CEILING.admissions], ["searchAdmissionLimit", 0, RUN_CEILING.admissions]]) {
    if (!Number.isSafeInteger(settings[key]) || settings[key] < min || settings[key] > max) {
      throw new TypeError("Project setting " + key + " must be " + min + "-" + max);
    }
  }
  validateSearchLimits(settings.searchLimits);
  validateDetailLimits(settings.detailLimits);
  return settings;
}

// Every column is checked whenever this file loads, so a mistake in
// production's shows up in the tests and in a development deploy.
for (const settings of [...Object.values(PROJECTS), CLOSED]) validateProjectSettings(settings);

// ---- Lookup ------------------------------------------------------------------

/** One project's settings. Only an exact match gets an open column. */
function projectSettings(projectID) {
  return typeof projectID === "string" && Object.hasOwn(PROJECTS, projectID) ? PROJECTS[projectID] : CLOSED;
}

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

/** The project this code runs in (null when it can't be resolved) and its settings. */
function currentProject(env = process.env) {
  const projectID = projectFromEnv(env);
  return {projectID, settings: projectSettings(projectID)};
}

/**
 * A setting's value: the table's own, or `readParam()` where the table says
 * SWITCH. Elsewhere the deploy setting isn't even read.
 */
function settingValue(setting, readParam) {
  if (setting === undefined) throw new TypeError("Missing project setting");
  return setting === SWITCH ? readParam() : setting;
}

function nearAdmissionLimit(admissions) {
  const {workCount, showCount} = admissions ?? {};
  return Number.isSafeInteger(workCount) && Number.isSafeInteger(showCount) &&
    Math.max(workCount, showCount) >= ADMISSION_WARNING_SIZE;
}

module.exports = {DEV_PROJECT, PRODUCTION_PROJECT, SWITCH, ADMISSION_WARNING_SIZE, CATALOG_SYNC_LIMIT_DEFAULT,
  projectSettings, currentProject, settingValue, validateProjectSettings, nearAdmissionLimit,
  RUN_CEILING, SEARCH_CEILING, DETAIL_CEILING, SEARCH_LIMITS, DEV_SEARCH_LIMITS, DETAIL_LIMITS,
  validateSearchLimits, validateDetailLimits};

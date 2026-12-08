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

function nearAdmissionLimit(admissions) {
  const {workCount, showCount} = admissions ?? {};
  return Number.isSafeInteger(workCount) && Number.isSafeInteger(showCount) &&
    Math.max(workCount, showCount) >= ADMISSION_WARNING_SIZE;
}

module.exports = {DEV_PROJECT, DEV_ADMISSION_THRESHOLD, ADMISSION_WARNING_SIZE, CATALOG_SYNC_LIMIT_DEFAULT,
  catalogAdmissionSettings, catalogRunCaps, nearAdmissionLimit};

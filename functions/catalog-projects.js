"use strict";

// The only hosted project where development-only catalog behavior may run.
const DEV_PROJECT = "bingeable-b8e5e";
const DEV_ADMISSION_THRESHOLD = 950;
const ADMISSION_WARNING_SIZE = 900;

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

function nearAdmissionLimit(admissions) {
  const {workCount, showCount} = admissions ?? {};
  return Number.isSafeInteger(workCount) && Number.isSafeInteger(showCount) &&
    Math.max(workCount, showCount) >= ADMISSION_WARNING_SIZE;
}

module.exports = {DEV_PROJECT, DEV_ADMISSION_THRESHOLD, ADMISSION_WARNING_SIZE,
  catalogAdmissionSettings, nearAdmissionLimit};

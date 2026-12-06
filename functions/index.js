const {initializeApp} = require("firebase-admin/app");
const {getFirestore} = require("firebase-admin/firestore");
const {defineBoolean, defineInt, defineSecret, defineString} = require("firebase-functions/params");
const {onRequest} = require("firebase-functions/v2/https");
const {onSchedule} = require("firebase-functions/v2/scheduler");
const logger = require("firebase-functions/logger");
const {createCatalogSource} = require("./catalog-source");
const {createFirestoreCatalogStore} = require("./catalog-store");
const {runDiscoverVerification} = require("./discover-verification");
const {DEV_PROJECT, catalogAdmissionSettings, nearAdmissionLimit} = require("./catalog-projects");
const {runCatalogJob} = require("./catalog-job");
const {createSearchStore} = require("./search-store");
const {createSearchHandler, createTMDBSearch} = require("./search-catalog");
const {createShowDetailStore} = require("./show-detail-store");
const {createShowDetailHandler, createTMDBDetail} = require("./show-detail");

initializeApp();
const tmdbKey = defineSecret("TMDB_API_KEY");
const language = defineString("TMDB_LANGUAGE", {default: "en-US"});
const verificationCampaign = defineString("DISCOVER_VERIFICATION_CAMPAIGN", {default: ""});
const catalogLimit = defineInt("CATALOG_SYNC_LIMIT", {default: 30});
// Genre discovery intake. Runs only in development, and only when this is true.
const genreIntake = defineBoolean("CATALOG_GENRE_INTAKE", {default: false});
// Show Detail change invalidation from TMDB's changes feed. Development only,
// and only when this is true.
const detailChangeInvalidation = defineBoolean("DETAIL_CHANGE_INVALIDATION", {default: false});

// Only development limits catalog growth. Production admits as before.
const {projectID, admissionThreshold, projectResolved} = catalogAdmissionSettings();
if (!projectResolved) logger.warn("Project ID unresolved; catalog size limit is off");

exports.syncCatalogScheduled = onSchedule({
  schedule: "0 12 * * *",
  timeZone: "Etc/UTC",
  region: "us-central1",
  timeoutSeconds: 540,
  memory: "512MiB",
  maxInstances: 1,
  concurrency: 1,
  secrets: [tmdbKey],
}, async () => {
  const store = createFirestoreCatalogStore(getFirestore());
  const createSource = budget => createCatalogSource({apiKey: tmdbKey.value(), language: language.value(), ...budget});
  if (verificationCampaign.value()) {
    const result = await runDiscoverVerification({projectID,
      campaign: verificationCampaign.value(), store, createSource});
    logger.info("Discover verification campaign", result);
    return;
  }
  const source = createSource();
  const result = await runCatalogJob({
    store, source, now: new Date(),
    titleLimit: Math.min(catalogLimit.value(), 30),
    publishBrowse: projectID === DEV_PROJECT,
    admissionThreshold,
    genreIntake: projectID === DEV_PROJECT && genreIntake.value(),
    detailChangeInvalidation: projectID === DEV_PROJECT && detailChangeInvalidation.value(),
  });
  const report = {...result, tmdbRequests: source.requestCount};
  if (nearAdmissionLimit(result.admissions)) {
    const {workCount, showCount} = result.admissions;
    logger.warn("Catalog is nearing its development size limit", {workCount, showCount, admissionThreshold});
  }
  if (result.errors?.length) logger.warn("Catalog readiness run requires follow-up", report);
  else logger.info("Catalog readiness run completed", report);
});

exports.searchCatalog = onRequest({
  region: "us-central1", invoker: "public", timeoutSeconds: 20,
  memory: "256MiB", maxInstances: 4, concurrency: 8, secrets: [tmdbKey],
}, (req, res) => createSearchHandler({
  store: createSearchStore(getFirestore(), {admissionThreshold}),
  searchTMDB: createTMDBSearch({apiKey: tmdbKey.value()}),
  onAdmissionFailure: () => logger.warn("Search catalog title verification queue unavailable"),
  onAdmissionsRefused: outcome => logger.info("Search catalog admissions refused", outcome),
})(req, res));

// Show detail, regional providers and season episodes for the app, so the app
// holds no TMDB key. Logs carry outcomes only: no show IDs, bodies or peers.
exports.showDetail = onRequest({
  region: "us-central1", invoker: "public", timeoutSeconds: 20,
  memory: "256MiB", maxInstances: 4, concurrency: 8, secrets: [tmdbKey],
}, (req, res) => createShowDetailHandler({
  store: createShowDetailStore(getFirestore()),
  tmdb: createTMDBDetail({apiKey: tmdbKey.value()}),
  log: {
    info: outcome => logger.info("Show detail request", outcome),
    refused: refusal => logger.warn("Show detail miss refused", refusal),
    storeFailure: failure => logger.warn("Show detail store write failed", failure),
  },
})(req, res));

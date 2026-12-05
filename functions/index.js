const {initializeApp} = require("firebase-admin/app");
const {getFirestore} = require("firebase-admin/firestore");
const {defineInt, defineSecret, defineString} = require("firebase-functions/params");
const {onRequest} = require("firebase-functions/v2/https");
const {onSchedule} = require("firebase-functions/v2/scheduler");
const logger = require("firebase-functions/logger");
const {createCatalogSource} = require("./catalog-source");
const {createFirestoreCatalogStore} = require("./catalog-store");
const {runDiscoverVerification, DEV_PROJECT} = require("./discover-verification");
const {runCatalogJob} = require("./catalog-job");
const {createSearchStore} = require("./search-store");
const {createSearchHandler, createTMDBSearch} = require("./search-catalog");

initializeApp();
const tmdbKey = defineSecret("TMDB_API_KEY");
const language = defineString("TMDB_LANGUAGE", {default: "en-US"});
const verificationCampaign = defineString("DISCOVER_VERIFICATION_CAMPAIGN", {default: ""});
const catalogLimit = defineInt("CATALOG_SYNC_LIMIT", {default: 30});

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
  const projectID = process.env.GCLOUD_PROJECT || JSON.parse(process.env.FIREBASE_CONFIG || "{}").projectId;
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
  });
  const report = {...result, tmdbRequests: source.requestCount};
  if (result.errors?.length) logger.warn("Catalog readiness run requires follow-up", report);
  else logger.info("Catalog readiness run completed", report);
});

exports.searchCatalog = onRequest({
  region: "us-central1", invoker: "public", timeoutSeconds: 20,
  memory: "256MiB", maxInstances: 4, concurrency: 8, secrets: [tmdbKey],
}, (req, res) => createSearchHandler({
  store: createSearchStore(getFirestore()),
  searchTMDB: createTMDBSearch({apiKey: tmdbKey.value()}),
  onAdmissionFailure: () => logger.warn("Search catalog title verification queue unavailable"),
})(req, res));

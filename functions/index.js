const {initializeApp} = require("firebase-admin/app");
const {getFirestore} = require("firebase-admin/firestore");
const {defineInt, defineSecret, defineString} = require("firebase-functions/params");
const {onRequest} = require("firebase-functions/v2/https");
const {onSchedule} = require("firebase-functions/v2/scheduler");
const logger = require("firebase-functions/logger");
const {createCatalogSource} = require("./catalog-source");
const {createFirestoreCatalogStore} = require("./catalog-store");
const {runCatalogJob} = require("./catalog-job");
const {createSearchStore} = require("./search-store");
const {createSearchHandler, createTMDBSearch} = require("./search-catalog");

initializeApp();
const tmdbKey = defineSecret("TMDB_API_KEY");
const language = defineString("TMDB_LANGUAGE", {default: "en-US"});
const catalogLimit = defineInt("CATALOG_SYNC_LIMIT", {default: 30});

exports.syncCatalogScheduled = onSchedule({
  schedule: "every 6 hours",
  timeZone: "Etc/UTC",
  region: "us-central1",
  timeoutSeconds: 540,
  memory: "512MiB",
  maxInstances: 1,
  concurrency: 1,
  secrets: [tmdbKey],
}, async () => {
  const source = createCatalogSource({apiKey: tmdbKey.value(), language: language.value()});
  const result = await runCatalogJob({
    store: createFirestoreCatalogStore(getFirestore()), source, now: new Date(),
    titleLimit: Math.min(catalogLimit.value(), 30),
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

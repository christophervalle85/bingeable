const {initializeApp} = require("firebase-admin/app");
const {getFirestore} = require("firebase-admin/firestore");
const {defineBoolean, defineInt, defineSecret, defineString} = require("firebase-functions/params");
const {onDocumentCreated} = require("firebase-functions/v2/firestore");
const {onRequest} = require("firebase-functions/v2/https");
const {onMessagePublished} = require("firebase-functions/v2/pubsub");
const {onSchedule} = require("firebase-functions/v2/scheduler");
const logger = require("firebase-functions/logger");
const {MAX_BODY_BYTES: ACCOUNT_BODY_BYTES} = require("./account-request");
const {createAccountWriter} = require("./account-writer");
const {createBudgetShutoff} = require("./budget-shutoff");
const {createConfirmationMailer} = require("./confirmation-mail");
const {createCallerVerifier, defaultKeyHealth, defaultVerifiers, resolveCallerCheckMode} = require("./caller-identity");
const {createKillSwitch, readKillSwitchDoc, tripKillSwitch} = require("./kill-switch");
const {createEarlyChecks} = require("./early-request-checks");
const {createMemoryCache} = require("./memory-cache");
const {createRequestGuard} = require("./request-guard");
const {createCatalogSource} = require("./catalog-source");
const {createFirestoreCatalogStore} = require("./catalog-store");
const {runDiscoverVerification} = require("./discover-verification");
const {PRODUCTION_PROJECT, CATALOG_SYNC_LIMIT_DEFAULT, currentProject, settingValue, nearAdmissionLimit} =
  require("./catalog-projects");
const {runCatalogJob, scheduledRunAllowed} = require("./catalog-job");
const {runHealth, thrownRunHealth} = require("./run-health");
const {createSearchStore} = require("./search-store");
const {createSearchHandler, createSearchReporter, createTMDBSearch, MAX_BODY_BYTES: SEARCH_BODY_BYTES} =
  require("./search-catalog");
const {createTMDBLimiter} = require("./tmdb-limiter");
const {createShowDetailStore, tripTMDBBreaker} = require("./show-detail-store");
const {createShowDetailHandler, createTMDBDetail, limits: {MAX_BODY_BYTES: DETAIL_BODY_BYTES}} = require("./show-detail");
const {createAccountDeletion} = require("./account-deletion");
const {createEmailConfirmation} = require("./email-confirmation");
const {createEndEmailChanges} = require("./end-email-changes");
const {createDomainCheck} = require("./mail-domain");
const {createPasswordReset} = require("./password-reset");
const {createResetMailer} = require("./reset-mail");
const {createResendTransport} = require("./resend-transport");
const {runSeasonAlertChecks} = require("./season-alerts-check");
const {createDeviceStore} = require("./season-alerts-devices");
const {createSeasonAlertsEndpoint, MAX_BODY_BYTES: ALERTS_BODY_BYTES} = require("./season-alerts-endpoint");
const {createAlertSender} = require("./season-alerts-push");
const {runSeasonAlerts} = require("./season-alerts-run");
const {createSeasonAlertsStore, switchOffSeasonAlerts} = require("./season-alerts-store");

initializeApp();
// Every public function's handler goes through this, with the largest body it
// accepts. The other functions don't, and nothing changes for them.
const early = createEarlyChecks({target: process.env.FUNCTION_TARGET, deployed: Boolean(process.env.K_SERVICE), log: logger});
const tmdbKey = defineSecret("TMDB_API_KEY");
const language = defineString("TMDB_LANGUAGE", {default: "en-US"});
// The settings from here to CATALOG_CONTINUE_VISIBLE act only in a project whose
// column in catalog-projects.js lets them, which is development. Production's
// values are in that table and these are never read there.
const verificationCampaign = defineString("DISCOVER_VERIFICATION_CAMPAIGN", {default: ""});
// Can only lower the project's shows per run, never raise it.
const catalogLimit = defineInt("CATALOG_SYNC_LIMIT", {default: CATALOG_SYNC_LIMIT_DEFAULT});
// Genre discovery intake.
const genreIntake = defineBoolean("CATALOG_GENRE_INTAKE", {default: false});
// Show Detail change invalidation from TMDB's changes feed.
const detailChangeInvalidation = defineBoolean("DETAIL_CHANGE_INVALIDATION", {default: false});
// Log-only change-feed measurement (shadow settle passes, maxObserved, re-hide
// counts).
const feedMeasure = defineBoolean("CATALOG_FEED_MEASURE", {default: false});
// Captions fenced by each show's own last refresh, with the change list as a
// hint only. Read by the catalog job, Search and Show Detail.
const showEvidence = defineBoolean("CATALOG_SHOW_EVIDENCE", {default: false});
const continueVisible = defineBoolean("CATALOG_CONTINUE_VISIBLE", {default: false});

// Catalog request protection.
// The iOS app's Firebase app ID; App Check tokens for any other app are
// refused. No default: an unset value fails every App Check check (closed).
const appCheckAppId = defineString("APP_CHECK_APP_ID");
// The Cloud Billing budget whose notifications may trip the kill switch.
const budgetId = defineString("BUDGET_ID");
const billingAccountId = defineString("BILLING_ACCOUNT_ID");
// Cost in the budget's currency for the current month at which both catalog
// functions are switched off.
const budgetThreshold = defineInt("BUDGET_THRESHOLD_USD", {default: 25});
// Caller checks: CALLER_CHECK_MODE (enforce | monitor | off) is a plain
// environment variable read by caller-identity.js; unset means enforce.

// This project's column of the settings table. A project that isn't listed gets
// the closed one: it adds no shows and publishes no browse shelves, only the
// ranked page.
const {projectID, settings} = currentProject();
if (settings.profile === "closed") {
  logger.warn("Project has no catalog settings; using the closed ones", {projectResolved: projectID !== null});
}
const {searchLimits, detailLimits} = settings;
logger.info("Search limits", {profile: settings.profile, shards: searchLimits.shards});
// The job, Search and Show Detail must agree on this one: they share one
// caption fence.
const useShowEvidence = () => settingValue(settings.showEvidence, () => showEvidence.value());

// TMDB told the job to slow down. Search and Show Detail use the same key, so
// open the pause they already obey. Best effort: the run carries on without it.
async function pauseTMDBMisses() {
  try {
    await tripTMDBBreaker(getFirestore(), {now: Date.now()});
    logger.warn("Catalog job opened the shared TMDB pause");
  } catch (error) {
    logger.error("Catalog job could not open the shared TMDB pause", {code: error?.code ?? "none"});
  }
}

// Every 6 hours. The settings table says which of the four slots do any work.
exports.syncCatalogScheduled = onSchedule({
  schedule: "0 */6 * * *",
  timeZone: "Etc/UTC",
  region: "us-central1",
  timeoutSeconds: 540,
  memory: "512MiB",
  maxInstances: 1,
  concurrency: 1,
  secrets: [tmdbKey],
}, async (event) => {
  const startedAt = performance.now();
  // Before any Firestore or TMDB access.
  const slot = scheduledRunAllowed({runsPerDay: settings.runsPerDay, scheduleTime: event?.scheduleTime, now: new Date()});
  if (!slot.run) {
    logger.info("Catalog run skipped outside this project's slots", {slotHour: slot.slotHour});
    return;
  }
  const store = createFirestoreCatalogStore(getFirestore());
  const createSource = budget => createCatalogSource({apiKey: tmdbKey.value(), language: language.value(),
    onThrottled: pauseTMDBMisses, ...budget});
  const campaign = settingValue(settings.verificationCampaign, () => verificationCampaign.value());
  if (campaign) {
    const result = await runDiscoverVerification({projectID, campaign, store, createSource});
    logger.info("Discover verification campaign", result);
    return;
  }
  const titleLimit = settings.titleSetting ? Math.min(catalogLimit.value(), settings.titles) : settings.titles;
  const requestLimit = settings.requests;
  const source = createSource({requestLimit});
  const useEvidence = useShowEvidence();
  const admissionThreshold = settings.rankedAdmissionLimit;
  let result;
  try {
    result = await runCatalogJob({
      store, source, now: new Date(),
      titleLimit,
      publishBrowse: settings.publishBrowse,
      admissionThreshold,
      genreIntake: settingValue(settings.genreIntake, () => genreIntake.value()),
      detailChangeInvalidation: settingValue(settings.detailChangeInvalidation, () => detailChangeInvalidation.value()),
      feedMeasure: settingValue(settings.feedMeasure, () => feedMeasure.value()),
      showEvidence: useEvidence,
      continueVisible: useEvidence && settingValue(settings.continueVisible, () => continueVisible.value()),
    });
  } catch (error) {
    // Only a code, never the error's message. The rethrow keeps the
    // platform's own failure handling.
    logger.error("Catalog readiness run failed", {health: thrownRunHealth(error), tmdbRequests: source.requestCount,
      titleLimit, requestLimit, durationMs: Math.round(performance.now() - startedAt), tmdbThrottled: source.throttled});
    throw error;
  }
  // The caps used, the handler's elapsed time and whether TMDB throttled the
  // run. Added here rather than to the job's stats.
  const health = runHealth(result);
  const report = {...result, tmdbRequests: source.requestCount, titleLimit, requestLimit,
    durationMs: Math.round(performance.now() - startedAt), tmdbThrottled: source.throttled, health};
  if (nearAdmissionLimit(result.admissions)) {
    const {workCount, showCount, refused} = result.admissions;
    logger.warn("Catalog is nearing its size limit", {workCount, showCount, refused, admissionThreshold});
  }
  // Severity comes from runHealth alone. A report without an errors list is
  // degraded (no_report); failed here only means the job returned no object.
  if (health.status === "ok") logger.info("Catalog readiness run completed", report);
  else if (health.status === "degraded") logger.warn("Catalog readiness run requires follow-up", report);
  else logger.error("Catalog readiness run failed", report);
});

// ---- Per-instance catalog protection -----------------------------------------
// Built on the first request, once per instance: params and secrets are only
// readable at runtime. Each function runs on its own instances, so each gets
// its own kill switch, verifier, guard and answer cache.

// Guard refusal reasons from request-guard.js, logged as aggregated counts.
const REJECTION_REASONS = ["killSwitch", "network", "wide", "unauthorized", "verifyFailed", "install", "appCheck",
  "instance", "recommendations"];
const REPORT_INTERVAL_MS = 60_000;

let protection;
function catalogProtection() {
  if (protection) return protection;
  const db = getFirestore();
  // Verifier failures by stage and Firebase error code (never token values).
  const verifierErrors = new Map();
  const killSwitch = createKillSwitch({
    readDoc: () => readKillSwitchDoc(db),
    log: {readFailed: failure => logger.warn("Catalog kill switch read failed", failure)},
  });
  const mode = resolveCallerCheckMode(process.env.CALLER_CHECK_MODE, process.env);
  const verifyCaller = createCallerVerifier({
    mode: process.env.CALLER_CHECK_MODE,
    appId: appCheckAppId.value(),
    ...defaultVerifiers(),
    // Tells a public-key fetch outage (503) from a bad token (401).
    keyHealth: defaultKeyHealth(),
    onVerifierError: ({stage, code}) => {
      const key = stage + " " + code;
      verifierErrors.set(key, (verifierErrors.get(key) ?? 0) + 1);
    },
  });
  logger.info("Catalog caller check mode", {mode});
  protection = {db, killSwitch, verifyCaller, verifierErrors, lastVerifierReport: Date.now()};
  return protection;
}

// At most once a minute per instance, and only when a request arrives: one
// line per reason with the count since the last report. Never per request,
// never tokens, addresses or uids.
function createRejectionReporter(name, guard) {
  let last = guard.stats().counts;
  let lastAt = Date.now();
  return function report() {
    const at = Date.now();
    if (at - lastAt < REPORT_INTERVAL_MS && at >= lastAt) return;
    lastAt = at;
    const counts = guard.stats().counts;
    for (const reason of REJECTION_REASONS) {
      const count = (counts[reason] ?? 0) - (last[reason] ?? 0);
      if (count > 0) logger.warn("Catalog caller rejected", {function: name, reason, count});
    }
    // Served without a verified uid (monitor mode): the rollout signal.
    const unverified = (counts.unverified ?? 0) - (last.unverified ?? 0);
    if (unverified > 0) logger.info("Catalog caller unverified", {function: name, count: unverified});
    last = counts;
    const shared = catalogProtection();
    if (at - shared.lastVerifierReport >= REPORT_INTERVAL_MS || at < shared.lastVerifierReport) {
      shared.lastVerifierReport = at;
      for (const [key, count] of shared.verifierErrors) {
        const [stage, code] = key.split(" ");
        logger.warn("Catalog token verification failed", {function: name, stage, code, count});
      }
      shared.verifierErrors.clear();
    }
  };
}

// A function's handler with its guard, cache and reporter, built on first use.
function protectedCatalogFunction(name, build) {
  let instance;
  return async (req, res) => {
    if (!instance) {
      const {killSwitch, verifyCaller} = catalogProtection();
      const guard = createRequestGuard({name, killSwitch, verifyCaller});
      instance = {handler: build({guard, cache: createMemoryCache()}), report: createRejectionReporter(name, guard)};
    }
    try {
      await instance.handler(req, res);
    } finally {
      instance.report();
    }
  };
}

// maxInstances 2 x concurrency 8 is the cost ceiling (spec Layer 5): when all
// 16 slots are busy, Cloud Run answers 429 itself.
exports.searchCatalog = onRequest({
  region: "us-central1", invoker: "public", timeoutSeconds: 20,
  memory: "256MiB", maxInstances: 2, concurrency: 8, secrets: [tmdbKey],
}, early("searchCatalog", SEARCH_BODY_BYTES, protectedCatalogFunction("searchCatalog", ({guard, cache}) => {
  // Counts only, logged at most once a minute per instance (spec 4.3.5).
  const reporter = createSearchReporter({log: logger});
  const handler = createSearchHandler({
    guard, cache,
    store: createSearchStore(getFirestore(), {admissionThreshold: settings.searchAdmissionLimit, limits: searchLimits,
      showEvidence: useShowEvidence(),
      onRetry: reporter.retried, onFailure: reporter.failed}),
    searchTMDB: createTMDBSearch({apiKey: tmdbKey.value()}),
    // Built once per instance, so the TMDB rate holds per instance.
    tmdbLimiter: createTMDBLimiter({perSecond: searchLimits.tmdbPerSecond, inFlight: searchLimits.tmdbInFlight}),
    onLimited: reporter.refused,
    onBreakerOpened: reporter.breakerOpened,
    onCallerNetwork: reporter.networkSource,
    onAdmissionFailure: () => logger.warn("Search catalog title verification queue unavailable"),
    onAdmissionsRefused: outcome => logger.info("Search catalog admissions refused", outcome),
  });
  return async (req, res) => {
    try {
      await handler(req, res);
    } finally {
      reporter.flush();
    }
  };
})));

// Show detail, regional providers, season episodes and recommendations for the
// app, so the app holds no TMDB key. Logs carry outcomes only: no bodies or
// peers, and no show IDs except on the line for a detail fetched again without
// its cast.
exports.showDetail = onRequest({
  region: "us-central1", invoker: "public", timeoutSeconds: 20,
  memory: "256MiB", maxInstances: 2, concurrency: 8, secrets: [tmdbKey],
}, early("showDetail", DETAIL_BODY_BYTES, protectedCatalogFunction("showDetail", ({guard, cache}) => createShowDetailHandler({
  guard, cache,
  store: createShowDetailStore(getFirestore(), {limits: detailLimits, showEvidence: useShowEvidence()}),
  tmdb: createTMDBDetail({apiKey: tmdbKey.value()}),
  log: {
    info: outcome => logger.info("Show detail request", outcome),
    refused: refusal => logger.warn("Show detail miss refused", refusal),
    storeFailure: failure => logger.warn("Show detail store call failed", failure),
    creditsFallback: show => logger.warn("Show detail too large with credits, fetching without cast", show),
  },
}))));

// ---- Automatic shutoff from the Cloud Billing budget (spec Layer 5) ----------
// Only the billing service account publishes to this topic. The handler only
// ever switches both catalog functions and season alerts off; an operator turns
// them on again.

// Bounded copy of a notification's costIntervalStart for logs; it is not
// sensitive, and operators copy it into clearedForInterval.
function intervalOf(message) {
  try {
    const value = message?.json?.costIntervalStart;
    return typeof value === "string" && value.length <= 64 ? value : null;
  } catch {
    return null;
  }
}

let budgetHandler;
let budgetConfigError = null;
let otherCurrencyReported = false;
// The handler, or null when the params are unusable. A misconfiguration is
// logged once per instance and every message is then acknowledged: retrying
// can't fix configuration, and endless retries would only add noise.
function budgetNotificationHandler() {
  if (budgetHandler || budgetConfigError) return budgetHandler ?? null;
  const thresholdAmount = budgetThreshold.value();
  try {
    budgetHandler = createBudgetShutoff({
      budgetId: budgetId.value(),
      billingAccountId: billingAccountId.value(),
      thresholdAmount,
      setKillSwitch: async (_on, {costAmount, costIntervalStart}) => {
        const outcome = await tripKillSwitch(getFirestore(), {costAmount, costIntervalStart}, {thresholdAmount});
        if (outcome.action === "tripped") {
          logger.error("Catalog kill switch tripped by budget", {reason: outcome.reason, costAmount, costIntervalStart});
        } else {
          logger.info("Catalog kill switch left as is", {reason: outcome.reason, costAmount, costIntervalStart});
        }
        // Also after an earlier attempt that got no further than the line above.
        if (outcome.reason !== "cleared_for_interval" && await switchOffSeasonAlerts(getFirestore())) {
          logger.error("Season alerts switched off by budget", {costAmount, costIntervalStart});
        }
      },
    });
  } catch (error) {
    // The factory's messages name the missing setting, never its value.
    budgetConfigError = error instanceof TypeError ? error.message : "invalid configuration";
    logger.error("Catalog budget shutoff misconfigured; notifications are acknowledged and ignored",
      {problem: budgetConfigError});
  }
  return budgetHandler ?? null;
}

exports.catalogBudgetShutoff = onMessagePublished({
  topic: "catalog-budget-alerts", region: "us-central1", retry: true,
  memory: "256MiB", timeoutSeconds: 60, maxInstances: 1, concurrency: 1,
}, async event => {
  const message = event.data.message;
  const handle = budgetNotificationHandler();
  if (!handle) return;
  const result = await handle(message);
  if (result.action !== "kill_switch_set") {
    const fields = {reason: result.reason, costAmount: result.costAmount, costIntervalStart: intervalOf(message)};
    // A budget in another currency means the shutoff cannot work at all, so
    // the first one an instance sees is an error, like a misconfiguration.
    // Later ones stay info so one bad budget does not flood error reporting.
    if (result.reason === "other_currency" && !otherCurrencyReported) {
      otherCurrencyReported = true;
      logger.error("Catalog budget notification ignored", fields);
    } else {
      logger.info("Catalog budget notification ignored", fields);
    }
  }
});

// ---- Accounts ----------------------------------------------------------------
const adminAuth = () => require("firebase-admin/auth").getAuth();
// Sets passwords and addresses with the server's own credential.
const accountWriter = () => createAccountWriter({projectID, credential: () => require("firebase-admin/app").applicationDefault(),
  emulatorHost: process.env.FIREBASE_AUTH_EMULATOR_HOST});
// Tokens are not accepted when an Auth emulator host is set, except inside the
// Functions emulator.
const acceptTokens = () => !process.env.FIREBASE_AUTH_EMULATOR_HOST || process.env.FUNCTIONS_EMULATOR === "true";

// Deletes the caller's account and everything stored for it. It has its own
// token check and limits, so it works whatever the catalog's caller checks and
// kill switch say, and needs no settings.
let deletionInstance;
exports.deleteAccount = onRequest({
  region: "us-central1", invoker: "public", timeoutSeconds: 120,
  memory: "256MiB", maxInstances: 1, concurrency: 8,
}, early("deleteAccount", ACCOUNT_BODY_BYTES, (req, res) => {
  deletionInstance ??= createAccountDeletion({db: getFirestore(), auth: adminAuth, acceptTokens: acceptTokens(),
    keyHealth: defaultKeyHealth().auth, log: logger});
  return deletionInstance(req, res);
}));

// ---- Password reset by emailed code -----------------------------------------
// Separate from the catalog guard and its kill switch: `config/passwordReset`
// must hold `enabled: true`, or the endpoints answer 503.
//
// These settings are plain environment variables and the secrets are bound by
// name, not declared with define*. The CLI resolves every declared parameter
// and secret on every deploy, so declaring them would stop the other functions
// from deploying until they are set.
//   PASSWORD_RESET_FROM         the From address
//   PASSWORD_RESET_RECIPIENTS   who may be sent email: a comma-separated list,
//                               or * outside development
//   PASSWORD_RESET_DAILY_SENDS  emails a day: 30 by default, and never more
//                               than 5 in development
const RESET_HASH_KEY = "PASSWORD_RESET_HASH_KEY";
// Resend's key. Only two of the functions send email, but all four have it:
// without a key the endpoints answer 503.
const RESEND_KEY = "RESEND_API_KEY";
const RESET_SECRETS = [RESET_HASH_KEY, RESEND_KEY];

let resetInstance;
function passwordReset() {
  const misconfigured = setting => () => logger.error("Password reset is misconfigured: check " + setting);
  resetInstance ??= createPasswordReset({
    db: getFirestore(),
    auth: adminAuth,
    updateAccount: accountWriter(),
    hashKey: process.env[RESET_HASH_KEY],
    mailer: createResetMailer({
      from: process.env.PASSWORD_RESET_FROM,
      transport: createResendTransport({apiKey: process.env[RESEND_KEY], onInvalidKey: misconfigured(RESEND_KEY)}),
      onInvalidFrom: misconfigured("PASSWORD_RESET_FROM"),
    }),
    recipients: process.env.PASSWORD_RESET_RECIPIENTS,
    dailySends: process.env.PASSWORD_RESET_DAILY_SENDS,
    development: projectID !== PRODUCTION_PROJECT,
    acceptTokens: acceptTokens(),
    keyHealth: defaultKeyHealth().auth,
    log: logger,
  });
  return resetInstance;
}

const RESET_ENDPOINT = {
  region: "us-central1", invoker: "public", timeoutSeconds: 20,
  memory: "256MiB", maxInstances: 2, concurrency: 8, secrets: RESET_SECRETS,
};

exports.requestPasswordReset = onRequest(RESET_ENDPOINT, early("requestPasswordReset", ACCOUNT_BODY_BYTES,
  (req, res) => passwordReset().requestPasswordReset(req, res)));
exports.verifyPasswordResetCode = onRequest(RESET_ENDPOINT, early("verifyPasswordResetCode", ACCOUNT_BODY_BYTES,
  (req, res) => passwordReset().verifyPasswordResetCode(req, res)));
// Longer than COMPLETE_DEADLINES in password-reset.js and its email. The app
// has to wait longer than this for its answer.
exports.completePasswordReset = onRequest({...RESET_ENDPOINT, timeoutSeconds: 45}, early("completePasswordReset",
  ACCOUNT_BODY_BYTES, (req, res) => passwordReset().completePasswordReset(req, res)));

// Looks the account up, stores the code's hash and sends the email. A job may
// be delivered more than once; it is deleted before its email is sent. A job can
// also be the follow-up of a finished reset. That one is deleted once it's done,
// or kept for about two days when someone has to look at the account.
exports.sendPasswordResetCode = onDocumentCreated({
  document: "passwordResetJobs/{jobId}", region: "us-central1", retry: true,
  memory: "256MiB", timeoutSeconds: 60, maxInstances: 2, concurrency: 1, secrets: RESET_SECRETS,
}, event => passwordReset().sendPasswordResetCode(event.params.jobId));

// ---- Confirming and changing an account's email ------------------------------
// Has its own switch, `config/emailConfirmation`, and its own settings, which
// are set up like those of the password reset above:
//   EMAIL_CONFIRMATION_FROM             the From address
//   EMAIL_CONFIRMATION_RECIPIENTS       who may be sent email: a comma-separated
//                                       list, or * outside development
//   EMAIL_CONFIRMATION_DAILY_SENDS      emails a day: 35 by default, and never
//                                       more than 5 in development
//   EMAIL_CONFIRMATION_SUPPORT_ADDRESS  where to write if a change wasn't yours;
//                                       left out of the email when it isn't set
const CONFIRMATION_HASH_KEY = "EMAIL_CONFIRMATION_HASH_KEY";

let confirmationInstance;
function emailConfirmation() {
  const misconfigured = setting => () => logger.error("Email confirmation is misconfigured: check " + setting);
  confirmationInstance ??= createEmailConfirmation({
    db: getFirestore(),
    auth: adminAuth,
    updateAccount: accountWriter(),
    isGenuineApp: appCheckTest(),
    checkDomain: createDomainCheck(),
    hashKey: process.env[CONFIRMATION_HASH_KEY],
    mailer: createConfirmationMailer({
      from: process.env.EMAIL_CONFIRMATION_FROM,
      supportAddress: process.env.EMAIL_CONFIRMATION_SUPPORT_ADDRESS,
      needsSupport: projectID === PRODUCTION_PROJECT,
      transport: createResendTransport({apiKey: process.env[RESEND_KEY], onInvalidKey: misconfigured(RESEND_KEY)}),
      onInvalidFrom: misconfigured("EMAIL_CONFIRMATION_FROM"),
      onInvalidSupport: misconfigured("EMAIL_CONFIRMATION_SUPPORT_ADDRESS"),
    }),
    recipients: process.env.EMAIL_CONFIRMATION_RECIPIENTS,
    dailySends: process.env.EMAIL_CONFIRMATION_DAILY_SENDS,
    development: projectID !== PRODUCTION_PROJECT,
    acceptTokens: acceptTokens(),
    keyHealth: defaultKeyHealth().auth,
    log: logger,
  });
  return confirmationInstance;
}

// Both times are longer than the deadlines in email-confirmation.js. The app has
// to wait longer than these for its answer.
const CONFIRMATION_ENDPOINT = {
  region: "us-central1", invoker: "public", timeoutSeconds: 45,
  memory: "256MiB", maxInstances: 2, concurrency: 8, secrets: [CONFIRMATION_HASH_KEY, RESEND_KEY],
};

exports.sendEmailConfirmation = onRequest(CONFIRMATION_ENDPOINT, early("sendEmailConfirmation", ACCOUNT_BODY_BYTES,
  (req, res) => emailConfirmation().sendEmailConfirmation(req, res)));
exports.confirmEmail = onRequest({...CONFIRMATION_ENDPOINT, timeoutSeconds: 60}, early("confirmEmail", ACCOUNT_BODY_BYTES,
  (req, res) => emailConfirmation().confirmEmail(req, res)));

// Works whatever the switch and the settings say, and holds no secret.
let endChangesInstance;
exports.endEmailChanges = onRequest({
  region: "us-central1", invoker: "public", timeoutSeconds: 20,
  memory: "256MiB", maxInstances: 1, concurrency: 8,
}, early("endEmailChanges", ACCOUNT_BODY_BYTES, (req, res) => {
  endChangesInstance ??= createEndEmailChanges({auth: adminAuth, acceptTokens: acceptTokens(), isGenuineApp: appCheckTest(),
    keyHealth: defaultKeyHealth().auth, log: logger});
  return endChangesInstance(req, res);
}));

// ---- Season alerts -----------------------------------------------------------
// Off until `config/seasonAlerts` holds `enabled: true`. Turning a phone's
// alerts off works whatever that says.
const seasonAlertStores = () => ({shows: createSeasonAlertsStore(getFirestore()),
  devices: createDeviceStore(getFirestore(), {onLimitReached: limit => logger.warn("Season alerts limit reached", {limit})})});

// Whether App Check accepts the caller. The endpoint checks the ID token itself.
function appCheckTest() {
  const mode = resolveCallerCheckMode(process.env.CALLER_CHECK_MODE, process.env);
  if (mode === "off" || (mode === "monitor" && settings.profile === "development")) return async () => true;
  const verifyCaller = createCallerVerifier({mode: "enforce", appId: appCheckAppId.value(),
    verifyAppCheck: defaultVerifiers().verifyAppCheck, verifyIdToken: async () => ({uid: "unused"}),
    keyHealth: defaultKeyHealth()});
  return async req => (await verifyCaller(req)).appCheckKey !== null;
}

let seasonAlertsInstance;
exports.seasonAlerts = onRequest({
  region: "us-central1", invoker: "public", timeoutSeconds: 20,
  memory: "256MiB", maxInstances: 2, concurrency: 8,
}, early("seasonAlerts", ALERTS_BODY_BYTES, (req, res) => {
  seasonAlertsInstance ??= createSeasonAlertsEndpoint({...seasonAlertStores(), auth: adminAuth, acceptTokens: acceptTokens(),
    keyHealth: defaultKeyHealth().auth, isGenuineApp: appCheckTest(), log: logger});
  return seasonAlertsInstance(req, res);
}));

// Sends the alerts that are due, then checks the followed shows with TMDB. Three
// minutes past, because the catalog job starts on the hour.
exports.runSeasonAlerts = onSchedule({
  schedule: "3 * * * *",
  timeZone: "Etc/UTC",
  region: "us-central1",
  // The longest Cloud Scheduler waits for a function. The next run starts later.
  timeoutSeconds: 1800,
  memory: "512MiB",
  maxInstances: 1,
  concurrency: 1,
  secrets: [tmdbKey],
}, async () => {
  const {shows, devices} = seasonAlertStores();
  await runSeasonAlerts({
    shows, devices, log: logger, auth: adminAuth,
    sender: createAlertSender({messaging: () => require("firebase-admin/messaging").getMessaging()}),
    checkShows: deadline => runSeasonAlertChecks({store: shows, deadline, log: logger,
      createSource: ({requestLimit}) => createCatalogSource({apiKey: tmdbKey.value(), language: language.value(), requestLimit}),
      limiter: createTMDBLimiter({perSecond: searchLimits.tmdbPerSecond, inFlight: 1})}),
  });
});

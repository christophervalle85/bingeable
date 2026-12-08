"use strict";

const {isDeepStrictEqual} = require("node:util");
const {refreshTitle} = require("./catalog-job");
const {CONTROL, workPath} = require("./catalog-store");
const {DEV_PROJECT} = require("./catalog-projects");

const CAMPAIGN = "discover-20261204-18-v1";
const PATH = "catalogJobs/" + CAMPAIGN;
const LIMIT = 100;
// Frozen from the development Discover page before rollout. Re-ranking during
// a retry must never add another title to this allowance.
const IDS = Object.freeze([171802, 294607, 288672, 259909, 84773, 326247, 254630, 247718, 45790,
  153312, 244447, 130853, 37854, 292741, 293607, 218347, 224377, 81723]);
const terminal = outcome => ["checked", "failed"].includes(outcome?.status);
// Coded refresh errors. A response that is too large, too slow or never
// arrived is an upstream failure; one for another show or an unreadable one is
// invalid data. SEASON_BATCH_INVALID is a local bug and is left unknown, so the
// campaign aborts.
const INVALID_CODES = new Set(["INCOMPLETE_INVENTORY", "SEASON_BATCH_MISMATCH", "SEASON_BATCH_MALFORMED",
  "TMDB_RESPONSE_MALFORMED"]);
const TRANSPORT_CODES = new Set(["SEASON_BATCH_TOO_LARGE", "SEASON_BATCH_TIMEOUT", "TMDB_RESPONSE_TOO_LARGE",
  "TMDB_TIMEOUT", "TMDB_TRANSPORT"]);

// Never mistake a Firestore/lease failure for an invalid TMDB title: anything
// that is neither invalid nor transport is unknown, and the caller aborts.
function classifyRefreshError(error) {
  const invalid = INVALID_CODES.has(error?.code) ||
    /^Invalid |^Missing .*evidence|^Malformed /.test(error?.message ?? "");
  const transport = !invalid && (TRANSPORT_CODES.has(error?.code) || Number.isInteger(error?.status) ||
    ["TimeoutError", "TypeError", "AbortError"].includes(error?.name));
  return {invalid, transport};
}

function validate(ledger) {
  if (ledger.campaign !== CAMPAIGN || ledger.limit !== LIMIT || !isDeepStrictEqual(ledger.ids, IDS) ||
      !["running", "complete", "capped"].includes(ledger.status) ||
      !Number.isInteger(ledger.requestsUsed) || ledger.requestsUsed < 0 || ledger.requestsUsed > LIMIT ||
      !Number.isInteger(ledger.completedRequests) || ledger.completedRequests < 0 ||
      ledger.completedRequests > ledger.requestsUsed || !ledger.outcomes ||
      Object.keys(ledger.outcomes).some(id => !IDS.includes(Number(id)))) throw new Error("Invalid campaign ledger");
}

function verdict(show) {
  const facts = show.readinessV2;
  return {status: "checked", name: show.name, lifecycle: facts.lifecycle, fullSeries: facts.fullSeries,
    fullSeasons: facts.fullSeasons, fullSeasonCount: facts.fullSeasonCount, label: facts.label,
    observedAt: facts.sourceObservedAt};
}

async function runDiscoverVerification({projectID, campaign, store, createSource, now = new Date()}) {
  if (projectID !== DEV_PROJECT || campaign !== CAMPAIGN) throw new Error("Unknown development verification campaign");
  const time = new Date(now).toISOString();
  const existing = await store.readCampaign(PATH);
  if (existing) {
    validate(existing);
    if (existing.status !== "running") return {status: existing.status, requestsUsed: existing.requestsUsed, skipped: true};
  }
  const lease = await store.acquire(time);
  if (!lease) return {status: "busy", skipped: true};
  const {token} = lease;
  const deadline = performance.now() + 470000;
  // The same contract as the catalog job: room for `reserveMs` before the deadline.
  const hasTime = (reserveMs = 0) => performance.now() < deadline - reserveMs;
  try {
    let ledger = await store.readCampaign(PATH);
    if (!ledger) {
      ledger = {campaign: CAMPAIGN, status: "running", ids: IDS, limit: LIMIT, startedAt: time,
        requestsUsed: 0, completedRequests: 0,
        outcomes: Object.fromEntries(IDS.map(id => [id, {status: "pending", reason: "not_started"}]))};
      await store.apply(token, [[PATH, ledger]]);
    }
    validate(ledger);
    if (ledger.status !== "running") return {status: ledger.status, skipped: true};
    const outcomes = {...ledger.outcomes};
    const source = createSource({requestLimit: LIMIT - ledger.requestsUsed,
      beforeRequest: () => store.countCampaignRequest(token, PATH, false, LIMIT),
      afterRequest: () => store.countCampaignRequest(token, PATH, true, LIMIT)});
    const ctx = {...lease, store, source, now: time, stats: {deferred: 0, published: 0}, hasTime};
    for (const id of IDS) {
      if (terminal(outcomes[id])) continue;
      if (source.remainingRequests <= 0 || !hasTime()) break;
      let work = await store.readWork(id) || {};
      let show = await store.readShow(id);
      const wasPublished = () => show?.readinessV2?.sourceObservedAt >= ledger.startedAt &&
        work.active?.proofVersion === 2 && work.active.observedAt === show.readinessV2.sourceObservedAt &&
        Object.values(work.active.parts || {}).every(part => part.observedAt >= ledger.startedAt) &&
        !show.readinessV2.invalidatedAt && !work.stage && !work.forceSeasonRefresh && !work.window;
      if (!wasPublished()) {
        // A complete fresh inventory supersedes the pre-campaign change window.
        // Persist the obligation before fetching, even if this invocation dies.
        if (!work.stage || work.stage.observedAt < ledger.startedAt || work.stage.proofVersion !== 2) {
          const fields = {window: null, stage: null, forceSeasonRefresh: true, dueAt: time, refreshDueAt: time};
          await store.apply(token, [[workPath(id), fields]]);
          work = {...work, ...fields};
        }
        try {
          await refreshTitle(ctx, {...work, id, dueAt: time});
        } catch (error) {
          // Never mistake a Firestore/lease failure for an invalid TMDB title.
          // Unknown errors abort; a retry uses the same persisted request counter.
          const {invalid, transport} = classifyRefreshError(error);
          if (!invalid && !transport) throw error;
          const attempts = (outcomes[id]?.failures || 0) + 1;
          const failed = attempts >= 2 || error.status === 404;
          outcomes[id] = {status: failed ? "failed" : "pending", failures: attempts,
            reason: invalid ? "incomplete_inventory" : "upstream_failure", httpStatus: error.status ?? null};
          if (invalid || failed) {
            const dueAt = failed ? null : time;
            await store.apply(token, [[workPath(id), {stage: null, dueAt, refreshDueAt: dueAt}]]);
          }
          await store.apply(token, [[PATH, {outcomes}]]);
          continue;
        }
        [work, show] = await Promise.all([store.readWork(id), store.readShow(id)]);
      }
      outcomes[id] = wasPublished() ? verdict(show) :
        {status: "pending", reason: "staged_inventory", failures: outcomes[id]?.failures || 0};
      await store.apply(token, [[PATH, {outcomes}]]);
    }
    ledger = await store.readCampaign(PATH);
    const status = IDS.every(id => terminal(outcomes[id])) ? "complete" : ledger.requestsUsed >= LIMIT ? "capped" : "running";
    if (status === "capped") {
      const parked = IDS.filter(id => !terminal(outcomes[id])).map(id => [workPath(id), {
        stage: null, window: null, dueAt: null, refreshDueAt: null, finaleCheck: null,
        forceSeasonRefresh: true, campaignParkedAt: time,
      }]);
      if (parked.length) await store.apply(token, parked);
    }
    const publication = await store.publishDiscoverPage(token, null, time);
    if (!["published", "newer_page", "unchanged_page"].includes(publication)) throw new Error("Campaign Discover page unavailable");
    await store.apply(token, [[PATH, {outcomes, status, updatedAt: time, publication}]]);
    return {campaign, status, requestsUsed: ledger.requestsUsed, completedRequests: ledger.completedRequests,
      checked: IDS.filter(id => outcomes[id]?.status === "checked").length,
      failed: IDS.filter(id => outcomes[id]?.status === "failed").length, publication};
  } finally {
    await store.apply(token, [[CONTROL, {token: null, leaseUntil: null}]]);
  }
}
module.exports = {runDiscoverVerification, classifyRefreshError, CAMPAIGN, DEV_PROJECT, IDS, LIMIT, PATH};

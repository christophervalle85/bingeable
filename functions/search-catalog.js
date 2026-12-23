"use strict";

const {createHash} = require("node:crypto");
const {setTimeout: sleepFor} = require("node:timers/promises");
const {makeCard} = require("./discover-page");
const {clientPeer, wideNetwork} = require("./client-peer");
const {cacheKey, isCacheable, jsonBytes} = require("./memory-cache");
const {MESSAGES} = require("./request-guard");

const LANGUAGES = new Set(["en-US", "es-ES", "fr-FR", "de-DE", "it-IT", "pt-BR", "ja-JP", "ko-KR"]);
const MAX_MATCHES = 20;
const WAIT_MS = [200, 400, 800, 1500, 2000, 2200];
const MAX_UPSTREAM_BYTES = 256 * 1024;
const MAX_BODY_BYTES = 2048;
// Shared with the request guard, so a refusal from any layer reads the same.
const UNAVAILABLE = MESSAGES.searchCatalog.unavailable;
const LIMITED = MESSAGES.searchCatalog.limited;
const hash = value => createHash("sha256").update(value).digest("hex");

class SearchError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

// Pipeline step 0: what can be refused before the request guard runs.
function checkEnvelope(req) {
  if (req.method !== "POST") throw new SearchError(405, "Use POST");
  if (req.rawBody?.length > MAX_BODY_BYTES || Number(req.headers?.["content-length"]) > MAX_BODY_BYTES) {
    throw new SearchError(413, "Request too large");
  }
}

function parseRequest(req) {
  checkEnvelope(req);
  if (req.originalUrl?.includes("?") || Object.keys(req.query ?? {}).length) throw new SearchError(400, "Invalid search");
  const contentType = req.headers?.["content-type"];
  if (typeof contentType !== "string" || contentType.split(";")[0].trim().toLowerCase() !== "application/json") {
    throw new SearchError(415, "Use application/json");
  }
  const body = req.body;
  if (!body || typeof body !== "object" || Array.isArray(body) ||
      Object.keys(body).some(k => !["query", "language", "page"].includes(k)) ||
      typeof body.query !== "string" || !body.query.isWellFormed()) throw new SearchError(400, "Invalid search");
  if (Buffer.byteLength(body.query) > 2048) throw new SearchError(413, "Request too large");
  const query = body.query.normalize("NFC").trim().replace(/\s+/gu, " ");
  const {language = "en-US", page = 1} = body;
  if (!query || /\p{Cc}/u.test(query) || !LANGUAGES.has(language) || !Number.isInteger(page) || page < 1 || page > 10) {
    throw new SearchError(400, "Invalid search");
  }
  if (Array.from(query).length > 100 || Buffer.byteLength(query) > 400) throw new SearchError(413, "Request too large");
  return {query, language, page};
}

function createTMDBSearch({apiKey, fetchImpl = globalThis.fetch}) {
  return async function searchTMDB({query, language, page}) {
    if (!apiKey) throw new Error("Search provider unavailable");
    const url = new URL("https://api.themoviedb.org/3/search/tv");
    url.search = new URLSearchParams({query, language, page: String(page), include_adult: "false", api_key: apiKey});
    const response = await fetchImpl(url, {signal: AbortSignal.timeout(4000), redirect: "error"});
    if (response.status === 429) {
      await response.body?.cancel();
      // Marked like Show Detail's UpstreamError, so the handler trips the breaker.
      throw Object.assign(new Error("Search provider throttled"), {throttled: true});
    }
    if (!response.ok || !response.body || Number(response.headers.get("content-length")) > MAX_UPSTREAM_BYTES) {
      await response.body?.cancel();
      throw new Error("Search provider unavailable");
    }
    const chunks = [];
    let bytes = 0;
    for await (const chunk of response.body) {
      bytes += chunk.length;
      if (bytes > MAX_UPSTREAM_BYTES) throw new Error("Search provider response too large");
      chunks.push(chunk);
    }
    return JSON.parse(Buffer.concat(chunks).toString("utf8"));
  };
}

// Cached matches carry localized title metadata only. Re-project on a cache
// hit too, so previously stored evidence cannot substitute for today's record.
function matchCard(row) {
  if (!Number.isSafeInteger(row?.showID) || row.showID < 1) throw new Error("Invalid search match");
  const {showID, name, overview, posterPath, backdropPath, voteAverage, voteCount} = row;
  const card = makeCard(showID, {showID, name, overview, posterPath, backdropPath, voteAverage, voteCount});
  if (!card) throw new Error("Invalid search match");
  return card;
}

function mapMatches(payload, requestedPage) {
  if (payload?.page !== requestedPage || !Array.isArray(payload.results)) throw new Error("Invalid search response");
  const {total_pages: pages, total_results: total, results} = payload;
  if ([pages, total].some(value => value !== undefined && (!Number.isSafeInteger(value) || value < 0)) ||
      total < results.length || (pages === 0 && total > 0) || (pages > 1 && total === 0) ||
      (results.length && requestedPage > pages)) throw new Error("Invalid search totals");
  // TMDB can represent a genuine no-match result with zero or one total pages.
  // An advertised multi-page result cannot have an empty page inside its range.
  if (!results.length && ((requestedPage === 1 && (total > 0 || pages > 1)) ||
      (requestedPage > 1 && requestedPage <= pages))) throw new Error("Incomplete search response");
  const matches = new Map();
  for (const row of payload.results.slice(0, MAX_MATCHES)) {
    const match = matchCard({showID: row?.id, name: row?.name, overview: row?.overview,
      posterPath: row?.poster_path, backdropPath: row?.backdrop_path, voteAverage: row?.vote_average, voteCount: row?.vote_count});
    if (!matches.has(match.showID)) matches.set(match.showID, match);
  }
  return [...matches.values()];
}

// A 429 refusal. `reason` stays on the server: every refusal reads the same,
// and the jittered Retry-After (retryAfterFor) doesn't say which limit it was.
const limitedError = reason => Object.assign(new SearchError(429, LIMITED), {reason, budgetRefusal: true});

const SECOND = 1000;
const MINUTE = 60 * SECOND;
const HOUR = 60 * MINUTE;
const DAY = 24 * HOUR;
// Seconds a refused caller is asked to wait, by tier (spec section 4.3.4).
const HOURLY_REASONS = new Set(["networkHour", "wideHour", "install", "upstream", "newInstall", "unverified"]);
const untilBoundary = (now, duration) => Math.ceil((duration - (((now % duration) + duration) % duration)) / SECOND);

/**
 * Retry-After seconds for a refusal, jittered so it reveals neither the
 * limit nor when its window resets, and so refused callers don't all come
 * back at once:
 * - network (minute): min(real wait, 60) + 1-10 s;
 * - tmdbRate: 1-5 s;
 * - hourly and daily tiers, the breaker and anything else: 60-300 s, never
 *   the exact seconds to the hour (or, for upstreamDay, the UTC day) boundary.
 */
function retryAfterFor(reason, now, random) {
  const between = (low, high) => low + Math.min(high - low, Math.floor(random() * (high - low + 1)));
  if (reason === "network") return Math.min(untilBoundary(now, MINUTE), 60) + between(1, 10);
  if (reason === "tmdbRate") return between(1, 5);
  const value = between(60, 300);
  const exact = reason === "upstreamDay" ? untilBoundary(now, DAY) : HOURLY_REASONS.has(reason) ? untilBoundary(now, HOUR) : null;
  if (value !== exact) return value;
  return value === 300 ? 299 : value + 1;
}

// A 503 for an outage the caller may retry: `seconds` is clamped to 1-5.
const unavailableError = seconds => Object.assign(new SearchError(503, UNAVAILABLE),
  Number.isFinite(seconds) ? {retryAfterSeconds: Math.min(5, Math.max(1, Math.ceil(seconds)))} : {});
// The lease wait ran out: another request is still filling this page.
const WAIT_EXHAUSTED_RETRY_SECONDS = 2;

// One TMDB call under the per-instance limiter. A TMDB 429 trips the shared
// breaker; tripping is best effort, and the request is refused either way.
async function callTMDB(searchTMDB, input, {store, tmdbLimiter, now, onBreakerOpened}) {
  const permit = tmdbLimiter ? await tmdbLimiter.acquire() : null;
  if (permit && !permit.ok) throw limitedError("tmdbRate");
  try {
    return await searchTMDB(input);
  } catch (error) {
    if (error?.throttled !== true) throw error;
    let opened = false;
    try {
      if (typeof store.tripBreaker === "function") {
        await store.tripBreaker({now: now()});
        opened = true;
      }
    } catch {
      // The lease is still released below; the next 429 tries again.
    }
    onBreakerOpened({opened});
    throw limitedError("breaker");
  } finally {
    permit?.release();
  }
}

async function loadMatches(store, searchTMDB, input, key, admission, now, sleep, upstream) {
  for (let attempt = 0; ; attempt++) {
    const claim = await store.claim({key, ...admission, now: now()});
    if (claim.state === "hit") {
      if (!Array.isArray(claim.matches) || claim.matches.length > MAX_MATCHES) throw new Error("Invalid cached page");
      return {matches: claim.matches.map(matchCard), cold: false};
    }
    if (claim.state === "owner") {
      try {
        const matches = mapMatches(await callTMDB(searchTMDB, input, {store, now, ...upstream}), input.page);
        if (!await store.finish({key, token: claim.token, matches, now: now()})) throw new Error("Search lease lost");
        return {matches, cold: true};
      } catch (error) {
        // The token fence also protects a newer owner's successful result.
        // A refusal from the limiter or the breaker isn't the page's fault:
        // release without the 5 s backoff, so the next caller isn't given a
        // 503. Best effort either way: the caller still gets this error (a
        // 429 stays a 429), and the store reports its own failure.
        const refused = error?.budgetRefusal === true && typeof store.release === "function";
        try {
          const lease = {key, token: claim.token, now: now()};
          await (refused ? store.release(lease) : store.fail(lease));
        } catch {
          // An unreleased lease expires on its own (10 s).
        }
        throw error;
      }
    }
    if (claim.state === "limited") throw limitedError(claim.reason);
    // The 5 s backoff after a failed fill: 503 with what's left of it.
    if (claim.state === "unavailable") throw unavailableError(claim.retryAfterMs / SECOND);
    if (claim.state !== "wait") throw new Error("Search unavailable");
    if (attempt >= WAIT_MS.length) throw unavailableError(WAIT_EXHAUSTED_RETRY_SECONDS);
    await sleep(WAIT_MS[attempt]);
  }
}

const noop = () => {};
// A request joins an identical one in flight only while that one is younger
// than this; an older one is probably stuck, so a new request runs on its own.
const JOIN_WINDOW_MS = 15_000;

/**
 * HTTPS handler. `guard` is request-guard.js's guard(req) with guard.admit()
 * and is required: steps 1-5 run before the body is parsed; step 6 (admit)
 * runs only for a request that will reach Firestore. `cache`
 * (memory-cache.js) is optional; without one every request reaches
 * Firestore. The assembled 200 response is cached after readShows, keyed by
 * the parsed query, language and page. Identical requests arriving while one
 * is in flight on this instance wait for it and share its answer (one
 * Firestore claim between them). A 429 is not shared: a waiting request then
 * makes its own attempt, under its own limits. (Search has no stale-on-refusal
 * path, so a 429 is the only refusal outcome.) Only an in-flight request
 * younger than 15 s is joined; an older one is left to settle on its own.
 * `tmdbLimiter` (tmdb-limiter.js) limits this instance's TMDB calls; a miss
 * it can't admit within 1 s is refused (429). A TMDB 429 opens the shared
 * breaker through `store.tripBreaker` and calls `onBreakerOpened({opened})`
 * (opened is false if the write failed). Both refusals release the lease.
 */
function createSearchHandler({store, searchTMDB, guard, cache = null, now = Date.now, sleep = sleepFor,
  random = Math.random, tmdbLimiter = null, onAdmissionFailure = noop, onAdmissionsRefused = noop,
  onBreakerOpened = noop, onLimited = noop, onCallerNetwork = noop}) {
  if (typeof guard !== "function" || typeof guard.admit !== "function") {
    throw new TypeError("createSearchHandler needs a request guard with admit()");
  }
  if (cache !== null && (typeof cache?.get !== "function" || typeof cache?.set !== "function")) {
    throw new TypeError("cache must be a memory cache or null");
  }
  if (tmdbLimiter !== null && typeof tmdbLimiter?.acquire !== "function") {
    throw new TypeError("tmdbLimiter must be a TMDB limiter or null");
  }
  const upstream = {tmdbLimiter, onBreakerOpened};
  // Parsed-input key -> promise of the response body, while one is computed.
  const inflight = new Map();

  // The Firestore path for one request: step 6, then the claim and reads.
  async function load(decision, req, input, memoryKey) {
    const capacity = guard.admit();
    if (!capacity?.ok) {
      throw Object.assign(new SearchError(capacity?.status ?? 429, capacity?.body?.error ?? LIMITED),
        {retryAfterSeconds: capacity?.retryAfterSeconds});
    }
    const key = hash(JSON.stringify([input.query.toLocaleLowerCase(input.language).normalize("NFC"), input.language, input.page]));
    // Only the X-Forwarded-For entry Google's front end appends is trusted;
    // see client-peer.js. The guard already worked it out. An IPv6 caller is
    // also limited by the /48 around its /64.
    const peer = decision.peer ?? clientPeer(req);
    const wide = wideNetwork(peer?.network);
    const verified = typeof decision.installKey === "string";
    const admission = {
      clientKey: hash(peer?.network ?? "unknown-peer"),
      wideBucket: wide ? hash(wide).slice(0, 3) : null,
      installBucket: verified ? hash("install:" + decision.installKey).slice(0, 3) : null,
      // A caller without a verified uid (monitor mode) has its own pool,
      // whatever its token claims.
      pool: !verified ? "unverified" : decision.newInstall === true ? "new" : "established",
    };
    const {matches, cold} = await loadMatches(store, searchTMDB, input, key, admission, now, sleep, upstream);
    const ids = matches.map(match => match.showID);
    const rows = ids.length ? await store.readShows(ids) : [];
    if (!Array.isArray(rows) || rows.length !== ids.length) throw new Error("Catalog read incomplete");

    const publishedAt = new Date(now()).toISOString();
    const cards = matches.map((match, i) => {
      const known = rows[i]?.showID === match.showID ? rows[i] : null;
      // Search supplies the localized title and art. Only a matching catalog
      // row can contribute counts, genre names, lifecycle and readiness.
      return makeCard(match.showID, {...known, ...match, genres: known?.genres}, publishedAt, known?.servingContext);
    });
    if (cold) {
      const missing = ids.filter((_, i) => rows[i] == null).slice(0, 4);
      if (missing.length) {
        // Search results remain usable if the optional verification queue is unavailable.
        let outcome;
        try { outcome = await store.admitMissing(missing, now()); } catch { onAdmissionFailure(); }
        // Report only the outcome and a count: no IDs, titles or query text.
        if (["catalog_full", "count_failed"].includes(outcome?.status)) {
          onAdmissionsRefused({status: outcome.status, admissionsRefused: outcome.refused});
        }
      }
    }
    const body = {schemaVersion: 1, publishedAt, cards};
    if (cache && isCacheable("search", 200, body)) cache.set(memoryKey, body, jsonBytes(body), now());
    return body;
  }

  // Leads a computation others may join, or joins the one in flight.
  async function shared(decision, req, input, memoryKey) {
    const running = inflight.get(memoryKey);
    if (running && now() - running.startedAt < JOIN_WINDOW_MS && now() >= running.startedAt) {
      try {
        return await running.promise;
      } catch (error) {
        if (!(error instanceof SearchError && error.status === 429)) throw error;
        return load(decision, req, input, memoryKey);
      }
    }
    // Too old to join (or nothing running): run on our own, leaving a stale
    // entry in place until it settles.
    if (running) return load(decision, req, input, memoryKey);
    const promise = load(decision, req, input, memoryKey);
    inflight.set(memoryKey, {promise, startedAt: now()});
    try {
      return await promise;
    } finally {
      if (inflight.get(memoryKey)?.promise === promise) inflight.delete(memoryKey);
    }
  }

  return async function searchCatalog(req, res) {
    res.set("Cache-Control", "no-store");
    try {
      checkEnvelope(req);
      const decision = await guard(req);
      if (!decision?.ok) {
        if (decision?.status === 429 && decision.retryAfterSeconds) res.set("Retry-After", String(decision.retryAfterSeconds));
        return res.status(decision?.status ?? 503).json(decision?.body ?? {error: UNAVAILABLE});
      }
      // Where the caller's network came from: source and
      // header entry count only, never the address.
      const peer = decision.peer ?? clientPeer(req);
      onCallerNetwork({source: peer?.source ?? "unknown", entries: peer?.entries ?? 0});
      const input = parseRequest(req);
      const memoryKey = cacheKey({kind: "search", ...input});
      const cached = cache ? cache.get(memoryKey, now()) : undefined;
      if (cached !== undefined) return res.status(200).json(cached);
      return res.status(200).json(await shared(decision, req, input, memoryKey));
    } catch (error) {
      const status = error instanceof SearchError ? error.status : 503;
      if (status === 405) res.set("Allow", "POST");
      // A store, limiter or breaker refusal: jittered Retry-After by tier.
      if (error?.budgetRefusal === true) {
        error.retryAfterSeconds = retryAfterFor(error.reason, now(), random);
        onLimited({reason: typeof error.reason === "string" ? error.reason : "unknown"});
      }
      if ((status === 429 || status === 503) && error.retryAfterSeconds) {
        res.set("Retry-After", String(error.retryAfterSeconds));
      }
      return res.status(status).json({error: error instanceof SearchError ? error.message : UNAVAILABLE});
    }
  };
}

const REASONS = new Set(["network", "networkHour", "wideHour", "install", "upstream", "upstreamDay", "newInstall",
  "unverified", "tmdbRate", "breaker"]);
const SOURCES = new Set(["forwarded", "socket", "unknown"]);
// X-Forwarded-For entry counts above this are reported together, so a caller
// can't grow the report by sending long headers.
const MAX_ENTRIES_REPORTED = 10;

/**
 * Aggregated, counts-only Search logs (spec section 4.3.5), like index.js's
 * createRejectionReporter: the hooks only count, and `flush()` (call it after
 * each request) logs at most once per `intervalMs` per instance, one line per
 * key with the count since the last report. Nothing personal is logged: no
 * query, address, token or uid. `log` is `{info, warn}(message, fields)`.
 */
function createSearchReporter({log, now = Date.now, intervalMs = 60_000} = {}) {
  if (typeof log?.info !== "function" || typeof log?.warn !== "function") {
    throw new TypeError("createSearchReporter needs a log with info and warn");
  }
  const counts = {refused: new Map(), retried: new Map(), failed: new Map(), sources: new Map()};
  let opened = 0;
  let lastAt = now();
  const add = (map, key) => map.set(key, (map.get(key) ?? 0) + 1);
  const code = value => (Number.isSafeInteger(value) ? value : "none");
  return {
    refused: ({reason} = {}) => add(counts.refused, REASONS.has(reason) ? reason : "unknown"),
    retried: ({code: value} = {}) => add(counts.retried, code(value)),
    failed: ({code: value} = {}) => add(counts.failed, code(value)),
    breakerOpened: ({opened: wasOpened} = {}) => { if (wasOpened === true) opened++; },
    networkSource: ({source, entries} = {}) => {
      const counted = Number.isSafeInteger(entries) && entries >= 0 ? Math.min(entries, MAX_ENTRIES_REPORTED) : 0;
      add(counts.sources, (SOURCES.has(source) ? source : "unknown") + " " + counted);
    },
    flush() {
      const at = now();
      if (at - lastAt < intervalMs && at >= lastAt) return;
      lastAt = at;
      for (const [reason, count] of counts.refused) log.warn("Search budget refused", {reason, count});
      for (const [value, count] of counts.retried) log.info("Search store retried", {code: value, count});
      for (const [value, count] of counts.failed) log.warn("Search store failed", {code: value, count});
      if (opened > 0) log.warn("Search TMDB breaker", {opened});
      for (const [key, count] of counts.sources) {
        const [source, entries] = key.split(" ");
        log.info("Search caller network source", {source, entries: Number(entries), count});
      }
      for (const map of Object.values(counts)) map.clear();
      opened = 0;
    },
  };
}

module.exports = {createSearchHandler, createSearchReporter, createTMDBSearch, parseRequest, retryAfterFor, LANGUAGES};

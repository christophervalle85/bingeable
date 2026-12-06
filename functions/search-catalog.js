"use strict";

const {createHash} = require("node:crypto");
const {isIP} = require("node:net");
const {setTimeout: sleepFor} = require("node:timers/promises");
const {makeCard} = require("./discover-page");

const LANGUAGES = new Set(["en-US", "es-ES", "fr-FR", "de-DE", "it-IT", "pt-BR", "ja-JP", "ko-KR"]);
const MAX_MATCHES = 20;
const WAIT_MS = [200, 400, 800, 1500, 2000, 2200];
const MAX_UPSTREAM_BYTES = 256 * 1024;
const hash = value => createHash("sha256").update(value).digest("hex");

class SearchError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

function parseRequest(req) {
  if (req.method !== "POST") throw new SearchError(405, "Use POST");
  if (req.originalUrl?.includes("?") || Object.keys(req.query ?? {}).length) throw new SearchError(400, "Invalid search");
  const contentType = req.headers?.["content-type"];
  if (typeof contentType !== "string" || contentType.split(";")[0].trim().toLowerCase() !== "application/json") {
    throw new SearchError(415, "Use application/json");
  }
  if (req.rawBody?.length > 2048 || Number(req.headers?.["content-length"]) > 2048) throw new SearchError(413, "Request too large");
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

async function loadMatches(store, searchTMDB, input, key, clientKey, now, sleep) {
  for (let attempt = 0; ; attempt++) {
    const claim = await store.claim({key, clientKey, now: now()});
    if (claim.state === "hit") {
      if (!Array.isArray(claim.matches) || claim.matches.length > MAX_MATCHES) throw new Error("Invalid cached page");
      return {matches: claim.matches.map(matchCard), cold: false};
    }
    if (claim.state === "owner") {
      try {
        const matches = mapMatches(await searchTMDB(input), input.page);
        if (!await store.finish({key, token: claim.token, matches, now: now()})) throw new Error("Search lease lost");
        return {matches, cold: true};
      } catch (error) {
        // The token fence also protects a newer owner's successful result.
        await store.fail({key, token: claim.token, now: now()});
        throw error;
      }
    }
    if (claim.state === "limited") throw new SearchError(429, "Search limit reached");
    if (claim.state !== "wait" || attempt >= WAIT_MS.length) throw new Error("Search unavailable");
    await sleep(WAIT_MS[attempt]);
  }
}

function createSearchHandler({store, searchTMDB, now = Date.now, sleep = sleepFor, onAdmissionFailure = () => {},
  onAdmissionsRefused = () => {}}) {
  return async function searchCatalog(req, res) {
    res.set("Cache-Control", "no-store");
    try {
      const input = parseRequest(req);
      const key = hash(JSON.stringify([input.query.toLocaleLowerCase(input.language).normalize("NFC"), input.language, input.page]));
      // Never use client-supplied forwarding headers as an admission identity.
      const peer = req.socket?.remoteAddress;
      const clientKey = hash(isIP(peer ?? "") ? peer : "unknown-peer");
      const {matches, cold} = await loadMatches(store, searchTMDB, input, key, clientKey, now, sleep);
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
          let admission;
          try { admission = await store.admitMissing(missing, now()); } catch { onAdmissionFailure(); }
          // Report only the outcome and a count: no IDs, titles or query text.
          if (["catalog_full", "count_failed"].includes(admission?.status)) {
            onAdmissionsRefused({status: admission.status, admissionsRefused: admission.refused});
          }
        }
      }
      return res.status(200).json({schemaVersion: 1, publishedAt, cards});
    } catch (error) {
      const status = error instanceof SearchError ? error.status : 503;
      if (status === 405) res.set("Allow", "POST");
      return res.status(status).json({error: error instanceof SearchError ? error.message : "Search temporarily unavailable"});
    }
  };
}

module.exports = {createSearchHandler, createTMDBSearch, LANGUAGES};

"use strict";

const {createHash} = require("node:crypto");
const {setTimeout: sleepFor} = require("node:timers/promises");
const {catalogCards, inCatalog, matchCard, tmdbMatch} = require("./catalog-cards");
const {lifecycleOf} = require("./catalog-readiness");
const {clientPeer, wideNetwork} = require("./client-peer");
const {isTransientFirestoreError, INVALID_ARGUMENT} = require("./firestore-retry");
const {cacheKey, isCacheable, jsonBytes} = require("./memory-cache");
const {MESSAGES} = require("./request-guard");

// Search's language allowlist and the Discover page's image path rule.
const {LANGUAGES} = require("./search-catalog");
const {artwork: isArtwork} = require("./discover-page");

const MAX_BODY_BYTES = 1024;
const MAX_SHOW_ID = 10_000_000;
const MAX_SEASON_NUMBER = 200;
const MAX_SEASONS_PER_REQUEST = 8;
const DETAIL_UPSTREAM_BYTES = 512 * 1024;
const SEASONS_UPSTREAM_BYTES = 2 * 1024 * 1024;
const RECOMMENDATIONS_UPSTREAM_BYTES = 256 * 1024;
const DETAIL_TIMEOUT_MS = 5000;
const SEASONS_TIMEOUT_MS = 8000;
// Time a phase needs beyond its fetch timeout: claim, projection and writes.
const PHASE_MARGIN_MS = 500;
const MAX_DOCUMENT_BYTES = 900 * 1024;
const MAX_SEASONS = 100;
const MAX_EPISODES = 500;
const MAX_PROVIDERS = 50;
const MAX_GENRES = 20;
const MAX_OVERVIEW = 2000;
const MAX_NAME = 200;
const MAX_CAST = 12;
const MAX_NETWORKS = 5;
const MAX_CREATORS = 5;
// One page of TMDB's list.
const MAX_RECOMMENDATIONS = 20;
const HOUR = 3600000;
const DAY = 24 * HOUR;
// Ongoing shows.
const DETAIL_TTL = 6 * HOUR;
const SEASON_TTL = 24 * HOUR;
const AIRING_SEASON_TTL = 6 * HOUR;
const PROVIDERS_TTL = 6 * HOUR;
// Finished shows (Ended or Canceled, nothing scheduled). TMDB's terms allow
// caching for at most 6 months, so entries purge at 180 days.
// 171 days fresh and a 178-day purge leave room for Firestore's TTL deletion
// lag (up to about a day) inside TMDB's 6-month caching limit.
const FINISHED_TTL = 171 * DAY;
const FINISHED_PURGE = 178 * DAY;
// TMDB's CDN can serve pre-change data for a while after a change, so a
// finished entry fetched up to 6 hours after a recorded change is suspect.
const CHANGE_MARGIN = 6 * HOUR;
// The app trusts settled evidence for 7 days. A finished entry the server can't
// vouch for within that window (the changes feed fell behind or is off) is due.
const VOUCH_WINDOW = 7 * DAY;
const FINISHED_PROVIDERS_TTL = 7 * DAY;
const NOT_FOUND_TTL = HOUR;
const RECOMMENDATIONS_TTL = 7 * DAY;
// TMDB has nothing for the show yet: ask again sooner.
const NO_RECOMMENDATIONS_TTL = DAY;
// Ongoing detail and season entries, and not-found entries, purge 7 days after
// fetchedAt. Providers and recommendations purge 7 days after their fresh
// window ends.
const PURGE_AFTER = 7 * DAY;
// Stale entries are served for up to this long past their fresh window.
const STALE_GRACE = 7 * DAY;
const WAIT_MS = [200, 400, 800, 1500, 2000, 2500, 3000];
// Leave room inside the 20 s function timeout for the response.
const REQUEST_BUDGET_MS = 15000;
// Version 2 moved providers to their own entry; version 1 entries are misses.
// Optional detail fields (cast, networks, creators, first air date) were added
// without a bump: entries cached before them are served without them.
const ENTRY_VERSION = 2;
const LINK_HOSTS = new Set(["themoviedb.org", "www.themoviedb.org"]);

// Shared with the request guard, so a refusal from any layer reads the same.
const UNAVAILABLE = MESSAGES.showDetail.unavailable;
const LIMITED = MESSAGES.showDetail.limited;
const INVALID = "Invalid request";

const hash = value => createHash("sha256").update(value).digest("hex");
const isObject = value => value !== null && typeof value === "object" && !Array.isArray(value);
const count = value => (Number.isSafeInteger(value) && value >= 0 ? value : null);
const positive = value => (Number.isSafeInteger(value) && value > 0 ? value : null);
const artwork = value => (isArtwork(value) ? value : null);
const truncate = (value, limit) => Array.from(value.trim()).slice(0, limit).join("");
const text = (value, limit) => (typeof value === "string" ? truncate(value, limit) : "");
const optionalText = (value, limit) => (typeof value === "string" ? truncate(value, limit) : null);

function day(value) {
  if (typeof value !== "string" || !/^\d{4}-\d{2}-\d{2}$/.test(value)) return null;
  const parsed = new Date(value + "T00:00:00Z");
  return Number.isFinite(parsed.getTime()) && parsed.toISOString().startsWith(value) ? value : null;
}

class ShowDetailError extends Error {
  constructor(status, message, retryAfterSeconds) {
    super(message);
    this.status = status;
    this.retryAfterSeconds = retryAfterSeconds;
  }
}

// Fixed messages only, and never a `cause`: the request URL carries the key.
class UpstreamError extends Error {
  constructor(message, {notFound = false, throttled = false, tooLarge = false} = {}) {
    super(message);
    this.notFound = notFound;
    this.throttled = throttled;
    this.tooLarge = tooLarge;
  }
}

// Thrown from a fill to give up its claim (no backoff) and claim again. A request
// does this at most once, but a show that stays too large does it on every refresh.
class ClaimAgain extends Error {}

const DETAIL_FIELDS = ["kind", "showID", "region", "language"];
const SEASON_FIELDS = ["kind", "showID", "seasonNumbers", "language"];
const FIELDS = new Map([["detail", DETAIL_FIELDS], ["seasons", SEASON_FIELDS],
  ["recommendations", ["kind", "showID", "language"]]]);

// Pipeline step 0: what can be refused before the request guard runs.
function checkEnvelope(req) {
  if (req.method !== "POST") throw new ShowDetailError(405, "Use POST");
  if (req.rawBody?.length > MAX_BODY_BYTES || Number(req.headers?.["content-length"]) > MAX_BODY_BYTES) {
    throw new ShowDetailError(413, "Request too large");
  }
}

function parseRequest(req) {
  checkEnvelope(req);
  if (req.originalUrl?.includes("?") || Object.keys(req.query ?? {}).length) throw new ShowDetailError(400, INVALID);
  const contentType = req.headers?.["content-type"];
  if (typeof contentType !== "string" || contentType.split(";")[0].trim().toLowerCase() !== "application/json") {
    throw new ShowDetailError(415, "Use application/json");
  }
  const body = req.body;
  if (!isObject(body)) throw new ShowDetailError(400, INVALID);
  if (Buffer.byteLength(JSON.stringify(body)) > MAX_BODY_BYTES) throw new ShowDetailError(413, "Request too large");
  const fields = FIELDS.get(body.kind);
  // Own enumerable keys include a JSON `__proto__`, so it is rejected here too.
  if (!fields || Object.keys(body).some(key => !fields.includes(key))) throw new ShowDetailError(400, INVALID);
  const {kind, showID, language = "en-US"} = body;
  if (!Number.isSafeInteger(showID) || showID < 1 || showID > MAX_SHOW_ID || !LANGUAGES.has(language)) {
    throw new ShowDetailError(400, INVALID);
  }
  if (kind === "detail") {
    if (typeof body.region !== "string" || !/^[A-Z]{2}$/.test(body.region)) throw new ShowDetailError(400, INVALID);
    return {kind, showID, region: body.region, language};
  }
  if (kind === "recommendations") return {kind, showID, language};
  const numbers = body.seasonNumbers;
  if (!Array.isArray(numbers) || numbers.length < 1 || numbers.length > MAX_SEASONS_PER_REQUEST ||
      numbers.some(n => !Number.isSafeInteger(n) || n < 0 || n > MAX_SEASON_NUMBER) ||
      new Set(numbers).size !== numbers.length) throw new ShowDetailError(400, INVALID);
  return {kind, showID, seasonNumbers: [...numbers], language};
}

// ---- Projection -------------------------------------------------------------

function safeLink(value) {
  if (typeof value !== "string" || value.length > 2048) return null;
  let url;
  try {
    url = new URL(value);
  } catch {
    return null; // Not a URL: the link is optional, so it is dropped.
  }
  if (url.protocol !== "https:" || !LINK_HOSTS.has(url.hostname) || url.port || url.username || url.password) return null;
  return url.href;
}

function projectProviders(results) {
  const regions = {};
  if (!isObject(results)) return regions;
  for (const [region, entry] of Object.entries(results)) {
    if (!/^[A-Z]{2}$/.test(region) || !isObject(entry)) continue;
    const flatrate = [];
    const seen = new Set();
    for (const provider of Array.isArray(entry.flatrate) ? entry.flatrate : []) {
      if (flatrate.length === MAX_PROVIDERS) break;
      const id = positive(provider?.provider_id);
      const name = text(provider?.provider_name, MAX_NAME);
      if (!id || !name || seen.has(id)) continue;
      seen.add(id);
      flatrate.push({provider_id: id, provider_name: name, logo_path: artwork(provider.logo_path)});
    }
    const projected = {flatrate};
    const link = safeLink(entry.link);
    if (link) projected.link = link;
    regions[region] = projected;
  }
  return regions;
}

// Null only for TMDB's explicit null ("nothing scheduled"). A malformed value
// (string, number, array, boolean) is unknown, so the field is omitted.
const MALFORMED = Symbol("malformed next episode");
function projectNextEpisode(value) {
  if (value === null) return null;
  if (!isObject(value)) return MALFORMED;
  return {air_date: day(value.air_date), season_number: count(value.season_number),
    episode_number: count(value.episode_number)};
}

// People and companies: a positive id and a non-empty name, the first entry
// for each id, at most `limit`. `more` adds the kind's other fields.
function projectNamed(list, limit, more) {
  const projected = [];
  const seen = new Set();
  for (const item of list) {
    if (projected.length === limit) break;
    if (!isObject(item)) continue;
    const id = positive(item.id);
    const name = text(item.name, MAX_NAME);
    if (!id || !name || seen.has(id)) continue;
    seen.add(id);
    projected.push({id, name, ...more(item)});
  }
  return projected;
}

// TMDB lists cast by `order`; sort by it anyway, keeping the list's own order
// for ties. Entries without a valid `order` go last in their list order, which
// is also how a stored projection (it drops `order`) keeps its order on read.
function castByOrder(cast) {
  return cast.map((member, index) => ({member, index, rank: count(member?.order) ?? Infinity}))
    .sort((a, b) => (a.rank === b.rank ? a.index - b.index : a.rank - b.rank))
    .map(({member}) => member);
}

// Cast, networks, creators and the first air date are optional: an entry
// cached before they were added has none of them, and a missing or malformed
// block from TMDB leaves its field out rather than failing the detail.
function addPeopleAndDates(detail, raw) {
  if (Object.hasOwn(raw, "first_air_date")) detail.first_air_date = day(raw.first_air_date);
  if (isObject(raw.credits) && Array.isArray(raw.credits.cast)) {
    detail.credits = {cast: projectNamed(castByOrder(raw.credits.cast), MAX_CAST, member => ({
      character: optionalText(member.character, MAX_NAME), profile_path: artwork(member.profile_path)}))};
  }
  if (Array.isArray(raw.networks)) {
    detail.networks = projectNamed(raw.networks, MAX_NETWORKS, network => ({logo_path: artwork(network.logo_path)}));
  }
  if (Array.isArray(raw.created_by)) detail.created_by = projectNamed(raw.created_by, MAX_CREATORS, () => ({}));
}

/**
 * Projects TMDB's `/tv/{id}?append_to_response=watch/providers,credits`
 * response (or a stored projection of it) to the allowlisted subset, with
 * providers for every region. Throws when the response is for another show.
 */
function projectDetail(raw, showID) {
  if (!isObject(raw) || raw.id !== showID) throw new Error("Detail response mismatch");
  const genres = [];
  for (const genre of Array.isArray(raw.genres) ? raw.genres : []) {
    if (genres.length === MAX_GENRES) break;
    const id = positive(genre?.id);
    const name = text(genre?.name, MAX_NAME);
    if (id && name && !genres.some(known => known.id === id)) genres.push({id, name});
  }
  const seasons = [];
  for (const season of Array.isArray(raw.seasons) ? raw.seasons : []) {
    if (seasons.length === MAX_SEASONS) break;
    const number = count(season?.season_number);
    if (number === null || seasons.some(known => known.season_number === number)) continue;
    seasons.push({id: positive(season.id), season_number: number, name: optionalText(season.name, MAX_NAME),
      air_date: day(season.air_date), episode_count: count(season.episode_count)});
  }
  const voteAverage = Number.isFinite(raw.vote_average) && raw.vote_average >= 0 && raw.vote_average <= 10 ?
    raw.vote_average : null;
  const detail = {
    id: showID,
    name: text(raw.name, MAX_NAME),
    overview: text(raw.overview, MAX_OVERVIEW),
    poster_path: artwork(raw.poster_path),
    backdrop_path: artwork(raw.backdrop_path),
    genres,
    status: optionalText(raw.status, 40),
    last_air_date: day(raw.last_air_date),
    number_of_seasons: count(raw.number_of_seasons),
    number_of_episodes: count(raw.number_of_episodes),
    vote_average: voteAverage,
    vote_count: count(raw.vote_count),
    seasons,
    "watch/providers": {results: projectProviders(raw["watch/providers"]?.results)},
  };
  // Null means "nothing scheduled"; an omitted field means "unknown".
  if (Object.hasOwn(raw, "next_episode_to_air")) {
    const next = projectNextEpisode(raw.next_episode_to_air);
    if (next !== MALFORMED) detail.next_episode_to_air = next;
  }
  addPeopleAndDates(detail, raw);
  return detail;
}

/** Projects `/tv/{id}/watch/providers`, for every region. Throws on another show's data. */
function projectProvidersResponse(raw, showID) {
  if (!isObject(raw) || raw.id !== showID) throw new Error("Providers response mismatch");
  return {id: showID, results: projectProviders(raw.results)};
}

/** Narrows a projected detail's providers to one region (empty results when absent). */
function forRegion(detail, region) {
  const entry = detail["watch/providers"].results[region];
  return {...detail, "watch/providers": {results: entry ? {[region]: entry} : {}}};
}

/**
 * Projects one `season/<n>` object. Throws on another show's or season's data.
 * Appended `season/<n>` objects can lack an integer `id`, so `listingID` (the
 * detail's `seasons[].id` for the same season number) fills it. A valid raw id
 * wins over the listing: it comes from the season's own object.
 */
function projectSeason(raw, showID, seasonNumber, listingID = null) {
  if (!isObject(raw) || raw.season_number !== seasonNumber || !Array.isArray(raw.episodes)) {
    throw new Error("Season response mismatch");
  }
  const episodes = [];
  for (const episode of raw.episodes) {
    if (episodes.length === MAX_EPISODES) break;
    if (!isObject(episode)) continue;
    if ((episode.show_id != null && episode.show_id !== showID) ||
        (episode.season_number != null && episode.season_number !== seasonNumber)) {
      throw new Error("Episode response mismatch");
    }
    const number = count(episode.episode_number);
    if (number === null) continue;
    episodes.push({
      id: positive(episode.id), show_id: showID, season_number: seasonNumber, episode_number: number,
      episode_type: optionalText(episode.episode_type, 40), name: optionalText(episode.name, MAX_NAME),
      overview: optionalText(episode.overview, MAX_OVERVIEW), air_date: day(episode.air_date),
      runtime: count(episode.runtime), still_path: artwork(episode.still_path),
    });
  }
  return {id: positive(raw.id) ?? positive(listingID), season_number: seasonNumber, episodes};
}

/**
 * Projects a seasons batch response. Every requested season must be present.
 * `listingIDs` maps season numbers to the detail's season ids.
 */
function projectSeasons(raw, showID, seasonNumbers, listingIDs = new Map()) {
  if (!isObject(raw) || raw.id !== showID) throw new Error("Seasons response mismatch");
  return new Map(seasonNumbers.map(n => [n, projectSeason(raw["season/" + n], showID, n, listingIDs.get(n))]));
}

/**
 * The shows on page 1 of `/tv/{id}/recommendations`, as Search stores its
 * matches. A row is dropped when it is malformed, repeated, the show itself or
 * not marked `adult: false`; the others are kept. Throws when the page isn't
 * the one asked for, or when it had rows and none of them could be used, so an
 * earlier copy is kept. TMDB's answer isn't checked for the show's ID.
 */
function projectRecommendations(raw, showID) {
  if (!isObject(raw) || raw.page !== 1 || !Array.isArray(raw.results) || raw.results.length > MAX_RECOMMENDATIONS) {
    throw new Error("Recommendations response mismatch");
  }
  // Empty only when TMDB's totals, if it sends them, say so too.
  if (!raw.results.length && (raw.total_results > 0 || raw.total_pages > 1)) {
    throw new Error("Incomplete recommendations response");
  }
  const matches = new Map();
  for (const row of raw.results) {
    if (row?.adult !== false || row.id === showID || matches.has(row.id)) continue;
    try {
      matches.set(row.id, tmdbMatch(row));
    } catch {
      // One bad row doesn't lose the others.
    }
  }
  if (raw.results.length && !matches.size) throw new Error("No usable recommendations");
  return [...matches.values()];
}

const today = now => new Date(now).toISOString().slice(0, 10);

/**
 * Finished: TMDB status Ended or Canceled, and next_episode_to_air explicitly
 * null. Anything else is ongoing, including an omitted next episode.
 */
function isFinished(detail) {
  return ["ended", "canceled"].includes(lifecycleOf(detail?.status)) &&
    Object.hasOwn(detail, "next_episode_to_air") && detail.next_episode_to_air === null;
}

function seasonTTL(season, detail, now) {
  if (isFinished(detail)) return FINISHED_TTL;
  const date = today(now);
  const airing = detail.next_episode_to_air?.season_number === season.season_number ||
    season.episodes.some(episode => episode.air_date === null || episode.air_date > date);
  return airing ? AIRING_SEASON_TTL : SEASON_TTL;
}

// ---- TMDB transport --------------------------------------------------------

// A caller may shorten the timeout to what is left of its request, never extend it.
const capTimeout = (limit, requested) => (Number.isFinite(requested) ? Math.max(1, Math.min(limit, Math.floor(requested))) : limit);

async function discard(response) {
  try {
    await response?.body?.cancel();
  } catch {
    // The response is already being rejected; a failed cancel changes nothing.
  }
}

/**
 * TMDB client for Show Detail. Every failure is a new UpstreamError with a
 * fixed message, so no URL (and no key) can reach an error message or cause.
 */
function createTMDBDetail({apiKey, fetchImpl = globalThis.fetch}) {
  // `suffix` and `params` are fixed strings or built from validated numbers.
  async function get(showID, suffix, params, maxBytes, timeoutMs) {
    if (!apiKey || !Number.isSafeInteger(showID) || showID < 1 || showID > MAX_SHOW_ID) {
      throw new UpstreamError("Detail provider unavailable");
    }
    let response;
    try {
      const url = new URL("https://api.themoviedb.org/3/tv/" + showID + suffix);
      url.search = new URLSearchParams({...params, api_key: apiKey});
      response = await fetchImpl(url, {signal: AbortSignal.timeout(timeoutMs), redirect: "error"});
      if (response.status === 404) throw new UpstreamError("Detail provider has no such show", {notFound: true});
      if (response.status === 429) throw new UpstreamError("Detail provider throttled", {throttled: true});
      if (!response.ok || !response.body) throw new UpstreamError("Detail provider unavailable");
      if (Number(response.headers?.get("content-length")) > maxBytes) {
        throw new UpstreamError("Detail provider response too large", {tooLarge: true});
      }
      const chunks = [];
      let bytes = 0;
      for await (const chunk of response.body) {
        bytes += chunk.length;
        if (bytes > maxBytes) throw new UpstreamError("Detail provider response too large", {tooLarge: true});
        chunks.push(chunk);
      }
      response = null;
      return JSON.parse(Buffer.concat(chunks).toString("utf8"));
    } catch (error) {
      await discard(response);
      if (error instanceof UpstreamError) throw error;
      throw new UpstreamError("Detail provider unavailable");
    }
  }

  return {
    // `credits: false` leaves the cast out, for a show whose combined response
    // is over the byte cap.
    detail: ({showID, language, timeoutMs, credits = true}) => get(showID, "",
      {language, append_to_response: credits === false ? "watch/providers" : "watch/providers,credits"},
      DETAIL_UPSTREAM_BYTES, capTimeout(DETAIL_TIMEOUT_MS, timeoutMs)),
    // Streaming data only, for a finished show whose detail is still fresh.
    providers: ({showID, timeoutMs}) => get(showID, "/watch/providers", {},
      DETAIL_UPSTREAM_BYTES, capTimeout(DETAIL_TIMEOUT_MS, timeoutMs)),
    recommendations: ({showID, language, timeoutMs}) => get(showID, "/recommendations", {language, page: "1"},
      RECOMMENDATIONS_UPSTREAM_BYTES, capTimeout(DETAIL_TIMEOUT_MS, timeoutMs)),
    seasons({showID, seasonNumbers, language, timeoutMs}) {
      if (!Array.isArray(seasonNumbers) || !seasonNumbers.length || seasonNumbers.length > MAX_SEASONS_PER_REQUEST ||
          seasonNumbers.some(n => !Number.isSafeInteger(n) || n < 0 || n > MAX_SEASON_NUMBER)) {
        return Promise.reject(new UpstreamError("Detail provider unavailable"));
      }
      const append = [...seasonNumbers].sort((a, b) => a - b).map(n => "season/" + n).join(",");
      return get(showID, "", {language, append_to_response: append}, SEASONS_UPSTREAM_BYTES,
        capTimeout(SEASONS_TIMEOUT_MS, timeoutMs));
    },
  };
}


// ---- Cache entries ---------------------------------------------------------

const detailKey = (showID, language) => hash("detail:" + showID + ":" + language);
const seasonKey = (showID, n, language) => hash("season:" + showID + ":" + n + ":" + language);
// Streaming data is language-independent and holds every region.
const providersKey = showID => hash("providers:" + showID);
const recommendationsKey = (showID, language) => hash("recommendations:" + showID + ":" + language);

// Firestore returns Timestamps; freshly filled entries carry milliseconds.
const millis = value => (typeof value?.toMillis === "function" ? value.toMillis() :
  value instanceof Date ? value.getTime() : value);

function detailFields(detail, now) {
  const {next_episode_to_air: _next, "watch/providers": _providers, ...stored} = detail;
  const present = Object.hasOwn(detail, "next_episode_to_air");
  // Firestore cannot store `undefined`, so presence is recorded explicitly.
  if (present) stored.next_episode_to_air = detail.next_episode_to_air;
  const finished = isFinished(detail);
  return {v: ENTRY_VERSION, type: "detail", payload: stored, nextEpisodePresent: present, finished, fetchedAt: now,
    expiresAt: now + (finished ? FINISHED_TTL : DETAIL_TTL), purgeAt: now + (finished ? FINISHED_PURGE : PURGE_AFTER)};
}

// Providers purge 7 days past their fresh window (14 days for a finished show,
// 6 h + 7 days for an ongoing one), so they can be served stale like any entry.
function providersFields(providers, finished, now) {
  const expiresAt = now + (finished ? FINISHED_PROVIDERS_TTL : PROVIDERS_TTL);
  return {v: ENTRY_VERSION, type: "providers", payload: providers, finished, fetchedAt: now, expiresAt,
    purgeAt: expiresAt + STALE_GRACE};
}

function seasonFields(season, listing, detail, now) {
  const finished = isFinished(detail);
  return {v: ENTRY_VERSION, type: "season", payload: season, finished, detailEpisodeCount: listing.episode_count,
    detailAirDate: listing.air_date, fetchedAt: now, expiresAt: now + seasonTTL(season, detail, now),
    purgeAt: now + (finished ? FINISHED_PURGE : PURGE_AFTER)};
}

// The list sits in an object, because `usable` takes no other payload.
function recommendationsFields(results, now) {
  const expiresAt = now + (results.length ? RECOMMENDATIONS_TTL : NO_RECOMMENDATIONS_TTL);
  return {v: ENTRY_VERSION, type: "recommendations", payload: {results}, fetchedAt: now, expiresAt,
    purgeAt: expiresAt + STALE_GRACE};
}

const notFoundFields = now => ({v: ENTRY_VERSION, notFound: true, fetchedAt: now, expiresAt: now + NOT_FOUND_TTL,
  purgeAt: now + PURGE_AFTER});

function storedDetail(entry, providersEntry, showID) {
  const providers = providersEntry ? projectProvidersResponse(providersEntry.payload, showID) : {results: {}};
  const raw = {...entry.payload, "watch/providers": {results: providers.results}};
  if (entry.nextEpisodePresent === true) raw.next_episode_to_air = raw.next_episode_to_air ?? null;
  else delete raw.next_episode_to_air;
  return projectDetail(raw, showID);
}

const hasPayload = entry => entry?.v === ENTRY_VERSION && isObject(entry.payload) && Number.isFinite(entry.fetchedAt);
const usable = entry => entry?.v === ENTRY_VERSION && Number.isFinite(entry.fetchedAt) &&
  (entry.notFound === true || isObject(entry.payload));
// A finished entry fetched before the changes feed flagged its show is a miss.
// A finished entry counts as changed when the feed recorded a change after, or
// up to 6 hours before, its fetch (CDN lag). One fetched before the change is
// a miss at once. One fetched in the 6 hours after it stays usable until the
// margin has passed, then is a miss once: refetching inside the margin would
// still be inside it, so every request would otherwise miss for 6 hours.
const recentlyChanged = (entry, index) => entry?.finished === true && Number.isFinite(index?.changedAt) &&
  index.changedAt > entry.fetchedAt - CHANGE_MARGIN;
const unchanged = (entry, index, now) => !(recentlyChanged(entry, index) &&
  (index.changedAt > entry.fetchedAt || now >= index.changedAt + CHANGE_MARGIN));
// Fallback for a stalled changes feed: a finished entry whose checkedAt (the
// same rule the response uses) would be more than 7 days old is due. With the
// feed healthy, coverage keeps it vouched up to its 171-day expiry.
const vouched = (entry, index, coverage, now) => entry?.finished !== true ||
  now - checkedAtFor(entry, index, coverage, now) <= VOUCH_WINDOW;
const retryAfterSeconds = ms => (Number.isFinite(ms) ? Math.max(1, Math.ceil(ms / 1000)) : 60);

// Stale entries are served when TMDB fails or a limit refuses the miss: up to
// 7 days past their fresh window, and never past purgeAt. TTL deletion can lag a day, so
// both bounds are checked here.
function servableStale(entry, at) {
  if (!hasPayload(entry) || entry.fetchedAt > at || !Number.isFinite(entry.expiresAt)) return false;
  const purgeAt = millis(entry.purgeAt);
  return at <= entry.expiresAt + STALE_GRACE && at <= (Number.isFinite(purgeAt) ? purgeAt : entry.fetchedAt + PURGE_AFTER);
}

/**
 * The latest time the server can vouch for an entry: its fetchedAt, raised to
 * the changes feed's coverage for a finished show whose index records no change
 * since the fetch. Coverage must start at or before the fetch. Never later than
 * the response time `at`.
 */
function checkedAtFor(entry, index, coverage, at) {
  const fetched = entry.fetchedAt;
  if (entry.finished !== true || !index || !coverage) return fetched;
  if (recentlyChanged(entry, index)) return fetched;
  if (!(coverage.from <= fetched && coverage.through > fetched)) return fetched;
  return Math.max(fetched, Math.min(coverage.through, at));
}

// ---- Handler ---------------------------------------------------------------

// Why a claim failed, for the log: a name from this list, never Firestore's own
// message, which can hold document paths. The keys are gRPC status codes.
const CLAIM_FAILURES = new Map([[1, "cancelled"], [4, "deadlineExceeded"], [5, "notFound"],
  [7, "permissionDenied"], [8, "resourceExhausted"], [9, "failedPrecondition"], [10, "aborted"],
  [13, "internal"], [14, "unavailable"], [16, "unauthenticated"]]);

// `transactionEnded` is a transaction Firestore no longer accepts
// (googleapis/google-cloud-node issue 9890). It comes as INVALID_ARGUMENT, like
// a malformed request, so its message decides.
function claimFailure(error) {
  if (error?.code !== INVALID_ARGUMENT) return CLAIM_FAILURES.get(error?.code) ?? "unknown";
  return isTransientFirestoreError(error) || /invalid transaction/i.test(String(error.message)) ?
    "transactionEnded" : "invalidArgument";
}

const CACHE_RANK = {none: -1, hit: 0, miss: 1, stale: 2, notFound: 3};

/**
 * Claims the requested keys and fills the owned ones with one upstream call.
 * `companions` are claimed alongside any miss, without counting as one.
 * `fetchOwned(ownedKeys, knownEntries)` returns Map<key, fields> for every
 * owned key and throws on an upstream failure. Resolves to
 * `{entries, cache, index}`, where `index` is the show's change index document.
 * `fetchTimeoutMs` is the phase's upstream timeout: a claim is only attempted
 * while the request still has that long left, plus a margin.
 */
async function loadEntries(ctx, {requests, companions = [], fetchTimeoutMs}, fetchOwned) {
  const {store, now, sleep, log, kind} = ctx;
  // Set once a fill asked to claim again: if that second claim can't go
  // ahead in time, the request ends as the failed first fill would have.
  let previous = null;
  const giveUp = () => {
    if (previous) return serveStale(requests, previous.entries, previous.index, now());
    throw new ShowDetailError(503, UNAVAILABLE);
  };
  for (let attempt = 0; ; attempt++) {
    // Never claim (and so never spend budget or own a lease) when the fetch
    // could not finish inside the function timeout.
    if (ctx.deadline - now() < fetchTimeoutMs + PHASE_MARGIN_MS) return giveUp();
    let claim;
    try {
      claim = await store.claim({requests, companions, showID: ctx.showID, peerBucket: ctx.peerBucket,
        wideBucket: ctx.wideBucket, installBucket: ctx.installBucket, pool: ctx.pool, now: now()});
    } catch (error) {
      // Fail closed: without a working admission check, TMDB is not called.
      log.storeFailure({kind, operation: "claim", code: claimFailure(error)});
      throw new ShowDetailError(503, UNAVAILABLE);
    }
    if (claim.state === "hit") return {entries: claim.entries, cache: "hit", index: claim.index};
    if (claim.state === "limited") {
      log.refused({kind, reason: claim.reason});
      // A refused miss still serves a stale copy when every key has one inside
      // its stale window, as a TMDB failure would. Otherwise it is a 429.
      if (claim.entries) {
        try {
          const stale = serveStale(requests, claim.entries, claim.index, now());
          // This answer exists because THIS caller's limits refused the miss:
          // requests waiting on it must not take it (see the handler's shared()).
          ctx.servedOnRefusal = true;
          return {...stale, refusedMs: claim.retryAfterMs};
        } catch (error) {
          if (!(error instanceof ShowDetailError)) throw error;
        }
      }
      throw new ShowDetailError(429, LIMITED, retryAfterSeconds(claim.retryAfterMs));
    }
    if (claim.state === "unavailable") return serveStale(requests, claim.entries, claim.index, now());
    if (claim.state === "owner") {
      let filled;
      try {
        filled = await fetchOwned(claim.owned, claim.entries);
        if (!claim.owned.every(key => filled.has(key))) throw new Error("Incomplete fill");
      } catch (error) {
        if (error instanceof ClaimAgain && !previous) {
          // The fill wants a second upstream call. It goes through a claim of
          // its own, so the budgets count it and a limit can refuse it.
          previous = claim;
          try {
            await store.release({token: claim.token, keys: claim.owned, now: now()});
            continue;
          } catch {
            // Our own lease would make the next claim wait until it expires.
            log.storeFailure({kind, operation: "release"});
            return serveStale(requests, claim.entries, claim.index, now());
          }
        }
        if (error?.throttled === true) {
          try {
            await store.tripBreaker({now: now()});
          } catch {
            log.storeFailure({kind, operation: "breaker"});
          }
        }
        try {
          await store.fail({token: claim.token, keys: claim.owned, now: now()});
        } catch {
          // The lease expires on its own; waiters then claim again.
          log.storeFailure({kind, operation: "release"});
        }
        return serveStale(requests, claim.entries, claim.index, now());
      }
      const writes = [];
      const oversize = [];
      for (const key of claim.owned) {
        const fields = filled.get(key);
        if (Buffer.byteLength(JSON.stringify(fields)) < MAX_DOCUMENT_BYTES) writes.push({key, fields});
        else oversize.push(key);
      }
      if (writes.length) {
        try {
          await store.finish({token: claim.token, writes, now: now(), index: indexUpdate(ctx, writes)});
        } catch {
          // Only here, after an admitted fetch, may the result be served uncached.
          log.storeFailure({kind, operation: "write"});
          // The fetch worked, so release without a backoff and let waiters retry.
          try {
            await store.release({token: claim.token, keys: writes.map(write => write.key), now: now()});
          } catch {
            log.storeFailure({kind, operation: "release"});
          }
        }
      }
      if (oversize.length) {
        try {
          await store.fail({token: claim.token, keys: oversize, now: now()});
        } catch {
          log.storeFailure({kind, operation: "release"});
        }
      }
      const entries = new Map(claim.entries);
      for (const [key, fields] of filled) entries.set(key, fields);
      const notFound = [...filled.values()].some(fields => fields.notFound);
      return {entries, cache: notFound ? "notFound" : "miss", index: claim.index};
    }
    if (claim.state !== "wait") throw new ShowDetailError(503, UNAVAILABLE);
    if (attempt >= WAIT_MS.length || now() + WAIT_MS[attempt] > ctx.deadline) return giveUp();
    await sleep(WAIT_MS[attempt]);
  }
}

// The change index lists each finished show's cached seasons and languages, so
// the catalog job can flag them from TMDB's changes feed.
function indexUpdate(ctx, writes) {
  const finished = writes.filter(write => write.fields.finished === true);
  if (!finished.length) return undefined;
  return {
    showID: ctx.showID,
    languages: [ctx.language],
    seasons: finished.filter(write => write.fields.type === "season").map(write => write.fields.payload.season_number),
    purgeAt: Math.max(...finished.map(write => write.fields.purgeAt)),
  };
}

// Serves every requested key that is still current or inside its stale
// window, or throws a 503. `staleKeys` lists the keys served past their fresh
// window, so only those report checkedAt = fetchedAt.
function serveStale(requests, entries, index, at) {
  const result = new Map();
  const staleKeys = new Set();
  for (const {key, fresh} of requests) {
    const entry = entries?.get(key);
    const current = entry?.expiresAt > at && usable(entry) && fresh(entry, at, index);
    if (!current && !servableStale(entry, at)) throw new ShowDetailError(503, UNAVAILABLE);
    if (!current) staleKeys.add(key);
    result.set(key, entry);
  }
  return {entries: result, cache: "stale", index, staleKeys};
}

/**
 * Loads the detail entry and, for a detail request, the providers entry. A
 * detail miss makes one combined call and also refreshes providers. When only
 * the providers entry is due, one `/watch/providers` call and no detail call.
 * When the combined call is over the byte cap, the miss is claimed again and
 * fetched once more without credits, so the detail is cached with no cast.
 * That costs two upstream calls each time such a show's entry refreshes.
 */
async function loadShow(ctx, {showID, language}, withProviders, coverage) {
  const dKey = detailKey(showID, language);
  const pKey = providersKey(showID);
  let credits = true;
  const requests = [{key: dKey, fresh: (entry, at, index) => usable(entry) && unchanged(entry, index, at) &&
    vouched(entry, index, coverage, at)}];
  if (withProviders) requests.push({key: pKey, fresh: usable});
  const loaded = await loadEntries(ctx, {requests, companions: [pKey], fetchTimeoutMs: DETAIL_TIMEOUT_MS},
    async (owned, known) => {
      const at = ctx.now();
      const timeoutMs = ctx.deadline - at;
      try {
        if (owned.includes(dKey)) {
          let raw;
          try {
            raw = await ctx.tmdb.detail({showID, language, timeoutMs, credits});
          } catch (error) {
            // Only the byte cap: a timeout, 429 or 5xx is not the cast's doing.
            if (!(credits && error instanceof UpstreamError && error.tooLarge)) throw error;
            credits = false;
            ctx.log.creditsFallback({showID});
            throw new ClaimAgain("Detail without credits");
          }
          const detail = projectDetail(raw, showID);
          const filled = new Map([[dKey, detailFields(detail, at)]]);
          if (owned.includes(pKey)) {
            filled.set(pKey, providersFields({id: showID, results: detail["watch/providers"].results},
              isFinished(detail), at));
          }
          return filled;
        }
        const detailEntry = known.get(dKey);
        // A show TMDB doesn't have has no streaming data either.
        if (detailEntry?.notFound === true) return new Map([[pKey, notFoundFields(at)]]);
        const providers = projectProvidersResponse(await ctx.tmdb.providers({showID, timeoutMs}), showID);
        return new Map([[pKey, providersFields(providers, detailEntry?.finished === true, at)]]);
      } catch (error) {
        if (error instanceof UpstreamError && error.notFound) return new Map(owned.map(key => [key, notFoundFields(at)]));
        throw error;
      }
    });
  const detailEntry = loaded.entries.get(dKey);
  const providersEntry = withProviders ? loaded.entries.get(pKey) : null;
  if (detailEntry?.notFound === true || providersEntry?.notFound === true) return {notFound: true, cache: "notFound"};
  // `detailStale` only when the detail itself was served past its fresh
  // window; a stale providers entry alone leaves the detail's checkedAt alone.
  return {detail: storedDetail(detailEntry, providersEntry, showID), detailEntry, providersEntry,
    cache: loaded.cache, index: loaded.index, stale: loaded.cache === "stale",
    detailStale: loaded.staleKeys?.has(dKey) === true, refusedMs: loaded.refusedMs};
}

// A failed read leaves checkedAt at fetchedAt for this request. Through
// `vouched`, that also makes a finished entry fetched more than 7 days ago a
// miss for this request (it is refetched, or served stale if TMDB fails).
async function readCoverage(ctx) {
  try {
    return await ctx.store.readCoverage({now: ctx.now()});
  } catch {
    ctx.log.storeFailure({kind: ctx.kind, operation: "coverage"});
    return null;
  }
}

const iso = ms => new Date(ms).toISOString();

// Ordering invariant: coverage is read BEFORE any claim reads the change index.
// The job commits a page's changedAt before the checkpoint that extends
// coverage over that page. So coverage read first can only vouch for days
// whose changedAt writes the later index read already sees. Reading coverage
// after the index could pair an index from before a change with coverage from
// after it. A cached (older) coverage value only vouches for less: safe.
// CONTROL is deliberately not read inside the claim transaction.
async function serveDetail(ctx, input) {
  const coverage = await readCoverage(ctx);
  const loaded = await loadShow(ctx, input, true, coverage);
  ctx.cache = loaded.cache;
  if (loaded.notFound) throw new ShowDetailError(404, "Show not found");
  const {detailEntry, providersEntry} = loaded;
  const checkedAt = loaded.detailStale ? detailEntry.fetchedAt :
    checkedAtFor(detailEntry, loaded.index, coverage, ctx.now());
  return {schemaVersion: 1, fetchedAt: iso(detailEntry.fetchedAt), checkedAt: iso(checkedAt),
    providersFetchedAt: iso(providersEntry.fetchedAt), stale: loaded.stale, payload: forRegion(loaded.detail, input.region)};
}

async function serveSeasons(ctx, input) {
  const {showID, seasonNumbers, language} = input;
  // Read before either claim; see the ordering invariant above serveDetail.
  const coverage = await readCoverage(ctx);
  // The detail decides which seasons exist. It costs a miss of its own when
  // it is not already cached.
  const loaded = await loadShow(ctx, input, false, coverage);
  // A refused detail phase ends a seasons request with the refusal, as before
  // stale copies were served on refusal: no season miss is claimed against a
  // stale listing, and the refusal is logged once. The log says "none".
  if (loaded.refusedMs !== undefined) {
    throw new ShowDetailError(429, LIMITED, retryAfterSeconds(loaded.refusedMs));
  }
  // A detail hit alone is not this request's outcome: if the seasons phase has
  // no fresh or stale copy to serve, the log says "none". A detail miss or
  // stale still counts.
  ctx.cache = loaded.cache === "hit" ? "none" : loaded.cache;
  if (loaded.notFound) throw new ShowDetailError(404, "Show not found");
  const listings = new Map(loaded.detail.seasons.map(season => [season.season_number, season]));
  if (seasonNumbers.some(n => !listings.has(n))) {
    // A stale listing may predate the season: unavailable, not missing.
    if (loaded.detailStale) throw new ShowDetailError(503, UNAVAILABLE);
    ctx.cache = "notFound";
    throw new ShowDetailError(404, "Season not found");
  }

  const keyed = seasonNumbers.map(n => ({n, key: seasonKey(showID, n, language), listing: listings.get(n)}));
  const requests = keyed.map(({key, listing}) => ({key, fresh: (entry, at, index) => usable(entry) &&
    unchanged(entry, index, at) && vouched(entry, index, coverage, at) &&
    (entry.notFound === true ||
      (entry.detailEpisodeCount === listing.episode_count && entry.detailAirDate === listing.air_date))}));
  const {entries, cache, index, staleKeys} = await loadEntries(ctx, {requests, fetchTimeoutMs: SEASONS_TIMEOUT_MS}, async owned => {
    const wanted = keyed.filter(({key}) => owned.includes(key));
    const at = ctx.now();
    let seasons;
    try {
      seasons = projectSeasons(await ctx.tmdb.seasons({showID, seasonNumbers: wanted.map(w => w.n), language,
        timeoutMs: ctx.deadline - at}), showID, wanted.map(w => w.n),
        new Map(wanted.map(({n, listing}) => [n, listing.id])));
    } catch (error) {
      if (error instanceof UpstreamError && error.notFound) return new Map(wanted.map(({key}) => [key, notFoundFields(at)]));
      throw error;
    }
    return new Map(wanted.map(({n, key, listing}) => [key, seasonFields(seasons.get(n), listing, loaded.detail, at)]));
  });
  if (CACHE_RANK[cache] > CACHE_RANK[ctx.cache]) ctx.cache = cache;
  const payload = {};
  const served = [];
  for (const {n, key} of keyed) {
    const entry = entries.get(key);
    if (entry?.notFound === true) {
      ctx.cache = "notFound";
      throw new ShowDetailError(404, "Season not found");
    }
    // Re-project on every read, as Search does for its matches.
    // The listing id also fills seasons cached before the fetch-time fill.
    payload["season/" + n] = projectSeason(entry.payload, showID, n, listings.get(n).id);
    served.push({key, entry});
  }
  const stale = cache === "stale";
  const at = ctx.now();
  // The oldest season decides: no season is vouched for past its own check.
  // A season served past its fresh window is vouched for only to its fetch.
  const fetchedAt = Math.min(...served.map(({entry}) => entry.fetchedAt));
  const checkedAt = Math.min(...served.map(({key, entry}) => (staleKeys?.has(key) ? entry.fetchedAt :
    checkedAtFor(entry, index, coverage, at))));
  return {schemaVersion: 1, fetchedAt: iso(fetchedAt), checkedAt: iso(checkedAt), stale, payload};
}

/**
 * TMDB's recommendations for a show as Search's cards: the shows in our
 * catalog first, TMDB's order inside each group. The list is cached; what our
 * catalog says about each show is read for every answer, as in Search. Shows
 * we don't have get no caption, and aren't queued for the catalog.
 */
async function serveRecommendations(ctx, {showID, language}) {
  const key = recommendationsKey(showID, language);
  const fresh = entry => usable(entry) && (entry.notFound === true || Array.isArray(entry.payload.results));
  const loaded = await loadEntries(ctx, {requests: [{key, fresh}], fetchTimeoutMs: DETAIL_TIMEOUT_MS}, async () => {
    const at = ctx.now();
    try {
      const raw = await ctx.tmdb.recommendations({showID, language, timeoutMs: ctx.deadline - at});
      return new Map([[key, recommendationsFields(projectRecommendations(raw, showID), at)]]);
    } catch (error) {
      if (error instanceof UpstreamError && error.notFound) return new Map([[key, notFoundFields(at)]]);
      throw error;
    }
  });
  ctx.cache = loaded.cache;
  const entry = loaded.entries.get(key);
  if (entry.notFound === true) {
    ctx.cache = "notFound";
    throw new ShowDetailError(404, "Show not found");
  }
  // Re-project on every read, as Search does for its matches.
  const matches = entry.payload.results.map(matchCard);
  let rows;
  try {
    rows = await ctx.store.readShows(matches.map(match => match.showID));
  } catch {
    // Without the catalog every caption would be missing: no answer instead.
    ctx.log.storeFailure({kind: ctx.kind, operation: "catalog"});
    throw new ShowDetailError(503, UNAVAILABLE);
  }
  const publishedAt = iso(ctx.now());
  const cards = catalogCards(matches, rows, publishedAt);
  const ours = matches.map((match, i) => inCatalog(match, rows[i]));
  return {schemaVersion: 1, publishedAt, stale: loaded.cache === "stale",
    cards: [...cards.filter((_, i) => ours[i]), ...cards.filter((_, i) => !ours[i])]};
}

const SERVE = {detail: serveDetail, seasons: serveSeasons, recommendations: serveRecommendations};

const noop = () => {};
// A request joins an identical one in flight only while that one is younger
// than this; an older one is probably stuck, so a new request runs on its own.
const JOIN_WINDOW_MS = 15_000;

/**
 * HTTPS handler. `log.info({kind, cache, status})` runs once per request the
 * guard let through (refusals are counted by the guard's aggregated stats);
 * `log.refused({kind, reason})` when a limit or the breaker refuses a
 * miss; `log.storeFailure({kind, operation})` when a best-effort
 * store write or read fails, and with a `code` from claimFailure when a claim
 * fails, which ends the request with a 503. None of them receive IDs, bodies, peers,
 * addresses or errors. The one exception is `log.creditsFallback({showID})`,
 * each time a show's detail with credits is over the byte cap and is fetched
 * again without them, so once per refresh of that show: the TMDB show ID
 * only, so the show can be looked at.
 * `cache` is "memory" for an answer from the in-memory cache and "shared" for
 * one shared with an identical request in flight.
 *
 * `guard` is request-guard.js's guard(req) with guard.admit() and is
 * required: steps 1-5 run before the body is parsed; step 6 (admit) runs only
 * for a request that will reach Firestore. Recommendations use a cap of their
 * own there, not the one for show pages. `cache`
 * (memory-cache.js) is optional; without one every request reaches Firestore.
 * Only 200 responses with `stale: false` are cached. Identical requests (same parsed input)
 * arriving while one is in flight on this instance wait for it and share its
 * answer, so they cost one Firestore claim between them. Two outcomes are not
 * shared, because they come from the first caller's own limits: a 429, and a
 * stale copy served because a limit refused its miss. A waiting request then
 * makes its own attempt, under its own limits. Only an in-flight request
 * younger than 15 s is joined; an older one is left to settle on its own.
 */
function createShowDetailHandler({store, tmdb, guard, cache = null, now = Date.now, sleep = sleepFor, log = {}}) {
  if (typeof guard !== "function" || typeof guard.admit !== "function") {
    throw new TypeError("createShowDetailHandler needs a request guard with admit()");
  }
  if (cache !== null && (typeof cache?.get !== "function" || typeof cache?.set !== "function")) {
    throw new TypeError("cache must be a memory cache or null");
  }
  const logger = {info: log.info ?? noop, refused: log.refused ?? noop, storeFailure: log.storeFailure ?? noop,
    creditsFallback: log.creditsFallback ?? noop};
  // Parsed-input key -> promise of the response body, while one is computed.
  const inflight = new Map();

  // The Firestore path for one request: step 6, then the claims.
  async function load(ctx, decision, req, input, key) {
    const capacity = guard.admit(input.kind === "recommendations" ? "recommendations" : "instance");
    if (!capacity?.ok) {
      ctx.refused = true;
      throw new ShowDetailError(capacity?.status ?? 429, capacity?.body?.error ?? LIMITED, capacity?.retryAfterSeconds);
    }
    // Only the X-Forwarded-For entry Google's front end appends is trusted;
    // see client-peer.js. IPv6 callers are limited by their /64 and by the
    // /48 around it. The guard already worked out the network.
    const peer = decision.peer ?? clientPeer(req);
    ctx.peerBucket = hash(peer?.network ?? "unknown-peer").slice(0, 3);
    const wide = wideNetwork(peer?.network);
    ctx.wideBucket = wide ? hash(wide).slice(0, 3) : null;
    const verified = typeof decision.installKey === "string";
    ctx.installBucket = verified ? hash("install:" + decision.installKey).slice(0, 3) : null;
    // A caller without a verified uid (monitor mode) has its own pool,
    // whatever its token claims.
    ctx.pool = !verified ? "unverified" : decision.newInstall === true ? "new" : "established";
    ctx.deadline = now() + REQUEST_BUDGET_MS;
    const body = await SERVE[input.kind](ctx, input);
    if (cache && isCacheable(input.kind, 200, body)) cache.set(key, body, jsonBytes(body), now());
    return {body, refused: ctx.servedOnRefusal === true};
  }

  // Leads a computation others may join, or joins the one in flight.
  async function shared(ctx, decision, req, input, key) {
    const running = inflight.get(key);
    if (running && now() - running.startedAt < JOIN_WINDOW_MS && now() >= running.startedAt) {
      try {
        const result = await running.promise;
        if (!result.refused) {
          ctx.cache = "shared";
          return result.body;
        }
      } catch (error) {
        if (!(error instanceof ShowDetailError && error.status === 429)) throw error;
      }
      // The leader was refused under its own limits: try under ours.
      return (await load(ctx, decision, req, input, key)).body;
    }
    // Too old to join (or nothing running): run on our own. A stale entry is
    // left in place until it settles, so it is never orphaned twice.
    if (running) return (await load(ctx, decision, req, input, key)).body;
    const promise = load(ctx, decision, req, input, key);
    inflight.set(key, {promise, startedAt: now()});
    try {
      return (await promise).body;
    } finally {
      if (inflight.get(key)?.promise === promise) inflight.delete(key);
    }
  }

  return async function showDetail(req, res) {
    res.set("Cache-Control", "no-store");
    const ctx = {store, tmdb, now, sleep, log: logger, kind: "invalid", cache: "none", refused: false};
    let status = 200;
    try {
      checkEnvelope(req);
      const decision = await guard(req);
      if (!decision?.ok) {
        ctx.refused = true;
        status = decision?.status ?? 503;
        if (status === 429 && decision.retryAfterSeconds) res.set("Retry-After", String(decision.retryAfterSeconds));
        res.status(status).json(decision?.body ?? {error: UNAVAILABLE});
      } else {
        const input = parseRequest(req);
        ctx.kind = input.kind;
        ctx.showID = input.showID;
        ctx.language = input.language;
        const key = cacheKey(input);
        const cached = cache ? cache.get(key, now()) : undefined;
        if (cached !== undefined) {
          ctx.cache = "memory";
          res.status(200).json(cached);
        } else {
          res.status(200).json(await shared(ctx, decision, req, input, key));
        }
      }
    } catch (error) {
      status = error instanceof ShowDetailError ? error.status : 503;
      if (status === 405) res.set("Allow", "POST");
      if (status === 429) res.set("Retry-After", String(error.retryAfterSeconds ?? 60));
      res.status(status).json({error: error instanceof ShowDetailError ? error.message : UNAVAILABLE});
    }
    if (!ctx.refused) logger.info({kind: ctx.kind, cache: ctx.cache, status});
  };
}

module.exports = {
  createShowDetailHandler, createTMDBDetail, parseRequest, projectDetail, projectSeason, projectSeasons,
  projectProvidersResponse, projectRecommendations, forRegion, isFinished, checkedAtFor, detailKey, seasonKey,
  providersKey, recommendationsKey,
  ShowDetailError, UpstreamError,
  limits: {MAX_BODY_BYTES, DETAIL_UPSTREAM_BYTES, SEASONS_UPSTREAM_BYTES, RECOMMENDATIONS_UPSTREAM_BYTES,
    MAX_DOCUMENT_BYTES, STALE_GRACE, PURGE_AFTER, DETAIL_TTL, SEASON_TTL, AIRING_SEASON_TTL, PROVIDERS_TTL, FINISHED_TTL, FINISHED_PURGE,
    FINISHED_PROVIDERS_TTL, NOT_FOUND_TTL, RECOMMENDATIONS_TTL, NO_RECOMMENDATIONS_TTL},
  CHANGE_MARGIN,
  VOUCH_WINDOW,
  timing: {DETAIL_TIMEOUT_MS, SEASONS_TIMEOUT_MS, PHASE_MARGIN_MS, REQUEST_BUDGET_MS, WAIT_MS},
};

// All TMDB traffic for one scheduled run passes through this budget: the
// default, and the most a caller may ask for. Each project's number is in
// catalog-projects.js.
const DEFAULT_REQUESTS = 100;
const MAX_REQUESTS = 200;
// Show and season bodies are read as a stream and capped by decompressed
// bytes: Content-Length is the compressed size. One show or season keeps the
// original timeout and a generous cap; a batch of appended seasons gets a
// longer timeout and a cap that splits it when exceeded.
const SEASON_TIMEOUT_MS = 12000;
const SEASON_BATCH_TIMEOUT_MS = 30000;
const SEASON_BATCH_MAX_BYTES = 8 * 1024 * 1024;
const RESPONSE_MAX_BYTES = 64 * 1024 * 1024;
// One page of TMDB's change list is at most 100 rows of {id, adult}: a few
// kilobytes. Anything near this cap is not a change list.
const CHANGE_LIST_MAX_BYTES = 2 * 1024 * 1024;
// TMDB's append_to_response limit.
const SEASON_BATCH_MAX_SEASONS = 20;
const COSMETIC_KEYS = new Set([
  "poster", "posters", "poster_path", "backdrop", "backdrops", "backdrop_path",
  "images", "overview", "tagline", "name", "original_name",
]);

function positiveID(id) {
  if (!Number.isSafeInteger(id) || id <= 0) throw new Error("Invalid TMDB ID");
  return id;
}

// Coded failures carry a fixed message and no cause: never a URL (which holds
// the key) or any part of the response.
function batchError(code, message) {
  const error = new Error(message);
  error.code = code;
  return error;
}

const timedOut = error => ["TimeoutError", "AbortError"].includes(error?.name);

// A failed fetch or body read, without the original error and its text.
function transportError(error, batch) {
  if (timedOut(error)) {
    return batch ? batchError("SEASON_BATCH_TIMEOUT", "TMDB season batch timed out") :
      batchError("TMDB_TIMEOUT", "TMDB request timed out");
  }
  return batchError("TMDB_TRANSPORT", "TMDB request failed");
}

// Fixed codes and messages for a streamed read, by kind of request.
const SINGLE_READ = {tooLarge: ["TMDB_RESPONSE_TOO_LARGE", "TMDB response too large"],
  malformed: ["TMDB_RESPONSE_MALFORMED", "Malformed TMDB response"], batch: false};
const BATCH_READ = {tooLarge: ["SEASON_BATCH_TOO_LARGE", "TMDB season batch too large"],
  malformed: ["SEASON_BATCH_MALFORMED", "Malformed TMDB season batch"], batch: true};

const isObject = value => value !== null && typeof value === "object" && !Array.isArray(value);

// An appended key that is absent, null, not an object, or a TMDB error stub
// ({success: false, status_code, status_message}) is missing, not wrong.
function appendedSeason(raw) {
  if (!isObject(raw) || raw.success === false || Object.hasOwn(raw, "status_code")) return null;
  return raw;
}

// Appended season/<n> objects can lack a usable id. Only the same response's
// own seasons[] row may fill it; a valid id on the season itself wins. A
// season whose id can't be resolved is treated as missing (null), so it is
// requested on its own, where TMDB returns the season's own id.
function withSeasonID(season, rows, number) {
  if (Number.isSafeInteger(season.id) && season.id > 0) return season;
  const matches = Array.isArray(rows) ? rows.filter(row => row?.season_number === number) : [];
  const id = matches.length === 1 ? matches[0].id : null;
  return Number.isSafeInteger(id) && id > 0 ? {...season, id} : null;
}

async function cancelBody(body) {
  try {
    await body?.cancel();
  } catch {
    // The response is already rejected; a failed cancel changes nothing.
  }
}

// Reads at most maxBytes of decompressed body, stopping as soon as it is exceeded.
async function readLimitedJSON(response, maxBytes, kind) {
  const body = response.body;
  if (!body || typeof body[Symbol.asyncIterator] !== "function") throw batchError(...kind.malformed);
  const chunks = [];
  let bytes = 0;
  let tooLarge = false;
  try {
    for await (const chunk of body) {
      bytes += chunk.byteLength;
      if (bytes > maxBytes) {
        tooLarge = true;
        break;
      }
      chunks.push(chunk);
    }
  } catch (error) {
    await cancelBody(body);
    throw transportError(error, kind.batch);
  }
  if (tooLarge) {
    await cancelBody(body);
    throw batchError(...kind.tooLarge);
  }
  let data;
  try {
    data = JSON.parse(Buffer.concat(chunks).toString("utf8"));
  } catch {
    throw batchError(...kind.malformed);
  }
  return {data, bytes};
}
const readJSON = response => Promise.resolve().then(() => response.json()).catch(error => {
  if (error instanceof SyntaxError) throw error;
  throw transportError(error, false);
});
const readSingle = response => readLimitedJSON(response, RESPONSE_MAX_BYTES, SINGLE_READ)
  .then(result => result.data);

// Errors from TMDB itself (an HTTP status) or from reaching it (a timeout, a
// failed or oversized body) are tagged, so a refresh failure is only labelled
// HTTP_<status> when TMDB really answered with that status.
function fromTMDB(error) {
  if (error && typeof error === "object") error.source = "tmdb";
  return error;
}

// The list's cache headers, for measurement only. Age is whole seconds and
// Date an HTTP date; anything else is recorded as null.
const HTTP_DATE = /^(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun), \d{2} (?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) \d{4} \d{2}:\d{2}:\d{2} GMT$/;
function header(response, name) {
  try {
    const value = response?.headers?.get?.(name);
    return typeof value === "string" ? value.trim() : null;
  } catch {
    return null;
  }
}
function listMeta(response) {
  const age = header(response, "age");
  const date = header(response, "date");
  const ageSeconds = age !== null && /^\d{1,10}$/.test(age) ? Number(age) : null;
  let iso = null;
  if (date !== null && HTTP_DATE.test(date)) {
    const parsed = new Date(date);
    // Strict: the date must survive a round trip, so 31 Feb is refused.
    if (Number.isFinite(parsed.getTime()) && parsed.toUTCString() === date) iso = parsed.toISOString();
  }
  return {age: Number.isSafeInteger(ageSeconds) ? ageSeconds : null, date: iso};
}

function classifyChanges(data) {
  // A missing or truncated history cannot establish an exclusively cosmetic edit.
  const uncertain = historyOutcome => ({relevant: true, changedAt: null, historyOutcome});
  if (!Array.isArray(data?.changes)) return uncertain("malformed");
  if (data.total_pages > 1) return uncertain("incomplete");
  if (!data.changes.length) return uncertain("empty");
  const relevant = data.changes.filter(change => !COSMETIC_KEYS.has(change?.key));
  if (!relevant.length) return {relevant: false, changedAt: null, historyOutcome: "cosmetic"};
  let latest = -Infinity;
  const affected = new Set();
  let completeScope = true;
  for (const group of relevant) {
    if (!Array.isArray(group?.items) || !group.items.length) {
      return uncertain("malformed");
    }
    for (const item of group.items) {
      if (!["status", "in_production"].includes(group.key)) {
        // Only explicit regular-season identities narrow the refresh. Do not
        // infer a season from an episode ID, array index or an opaque history key.
        const values = [item?.value, item?.original_value].filter(value => value != null);
        if (!["season", "episode"].includes(group.key) || !values.length ||
            values.some(value => !Number.isSafeInteger(value.season_number) || value.season_number < 1)) completeScope = false;
        else for (const value of values) affected.add(value.season_number);
      }
      // TMDB timestamps can have a space before the UTC suffix.
      const time = typeof item?.time === "string" ?
        Date.parse(item.time.replace(" ", "T").replace(/ UTC$/, "Z")) : NaN;
      if (!Number.isFinite(time)) return uncertain("malformed");
      latest = Math.max(latest, time);
    }
  }
  return {relevant: true, changedAt: new Date(latest).toISOString(),
    historyOutcome: completeScope ? "scoped" : "unscoped",
    ...(completeScope ? {affectedSeasons: [...affected].sort((a, b) => a - b)} : {})};
}

// `onThrottled` is called once, when TMDB first answers 429. It is awaited, and
// must not throw.
function createCatalogSource({apiKey, language = "en-US", fetchImpl = globalThis.fetch,
  requestLimit = DEFAULT_REQUESTS, beforeRequest, afterRequest, onThrottled}) {
  if (!apiKey || typeof apiKey !== "string") throw new Error("TMDB_API_KEY is missing");
  if (!Number.isInteger(requestLimit) || requestLimit < 0 || requestLimit > MAX_REQUESTS) {
    throw new Error("Invalid catalog request budget");
  }
  let requests = 0;
  let throttled = false;
  let changeListMeta = {age: null, date: null};

  // `read` turns an OK response into data. The default is the original JSON
  // read, kept for histories and rankings; their callers still see a
  // SyntaxError for malformed JSON.
  async function get(path, params = {}, {timeoutMs = SEASON_TIMEOUT_MS, read = readJSON, batch = false} = {}) {
    if (throttled || requests >= requestLimit) throw new Error("TMDB request budget unavailable");
    const url = new URL(`https://api.themoviedb.org/3${path}`);
    for (const [key, value] of Object.entries(params)) url.searchParams.set(key, String(value));
    url.searchParams.set("api_key", apiKey);
    if (beforeRequest) await beforeRequest();
    requests++;
    let response;
    try {
      response = await fetchImpl(url, {signal: AbortSignal.timeout(timeoutMs), redirect: "error"});
    } catch (error) {
      throw fromTMDB(transportError(error, batch));
    } finally {
      if (afterRequest) await afterRequest();
    }
    if (response.status === 429 && !throttled) {
      throttled = true;
      if (onThrottled) await onThrottled();
    }
    if (!response.ok) {
      await cancelBody(response.body);
      const error = new Error(`TMDB returned HTTP ${response.status}`);
      error.status = response.status;
      throw fromTMDB(error);
    }
    try {
      return await read(response);
    } catch (error) {
      // Coded read failures (timeouts, oversized or unreadable bodies) are
      // ours. A raw SyntaxError keeps its original shape for its callers.
      if (typeof error?.code === "string") fromTMDB(error);
      throw error;
    }
  }

  // One request for a show together with up to 20 of its regular seasons.
  // Returns the show, each requested number mapped to its season object, or
  // null when TMDB left it out, and the decompressed size of the response.
  async function showWithSeasons(id, numbers) {
    positiveID(id);
    if (!Array.isArray(numbers) || numbers.length > SEASON_BATCH_MAX_SEASONS ||
        numbers.some(number => !Number.isSafeInteger(number) || number <= 0) ||
        new Set(numbers).size !== numbers.length) {
      // A local bug, never a TMDB fault: no message the campaign treats as invalid data.
      throw batchError("SEASON_BATCH_INVALID", "Season batch request rejected before sending");
    }
    const sorted = [...numbers].sort((a, b) => a - b);
    const {data, bytes} = await get(`/tv/${id}`,
      {language, ...(sorted.length ? {append_to_response: sorted.map(n => "season/" + n).join(",")} : {})},
      {timeoutMs: SEASON_BATCH_TIMEOUT_MS, batch: true,
        read: response => readLimitedJSON(response, SEASON_BATCH_MAX_BYTES, BATCH_READ)});
    if (!isObject(data) || data.id !== id) {
      throw batchError("SEASON_BATCH_MISMATCH", "TMDB season batch is for another show");
    }
    const found = new Map();
    for (const number of sorted) {
      const season = appendedSeason(data["season/" + number]);
      found.set(number, season && withSeasonID(season, data.seasons, number));
    }
    return {show: data, seasons: found, bytes};
  }

  // The same request for the seasons alone; it needs at least one.
  async function seasons(id, numbers) {
    positiveID(id);
    if (Array.isArray(numbers) && !numbers.length) {
      throw batchError("SEASON_BATCH_INVALID", "Season batch request rejected before sending");
    }
    const {seasons: found, bytes} = await showWithSeasons(id, numbers);
    return {seasons: found, bytes};
  }

  function dates({startDate, endDate}) {
    return {start_date: startDate, end_date: endDate};
  }
  async function discoverRanking() {
    const ids = new Set();
    const metadata = [];
    let complete = true;
    for (const path of ["/trending/tv/week", "/tv/popular"]) {
      const data = await get(path, {language, page: 1});
      if (!Array.isArray(data?.results)) throw new Error("Missing discovery results");
      for (const row of data.results) {
        if (!Number.isSafeInteger(row?.id) || row.id <= 0) {
          complete = false;
          continue;
        }
        if (ids.has(row.id)) continue;
        ids.add(row.id);
        if (ids.size <= 24) metadata.push({showID: row.id, name: row.name, overview: row.overview,
          posterPath: row.poster_path, backdropPath: row.backdrop_path,
          voteAverage: row.vote_average, voteCount: row.vote_count});
      }
    }
    return {ids: [...ids], complete, metadata};
  }
  // One page of TMDB's TV discovery for a genre, most popular first. A page
  // past the last one comes back with empty results, so it resolves to no IDs.
  async function discoverGenre(genreID, page) {
    if (!Number.isSafeInteger(genreID) || genreID <= 0) throw new Error("Invalid TMDB genre");
    if (!Number.isSafeInteger(page) || page <= 0) throw new Error("Invalid discovery page");
    const data = await get("/discover/tv", {with_genres: genreID, sort_by: "popularity.desc",
      include_adult: false, "vote_count.gte": 20, language, page});
    if (!Array.isArray(data?.results)) throw new Error("Missing genre discovery results");
    const ids = new Set();
    for (const row of data.results) {
      if (Number.isSafeInteger(row?.id) && row.id > 0) ids.add(row.id);
    }
    const totalPages = Number.isSafeInteger(data.total_pages) && data.total_pages > 0 ? data.total_pages : null;
    return {ids: [...ids], totalPages, page};
  }

  return {
    get remainingRequests() { return throttled ? 0 : requestLimit - requests; },
    get requestCount() { return requests; },
    // True once TMDB answered 429; the rest of the run's requests are refused.
    get throttled() { return throttled; },
    // The headers of the last change-list response; reset before each request,
    // so a failed request leaves both null.
    get lastChangeListMeta() { return {...changeListMeta}; },
    // Read with a size cap: a page over it fails as TMDB_RESPONSE_TOO_LARGE and
    // unreadable JSON as TMDB_RESPONSE_MALFORMED.
    async listChanges(window) {
      changeListMeta = {age: null, date: null};
      return get("/tv/changes", {...dates(window), page: window.page ?? 1}, {read: async response => {
        changeListMeta = listMeta(response);
        return (await readLimitedJSON(response, CHANGE_LIST_MAX_BYTES, SINGLE_READ)).data;
      }});
    },
    async changes(id, window) {
      return classifyChanges(await get(`/tv/${positiveID(id)}/changes`, dates(window)));
    },
    discoverRanking,
    discoverGenre,
    async discover() { return (await discoverRanking()).ids; },
    show(id) { return get(`/tv/${positiveID(id)}`, {language}, {read: readSingle}); },
    season(id, number) {
      return get(`/tv/${positiveID(id)}/season/${positiveID(number)}`, {language}, {read: readSingle});
    },
    seasons,
    showWithSeasons,
  };
}

module.exports = {createCatalogSource, MAX_REQUESTS, SEASON_TIMEOUT_MS, SEASON_BATCH_TIMEOUT_MS, SEASON_BATCH_MAX_BYTES,
  SEASON_BATCH_MAX_SEASONS, RESPONSE_MAX_BYTES, CHANGE_LIST_MAX_BYTES};

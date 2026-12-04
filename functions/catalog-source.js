// All TMDB traffic for one scheduled run passes through this budget.
const MAX_REQUESTS = 100;
const COSMETIC_KEYS = new Set([
  "poster", "posters", "poster_path", "backdrop", "backdrops", "backdrop_path",
  "images", "overview", "tagline", "name", "original_name",
]);

function positiveID(id) {
  if (!Number.isSafeInteger(id) || id <= 0) throw new Error("Invalid TMDB ID");
  return id;
}

function classifyChanges(data) {
  // A missing or truncated history cannot establish an exclusively cosmetic edit.
  if (!Array.isArray(data?.changes) || !data.changes.length || data.total_pages > 1) {
    return {relevant: true, changedAt: null};
  }
  const relevant = data.changes.filter(change => !COSMETIC_KEYS.has(change?.key));
  if (!relevant.length) return {relevant: false, changedAt: null};
  let latest = -Infinity;
  for (const group of relevant) {
    if (!Array.isArray(group?.items) || !group.items.length) {
      return {relevant: true, changedAt: null};
    }
    for (const item of group.items) {
      // TMDB timestamps can have a space before the UTC suffix.
      const time = typeof item?.time === "string" ?
        Date.parse(item.time.replace(" ", "T").replace(/ UTC$/, "Z")) : NaN;
      if (!Number.isFinite(time)) return {relevant: true, changedAt: null};
      latest = Math.max(latest, time);
    }
  }
  return {relevant: true, changedAt: new Date(latest).toISOString()};
}

function createCatalogSource({apiKey, language = "en-US", fetchImpl = globalThis.fetch,
  requestLimit = MAX_REQUESTS}) {
  if (!apiKey || typeof apiKey !== "string") throw new Error("TMDB_API_KEY is missing");
  if (!Number.isInteger(requestLimit) || requestLimit < 0 || requestLimit > MAX_REQUESTS) {
    throw new Error("Invalid catalog request budget");
  }
  let requests = 0;
  let throttled = false;

  async function get(path, params = {}) {
    if (throttled || requests >= requestLimit) throw new Error("TMDB request budget unavailable");
    const url = new URL(`https://api.themoviedb.org/3${path}`);
    for (const [key, value] of Object.entries(params)) url.searchParams.set(key, String(value));
    url.searchParams.set("api_key", apiKey);
    requests++;
    const response = await fetchImpl(url, {signal: AbortSignal.timeout(12000), redirect: "error"});
    if (response.status === 429) throttled = true;
    if (!response.ok) {
      const error = new Error(`TMDB returned HTTP ${response.status}`);
      error.status = response.status;
      throw error;
    }
    return response.json();
  }

  function dates({startDate, endDate}) {
    return {start_date: startDate, end_date: endDate};
  }
  async function discoverRanking() {
    const ids = new Set();
    let complete = true;
    for (const path of ["/trending/tv/week", "/tv/popular"]) {
      const data = await get(path, {language, page: 1});
      if (!Array.isArray(data?.results)) throw new Error("Missing discovery results");
      for (const row of data.results) {
        if (Number.isSafeInteger(row?.id) && row.id > 0) ids.add(row.id);
        else complete = false;
      }
    }
    return {ids: [...ids], complete};
  }

  return {
    get remainingRequests() { return throttled ? 0 : requestLimit - requests; },
    get requestCount() { return requests; },
    listChanges(window) {
      return get("/tv/changes", {...dates(window), page: window.page ?? 1});
    },
    async changes(id, window) {
      return classifyChanges(await get(`/tv/${positiveID(id)}/changes`, dates(window)));
    },
    discoverRanking,
    async discover() { return (await discoverRanking()).ids; },
    show(id) { return get(`/tv/${positiveID(id)}`, {language}); },
    season(id, number) {
      return get(`/tv/${positiveID(id)}/season/${positiveID(number)}`, {language});
    },
  };
}

module.exports = {createCatalogSource};

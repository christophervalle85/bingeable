const assert = require("node:assert/strict");
const net = require("node:net");
const {after, test} = require("node:test");

// Genre discovery in the catalog source: source.discoverGenre and its errors. Every request
// goes to a recording fake; real transport is blocked.
let networkAttempts = 0;
const originalConnect = net.Socket.prototype.connect;
const originalFetch = globalThis.fetch;
function blockNetwork() {
  networkAttempts++;
  throw new Error("The catalog source test attempted a network request");
}
net.Socket.prototype.connect = blockNetwork;
globalThis.fetch = blockNetwork;
after(() => {
  net.Socket.prototype.connect = originalConnect;
  globalThis.fetch = originalFetch;
  assert.equal(networkAttempts, 0);
});

const {createCatalogSource} = require("../catalog-source");

// Each response is a body, or {statusCode} for an HTTP error.
function recordedSource(responses, options = {}) {
  const requests = [];
  const source = createCatalogSource({apiKey: "fixture", ...options, fetchImpl: async (url) => {
    requests.push(new URL(url));
    assert.ok(responses.length, "Unexpected request " + url);
    const data = responses.shift();
    const status = data?.statusCode ?? 200;
    return {ok: status >= 200 && status < 300, status, json: async () => data};
  }});
  return {source, requests};
}

test("discoverGenre sends one GET to /discover/tv with the genre, page and fixed filters", async () => {
  const {source, requests} = recordedSource([{page: 2, total_pages: 7, results: [{id: 1396}]}]);
  await source.discoverGenre(10759, 2);
  assert.equal(requests.length, 1);
  const url = requests[0];
  assert.equal(url.origin, "https://api.themoviedb.org");
  assert.equal(url.pathname, "/3/discover/tv");
  const params = url.searchParams;
  assert.equal(params.get("with_genres"), "10759");
  assert.equal(params.get("sort_by"), "popularity.desc");
  assert.equal(params.get("include_adult"), "false");
  assert.equal(params.get("vote_count.gte"), "20");
  assert.equal(params.get("language"), "en-US");
  assert.equal(params.get("page"), "2");
  assert.equal(params.get("api_key"), "fixture");
  // Only one genre per request.
  assert.equal(params.getAll("with_genres").length, 1);
});

test("discoverGenre uses the source's configured language", async () => {
  const {source, requests} = recordedSource([{page: 1, total_pages: 1, results: []}], {language: "fr-FR"});
  await source.discoverGenre(35, 1);
  assert.equal(requests[0].searchParams.get("language"), "fr-FR");
});

test("discoverGenre returns unique valid IDs in response order with totalPages and page", async () => {
  const results = [{id: 5}, {id: 5}, {id: 0}, {id: -3}, {id: 1.5}, {id: "7"}, null, {}, {id: 2 ** 53},
    {id: 9}, {id: 2}, {id: 9}];
  const {source} = recordedSource([{page: 3, total_pages: 4, results}]);
  assert.deepEqual(await source.discoverGenre(18, 3), {ids: [5, 9, 2], totalPages: 4, page: 3});
});

test("discoverGenre reports totalPages as null unless it is a positive integer", async () => {
  for (const total_pages of [0, -1, 2.5, "3", null, undefined]) {
    const {source} = recordedSource([{page: 1, total_pages, results: [{id: 1}]}]);
    const result = await source.discoverGenre(18, 1);
    assert.equal(result.totalPages, null, String(total_pages));
    assert.deepEqual(result.ids, [1]);
  }
  const {source} = recordedSource([{page: 1, total_pages: 500, results: []}]);
  assert.deepEqual(await source.discoverGenre(18, 1), {ids: [], totalPages: 500, page: 1});
});

test("discoverGenre counts against the shared request budget", async () => {
  // discover() makes two requests (trending and popular); discoverGenre makes one.
  const {source, requests} = recordedSource([{results: [{id: 1}]}, {results: [{id: 1}]},
    {page: 1, total_pages: 1, results: [{id: 2}]}], {requestLimit: 3});
  assert.equal(source.remainingRequests, 3);
  await source.discover();
  assert.equal(source.remainingRequests, 1);
  await source.discoverGenre(16, 1);
  assert.equal(source.requestCount, 3);
  assert.equal(source.remainingRequests, 0);
  await assert.rejects(source.discoverGenre(16, 2), /budget/);
  await assert.rejects(source.show(1), /budget/);
  assert.equal(requests.length, 3);
});

test("a malformed discover body throws and still uses a request", async () => {
  for (const body of [{page: 1, total_pages: 1}, {results: {id: 1}}, {results: "1396"}, {results: null}, null]) {
    const {source, requests} = recordedSource([body]);
    await assert.rejects(source.discoverGenre(80, 1), undefined, JSON.stringify(body));
    assert.equal(requests.length, 1);
    assert.equal(source.requestCount, 1);
  }
});

test("an HTTP error from /discover/tv throws with its status", async () => {
  const {source} = recordedSource([{statusCode: 503}]);
  await assert.rejects(source.discoverGenre(80, 1), error => error.status === 503 && /503/.test(error.message));
  assert.ok(source.remainingRequests > 0, "an ordinary error does not throttle the run");
});

test("a 429 from /discover/tv throws and zeroes the rest of the run's requests", async () => {
  const {source, requests} = recordedSource([{statusCode: 429}]);
  await assert.rejects(source.discoverGenre(9648, 1), /429/);
  assert.equal(source.remainingRequests, 0);
  await assert.rejects(source.discoverGenre(9648, 2), /budget/);
  await assert.rejects(source.season(1396, 1), /budget/);
  assert.equal(requests.length, 1);
});

test("discoverGenre rejects a genre or page that is not a positive integer without a request", async () => {
  const {source, requests} = recordedSource([]);
  for (const genre of [0, -1, 1.5, "35", null, undefined, NaN, Infinity]) {
    await assert.rejects(async () => source.discoverGenre(genre, 1), undefined, String(genre));
  }
  for (const page of [0, -1, 1.5, "1", null, undefined, NaN]) {
    await assert.rejects(async () => source.discoverGenre(35, page), undefined, String(page));
  }
  assert.equal(requests.length, 0);
  assert.equal(source.requestCount, 0);
});

// ---- Batched seasons ----

const {SEASON_BATCH_MAX_BYTES, SEASON_BATCH_TIMEOUT_MS, SEASON_TIMEOUT_MS, RESPONSE_MAX_BYTES} = require("../catalog-source");

// Each response is a real fetch Response, or a function of the URL that makes one.
function streamingSource(responses, options = {}) {
  const requests = [];
  const source = createCatalogSource({apiKey: "fixture", ...options, fetchImpl: async (url, init) => {
    requests.push({url: new URL(url), init});
    assert.ok(responses.length, "Unexpected request " + url);
    const next = responses.shift();
    return typeof next === "function" ? next(url, init) : next;
  }});
  return {source, requests};
}
const json = (body, status = 200) => new Response(JSON.stringify(body), {status});
const episodes = (season, count) => Array.from({length: count}, (_, i) => ({season_number: season, episode_number: i + 1}));
// A season with its own id unless `extra` replaces it.
const season = (number, extra = {}) => ({id: 700 + number, season_number: number, episodes: episodes(number, 2), ...extra});
// A response body that yields `chunk` bytes per read, `count` times, and records each read.
function chunkedBody(chunkBytes, count, reads) {
  let sent = 0;
  return new ReadableStream({
    pull(controller) {
      reads.push(sent);
      if (sent === count) return controller.close();
      sent++;
      controller.enqueue(new Uint8Array(chunkBytes).fill(0x20));
    },
  });
}

test("seasons sends one GET with sorted appended seasons and the language, and counts one request", async () => {
  const {source, requests} = streamingSource([json({id: 7, seasons: [], "season/2": season(2), "season/10": season(10)})],
    {language: "de-DE"});
  const result = await source.seasons(7, [10, 2]);
  assert.equal(requests.length, 1);
  const {url, init} = requests[0];
  assert.equal(url.origin + url.pathname, "https://api.themoviedb.org/3/tv/7");
  assert.equal(url.searchParams.get("append_to_response"), "season/2,season/10");
  assert.equal(url.searchParams.get("language"), "de-DE");
  assert.equal(url.searchParams.get("api_key"), "fixture");
  assert.equal(init.redirect, "error");
  assert.equal(source.requestCount, 1);
  assert.deepEqual([...result.seasons.keys()], [2, 10]);
  assert.deepEqual(result.seasons.get(10), season(10));
  assert.ok(result.bytes > 0);
});

test("seasons rejects invalid shows and season lists without a request", async () => {
  const {source, requests} = streamingSource([]);
  const invalid = [[], Array.from({length: 21}, (_, i) => i + 1), [0], [-1], [1.5], ["2"], [1, 1], [null], "1,2", null];
  for (const numbers of invalid) {
    await assert.rejects(source.seasons(7, numbers), error => error.code === "SEASON_BATCH_INVALID",
      JSON.stringify(numbers));
  }
  await assert.rejects(source.seasons(0, [1, 2]), /Invalid TMDB ID/);
  // Twenty is TMDB's limit and is allowed.
  assert.equal(requests.length, 0);
  assert.equal(source.requestCount, 0);
});

test("showWithSeasons returns the show and its seasons from one request", async () => {
  const body = {id: 7, name: "Fixture", status: "Ended", seasons: [], "season/2": season(2)};
  const {source, requests} = streamingSource([json(body), json({id: 7, seasons: []})]);
  const {show, seasons} = await source.showWithSeasons(7, [3, 2]);
  assert.equal(show.status, "Ended");
  assert.deepEqual([...seasons], [[2, season(2)], [3, null]]);
  assert.equal(requests[0].url.searchParams.get("append_to_response"), "season/2,season/3");
  // Without seasons it asks for the show alone.
  assert.equal((await source.showWithSeasons(7, [])).seasons.size, 0);
  assert.equal(requests[1].url.searchParams.has("append_to_response"), false);
  assert.equal(source.requestCount, 2);
});

test("showWithSeasons refuses a bad list, another show and a second request after a 429", async () => {
  const {source, requests} = streamingSource([json({id: 8}), json({}, 429)]);
  for (const numbers of [[0], [1, 1], Array.from({length: 21}, (_, i) => i + 1), null]) {
    await assert.rejects(source.showWithSeasons(7, numbers), error => error.code === "SEASON_BATCH_INVALID");
  }
  await assert.rejects(source.showWithSeasons(0, [1]), /Invalid TMDB ID/);
  assert.equal(requests.length, 0);
  await assert.rejects(source.showWithSeasons(7, [1]), error => error.code === "SEASON_BATCH_MISMATCH");
  await assert.rejects(source.showWithSeasons(7, [1]), error => error.status === 429);
  await assert.rejects(source.showWithSeasons(7, [1]), /budget/);
  assert.equal(requests.length, 2);
});

test("twenty seasons fit in one batch", async () => {
  const numbers = Array.from({length: 20}, (_, i) => i + 1);
  const body = {id: 7, seasons: []};
  for (const n of numbers) body["season/" + n] = season(n);
  const {source, requests} = streamingSource([json(body)]);
  assert.equal((await source.seasons(7, numbers)).seasons.size, 20);
  assert.equal(requests[0].url.searchParams.get("append_to_response").split(",").length, 20);
});

test("a batch for another show, or no show at all, is rejected with a code", async () => {
  for (const body of [{id: 8, "season/1": season(1), "season/2": season(2)}, {"season/1": season(1)}, [], null, "7"]) {
    const {source} = streamingSource([json(body)]);
    await assert.rejects(source.seasons(7, [1, 2]), error => error.code === "SEASON_BATCH_MISMATCH" &&
      error.message === "TMDB season batch is for another show", JSON.stringify(body));
    assert.equal(source.requestCount, 1);
  }
});

test("absent, null, non-object and error-stub appended seasons come back as missing", async () => {
  const stub = {success: false, status_code: 34, status_message: "The resource you requested could not be found."};
  const {source} = streamingSource([json({id: 7, seasons: [], "season/1": season(1), "season/3": null, "season/4": "x",
    "season/5": [season(5)], "season/6": stub, "season/7": {status_code: 34}})]);
  const {seasons} = await source.seasons(7, [1, 2, 3, 4, 5, 6, 7]);
  assert.deepEqual(Object.fromEntries(seasons), {1: season(1), 2: null, 3: null, 4: null, 5: null, 6: null, 7: null});
});

test("a season id comes from the season itself, else only from the same response's listing, else it is missing", async () => {
  const listing = [{season_number: 1, id: 101}, {season_number: 2, id: 102}, {season_number: 3, id: 103},
    {season_number: 5, id: 105}, {season_number: 5, id: 155}, {season_number: 6, id: "106"}];
  const {source} = streamingSource([json({id: 7, seasons: listing,
    "season/1": season(1, {id: 901}), "season/2": season(2, {id: undefined}), "season/3": season(3, {id: 0}),
    "season/4": season(4, {id: undefined}), "season/5": season(5, {id: undefined}), "season/6": season(6, {id: null})})]);
  const {seasons} = await source.seasons(7, [1, 2, 3, 4, 5, 6]);
  assert.equal(seasons.get(1).id, 901, "a valid raw id wins over the listing");
  assert.equal(seasons.get(2).id, 102, "a missing id is filled from the listing");
  assert.equal(seasons.get(3).id, 103, "an invalid id is filled from the listing");
  // An id that can't be resolved makes the season missing, so it is requested on its own.
  assert.equal(seasons.get(4), null, "no listing row");
  assert.equal(seasons.get(5), null, "an ambiguous listing");
  assert.equal(seasons.get(6), null, "an invalid listing id");
});

test("the batch byte limit counts decompressed bytes while streaming and stops reading past 8 MiB", async () => {
  const chunk = 1024 * 1024;
  const reads = [];
  // The compressed Content-Length is small and must not be trusted.
  const {source} = streamingSource([new Response(chunkedBody(chunk, 64, reads),
    {headers: {"content-length": "100"}})]);
  await assert.rejects(source.seasons(7, [1, 2]), error => error.code === "SEASON_BATCH_TOO_LARGE" &&
    error.message === "TMDB season batch too large");
  assert.equal(SEASON_BATCH_MAX_BYTES, 8 * chunk);
  // Nine chunks exceed the limit. A stream may pull ahead a little, never the whole body.
  assert.ok(reads.length <= 11, "reads: " + reads.length);
  assert.equal(source.requestCount, 1);
});

test("a batch of exactly 8 MiB is read, one more byte is not", async () => {
  const body = JSON.stringify({id: 7, seasons: [], "season/1": season(1), "season/2": season(2)});
  const exact = body.padEnd(SEASON_BATCH_MAX_BYTES, " ");
  const {source} = streamingSource([new Response(exact), new Response(exact + " ")]);
  const result = await source.seasons(7, [1, 2]);
  assert.equal(result.bytes, SEASON_BATCH_MAX_BYTES);
  assert.deepEqual(result.seasons.get(2), season(2));
  await assert.rejects(source.seasons(7, [1, 2]), error => error.code === "SEASON_BATCH_TOO_LARGE");
});

test("a single season or show is capped at 64 MiB: 9 MiB succeeds, 65 MiB fails with a code", async () => {
  assert.equal(RESPONSE_MAX_BYTES, 64 * 1024 * 1024);
  const big = JSON.stringify(season(1)).padEnd(9 * 1024 * 1024, " ");
  const reads = [];
  const {source} = streamingSource([new Response(big), new Response(chunkedBody(1024 * 1024, 65, reads)),
    new Response(chunkedBody(1024 * 1024, 65, [])), new Response(JSON.stringify({id: 7}).padEnd(RESPONSE_MAX_BYTES, " "))]);
  assert.deepEqual(await source.season(7, 1), season(1));
  await assert.rejects(source.season(7, 1), error => error.code === "TMDB_RESPONSE_TOO_LARGE" &&
    error.message === "TMDB response too large");
  assert.ok(reads.length <= 67, "reads: " + reads.length);
  await assert.rejects(source.show(7), error => error.code === "TMDB_RESPONSE_TOO_LARGE");
  assert.deepEqual(await source.show(7), {id: 7}, "exactly 64 MiB is read");
});

test("a single season or show that is unreadable is TMDB_RESPONSE_MALFORMED", async () => {
  const {source} = streamingSource([new Response("{\"id\": 7,"), {ok: true, status: 200, json: async () => ({id: 7})}]);
  await assert.rejects(source.show(7), error => error.code === "TMDB_RESPONSE_MALFORMED" &&
    error.message === "Malformed TMDB response");
  await assert.rejects(source.season(7, 1), error => error.code === "TMDB_RESPONSE_MALFORMED");
});

test("no thrown error carries the request URL or key, whatever failed", async () => {
  const key = "k3y-s3cret";
  const leak = new TypeError("fetch failed for https://api.themoviedb.org/3/tv/7?api_key=" + key);
  const timeout = () => new DOMException("The operation was aborted due to timeout", "TimeoutError");
  const brokenBody = () => new Response(new ReadableStream({pull(controller) { controller.error(leak); }}));
  const failures = [
    ["show", () => { throw leak; }, "TMDB_TRANSPORT"],
    ["season", () => { throw timeout(); }, "TMDB_TIMEOUT"],
    ["season", brokenBody, "TMDB_TRANSPORT"],
    ["batch", () => { throw leak; }, "TMDB_TRANSPORT"],
    ["batch", () => { throw timeout(); }, "SEASON_BATCH_TIMEOUT"],
    ["batch", brokenBody, "TMDB_TRANSPORT"],
    ["batch", () => json({}, 503), undefined],
    ["batch", () => json({id: 8}), "SEASON_BATCH_MISMATCH"],
    ["changes", () => { throw leak; }, "TMDB_TRANSPORT"],
    ["discover", () => { throw leak; }, "TMDB_TRANSPORT"],
  ];
  for (const [kind, respond, code] of failures) {
    const source = createCatalogSource({apiKey: key, fetchImpl: async () => respond()});
    const call = {show: () => source.show(7), season: () => source.season(7, 1), batch: () => source.seasons(7, [1, 2]),
      changes: () => source.changes(7, {startDate: "2026-12-01", endDate: "2026-12-02"}),
      discover: () => source.discoverGenre(18, 1)}[kind];
    const error = await call().then(() => assert.fail(kind + " should fail"), e => e);
    assert.equal(error.code, code, kind + " " + code);
    assert.equal(error.cause, undefined, kind);
    const text = String(error.message) + "\n" + String(error.stack);
    for (const secret of [key, "api_key", "themoviedb", "/3/tv"]) assert.ok(!text.includes(secret), kind + " leaks " + secret);
  }
});

test("a batch gets a 30 s timeout and everything else keeps 12 s", async (t) => {
  const timeouts = [];
  const original = AbortSignal.timeout;
  t.mock.method(AbortSignal, "timeout", ms => {
    timeouts.push(ms);
    return original.call(AbortSignal, ms);
  });
  const {source} = streamingSource([json({id: 7, seasons: []}), json(season(1)), json({id: 7})]);
  await source.seasons(7, [1, 2]);
  await source.season(7, 1);
  await source.show(7);
  assert.equal(SEASON_BATCH_TIMEOUT_MS, 30000);
  assert.equal(SEASON_TIMEOUT_MS, 12000);
  assert.deepEqual(timeouts, [30000, 12000, 12000]);
});

test("a batch that times out before or while streaming is reported as SEASON_BATCH_TIMEOUT; a single one as TMDB_TIMEOUT", async () => {
  const timeout = () => new DOMException("The operation was aborted due to timeout", "TimeoutError");
  const failingBody = new ReadableStream({
    start(controller) { controller.enqueue(new TextEncoder().encode("{\"id\":")); },
    pull(controller) { controller.error(timeout()); },
  });
  const {source} = streamingSource([() => { throw timeout(); }, new Response(failingBody)]);
  for (let i = 0; i < 2; i++) {
    await assert.rejects(source.seasons(7, [1, 2]), error => error.code === "SEASON_BATCH_TIMEOUT" &&
      error.message === "TMDB season batch timed out");
  }
  assert.equal(source.requestCount, 2);
  assert.ok(source.remainingRequests > 0, "a timeout does not throttle the run");
  const single = streamingSource([() => { throw timeout(); }]).source;
  await assert.rejects(single.season(7, 1), error => error.code === "TMDB_TIMEOUT" &&
    error.message === "TMDB request timed out");
});

test("an unreadable batch is SEASON_BATCH_MALFORMED and leaks nothing from the body or URL", async () => {
  const {source} = streamingSource([new Response("{\"id\": 7, secret"), {ok: true, status: 200, json: async () => ({id: 7})}]);
  for (let i = 0; i < 2; i++) {
    await assert.rejects(source.seasons(7, [1, 2]), error => error.code === "SEASON_BATCH_MALFORMED" &&
      error.message === "Malformed TMDB season batch" && !/secret|fixture|api_key/.test(error.message));
  }
});

test("a batch shares the run budget: HTTP errors keep their status and a 429 stops the run", async () => {
  const {source, requests} = streamingSource([json({}, 503), json({}, 429)], {requestLimit: 3});
  await assert.rejects(source.seasons(7, [1, 2]), error => error.status === 503 && !error.code);
  assert.equal(source.remainingRequests, 2);
  await assert.rejects(source.seasons(7, [1, 2]), error => error.status === 429);
  assert.equal(source.remainingRequests, 0);
  await assert.rejects(source.seasons(7, [1, 2]), /budget/);
  await assert.rejects(source.season(7, 1), /budget/);
  assert.equal(requests.length, 2);
});

// ---- Per-run request budget --------------------------------------------------

test("AC3: the request budget defaults to 100, accepts up to 200 and rejects 201", async () => {
  const {source} = recordedSource([]);
  assert.equal(source.remainingRequests, 100);
  const {source: dev} = recordedSource([], {requestLimit: 200});
  assert.equal(dev.remainingRequests, 200);
  for (const requestLimit of [201, -1, 1.5, "200", null]) {
    assert.throws(() => createCatalogSource({apiKey: "fixture", requestLimit, fetchImpl: async () => {}}),
      /Invalid catalog request budget/, String(requestLimit));
  }
  // 0 stays a valid, spent budget.
  assert.equal(recordedSource([], {requestLimit: 0}).source.remainingRequests, 0);
});

test("AC3: a 200-request source makes exactly 200 requests, then refuses without one", async () => {
  const pages = Array.from({length: 201}, (_, i) => ({page: 1, total_pages: 1, results: [{id: i + 1}]}));
  const {source, requests} = recordedSource(pages, {requestLimit: 200});
  for (let i = 0; i < 200; i++) await source.discoverGenre(18, 1);
  await assert.rejects(source.discoverGenre(18, 1), /budget/);
  assert.equal(requests.length, 200);
  assert.equal(source.requestCount, 200);
  assert.equal(source.remainingRequests, 0);
});

test("throttled is false until TMDB answers 429, then true, and can't be set from outside", async () => {
  const {source} = recordedSource([{page: 1, total_pages: 1, results: []}, {statusCode: 429}]);
  assert.equal(source.throttled, false);
  await source.discoverGenre(18, 1);
  assert.equal(source.throttled, false);
  await assert.rejects(source.discoverGenre(18, 1), error => error.status === 429);
  assert.equal(source.throttled, true);
  assert.equal(source.remainingRequests, 0);
  // A getter without a setter: assignment fails in strict mode and changes nothing.
  assert.throws(() => { "use strict"; source.throttled = false; }, TypeError);
  assert.equal(source.throttled, true);
});

test("two requests throttled at once call onThrottled once", async () => {
  const events = [];
  let arrived = 0;
  let release;
  const both = new Promise(resolve => { release = resolve; });
  const source = createCatalogSource({
    apiKey: "test-key",
    onThrottled: async () => { events.push("pause"); },
    // Neither answer comes back until both requests are out.
    fetchImpl: async () => {
      if (++arrived === 2) release();
      await both;
      return new Response("{}", {status: 429});
    },
  });
  const failed = () => events.push("failed");
  await Promise.all([source.discoverGenre(18, 1).catch(failed), source.discoverGenre(9648, 1).catch(failed)]);
  assert.equal(arrived, 2);
  assert.deepEqual(events.filter(event => event === "pause"), ["pause"]);
  assert.equal(events.filter(event => event === "failed").length, 2);
  assert.equal(source.throttled, true);
});

test("an HTTP error other than 429 doesn't mark the source throttled", async () => {
  const {source} = recordedSource([{statusCode: 503}, {statusCode: 404}]);
  await assert.rejects(source.discoverGenre(18, 1), error => error.status === 503);
  await assert.rejects(source.discoverGenre(18, 1), error => error.status === 404);
  assert.equal(source.throttled, false);
  assert.equal(source.remainingRequests, 98);
});

// ---- Change list: size cap, headers and error tags (catalog gap recovery, Phase 1) ----

const {CHANGE_LIST_MAX_BYTES} = require("../catalog-source");
const listWindow = {startDate: "2026-12-04", endDate: "2026-12-04", page: 1};
const listPage = {page: 1, total_pages: 1, total_results: 1, results: [{id: 1396}]};

test("the change list is read as a stream capped at 2 MiB, decompressed", async () => {
  assert.equal(CHANGE_LIST_MAX_BYTES, 2 * 1024 * 1024);
  const exact = JSON.stringify(listPage).padEnd(CHANGE_LIST_MAX_BYTES, " ");
  const reads = [];
  const {source} = streamingSource([new Response(exact), new Response(exact + " "),
    new Response(chunkedBody(1024 * 1024, 64, reads), {headers: {"content-length": "10"}}),
    new Response("{\"page\": 1,"), {ok: true, status: 200, json: async () => listPage}]);
  assert.deepEqual(await source.listChanges(listWindow), listPage, "exactly 2 MiB is read");
  for (let i = 0; i < 2; i++) {
    await assert.rejects(source.listChanges(listWindow), error => error.code === "TMDB_RESPONSE_TOO_LARGE" &&
      error.message === "TMDB response too large" && error.source === "tmdb");
  }
  // It stops reading soon after the cap, never the whole body.
  assert.ok(reads.length <= 5, "reads: " + reads.length);
  await assert.rejects(source.listChanges(listWindow), error => error.code === "TMDB_RESPONSE_MALFORMED" &&
    error.source === "tmdb");
  // A response with no body stream is malformed, not trusted through json().
  await assert.rejects(source.listChanges(listWindow), error => error.code === "TMDB_RESPONSE_MALFORMED");
  assert.equal(source.requestCount, 5);
});

test("lastChangeListMeta records an integer Age and a strict ISO Date, else null, and resets before each request", async () => {
  const headed = headers => new Response(JSON.stringify(listPage), {headers});
  const cases = [
    [{age: "120", date: "Fri, 04 Dec 2026 23:59:58 GMT"}, {age: 120, date: "2026-12-04T23:59:58.000Z"}],
    [{age: "0"}, {age: 0, date: null}],
    [{age: " 7 "}, {age: 7, date: null}],
    [{age: "-1", date: "2026-12-04T23:59:58Z"}, {age: null, date: null}],
    [{age: "1.5", date: "Fri, 31 Feb 2026 00:00:00 GMT"}, {age: null, date: null}],
    [{age: "12345678901", date: "Thu, 04 Dec 2026 23:59:58 GMT"}, {age: null, date: null}],
    [{age: "sentinel-text", date: "sentinel-text"}, {age: null, date: null}],
    [{}, {age: null, date: null}],
  ];
  const {source} = streamingSource([...cases.map(([headers]) => headed(headers)), json({}, 503),
    () => { throw new TypeError("fetch failed"); }]);
  assert.deepEqual(source.lastChangeListMeta, {age: null, date: null});
  for (const [headers, expected] of cases) {
    await source.listChanges(listWindow);
    assert.deepEqual(source.lastChangeListMeta, expected, JSON.stringify(headers));
  }
  // A failed request leaves nothing from the one before.
  await source.listChanges(listWindow).catch(() => {});
  assert.deepEqual(source.lastChangeListMeta, {age: null, date: null});
  await source.listChanges(listWindow).catch(() => {});
  assert.deepEqual(source.lastChangeListMeta, {age: null, date: null});
  // A copy: callers can't change the source's record.
  source.lastChangeListMeta.age = 5;
  assert.equal(source.lastChangeListMeta.age, null);
});

test("HTTP and transport errors are tagged as TMDB's; the budget refusal and a raw SyntaxError are not", async () => {
  const {source} = streamingSource([json({}, 404), () => { throw new TypeError("fetch failed"); },
    () => { throw new DOMException("timed out", "TimeoutError"); }, new Response("{not json")], {requestLimit: 4});
  const tagged = await source.listChanges(listWindow).catch(e => e);
  assert.deepEqual([tagged.status, tagged.source], [404, "tmdb"]);
  for (const code of ["TMDB_TRANSPORT", "TMDB_TIMEOUT"]) {
    const error = await source.show(7).catch(e => e);
    assert.deepEqual([error.code, error.source], [code, "tmdb"]);
  }
  // Histories keep their original SyntaxError for malformed JSON.
  const syntax = await source.changes(7, listWindow).catch(e => e);
  assert.ok(syntax instanceof SyntaxError);
  assert.equal(syntax.source, undefined);
  const budget = await source.show(7).catch(e => e);
  assert.equal(budget.message, "TMDB request budget unavailable");
  assert.equal(budget.source, undefined);
});

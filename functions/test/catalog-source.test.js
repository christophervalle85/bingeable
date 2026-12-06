const assert = require("node:assert/strict");
const net = require("node:net");
const {after, test} = require("node:test");

// Written from docs/specs/genre-discovery-intake.md ("Proposed behavior" 2 and
// "Errors") and the phase 4 contract for source.discoverGenre. Every request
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

const test = require("node:test");
const assert = require("node:assert/strict");
const {createCatalogSource} = require("./catalog-source");

const window = {startDate: "2026-12-02", endDate: "2026-12-03"};

function recordedSource(responses, limit = 100) {
  const requests = [];
  const source = createCatalogSource({
    apiKey: "fixture", requestLimit: limit,
    fetchImpl: async (url, options) => {
      requests.push(url);
      assert.equal(options.redirect, "error");
      const data = responses.shift();
      assert.ok(data, "Unexpected fixture request");
      const status = data.statusCode ?? 200;
      // A real Response: the change list is read as a capped stream.
      return new Response(JSON.stringify(data), {status});
    },
  });
  return {source, requests};
}

test("TV change windows and subsequent pages reach the source intact", async () => {
  const response = {page: 2, total_pages: 3, results: [{id: 1396}]};
  const {source, requests} = recordedSource([response]);
  assert.deepEqual(await source.listChanges({...window, page: 2}), response);
  assert.equal(requests[0].pathname, "/3/tv/changes");
  assert.equal(requests[0].searchParams.get("start_date"), window.startDate);
  assert.equal(requests[0].searchParams.get("end_date"), window.endDate);
  assert.equal(requests[0].searchParams.get("page"), "2");
});

test("only explicitly cosmetic changes can skip a readiness check", async () => {
  const {source} = recordedSource([
    {changes: [{key: "images"}]},
    {changes: [{key: "season", items: [{time: "2026-12-02 20:00:00 UTC"}]}]},
    {changes: []}, {changes: [{key: "some_future_key"}]},
    {total_pages: 2, changes: [{key: "poster"}]},
    {}, {changes: [{key: "episode", items: [{time: "invalid"}]}]},
  ]);
  assert.deepEqual(await source.changes(1396, window), {relevant: false, changedAt: null, historyOutcome: "cosmetic"});
  assert.deepEqual(await source.changes(1396, window),
    {relevant: true, changedAt: "2026-12-02T20:00:00.000Z", historyOutcome: "unscoped"});
  for (const historyOutcome of ["empty", "malformed", "incomplete", "malformed", "malformed"]) {
    assert.deepEqual(await source.changes(1396, window), {relevant: true, changedAt: null, historyOutcome});
  }
});

test("discovery, errors and follow-up calls share the same hard ceiling", async () => {
  const {source, requests} = recordedSource([
    {results: [{id: 3}, {id: 4}]}, {results: [{id: 4}]}, {statusCode: 503},
  ], 3);
  assert.deepEqual(await source.discover(), [3, 4]);
  await assert.rejects(source.show(3), /503/);
  await assert.rejects(source.season(3, 1), /budget/);
  assert.equal(source.requestCount, 3);
  assert.equal(requests.length, 3);
});

test("throttling stops further requests in this run", async () => {
  const {source, requests} = recordedSource([{statusCode: 429}]);
  await assert.rejects(source.show(3), /429/);
  assert.equal(source.remainingRequests, 0);
  await assert.rejects(source.season(3, 1), /budget/);
  assert.equal(requests.length, 1);
});

test("only explicit episode and season identities narrow a relevant change", async () => {
  const time = "2026-12-02T20:00:00Z";
  const item = (value, original_value) => ({time, value, original_value});
  const {source} = recordedSource([
    {changes: [{key: "status", items: [item("Ended")]}]},
    {changes: [{key: "episode", items: [item({season_number: 3}, {season_number: 2})]}]},
    {changes: [{key: "season", items: [item({season_number: 3}, {id: 72})]}]},
    {changes: [{key: "future_key", items: [item({season_number: 2})]}]},
  ]);
  assert.deepEqual((await source.changes(1396, window)).affectedSeasons, []);
  const scoped = await source.changes(1396, window);
  assert.deepEqual(scoped.affectedSeasons, [2, 3]);
  assert.equal(scoped.historyOutcome, "scoped");
  assert.equal((await source.changes(1396, window)).affectedSeasons, undefined);
  assert.equal((await source.changes(1396, window)).affectedSeasons, undefined);
});

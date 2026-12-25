"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const {createMemoryCache, cacheKey, isCacheable, jsonBytes, MAX_BYTES, MAX_ENTRY_BYTES, TTL_MS} =
  require("../memory-cache");

const KB = 1024;

test("defaults: 16 MB total, 256 KB per entry, 60 s TTL", () => {
  assert.equal(MAX_BYTES, 16 * 1024 * KB);
  assert.equal(MAX_ENTRY_BYTES, 256 * KB);
  assert.equal(TTL_MS, 60_000);
});

test("100 repeated requests for one key inside 60 s are one miss and 99 hits", () => {
  const cache = createMemoryCache();
  const key = cacheKey({kind: "detail", showID: 1396, language: "en-US", region: "US"});
  let misses = 0;
  for (let i = 0; i < 100; i++) {
    const at = i * 500; // 0 .. 49.5 s
    if (cache.get(key, at) === undefined) {
      misses += 1;
      cache.set(key, {stale: false, payload: {id: 1396}}, 2 * KB, at);
    }
  }
  assert.equal(misses, 1);
});

test("entries expire after the TTL, and a clock moving backwards expires them too", () => {
  const cache = createMemoryCache();
  cache.set("k", "v", 10, 1000);
  assert.equal(cache.get("k", 1000 + TTL_MS - 1), "v");
  assert.equal(cache.get("k", 1000 + TTL_MS), undefined);
  assert.equal(cache.size, 0);
  assert.equal(cache.bytes, 0);
  cache.set("k", "v", 10, 5000);
  assert.equal(cache.get("k", 4999), undefined);
});

test("the total never exceeds the byte bound; least recently used entries go first", () => {
  const cache = createMemoryCache({maxBytes: 100, maxEntryBytes: 60});
  assert.equal(cache.set("a", "a", 40, 0), true);
  assert.equal(cache.set("b", "b", 40, 0), true);
  assert.equal(cache.get("a", 1), "a"); // a is now the most recently used
  assert.equal(cache.set("c", "c", 40, 2), true);
  assert.equal(cache.get("b", 3), undefined);
  assert.equal(cache.get("a", 3), "a");
  assert.equal(cache.get("c", 3), "c");
  assert.equal(cache.bytes, 80);
  for (let i = 0; i < 1000; i++) {
    cache.set("k" + i, i, 1 + (i % 60), 4);
    assert.ok(cache.bytes <= 100, `over bound at ${i}`);
  }
});

test("the default bound holds 16 MB of 256 KB entries and no more", () => {
  const cache = createMemoryCache();
  for (let i = 0; i < 200; i++) cache.set("k" + i, i, MAX_ENTRY_BYTES, 0);
  assert.equal(cache.size, 64);
  assert.equal(cache.bytes, MAX_BYTES);
  assert.equal(cache.get("k135", 1), undefined);
  assert.equal(cache.get("k199", 1), 199);
});

test("oversized entries are skipped and drop the key's older entry", () => {
  const cache = createMemoryCache();
  assert.equal(cache.set("k", "small", 10, 0), true);
  assert.equal(cache.set("k", "huge", MAX_ENTRY_BYTES + 1, 1), false);
  assert.equal(cache.get("k", 2), undefined);
  assert.equal(cache.bytes, 0);
  assert.equal(cache.set("edge", "fits", MAX_ENTRY_BYTES, 0), true);
});

test("replacing a key keeps the byte count exact", () => {
  const cache = createMemoryCache();
  cache.set("k", 1, 100, 0);
  cache.set("k", 2, 30, 1);
  assert.equal(cache.bytes, 30);
  assert.equal(cache.get("k", 2), 2);
  cache.delete("k");
  assert.equal(cache.bytes, 0);
  cache.set("x", 1, 5, 0);
  cache.clear();
  assert.equal(cache.size, 0);
  assert.equal(cache.bytes, 0);
});

test("set rejects inputs that would corrupt the accounting", () => {
  const cache = createMemoryCache();
  for (const bytes of [0, -1, 1.5, NaN, "10"]) assert.throws(() => cache.set("k", 1, bytes, 0), TypeError);
  assert.throws(() => cache.set("", 1, 1, 0), TypeError);
  assert.throws(() => cache.set("k", undefined, 1, 0), TypeError);
  assert.throws(() => cache.set("k", 1, 1, NaN), TypeError);
  assert.throws(() => createMemoryCache({maxBytes: 0}), TypeError);
});

test("only 200 responses are cacheable, and showDetail's kinds only with stale: false", () => {
  assert.equal(isCacheable("detail", 200, {stale: false}), true);
  assert.equal(isCacheable("seasons", 200, {stale: false}), true);
  assert.equal(isCacheable("detail", 200, {stale: true}), false);
  assert.equal(isCacheable("detail", 200, {}), false);
  assert.equal(isCacheable("recommendations", 200, {stale: false, cards: []}), true);
  assert.equal(isCacheable("recommendations", 200, {stale: true, cards: []}), false);
  assert.equal(isCacheable("recommendations", 404, {stale: false}), false);
  assert.equal(isCacheable("detail", 404, {stale: false}), false);
  assert.equal(isCacheable("seasons", 429, {stale: false}), false);
  assert.equal(isCacheable("detail", 503, {error: "x"}), false);
  assert.equal(isCacheable("search", 200, {schemaVersion: 1, cards: []}), true);
  assert.equal(isCacheable("search", 429, {error: "x"}), false);
  assert.equal(isCacheable("other", 200, {stale: false}), false);
  assert.equal(isCacheable("detail", 200, null), false);
});

test("jsonBytes measures UTF-8 bytes of the JSON body", () => {
  assert.equal(jsonBytes({a: "é"}), Buffer.byteLength('{"a":"é"}'));
});

test("cache keys cover every parsed field and ignore season order", () => {
  const detail = {kind: "detail", showID: 1396, language: "en-US", region: "US"};
  assert.equal(cacheKey(detail), cacheKey({...detail}));
  for (const change of [{showID: 1397}, {language: "es-ES"}, {region: "GB"}]) {
    assert.notEqual(cacheKey({...detail, ...change}), cacheKey(detail), JSON.stringify(change));
  }
  const seasons = {kind: "seasons", showID: 1396, language: "en-US", seasonNumbers: [3, 1, 10]};
  assert.equal(cacheKey(seasons), cacheKey({...seasons, seasonNumbers: [10, 3, 1]}));
  assert.notEqual(cacheKey(seasons), cacheKey({...seasons, seasonNumbers: [1, 3]}));
  assert.notEqual(cacheKey(seasons), cacheKey({...seasons, language: "fr-FR"}));
  // Sorting is numeric, not lexical, and doesn't touch the caller's array.
  const numbers = [10, 2];
  cacheKey({...seasons, seasonNumbers: numbers});
  assert.deepEqual(numbers, [10, 2]);
  assert.notEqual(cacheKey({...seasons, seasonNumbers: [1, 2]}), cacheKey({...seasons, seasonNumbers: [12]}));
  const search = {kind: "search", query: "lost", language: "en-US", page: 1};
  for (const change of [{query: "Lost"}, {language: "de-DE"}, {page: 2}]) {
    assert.notEqual(cacheKey({...search, ...change}), cacheKey(search), JSON.stringify(change));
  }
  const recommendations = {kind: "recommendations", showID: 1396, language: "en-US"};
  assert.equal(cacheKey(recommendations), cacheKey({...recommendations}));
  for (const change of [{showID: 1397}, {language: "es-ES"}]) {
    assert.notEqual(cacheKey({...recommendations, ...change}), cacheKey(recommendations), JSON.stringify(change));
  }
  // Kinds never collide, even with lookalike fields.
  assert.equal(new Set([detail, {...seasons, seasonNumbers: [1]}, recommendations].map(cacheKey)).size, 3);
  assert.notEqual(cacheKey(detail), cacheKey({kind: "search", query: "1396", language: "en-US", page: 1}));
  // A query can't forge another key's structure.
  assert.notEqual(cacheKey({...search, query: 'lost","en-US",1]'}), cacheKey(search));
});

test("cache keys refuse anything that isn't parsed input", () => {
  for (const input of [null, "detail", {kind: "detail", showID: "1396", language: "en-US", region: "US"},
    {kind: "detail", showID: 1, language: "en-US"}, {kind: "seasons", showID: 1, language: "en-US", seasonNumbers: []},
    {kind: "seasons", showID: 1, language: "en-US", seasonNumbers: [1.5]}, {kind: "search", query: "x", language: "en-US"},
    {kind: "recommendations", showID: 1}, {kind: "recommendations", showID: "1", language: "en-US"},
    {kind: "tv", showID: 1}]) {
    assert.throws(() => cacheKey(input), TypeError, JSON.stringify(input));
  }
});

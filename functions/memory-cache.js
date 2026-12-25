"use strict";

// A per-instance answer cache: least recently used entries go first, the
// total is bounded by bytes, and every entry expires after a fixed TTL.
//
// The caller decides what is cacheable (see isCacheable): only 200 responses,
// and for showDetail only those with `stale: false`. Never errors, 404s, or
// stale copies served after a refusal.

const MAX_BYTES = 16 * 1024 * 1024;
const MAX_ENTRY_BYTES = 256 * 1024;
const TTL_MS = 60_000;

const isObject = value => value !== null && typeof value === "object" && !Array.isArray(value);
const positiveInteger = value => Number.isSafeInteger(value) && value > 0;

/**
 * `get(key, now)` returns the value, or undefined on a miss or an expired
 * entry. `set(key, value, bytes, now)` returns whether the value was stored:
 * entries over `maxEntryBytes` are skipped (and drop any older entry for the
 * key). `bytes` is the caller's measure of the entry, usually jsonBytes(body).
 *
 * Values are stored by reference: treat them as immutable once stored.
 */
function createMemoryCache({maxBytes = MAX_BYTES, maxEntryBytes = MAX_ENTRY_BYTES, ttlMs = TTL_MS} = {}) {
  for (const [label, value] of Object.entries({maxBytes, maxEntryBytes, ttlMs})) {
    if (!positiveInteger(value)) throw new TypeError(`${label} must be a positive integer`);
  }
  // Map iteration order is insertion order, so the first entry is the least
  // recently used one; a hit moves its entry to the end.
  const entries = new Map();
  let total = 0;

  function remove(key) {
    const entry = entries.get(key);
    if (!entry) return;
    entries.delete(key);
    total -= entry.bytes;
  }

  function get(key, now) {
    const entry = entries.get(key);
    if (!entry) return undefined;
    // A clock that moved backwards also expires the entry, so no entry can
    // outlive its TTL.
    if (now >= entry.expiresAt || now < entry.storedAt) {
      remove(key);
      return undefined;
    }
    entries.delete(key);
    entries.set(key, entry);
    return entry.value;
  }

  function set(key, value, bytes, now) {
    if (typeof key !== "string" || !key) throw new TypeError("key must be a non-empty string");
    if (value === undefined) throw new TypeError("value must not be undefined");
    if (!positiveInteger(bytes)) throw new TypeError("bytes must be a positive integer");
    if (!Number.isFinite(now)) throw new TypeError("now must be a number");
    remove(key);
    if (bytes > maxEntryBytes || bytes > maxBytes) return false;
    for (const oldest of entries.keys()) {
      if (total + bytes <= maxBytes) break;
      remove(oldest);
    }
    entries.set(key, {value, bytes, storedAt: now, expiresAt: now + ttlMs});
    total += bytes;
    return true;
  }

  return {
    get, set,
    delete: remove,
    clear() {
      entries.clear();
      total = 0;
    },
    get size() { return entries.size; },
    get bytes() { return total; },
  };
}

/** UTF-8 size of a value's JSON, the measure `set` expects for a JSON body. */
const jsonBytes = value => Buffer.byteLength(JSON.stringify(value));

/**
 * Whether a response may be cached. Search ("search") caches any 200; showDetail
 * ("detail", "seasons", "recommendations") only a 200 whose body says
 * `stale: false`.
 */
function isCacheable(kind, status, body) {
  if (status !== 200 || !isObject(body)) return false;
  if (kind === "search") return true;
  if (kind === "detail" || kind === "seasons" || kind === "recommendations") return body.stale === false;
  return false;
}

const isText = value => typeof value === "string";
const isID = value => Number.isSafeInteger(value) && value >= 0;

/**
 * A stable key from parsed input (never from the raw body):
 * - {kind: "detail", showID, language, region}
 * - {kind: "seasons", showID, language, seasonNumbers}; order doesn't matter
 * - {kind: "recommendations", showID, language}
 * - {kind: "search", query, language, page}; Search's parseRequest output plus
 *   kind. The query is used as parsed (NFC, whitespace collapsed), case kept.
 * Throws TypeError for anything else: that is a wiring bug, not bad input.
 */
function cacheKey(input) {
  if (!isObject(input)) throw new TypeError("input must be an object");
  const {kind, showID, language} = input;
  if (kind === "detail" && isID(showID) && isText(language) && isText(input.region)) {
    return JSON.stringify(["detail", showID, language, input.region]);
  }
  if (kind === "seasons" && isID(showID) && isText(language) && Array.isArray(input.seasonNumbers) &&
      input.seasonNumbers.length && input.seasonNumbers.every(isID)) {
    return JSON.stringify(["seasons", showID, language, [...input.seasonNumbers].sort((a, b) => a - b)]);
  }
  if (kind === "recommendations" && isID(showID) && isText(language)) {
    return JSON.stringify(["recommendations", showID, language]);
  }
  if (kind === "search" && isText(input.query) && isText(language) && isID(input.page)) {
    return JSON.stringify(["search", input.query, language, input.page]);
  }
  throw new TypeError("Unsupported cache input");
}

module.exports = {createMemoryCache, cacheKey, isCacheable, jsonBytes, MAX_BYTES, MAX_ENTRY_BYTES, TTL_MS};

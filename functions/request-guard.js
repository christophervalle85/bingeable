"use strict";

const {createHash} = require("node:crypto");
const {clientPeer: defaultClientPeer, wideNetwork} = require("./client-peer");

// Steps 1-6 of the catalog request pipeline, in memory and before Firestore is touched. guard(req) runs steps 1-5 before
// the body is parsed:
//   1 kill switch -> 2 per-network limit (and the IPv6 /48 tier) -> 3/4 caller
//   verification -> 5 per-install and per-App-Check-token limits.
// guard.admit(cap) is step 6, a per-instance cap. The handler calls it after
// its in-memory answer cache and in-flight lookup, only for a request that
// will reach Firestore, so cache hits never use it up.
// The limits are per instance and reset on cold start: they are for fairness.
// The cost ceiling is step 6 times maxInstances.

// Response bodies match each function's existing errors, so a prober can't
// tell which layer refused them. show-detail.js and search-catalog.js define
// the same strings; request-guard.test.js checks they still agree.
const MESSAGES = Object.freeze({
  showDetail: Object.freeze({unavailable: "Show detail temporarily unavailable", limited: "Show detail limit reached"}),
  searchCatalog: Object.freeze({unavailable: "Search temporarily unavailable", limited: "Search limit reached"}),
});
// One body for every App Check and ID token failure.
const UNAUTHORIZED = "Unauthorized";

const MODES = new Set(["enforce", "monitor", "off"]);
const SECOND_MS = 1000;
const HOUR_MS = 3_600_000;
// An install whose ID token auth_time is younger than this draws misses from
// the new-install share of the Firestore miss budgets (show-detail-store.js,
// search-store.js).
const NEW_INSTALL_WINDOW_MS = 24 * HOUR_MS;
// Bucket entries across all tiers. An entry is a few hundred bytes, so the cap
// is roughly 15 MB in the worst case. Each tier has its own share and its own
// least-recently-used order, so churning one tier (for example rotating
// addresses) can't evict, and so reset, another tier's buckets.
const MAX_BUCKETS = 50_000;
const TIER_SHARES = Object.freeze({network: 0.3, wide: 0.1, install: 0.3, appCheck: 0.3});
// Idle (fully refilled) buckets checked for removal on each request.
const SWEEP_PER_REQUEST = 2;
const MAX_RETRY_AFTER_SECONDS = 3600;
// Keys longer than this from verifyCaller are treated as missing.
const MAX_KEY_LENGTH = 4096;
const UNKNOWN_PEER = "unknown-peer";

// Spec Q7 starting values, to tune after measurement. perSecond/burst is a
// token bucket; perHour is a second bucket holding up to perHour tokens and
// refilling at perHour per hour (so a full bucket allows a burst of perHour,
// then perHour per hour sustained).
const INSTALL = Object.freeze({perSecond: 2, burst: 10, perHour: 300});
const scaled = (limit, factor) => Object.freeze({perSecond: limit.perSecond * factor, burst: limit.burst * factor,
  perHour: limit.perHour * factor});
const NETWORK = scaled(INSTALL, 10);
const DEFAULT_LIMITS = Object.freeze({
  install: INSTALL,
  appCheck: scaled(INSTALL, 3),
  network: NETWORK,
  // IPv6 callers are also limited by their /48, at 3x the per-network limit,
  // so rotating through the /64s of one site doesn't buy fresh limits.
  wide: scaled(NETWORK, 3),
  // Requests per instance that pass steps 1-5 (and so may reach Firestore).
  // Spec Q7 leaves this to measurement; 20/s is a starting value. With
  // maxInstances 2 the read ceiling is 2 x 20 x 86,400 x reads per request.
  instance: Object.freeze({perSecond: 20, burst: 40}),
  // showDetail's recommendations have a cap of their own instead, so they
  // don't use up the one above. Their misses still count in the app-wide
  // limits in show-detail-store.js, with those of show pages.
  recommendations: Object.freeze({perSecond: 4, burst: 4}),
});
// The per-instance caps; every other limit above belongs to a caller.
const INSTANCE_CAPS = Object.freeze(["instance", "recommendations"]);
const TIERS = Object.freeze({network: "n:", wide: "w:", install: "i:", appCheck: "a:"});

const isObject = value => value !== null && typeof value === "object" && !Array.isArray(value);
const digest = value => createHash("sha256").update(value).digest("base64url").slice(0, 22);
const usableKey = value => (typeof value === "string" && value.length > 0 && value.length <= MAX_KEY_LENGTH ? value : null);
const noop = () => {};

/**
 * Whether an install counts as new for the miss pool: its ID token's
 * auth_time (epoch SECONDS, as in the Firebase claim) is under 24 hours before
 * `now` (epoch milliseconds). An unknown or future auth time counts as new.
 */
function isNewInstall(authTime, now) {
  if (!Number.isFinite(authTime) || !Number.isFinite(now)) return true;
  return now - authTime * SECOND_MS < NEW_INSTALL_WINDOW_MS;
}

function validLimits(overrides = {}) {
  if (!isObject(overrides)) throw new TypeError("limits must be an object");
  const limits = {};
  for (const tier of Object.keys(DEFAULT_LIMITS)) {
    const limit = {...DEFAULT_LIMITS[tier], ...overrides[tier]};
    for (const field of INSTANCE_CAPS.includes(tier) ? ["perSecond", "burst"] : ["perSecond", "burst", "perHour"]) {
      if (!Number.isFinite(limit[field]) || limit[field] <= 0) throw new TypeError(`limits.${tier}.${field} must be positive`);
    }
    if (limit.burst < 1 || (limit.perHour !== undefined && limit.perHour < 1)) {
      throw new TypeError(`limits.${tier} must allow at least one request`);
    }
    limits[tier] = Object.freeze(limit);
  }
  return Object.freeze(limits);
}

function newBucket(limit, at) {
  return {short: limit.burst, long: limit.perHour ?? Infinity, at};
}

function refill(bucket, limit, at) {
  const elapsed = Math.max(0, at - bucket.at);
  bucket.short = Math.min(limit.burst, bucket.short + elapsed * limit.perSecond / SECOND_MS);
  if (limit.perHour !== undefined) bucket.long = Math.min(limit.perHour, bucket.long + elapsed * limit.perHour / HOUR_MS);
  bucket.at = Math.max(bucket.at, at);
}

// Milliseconds until the bucket holds a whole token in both windows.
function waitMs(bucket, limit) {
  const short = bucket.short >= 1 ? 0 : (1 - bucket.short) / (limit.perSecond / SECOND_MS);
  const long = bucket.long >= 1 ? 0 : (1 - bucket.long) / (limit.perHour / HOUR_MS);
  return Math.max(short, long);
}

const isFull = (bucket, limit) => bucket.short >= limit.burst && (limit.perHour === undefined || bucket.long >= limit.perHour);
const retryAfter = ms => Math.min(MAX_RETRY_AFTER_SECONDS, Math.max(1, Math.ceil(ms / SECOND_MS)));

/**
 * What the guard needs from caller-identity.js:
 *
 *   verifyCaller(req) -> Promise<{
 *     ok: boolean,               // may this request continue under `mode`
 *     mode: "enforce" | "monitor" | "off",
 *     installKey: string | null, // stable key for a VERIFIED uid (e.g. a hash of it); null when not verified
 *     appCheckKey: string | null,// stable key for a VERIFIED App Check token; null when not verified
 *     authTime: number | null,   // ID token auth_time claim in epoch SECONDS; null when unknown
 *     reason?: string | null,    // why a token didn't verify; ignored here
 *   }>
 *
 * - It must resolve, not throw, for missing, malformed, forged or expired
 *   tokens (ok: false in enforce mode). A throw means verification itself is
 *   broken (for example, keys can't be fetched) and the guard answers 503.
 * - Keys are non-null only for verified tokens. They must never be raw token
 *   values the guard could leak; the guard hashes them again and never logs or
 *   returns appCheckKey.
 * - An unknown mode is treated as "enforce". In enforce mode `ok: true`
 *   without both keys is refused with 401.
 * - In monitor and off modes, per-install and per-App-Check limits apply only
 *   when the uid is verified (installKey non-null). Otherwise only the network
 *   limit applies, so random tokens never create buckets (AC12).
 *
 * `killSwitch` is kill-switch.js's `{isOff(name, now)}`. `name` is
 * "showDetail" or "searchCatalog". `log.verifyFailed()` and
 * `log.killSwitchFailed()` run without arguments when those dependencies throw.
 *
 * The returned guard(req) runs steps 1-5 and resolves to one of:
 *   {ok: true, mode, installKey, authTime, newInstall, peer}
 * authTime is passed through in seconds. newInstall is only meaningful when
 * installKey is non-null (without a verified uid there's no auth time, so it
 * reads true).
 *   {ok: false, status: 503 | 401 | 429, body: {error}, retryAfterSeconds?, reason}
 * `peer` is clientPeer(req): reuse it for the Firestore network bucket and
 * never log its network. `reason` ("killSwitch", "network", "wide",
 * "unauthorized", "verifyFailed", "install", "appCheck", "instance",
 * "recommendations") is for aggregated counts; never send it to the client.
 * Set Retry-After from retryAfterSeconds.
 *
 * guard.admit(cap) is step 6, a per-instance cap, for a request the guard let
 * through that will now reach Firestore (not a cache hit, not one waiting on
 * an identical request already in flight). `cap` is "instance" (the default)
 * or "recommendations"; neither takes from the other. It returns {ok: true} or
 * the same 429 shape with the cap as its reason.
 *
 * `maxBuckets` caps the bucket entries across all tiers; each tier gets a
 * fixed share of it (TIER_SHARES) with its own eviction order.
 */
function createRequestGuard({name, killSwitch, verifyCaller, now = Date.now, clientPeer = defaultClientPeer,
  limits: overrides, maxBuckets = MAX_BUCKETS, log = {}} = {}) {
  const messages = MESSAGES[name];
  if (!messages) throw new TypeError("name must be showDetail or searchCatalog");
  if (typeof killSwitch?.isOff !== "function") throw new TypeError("killSwitch.isOff must be a function");
  if (typeof verifyCaller !== "function") throw new TypeError("verifyCaller must be a function");
  if (!Number.isSafeInteger(maxBuckets) || maxBuckets < 1) throw new TypeError("maxBuckets must be a positive integer");
  const limits = validLimits(overrides);
  const verifyFailed = log.verifyFailed ?? noop;
  const killSwitchFailed = log.killSwitchFailed ?? noop;

  // One map per tier, least recently used first, each with its own cap.
  const tiers = Object.keys(TIERS);
  const maps = Object.fromEntries(tiers.map(tier => [tier, new Map()]));
  const caps = Object.fromEntries(tiers.map(tier => [tier, Math.max(1, Math.floor(maxBuckets * TIER_SHARES[tier]))]));
  // The per-instance caps in use, by name.
  const instanceBuckets = new Map();
  // unverified: requests served outside enforce mode without a verified uid.
  const counts = {allowed: 0, unverified: 0, killSwitch: 0, network: 0, wide: 0, unauthorized: 0, verifyFailed: 0,
    install: 0, appCheck: 0, instance: 0, recommendations: 0};

  function bucketFor(tier, key, at) {
    const buckets = maps[tier];
    const mapKey = TIERS[tier] + digest(key);
    let entry = buckets.get(mapKey);
    if (entry) {
      buckets.delete(mapKey);
    } else {
      for (const oldest of buckets.keys()) {
        if (buckets.size < caps[tier]) break;
        buckets.delete(oldest);
      }
      entry = {tier, bucket: newBucket(limits[tier], at)};
    }
    buckets.set(mapKey, entry);
    refill(entry.bucket, limits[tier], at);
    return entry.bucket;
  }

  // Drops each tier's oldest entries that have refilled completely: they hold
  // no state.
  function sweep(at) {
    for (const tier of tiers) {
      let checked = 0;
      for (const [mapKey, {bucket}] of maps[tier]) {
        if (checked++ >= SWEEP_PER_REQUEST) break;
        refill(bucket, limits[tier], at);
        if (isFull(bucket, limits[tier])) maps[tier].delete(mapKey);
      }
    }
  }

  // Takes one token from every bucket, or none if any of them is empty.
  function take(pairs, at) {
    const held = pairs.map(([tier, key]) => ({tier, bucket: bucketFor(tier, key, at)}));
    const empty = held.filter(({bucket}) => bucket.short < 1 || bucket.long < 1);
    if (empty.length) {
      const worst = empty.reduce((a, b) => (waitMs(b.bucket, limits[b.tier]) > waitMs(a.bucket, limits[a.tier]) ? b : a));
      return {ok: false, tier: worst.tier, retryMs: waitMs(worst.bucket, limits[worst.tier])};
    }
    for (const {bucket} of held) {
      bucket.short -= 1;
      bucket.long -= 1;
    }
    return {ok: true};
  }

  function takeInstance(cap, at) {
    const limit = limits[cap];
    if (!instanceBuckets.has(cap)) instanceBuckets.set(cap, newBucket(limit, at));
    const bucket = instanceBuckets.get(cap);
    refill(bucket, limit, at);
    if (bucket.short < 1) return {ok: false, retryMs: waitMs(bucket, limit)};
    bucket.short -= 1;
    return {ok: true};
  }

  function refuse(reason, status) {
    counts[reason] += 1;
    const message = status === 401 ? UNAUTHORIZED : messages.unavailable;
    return {ok: false, status, body: {error: message}, reason};
  }

  function limited(reason, ms) {
    counts[reason] += 1;
    return {ok: false, status: 429, body: {error: messages.limited}, retryAfterSeconds: retryAfter(ms), reason};
  }

  // The verified identity the limits may key on, or null for a 401.
  function identityOf(result) {
    if (!isObject(result) || result.ok !== true) return null;
    const mode = MODES.has(result.mode) ? result.mode : "enforce";
    const installKey = usableKey(result.installKey);
    const appCheckKey = usableKey(result.appCheckKey);
    if (mode === "enforce" && (!installKey || !appCheckKey)) return null;
    const authTime = Number.isFinite(result.authTime) ? result.authTime : null;
    // Outside enforce mode, nothing keys on a token unless the uid verified.
    return {mode, installKey, appCheckKey: installKey ? appCheckKey : null, authTime};
  }

  async function guard(req) {
    const start = now();
    sweep(start);

    // Step 1. Fails closed if the switch can't answer.
    let off;
    try {
      off = await killSwitch.isOff(name, start);
    } catch {
      killSwitchFailed();
      off = true;
    }
    if (off !== false) return refuse("killSwitch", 503);

    // Step 2. Debited before any token is looked at, so it also counts the
    // requests that later steps refuse.
    const peer = clientPeer(req);
    const networkPairs = [["network", peer?.network ?? UNKNOWN_PEER]];
    const wide = wideNetwork(peer?.network);
    if (wide) networkPairs.push(["wide", wide]);
    const network = take(networkPairs, now());
    if (!network.ok) return limited(network.tier, network.retryMs);

    // Steps 3 and 4.
    let result;
    try {
      result = await verifyCaller(req);
    } catch {
      verifyFailed();
      return refuse("verifyFailed", 503);
    }
    const identity = identityOf(result);
    if (!identity) return refuse("unauthorized", 401);

    // Step 5.
    const at = now();
    const pairs = [];
    if (identity.installKey) pairs.push(["install", identity.installKey]);
    if (identity.appCheckKey) pairs.push(["appCheck", identity.appCheckKey]);
    if (pairs.length) {
      const caller = take(pairs, at);
      if (!caller.ok) return limited(caller.tier, caller.retryMs);
    }

    counts.allowed += 1;
    if (!identity.installKey) counts.unverified += 1;
    return {ok: true, mode: identity.mode, installKey: identity.installKey, authTime: identity.authTime,
      newInstall: isNewInstall(identity.authTime, at), peer};
  }

  /** Step 6: a per-instance cap, for a request about to reach Firestore. */
  guard.admit = (cap = "instance") => {
    if (!INSTANCE_CAPS.includes(cap)) throw new TypeError("Unknown per-instance cap");
    const capacity = takeInstance(cap, now());
    if (!capacity.ok) return limited(cap, capacity.retryMs);
    return {ok: true};
  };

  /** Bucket count and refusal counts since the instance started, for aggregated logs. */
  guard.stats = () => ({buckets: tiers.reduce((sum, tier) => sum + maps[tier].size, 0), counts: {...counts}});
  return guard;
}

module.exports = {createRequestGuard, isNewInstall, MESSAGES, UNAUTHORIZED, DEFAULT_LIMITS, NEW_INSTALL_WINDOW_MS,
  MAX_BUCKETS, TIER_SHARES};

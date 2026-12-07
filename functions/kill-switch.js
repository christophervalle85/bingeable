"use strict";

// The operator's stop for the catalog functions. The Firestore document
// `config/catalogKillSwitch` holds `{showDetail: bool, searchCatalog: bool}`;
// `true` switches that function off (it answers 503). Clients can't read or
// write `config/**` (no rule matches it); the budget handler only ever sets a
// switch, and only an operator clears one.

const KILL_SWITCH_DOC = "config/catalogKillSwitch";
const SWITCHES = Object.freeze(["showDetail", "searchCatalog"]);
// Each instance reads the document at most this often.
const REFRESH_MS = 30_000;
// When reads fail, the last value read is trusted until it is this old; after
// that the switch reads as off for every function (fail closed). Firestore
// being unreadable means hits can't be served anyway.
const STALE_LIMIT_MS = 5 * 60_000;
// A read that hasn't answered in this long counts as a failed read, so a hung
// Firestore call can't hold requests open.
const READ_TIMEOUT_MS = 2_000;
// While no usable value exists (a cold instance, or one past the stale limit)
// requests wait for the read, so it gets longer to answer: a slow first read
// is better than a 503. And a failed read there is retried after this short
// backoff instead of the full refresh interval.
const COLD_READ_TIMEOUT_MS = 5_000;
const COLD_RETRY_MS = 1_000;

const isObject = value => value !== null && typeof value === "object" && !Array.isArray(value);
const noop = () => {};

/**
 * The switches in a document's data. A missing document (null or undefined)
 * means nothing is switched off. A missing field means that function is on; a
 * field that isn't a boolean switches that function off. Data that isn't an
 * object returns null and counts as a failed read.
 */
function parseSwitches(data) {
  if (data === null || data === undefined) return {showDetail: false, searchCatalog: false};
  if (!isObject(data)) return null;
  const switches = {};
  for (const name of SWITCHES) switches[name] = data[name] === undefined ? false : data[name] !== false;
  return switches;
}

function withTimeout(promise, ms) {
  let timer;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(() => reject(Object.assign(new Error("Kill switch read timed out"), {timedOut: true})), ms);
  });
  return Promise.race([promise, timeout]).finally(() => clearTimeout(timer));
}

/**
 * `readDoc()` resolves to the data of `config/catalogKillSwitch`, or null when
 * the document doesn't exist (see readKillSwitchDoc).
 *
 * `log.readFailed({reason, code})` runs on every failed read: reason is
 * "error", "timeout" or "malformed"; code is the error's own code when it has
 * a string or number one. No messages or document contents are passed.
 *
 * `isOff(name, now)` (now in epoch ms) answers for "showDetail" or
 * "searchCatalog":
 * - A cold instance (no successful read yet) awaits a read before answering;
 *   if that read fails, it is off. While no usable value exists, a failed
 *   read is retried by the first call `coldRetryMs` or more after it started
 *   (not after `refreshMs`), and the read may take `coldReadTimeoutMs`.
 * - At most one read is in flight. A read starts when a call arrives
 *   `refreshMs` or more after the last read started. Once a value exists,
 *   that call and any call made during the read answer from the last known
 *   value without waiting, so a refresh never adds latency. A switch set in
 *   Firestore is seen by the first call after the refresh that read it, so
 *   within `refreshMs` plus one read plus the next request.
 * - A read that times out stops holding requests, but its result is still
 *   applied if it arrives later and no newer read has been applied since. So
 *   a slow first read ends the 503s as soon as it lands.
 * - A failed read keeps the last value until it is `staleLimitMs` older than
 *   the start of the read that produced it; then every function is off. A
 *   value that old is no longer usable, so a call then waits for a read, as a
 *   cold instance does (an instance that sat idle past the limit re-reads
 *   before answering instead of failing closed on a healthy database).
 */
function createKillSwitch({readDoc, refreshMs = REFRESH_MS, staleLimitMs = STALE_LIMIT_MS,
  readTimeoutMs = READ_TIMEOUT_MS, coldReadTimeoutMs = COLD_READ_TIMEOUT_MS, coldRetryMs = COLD_RETRY_MS,
  log = {}} = {}) {
  if (typeof readDoc !== "function") throw new TypeError("readDoc must be a function");
  for (const [label, value] of Object.entries({refreshMs, staleLimitMs, readTimeoutMs, coldReadTimeoutMs, coldRetryMs})) {
    if (!Number.isFinite(value) || value <= 0) throw new TypeError(`${label} must be a positive number`);
  }
  const readFailed = log.readFailed ?? noop;
  let switches = null;
  let lastSuccessAt = -Infinity;
  let lastAttemptAt = -Infinity;
  let inflight = null;
  // Reads are numbered; a result is applied only if no later read's result
  // has been applied, so a late answer can never overwrite a newer one.
  let started = 0;
  let applied = 0;

  const usable = now => switches !== null && now - lastSuccessAt <= staleLimitMs;

  // Never rejects: failures are reported through log.readFailed and leave the
  // last value in place.
  function read(at) {
    if (inflight) return inflight;
    lastAttemptAt = at;
    const id = ++started;
    const timeoutMs = usable(at) ? readTimeoutMs : coldReadTimeoutMs;
    let timedOut = false;
    // The read itself, which may finish after the timeout released the callers.
    const outcome = Promise.resolve().then(() => readDoc()).then(data => {
      const parsed = parseSwitches(data);
      if (!parsed) return {reason: "malformed", code: null};
      if (id > applied) {
        applied = id;
        switches = parsed;
        lastSuccessAt = at;
      }
      return null;
    }, error => {
      const code = typeof error?.code === "string" || typeof error?.code === "number" ? error.code : null;
      return {reason: "error", code};
    }).then(failure => {
      // A read that already timed out was reported then.
      if (failure && !timedOut) readFailed(failure);
    });
    inflight = withTimeout(outcome, timeoutMs)
      .catch(() => {
        timedOut = true;
        readFailed({reason: "timeout", code: null});
      })
      .finally(() => {
        inflight = null;
      });
    return inflight;
  }

  async function isOff(name, now) {
    if (!SWITCHES.includes(name)) throw new TypeError("Unknown kill switch");
    if (!Number.isFinite(now)) throw new TypeError("now must be a number");
    // A clock that moved backwards counts as due, so it can't stall refreshes.
    const interval = usable(now) ? refreshMs : coldRetryMs;
    const due = now - lastAttemptAt >= interval || now < lastAttemptAt;
    if (due) read(now);
    if (!usable(now) && inflight) await inflight;
    if (!usable(now)) return true;
    return switches[name];
  }

  /** For tests and diagnostics; never includes document contents beyond the switches. */
  function state() {
    return {switches: switches && {...switches}, lastSuccessAt, lastAttemptAt, reading: inflight !== null};
  }

  return {isOff, state};
}

/**
 * readDoc for createKillSwitch, from an Admin Firestore instance: the
 * document's data, or null when it doesn't exist.
 */
async function readKillSwitchDoc(db) {
  const snapshot = await db.doc(KILL_SWITCH_DOC).get();
  return snapshot.exists ? snapshot.data() : null;
}

// An instant from a Firestore Timestamp, a Date or an RFC 3339 string; NaN
// for anything else, which counts as "not cleared".
function instantOf(value) {
  if (typeof value === "string") return Date.parse(value);
  if (value instanceof Date) return value.getTime();
  if (typeof value?.toMillis === "function") {
    const ms = value.toMillis();
    return Number.isFinite(ms) ? ms : NaN;
  }
  return NaN;
}

/**
 * The budget shutoff's writer (setKillSwitch in budget-shutoff.js). In one
 * transaction on `config/catalogKillSwitch`:
 * - If the document's `clearedForInterval` is the same instant as
 *   `costIntervalStart` (compared as parsed instants, so "…T08:00:00Z" and
 *   "…T08:00:00.000Z" match), an operator cleared the switch for this billing
 *   period. An unparseable value counts as not cleared. Then:
 *   - without a numeric `clearedAtCost`, nothing is written for the rest of
 *     the month;
 *   - with one, nothing is written while `costAmount < clearedAtCost +
 *     thresholdAmount`; at or above that the switch trips again (reason
 *     "rearmed"), so a clear buys one more threshold of spend, not a month.
 * - If both switches are already on for this same interval, nothing is
 *   written, so duplicate messages keep the first `trippedAt`.
 * - Otherwise it merges `{showDetail: true, searchCatalog: true, trippedAt,
 *   trippedCostAmount, trippedInterval}`. `trippedInterval` is the message's
 *   `costIntervalStart` verbatim, for an operator to copy into
 *   `clearedForInterval`. It merges (never replaces) and never writes false.
 *
 * `db` needs `doc(path)` and `runTransaction(fn)` (fn gets `tx` with
 * `get(ref)` and `set(ref, data, {merge: true})`).
 *
 * `thresholdAmount` is the shutoff threshold (the same one the budget
 * handler compares against), required for the re-arm rule.
 *
 * @returns {Promise<{action: "tripped" | "skipped",
 *   reason: null | "rearmed" | "cleared_for_interval" | "already_tripped"}>}
 */
async function tripKillSwitch(db, {costAmount, costIntervalStart}, {now = Date.now, thresholdAmount} = {}) {
  if (typeof thresholdAmount !== "number" || !Number.isFinite(thresholdAmount) || thresholdAmount <= 0) {
    throw new TypeError("thresholdAmount must be a positive number");
  }
  const interval = instantOf(costIntervalStart);
  if (typeof costIntervalStart !== "string" || !Number.isFinite(interval)) {
    throw new TypeError("costIntervalStart must be an RFC 3339 time");
  }
  if (typeof costAmount !== "number" || !Number.isFinite(costAmount)) throw new TypeError("costAmount must be a number");
  const ref = db.doc(KILL_SWITCH_DOC);
  return db.runTransaction(async tx => {
    const snapshot = await tx.get(ref);
    const data = snapshot.exists ? snapshot.data() : null;
    const current = isObject(data) ? data : {};
    let rearmed = false;
    if (instantOf(current.clearedForInterval) === interval) {
      const clearedAt = current.clearedAtCost;
      if (typeof clearedAt !== "number" || !Number.isFinite(clearedAt) || costAmount < clearedAt + thresholdAmount) {
        return {action: "skipped", reason: "cleared_for_interval"};
      }
      rearmed = true;
    }
    if (current.showDetail === true && current.searchCatalog === true && instantOf(current.trippedInterval) === interval) {
      return {action: "skipped", reason: "already_tripped"};
    }
    tx.set(ref, {showDetail: true, searchCatalog: true, trippedAt: new Date(now()), trippedCostAmount: costAmount,
      trippedInterval: costIntervalStart}, {merge: true});
    return {action: "tripped", reason: rearmed ? "rearmed" : null};
  });
}

module.exports = {createKillSwitch, parseSwitches, readKillSwitchDoc, tripKillSwitch, KILL_SWITCH_DOC, SWITCHES,
  REFRESH_MS, STALE_LIMIT_MS, READ_TIMEOUT_MS, COLD_READ_TIMEOUT_MS, COLD_RETRY_MS};

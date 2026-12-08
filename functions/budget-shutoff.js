"use strict";

// Automatic shutoff from a Cloud Billing budget notification. See
// docs/specs/catalog-abuse-protection.md, Layer 5.
//
// The handler only ever turns the catalog kill switches on. It never clears
// them and never touches billing. Each message is judged on its own, so
// duplicates and out-of-order delivery can't flip the switch back.
//
// Budget notifications (schemaVersion "1.0") carry the attributes
// billingAccountId, budgetId and schemaVersion, and JSON data with costAmount,
// costIntervalStart (RFC 3339), budgetAmount, currencyCode and, once crossed,
// alertThresholdExceeded. Monthly budget periods start at local midnight on the
// 1st in the billing account's reporting zone (US Pacific by default), so the
// interval check below works for any UTC offset instead of assuming one.

const NUMBER = /^\d+(\.\d+)?$/;
const HOUR_MS = 60 * 60 * 1000;
// Real UTC offsets run from -12:00 to +14:00.
const MAX_OFFSET_MS = 14 * HOUR_MS;

function nonEmptyString(value, name) {
  if (typeof value !== "string" || value.trim() === "") {
    throw new TypeError(`createBudgetShutoff needs ${name}`);
  }
  return value;
}

// A cost as a finite, non-negative number. Accepts a numeric string too.
function amount(value) {
  if (typeof value === "number") return Number.isFinite(value) && value >= 0 ? value : null;
  if (typeof value === "string" && NUMBER.test(value.trim())) return Number(value.trim());
  return null;
}

/**
 * Whether a monthly period that started at `startMs` (midnight on the 1st in
 * some zone) is the one in progress at `nowMs`. The period's month is the UTC
 * month of start + 14 h, which is right for every real offset. The period is
 * treated as ending one hour before start + that month's length: a DST change
 * can move the real end by an hour either way, and erring early only ignores
 * messages from the last hour of a month, never trips the switch on a stale one.
 *
 * @param {number} startMs
 * @param {number} nowMs
 */
function isCurrentMonthlyInterval(startMs, nowMs) {
  const nominal = new Date(startMs + MAX_OFFSET_MS);
  const year = nominal.getUTCFullYear();
  const month = nominal.getUTCMonth();
  const firstOfMonth = Date.UTC(year, month, 1);
  if (Math.abs(startMs - firstOfMonth) > MAX_OFFSET_MS) return false;
  const length = Date.UTC(year, month + 1, 1) - firstOfMonth;
  return nowMs >= startMs && nowMs < startMs + length - HOUR_MS;
}

/**
 * @typedef {object} ShutoffResult
 * @property {"kill_switch_set" | "ignored"} action
 * @property {null | "other_budget" | "other_billing_account" | "malformed" | "other_currency"
 *   | "not_current_interval" | "below_threshold"} reason Why nothing was done; null when the switch was set.
 * @property {number | null} costAmount The reported cost, when readable. For logs.
 */

/**
 * Creates the budget notification handler.
 *
 * Only MONTHLY budgets are supported: a message counts only if its
 * costIntervalStart is the start of the calendar month in progress (see
 * isCurrentMonthlyInterval). Quarterly, yearly or custom-period budgets
 * would have every message ignored as "not_current_interval". Only USD
 * budgets are supported: any other currencyCode is ignored as
 * "other_currency", since the threshold is in US dollars.
 *
 * @param {object} deps
 * @param {string} deps.budgetId Only notifications for this budget count.
 * @param {string} deps.billingAccountId Only notifications for this billing account count.
 * @param {number} deps.thresholdAmount Shut off at or above this cost for the
 *   current period, in the budget's currency (dev: 25 per month).
 * @param {(on: {showDetail: true, searchCatalog: true},
 *   context: {costAmount: number, costIntervalStart: string, budgetId: string}) => Promise<void>} deps.setKillSwitch
 *   Turns both switches on. Must be idempotent and must only ever write `true`
 *   (merge; never replace the document). A rejection propagates so the
 *   message can be retried.
 * @param {() => number} [deps.now] Milliseconds since the epoch. Defaults to Date.now.
 * @returns {(message: {attributes?: Record<string, string>, json?: unknown}) => Promise<ShutoffResult>}
 *   Takes the Pub/Sub message (`event.data.message` in onMessagePublished).
 *   Malformed or unrelated messages resolve as "ignored"; they are never retried.
 */
function createBudgetShutoff({budgetId, billingAccountId, thresholdAmount, setKillSwitch, now = Date.now} = {}) {
  nonEmptyString(budgetId, "budgetId");
  nonEmptyString(billingAccountId, "billingAccountId");
  if (typeof thresholdAmount !== "number" || !Number.isFinite(thresholdAmount) || thresholdAmount <= 0) {
    throw new TypeError("createBudgetShutoff needs a positive thresholdAmount");
  }
  if (typeof setKillSwitch !== "function") throw new TypeError("createBudgetShutoff needs setKillSwitch");
  if (typeof now !== "function") throw new TypeError("createBudgetShutoff needs now() to be a function");

  const ignored = (reason, costAmount = null) => ({action: "ignored", reason, costAmount});

  return async function handleBudgetMessage(message) {
    const attributes = message?.attributes ?? {};
    if (attributes.budgetId !== budgetId) return ignored("other_budget");
    if (attributes.billingAccountId !== billingAccountId) return ignored("other_billing_account");

    let data;
    try {
      // firebase-functions' Message.json is a getter that throws on bad JSON.
      data = message.json;
    } catch {
      return ignored("malformed");
    }
    if (data === null || typeof data !== "object" || Array.isArray(data)) return ignored("malformed");

    const costAmount = amount(data.costAmount);
    const start = typeof data.costIntervalStart === "string" ? Date.parse(data.costIntervalStart) : NaN;
    if (costAmount === null || !Number.isFinite(start)) return ignored("malformed", costAmount);
    // The threshold is in US dollars; an amount in another currency can't be compared with it.
    if (data.currencyCode !== "USD") return ignored("other_currency", costAmount);

    // Only the monthly period in progress counts: a late message about last
    // month, or one dated in the future, can't trip the switch.
    if (!isCurrentMonthlyInterval(start, now())) return ignored("not_current_interval", costAmount);
    if (costAmount < thresholdAmount) return ignored("below_threshold", costAmount);

    await setKillSwitch({showDetail: true, searchCatalog: true},
      {costAmount, costIntervalStart: data.costIntervalStart, budgetId});
    return {action: "kill_switch_set", reason: null, costAmount};
  };
}

module.exports = {createBudgetShutoff, isCurrentMonthlyInterval};

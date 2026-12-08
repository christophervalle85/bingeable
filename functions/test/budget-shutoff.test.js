"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const {createBudgetShutoff, isCurrentMonthlyInterval} = require("../budget-shutoff");

const BUDGET = "budget-dev-123";
const ACCOUNT = "01ABCD-234567-89EF01";
const THRESHOLD = 25;
// 2026-12-15 12:00 UTC; December's period started at 00:00 Pacific (08:00 UTC).
const NOW = Date.parse("2026-12-15T12:00:00Z");
const DECEMBER = "2026-12-01T08:00:00Z";
const NOVEMBER = "2026-11-01T07:00:00Z";

function message(data, attributes = {}) {
  return {
    attributes: {billingAccountId: ACCOUNT, budgetId: BUDGET, schemaVersion: "1.0", ...attributes},
    json: {budgetDisplayName: "Bingeable dev", costAmount: 30.12, costIntervalStart: DECEMBER, budgetAmount: 50,
      budgetAmountType: "SPECIFIED_AMOUNT", currencyCode: "USD", ...data},
  };
}

// A stand-in for the kill-switch document that merges like Firestore would and
// records every write.
function harness({now = () => NOW, failWrites = 0} = {}) {
  const doc = {};
  const writes = [];
  let failures = failWrites;
  const handle = createBudgetShutoff({budgetId: BUDGET, billingAccountId: ACCOUNT, thresholdAmount: THRESHOLD, now,
    setKillSwitch: async (on, context) => {
      if (failures > 0) {
        failures -= 1;
        throw new Error("firestore unavailable");
      }
      writes.push({on, context});
      Object.assign(doc, on);
    }});
  return {handle, doc, writes};
}

test("AC8: a current-period message at or over the threshold turns both switches on", async () => {
  for (const costAmount of [25, 25.01, 30.12, 1000]) {
    const {handle, doc, writes} = harness();
    const result = await handle(message({costAmount}));
    assert.deepEqual(result, {action: "kill_switch_set", reason: null, costAmount});
    assert.deepEqual(doc, {showDetail: true, searchCatalog: true});
    assert.deepEqual(writes, [{on: {showDetail: true, searchCatalog: true},
      context: {costAmount, costIntervalStart: DECEMBER, budgetId: BUDGET}}]);
  }
});

test("AC8: under-threshold messages never write", async () => {
  for (const costAmount of [0, 10, 24.99]) {
    const {handle, writes} = harness();
    assert.deepEqual(await handle(message({costAmount})), {action: "ignored", reason: "below_threshold", costAmount});
    assert.equal(writes.length, 0);
  }
});

test("the handler compares the cost itself and ignores Google's threshold flag", async () => {
  const {handle, writes} = harness();
  assert.equal((await handle(message({costAmount: 5, alertThresholdExceeded: 1.0}))).action, "ignored");
  assert.equal((await handle(message({costAmount: 26, alertThresholdExceeded: undefined}))).action, "kill_switch_set");
  assert.equal(writes.length, 1);
});

test("AC8: other budgets and billing accounts are ignored", async () => {
  const {handle, writes} = harness();
  const cases = [
    [{budgetId: "someone-else"}, "other_budget"],
    [{budgetId: undefined}, "other_budget"],
    [{budgetId: ""}, "other_budget"],
    [{billingAccountId: "000000-000000-000000"}, "other_billing_account"],
    [{billingAccountId: undefined}, "other_billing_account"],
  ];
  for (const [attributes, reason] of cases) {
    const result = await handle(message({costAmount: 1000}, attributes));
    assert.equal(result.action, "ignored", JSON.stringify(attributes));
    assert.equal(result.reason, reason);
  }
  assert.deepEqual(await handle({json: {costAmount: 1000, costIntervalStart: DECEMBER}}),
    {action: "ignored", reason: "other_budget", costAmount: null});
  assert.equal(writes.length, 0);
});

test("AC8: messages for another period are ignored, however late they arrive", async () => {
  const {handle, writes} = harness();
  for (const start of [NOVEMBER, "2025-12-01T08:00:00Z", "2027-01-01T08:00:00Z", "2026-12-16T08:00:00Z"]) {
    const result = await handle(message({costAmount: 1000, costIntervalStart: start}));
    assert.deepEqual(result, {action: "ignored", reason: "not_current_interval", costAmount: 1000}, start);
  }
  assert.equal(writes.length, 0);
});

test("AC8: duplicates and out-of-order delivery never clear or flip the switch", async () => {
  const {handle, doc, writes} = harness();
  const sequence = [
    message({costAmount: 12}),
    message({costAmount: 31}),
    message({costAmount: 31}), // duplicate delivery
    message({costAmount: 18}), // older message arriving late
    message({costAmount: 40, costIntervalStart: NOVEMBER}), // previous period
    message({costAmount: 0}),
    message({costAmount: 26}),
  ];
  const actions = [];
  for (const m of sequence) {
    actions.push((await handle(m)).action);
    if (actions.includes("kill_switch_set")) assert.deepEqual(doc, {showDetail: true, searchCatalog: true});
  }
  assert.deepEqual(actions, ["ignored", "kill_switch_set", "kill_switch_set", "ignored", "ignored", "ignored",
    "kill_switch_set"]);
  // Every write sets both switches on; none carries false.
  for (const write of writes) assert.deepEqual(write.on, {showDetail: true, searchCatalog: true});
});

test("an operator's manual clear isn't undone by under-threshold or stale messages", async () => {
  const {handle, doc} = harness();
  await handle(message({costAmount: 30}));
  doc.showDetail = false;
  doc.searchCatalog = false;
  for (const m of [message({costAmount: 3}), message({costAmount: 99, costIntervalStart: NOVEMBER})]) await handle(m);
  assert.deepEqual(doc, {showDetail: false, searchCatalog: false});
});

test("malformed payloads are ignored and never write", async () => {
  const {handle, writes} = harness();
  const bad = [
    {costAmount: "lots"}, {costAmount: -1}, {costAmount: NaN}, {costAmount: Infinity}, {costAmount: null},
    {costAmount: undefined}, {costAmount: "1e9"}, {costIntervalStart: "yesterday"}, {costIntervalStart: 1764576000000},
    {costIntervalStart: undefined},
  ];
  for (const data of bad) {
    const result = await handle(message(data));
    assert.equal(result.action, "ignored", JSON.stringify(data));
    assert.equal(result.reason, "malformed", JSON.stringify(data));
  }
  for (const json of [null, "text", 42, [1, 2]]) {
    assert.equal((await handle({...message({}), json})).reason, "malformed", JSON.stringify(json));
  }
  const throwing = {attributes: message({}).attributes, get json() { throw new SyntaxError("Unexpected token"); }};
  assert.equal((await handle(throwing)).reason, "malformed");
  assert.equal((await handle(undefined)).reason, "other_budget");
  assert.equal(writes.length, 0);
});

test("a numeric string cost is accepted", async () => {
  const {handle} = harness();
  assert.equal((await handle(message({costAmount: "25.00"}))).action, "kill_switch_set");
  assert.equal((await handle(message({costAmount: " 3.5 "}))).reason, "below_threshold");
});

test("a failed write rejects so Pub/Sub can retry, and the retry sets the switch", async () => {
  const {handle, doc} = harness({failWrites: 1});
  await assert.rejects(handle(message({costAmount: 30})), /firestore unavailable/);
  assert.deepEqual(doc, {});
  assert.equal((await handle(message({costAmount: 30}))).action, "kill_switch_set");
  assert.deepEqual(doc, {showDetail: true, searchCatalog: true});
});

test("the threshold is configuration, not a constant", async () => {
  const writes = [];
  const handle = createBudgetShutoff({budgetId: BUDGET, billingAccountId: ACCOUNT, thresholdAmount: 100,
    now: () => NOW, setKillSwitch: async on => { writes.push(on); }});
  assert.equal((await handle(message({costAmount: 30}))).reason, "below_threshold");
  assert.equal((await handle(message({costAmount: 100}))).action, "kill_switch_set");
  assert.equal(writes.length, 1);
});

test("the factory rejects missing or unusable configuration", () => {
  const good = {budgetId: BUDGET, billingAccountId: ACCOUNT, thresholdAmount: 25, setKillSwitch: async () => {}};
  assert.doesNotThrow(() => createBudgetShutoff(good));
  for (const override of [{budgetId: ""}, {budgetId: undefined}, {billingAccountId: " "}, {thresholdAmount: 0},
    {thresholdAmount: -5}, {thresholdAmount: "25"}, {thresholdAmount: NaN}, {thresholdAmount: Infinity},
    {setKillSwitch: undefined}, {now: 123}]) {
    assert.throws(() => createBudgetShutoff({...good, ...override}), TypeError, JSON.stringify(override));
  }
  assert.throws(() => createBudgetShutoff(), TypeError);
});

test("the current period is found for any UTC offset and month length", () => {
  const at = iso => Date.parse(iso);
  // Pacific (PST/PDT), UTC, and the extreme offsets.
  assert.ok(isCurrentMonthlyInterval(at("2026-12-01T08:00:00Z"), at("2026-12-01T08:00:00Z")));
  assert.ok(isCurrentMonthlyInterval(at("2026-12-01T08:00:00Z"), at("2027-01-01T06:59:59Z")));
  // The last hour of a period is treated as over, so a DST shift can't make a
  // stale period look current.
  assert.ok(!isCurrentMonthlyInterval(at("2026-12-01T08:00:00Z"), at("2027-01-01T07:00:00Z")));
  assert.ok(!isCurrentMonthlyInterval(at("2026-12-01T08:00:00Z"), at("2027-01-01T08:00:00Z")));
  // March starts in PST (08:00Z) and April in PDT (07:00Z): a late March
  // message during April's first hour is ignored.
  assert.ok(!isCurrentMonthlyInterval(at("2027-03-01T08:00:00Z"), at("2027-04-01T07:30:00Z")));
  // November starts in PDT (07:00Z) and December in PST (08:00Z).
  assert.ok(isCurrentMonthlyInterval(at("2026-11-01T07:00:00Z"), at("2026-12-01T05:59:00Z")));
  assert.ok(!isCurrentMonthlyInterval(at("2026-12-01T08:00:00Z"), at("2026-12-01T07:59:59Z")));
  assert.ok(isCurrentMonthlyInterval(at("2026-07-01T07:00:00Z"), at("2026-07-31T23:00:00Z")));
  assert.ok(isCurrentMonthlyInterval(at("2026-12-01T00:00:00Z"), at("2026-12-31T22:59:59Z")));
  assert.ok(isCurrentMonthlyInterval(at("2026-11-30T10:00:00Z"), at("2026-12-15T00:00:00Z")), "UTC+14");
  assert.ok(isCurrentMonthlyInterval(at("2026-12-01T12:00:00Z"), at("2026-12-15T00:00:00Z")), "UTC-12");
  // February, including a leap year.
  assert.ok(isCurrentMonthlyInterval(at("2027-02-01T08:00:00Z"), at("2027-03-01T06:59:00Z")));
  assert.ok(!isCurrentMonthlyInterval(at("2027-02-01T08:00:00Z"), at("2027-03-01T08:00:00Z")));
  assert.ok(isCurrentMonthlyInterval(at("2028-02-01T08:00:00Z"), at("2028-02-29T20:00:00Z")));
  // A start that isn't near the 1st isn't a monthly period.
  assert.ok(!isCurrentMonthlyInterval(at("2026-12-10T08:00:00Z"), at("2026-12-15T00:00:00Z")));
});

test("a message delivered just after the month turns over is ignored", async () => {
  const justAfter = Date.parse("2027-01-01T08:00:01Z"); // 00:00:01 Pacific, January 1
  const {handle, writes} = harness({now: () => justAfter});
  assert.equal((await handle(message({costAmount: 1000}))).reason, "not_current_interval");
  assert.equal((await handle(message({costAmount: 1000, costIntervalStart: "2027-01-01T08:00:00Z"}))).action,
    "kill_switch_set");
  assert.equal(writes.length, 1);
});

test("only USD budgets count: another or missing currency is ignored and never writes", async () => {
  const {handle, writes} = harness();
  for (const currencyCode of ["EUR", "usd", "", null, undefined, 840]) {
    assert.deepEqual(await handle(message({costAmount: 999, currencyCode})),
      {action: "ignored", reason: "other_currency", costAmount: 999}, String(currencyCode));
  }
  assert.equal(writes.length, 0);
  assert.equal((await handle(message({costAmount: 999}))).action, "kill_switch_set");
});

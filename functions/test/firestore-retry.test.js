"use strict";

const assert = require("node:assert/strict");
const test = require("node:test");
const {isTransientFirestoreError, withTransientRetry, createRetryBudget} = require("../firestore-retry");

const coded = (code, message = "failure") => Object.assign(new Error(message), {code});
const CLOSED = coded(3, "3 INVALID_ARGUMENT: Transaction is invalid or closed");

// A clock that only moves when the code under test sleeps.
function fakeTime() {
  const time = {now: 0, sleeps: []};
  time.clock = () => time.now;
  time.sleep = async ms => { time.sleeps.push(ms); time.now += ms; };
  return time;
}

test("AC16: only ABORTED, UNAVAILABLE, DEADLINE_EXCEEDED and the emulator's closed transaction are transient", () => {
  for (const error of [coded(10), coded(14), coded(4), CLOSED, coded(3, "Transaction has expired")]) {
    assert.equal(isTransientFirestoreError(error), true, error.message + " " + error.code);
  }
  for (const error of [coded(8, "RESOURCE_EXHAUSTED"), coded(3, "INVALID_ARGUMENT: bad field"), new Error("no code"),
    coded("ABORTED"), coded(7), coded(13), null, undefined, "aborted"]) {
    assert.equal(isTransientFirestoreError(error), false, String(error?.message ?? error));
  }
});

test("AC16: a closed transaction, then success, returns the result after one retry", async () => {
  for (const error of [CLOSED, coded(10), coded(14), coded(4)]) {
    const time = fakeTime();
    const retries = [];
    let calls = 0;
    const result = await withTransientRetry(async attempt => {
      calls++;
      if (attempt === 1) throw error;
      return "owner";
    }, {sleep: time.sleep, clock: time.clock, random: () => 0.5, onRetry: info => retries.push(info),
      retryBudget: createRetryBudget({clock: time.clock})});
    assert.equal(result, "owner");
    assert.equal(calls, 2);
    assert.deepEqual(retries, [{code: error.code, attempt: 1}]);
    assert.deepEqual(time.sleeps, [25]); // Full jitter: 0.5 x min(400, 50).
  }
});

test("AC16: non-transient errors are thrown at once, unchanged", async () => {
  for (const error of [coded(8, "RESOURCE_EXHAUSTED"), coded(3, "INVALID_ARGUMENT"), new Error("no code")]) {
    let calls = 0;
    await assert.rejects(withTransientRetry(async () => { calls++; throw error; }, {sleep: async () => assert.fail("slept")}),
      thrown => thrown === error);
    assert.equal(calls, 1);
  }
});

test("AC16: three transient failures give up after 3 attempts with growing, capped, jittered backoff", async () => {
  const time = fakeTime();
  let calls = 0;
  await assert.rejects(withTransientRetry(async () => { calls++; throw coded(10); },
    {sleep: time.sleep, clock: time.clock, random: () => 0.999, retryBudget: createRetryBudget({clock: time.clock})}),
  {code: 10});
  assert.equal(calls, 3);
  assert.deepEqual(time.sleeps, [49, 99]);
  // The cap applies to later attempts.
  const capped = fakeTime();
  await assert.rejects(withTransientRetry(async () => { throw coded(14); },
    {attempts: 6, sleep: capped.sleep, clock: capped.clock, random: () => 0.999, retryBudget: null}));
  assert.deepEqual(capped.sleeps, [49, 99, 199, 399, 399]);
});

test("AC16: no new attempt starts after 3 s in total", async () => {
  const time = fakeTime();
  const starts = [];
  // Each attempt takes 1.6 s: the third would start after 3 s, so it never runs.
  await assert.rejects(withTransientRetry(async () => { starts.push(time.now); time.now += 1600; throw coded(4); },
    {sleep: time.sleep, clock: time.clock, random: () => 0, retryBudget: null}), {code: 4});
  assert.deepEqual(starts, [0, 1600]);
  // A shared start time (one claim, several operations) counts from then.
  const early = fakeTime();
  early.now = 2900;
  let tries = 0;
  await assert.rejects(withTransientRetry(async () => { tries++; early.now += 200; throw coded(10); },
    {startedAt: 0, sleep: early.sleep, clock: early.clock, random: () => 0, retryBudget: null}));
  assert.equal(tries, 1);
});

test("AC16: once the per-instance retry budget is spent, the next transient error fails at once", async () => {
  const time = fakeTime();
  const budget = createRetryBudget({perSecond: 10, clock: time.clock});
  let calls = 0;
  const flaky = () => withTransientRetry(async attempt => { calls++; if (attempt === 1) throw coded(10); return "ok"; },
    {sleep: async () => {}, clock: time.clock, random: () => 0, retryBudget: budget});
  for (let i = 0; i < 10; i++) assert.equal(await flaky(), "ok");
  assert.equal(calls, 20);
  await assert.rejects(flaky(), {code: 10});
  assert.equal(calls, 21, "no retry without budget");
  // The budget refills at 10 a second.
  time.now += 100;
  assert.equal(await flaky(), "ok");
});

test("the retry budget refuses bad settings and ignores a clock moving backwards", () => {
  assert.throws(() => createRetryBudget({perSecond: 0}), TypeError);
  assert.throws(() => createRetryBudget({burst: 0}), TypeError);
  let now = 1000;
  const budget = createRetryBudget({perSecond: 1, burst: 1, clock: () => now});
  assert.equal(budget.take(), true);
  now = 0;
  assert.equal(budget.take(), false);
  now = 1000;
  assert.equal(budget.take(), false);
  now = 2000;
  assert.equal(budget.take(), true);
});

test("lock contention (ABORTED and the closed-transaction error) keeps the 3 s limit unless a wider window is injected", async () => {
  // Production: the default window is the spec's 3 s for every code.
  const strict = fakeTime();
  let strictCalls = 0;
  await assert.rejects(withTransientRetry(async () => { strictCalls++; strict.now += 8000; throw CLOSED; },
    {sleep: strict.sleep, clock: strict.clock, random: () => 0, retryBudget: null}), thrown => thrown === CLOSED);
  assert.equal(strictCalls, 1);
  // Tests and the local fixture inject 15 s: the emulator reports the closed
  // transaction about 8 s in, after the SDK's own retry of a lock conflict.
  const time = fakeTime();
  const starts = [];
  const result = await withTransientRetry(async attempt => {
    starts.push(time.now);
    if (attempt === 1) { time.now += 8000; throw CLOSED; }
    return "owner";
  }, {contentionBudgetMs: 15000, sleep: time.sleep, clock: time.clock, random: () => 0, retryBudget: null});
  assert.equal(result, "owner");
  assert.deepEqual(starts, [0, 8000]);
  // ABORTED too: the emulator's lock timeout arrives 4-5 s in.
  const aborted = fakeTime();
  const abortedStarts = [];
  assert.equal(await withTransientRetry(async attempt => {
    abortedStarts.push(aborted.now);
    if (attempt === 1) { aborted.now += 5000; throw coded(10); }
    return "admitted";
  }, {contentionBudgetMs: 15000, sleep: aborted.sleep, clock: aborted.clock, random: () => 0, retryBudget: null}),
  "admitted");
  assert.deepEqual(abortedStarts, [0, 5000]);
  // Without the injection ABORTED 5 s in is final.
  const strictAborted = fakeTime();
  let strictAbortedCalls = 0;
  await assert.rejects(withTransientRetry(async () => { strictAbortedCalls++; strictAborted.now += 5000; throw coded(10); },
    {sleep: strictAborted.sleep, clock: strictAborted.clock, random: () => 0, retryBudget: null}), {code: 10});
  assert.equal(strictAbortedCalls, 1);
  // Past 15 s, or past the attempt cap, it gives up like any other error.
  const late = fakeTime();
  let calls = 0;
  await assert.rejects(withTransientRetry(async () => { calls++; late.now += 16000; throw CLOSED; },
    {contentionBudgetMs: 15000, sleep: late.sleep, clock: late.clock, random: () => 0, retryBudget: null}),
  thrown => thrown === CLOSED);
  assert.equal(calls, 1);
  calls = 0;
  await assert.rejects(withTransientRetry(async () => { calls++; throw CLOSED; },
    {sleep: async () => {}, random: () => 0, retryBudget: null}));
  assert.equal(calls, 3);
  // UNAVAILABLE and DEADLINE_EXCEEDED keep the 3 s window.
  for (const code of [14, 4]) {
    const slow = fakeTime();
    calls = 0;
    await assert.rejects(withTransientRetry(async () => { calls++; slow.now += 8000; throw coded(code); },
      {contentionBudgetMs: 15000, sleep: slow.sleep, clock: slow.clock, random: () => 0, retryBudget: null}), {code});
    assert.equal(calls, 1);
  }
});

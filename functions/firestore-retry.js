"use strict";

const {setTimeout: sleepFor} = require("node:timers/promises");

// gRPC status codes, as Firestore errors carry them in `code`.
const INVALID_ARGUMENT = 3;
const DEADLINE_EXCEEDED = 4;
const ABORTED = 10;
const UNAVAILABLE = 14;
const RETRIED_CODES = new Set([ABORTED, UNAVAILABLE, DEADLINE_EXCEEDED]);
// The emulator reports a transaction deadlock as INVALID_ARGUMENT with one of
// these messages. Any other INVALID_ARGUMENT is a real bug and is not retried.
const CLOSED_TRANSACTION = /transaction is invalid or closed|transaction has expired/i;

/**
 * True for errors worth one more attempt: ABORTED, UNAVAILABLE,
 * DEADLINE_EXCEEDED, and the emulator's closed-transaction INVALID_ARGUMENT.
 * RESOURCE_EXHAUSTED, plain INVALID_ARGUMENT and errors without a code are
 * never retried.
 */
function isTransientFirestoreError(error) {
  const code = error?.code;
  if (RETRIED_CODES.has(code)) return true;
  return code === INVALID_ARGUMENT && CLOSED_TRANSACTION.test(String(error?.message ?? ""));
}

/**
 * A per-instance token bucket of retries: `perSecond` tokens a second, at
 * most `burst` saved up. Once it's empty, transient errors fail at once
 * instead of retrying, so an outage can't turn into a retry storm.
 */
function createRetryBudget({perSecond = 10, burst = perSecond, clock = Date.now} = {}) {
  if (!(Number.isFinite(perSecond) && perSecond > 0) || !(Number.isFinite(burst) && burst >= 1)) {
    throw new TypeError("Retry budget needs a positive rate and a burst of at least 1");
  }
  let tokens = burst;
  let updatedAt = clock();
  return {
    take() {
      const at = clock();
      // A clock that moves backwards adds nothing.
      if (at > updatedAt) tokens = Math.min(burst, tokens + ((at - updatedAt) / 1000) * perSecond);
      updatedAt = Math.max(updatedAt, at);
      if (tokens < 1) return false;
      tokens -= 1;
      return true;
    },
    get available() { return Math.floor(tokens); },
  };
}

// One budget per instance (per Node process), shared by every store using the
// default.
const sharedRetryBudget = createRetryBudget();

/**
 * Runs `fn(attempt)` (attempt counts from 1) and retries transient Firestore
 * errors: at most `attempts` in total, with exponential backoff and full
 * jitter (a random delay up to min(maxMs, baseMs * 2^(n-1))), and no new
 * attempt once `budgetMs` has passed since `startedAt` (default: now). Pass
 * one `startedAt` to several calls to give them one shared time limit.
 * Lock contention (ABORTED, and the emulator's closed-transaction error;
 * neither committed anything) gets `contentionBudgetMs` instead. It defaults
 * to `budgetMs`, so production keeps the 3 s limit; only tests and the local
 * fixture widen it, because the emulator holds a lock conflict for 2-5 s
 * (longer on a busy host) before it reports one. Each retry
 * spends a token from `retryBudget`; with none left the error is thrown at
 * once. `onRetry({code, attempt})` is called before each retry. The last
 * error is rethrown unchanged.
 *
 * `fn` must be safe to run again after an error, including one whose commit
 * may have gone through (DEADLINE_EXCEEDED, UNAVAILABLE).
 */
async function withTransientRetry(fn, {attempts = 3, baseMs = 50, maxMs = 400, budgetMs = 3000,
  contentionBudgetMs = budgetMs, startedAt, sleep = sleepFor, random = Math.random, clock = Date.now, onRetry,
  retryBudget = sharedRetryBudget} = {}) {
  if (!Number.isSafeInteger(attempts) || attempts < 1) throw new TypeError("attempts must be a positive integer");
  const origin = Number.isFinite(startedAt) ? startedAt : clock();
  const stopAt = origin + budgetMs;
  const contentionStopAt = origin + Math.max(budgetMs, contentionBudgetMs);
  for (let attempt = 1; ; attempt++) {
    try {
      return await fn(attempt);
    } catch (error) {
      if (!isTransientFirestoreError(error) || attempt >= attempts) throw error;
      const delay = Math.floor(random() * Math.min(maxMs, baseMs * 2 ** (attempt - 1)));
      const contention = error.code === ABORTED || error.code === INVALID_ARGUMENT;
      if (clock() + delay >= (contention ? contentionStopAt : stopAt)) throw error;
      if (retryBudget && !retryBudget.take()) throw error;
      onRetry?.({code: error.code, attempt});
      await sleep(delay);
    }
  }
}

module.exports = {isTransientFirestoreError, withTransientRetry, createRetryBudget, sharedRetryBudget,
  INVALID_ARGUMENT, DEADLINE_EXCEEDED, ABORTED, UNAVAILABLE};

"use strict";

const {createAccountDeletion} = require("../account-deletion");

const CONFIRM = {confirm: "delete-account"};

/** `deleteAccount` over `db` and `auth`, with captured logs. */
function deletionHarness({db, auth, now = Date.now, ...options}) {
  const logs = [];
  const log = Object.fromEntries(["info", "warn", "error"].map(level =>
    [level, (message, fields) => logs.push({level, message, fields})]));
  // Never gives up on contention because of the time it took, as in password-reset-fixture.cjs.
  const handler = createAccountDeletion({db, auth: () => auth, keyHealth: {healthy: async () => true}, log, now,
    retry: {attempts: 1000, budgetMs: 3_600_000, retryBudget: null, ...(db.docs && {sleep: async () => {}})}, ...options});
  /** Sends a request. `authorization` is the whole header, or null for none. */
  async function send(authorization, {body = CONFIRM, network = "198.51.100.20", headers = {}, ...rest} = {}) {
    const res = {headers: {}, set(key, value) { this.headers[key] = value; return this; },
      status(code) { this.code = code; return this; }, json(reply) { this.body = reply; return this; }};
    await handler({method: "POST", originalUrl: "/", body, socket: {remoteAddress: "169.254.1.1"},
      headers: {"content-type": "application/json", "x-forwarded-for": network, ...(authorization && {authorization}),
        ...headers}, ...rest}, res);
    return res;
  }
  return {send, logs};
}

/** Runs `run(original)` in place of the nth call of `target[method]`, once. */
function onCall(target, method, nth, run) {
  const original = target[method].bind(target);
  let calls = 0;
  target[method] = (...args) => (++calls === nth ? run(() => original(...args)) : original(...args));
}

module.exports = {deletionHarness, onCall, CONFIRM};

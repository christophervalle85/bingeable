"use strict";

// `endEmailChanges`: ends every change of the caller's address that was asked
// for and not confirmed yet. The app calls it after the next password sign-in on
// the device that asked for a reset link, and again until it answers 200. It
// sends no email.

const {endAddressChanges, lookUp} = require("./account-changes");
const {RequestError, errorCode, withDeadline, createCallerCheck, createEndpoints, createOutcomeReporter} = require("./account-request");
const {clientPeer} = require("./client-peer");
const {createResetGate} = require("./password-reset-gate");

const MINUTE = 60_000;
// Calls per sign-in, so one session can't use up another's. The function has one
// instance, so these hold everywhere.
const SIGN_IN_CALLS = [[MINUTE, 3], [60 * MINUTE, 10]];
// From the start of the request, and the longest any one call to Firebase may take.
const DEADLINES = Object.freeze({totalMs: 16_000, stepMs: 5_000});

const STATUSES = Object.freeze({invalid_request: 400, unauthorized: 401, not_allowed: 403, method_not_allowed: 405,
  unsupported_media_type: 415, rate_limited: 429, unavailable: 503});

/** `endEmailChanges(req, res)`. The options are those of `createEmailConfirmation`; it needs no settings. */
function createEndEmailChanges({auth, keyHealth, isGenuineApp, acceptTokens = true, log, now = Date.now, deadlines = DEADLINES}) {
  const reporter = createOutcomeReporter({message: "Pending email changes outcomes", log, now});
  const stepFailed = (step, error) => log.error("Ending pending email changes failed", {step, code: errorCode(error)});
  const callerOf = createCallerCheck({auth, keyHealth, isGenuineApp, acceptTokens, now});
  // Calls without a valid sign-in don't count towards what the instance takes.
  const networks = createResetGate({now, instanceCalls: Infinity});
  const signIns = createResetGate({now, windows: SIGN_IN_CALLS});

  function admit(gate, key) {
    const refusal = gate.admit(key);
    if (refusal) throw new RequestError(refusal.outcome, refusal.retryAfter && {retryAfter: refusal.retryAfter});
  }

  return createEndpoints({statuses: STATUSES, reporter, stepFailed})("end", [[]], async (body, req) => {
    const startedAt = performance.now();
    const step = promise => withDeadline(promise,
      Math.max(1, Math.min(deadlines.stepMs, startedAt + deadlines.totalMs - performance.now())));
    admit(networks, clientPeer(req).network);
    const {uid, authTime} = await step(callerOf(req));
    admit(signIns, uid + " " + authTime);
    const user = await lookUp(() => step(auth().getUser(uid)));
    if (!user) throw new RequestError("unauthorized");
    if (user.email) await endAddressChanges(auth(), user.email, step);
    return [200, {status: "ended"}];
  });
}

module.exports = {createEndEmailChanges, END_MS: DEADLINES.totalMs};

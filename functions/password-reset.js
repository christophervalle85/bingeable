"use strict";

const {setTimeout: pause} = require("node:timers/promises");
const {endAddressChanges, lookUp, releaseLock, untilNextSecond} = require("./account-changes");
const {RequestError, invalid, errorCode, withDeadline, parseBody, bearerToken, tokenError,
  createOutcomeReporter} = require("./account-request");
const {clientPeer} = require("./client-peer");
const {isAddress} = require("./reset-mail");
const {createResetGate} = require("./password-reset-gate");
const {newCode, CODE, SECRET} = require("./one-time-code");
const {createPasswordResetStore, keepForReview, JOBS, RESEND_MS} = require("./password-reset-store");

const MIN_PASSWORD_LENGTH = 8;
const MAX_PASSWORD_BYTES = 1024;
const STORE_TIMEOUT_MS = 10_000;
const CODE_MAIL_TIMEOUT_MS = 20_000;
const NOTICE_TIMEOUT_MS = 3_000;
// How much longer to wait for a mailer to stop after its time is up.
const MAIL_GRACE_MS = 250;
// Completing has to finish within its function's own limit, in index.js. These
// count from the start of the request: when the password must be set, when the
// steps after it must be done, and when a follow-up must be queued. The notice
// and the reply come after them. `stepMs` is the longest any one of the steps
// after the password may take.
const COMPLETE_DEADLINES = Object.freeze({updateMs: 12_000, stepMs: 4_000, cleanUpMs: 32_000, queueMs: 40_000});
// The longest a completion can take.
const COMPLETE_MS = COMPLETE_DEADLINES.queueMs + NOTICE_TIMEOUT_MS + MAIL_GRACE_MS;
const FOLLOW_UP_STEP_MS = 10_000;
// When to try again after Firebase refused the write for its own reasons. Well
// within the time a ticket lasts.
const REFUSED_RETRY_SECONDS = 30;
const DAILY_SENDS = 30;
const DEV_DAILY_SENDS = 5;
const OTHER_ADDRESS = "Password reset account has a different address than the one confirmed";

const REFUSED_PASSWORDS = new Set(["auth/invalid-password", "auth/weak-password",
  "auth/password-does-not-meet-requirements"]);

const STATUS = Object.freeze({invalid_request: 400, invalid_email: 400, weak_password: 400, unauthorized: 401,
  method_not_allowed: 405, unsupported_media_type: 415, expired: 410, start_again: 410, wrong_code: 422,
  too_many_tries: 429, rate_limited: 429, unavailable: 503});

/** Runs `send(signal)`, which has `ms` to get the email accepted. */
const sendWithin = (ms, send) => withDeadline(send(AbortSignal.timeout(ms)), ms + MAIL_GRACE_MS);

function requireShape(value, pattern) {
  if (!pattern.test(value)) throw invalid();
}

/**
 * Who may be sent email, from a comma-separated setting: "*" is everyone, an
 * empty setting is nobody. Production sends `defaultSends` emails a day unless
 * `dailySends` says otherwise. Development always needs a list and sends at
 * most 5.
 */
function recipientPolicy({recipients = "", dailySends, development, defaultSends = DAILY_SENDS}) {
  const list = new Set(recipients.split(",").map(entry => entry.trim().toLowerCase()).filter(Boolean));
  const wanted = Number(dailySends || defaultSends);
  return {
    allows: email => (list.has("*") && !development) || list.has(email.toLowerCase()),
    dailySends: development ? Math.min(wanted, DEV_DAILY_SENDS) : wanted,
  };
}

/**
 * The three endpoints and the job worker. `auth` is a function returning
 * the Admin Auth instance, and `updateAccount` writes a password or address, as
 * in account-writer.js. With no mailer or no usable hash key the endpoints
 * answer 503, and the app falls back to Firebase's emailed link. `keyHealth`
 * is a probe from caller-identity.js for the ID token keys.
 */
function createPasswordReset({db, auth, updateAccount, hashKey, mailer, recipients, dailySends, development = true, acceptTokens = true,
  keyHealth, log, now = Date.now, sleep = pause, retry, storeTimeoutMs = STORE_TIMEOUT_MS,
  completeDeadlines = COMPLETE_DEADLINES}) {
  const policy = recipientPolicy({recipients, dailySends, development});
  const reporter = createOutcomeReporter({message: "Password reset outcomes", log, now});
  const stepFailed = (step, error) => log.error("Password reset step failed", {step, code: errorCode(error)});
  const gate = createResetGate({now});
  let store = null;
  if (mailer) {
    try {
      store = createPasswordResetStore(db, {hashKey, dailySends: policy.dailySends, now, retry});
    } catch {
      log.error("Password reset is misconfigured: check its hash key and daily send limit");
    }
  }

  function checked(result) {
    if (Object.hasOwn(STATUS, result.outcome)) {
      const {outcome, attemptsLeft, retryAfter} = result;
      if (result.wrong) reporter.count("verify.wrong_try");
      throw new RequestError(outcome, {...(attemptsLeft && {attemptsLeft}), ...(retryAfter && {retryAfter})});
    }
    return result;
  }
  const stored = async call => checked(await withDeadline(call, storeTimeoutMs));

  // A handler: `act(body, req, network)` resolves to [status, reply] or throws.
  const endpoint = (name, shapes, act) => async (req, res) => {
    res.set("Cache-Control", "no-store");
    try {
      const body = parseBody(req, shapes);
      if (!store) throw new RequestError("unavailable");
      const {network} = clientPeer(req);
      const refusal = gate.admit(network);
      if (refusal) checked(refusal);
      const [status, reply] = await act(body, req, network);
      reporter.count(name + ".ok");
      return res.status(status).json(reply);
    } catch (error) {
      const known = error instanceof RequestError;
      if (!known) stepFailed(name, error);
      const code = known ? error.code : "unavailable";
      const fields = known ? error.fields : {};
      reporter.count(name + "." + code);
      if (code === "method_not_allowed") res.set("Allow", "POST");
      if (fields.retryAfter) res.set("Retry-After", String(fields.retryAfter));
      return res.status(STATUS[code]).json({error: code, ...fields});
    } finally {
      reporter.flush();
    }
  };

  // Settings: the address of the account the ID token belongs to.
  async function tokenAddress(req) {
    const idToken = bearerToken(req);
    if (!acceptTokens) throw new RequestError("unauthorized");
    if (!await withDeadline(store.enabled(), storeTimeoutMs)) throw new RequestError("unavailable");
    let email;
    try {
      const token = await auth().verifyIdToken(idToken, true);
      const provider = token.firebase?.sign_in_provider;
      email = provider && provider !== "anonymous" ? (await auth().getUser(token.uid)).email : null;
    } catch (error) {
      throw await tokenError(error, keyHealth);
    }
    if (!email) throw new RequestError("unauthorized");
    return email;
  }

  const requestPasswordReset = endpoint("request", [["email"], ["challengeId"], []], async (body, req, network) => {
    let result;
    if (body.challengeId !== undefined) {
      requireShape(body.challengeId, SECRET);
      result = await stored(store.resend({challengeId: body.challengeId, network}));
    } else {
      if (body.email !== undefined && !isAddress(body.email)) throw new RequestError("invalid_email");
      const email = body.email ?? await tokenAddress(req);
      result = await stored(store.create({email: email.toLowerCase(), network}));
    }
    return [202, {challengeId: result.challengeId, expiresIn: result.expiresIn, resendIn: RESEND_MS / 1000}];
  });

  const verifyPasswordResetCode = endpoint("verify", [["challengeId", "code"]], async ({challengeId, code}, req, network) => {
    requireShape(challengeId, SECRET);
    requireShape(code, CODE);
    const {ticket, expiresIn} = await stored(store.verify({challengeId, code, network}));
    return [200, {ticket, expiresIn}];
  });

  const canReset = user => user?.disabled === false && Boolean(user.email) &&
    user.providerData.some(({providerId}) => providerId === "password");

  /**
   * The steps after a new password: signs the other sessions out, ends pending
   * changes of address, and reads the account again. Never rejects. `moved` says
   * that the account has another address than `email` now.
   */
  async function finishReset({uid, email, sentTo}, step) {
    const failures = new Map();
    const failed = name => error => { failures.set(name, error); };
    await sleep(untilNextSecond(now()));
    // Each try has its own limit, so none starts after the reply and ends the person's new session.
    const revoke = () => step(auth().revokeRefreshTokens(uid));
    await revoke().catch(revoke).catch(failed("revoke"));
    await endAddressChanges(auth(), email, step).catch(failed("cancel"));
    const user = await lookUp(() => step(auth().getUser(uid))).catch(failed("read"));
    // The account was deleted in the meantime, which is why the others failed.
    if (user === null) return {deleted: true};
    for (const [name, error] of failures) stepFailed(name, error);
    return {deleted: false, moved: user !== undefined && store.addressKey(user.email ?? "") !== sentTo,
      signedOut: !failures.has("revoke"), incomplete: failures.size > 0};
  }

  const completePasswordReset = endpoint("complete", [["challengeId", "ticket", "newPassword"]], async (body, req, network) => {
    const startedAt = performance.now();
    const {updateMs, stepMs, cleanUpMs, queueMs} = completeDeadlines;
    const left = ms => Math.max(1, startedAt + ms - performance.now());
    const within = (promise, ms) => withDeadline(promise, left(ms));
    const stepLeft = () => Math.min(stepMs, left(cleanUpMs));
    const step = promise => withDeadline(promise, stepLeft());
    // Sent once, and stopped when its time is up.
    const write = (uid, properties, timeoutMs) => withDeadline(updateAccount(uid, properties, {timeoutMs}), timeoutMs);
    const {challengeId, ticket, newPassword} = body;
    requireShape(challengeId, SECRET);
    if (Array.from(newPassword).length < MIN_PASSWORD_LENGTH || Buffer.byteLength(newPassword) > MAX_PASSWORD_BYTES) {
      throw new RequestError("weak_password");
    }
    const {call, uid, sentTo} = await stored(store.consume({challengeId, ticket, network}));
    // Only once it's known what happened to the account.
    const release = () => within(releaseLock(db, {uid, call}, retry), queueMs).catch(error => stepFailed("release", error));
    const unchanged = async error => {
      await release();
      throw error;
    };
    const user = await lookUp(() => within(auth().getUser(uid), updateMs)).catch(unchanged);
    // The code proved the inbox it was sent to, so the address must still be the account's.
    if (!canReset(user) || store.addressKey(user.email) !== sentTo) await unchanged(new RequestError("start_again"));
    const {email} = user;
    const queueFollowUp = lateWrite => within(store.queueFollowUp({challengeId, call, uid, sentTo, lateWrite}), queueMs)
      .catch(error => stepFailed("follow_up", error));
    try {
      // One call, so the address can't be confirmed without the new password.
      await write(uid, {password: newPassword, email, emailVerified: true}, left(updateMs));
    } catch (error) {
      if (error?.code === "auth/user-not-found") await unchanged(new RequestError("start_again"));
      const refusedPassword = REFUSED_PASSWORDS.has(error?.code);
      if (!refusedPassword && !error?.refused) {
        // The password may still have changed, so the ticket stays spent and the rest is done later.
        await queueFollowUp(true);
        throw error;
      }
      // Nothing was changed, so the ticket works again.
      await within(store.release({challengeId, call}), cleanUpMs);
      if (refusedPassword) throw new RequestError("weak_password");
      stepFailed("complete", error);
      throw new RequestError("rate_limited", {retryAfter: REFUSED_RETRY_SECONDS});
    }
    // The password has changed from here on, so failures are logged and the reply says so.
    let result = await finishReset({uid, email, sentTo}, step);
    let lateWrite = false;
    if (result.moved) {
      // Changed while the password was. The code proved this address, so it stays the account's.
      await write(uid, {email, emailVerified: true}, stepLeft())
        .then(() => reporter.count("complete.address_set_back"), error => {
          lateWrite = true;
          stepFailed("address", error);
        });
      result = await finishReset({uid, email, sentTo}, step);
    }
    const {deleted, moved, signedOut, incomplete} = result;
    if (moved) log.error(OTHER_ADDRESS);
    if (!deleted && (moved || incomplete || lateWrite)) await queueFollowUp(lateWrite);
    else await release();
    // Nobody is left to tell when the account was deleted.
    if (!deleted && policy.allows(email)) {
      await sendWithin(NOTICE_TIMEOUT_MS, signal => mailer.sendPasswordChanged({to: email, signedOut, signal}))
        .catch(error => stepFailed("notice", error));
    }
    return [200, {status: "changed"}];
  });

  // A job as the store reads it. Without a store no email can be sent, but a
  // follow-up has to wait until the settings are right.
  async function readJob(jobId) {
    if (store) return store.readJob(jobId);
    const job = (await db.collection(JOBS).doc(jobId).get()).data();
    if (job?.review) return null;
    return {followUp: job?.followUp, expired: !job?.followUp || now() >= job.expiresAt};
  }

  // Resolves to whether the follow-up is done. It never signs anyone out: by now
  // that could end the session of the person who reset the password.
  async function followUp(jobId, {uid, sentTo, settledAt}) {
    const step = promise => withDeadline(promise, FOLLOW_UP_STEP_MS);
    const user = await lookUp(() => step(auth().getUser(uid)));
    if (user) {
      try {
        if (user.email) await endAddressChanges(auth(), user.email, step);
      } catch (error) {
        // It may never work for a disabled account, so that is reported once.
        if (!user.disabled) throw error;
        stepFailed("follow_up", error);
        await store.drop(jobId);
        reporter.count("follow_up.disabled");
        return true;
      }
      if (now() < settledAt) {
        reporter.count("follow_up.waiting");
        return false;
      }
      if (store.addressKey(user.email ?? "") !== sentTo) {
        const kept = await keepForReview(db, {id: jobId, uid, reason: "other_address", at: now()}, retry);
        if (kept === "busy") {
          reporter.count("follow_up.waiting");
          return false;
        }
        if (kept === "gone") {
          reporter.count("follow_up.done");
          return true;
        }
        log.error(OTHER_ADDRESS);
        reporter.count("follow_up.other_address");
        return true;
      }
    }
    await store.drop(jobId);
    reporter.count(user ? "follow_up.done" : "follow_up.no_account");
    return true;
  }

  /**
   * Handles one queued job: an email with a code, or the follow-up of a reset.
   * Rejects, without details, only while trying again can help: nothing was
   * sent, or the follow-up isn't done.
   */
  async function sendPasswordResetCode(jobId) {
    let job;
    let waiting = false;
    try {
      job = await readJob(jobId);
      if (!job) return reporter.count("send.duplicate");
      if (job.expired) {
        if (job.followUp) {
          await keepForReview(db, {id: jobId, uid: job.followUp.uid, reason: "unfinished", at: now()}, retry);
          log.error("Password reset follow-up ended without finishing");
          return reporter.count("follow_up.unfinished");
        }
        await db.collection(JOBS).doc(jobId).delete();
        return reporter.count("send.dropped");
      }
      if (job.followUp) {
        if (!store) throw Object.assign(new Error("Settings are missing"), {code: "app/not-configured"});
        waiting = !await followUp(jobId, job.followUp);
        if (waiting) throw new Error("A late write may still arrive");
        return;
      }
      const user = job.email ? await lookUp(() => auth().getUserByEmail(job.email))
        : job.uid ? await lookUp(() => auth().getUser(job.uid)) : null;
      const recipient = canReset(user) && policy.allows(user.email) ? {uid: user.uid, email: user.email} : null;
      const code = newCode();
      const claim = await store.claim({jobId, user: recipient, code});
      if (claim.outcome === "unavailable") await store.drop(jobId);
      if (claim.outcome === "daily_cap") log.error("Password reset emails reached the daily limit");
      if (claim.outcome !== "send") return reporter.count("send." + claim.outcome);
      try {
        const {expiresMinutes} = claim;
        await sendWithin(CODE_MAIL_TIMEOUT_MS, signal => mailer.sendResetCode({to: recipient.email, code, expiresMinutes, signal}));
        reporter.count("send.sent");
      } catch (error) {
        // Not tried again: the provider may have accepted it. "Send again" gets a new code.
        stepFailed("send", error);
      }
    } catch (error) {
      if (!waiting) stepFailed(job?.followUp ? "follow_up" : "worker", error);
      throw new Error("Password reset email job will be tried again");
    } finally {
      reporter.flush();
    }
  }

  return {requestPasswordReset, verifyPasswordResetCode, completePasswordReset, sendPasswordResetCode};
}

module.exports = {createPasswordReset, recipientPolicy, errorCode, CODE_MAIL_TIMEOUT_MS, COMPLETE_MS};

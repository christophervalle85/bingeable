"use strict";

const {RequestError, invalid, errorCode, withDeadline, parseBody, bearerToken, tokenError,
  createOutcomeReporter} = require("./account-request");
const {clientPeer} = require("./client-peer");
const {isAddress} = require("./reset-mail");
const {createResetGate} = require("./password-reset-gate");
const {createPasswordResetStore, newCode, RESEND_MS} = require("./password-reset-store");

const MIN_PASSWORD_LENGTH = 8;
const MAX_PASSWORD_BYTES = 1024;
const STORE_TIMEOUT_MS = 10_000;
const CODE_MAIL_TIMEOUT_MS = 20_000;
const NOTICE_TIMEOUT_MS = 3_000;
// How much longer to wait for a mailer to stop after its time is up.
const MAIL_GRACE_MS = 250;
// Completing has to finish within the function's 20 s. These count from the
// start of the request: when the password must be set, and when the other
// sessions must be revoked. The notice and the reply come after them.
const COMPLETE_DEADLINES = Object.freeze({updateMs: 12_000, revokeMs: 15_000});
const DEV_DAILY_SENDS = 50;

const SECRET = /^[\w-]{43}$/;
const CODE = /^\d{8}$/;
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
 * empty setting is nobody. Development always needs a list and sends at most
 * 50 emails a day.
 */
function recipientPolicy({recipients = "", dailySends, development}) {
  const list = new Set(recipients.split(",").map(entry => entry.trim().toLowerCase()).filter(Boolean));
  const wanted = Number(dailySends || DEV_DAILY_SENDS);
  return {
    allows: email => (list.has("*") && !development) || list.has(email.toLowerCase()),
    dailySends: development ? Math.min(wanted, DEV_DAILY_SENDS) : wanted,
  };
}

/**
 * The three endpoints and the email worker. `auth` is a function returning
 * the Admin Auth instance. With no mailer or no usable hash key the endpoints
 * answer 503, and the app falls back to Firebase's emailed link. `keyHealth`
 * is a probe from caller-identity.js for the ID token keys.
 */
function createPasswordReset({db, auth, hashKey, mailer, recipients, dailySends, development = true, acceptTokens = true,
  keyHealth, log, now = Date.now, retry, storeTimeoutMs = STORE_TIMEOUT_MS,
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

  // Null when the account doesn't exist; other Auth errors reject.
  async function lookUp(find) {
    try {
      return await find();
    } catch (error) {
      if (error?.code === "auth/user-not-found") return null;
      throw error;
    }
  }

  const completePasswordReset = endpoint("complete", [["challengeId", "ticket", "newPassword"]], async (body, req, network) => {
    const startedAt = performance.now();
    const within = (promise, ms) => withDeadline(promise, startedAt + ms - performance.now());
    const {updateMs, revokeMs} = completeDeadlines;
    const {challengeId, ticket, newPassword} = body;
    requireShape(challengeId, SECRET);
    if (Array.from(newPassword).length < MIN_PASSWORD_LENGTH || Buffer.byteLength(newPassword) > MAX_PASSWORD_BYTES) {
      throw new RequestError("weak_password");
    }
    const {call, uid, sentTo} = await stored(store.consume({challengeId, ticket, network}));
    const user = await lookUp(() => within(auth().getUser(uid), updateMs));
    // The code proved the inbox it was sent to, so the address must still be the account's.
    if (!canReset(user) || store.addressKey(user.email) !== sentTo) throw new RequestError("start_again");
    try {
      // After a timeout the password may still have changed, so the ticket stays spent.
      await within(auth().updateUser(uid, {password: newPassword}), updateMs);
    } catch (error) {
      if (error?.code === "auth/user-not-found") throw new RequestError("start_again");
      if (!REFUSED_PASSWORDS.has(error?.code)) throw error;
      checked(await within(store.release({challengeId, call}), revokeMs));
      throw new RequestError("weak_password");
    }
    // The password has changed from here on, so failures are logged and the reply says so.
    let deleted = false;
    const signedOut = await within(auth().revokeRefreshTokens(uid).catch(() => auth().revokeRefreshTokens(uid)), revokeMs)
      .then(() => true, error => {
        // The account was deleted in the meantime, so there is nobody to tell.
        deleted = error?.code === "auth/user-not-found";
        if (!deleted) stepFailed("revoke", error);
        return false;
      });
    if (!deleted && policy.allows(user.email)) {
      await sendWithin(NOTICE_TIMEOUT_MS, signal => mailer.sendPasswordChanged({to: user.email, signedOut, signal}))
        .catch(error => stepFailed("notice", error));
    }
    return [200, {status: "changed"}];
  });

  /**
   * Handles one queued email. Rejects, without details, only while nothing
   * was sent and trying again can help.
   */
  async function sendPasswordResetCode(jobId) {
    try {
      const job = store ? await store.readJob(jobId) : {expired: true};
      if (!job) return reporter.count("send.duplicate");
      if (job.expired) {
        await db.collection("passwordResetJobs").doc(jobId).delete();
        return reporter.count("send.dropped");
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
      stepFailed("worker", error);
      throw new Error("Password reset email job will be tried again");
    } finally {
      reporter.flush();
    }
  }

  return {requestPasswordReset, verifyPasswordResetCode, completePasswordReset, sendPasswordResetCode};
}

module.exports = {createPasswordReset, recipientPolicy, errorCode, CODE_MAIL_TIMEOUT_MS};

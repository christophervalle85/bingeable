"use strict";

const {RequestError, invalid, errorCode, withDeadline, parseBody, bearerToken, tokenError,
  createOutcomeReporter} = require("./account-request");
const {CONFIRMATIONS, lockRef} = require("./account-changes");
const {clientPeer} = require("./client-peer");
const {markerRef, newMarker} = require("./deletion-marker");
const {withTransientRetry} = require("./firestore-retry");
const {createResetGate} = require("./password-reset-gate");
const {CHALLENGES, JOBS} = require("./password-reset-store");
const {DEVICES, ownerLimitRef} = require("./season-alerts-devices");

const CONFIRM = "delete-account";
const MINUTE = 60_000;
// Attempts per account, which leaves room to try an unfinished deletion again.
const ACCOUNT_LIMIT = [[MINUTE, 6], [60 * MINUTE, 30]];
const VERIFY_TIMEOUT_MS = 10_000;
// From the start of the request. The function's own timeout is later, so a slow
// deletion still gets an answer.
const DEADLINE_MS = 110_000;
// withTransientRetry is the only retry policy for the transactions here.
const TRANSACTION = Object.freeze({maxAttempts: 1});
const RETRY = Object.freeze({attempts: 5, baseMs: 500, maxMs: 2000, budgetMs: 15_000});

const STATUS = Object.freeze({invalid_request: 400, unauthorized: 401, not_allowed: 403, method_not_allowed: 405,
  unsupported_media_type: 415, rate_limited: 429, incomplete: 500, unavailable: 503});

/**
 * `deleteAccount(req, res)`: deletes the account its ID token belongs to, with
 * everything stored for it. `auth` is a function returning the Admin Auth
 * instance and `keyHealth` a probe from caller-identity.js for the ID token
 * keys. Password reset doesn't have to be set up.
 */
function createAccountDeletion({db, auth, keyHealth, acceptTokens = true, log, now = Date.now, retry,
  verifyTimeoutMs = VERIFY_TIMEOUT_MS, deadlineMs = DEADLINE_MS}) {
  const reporter = createOutcomeReporter({message: "Account deletion outcomes", log, now});
  // A step and a safe code only: an error can carry a path with the uid or a username.
  const stepFailed = (step, error) => log.error("Account deletion step failed", {step, code: errorCode(error)});
  const networks = createResetGate({now});
  const accounts = createResetGate({now, windows: ACCOUNT_LIMIT});

  function admit(gate, key) {
    const refusal = gate.admit(key);
    if (refusal) throw new RequestError(refusal.outcome, refusal.retryAfter && {retryAfter: refusal.retryAfter});
  }

  async function verifiedToken(req) {
    const idToken = bearerToken(req);
    if (!acceptTokens) throw new RequestError("unauthorized");
    try {
      return await withDeadline(auth().verifyIdToken(idToken, true), verifyTimeoutMs);
    } catch (error) {
      throw await tokenError(error, keyHealth);
    }
  }

  const retried = write => withTransientRetry(write, {...RETRY, ...retry});

  // Deletes what `find(tx)` resolves to, a list of references, and resolves to
  // how many there were. The transaction keeps a document that changed hands
  // since it was found.
  const deleteFound = find => retried(() => db.runTransaction(async tx => {
    const refs = await find(tx);
    for (const ref of refs) tx.delete(ref);
    return refs.length;
  }, TRANSACTION));

  /**
   * The steps in order. Each is safe to repeat. The Auth user goes last, so
   * after a failure the same person can still sign in and finish. The profile
   * document goes just before it, because the account's other devices watch it.
   */
  function deletionSteps(uid) {
    const user = db.collection("users").doc(uid);
    // By owner, never by the name in the profile, which may be someone else's.
    const releaseUsernames = () => deleteFound(async tx =>
      (await tx.get(db.collection("usernames").where("uid", "==", uid))).docs.map(doc => doc.ref));
    // Challenges not yet tied to an account hold no uid and expire by themselves.
    const deleteResets = () => deleteFound(async tx =>
      (await tx.get(db.collection(CHALLENGES).where("uid", "==", uid))).docs.flatMap(doc => {
        const {job} = doc.data();
        return job ? [doc.ref, db.collection(JOBS).doc(job)] : [doc.ref];
      }));
    // The codes sent to confirm or change the address, and the record that keeps
    // two changes of the account apart.
    const deleteConfirmations = () => deleteFound(async tx => {
      const {docs} = await tx.get(db.collection(CONFIRMATIONS).where("uid", "==", uid));
      const lock = await tx.get(lockRef(db, uid));
      return [...docs.map(doc => doc.ref), ...(lock.exists ? [lock.ref] : [])];
    });
    // The account's phones, and what it used of the daily limits.
    const deleteSeasonAlerts = () => deleteFound(async tx => {
      const {docs} = await tx.get(db.collection(DEVICES).where("uid", "==", uid));
      const used = await tx.get(ownerLimitRef(db, uid));
      return [...docs.map(doc => doc.ref), ...(used.exists ? [used.ref] : [])];
    });
    return [
      ["marker", () => retried(() => markerRef(db, uid).set(newMarker(now())))],
      ["season_alerts", deleteSeasonAlerts],
      ["usernames", releaseUsernames],
      ["library", () => db.recursiveDelete(user.collection("library"))],
      ["profile", () => db.recursiveDelete(user.collection("profile"))],
      ["resets", deleteResets],
      ["confirmations", deleteConfirmations],
      // Again, for writes that were on their way when the marker was written.
      ["usernames_again", releaseUsernames],
      ["season_alerts_again", deleteSeasonAlerts],
      ["document", () => db.recursiveDelete(user)],
      ["auth_user", () => auth().deleteUser(uid).catch(error => {
        if (error?.code !== "auth/user-not-found") throw error;
      })],
    ];
  }

  async function deleteEverything(uid, startedAt) {
    const counts = {};
    for (const [step, run] of deletionSteps(uid)) {
      try {
        const count = await withDeadline(run(), startedAt + deadlineMs - performance.now());
        if (Number.isSafeInteger(count)) counts[step] = count;
      } catch (error) {
        stepFailed(step, error);
        throw new RequestError("incomplete");
      }
    }
    log.info("Account deletion finished", counts);
  }

  return async function deleteAccount(req, res) {
    const startedAt = performance.now();
    res.set("Cache-Control", "no-store");
    try {
      if (parseBody(req, [["confirm"]]).confirm !== CONFIRM) throw invalid();
      admit(networks, clientPeer(req).network);
      const token = await verifiedToken(req);
      if (token.firebase?.sign_in_provider !== "password") throw new RequestError("not_allowed");
      admit(accounts, token.uid);
      await deleteEverything(token.uid, startedAt);
      reporter.count("deleted");
      return res.status(200).json({status: "deleted"});
    } catch (error) {
      const known = error instanceof RequestError;
      // Everything after the token check fails as a known error, so nothing was deleted here.
      if (!known) stepFailed("verify", error);
      const {code, fields} = known ? error : {code: "unavailable", fields: {}};
      reporter.count(code);
      if (code === "method_not_allowed") res.set("Allow", "POST");
      if (fields.retryAfter) res.set("Retry-After", String(fields.retryAfter));
      return res.status(STATUS[code]).json({error: code, ...fields});
    } finally {
      reporter.flush();
    }
  };
}

module.exports = {createAccountDeletion, DEADLINE_MS};

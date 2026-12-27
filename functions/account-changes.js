"use strict";

// What changing an account's password and changing its address share: only one
// of them runs at a time, and both end the changes of address that were asked
// for earlier.

const {randomBytes} = require("node:crypto");
const {withTransientRetry} = require("./firestore-retry");
const {limited} = require("./rolling-limits");

// One document per account, named by its ID. Server-only: no rule matches it.
const LOCKS = "accountChanges";
// The codes sent to confirm or change an address, one document each, with the
// account's `uid`. email-confirmation-store.js writes them.
const CONFIRMATIONS = "emailConfirmations";
// Longer than either change can take, and than a write we gave up on can still
// need to arrive.
const LOCK_MS = 2 * 60_000;
const SECOND = 1000;
// A timer can fire a moment early.
const TIMER_MARGIN_MS = 10;
const TRANSACTION = Object.freeze({maxAttempts: 1});
const RETRY = Object.freeze({baseMs: 500, maxMs: 1000});

const lockRef = (db, uid) => db.collection(LOCKS).doc(uid);

/**
 * Reads an account's lock inside a transaction. `busy` is the refusal for a
 * caller who finds it taken, or null. The lock is taken in the transaction that
 * uses up a code or ticket, so a refused caller has used up nothing.
 *
 * `take(call)` takes it for that call. `release(call)` gives it back, unless
 * someone else holds it by now. Release it only once it's known what happened to
 * the account: otherwise it stays until it expires. Both write, so they come
 * after every read.
 */
async function readLock(tx, db, uid, at) {
  const ref = lockRef(db, uid);
  const data = (await tx.get(ref)).data();
  const left = data?.expiresAt.toMillis() - at;
  return {
    busy: left > 0 ? limited(left) : null,
    take: call => tx.set(ref, {call, expiresAt: new Date(at + LOCK_MS)}),
    release: call => { if (data?.call === call) tx.delete(ref); },
  };
}

/**
 * Finds the account's open codes inside a transaction. `close()` ends them; it
 * writes, so it comes after every read.
 */
async function closeConfirmations(tx, db, uid, at) {
  const {docs} = await tx.get(db.collection(CONFIRMATIONS).where("uid", "==", uid));
  return {close: () => {
    for (const doc of docs) if (doc.data().closedAt === null) tx.set(doc.ref, {closedAt: at, codeHash: null}, {merge: true});
  }};
}

/** `release` from `readLock`, in a transaction of its own. */
function releaseLock(db, {uid, call}, retry = {}) {
  return withTransientRetry(() => db.runTransaction(async tx => (await readLock(tx, db, uid, 0)).release(call), TRANSACTION),
    {...RETRY, ...retry});
}

/** How long to wait before ending an account's sessions, which Firebase does by whole seconds. */
const untilNextSecond = now => SECOND - now % SECOND + TIMER_MARGIN_MS;

/**
 * Ends the unconfirmed changes of the account that has the address `email`.
 * Never log, keep or return the link. `step` gives each call its time limit.
 */
async function endAddressChanges(auth, email, step) {
  const replace = async () => {
    const nobody = randomBytes(16).toString("hex") + "@example.invalid";
    const link = await step(auth.generateVerifyAndChangeEmailLink(email, nobody));
    if (!link) throw Object.assign(new Error("Nothing was replaced"), {code: "app/empty-reply"});
  };
  await replace().catch(replace);
}

/** An account, or null when it doesn't exist. Other errors of `find` reject. */
async function lookUp(find) {
  try {
    return await find();
  } catch (error) {
    if (error?.code === "auth/user-not-found") return null;
    throw error;
  }
}

module.exports = {readLock, releaseLock, lockRef, closeConfirmations, untilNextSecond, endAddressChanges, lookUp, LOCKS, LOCK_MS,
  CONFIRMATIONS};

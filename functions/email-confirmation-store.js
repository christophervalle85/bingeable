"use strict";

const {createHmac} = require("node:crypto");
const {readLock, releaseLock, CONFIRMATIONS} = require("./account-changes");
const {isLiveMarker, markerRef} = require("./deletion-marker");
const {withTransientRetry} = require("./firestore-retry");
const {newSecret, same} = require("./one-time-code");
const {JOBS: RESET_JOBS} = require("./password-reset-store");
const {createRollingLimits, limited, networkLimits, seconds, waitFor} = require("./rolling-limits");

// Every document here is server-only: no rule matches these paths.
const SWITCH_DOC = "config/emailConfirmation";
const LIMITS = "emailConfirmationLimits";

const MINUTE = 60_000;
const HOUR = 60 * MINUTE;
const DAY = 24 * HOUR;
const CODE_MS = 10 * MINUTE;
const CHALLENGE_MS = 30 * MINUTE;
const RESEND_MS = MINUTE;
const MAX_TRIES = 5;
// Also how long the addresses an account used are counted for.
const PURGE_MS = DAY;
const MAX_DAILY_SENDS = 10_000;

// Rolling windows as [length, events allowed]. Every code email is one event,
// whether it's the first or one sent again.
const REQUEST_NETWORK = [[HOUR, 10], [DAY, 20]];
const TRY_NETWORK = [[HOUR, 30]];
const ACCOUNT_CODES = [[HOUR, 3], [DAY, 6]];
const ACCOUNT_ADDRESSES = [[DAY, 3]];
const ADDRESS_CODES = [[DAY, 3], [30 * DAY, 6]];
const EVERYONE_HOURLY = 15;

// withTransientRetry is the only retry policy.
const TRANSACTION = Object.freeze({maxAttempts: 1});
const RETRY = Object.freeze({baseMs: 500, maxMs: 1000});

// `retryAfter` never says more than an hour, so a longer wait is also given in
// words: "tomorrow" is enough for one of up to a day, and "later" is longer.
const waitFrom = ms => ({...limited(ms), ...(ms > HOUR && {tryAgain: ms > DAY ? "later" : "tomorrow"})});

/**
 * Codes that confirm an account's address or change it, and their limits. Each
 * call is one transaction that first reads the switch document; anything but
 * `enabled: true` there resolves to `{outcome: "unavailable"}`. Only `giveBack`
 * and `finish` ignore the switch. Errors reject, so callers fail closed. Times
 * are checked here; the TTL on `purgeAt` only tidies up.
 *
 * An `ask` is what a code is for: `{uid, authTime, purpose, address, account,
 * notice}`. `purpose` is "confirm" or "change", `address` the one the code goes
 * to, as `canonicalAddress` writes it, `account` the one the account has now, as
 * Firebase has it, and `notice` whether that one is told about a change.
 * Addresses are only stored as keyed hashes of exactly that text.
 */
function createEmailConfirmationStore(db, {hashKey, dailySends, now = Date.now, retry = {}} = {}) {
  if (typeof hashKey !== "string" || Buffer.byteLength(hashKey) < 32) throw new TypeError("hashKey needs 32 bytes or more");
  if (!Number.isSafeInteger(dailySends) || dailySends < 1 || dailySends > MAX_DAILY_SENDS) {
    throw new TypeError("dailySends must be between 1 and " + MAX_DAILY_SENDS);
  }
  const mac = (...parts) => createHmac("sha256", hashKey).update(JSON.stringify(["emailConfirmation", ...parts])).digest("base64url");
  const {read: readLimits} = createRollingLimits(db, {collection: LIMITS, idFor: (scope, key) => mac("limit", scope, key),
    purgeMs: PURGE_MS});
  const addressKey = address => mac("address", address);
  const challengeRef = id => db.collection(CONFIRMATIONS).doc(mac("challenge", id));
  const codeHash = (ref, data, code) => mac("code", data.purpose, ref.id, data.uid, data.account, data.address, data.generation, code);

  const isOn = snapshot => snapshot.data()?.enabled === true;
  const enabled = async () => isOn(await db.doc(SWITCH_DOC).get());
  const transact = body => withTransientRetry(() => db.runTransaction(body, TRANSACTION), {...RETRY, ...retry});
  const run = body => transact(async tx => {
    if (!isOn(await tx.get(db.doc(SWITCH_DOC)))) return {outcome: "unavailable"};
    return body(tx, now());
  });

  const isOpen = data => data !== undefined && data.closedAt === null;

  const ownLimits = (uid, address) => [{scope: "account", key: uid, windows: ACCOUNT_CODES},
    {scope: "address", key: address, windows: ADDRESS_CODES, purgeMs: 30 * DAY}];

  // Reads everything that decides whether a code may be sent for `ask`: a first
  // one, or another for the challenge `ref`. Resolves to `{refusal}`, or to what
  // sending it changes. Limits shared by all callers are read last.
  async function readAsk(tx, at, ask, ref) {
    const refuse = refusal => ({refusal});
    if (isLiveMarker(await tx.get(markerRef(db, ask.uid)), at)) return refuse({outcome: "unavailable"});
    const {docs} = await tx.get(db.collection(CONFIRMATIONS).where("uid", "==", ask.uid));
    const address = addressKey(ask.address);
    const account = addressKey(ask.account);
    let current = null;
    if (ref) {
      current = docs.find(({id}) => id === ref.id)?.data();
      if (!isOpen(current) || current.purpose !== ask.purpose || current.address !== address || current.account !== account ||
          ask.authTime < current.authTime) return refuse({outcome: "start_again"});
      if (at >= current.expiresAt) return refuse({outcome: "expired"});
      if (current.attempts >= MAX_TRIES) return refuse({outcome: "too_many_tries"});
      if (at < current.requestedAt + RESEND_MS) return refuse(limited(current.requestedAt + RESEND_MS - at));
    }
    // When each of the account's other addresses was last used.
    const others = new Map();
    for (const doc of docs) {
      const data = doc.data();
      // One whose only email was refused doesn't count.
      const unused = data.givenBack && data.generation === 1;
      if (data.address !== address && !unused) others.set(data.address, Math.max(data.requestedAt, others.get(data.address) ?? 0));
    }
    const own = await readLimits(tx, ownLimits(ask.uid, address), at);
    const wait = Math.max(own.wait, waitFor([...others.values()].sort((a, b) => a - b), ACCOUNT_ADDRESSES, at));
    if (wait) return refuse(waitFrom(wait));
    // The email that tells the current address about the change is counted
    // before the code is sent, once, so it can always be sent.
    const notice = ask.notice || Boolean(current?.notice);
    const count = notice && !current?.notice ? 2 : 1;
    const day = await readLimits(tx, [{scope: "sends", key: "day", windows: [[DAY, dailySends]], count}], at);
    if (day.wait) return refuse({outcome: "daily_limit"});
    const hour = await readLimits(tx, [{scope: "sends", key: "hour", windows: [[HOUR, EVERYONE_HOURLY]], count}], at);
    if (hour.wait) return refuse({...limited(hour.wait), everyone: true});
    return {current, address, account, notice, record: () => { for (const limits of [own, day, hour]) limits.record(); },
      open: docs.filter(doc => isOpen(doc.data()) && doc.id !== ref?.id)};
  }

  /** Whether a code may be sent, before its domain is looked up. Counts the call for its network only. */
  function check({ask, challengeId, network}) {
    return run(async (tx, at) => {
      const caller = await readLimits(tx, networkLimits("request", network, REQUEST_NETWORK), at);
      if (caller.wait) return waitFrom(caller.wait);
      const {refusal} = await readAsk(tx, at, ask, challengeId && challengeRef(challengeId));
      caller.record();
      return refusal ?? {outcome: "ok"};
    });
  }

  /**
   * Counts a code email and stores the code's hash. Without a `challengeId` this
   * starts a challenge and closes the account's others, so only the newest
   * works. With one, the older code stops working and the wrong tries stay.
   */
  function issue({ask, challengeId, code}) {
    const id = challengeId ?? newSecret();
    const ref = challengeRef(id);
    const call = newSecret();
    return run(async (tx, at) => {
      const issued = expiresAt => ({outcome: "issued", call, challengeId: id, expiresIn: seconds(expiresAt - at),
        expiresMinutes: Math.max(1, Math.round((expiresAt - at) / MINUTE))});
      // Only a retry of this call, after a commit whose reply was lost, finds it.
      const stored = (await tx.get(ref)).data();
      if (stored?.issuedBy === call) return issued(stored.codeExpiresAt);
      const {refusal, current, address, account, notice, record, open} = await readAsk(tx, at, ask, challengeId && ref);
      if (refusal) return refusal;
      const expiresAt = current?.expiresAt ?? at + CHALLENGE_MS;
      const data = {uid: ask.uid, purpose: ask.purpose, authTime: current?.authTime ?? ask.authTime, account, address, notice,
        generation: (current?.generation ?? 0) + 1, attempts: current?.attempts ?? 0, issuedBy: call, givenBack: false, requestedAt: at,
        codeExpiresAt: Math.min(at + CODE_MS, expiresAt), expiresAt, closedAt: null, closedBy: null, purgeAt: new Date(at + PURGE_MS)};
      record();
      for (const other of open) tx.set(other.ref, {closedAt: at, codeHash: null}, {merge: true});
      tx.set(ref, {...data, codeHash: codeHash(ref, data, code)});
      return issued(data.codeExpiresAt);
    });
  }

  /**
   * Gives back what `call` of `issue` counted for the account and the address,
   * after its email was certainly refused. The network's count and those shared
   * by everyone stay. Repeating this changes nothing.
   */
  function giveBack({challengeId, call}) {
    const ref = challengeRef(challengeId);
    return transact(async tx => {
      const data = (await tx.get(ref)).data();
      if (data?.issuedBy !== call || data.givenBack) return;
      const own = await readLimits(tx, ownLimits(data.uid, data.address), now());
      own.takeBack(data.requestedAt);
      tx.set(ref, {givenBack: true}, {merge: true});
    });
  }

  /**
   * Checks one code and counts it if it's wrong. A right code is used up and
   * takes the account's lock in the same transaction. Resolves to what the code
   * was for, the hash of the address the account had then, and this call's ID,
   * which `finish` needs. While the account is being changed already, the code
   * stays good and only the network's try is counted.
   *
   * `address` is the new address, which has to be the one that was asked for.
   * Without it the code can only be for the address the account has.
   */
  function spend({challengeId, code, address: newAddress, uid, authTime, network}) {
    const ref = challengeRef(challengeId);
    const call = newSecret();
    return run(async (tx, at) => {
      const data = (await tx.get(ref)).data();
      const spent = () => ({outcome: "spent", call, purpose: data.purpose, account: data.account});
      if (data?.closedBy === call) return spent();
      const caller = await readLimits(tx, networkLimits("verify", network, TRY_NETWORK), at);
      if (caller.wait) return limited(caller.wait);
      const refuse = result => {
        caller.record();
        return result;
      };
      if (!isOpen(data) || data.uid !== uid || authTime < data.authTime) return refuse({outcome: "start_again"});
      if ((data.purpose === "change") !== (newAddress !== undefined)) return refuse({outcome: "invalid_request"});
      if (data.attempts >= MAX_TRIES) return refuse({outcome: "too_many_tries"});
      if (at >= data.codeExpiresAt) return refuse({outcome: "expired"});
      if (isLiveMarker(await tx.get(markerRef(db, uid)), at)) return refuse({outcome: "unavailable"});
      const lock = await readLock(tx, db, uid, at);
      if (lock.busy) return refuse(lock.busy);
      caller.record();
      const address = newAddress === undefined ? data.address : addressKey(newAddress);
      if (!same(codeHash(ref, {...data, address}, code), data.codeHash)) {
        const attempts = data.attempts + 1;
        tx.set(ref, {attempts}, {merge: true});
        return attempts >= MAX_TRIES ? {outcome: "too_many_tries", wrong: true}
          : {outcome: "wrong_code", attemptsLeft: MAX_TRIES - attempts, wrong: true};
      }
      tx.set(ref, {closedAt: at, closedBy: call, codeHash: null}, {merge: true});
      lock.take(call);
      return spent();
    });
  }

  /**
   * Gives the lock back once it's known what happened to the account. After a
   * change of address, the follow-ups of earlier resets go too: the change has
   * done their work, and they would report the new address as a problem.
   */
  function finish({uid, call, changed = false}) {
    if (!changed) return releaseLock(db, {uid, call}, retry);
    return transact(async tx => {
      const lock = await readLock(tx, db, uid, now());
      const {docs} = await tx.get(db.collection(RESET_JOBS).where("uid", "==", uid));
      for (const doc of docs) if (doc.data().followUp && !doc.data().review) tx.delete(doc.ref);
      lock.release(call);
    });
  }

  return {enabled, check, issue, giveBack, spend, finish, addressKey};
}

module.exports = {createEmailConfirmationStore, SWITCH_DOC, LIMITS, RESEND_MS};

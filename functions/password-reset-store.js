"use strict";

const {createHmac, randomBytes, randomInt, timingSafeEqual} = require("node:crypto");
const {wideNetwork} = require("./client-peer");
const {isLiveMarker, markerRef} = require("./deletion-marker");
const {withTransientRetry} = require("./firestore-retry");

// Every document here is server-only: no rule matches these paths.
const SWITCH_DOC = "config/passwordReset";
const CHALLENGES = "passwordResetChallenges";
const JOBS = "passwordResetJobs";
const LIMITS = "passwordResetLimits";

const MINUTE = 60_000;
const HOUR = 60 * MINUTE;
const DAY = 24 * HOUR;
const CODE_MS = 10 * MINUTE;
const CHALLENGE_MS = 30 * MINUTE;
const TICKET_MS = 5 * MINUTE;
const TICKET_REPLAY_MS = MINUTE;
const RESEND_MS = MINUTE;
const MAX_TRIES = 5;
const MAX_RESENDS = 2;
const PURGE_MS = DAY;
// How long a follow-up is tried. Ends before the trigger's own retries do, after
// 24 hours, so that the last run can report it.
const FOLLOW_UP_MS = 20 * HOUR;
// How long a write we stopped waiting for may still arrive. Firebase's client
// tries again by itself, later still when the instance was paused, so this is
// an estimate with room to spare.
const LATE_WRITE_MS = HOUR;

// Rolling windows as [length, events allowed]. The wide tier (an IPv6 /48)
// gets three times its /64's share.
const triple = windows => windows.map(([ms, max]) => [ms, max * 3]);
const REQUEST_NETWORK = [[HOUR, 10], [DAY, 20]];
const TRY_NETWORK = [[HOUR, 30]];
const GLOBAL_HOURLY = 100;
const GLOBAL_DAILY = 500;
const ACCOUNT_CHALLENGES = [[HOUR, 3], [DAY, 6]];
const ACCOUNT_EMAILS = [[DAY, 6]];
const MAX_DAILY_SENDS = 10_000;
// New requests stop at this share of the day's emails, which leaves room for
// the resets still in progress.
const REQUEST_SHARE = 0.8;
const MAX_RETRY_AFTER_SECONDS = 3600;

// As in search-store.js: withTransientRetry is the only retry policy.
const TRANSACTION = Object.freeze({maxAttempts: 1});
const RETRY = Object.freeze({baseMs: 500, maxMs: 1000});

// Compared against while a challenge has no code; no hash looks like it.
const NO_CODE = "-".repeat(43);

const newSecret = () => randomBytes(32).toString("base64url");
const newCode = () => String(randomInt(100_000_000)).padStart(8, "0");
const seconds = ms => Math.max(1, Math.ceil(ms / 1000));
const limited = retryMs => ({outcome: "rate_limited", retryAfter: Math.min(MAX_RETRY_AFTER_SECONDS, seconds(retryMs))});

function same(a, b) {
  const [left, right] = [Buffer.from(a), Buffer.from(b)];
  return left.length === right.length && timingSafeEqual(left, right);
}

/** Milliseconds until `windows` allow one more event after `events` (sorted epoch ms); 0 when they already do. */
function waitFor(events, windows, now) {
  return Math.max(0, ...windows.map(([ms, max]) => {
    const inside = events.filter(at => at > now - ms);
    return inside.length < max ? 0 : inside[inside.length - max] + ms - now;
  }));
}

/**
 * Challenges, jobs and limits in Firestore. Each call is one transaction that
 * first reads the switch document; anything but `enabled: true` there resolves
 * to `{outcome: "unavailable"}`. Only `queueFollowUp` ignores the switch.
 * Errors reject, so callers fail closed. Times are checked here; the TTL on
 * `purgeAt` only tidies up.
 *
 * `hashKey` keys every stored hash and derives the tickets, so neither codes,
 * tickets nor addresses can be worked out from the documents alone. Changing
 * it ends the open challenges and resets the limits.
 */
function createPasswordResetStore(db, {hashKey, dailySends, now = Date.now, retry = {}} = {}) {
  if (typeof hashKey !== "string" || Buffer.byteLength(hashKey) < 32) throw new TypeError("hashKey needs 32 bytes or more");
  if (!Number.isSafeInteger(dailySends) || dailySends < 1 || dailySends > MAX_DAILY_SENDS) {
    throw new TypeError("dailySends must be between 1 and " + MAX_DAILY_SENDS);
  }
  const mac = (purpose, ...parts) => createHmac("sha256", hashKey).update(JSON.stringify([purpose, ...parts])).digest("base64url");
  const addressKey = email => mac("address", email.toLowerCase());
  const challengeRef = id => db.collection(CHALLENGES).doc(mac("challenge", id));
  const jobRef = id => db.collection(JOBS).doc(id);
  const ticketFor = (ref, data) => mac("ticket", ref.id, data.uid, data.generation, data.verifiedAt);
  const sends = {scope: "sends", key: "all", windows: [[DAY, dailySends]]};
  const dailyRequests = Math.max(1, Math.min(GLOBAL_DAILY, Math.floor(dailySends * REQUEST_SHARE)));
  // Counts accepted requests, whoever they are for, and finished resets, which
  // send a second email. Reaching it says nothing about an address.
  const requests = {scope: "global", key: "requests", windows: [[HOUR, GLOBAL_HOURLY], [DAY, dailyRequests]]};

  const isOn = snapshot => snapshot.data()?.enabled === true;
  const enabled = async () => isOn(await db.doc(SWITCH_DOC).get());

  const transact = body => withTransientRetry(() => db.runTransaction(body, TRANSACTION), {...RETRY, ...retry});
  const run = body => transact(async tx => {
    if (!isOn(await tx.get(db.doc(SWITCH_DOC)))) return {outcome: "unavailable"};
    return body(tx, now());
  });

  // Reads each limit's events. `record` adds this event to them; it writes, so
  // it comes after every read of the transaction. Limits shared by all callers
  // are read last, so that calls refused earlier don't contend for them.
  async function readLimits(tx, limits, at) {
    const refs = limits.map(({scope, key}) => db.collection(LIMITS).doc(mac("limit", scope, key)));
    const states = (await tx.getAll(...refs)).map((snapshot, i) => {
      const events = (snapshot.data()?.at ?? []).toSorted((a, b) => a - b);
      return {ref: refs[i], windows: limits[i].windows, events};
    });
    return {
      wait: Math.max(0, ...states.map(state => waitFor(state.events, state.windows, at))),
      record() {
        for (const {ref, windows, events} of states) {
          const oldest = at - Math.max(...windows.map(([ms]) => ms));
          tx.set(ref, {at: [...events.filter(time => time > oldest), at], purgeAt: new Date(at + PURGE_MS)});
        }
      },
      /** Undoes one `record` made at `time`, where it is still counted. */
      takeBack(time) {
        for (const {ref, events} of states) {
          const i = events.indexOf(time);
          if (i >= 0) tx.set(ref, {at: events.toSpliced(i, 1)}, {merge: true});
        }
      },
    };
  }

  function networkLimits(action, network, windows) {
    const wide = wideNetwork(network);
    return [{scope: "network", key: action + " " + (network ?? "unknown"), windows},
      ...(wide ? [{scope: "network", key: action + " " + wide, windows: triple(windows)}] : [])];
  }

  const emailLimit = account => ({scope: "emails", key: account, windows: ACCOUNT_EMAILS});
  const isOpen = data => data !== undefined && data.closedAt === null;

  /** Starts a challenge for a typed address and queues its email job. Never looks the address up. */
  function create({email, network}) {
    const challengeId = newSecret();
    const ref = challengeRef(challengeId);
    const job = jobRef(newSecret());
    const account = addressKey(email);
    return run(async (tx, at) => {
      const created = {outcome: "accepted", challengeId, expiresIn: CODE_MS / 1000};
      // Only a retry of this call, after a commit whose reply was lost, finds it.
      if ((await tx.get(ref)).exists) return created;
      const caller = await readLimits(tx, networkLimits("request", network, REQUEST_NETWORK), at);
      if (caller.wait) return limited(caller.wait);
      const perAccount = await readLimits(tx, [{scope: "challenges", key: account, windows: ACCOUNT_CHALLENGES},
        emailLimit(account)], at);
      if (perAccount.wait) return limited(perAccount.wait);
      const global = await readLimits(tx, [requests], at);
      if (global.wait) return {outcome: "unavailable"};
      for (const limits of [caller, perAccount, global]) limits.record();
      const purgeAt = new Date(at + PURGE_MS);
      tx.set(ref, {account, uid: null, sentTo: null, codeHash: null, generation: 1, attempts: 0, resends: 0, job: job.id,
        claimedBy: null, requestedAt: at, codeExpiresAt: at + CODE_MS, expiresAt: at + CHALLENGE_MS, verifiedAt: null,
        closedAt: null, closedBy: null, purgeAt});
      tx.set(job, {email, challenge: ref.id, expiresAt: at + CHALLENGE_MS, purgeAt});
      return created;
    });
  }

  /** Queues a new code for a challenge. The older code stops working now; the wrong tries stay. */
  function resend({challengeId, network}) {
    const ref = challengeRef(challengeId);
    const job = jobRef(newSecret());
    return run(async (tx, at) => {
      const data = (await tx.get(ref)).data();
      const accepted = expiresAt => ({outcome: "accepted", challengeId, expiresIn: seconds(expiresAt - at)});
      if (data?.job === job.id) return accepted(data.codeExpiresAt);
      const caller = await readLimits(tx, networkLimits("request", network, REQUEST_NETWORK), at);
      if (caller.wait) return limited(caller.wait);
      const refuse = result => {
        caller.record();
        return result;
      };
      if (!isOpen(data)) return refuse({outcome: "start_again"});
      if (at >= data.expiresAt) return refuse({outcome: "expired"});
      if (data.attempts >= MAX_TRIES) return refuse({outcome: "too_many_tries"});
      if (data.resends >= MAX_RESENDS) return refuse({outcome: "start_again"});
      const emails = await readLimits(tx, [emailLimit(data.account)], at);
      const pause = Math.max(data.requestedAt + RESEND_MS - at, emails.wait);
      if (pause > 0) return refuse(limited(pause));
      const global = await readLimits(tx, [requests], at);
      if (global.wait) return refuse({outcome: "unavailable"});
      const previous = await tx.get(jobRef(data.job));
      for (const limits of [caller, emails, global]) limits.record();
      const generation = data.generation + 1;
      const codeExpiresAt = Math.min(at + CODE_MS, data.expiresAt);
      tx.set(ref, {codeHash: null, verifiedAt: null, generation, resends: data.resends + 1, job: job.id, requestedAt: at,
        codeExpiresAt}, {merge: true});
      // A first email still waiting holds the only copy of the address. Its job
      // is deleted here, so it can't send a code for the new request.
      tx.set(job, {email: previous.data()?.email ?? null, challenge: ref.id, expiresAt: data.expiresAt,
        purgeAt: new Date(at + PURGE_MS)});
      tx.delete(previous.ref);
      return accepted(codeExpiresAt);
    });
  }

  /** Checks one code and counts it if it's wrong. A right code resolves to the challenge's ticket. */
  function verify({challengeId, code, network}) {
    const ref = challengeRef(challengeId);
    return run(async (tx, at) => {
      const data = (await tx.get(ref)).data();
      const limits = await readLimits(tx, networkLimits("verify", network, TRY_NETWORK), at);
      if (limits.wait) return limited(limits.wait);
      limits.record();
      if (!isOpen(data)) return {outcome: "start_again"};
      if (data.attempts >= MAX_TRIES) return {outcome: "too_many_tries"};
      if (data.verifiedAt === null && at >= data.codeExpiresAt) return {outcome: "expired"};
      const right = same(mac("code", ref.id, data.generation, code), data.codeHash ?? NO_CODE);
      if (!right) {
        const attempts = data.attempts + 1;
        tx.set(ref, {attempts}, {merge: true});
        return attempts >= MAX_TRIES ? {outcome: "too_many_tries", wrong: true}
          : {outcome: "wrong_code", attemptsLeft: MAX_TRIES - attempts, wrong: true};
      }
      const verifiedAt = data.verifiedAt ?? at;
      if (at >= verifiedAt + TICKET_REPLAY_MS) return {outcome: "start_again"};
      if (data.verifiedAt === null) tx.set(ref, {verifiedAt}, {merge: true});
      return {outcome: "verified", ticket: ticketFor(ref, {...data, verifiedAt}), expiresIn: seconds(verifiedAt + TICKET_MS - at)};
    });
  }

  /**
   * Spends a ticket and closes the account's other challenges. Resolves to
   * the account it was for and this call's ID, which `release` needs; every
   * kind of bad ticket gets "start_again".
   */
  function consume({challengeId, ticket, network}) {
    const ref = challengeRef(challengeId);
    const call = newSecret();
    return run(async (tx, at) => {
      const data = (await tx.get(ref)).data();
      const consumed = () => ({outcome: "consumed", call, uid: data.uid, sentTo: data.sentTo});
      if (data?.closedBy === call) return consumed();
      const caller = await readLimits(tx, networkLimits("complete", network, TRY_NETWORK), at);
      if (caller.wait) return limited(caller.wait);
      const valid = isOpen(data) && data.verifiedAt !== null && same(ticketFor(ref, data), ticket) &&
        at < data.verifiedAt + TICKET_MS;
      const deleting = valid && isLiveMarker(await tx.get(markerRef(db, data.uid)), at);
      if (!valid || deleting) {
        caller.record();
        return {outcome: "start_again"};
      }
      const found = await Promise.all([["uid", data.uid], ["account", data.account]]
        .map(([field, value]) => tx.get(db.collection(CHALLENGES).where(field, "==", value))));
      const others = new Map(found.flatMap(({docs}) => docs).map(doc => [doc.id, doc]));
      others.delete(ref.id);
      // The "password changed" email counts towards the day's sends and the limit
      // on new requests, but is never held back.
      const daily = await readLimits(tx, [requests, sends], at);
      caller.record();
      daily.record();
      // Clearing closedBy keeps `release` from reopening one of these.
      for (const other of others.values()) {
        tx.set(other.ref, {closedAt: other.data().closedAt ?? at, closedBy: null, codeHash: null}, {merge: true});
      }
      tx.set(ref, {closedAt: at, closedBy: call, codeHash: null}, {merge: true});
      return consumed();
    });
  }

  /**
   * Reopens the ticket that `call` spent, after Firebase refused the password
   * itself, so nothing was changed and no email is due. Repeating this changes
   * nothing. A ticket spent again since, or closed by another reset, stays
   * closed, and what this call counted then stays counted.
   */
  function release({challengeId, call}) {
    const ref = challengeRef(challengeId);
    return run(async (tx, at) => {
      const data = (await tx.get(ref)).data();
      if (data?.closedBy === call) {
        const daily = await readLimits(tx, [requests, sends], at);
        // `consume` recorded both at the time it closed the challenge.
        daily.takeBack(data.closedAt);
        tx.set(ref, {closedAt: null, closedBy: null}, {merge: true});
      }
      return {outcome: "released"};
    });
  }

  /**
   * Queues a job that finishes a reset whose last steps failed. With
   * `lateWrite`, a write to the account may still arrive, so the job is done
   * only once that has passed. The challenge names the job and is kept as
   * long, so deleting the account deletes both. Turning the feature off doesn't
   * stop it: the password may have changed already, and no email is sent.
   */
  function queueFollowUp({challengeId, uid, sentTo, lateWrite}) {
    const ref = challengeRef(challengeId);
    const job = jobRef(newSecret());
    return transact(async tx => {
      // Without the challenge the account is being deleted.
      if (!(await tx.get(ref)).exists) return;
      const at = now();
      const purgeAt = new Date(at + FOLLOW_UP_MS + PURGE_MS);
      tx.set(job, {followUp: true, uid, sentTo, settledAt: lateWrite ? at + LATE_WRITE_MS : at, expiresAt: at + FOLLOW_UP_MS,
        review: null, purgeAt});
      tx.set(ref, {job: job.id, purgeAt}, {merge: true});
    });
  }

  /**
   * What a job is for: an email to `{email}` as typed or to `{uid}` for a
   * resend, or a `{followUp}`. Null when it was handled already.
   */
  async function readJob(id) {
    const job = (await jobRef(id).get()).data();
    if (!job || job.review) return null;
    if (job.followUp) {
      const {uid, sentTo, settledAt} = job;
      return {followUp: {uid, sentTo, settledAt}, expired: now() >= job.expiresAt};
    }
    if (job.email) return {email: job.email, uid: null, expired: now() >= job.expiresAt};
    const challenge = (await db.collection(CHALLENGES).doc(job.challenge).get()).data();
    return {email: null, uid: challenge?.uid ?? null, expired: now() >= job.expiresAt};
  }

  /**
   * Finishes a job and decides whether this call sends `code`. The job is
   * deleted in the same transaction that stores the code, so when a job is
   * delivered twice only one delivery gets "send", and a code that may have
   * been sent is never replaced. `user` is null when nobody gets an email.
   */
  function claim({jobId, user, code}) {
    const call = newSecret();
    let ref = null;
    return run(async (tx, at) => {
      const job = (await tx.get(jobRef(jobId))).data();
      if (job) ref = db.collection(CHALLENGES).doc(job.challenge);
      const data = ref ? (await tx.get(ref)).data() : undefined;
      if (!job) {
        // A retry of this call, after a commit whose reply was lost, still sends.
        return data?.claimedBy === call ? {outcome: "send", expiresMinutes: minutesLeft(data, at)} : {outcome: "duplicate"};
      }
      const deleting = user !== null && isLiveMarker(await tx.get(markerRef(db, user.uid)), at);
      const finish = outcome => {
        tx.delete(jobRef(jobId));
        return {outcome};
      };
      if (!isOpen(data)) return finish("stale");
      if (user === null || deleting) return finish("no_recipient");
      const known = {uid: user.uid, sentTo: addressKey(user.email)};
      const perAccount = await readLimits(tx, [{scope: "account", key: user.uid, windows: ACCOUNT_EMAILS}], at);
      const daily = await readLimits(tx, [sends], at);
      const reason = at >= data.codeExpiresAt ? "stale" : daily.wait ? "daily_cap" : perAccount.wait ? "account_cap" : null;
      if (reason) {
        // The job held the only address, so a resend finds the account by this.
        tx.set(ref, known, {merge: true});
        return finish(reason);
      }
      tx.delete(jobRef(jobId));
      perAccount.record();
      daily.record();
      tx.set(ref, {...known, claimedBy: call, codeHash: mac("code", ref.id, data.generation, code)}, {merge: true});
      return {outcome: "send", expiresMinutes: minutesLeft(data, at)};
    });
  }

  const minutesLeft = (data, at) => Math.max(1, Math.round((data.codeExpiresAt - at) / MINUTE));

  /** Removes a job: it's done, it's too old, or the flow is off. */
  const drop = id => jobRef(id).delete();

  return {enabled, create, resend, verify, consume, release, queueFollowUp, readJob, claim, drop, addressKey};
}

/**
 * Ends a follow-up but keeps its job until `purgeAt`, so that someone can find
 * the account. `reason` is "other_address" or "unfinished". Needs no settings.
 */
function keepForReview(db, id, reason, retry = {}) {
  const ref = db.collection(JOBS).doc(id);
  return withTransientRetry(() => db.runTransaction(async tx => {
    // It is gone when the account has been deleted.
    if ((await tx.get(ref)).exists) tx.set(ref, {review: reason}, {merge: true});
  }, TRANSACTION), {...RETRY, ...retry});
}

module.exports = {createPasswordResetStore, keepForReview, limited, newCode, waitFor, SWITCH_DOC, CHALLENGES, JOBS, LIMITS, RESEND_MS,
  FOLLOW_UP_MS, LATE_WRITE_MS};

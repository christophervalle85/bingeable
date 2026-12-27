"use strict";

// `sendEmailConfirmation` sends an 8-digit code to an account's address, or to
// the one it wants to change to. `confirmEmail` checks the code and then confirms
// or changes the address.

const {setTimeout: pause} = require("node:timers/promises");
const {endAddressChanges, lookUp, untilNextSecond} = require("./account-changes");
const {RequestError, invalid, errorCode, withDeadline, createCallerCheck, createEndpoints, createOutcomeReporter} =
  require("./account-request");
const {clientPeer} = require("./client-peer");
const {createEmailConfirmationStore, RESEND_MS} = require("./email-confirmation-store");
const {canonicalAddress} = require("./mail-domain");
const {newCode, CODE, SECRET} = require("./one-time-code");
const {recipientPolicy} = require("./password-reset");
const {createResetGate} = require("./password-reset-gate");

const MINUTE = 60_000;
const DAILY_SENDS = 35;
// Per instance and account; the limits in Firestore count across instances.
const ACCOUNT_CALLS = [[MINUTE, 10], [60 * MINUTE, 60]];
// All of these count from the start of the request, and have to fit in the
// functions' own limits in index.js. Sending: when the email must be handed over,
// and when what a refused one used must be given back.
const SEND_DEADLINES = Object.freeze({prepareMs: 20_000, giveBackMs: 42_000});
const CODE_MAIL_TIMEOUT_MS = 18_000;
// Confirming: when a code must be checked, when the sessions and earlier changes
// must be ended, when the address must be written, and when the lock must be
// given back. The notice and the reply come after them. `stepMs` is the longest
// any other call to Firebase may take.
const CONFIRM_DEADLINES = Object.freeze({checkMs: 20_000, endMs: 34_000, writeMs: 42_000, settleMs: 52_000, stepMs: 4_000});
const NOTICE_TIMEOUT_MS = 3_000;
// How much longer to wait for a mailer to stop after its time is up.
const MAIL_GRACE_MS = 250;
const SEND_MS = Math.max(SEND_DEADLINES.prepareMs + CODE_MAIL_TIMEOUT_MS + MAIL_GRACE_MS, SEND_DEADLINES.giveBackMs);
const CONFIRM_MS = CONFIRM_DEADLINES.settleMs + NOTICE_TIMEOUT_MS + MAIL_GRACE_MS;
// How long to wait before looking again for a write that got no answer.
const LOOK_AGAIN_MS = 2_000;

const STATUSES = Object.freeze({invalid_request: 400, invalid_email: 400, unauthorized: 401, not_allowed: 403, sign_in_again: 403,
  method_not_allowed: 405, email_in_use: 409, expired: 410, start_again: 410, unsupported_media_type: 415, wrong_code: 422,
  undeliverable_domain: 422, too_many_tries: 429, rate_limited: 429, daily_limit: 503, send_failed: 503, unavailable: 503});
const REFUSED_DOMAINS = new Set(["missing", "no_mail"]);

/** Runs `send(signal)`, which has `ms` to get the email accepted. */
const sendWithin = (ms, send) => withDeadline(send(AbortSignal.timeout(ms)), ms + MAIL_GRACE_MS);

/** Whether the account ended the sessions that began at `authTime` (seconds) or before. */
const hasEnded = (user, authTime) => authTime * 1000 < Date.parse(user.tokensValidAfterTime ?? 0);

/**
 * The two endpoints. `auth` is a function returning the Admin Auth instance,
 * `updateAccount` writes an address as in account-writer.js, `checkDomain` is
 * from mail-domain.js and `isGenuineApp` as in `createCallerCheck`. With no
 * mailer or no usable hash key both answer 503.
 */
function createEmailConfirmation({db, auth, updateAccount, isGenuineApp, checkDomain, hashKey, mailer, recipients, dailySends,
  development = true, acceptTokens = true, keyHealth, log, now = Date.now, sleep = pause, retry, sendDeadlines = SEND_DEADLINES,
  confirmDeadlines = CONFIRM_DEADLINES}) {
  const policy = recipientPolicy({recipients, dailySends, development, defaultSends: DAILY_SENDS});
  const reporter = createOutcomeReporter({message: "Email confirmation outcomes", log, now});
  const stepFailed = (step, error) => log.error("Email confirmation step failed", {step, code: errorCode(error)});
  const endpoint = createEndpoints({statuses: STATUSES, reporter, stepFailed});
  const callerOf = createCallerCheck({auth, keyHealth, isGenuineApp, acceptTokens, now});
  // Calls without a valid sign-in don't count towards what the instance takes.
  const gates = {network: createResetGate({now, instanceCalls: Infinity}), account: createResetGate({now, windows: ACCOUNT_CALLS})};
  let store = null;
  if (mailer) {
    try {
      store = createEmailConfirmationStore(db, {hashKey, dailySends: policy.dailySends, now, retry});
    } catch {
      log.error("Email confirmation is misconfigured: check its hash key and daily send limit");
    }
  }

  function checked(result) {
    const {outcome, attemptsLeft, retryAfter, tryAgain} = result;
    if (!Object.hasOwn(STATUSES, outcome)) return result;
    if (result.wrong) reporter.count("confirm.wrong_try");
    if (outcome === "daily_limit") log.error("Email confirmation emails reached the daily limit");
    if (result.everyone) log.warn("Email confirmation emails reached the hourly limit");
    throw new RequestError(outcome, {...(attemptsLeft && {attemptsLeft}), ...(retryAfter && {retryAfter}), ...(tryAgain && {tryAgain})});
  }

  /** The new address from a request, written the one way it is used from here on. */
  function newAddress(email) {
    const address = canonicalAddress(email);
    if (!address) throw new RequestError("invalid_email");
    return address;
  }

  /** The account that calls, once the network, the switch and the account's own calls allow it. */
  async function admitted(req, within, options) {
    if (!store) throw new RequestError("unavailable");
    const {network} = clientPeer(req);
    const refuse = refusal => refusal && checked(refusal);
    refuse(gates.network.admit(network));
    if (!await within(store.enabled())) throw new RequestError("unavailable");
    const caller = await within(callerOf(req, options));
    refuse(gates.account.admit(caller.uid));
    return {...caller, network};
  }

  /** `within(promise, ms)` for a request that starts now. Without `ms` it has until `ms` of the first deadline. */
  function timer(firstMs) {
    const startedAt = performance.now();
    const left = ms => Math.max(1, startedAt + ms - performance.now());
    return {left, within: (promise, ms = firstMs) => withDeadline(promise, left(ms))};
  }

  const sendEmailConfirmation = endpoint("send", [["purpose"], ["purpose", "email"], ["challengeId"], ["challengeId", "email"]],
    async ({purpose, challengeId, email}, req) => {
      const {within} = timer(sendDeadlines.prepareMs);
      const isChange = email !== undefined;
      if (challengeId === undefined ? purpose !== (isChange ? "change" : "confirm") : !SECRET.test(challengeId)) throw invalid();
      const changeTo = isChange ? newAddress(email) : null;
      const caller = await admitted(req, within, {recent: isChange && challengeId === undefined});
      const user = await lookUp(() => within(auth().getUser(caller.uid)));
      if (!user) throw new RequestError("unauthorized");
      if (!user.email) throw new RequestError("not_allowed");
      if (!isChange && user.emailVerified) return [200, {status: "already_confirmed"}];
      const current = canonicalAddress(user.email);
      const address = changeTo ?? current;
      if (!address) throw new RequestError("undeliverable_domain", {reason: "missing"});
      if (changeTo && changeTo === current) throw new RequestError("invalid_email");
      if (!policy.allows(address)) {
        reporter.count("send.not_a_recipient");
        throw new RequestError("unavailable");
      }
      const ask = {uid: caller.uid, authTime: caller.authTime, purpose: isChange ? "change" : "confirm", address,
        account: user.email, notice: isChange && user.emailVerified === true};
      checked(await within(store.check({ask, challengeId, network: caller.network})));
      const domain = await within(checkDomain(address));
      if (REFUSED_DOMAINS.has(domain)) throw new RequestError("undeliverable_domain", {reason: domain});
      if (domain !== "ok") reporter.count("send.domain_unknown");
      const code = newCode();
      const issued = checked(await within(store.issue({ask, challengeId, code})));
      try {
        const message = {to: address, code, expiresMinutes: issued.expiresMinutes};
        await sendWithin(CODE_MAIL_TIMEOUT_MS, signal =>
          mailer[isChange ? "sendChangeCode" : "sendConfirmCode"]({...message, signal}));
      } catch (error) {
        stepFailed("send", error);
        if (error?.refused) {
          await within(store.giveBack(issued), sendDeadlines.giveBackMs).catch(failure => stepFailed("give_back", failure));
        }
        // The first attempt was still being handled, so it probably went out.
        if (error?.code !== "mail/in-progress") throw new RequestError("send_failed");
      }
      return [202, {challengeId: issued.challengeId, expiresIn: issued.expiresIn, resendIn: RESEND_MS / 1000}];
    });

  /**
   * What confirming and changing share once the code is used up. `end` gives the
   * lock back and throws; without it the lock stays until it expires, which is
   * right only when a write may still arrive.
   */
  function settling({uid, call}, {left, within}) {
    const {settleMs, stepMs} = confirmDeadlines;
    const step = (promise, ms) => withDeadline(promise, Math.min(stepMs, left(ms)));
    const finish = changed => within(store.finish({uid, call, changed}), settleMs).catch(error => stepFailed("release", error));
    return {
      step, finish,
      read: ms => lookUp(() => step(auth().getUser(uid), ms)),
      write: properties => {
        const timeoutMs = left(confirmDeadlines.writeMs);
        return withDeadline(updateAccount(uid, properties, {timeoutMs}), timeoutMs);
      },
      async end(code, fields) {
        await finish(false);
        throw new RequestError(code, fields);
      },
    };
  }

  /** The account as it is after the code was used up, or a refusal: nothing has been changed yet. */
  async function readAccount({account, authTime}, {read, end}) {
    const user = await read(confirmDeadlines.checkMs).catch(async error => {
      stepFailed("read", error);
      return end("unavailable");
    });
    if (!user) return end("unauthorized");
    if (user.disabled || !user.email || store.addressKey(user.email) !== account || hasEnded(user, authTime)) return end("start_again");
    return user;
  }

  async function confirmAddress(spent, clock) {
    const {read, write, end, finish} = settling(spent, clock);
    const user = await readAccount(spent, {read, end});
    const done = async () => {
      await finish(false);
      return [200, {status: "confirmed", email: user.email}];
    };
    if (user.emailVerified) return done();
    // Only the flag: this keeps the person signed in.
    let failure = null;
    await write({emailVerified: true}).catch(error => { failure = error; });
    if (failure) stepFailed("confirm", failure);
    if (failure?.code === "auth/user-not-found") return end("unauthorized");
    if (failure?.refused) return end("unavailable");
    let after = user;
    let known = !failure;
    try {
      after = await read(confirmDeadlines.settleMs);
      known ||= after === null || after.emailVerified;
    } catch (error) {
      stepFailed("read", error);
    }
    if (after === null) return end("unauthorized");
    if (store.addressKey(after.email ?? "") !== spent.account) {
      // The address changed in the meantime, and the code didn't prove the new one.
      await write({emailVerified: false}).catch(error => {
        known = false;
        stepFailed("confirm", error);
      });
      if (known) return end("start_again");
      throw new RequestError("start_again");
    }
    if (!known) throw new RequestError("unavailable");
    return done();
  }

  /**
   * Ends the sessions and pending changes, then writes the address. The caller is
   * signed out too, so `signInWith` in a refusal says which address works now.
   */
  async function changeAddress(spent, email, clock) {
    const {step, read, write, end, finish} = settling(spent, clock);
    const {checkMs, endMs, settleMs} = confirmDeadlines;
    const user = await readAccount(spent, {read, end});
    // Said only now, to someone who can read what is sent to that address.
    const holder = await lookUp(() => step(auth().getUserByEmail(email), checkMs)).catch(async error => {
      stepFailed("read", error);
      return end("unavailable");
    });
    if (holder && holder.uid !== spent.uid) return end("email_in_use");
    const unchanged = code => end(code, {signInWith: "old"});
    const endFailed = (step, error) => {
      if (error?.code === "auth/user-not-found") return end("unauthorized");
      stepFailed(step, error);
      return unchanged("unavailable");
    };

    await sleep(untilNextSecond(now()));
    const revoke = () => step(auth().revokeRefreshTokens(spent.uid), endMs);
    try {
      await revoke().catch(revoke);
    } catch (error) {
      return endFailed("revoke", error);
    }
    try {
      await endAddressChanges(auth(), user.email, promise => step(promise, endMs));
    } catch (error) {
      return endFailed("cancel", error);
    }
    let failure = null;
    // One call, so the new address is never there without being confirmed.
    await write({email, emailVerified: true}).catch(error => { failure = error; });
    if (failure?.code === "auth/user-not-found") return end("unauthorized");
    if (failure?.code === "auth/email-already-exists") return unchanged("email_in_use");
    if (failure) stepFailed("change", failure);
    if (failure?.refused) return unchanged("unavailable");

    const isNew = account => canonicalAddress(account?.email) === email;
    /** Sends the old address the email that was counted when the code was asked for. */
    const tellOldAddress = async send => {
      const to = canonicalAddress(user.email);
      if (!user.emailVerified || !to || !policy.allows(to)) return;
      await sendWithin(NOTICE_TIMEOUT_MS, signal => mailer[send]({to, signal})).catch(error => stepFailed("notice", error));
    };
    // What a failed read leaves is what the write itself said.
    const look = () => read(settleMs).catch(error => {
      stepFailed("read", error);
      return failure ? user : {email};
    });
    let after = await look();
    if (failure && after && !isNew(after)) {
      await sleep(LOOK_AGAIN_MS);
      after = await look();
    }
    if (after === null) return end("unauthorized");
    if (!isNew(after)) {
      log.error("Email change ended without a known result");
      if (!failure) await finish(false);
      await tellOldAddress("sendChangeUnclear");
      throw new RequestError("unavailable", {signInWith: "either"});
    }
    await finish(true);
    await tellOldAddress("sendEmailChanged");
    return [200, {status: "changed", email: after.email}];
  }

  const confirmEmail = endpoint("confirm", [["challengeId", "code"], ["challengeId", "code", "email"]],
    async ({challengeId, code, email}, req) => {
      const clock = timer(confirmDeadlines.checkMs);
      if (!SECRET.test(challengeId) || !CODE.test(code)) throw invalid();
      const address = email === undefined ? undefined : newAddress(email);
      const caller = await admitted(req, clock.within);
      const result = checked(await clock.within(store.spend({challengeId, code, address, ...caller})));
      const spent = {...caller, call: result.call, account: result.account};
      return result.purpose === "change" ? changeAddress(spent, address, clock) : confirmAddress(spent, clock);
    });

  return {sendEmailConfirmation, confirmEmail};
}

module.exports = {createEmailConfirmation, SEND_MS, CONFIRM_MS, CODE_MAIL_TIMEOUT_MS};

"use strict";

// The hourly run: alerts for the phones whose 10 AM has come, then checks of
// followed shows, then the weekly pass when it's due. Logs hold counts and
// fixed reasons, never an account, phone, time zone, show or an error's message.

const {randomUUID} = require("node:crypto");
const {errorCode} = require("./account-request");
const {endOfDay, localDay, morningOf, tenAM} = require("./season-alerts-clock");
const {recentlySent, tagOf} = require("./season-alerts-devices");
const {SENDING_SPAN, addDays} = require("./season-alerts-events");
const {composeAlerts, dueAlerts} = require("./season-alerts-message");
const {shuffled} = require("./season-alerts-store");

const MINUTE = 60_000;
const HOUR = 60 * MINUTE;
// From the start of the run. The function's own limit is 30 minutes.
const SEND_FOR = 18 * MINUTE;
const CHECK_UNTIL = 24 * MINUTE;
const SWEEP_UNTIL = 27 * MINUTE;
// Phones in one batch. Auth looks up at most 100 accounts at once.
const BATCH = 100;
const AT_ONCE = 10;
// The run stops when this many phones get no answer or a "try later", and not
// one alert gets through.
const MANY_FAILURES = 30;
const QUIET_LIMIT = 3 * HOUR;

const nextHour = at => (Math.floor(at / HOUR) + 1) * HOUR;

// Runs `work` for every item, a few at a time.
async function forEachAtOnce(items, work) {
  const waiting = [...items];
  await Promise.all(Array.from({length: Math.min(AT_ONCE, items.length)}, async () => {
    while (waiting.length) await work(waiting.shift());
  }));
}

/**
 * What to do with a phone's record at `now`: `alerts` to send, and the `update`
 * that says so. `saved` maps the person's shows to when they saved them.
 * `missed` counts the shows that were due and get nothing today: it's past 1 PM
 * where the phone is, or the morning already has its three alerts. `unchecked`
 * holds the shows without a recent check.
 */
function planPhone({record, saved, events, unchecked = new Set(), now}) {
  const {timeZone, lastDay, createdAt} = record;
  const day = localDay(now, timeZone);
  const next = tenAM(addDays(day, 1), timeZone);
  if (lastDay !== null && lastDay >= day) return {alerts: [], update: {nextAt: tenAM(addDays(lastDay, 1), timeZone)}};
  const morning = morningOf(day, timeZone);
  const [ten] = morning.tenAMs;
  // The last run was before today's 10 AM ever came, after hours without one.
  if (now < ten) return {alerts: [], update: {nextAt: ten}};
  const sent = recentlySent(record.sent, now);
  const due = dueAlerts({events, saved, recordedAt: createdAt, morning, sent: Object.keys(sent)});
  const sendUntil = ten + SENDING_SPAN;
  if (now >= sendUntil) return {alerts: [], missed: due.length, update: {lastDay: day, nextAt: next, sent}};
  const already = record.morning?.day === day ? record.morning.count : 0;
  const alerts = composeAlerts(due, {day, already});
  for (const id of alerts.flatMap(({covers}) => covers)) sent[id] = now;
  // This run checks shows after sending, so the next one may know more.
  const again = nextHour(now) < sendUntil && [...saved.keys()].some(showID => unchecked.has(showID));
  return {alerts, missed: again || alerts.length ? 0 : due.length, sendUntil, expiresAt: endOfDay(day, timeZone),
    update: {sent, morning: {day, count: already + alerts.length},
      ...(again ? {nextAt: nextHour(now)} : {lastDay: day, nextAt: next})}};
}

/** Whether an account may still get alerts on a phone that signed in at `authTime` (seconds). */
function stillSignedIn(user, authTime) {
  if (!user || user.disabled) return false;
  // Firebase keeps this in whole seconds, like authTime.
  const validAfter = Math.floor(Date.parse(user.tokensValidAfterTime ?? 0) / 1000);
  return authTime >= validAfter;
}

/**
 * Sends the alerts that are due. `shows` and `devices` are the stores,
 * `sender` is from season-alerts-push.js and `auth` returns the Admin Auth
 * instance. Never throws; returns the report it logs, all counts (alerts in
 * `sent` and `retried`, shows in `unsent`) except:
 * - `failures`: a count for each fixed code;
 * - `stopped`: null, or why this wasn't a whole run that sent its alerts;
 * - `reasons`: what needs attention.
 */
async function sendDueAlerts({shows, devices, sender, auth, deadline, log, clock = Date.now}) {
  const startedAt = clock();
  const report = {phones: 0, sent: 0, retried: 0, unsent: 0, removed: 0, failedPhones: 0, failures: {}, unchecked: 0,
    stopped: null};
  let quiet = false;
  let refused = false;
  let failing = 0;
  let unanswered = 0;
  const strangers = [];
  const note = code => { report.failures[code] = (report.failures[code] ?? 0) + 1; };
  const brokenPhone = error => {
    report.failedPhones++;
    failing++;
    note(errorCode(error));
  };
  const forget = async ({id, ...expected}) => {
    const forgotten = await devices.forget(id, expected);
    if (forgotten) report.removed++;
    return forgotten;
  };

  const givenUp = () => !report.sent && unanswered >= MANY_FAILURES;

  // Sends one phone's alerts and takes back the ones that failed, unless they may
  // have arrived. Those are tried again an hour later, until 1 PM.
  async function deliver({id, lastDay, claim, plan}) {
    const {alerts, registration, sendUntil, expiresAt} = plan;
    const unsent = [];
    const failures = new Set();
    for (const [i, {covers, ...message}] of alerts.entries()) {
      if (clock() >= sendUntil) {
        unsent.push(...alerts.slice(i));
        break;
      }
      const result = await sender.send({...message, registration, to: tagOf(id), expiresAt});
      if (result.ok) {
        report.sent++;
        continue;
      }
      note(result.code);
      failures.add(result.kind);
      if (result.kind === "gone" || result.kind === "wrong_sender") {
        // The others would fail too.
        unsent.push(...alerts.slice(i));
        break;
      }
      // Without a clear answer the alert may have arrived, so it stays recorded.
      if (result.kind !== "unknown") unsent.push(alerts[i]);
    }
    if (failures.size) report.failedPhones++;
    // A phone that registered again meanwhile isn't forgotten, and gets another try.
    if (failures.delete("gone") && await forget({id, registration})) return;
    if (failures.size) failing++;
    if (failures.has("temporary") || failures.has("unknown")) unanswered++;
    if (failures.has("refused")) refused = true;
    if (failures.has("wrong_sender")) strangers.push({id, registration});
    if (!unsent.length) return;
    const nextAt = nextHour(clock());
    const again = nextAt < sendUntil;
    const alertIDs = unsent.flatMap(({covers}) => covers);
    if (again) report.retried += unsent.length;
    else report.unsent += alertIDs.length;
    await devices.undo({id, claim, alertIDs,
      again: again ? {lastDay, nextAt, alerts: unsent.length} : null});
  }

  async function handlePhone({id, seen}, {events, unchecked, accountOf}) {
    report.phones++;
    const {uid, authTime, openedAt, purgeAt} = seen;
    if (purgeAt.toMillis() <= startedAt) return forget({id, openedAt});
    // Dropped when the account is gone, or signed in again somewhere else since.
    // This covers every way to reset a password.
    if (uid !== undefined && !stillSignedIn(accountOf(uid), authTime)) return forget({id, uid, authTime});
    const saved = uid === undefined ? null : await devices.savedShows(uid, [...events.keys(), ...unchecked]);
    const claim = randomUUID();
    const at = clock();
    const plan = await devices.claim({id, seen, claim, now: at, decide: record => ({
      registration: record.registration,
      ...planPhone({record, events, unchecked, now: at,
        saved: saved ?? new Map(Object.entries(record.shows ?? {}).map(([showID, savedAt]) => [Number(showID), savedAt]))}),
    })});
    if (!plan) return;
    report.unsent += plan.missed ?? 0;
    if (plan.alerts.length) await deliver({id, lastDay: seen.lastDay, claim, plan});
  }

  // Reads a batch's accounts. The answer is a function, which gives the account
  // or throws the reason it couldn't be read, so guests aren't held up by it.
  async function lookUpAccounts(phones) {
    const uids = [...new Set(phones.map(({seen}) => seen.uid))].filter(uid => typeof uid === "string" && uid && uid.length <= 128);
    if (!uids.length) return () => undefined;
    try {
      const {users} = await auth().getUsers(uids.map(uid => ({uid})));
      const accounts = new Map(users.map(user => [user.uid, user]));
      return uid => accounts.get(uid);
    } catch (error) {
      return () => { throw error; };
    }
  }

  async function sendAll() {
    const {goodRunAt} = await shows.runState({now: startedAt});
    quiet = goodRunAt !== null && startedAt - goodRunAt >= QUIET_LIMIT;
    let loaded = null;
    let after = null;
    for (;;) {
      const {reason, blocked} = await shows.readSwitch();
      if (reason) return reason;
      loaded ??= await shows.loadEvents({now: startedAt, blocked});
      report.unchecked = loaded.unchecked.size;
      const events = new Map([...loaded.shows].filter(([showID]) => !blocked.has(showID)));
      const page = await devices.due({now: startedAt, after, limit: BATCH});
      after = page.at(-1);
      const phones = page.map(doc => ({id: doc.id, seen: doc.data()}));
      const accountOf = await lookUpAccounts(phones);
      let late = false;
      // In no particular order, so that the same phones aren't always first.
      await forEachAtOnce(shuffled(phones), async phone => {
        if (givenUp()) return;
        late ||= clock() >= deadline;
        if (late) return;
        try {
          await handlePhone(phone, {events, unchecked: loaded.unchecked, accountOf});
        } catch (error) {
          // One phone that can't be handled never keeps the others waiting.
          brokenPhone(error);
        }
      });
      if (givenUp()) return "sends_failing";
      if (late) return "deadline";
      if (page.length < BATCH) return null;
    }
  }

  try {
    const stopped = await sendAll();
    report.stopped = failing && !report.sent ? "sends_failing" : stopped;
    // Google says the same when our own project has no access, so this needs
    // proof that sending works.
    if (report.sent) for (const phone of strangers) await forget(phone).catch(error => note(errorCode(error)));
    // Being off on purpose isn't a failure to warn about later.
    if (report.stopped === null || report.stopped === "off") await shows.noteGoodRun({now: startedAt});
  } catch (error) {
    report.stopped = "store_failed";
    note(errorCode(error));
  }
  report.reasons = [
    ...(report.stopped && report.stopped !== "off" ? [report.stopped] : []),
    ...(quiet && report.stopped !== "off" ? ["no_recent_success"] : []),
    ...(refused ? ["key_refused"] : []),
    ...(report.unsent || report.unchecked ? ["due_but_unsent"] : []),
    ...(report.failedPhones ? ["phones_failed"] : []),
  ];
  if (["store_failed", "sends_failing"].includes(report.stopped)) log.error("Season alerts failed", report);
  else if (report.reasons.length) log.warn("Season alerts need attention", report);
  else log.info("Season alerts completed", report);
  return report;
}

/** Follows everybody's shows again once a week, and drops the ones nobody has any more. */
async function sweepWhenDue({shows, devices, deadline, log, clock = Date.now}) {
  const now = clock();
  try {
    if (!(await shows.readSwitch()).enabled || !(await shows.runState({now})).sweepDue || now >= deadline) return;
    const result = await shows.sweep({readPage: cursor => devices.showsPage(cursor, {now}), now, deadline, clock});
    log[result.waiting ? "warn" : "info"]("Season alert list updated", result);
  } catch (error) {
    log.error("Season alert list update failed", {code: errorCode(error)});
  }
}

/**
 * One hourly run. `checkShows(deadline)` runs the checks with TMDB. Each part
 * reports its own trouble, and none stops the next one.
 */
async function runSeasonAlerts({shows, devices, sender, auth, checkShows, log, clock = Date.now}) {
  const startedAt = clock();
  await sendDueAlerts({shows, devices, sender, auth, deadline: startedAt + SEND_FOR, log, clock});
  await checkShows(startedAt + CHECK_UNTIL);
  await sweepWhenDue({shows, devices, deadline: startedAt + SWEEP_UNTIL, log, clock});
}

module.exports = {runSeasonAlerts, planPhone, stillSignedIn};

"use strict";

// Keeps followed shows up to date with TMDB: one request per show, closest
// events first. Logs hold counts and fixed reasons, never a show or an error's
// own message.

const {airDay, seasonsByNumber} = require("./catalog-readiness");
const {SEASON_BATCH_MAX_SEASONS} = require("./catalog-source");
const {refreshErrorCode} = require("./refresh-errors");
const {CHECK_INTERVAL, NO_DAY, knownDay, listNeeded, planChecks, seasonsToTrack, trackSeasons} = require("./season-alerts-events");
const {nextName} = require("./season-alerts-name");

const HOUR = 3_600_000;
// After this many 404s in a row, TMDB has probably dropped the show, or never
// had it if no check worked yet.
const MAX_NOT_FOUND = 5;
const MAX_NEVER_FOUND = 2;
// How many shows are checked before the off switch is read again.
const BATCH = 20;
// A new show's seasons aren't known yet. TMDB leaves out the ones that don't exist.
const FIRST_LOOK = Array.from({length: SEASON_BATCH_MAX_SEASONS}, (_, i) => i + 1);

const seasonsToAsk = record => record.ask ?? FIRST_LOOK;

function invalid(code, message) {
  return Object.assign(new Error(message), {code});
}

/**
 * What to save after TMDB answered: `complete` is false when a season that
 * matters wasn't in the request. Its number is saved for the next check, which
 * is then due at once, and nothing else changes.
 */
function checkedFields({record, show, seasons, now}) {
  if (!Array.isArray(show.seasons)) throw invalid("TMDB_RESPONSE_MALFORMED", "Malformed TMDB show");
  const tracked = record.tracked ?? [];
  const numbers = seasonsToTrack({show, tracked, now});
  // Asks for the season after the last one as well, so a new one comes with
  // the same request.
  const ask = [...numbers, Math.max(0, ...seasonsByNumber(show.seasons).keys()) + 1];
  if (numbers.some(number => !seasons.has(number))) return {complete: false, fields: {ask, nextCheckAt: now}};
  // A season far ahead may come without its list. That doesn't hold up the others.
  const missing = numbers.filter(number => !seasons.get(number));
  if (missing.some(number => listNeeded({show, number, tracked, now}))) throw invalid("INCOMPLETE_INVENTORY", "Missing season");
  const schedule = {
    status: typeof show.status === "string" ? show.status : null,
    // A season without a list still counts as a date to come back for.
    nextEpisodeDate: airDay(show.next_episode_to_air?.air_date) ??
      missing.map(number => knownDay(show, number)).find(day => day !== null) ?? null,
    tracked: trackSeasons({show, seasons, numbers, tracked, now}),
  };
  const {interval, eventDay, days} = planChecks({...schedule, now});
  return {complete: true, fields: {...schedule, ...nextName(record, show.name, now), ask, eventDay, days,
    checkedAt: now, nextCheckAt: now + interval, failures: 0, notFound: 0}};
}

// A failed check changes no dates and doesn't count as a check. The wait
// doubles, up to the time between the show's normal checks, or a week for a
// show that TMDB no longer has.
function failedFields({record, code, now}) {
  const failures = (record.failures ?? 0) + 1;
  const isNew = record.checkedAt === undefined;
  const notFound = code === "HTTP_404" ? (record.notFound ?? 0) + 1 : 0;
  const longest = isNew ? CHECK_INTERVAL.quiet : planChecks({...record, now}).interval;
  const wait = notFound >= (isNew ? MAX_NEVER_FOUND : MAX_NOT_FOUND) ? CHECK_INTERVAL.quiet :
    Math.min(longest, HOUR * 2 ** Math.min(failures - 1, 10));
  return {failures, notFound, nextCheckAt: now + wait,
    // Behind every show with a date until a check works.
    ...(isNew ? {eventDay: NO_DAY} : {}),
    // Too many seasons for one answer: look at the show alone and see which matter.
    ...(code === "SEASON_BATCH_TOO_LARGE" && record.ask === undefined ? {ask: []} : {})};
}

function healthReasons({attempted, failed, stopped, nearLimit, overdue}) {
  return [
    ...(["throttled", "switch_invalid", "switch_unreadable", "store_failed"].includes(stopped) ? [stopped] : []),
    ...(failed * 2 > attempted ? ["checks_failed"] : []),
    ...(overdue > 0 ? ["checks_overdue"] : []),
    ...(nearLimit ? ["list_nearly_full"] : []),
  ];
}

/**
 * One run. `createSource({requestLimit})` makes the TMDB source, `limiter` is a
 * TMDB limiter, and no request starts after `deadline` (the last one can take
 * 30 more seconds). Throws only without a deadline; returns the report it logs:
 * - `attempted`, `checked`, `incomplete`, `failed`, `requests`: counts;
 * - `failures`: a count for each fixed error code;
 * - `stopped`: null, or why the run ended early;
 * - `followed`, `nearLimit`, `overdue`: the state of the list;
 * - `reasons`: what needs attention.
 */
async function runSeasonAlertChecks({store, createSource, limiter, deadline, log, clock = Date.now}) {
  if (!(deadline > 0)) throw new TypeError("Season alert checks need a deadline");
  const report = {attempted: 0, checked: 0, incomplete: 0, failed: 0, requests: 0, failures: {}, stopped: null};
  const fail = code => {
    report.failed++;
    report.failures[code] = (report.failures[code] ?? 0) + 1;
  };
  const switchReason = async () => (await store.readSwitch()).reason;

  async function checkOne(record, source) {
    let fields;
    let complete = false;
    let code = null;
    try {
      const {show, seasons} = await source.showWithSeasons(record.showID, seasonsToAsk(record));
      ({complete, fields} = checkedFields({record, show, seasons, now: clock()}));
    } catch (error) {
      // TMDB asked for a pause, which says nothing about this show.
      if (source.throttled) return;
      code = refreshErrorCode(error);
      fields = failedFields({record, code, now: clock()});
    }
    // False when nobody follows the show any more.
    if (!await store.saveCheck(record.showID, fields)) return;
    if (code !== null) fail(code);
    else report[complete ? "checked" : "incomplete"]++;
  }

  async function checkAll(source, limit) {
    const due = await store.dueShows({now: clock(), limit});
    for (const [index, record] of due.entries()) {
      if (clock() >= deadline) return "deadline";
      const off = index > 0 && index % BATCH === 0 ? await switchReason() : null;
      if (off) return off;
      if (await store.tmdbPaused({now: clock()})) return "paused";
      const permit = await limiter.acquire();
      if (!permit.ok) return "limiter";
      report.attempted++;
      try {
        await checkOne(record, source);
      } catch (error) {
        // One show that can't be handled never keeps the others waiting.
        fail(refreshErrorCode(error));
      } finally {
        permit.release();
      }
      if (source.throttled) return "throttled";
    }
    return null;
  }

  try {
    report.stopped = await switchReason();
    if (report.stopped === null) {
      const {granted, reason, reservation} = await store.startChecks({now: clock()});
      report.stopped = reason;
      if (granted) {
        const source = createSource({requestLimit: granted});
        try {
          report.stopped = await checkAll(source, granted);
        } finally {
          const {requestCount: used, throttled} = source;
          report.requests = used;
          try {
            if (throttled) await store.pauseTMDB({now: clock()});
          } finally {
            await store.finishChecks({reservation, used, throttled, now: clock()});
          }
        }
      }
    }
    if (report.stopped !== "off") Object.assign(report, await store.health({now: clock()}));
  } catch (error) {
    report.stopped = "store_failed";
    report.failures = {...report.failures, [refreshErrorCode(error)]: 1};
  }
  report.reasons = healthReasons(report);
  if (report.stopped === "store_failed") log.error("Season alert checks failed", report);
  else if (report.reasons.length) log.warn("Season alert checks need attention", report);
  else log.info("Season alert checks completed", report);
  return report;
}

module.exports = {runSeasonAlertChecks, checkedFields, failedFields, FIRST_LOOK, BATCH, MAX_NOT_FOUND, MAX_NEVER_FOUND};
